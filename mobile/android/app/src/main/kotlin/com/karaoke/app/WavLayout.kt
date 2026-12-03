package com.karaoke.app

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 录音 WAV 的字节布局计算。
 *
 * 抽成纯函数是因为「写到哪里」这件事错了很难从听感上发现：偏移算错半秒，
 * 回放只是听起来"人声有点飘"，不会报错。这里所有换算都能单测。
 *
 * 录音固定 44.1kHz / 单声道 / 16bit，所以一帧 = 2 字节。
 */
internal object WavLayout {
    /** 标准 PCM WAV 头长度。 */
    const val HEADER_SIZE = 44

    const val SAMPLE_RATE = 44100

    /** 16bit 单声道：每帧 2 字节。 */
    const val BYTES_PER_FRAME = 2

    /** 整首对应的数据区字节数。 */
    fun dataBytes(durationMs: Int, sampleRate: Int = SAMPLE_RATE): Long {
        val ms = durationMs.coerceAtLeast(0).toLong()
        return ms * sampleRate / 1000 * BYTES_PER_FRAME
    }

    /**
     * 歌曲时间轴 [songMs] 之后再走 [frames] 帧，落在文件里的绝对字节偏移。
     *
     * 偏移由「歌曲位置 + 起录后帧数」共同决定，而不是「文件写指针」——
     * 暂停续播、中途起录、跳转之后都能自动落到正确位置，不需要事后拼接音频。
     */
    fun frameOffsetBytes(
        songMs: Int,
        frames: Long,
        sampleRate: Int = SAMPLE_RATE,
    ): Long {
        val base = songMs.coerceAtLeast(0).toLong() * sampleRate / 1000
        return HEADER_SIZE + (base + frames) * BYTES_PER_FRAME
    }

    /** 小端 44 字节 WAV 头。RIFF 长度 = 36 + 数据区长度。 */
    fun header(dataBytes: Long, sampleRate: Int = SAMPLE_RATE): ByteArray {
        val data = dataBytes.coerceAtLeast(0)
        val byteRate = sampleRate * BYTES_PER_FRAME
        val buf = ByteBuffer.allocate(HEADER_SIZE).order(ByteOrder.LITTLE_ENDIAN)
        buf.put("RIFF".toByteArray(Charsets.US_ASCII))
        buf.putInt((36 + data).toInt())
        buf.put("WAVE".toByteArray(Charsets.US_ASCII))
        buf.put("fmt ".toByteArray(Charsets.US_ASCII))
        buf.putInt(16)                       // fmt 块长度
        buf.putShort(1)                      // PCM
        buf.putShort(1)                      // 声道数
        buf.putInt(sampleRate)
        buf.putInt(byteRate)
        buf.putShort(BYTES_PER_FRAME.toShort()) // 块对齐
        buf.putShort(16)                     // 位深
        buf.put("data".toByteArray(Charsets.US_ASCII))
        buf.putInt(data.toInt())
        return buf.array()
    }
}
