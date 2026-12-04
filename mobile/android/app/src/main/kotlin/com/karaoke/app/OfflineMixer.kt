package com.karaoke.app

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 离线混音：把现场录音与伴奏合成一条成品（P1）。
 *
 * 为什么是"离线"：演唱中实时混音要么让采集线程做重采样与编码（CPU 尖峰影响
 * 评分），要么提前把伴奏 PCM 常驻内存；两者都不划算。收尾后用户在结果页看分数
 * 的这几秒，正好够跑一遍完整混音。
 *
 * 两段：`MixEngine` 解码 + 对齐 + 相加写出临时 WAV，`AacEncoder` 再把它压成
 * `.m4a`。分两遍而不是边混边编，是因为混音那段是能单测的纯运算，编码那段只能
 * 真机跑——分开之后，前者出错单测能抓到，后者出错退回 WAV 照常能听。
 *
 * 长度对齐的规则：**以录音长度为基准**。录音是按歌曲时间轴稀疏写的，它的长度
 * 就是"唱到哪儿"；伴奏比它长（唱完就停）或短（包里的伴奏被裁过）都不影响，
 * 短了缺的部分按静音算。
 */
internal class OfflineMixer(
    private val outputDir: File,
    /**
     * 伴奏解码源。生产走 MediaExtractor + MediaCodec，单测注入假源——
     * 解码器只能在真机跑，但"混完再编码、编码失败退回 WAV"这段流程不该
     * 也押在真机上。
     */
    private val openAccompaniment: (String) -> PcmSource = { AccompanimentSource(it) },
    /** AAC 编码器。返回 `{path, durationMs, bytes, format}`，失败抛异常。 */
    private val encode: (File, File, (Float) -> Unit, () -> Boolean) -> Map<String, Any> =
        { wav, out, progress, cancelled ->
            AacEncoder.encode(wav, out, onProgress = progress, isCancelled = cancelled)
        },
) {

    /** 人声保持原样；伴奏压到 0.7，给削波留 3dB 余量（ADR-013）。 */
    private val vocalGain = 1.0f
    private val accompanimentGain = 0.7f

    /**
     * @param onProgress 0..1，用于结果页的进度提示；在后台线程调用
     * @return `{path, durationMs, bytes, format}`；[format] 为 `m4a`，编码失败
     *   时为 `wav`（成品仍可用，只是大），并带 `warning` 说明原因
     */
    fun mix(
        recordingPath: String,
        accompanimentPath: String,
        onProgress: (Float) -> Unit = {},
        isCancelled: () -> Boolean = { false },
    ): Map<String, Any> {
        val recording = File(recordingPath)
        if (!recording.exists()) throw IllegalArgumentException("录音不存在：$recordingPath")
        if (!outputDir.exists() && !outputDir.mkdirs()) {
            throw IllegalStateException("无法创建混音目录：${outputDir.path}")
        }
        val stamp = System.currentTimeMillis()
        val wav = File(outputDir, "mix_$stamp.wav")
        val m4a = File(outputDir, "mix_$stamp.m4a")

        val mixed = openAccompaniment(accompanimentPath).use { acc ->
            MixEngine.mix(
                recording = recording,
                outFile = wav,
                source = acc,
                vocalGain = vocalGain,
                accGain = accompanimentGain,
                // 混音占八成进度：它是主要耗时，编码通常只要一两秒。
                onProgress = { onProgress(it * MIX_SHARE) },
                isCancelled = isCancelled,
            )
        }

        try {
            val encoded = encode(
                wav,
                m4a,
                { onProgress(MIX_SHARE + it * (1f - MIX_SHARE)) },
                isCancelled,
            )
            // 编好了才删源文件；先删后编一旦失败就没有成品了。
            wav.delete()
            return mixed + encoded
        } catch (e: InterruptedException) {
            wav.delete()
            m4a.delete()
            throw e
        } catch (e: Exception) {
            // 编码不可用（老设备没有 AAC 编码器、时长校验没过）：WAV 还能播，
            // 比"混音失败、只能听现场版"好得多。降级是静默的，所以带一条
            // warning 回上层，由插件写日志。
            m4a.delete()
            return mixed + mapOf(
                "format" to "wav",
                "warning" to (e.message ?: "AAC 编码失败"),
            )
        }
    }

    private companion object {
        /** 混音阶段在总进度里的占比，其余留给编码。 */
        const val MIX_SHARE = 0.8f
    }

    /**
     * 伴奏 PCM 源。抽成接口是为了让混音循环（[MixEngine]）能在 JVM 单测里跑：
     * 解码器依赖真机，循环本身不依赖。
     */
    internal interface PcmSource : Closeable {
        /** 读最多 [count] 帧 44.1k 单声道；返回实际帧数，0 表示读完。 */
        fun read(out: ShortArray, count: Int): Int
    }

    /**
     * 混音循环：按录音长度逐块读人声、读等长伴奏、相加、写 WAV。
     *
     * 与 Android API 无关（只有 `java.io`），所以能在 JVM 单测里用真实文件验证
     * 「块边界、短读补零、提前截断、进度」这些容易错又听不出来的地方。
     */
    internal object MixEngine {
        /** 8192 帧 ≈ 186ms，一块的混音耗时远小于一次 IO。 */
        private const val CHUNK = 8192

        fun mix(
            recording: File,
            outFile: File,
            source: PcmSource,
            vocalGain: Float,
            accGain: Float,
            onProgress: (Float) -> Unit = {},
            isCancelled: () -> Boolean = { false },
        ): Map<String, Any> {
            WavReader(recording).use { input ->
                val totalFrames = input.frames
                if (totalFrames <= 0) throw IllegalStateException("录音为空")
                val dataBytes = totalFrames * WavLayout.BYTES_PER_FRAME

                RandomAccessFile(outFile, "rw").use { out ->
                    out.setLength(WavLayout.HEADER_SIZE + dataBytes)
                    out.seek(0)
                    out.write(WavLayout.header(dataBytes))

                    val vocal = ShortArray(CHUNK)
                    val accompaniment = ShortArray(CHUNK)
                    val mixed = ShortArray(CHUNK)
                    var written = 0L
                    while (written < totalFrames) {
                        if (isCancelled()) {
                            outFile.delete()
                            throw InterruptedException("混音已取消")
                        }
                        val want = minOf(CHUNK.toLong(), totalFrames - written).toInt()
                        val got = input.read(vocal, want)
                        if (got <= 0) break
                        // 伴奏读完就只剩人声，不补静音——少一块静音比整首错位好。
                        val accGot = source.read(accompaniment, got)
                        // 复用缓冲区：上一块残留的样本必须清零，否则短读的尾部
                        // 会把人声叠上一块已经混过的旧数据（听感是随机的爆音）。
                        java.util.Arrays.fill(accompaniment, accGot.coerceAtLeast(0), got, 0)
                        PcmMixer.mixInto(
                            vocal = vocal,
                            accompaniment = accompaniment,
                            frames = got,
                            vocalGain = vocalGain,
                            accGain = accGain,
                            out = mixed,
                        )
                        out.seek(WavLayout.HEADER_SIZE + written * WavLayout.BYTES_PER_FRAME)
                        out.write(shortsToBytes(mixed, got))
                        written += got
                        onProgress((written.toFloat() / totalFrames).coerceIn(0f, 1f))
                    }
                    if (written == 0L) {
                        outFile.delete()
                        throw IllegalStateException("没有可混音的内容")
                    }
                    // 提前结束（伴奏比录音短）时把尾部预分配裁掉。
                    if (written < totalFrames) {
                        out.setLength(WavLayout.HEADER_SIZE + written * WavLayout.BYTES_PER_FRAME)
                        out.seek(0)
                        out.write(WavLayout.header(written * WavLayout.BYTES_PER_FRAME))
                    }
                    return mapOf(
                        "path" to outFile.path,
                        "durationMs" to (written * 1000L / WavLayout.SAMPLE_RATE).toInt(),
                        "bytes" to (WavLayout.HEADER_SIZE + written * WavLayout.BYTES_PER_FRAME),
                    )
                }
            }
        }

        private fun shortsToBytes(shorts: ShortArray, frames: Int): ByteArray {
            val bytes = ByteArray(frames * WavLayout.BYTES_PER_FRAME)
            ByteBuffer.wrap(bytes)
                .order(ByteOrder.LITTLE_ENDIAN)
                .asShortBuffer()
                .put(shorts, 0, frames)
            return bytes
        }
    }

    /**
     * 伴奏 PCM 源：`MediaExtractor` 解封装 → `MediaCodec` 解码 → 降混 + 重采样，
     * 对外只暴露「按 44.1k 单声道读出 N 帧」。
     *
     * 做成"拉"（read）而不是"推"（回调），是为了和录音文件的顺序读对齐：
     * 一次读一块人声、再读同样多帧的伴奏，两条时间轴天然同步，不需要额外的
     * 时间戳插值——录音本来就是按歌曲时间轴稀疏写出来的。
     */
    private class AccompanimentSource(path: String) : PcmSource {
        private val extractor = MediaExtractor()
        private var codec: MediaCodec? = null
        private var channels = 1
        private var sampleRate = WavLayout.SAMPLE_RATE
        private var encoding = AudioFormat.ENCODING_PCM_16BIT
        private var resampler: PcmMixer.LinearResampler? = null
        private var inputDone = false
        private var outputDone = false

        private var pending = ShortArray(0)
        private var pendingLen = 0
        private var pendingPos = 0
        private var mono = ShortArray(0)

        init {
            extractor.setDataSource(path)
            val track = (0 until extractor.trackCount).firstOrNull { i ->
                extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
                    ?.startsWith("audio/") == true
            } ?: throw IllegalStateException("伴奏里没有音频轨")
            extractor.selectTrack(track)
            val format = extractor.getTrackFormat(track)
            val mime = format.getString(MediaFormat.KEY_MIME)
                ?: throw IllegalStateException("伴奏轨道缺少 mime")
            val decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(format, null, null, 0)
            decoder.start()
            codec = decoder
            applyFormat(format)
        }

        override fun read(out: ShortArray, count: Int): Int {
            var filled = 0
            while (filled < count) {
                if (pendingPos >= pendingLen && !fillPending()) break
                val n = minOf(count - filled, pendingLen - pendingPos)
                System.arraycopy(pending, pendingPos, out, filled, n)
                pendingPos += n
                filled += n
            }
            return filled
        }

        /** 解一块，直到拿到有内容的 PCM 或到流尾。 */
        private fun fillPending(): Boolean {
            val decoder = codec ?: return false
            if (outputDone) return false
            val info = MediaCodec.BufferInfo()
            var guard = 0
            while (guard++ < 64) {
                if (!inputDone) {
                    val inIdx = decoder.dequeueInputBuffer(TIMEOUT_US)
                    if (inIdx >= 0) {
                        val buffer = decoder.getInputBuffer(inIdx)
                        if (buffer == null) {
                            inputDone = true
                        } else {
                            buffer.clear()
                            val size = extractor.readSampleData(buffer, 0)
                            if (size < 0) {
                                decoder.queueInputBuffer(
                                    inIdx, 0, 0, 0,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                inputDone = true
                            } else {
                                decoder.queueInputBuffer(inIdx, 0, size, extractor.sampleTime, 0)
                                extractor.advance()
                            }
                        }
                    }
                }

                val outIdx = decoder.dequeueOutputBuffer(info, TIMEOUT_US)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        applyFormat(decoder.outputFormat)
                    }

                    outIdx >= 0 -> {
                        if (info.size > 0) {
                            val buffer = decoder.getOutputBuffer(outIdx)
                            if (buffer != null) {
                                convert(buffer, info)
                            }
                        }
                        decoder.releaseOutputBuffer(outIdx, false)
                        val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                        if (eos) outputDone = true
                        if (pendingLen > 0) return true
                        if (eos) return false
                    }

                    else -> {
                        // INFO_TRY_AGAIN_LATER：继续下一轮，guard 兜底防死循环。
                    }
                }
            }
            return false
        }

        /** 解码输出 → 单声道 44.1k，放进 [pending] 等消费。 */
        private fun convert(buffer: ByteBuffer, info: MediaCodec.BufferInfo) {
            buffer.position(info.offset)
            buffer.limit(info.offset + info.size)
            val bytesPerSample = if (encoding == AudioFormat.ENCODING_PCM_FLOAT) 4 else 2
            val frameBytes = bytesPerSample * channels
            val frames = info.size / frameBytes
            if (frames <= 0) return

            if (mono.size < frames) mono = ShortArray(frames)
            if (encoding == AudioFormat.ENCODING_PCM_FLOAT) {
                val floats = buffer.order(ByteOrder.nativeOrder()).asFloatBuffer()
                val available = floats.remaining() / channels
                for (f in 0 until frames) {
                    var sum = 0f
                    if (f < available) {
                        for (c in 0 until channels) sum += floats.get(f * channels + c)
                        sum /= channels
                    }
                    mono[f] = (sum * Short.MAX_VALUE)
                        .toInt()
                        .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
                        .toShort()
                }
            } else {
                val shorts = buffer.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
                PcmMixer.downmixToMono(
                    interleaved = ShortArray(frames * channels).also {
                        shorts.get(it, 0, minOf(it.size, shorts.remaining()))
                    },
                    frames = frames,
                    channels = channels,
                    out = mono,
                )
            }

            val resampler = resampler
            if (resampler == null) {
                if (pending.size < frames) pending = ShortArray(frames)
                System.arraycopy(mono, 0, pending, 0, frames)
                pendingLen = frames
                pendingPos = 0
            } else {
                val capacity = resampler.maxOutputFor(frames)
                if (pending.size < capacity) pending = ShortArray(capacity)
                pendingLen = resampler.process(mono, frames, pending)
                pendingPos = 0
            }
        }

        private fun applyFormat(format: MediaFormat) {
            // 用 containsKey + 单参 getInteger：两参重载是 API 29 才有的，
            // 在 minSdk 21 的机器上会 NoSuchMethodError。
            channels = if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                format.getInteger(MediaFormat.KEY_CHANNEL_COUNT).coerceAtLeast(1)
            } else {
                1
            }
            sampleRate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                WavLayout.SAMPLE_RATE
            }
            encoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                format.getInteger(MediaFormat.KEY_PCM_ENCODING)
            } else {
                AudioFormat.ENCODING_PCM_16BIT
            }
            resampler = if (sampleRate == WavLayout.SAMPLE_RATE) {
                null
            } else {
                PcmMixer.LinearResampler(sampleRate, WavLayout.SAMPLE_RATE)
            }
        }

        override fun close() {
            try {
                codec?.stop()
            } catch (_: Exception) {
                // 未启动或已停止，忽略。
            }
            try {
                codec?.release()
            } catch (_: Exception) {
                // 忽略
            }
            codec = null
            try {
                extractor.release()
            } catch (_: Exception) {
                // 忽略
            }
        }

        companion object {
            private const val TIMEOUT_US = 10_000L
        }
    }
}
