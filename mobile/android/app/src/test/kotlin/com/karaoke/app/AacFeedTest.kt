package com.karaoke.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * AAC 编码喂数据的换算（`AacFeed`）。
 *
 * 编码器本身只能在真机跑，但"时间戳怎么算、一次喂多少"是纯算术，而且错了
 * 不会报错：时间戳漂了成品比原唱长或短，缓冲算成 0 则整个循环空转。
 */
class AacFeedTest {

    @Test
    fun `一秒正好是一百万微秒`() {
        assertEquals(1_000_000L, AacFeed.ptsUs(WavLayout.SAMPLE_RATE.toLong()))
    }

    @Test
    fun `时间戳随帧数严格递增，且不与上一块重叠`() {
        // 按 1024 帧一块推，每块的 pts 必须等于前一块末尾，否则播放器会听出
        // 一点点加速/减速（每块差 1 帧，整首就漂几百毫秒）。
        var last = -1L
        var frames = 0L
        repeat(200) {
            val pts = AacFeed.ptsUs(frames)
            assertTrue("pts 未递增：$last → $pts", pts > last)
            last = pts
            frames += 1024
        }
        // 200 × 1024 帧的末尾时间应与"总帧数 ÷ 采样率"一致（误差 1 微秒内）。
        val expectedUs = frames * 1_000_000L / WavLayout.SAMPLE_RATE
        assertEquals(expectedUs, AacFeed.ptsUs(frames))
    }

    @Test
    fun `整首的末尾时间戳等于时长`() {
        val frames = 44100L * 180 // 3 分钟
        assertEquals(180_000_000L, AacFeed.ptsUs(frames))
    }

    @Test
    fun `读多少帧不会越过剩余量`() {
        assertEquals(8192, AacFeed.readSize(remainingFrames = 100_000, chunkFrames = 8192))
        assertEquals(100, AacFeed.readSize(remainingFrames = 100, chunkFrames = 8192))
    }

    @Test
    fun `剩余为 0 或负数时返回 0，由调用方送 EOS`() {
        assertEquals(0, AacFeed.readSize(remainingFrames = 0, chunkFrames = 8192))
        assertEquals(0, AacFeed.readSize(remainingFrames = -5, chunkFrames = 8192))
    }

    @Test
    fun `块大小为 0 时不读出任何帧`() {
        assertEquals(0, AacFeed.readSize(remainingFrames = 100, chunkFrames = 0))
    }

    @Test
    fun `缓冲容量换算成帧数，且永远不为 0`() {
        // 16KB 的典型输入缓冲 = 8192 帧 16bit 单声道。
        assertEquals(8192, AacFeed.capacityFrames(16 * 1024))
        // 奇数字节向下取整。
        assertEquals(5, AacFeed.capacityFrames(11))
        // 容量异常时保底 1，否则喂数据的循环会一直送不出东西。
        assertEquals(1, AacFeed.capacityFrames(0))
        assertEquals(1, AacFeed.capacityFrames(-16))
    }
}
