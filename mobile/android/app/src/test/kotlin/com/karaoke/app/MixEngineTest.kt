package com.karaoke.app

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/**
 * 混音循环本身（`MixEngine`）。
 *
 * 解码器只能真机跑，但"按录音长度逐块读、短读补零、提前截断、写头、进度"
 * 这段全是 `java.io`，可以用真实文件在 JVM 上验证。这里出错的后果是成品能播
 * 但整体偏移或尾部爆音，靠听根本分不清是混音还是录音本身的问题。
 */
class MixEngineTest {

    private lateinit var dir: File

    @Before
    fun setUp() {
        dir = Files.createTempDirectory("mix-test").toFile()
    }

    @After
    fun tearDown() {
        dir.deleteRecursively()
    }

    /** 造一个 44.1k / 单声道 / 16bit 的 WAV，样本由 [value] 决定。 */
    private fun wav(name: String, frames: Int, value: (Int) -> Int): File {
        val file = File(dir, name)
        val dataBytes = frames.toLong() * WavLayout.BYTES_PER_FRAME
        RandomAccessFile(file, "rw").use { raf ->
            raf.setLength(WavLayout.HEADER_SIZE + dataBytes)
            raf.seek(0)
            raf.write(WavLayout.header(dataBytes))
            val bytes = ByteArray(dataBytes.toInt())
            val shorts = ByteBuffer.wrap(bytes)
                .order(ByteOrder.LITTLE_ENDIAN)
                .asShortBuffer()
            for (i in 0 until frames) shorts.put(i, value(i).toShort())
            raf.seek(WavLayout.HEADER_SIZE.toLong())
            raf.write(bytes)
        }
        return file
    }

    /** 固定值的假伴奏源，模拟"解码器一次给一块"。 */
    private class FakeSource(
        private val total: Int,
        private val value: Int,
        private val blockSize: Int = 3000,
    ) : OfflineMixer.PcmSource {
        private var delivered = 0

        override fun read(out: ShortArray, count: Int): Int {
            val n = minOf(count, blockSize, total - delivered)
            if (n <= 0) return 0
            for (i in 0 until n) out[i] = value.toShort()
            delivered += n
            return n
        }

        override fun close() = Unit
    }

    private fun readPcm(file: File): ShortArray {
        val frames = ((file.length() - WavLayout.HEADER_SIZE) / WavLayout.BYTES_PER_FRAME).toInt()
        val bytes = ByteArray(frames * WavLayout.BYTES_PER_FRAME)
        RandomAccessFile(file, "r").use {
            it.seek(WavLayout.HEADER_SIZE.toLong())
            it.readFully(bytes)
        }
        val out = ShortArray(frames)
        ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(out)
        return out
    }

    @Test
    fun `人声与伴奏按增益相加并写出完整 WAV`() {
        // 10 帧人声 = 1000，伴奏 = 2000，伴奏增益 0.5 → 2000
        val recording = wav("rec.wav", 10) { 1000 }
        val out = File(dir, "mix.wav")
        val result = OfflineMixer.MixEngine.mix(
            recording = recording,
            outFile = out,
            source = FakeSource(total = 10, value = 2000),
            vocalGain = 1.0f,
            accGain = 0.5f,
        )

        val pcm = readPcm(out)
        assertEquals(10, pcm.size)
        assertTrue(pcm.all { it == 2000.toShort() })
        // 头里的 data 长度要跟着改，否则播放器按预分配长度播，尾部多一段静音。
        assertEquals(WavLayout.HEADER_SIZE + 10 * 2L, out.length())
        assertEquals(10 * 1000 / 44100, (result["durationMs"] as Int))
    }

    @Test
    fun `伴奏比录音短时尾部只剩人声，不留上一块的残留`() {
        // 伴奏只给 3 帧就断了：第 4 帧起必须是纯人声，不能被上一块的值污染。
        val recording = wav("rec.wav", 8) { 500 }
        val out = File(dir, "mix.wav")
        OfflineMixer.MixEngine.mix(
            recording = recording,
            outFile = out,
            source = FakeSource(total = 3, value = 9000),
            vocalGain = 1.0f,
            accGain = 1.0f,
        )
        val pcm = readPcm(out)
        assertEquals(8, pcm.size)
        assertTrue("前 3 帧应叠加伴奏", pcm.take(3).all { it == 9500.toShort() })
        assertTrue("伴奏断了之后应只剩人声", pcm.drop(3).all { it == 500.toShort() })
    }

    @Test
    fun `超过 16bit 时夹到边界，不产生反相爆音`() {
        val recording = wav("rec.wav", 4) { 30000 }
        val out = File(dir, "mix.wav")
        OfflineMixer.MixEngine.mix(
            recording = recording,
            outFile = out,
            source = FakeSource(total = 4, value = 30000),
            vocalGain = 1.0f,
            accGain = 1.0f,
        )
        val pcm = readPcm(out)
        assertTrue(pcm.all { it == Short.MAX_VALUE })
    }

    @Test
    fun `进度单调递增到 1`() {
        val recording = wav("rec.wav", 20000) { 0 }
        val progress = ArrayList<Float>()
        OfflineMixer.MixEngine.mix(
            recording = recording,
            outFile = File(dir, "mix.wav"),
            source = FakeSource(total = 20000, value = 0),
            vocalGain = 1.0f,
            accGain = 0.7f,
            onProgress = { progress.add(it) },
        )
        assertTrue(progress.isNotEmpty())
        for (i in 1 until progress.size) {
            assertTrue("进度回退：${progress[i - 1]} → ${progress[i]}", progress[i] >= progress[i - 1])
        }
        assertEquals(1.0f, progress.last())
        // 20000 帧 / 8192 → 3 块，不该每帧回调一次。
        assertTrue(progress.size <= 4)
    }

    @Test
    fun `取消时抛异常并删掉半成品`() {
        val recording = wav("rec.wav", 20000) { 0 }
        val out = File(dir, "mix.wav")
        try {
            OfflineMixer.MixEngine.mix(
                recording = recording,
                outFile = out,
                source = FakeSource(total = 20000, value = 0),
                vocalGain = 1.0f,
                accGain = 0.7f,
                isCancelled = { true },
            )
            fail("取消后应当抛 InterruptedException")
        } catch (_: InterruptedException) {
            // 预期
        }
        assertTrue("取消后不该留下半成品", !out.exists())
    }

    @Test
    fun `空录音直接报错而不是产出 44 字节的空文件`() {
        val empty = File(dir, "empty.wav")
        RandomAccessFile(empty, "rw").use {
            it.write(WavLayout.header(0))
        }
        try {
            OfflineMixer.MixEngine.mix(
                recording = empty,
                outFile = File(dir, "mix.wav"),
                source = FakeSource(total = 0, value = 0),
                vocalGain = 1.0f,
                accGain = 0.7f,
            )
            fail("空录音应当报错")
        } catch (_: IllegalStateException) {
            // 预期
        }
    }
}
