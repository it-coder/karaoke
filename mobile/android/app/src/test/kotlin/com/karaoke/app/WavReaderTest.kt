package com.karaoke.app

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * WAV 读取器（`WavReader`）。
 *
 * 混音与 AAC 编码都靠它按块取 PCM。这里错的后果很隐蔽：块边界多读或少读一帧，
 * 成品只是比原唱短几毫秒、或者有一声轻微的咔哒，回放时根本判断不出是哪一步。
 */
class WavReaderTest {

    private lateinit var dir: File

    @Before
    fun setUp() {
        dir = Files.createTempDirectory("wav-reader-test").toFile()
    }

    @After
    fun tearDown() {
        dir.deleteRecursively()
    }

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

    /** 按 [chunk] 帧一块读完，拼成一个数组。 */
    private fun readAll(file: File, chunk: Int): ShortArray {
        val collected = ArrayList<Short>()
        WavReader(file).use { reader ->
            val buf = ShortArray(chunk)
            while (true) {
                val got = reader.read(buf, chunk)
                if (got <= 0) break
                for (i in 0 until got) collected.add(buf[i])
            }
        }
        return collected.toShortArray()
    }

    @Test
    fun `帧数按数据区长度算，不含 44 字节头`() {
        val file = wav("a.wav", 1234) { 0 }
        WavReader(file).use { assertEquals(1234L, it.frames) }
    }

    @Test
    fun `尾部的半帧残字节不算一帧`() {
        // 7 字节 = 3 整帧 + 1 字节残渣，只应读出 3 帧。
        val file = File(dir, "half.wav")
        RandomAccessFile(file, "rw").use {
            it.write(WavLayout.header(7))
            it.write(ByteArray(7))
        }
        WavReader(file).use { reader ->
            assertEquals(3L, reader.frames)
            val buf = ShortArray(8)
            assertEquals(3, reader.read(buf, 8))
            assertEquals(0, reader.read(buf, 8))
        }
    }

    @Test
    fun `任意块大小读出的样本序列都与整块一致`() {
        // 10000 帧，值随位置变化：错位、丢帧、重复都会立刻暴露。
        val file = wav("seq.wav", 10000) { (it % 3000) - 1500 }
        val whole = readAll(file, 10000)
        assertEquals(10000, whole.size)
        for (chunk in intArrayOf(1, 7, 333, 1024, 8192)) {
            val chunked = readAll(file, chunk)
            assertEquals("块大小 $chunk 读出的帧数不对", whole.size, chunked.size)
            assertTrue(
                "块大小 $chunk 的样本序列与整块不一致",
                whole.contentEquals(chunked),
            )
        }
    }

    @Test
    fun `读完之后持续返回 0 而不是抛异常`() {
        val file = wav("short.wav", 5) { 100 }
        WavReader(file).use { reader ->
            val buf = ShortArray(4)
            assertEquals(4, reader.read(buf, 4))
            assertEquals(1, reader.read(buf, 4))
            assertEquals(0, reader.read(buf, 4))
            assertEquals(0, reader.read(buf, 4))
        }
    }

    @Test
    fun `空数据区读出 0 帧`() {
        val file = File(dir, "empty.wav")
        RandomAccessFile(file, "rw").use { it.write(WavLayout.header(0)) }
        WavReader(file).use { reader ->
            assertEquals(0L, reader.frames)
            assertEquals(0, reader.read(ShortArray(10), 10))
        }
    }
}
