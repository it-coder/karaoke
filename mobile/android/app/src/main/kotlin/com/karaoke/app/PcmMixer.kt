package com.karaoke.app

import kotlin.math.roundToInt

/**
 * 离线混音用到的纯 PCM 运算。
 *
 * 抽成纯函数（不碰 Android API）的理由和 [WavLayout] 一样：混音算错不会报错，
 * 只会"听起来有点糊""人声比伴奏小半档"，靠耳朵几乎定位不到是哪一步错的。
 * 这里每一步都能用 JVM 单测按具体数值锁住。
 *
 * 统一的中间格式是 **44.1kHz / 单声道 / 16bit**，与录音 WAV 一致：
 * 伴奏解出来可能是 48kHz 立体声，先降混再重采样，最后逐样本相加。
 */
internal object PcmMixer {
    private const val MAX = Short.MAX_VALUE.toInt()
    private const val MIN = Short.MIN_VALUE.toInt()

    /**
     * 多声道交织 PCM 降混成单声道（取各声道平均）。
     *
     * 不用"只取左声道"：伴奏的贝斯、和声经常偏在某一边，砍掉一半声道会让
     * 混音版听起来比原曲单薄，而且这种缺陷很容易被当成"混音做坏了"。
     *
     * @return 写出的帧数
     */
    fun downmixToMono(
        interleaved: ShortArray,
        frames: Int,
        channels: Int,
        out: ShortArray,
    ): Int {
        require(out.size >= frames) { "out too small: ${out.size} < $frames" }
        if (frames <= 0) return 0
        if (channels <= 1) {
            System.arraycopy(interleaved, 0, out, 0, frames)
            return frames
        }
        for (f in 0 until frames) {
            var sum = 0
            val base = f * channels
            for (c in 0 until channels) sum += interleaved[base + c]
            out[f] = (sum / channels).toShort()
        }
        return frames
    }

    /**
     * 逐样本相加并限幅：`out = vocal * vocalGain + accompaniment * accGain`。
     *
     * 相加在 Float 里做，避免 Int 溢出成反相的噪声；超出 16bit 范围直接夹到边界
     * （硬限幅）。不做整体归一化——那要扫两遍才知道峰值，而混音是边解边写的。
     *
     * @param accompaniment 长度可以短于 [frames]（伴奏比录音短），缺的部分按静音算
     */
    fun mixInto(
        vocal: ShortArray,
        accompaniment: ShortArray,
        frames: Int,
        vocalGain: Float,
        accGain: Float,
        out: ShortArray,
    ) {
        require(out.size >= frames) { "out too small: ${out.size} < $frames" }
        for (i in 0 until frames) {
            val v = vocal[i] * vocalGain
            val a = if (i < accompaniment.size) accompaniment[i] * accGain else 0f
            val s = v + a
            out[i] = when {
                s >= MAX -> Short.MAX_VALUE
                s <= MIN -> Short.MIN_VALUE
                else -> s.roundToInt().toShort()
            }
        }
    }

    /**
     * 流式线性插值重采样（48kHz → 44.1kHz 之类）。
     *
     * 必须是**有状态**的：解码器一次只给一块 PCM，块边界处要做插值就得记住
     * 上一块最后一个样本和不足一个输入样本的相位，否则每 1024 帧就会有一处
     * 轻微的咔哒声——这种周期性噪声听起来像"编码质量差"，很难追到重采样上。
     */
    class LinearResampler(
        private val fromRate: Int,
        private val toRate: Int,
    ) {
        private val step = fromRate.toDouble() / toRate
        private var prev = 0f
        private var pos = 0.0

        /** 输入块之间是否保持连续（测试用）。 */
        var producedFrames = 0L
            private set

        /**
         * 把 [input] 的前 [frames] 帧重采样进 [out]。
         *
         * @return 写出的帧数；[out] 至少要有 `frames * toRate / fromRate + 2` 的空间
         */
        fun process(input: ShortArray, frames: Int, out: ShortArray): Int {
            if (frames <= 0) return 0
            if (fromRate == toRate) {
                System.arraycopy(input, 0, out, 0, frames)
                producedFrames += frames
                return frames
            }
            var produced = 0
            while (true) {
                val idx = kotlin.math.floor(pos).toInt()
                // 需要 idx 与 idx+1 两个输入样本：idx == -1 时用上一块的尾样本。
                if (idx >= frames - 1) break
                if (produced >= out.size) break
                val frac = pos - idx
                val a = if (idx < 0) prev else input[idx].toFloat()
                val b = input[idx + 1].toFloat()
                val value = a + (b - a) * frac
                out[produced] = value.roundToInt().coerceIn(MIN, MAX).toShort()
                produced++
                pos += step
            }
            prev = input[frames - 1].toFloat()
            pos -= frames
            producedFrames += produced
            return produced
        }

        /** 预估一块输入最多产出多少帧，用来分配 out。 */
        fun maxOutputFor(frames: Int): Int =
            if (fromRate == toRate) frames else (frames.toDouble() * toRate / fromRate).toInt() + 2
    }
}
