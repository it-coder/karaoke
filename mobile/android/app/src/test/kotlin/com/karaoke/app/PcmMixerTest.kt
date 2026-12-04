package com.karaoke.app

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 离线混音的纯运算。
 *
 * 这些数字错了不会抛异常：人声小半档、左右声道丢了一半、块边界每 1024 帧咔一下，
 * 都只会被听成"混音做得糙"。所以每条都按具体数值锁住，尤其是**分块与整块结果
 * 必须一致**——那是最容易悄悄错、也最难靠耳朵发现的一条。
 */
class PcmMixerTest {

    // ---- 降混 -------------------------------------------------------------

    @Test
    fun `立体声取平均而不是只取左声道`() {
        // 左 1000 / 右 3000 → 2000；只取左声道会得到 1000。
        val interleaved = shortArrayOf(1000, 3000, -1000, -3000)
        val out = ShortArray(2)
        assertEquals(2, PcmMixer.downmixToMono(interleaved, 2, 2, out))
        assertEquals(2000.toShort(), out[0])
        assertEquals((-2000).toShort(), out[1])
    }

    @Test
    fun `单声道原样复制`() {
        val input = shortArrayOf(5, -5, 7)
        val out = ShortArray(3)
        assertEquals(3, PcmMixer.downmixToMono(input, 3, 1, out))
        assertArrayEquals(input, out)
    }

    @Test
    fun `多声道取平均不会因为整数溢出而反相`() {
        // 四个声道都接近满幅：累加用 Int，除完仍在范围内。
        val interleaved = shortArrayOf(32000, 32000, 32000, 32000)
        val out = ShortArray(1)
        PcmMixer.downmixToMono(interleaved, 1, 4, out)
        assertEquals(32000.toShort(), out[0])
    }

    // ---- 相加 -------------------------------------------------------------

    @Test
    fun `按增益相加`() {
        val vocal = shortArrayOf(1000, -1000, 0)
        val acc = shortArrayOf(2000, 2000, 0)
        val out = ShortArray(3)
        PcmMixer.mixInto(vocal, acc, 3, 1.0f, 0.5f, out)
        assertEquals(2000.toShort(), out[0])   // 1000 + 2000*0.5
        assertEquals(0.toShort(), out[1])      // -1000 + 1000
        assertEquals(0.toShort(), out[2])
    }

    @Test
    fun `超过 16bit 范围时夹到边界而不是回绕`() {
        // 回绕会从 +32767 跳到 -32768，听感是刺耳的爆音。
        val vocal = shortArrayOf(30000, -30000)
        val acc = shortArrayOf(30000, -30000)
        val out = ShortArray(2)
        PcmMixer.mixInto(vocal, acc, 2, 1.0f, 1.0f, out)
        assertEquals(Short.MAX_VALUE, out[0])
        assertEquals(Short.MIN_VALUE, out[1])
    }

    @Test
    fun `伴奏比录音短时缺的部分按静音处理`() {
        val vocal = shortArrayOf(100, 200, 300)
        val acc = shortArrayOf(10)
        val out = ShortArray(3)
        PcmMixer.mixInto(vocal, acc, 3, 1.0f, 1.0f, out)
        assertEquals(110.toShort(), out[0])
        assertEquals(200.toShort(), out[1])
        assertEquals(300.toShort(), out[2])
    }

    // ---- 重采样 -----------------------------------------------------------

    @Test
    fun `同采样率时原样返回`() {
        val input = shortArrayOf(1, 2, 3, 4)
        val out = ShortArray(4)
        val resampler = PcmMixer.LinearResampler(44100, 44100)
        assertEquals(4, resampler.process(input, 4, out))
        assertArrayEquals(input, out)
    }

    @Test
    fun `常量信号重采样后仍是同一个值`() {
        // 插值两个相等的数必然等于它自己，与采样率比例无关。
        val resampler = PcmMixer.LinearResampler(48000, 44100)
        val input = ShortArray(4800) { 1234 }
        val out = ShortArray(resampler.maxOutputFor(4800))
        val produced = resampler.process(input, 4800, out)
        assertEquals(4410, produced)
        for (i in 0 until produced) assertEquals(1234.toShort(), out[i])
    }

    @Test
    fun `48k 一秒变 44_1k 一秒，误差不超过一帧`() {
        val resampler = PcmMixer.LinearResampler(48000, 44100)
        val chunk = 1024
        val out = ShortArray(resampler.maxOutputFor(chunk))
        var total = 0
        var fed = 0
        val input = ShortArray(chunk) { 0 }
        while (fed < 48000) {
            // 最后一块按剩余帧数截断，否则喂进去的就不是"一秒"了。
            val size = minOf(chunk, 48000 - fed)
            total += resampler.process(input, size, out)
            fed += size
        }
        assertTrue("产出了 $total 帧", total in 44099..44101)
    }

    @Test
    fun `分块与整块结果完全一致`() {
        // 这是重采样最容易悄悄错的地方：块边界不做相位延续，
        // 每块都会多/少一个样本，整首下来会明显变快或变慢。
        val n = 3000
        val signal = ShortArray(n) { (kotlin.math.sin(it * 0.05) * 20000).toInt().toShort() }

        val whole = PcmMixer.LinearResampler(48000, 44100)
        val wholeOut = ShortArray(whole.maxOutputFor(n))
        val wholeCount = whole.process(signal, n, wholeOut)

        val chunked = PcmMixer.LinearResampler(48000, 44100)
        val chunkOut = ShortArray(chunked.maxOutputFor(700))
        val collected = ArrayList<Short>()
        var offset = 0
        while (offset < n) {
            val size = minOf(700, n - offset)
            val block = signal.copyOfRange(offset, offset + size)
            val count = chunked.process(block, size, chunkOut)
            for (i in 0 until count) collected.add(chunkOut[i])
            offset += size
        }

        assertEquals(wholeCount, collected.size)
        for (i in 0 until wholeCount) {
            // 允许 1 个量化单位的差（roundToInt 的边界），不允许整体漂移。
            assertTrue(
                "第 $i 帧：整块 ${wholeOut[i]} vs 分块 ${collected[i]}",
                kotlin.math.abs(wholeOut[i] - collected[i]) <= 1,
            )
        }
    }

    @Test
    fun `斜坡信号重采样后保持单调`() {
        val n = 4410
        val input = ShortArray(n) { (it * 3).toShort() }
        val resampler = PcmMixer.LinearResampler(44100, 22050)
        val out = ShortArray(resampler.maxOutputFor(n))
        val produced = resampler.process(input, n, out)
        assertEquals(2205, produced)
        for (i in 1 until produced) {
            assertTrue("第 $i 帧不再递增", out[i] >= out[i - 1])
        }
    }
}
