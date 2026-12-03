package com.karaoke.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 录音落盘的字节布局。
 *
 * 这些数字算错的后果是「回放能播，但人声和记忆中的位置差半秒」，
 * 从听感上几乎无法定位，所以每条都按具体数值锁住。
 */
class WavLayoutTest {
    private val sampleRate = WavLayout.SAMPLE_RATE

    @Test
    fun `整首数据区按 44_1k 16bit 单声道换算`() {
        // 60 秒 × 44100 帧 × 2 字节
        assertEquals(60L * 44100 * 2, WavLayout.dataBytes(60_000))
        assertEquals(0L, WavLayout.dataBytes(0))
        // 负时长不能算出负长度（预分配会直接抛异常）
        assertEquals(0L, WavLayout.dataBytes(-5))
    }

    @Test
    fun `偏移包含 44 字节头`() {
        // 歌曲 0ms、起录后 0 帧 → 数据区第一个字节
        assertEquals(44L, WavLayout.frameOffsetBytes(0, 0))
        // 第 1 秒
        assertEquals(44L + 44100L * 2, WavLayout.frameOffsetBytes(1_000, 0))
        // 同一秒再走半秒
        assertEquals(
            44L + (44100L + 22050L) * 2,
            WavLayout.frameOffsetBytes(1_000, 22_050),
        )
        // 从 40 秒起录：位置由歌曲时间轴决定，不是文件写指针
        assertEquals(44L + 40L * 44100L * 2, WavLayout.frameOffsetBytes(40_000, 0))
    }

    @Test
    fun `负的歌曲位置被夹到 0 而不是写到头部之前`() {
        assertEquals(44L, WavLayout.frameOffsetBytes(-100, 0))
    }

    @Test
    fun `WAV 头字段与长度一致`() {
        val data = 44100L * 2 // 1 秒
        val header = WavLayout.header(data)

        assertEquals(44, header.size)
        assertEquals("RIFF", String(header, 0, 4, Charsets.US_ASCII))
        assertEquals("WAVE", String(header, 8, 4, Charsets.US_ASCII))
        assertEquals("fmt ", String(header, 12, 4, Charsets.US_ASCII))
        assertEquals("data", String(header, 36, 4, Charsets.US_ASCII))

        assertEquals(36 + data, readIntLE(header, 4).toLong())
        assertEquals(16, readIntLE(header, 16))
        assertEquals(1, readShortLE(header, 20))            // PCM
        assertEquals(1, readShortLE(header, 22))            // 单声道
        assertEquals(sampleRate, readIntLE(header, 24))
        assertEquals(sampleRate * 2, readIntLE(header, 28)) // byteRate
        assertEquals(2, readShortLE(header, 32))            // 块对齐
        assertEquals(16, readShortLE(header, 34))           // 位深
        assertEquals(data, readIntLE(header, 40).toLong())
    }

    @Test
    fun `头部长度随数据区变化`() {
        assertTrue(readIntLE(WavLayout.header(1000), 4) == 36 + 1000)
        // 空录音也是合法的 44 字节文件
        assertEquals(44, WavLayout.header(0).size)
    }

    private fun readIntLE(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xFF) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 8) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 16) or
            ((bytes[offset + 3].toInt() and 0xFF) shl 24)

    private fun readShortLE(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xFF) or ((bytes[offset + 1].toInt() and 0xFF) shl 8)
}
