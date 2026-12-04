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
 * 混音 + 编码的编排与降级（`OfflineMixer.mix`）。
 *
 * 编码器只能真机跑，所以这里注入一个假编码器：真正要锁住的是**流程契约**——
 * 编码成功就把临时 WAV 删掉、失败就退回 WAV 且成品仍可用、取消就把半成品清干净。
 * 这三条错了用户会直接看到"点了回放没声音"或者"缓存目录里堆了一堆文件"。
 */
class OfflineMixerTest {

    private lateinit var dir: File

    @Before
    fun setUp() {
        dir = Files.createTempDirectory("offline-mixer-test").toFile()
    }

    @After
    fun tearDown() {
        dir.deleteRecursively()
    }

    private fun wav(name: String, frames: Int, value: Int): File {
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
            for (i in 0 until frames) shorts.put(i, value.toShort())
            raf.seek(WavLayout.HEADER_SIZE.toLong())
            raf.write(bytes)
        }
        return file
    }

    private class FakeSource(private val total: Int, private val value: Int) :
        OfflineMixer.PcmSource {
        private var delivered = 0

        override fun read(out: ShortArray, count: Int): Int {
            val n = minOf(count, total - delivered)
            if (n <= 0) return 0
            for (i in 0 until n) out[i] = value.toShort()
            delivered += n
            return n
        }

        override fun close() = Unit
    }

    /** 假编码器：成功时写一个字节数不同的文件，模拟"体积变小"。 */
    private fun encoder(
        bytes: Int = 512,
        onEncode: ((File, File) -> Unit)? = null,
    ): (File, File, (Float) -> Unit, () -> Boolean) -> Map<String, Any> =
        { wav, out, progress, _ ->
            progress(1f)
            onEncode?.invoke(wav, out)
            out.writeBytes(ByteArray(bytes))
            mapOf(
                "path" to out.path,
                "durationMs" to ((wav.length() - WavLayout.HEADER_SIZE) / 2 * 1000 / 44100).toInt(),
                "bytes" to bytes,
                "format" to "m4a",
            )
        }

    private fun mixer(
        sourceTotal: Int = 10,
        encode: (File, File, (Float) -> Unit, () -> Boolean) -> Map<String, Any> = encoder(),
    ) = OfflineMixer(
        outputDir = dir,
        openAccompaniment = { FakeSource(sourceTotal, 2000) },
        encode = encode,
    )

    private fun files(): List<String> = dir.listFiles()?.map { it.name }?.sorted() ?: emptyList()

    @Test
    fun `编码成功后删掉临时 WAV，只留 m4a`() {
        val rec = wav("rec.wav", 10, 1000)
        val result = mixer().mix(rec.path, "/fake/acc.m4a")

        assertEquals("m4a", result["format"])
        assertEquals(2, files().size) // rec.wav + mix_xxx.m4a
        assertTrue("临时 WAV 应当被删掉", files().none { it.endsWith(".wav") && it.startsWith("mix_") })
        assertTrue(File(result["path"] as String).exists())
    }

    @Test
    fun `编码失败时退回 WAV，成品仍然可听`() {
        val rec = wav("rec.wav", 10, 1000)
        val result = mixer(encode = { _, _, _, _ -> throw IllegalStateException("没有 AAC 编码器") })
            .mix(rec.path, "/fake/acc.m4a")

        assertEquals("wav", result["format"])
        assertTrue("降级后要带上原因", (result["warning"] as String).contains("AAC"))
        val path = result["path"] as String
        assertTrue("成品必须还在", File(path).exists())
        assertEquals(WavLayout.HEADER_SIZE + 10 * 2L, File(path).length())
        assertTrue("不该留下半截 m4a", files().none { it.endsWith(".m4a") && it.startsWith("mix_") })
    }

    @Test
    fun `编码失败也不该把混音结果一起丢掉`() {
        // 混音成功、编码失败：用户至少要能听到人声+伴奏，而不是只剩现场版。
        val rec = wav("rec.wav", 8, 500)
        val result = mixer(
            sourceTotal = 8,
            encode = { _, _, _, _ -> throw RuntimeException("muxer.stop failed") },
        ).mix(rec.path, "/fake/acc.m4a")

        val path = result["path"] as String
        assertEquals(8 * 1000 / 44100, (result["durationMs"] as Int))
        assertEquals(WavLayout.HEADER_SIZE + 8 * 2L, File(path).length())
    }

    @Test
    fun `混音阶段取消：抛 InterruptedException 且不留文件`() {
        val rec = wav("rec.wav", 20000, 0)
        try {
            mixer(sourceTotal = 20000).mix(rec.path, "/fake/acc.m4a", isCancelled = { true })
            fail("取消后应当抛 InterruptedException")
        } catch (_: InterruptedException) {
            // 预期
        }
        assertTrue("取消后不该留下任何 mix_ 文件", files().none { it.startsWith("mix_") })
    }

    @Test
    fun `编码阶段取消：临时 WAV 与半成品 m4a 都要删掉`() {
        val rec = wav("rec.wav", 10, 1000)
        val cancel = java.util.concurrent.atomic.AtomicBoolean(false)
        try {
            mixer(encode = { wav, out, _, _ ->
                // 混音已经成功写出 WAV，此时用户按了重唱。
                assertTrue("编码阶段 WAV 必须已经存在", wav.exists())
                out.writeBytes(ByteArray(16))
                cancel.set(true)
                throw InterruptedException("混音已取消")
            }).mix(rec.path, "/fake/acc.m4a", isCancelled = { cancel.get() })
            fail("取消后应当抛 InterruptedException")
        } catch (_: InterruptedException) {
            // 预期
        }
        assertTrue("取消后不该留下任何 mix_ 文件", files().none { it.startsWith("mix_") })
    }

    @Test
    fun `进度覆盖混音与编码两段，最终到 1`() {
        val rec = wav("rec.wav", 20000, 0)
        val progress = ArrayList<Float>()
        mixer(sourceTotal = 20000).mix(
            rec.path,
            "/fake/acc.m4a",
            onProgress = { progress.add(it) },
        )
        assertTrue(progress.isNotEmpty())
        // 混音占 0..0.8，编码占 0.8..1：两段都要有采样，否则进度条会卡住再跳满。
        assertTrue("缺少混音阶段进度", progress.any { it in 0.01f..0.79f })
        assertTrue("混音阶段应当收到 0.8", progress.any { kotlin.math.abs(it - 0.8f) < 0.001f })
        assertEquals(1f, progress.last())
        for (i in 1 until progress.size) {
            assertTrue("进度回退：${progress[i - 1]} → ${progress[i]}", progress[i] >= progress[i - 1])
        }
    }

    @Test
    fun `录音不存在时立刻报错，不去碰伴奏`() {
        try {
            mixer().mix(File(dir, "nope.wav").path, "/fake/acc.m4a")
            fail("录音不存在应当报错")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message!!.contains("录音不存在"))
        }
    }
}
