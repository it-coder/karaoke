package com.karaoke.app

/**
 * AAC 编码喂数据的换算：读多少帧、缓冲能放多少帧、时间戳怎么算。
 *
 * 单独抽出来是为了能单测。这三个数错了都是**静默**的：时间戳漂了成品就比原唱
 * 长或短，缓冲算大了 `put` 直接抛异常、算成 0 则死循环。编码器本身只能在真机跑，
 * 但喂数据的算术不该也押在真机上。
 */
internal object AacFeed {
    /** 帧数 → 微秒。整数运算，避免逐块累加浮点误差。 */
    fun ptsUs(frames: Long): Long =
        frames.coerceAtLeast(0) * 1_000_000L / WavLayout.SAMPLE_RATE

    /** 下一次该读多少帧：剩余量与块大小取小；剩余不足返回 0（调用方据此送 EOS）。 */
    fun readSize(remainingFrames: Long, chunkFrames: Int): Int {
        if (remainingFrames <= 0 || chunkFrames <= 0) return 0
        return minOf(remainingFrames, chunkFrames.toLong()).toInt()
    }

    /**
     * 输入缓冲能放多少帧。
     *
     * 至少给 1：编码器偶尔报一个极小的缓冲容量，算出 0 会让喂数据的循环永远
     * 送不出东西，卡在"等输入 → 等输出 → 再等输入"里空转。
     */
    fun capacityFrames(bufferBytes: Int): Int =
        maxOf(1, bufferBytes / WavLayout.BYTES_PER_FRAME)
}
