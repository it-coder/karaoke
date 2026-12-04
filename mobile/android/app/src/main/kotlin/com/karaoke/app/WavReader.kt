package com.karaoke.app

import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 读 44.1k / 单声道 / 16bit WAV 的 PCM 数据区。
 *
 * 混音循环（[OfflineMixer.MixEngine]）与 AAC 编码（[AacEncoder]）都要按块读同一个
 * 文件，抽出来共用。更重要的是它能用真实文件在 JVM 单测里跑——"块边界少读/多读
 * 一帧"这类错在听感上只是一点杂音，但会让成品比原唱短几十毫秒，靠耳朵发现不了。
 */
internal class WavReader(file: File) : Closeable {
    private val raf = RandomAccessFile(file, "r")
    private var bytes = ByteArray(0)

    /** 数据区总帧数（文件尾不足一帧的残字节不计）。 */
    val frames: Long =
        (file.length() - WavLayout.HEADER_SIZE).coerceAtLeast(0) / WavLayout.BYTES_PER_FRAME

    init {
        raf.seek(WavLayout.HEADER_SIZE.toLong())
    }

    /**
     * 读最多 [count] 帧，返回实际帧数；0 表示读完。
     *
     * 不保证一次读满：文件尾可能只剩半帧，也可能中途读到 EOF。调用方按返回值
     * 推进偏移，不要假设 `返回 == count`。
     */
    fun read(out: ShortArray, count: Int): Int {
        if (count <= 0) return 0
        val need = count * WavLayout.BYTES_PER_FRAME
        if (bytes.size < need) bytes = ByteArray(need)
        var read = 0
        while (read < need) {
            val n = raf.read(bytes, read, need - read)
            if (n <= 0) break
            read += n
        }
        if (read <= 0) return 0
        // 半帧（1 字节）不可能是完整样本，直接丢掉。
        val got = read / WavLayout.BYTES_PER_FRAME
        ByteBuffer.wrap(bytes, 0, got * WavLayout.BYTES_PER_FRAME)
            .order(ByteOrder.LITTLE_ENDIAN)
            .asShortBuffer()
            .get(out, 0, got)
        return got
    }

    override fun close() = raf.close()
}
