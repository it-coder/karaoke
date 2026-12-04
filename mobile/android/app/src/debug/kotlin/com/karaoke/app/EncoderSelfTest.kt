package com.karaoke.app

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.sin

/**
 * 编码器自检（仅 debug 变体，不进 release）。
 *
 * `MediaCodec` 只能在设备上跑，而它失败是**静默**的（文件生成但时长不对）。单元
 * 测试锁不住这一段，只能真机跑一遍。这里不依赖 Activity：用 `app_process` 把
 * APK 当 classpath 执行本类的 main 即可，省得为了一个断言去驱动整套 UI。
 *
 * ```
 * adb shell CLASSPATH=$(adb shell pm path com.karaoke.karaoke_mobile | cut -d: -f2 | tr -d '\r') \
 *   app_process /system/bin com.karaoke.app.EncoderSelfTest /data/local/tmp/selftest.m4a
 * ```
 */
object EncoderSelfTest {

    private const val SECONDS = 3

    @JvmStatic
    fun main(args: Array<String>) {
        val out = File(args.firstOrNull() ?: "/data/local/tmp/karaoke_selftest.m4a")
        val wav = File(out.parentFile, "karaoke_selftest.wav")
        try {
            val frames = WavLayout.SAMPLE_RATE * SECONDS
            writeSine(wav, frames)

            val started = System.currentTimeMillis()
            val result = AacEncoder.encode(wav, out)
            val elapsed = System.currentTimeMillis() - started

            val expectedMs = frames * 1000L / WavLayout.SAMPLE_RATE
            val durationMs = result["durationMs"] as Int
            val bytes = result["bytes"] as Long
            println(
                "SELFTEST encode ok: expected=${expectedMs}ms actual=${durationMs}ms " +
                    "bytes=$bytes ratio=${"%.2f".format(bytes.toDouble() / wav.length())} " +
                    "elapsed=${elapsed}ms",
            )

            // 再当普通媒体文件打开一次：能选轨、能读出时长，才算真的可播。
            val extractor = MediaExtractor()
            try {
                extractor.setDataSource(out.path)
                var audioTrack = -1
                for (i in 0 until extractor.trackCount) {
                    val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
                    println("SELFTEST track[$i] mime=$mime")
                    if (mime?.startsWith("audio/") == true) audioTrack = i
                }
                check(audioTrack >= 0) { "封装里没有音频轨" }
                extractor.selectTrack(audioTrack)
                val format = extractor.getTrackFormat(audioTrack)
                val trackMs = format.getLong(MediaFormat.KEY_DURATION) / 1000
                var samples = 0
                var minSample = Long.MAX_VALUE
                while (extractor.sampleTime >= 0 && samples < 2000) {
                    val size = extractor.sampleSize
                    if (size in 1L until minSample) minSample = size
                    samples++
                    extractor.advance()
                }
                println(
                    "SELFTEST readback ok: trackDuration=${trackMs}ms samples=$samples " +
                        "minSample=${minSample}B",
                )
                // 最小的合法 AAC-LC 帧也在几十字节量级。出现个位数样本说明有
                // CODEC_CONFIG 被当成普通帧写进了 mdat：解码器会在那一帧报
                // "Input buffer exhausted"，并且白占 1024 帧时长。
                check(minSample >= 100) {
                    "封装里有 ${minSample}B 的伪样本（CODEC_CONFIG 没被跳过）"
                }
                // AAC 编码器会在开头塞一段 priming 静音（解码器本该按 edit list
                // 丢掉，Android 的封装不一定写）。量一下它有多长：这段错位在
                // "只听录音"时听不出来，但将来做视频作品时会变成音画不同步。
                println("SELFTEST leadingSilence=${leadingSilenceMs(out)}ms")
            } finally {
                extractor.release()
            }

            val wavBytes = wav.length()
            println(
                "SELFTEST PASS wav=${wavBytes}B(${"%.1f".format(wavBytes / 1024.0 / 1024.0)}MB) " +
                    "m4a=${bytes}B(${"%.1f".format(bytes / 1024.0 / 1024.0)}MB)",
            )

            mixEndToEnd(out.parentFile)
        } catch (e: Throwable) {
            println("SELFTEST FAIL ${e::class.java.simpleName}: ${e.message}")
            e.printStackTrace()
        } finally {
            wav.delete()
            // 自检产物留在原地供人工试听，用完手动删。
        }
    }

    /**
     * 端到端：真伴奏文件（AAC）→ MediaExtractor/MediaCodec 解码 → 与人声相加 →
     * 编码成 m4a。这段是 P1 的完整链路，只有 `OfflineMixer` 的伴奏源需要真机。
     *
     * 用两个不同频率的正弦代替伴奏与人声：拉回主机后能直接用频谱确认"两轨都
     * 混进去了"，比听感可靠。
     */
    private fun mixEndToEnd(dir: File) {
        val accWav = File(dir, "selftest_acc.wav")
        val accM4a = File(dir, "selftest_acc.m4a")
        val recWav = File(dir, "selftest_rec.wav")
        val seconds = 4
        try {
            writeSine(accWav, WavLayout.SAMPLE_RATE * seconds, 220.0)
            AacEncoder.encode(accWav, accM4a)
            writeSine(recWav, WavLayout.SAMPLE_RATE * seconds, 660.0)

            val progress = ArrayList<Float>()
            val started = System.currentTimeMillis()
            val result = OfflineMixer(dir).mix(
                recordingPath = recWav.path,
                accompanimentPath = accM4a.path,
                onProgress = { progress.add(it) },
            )
            val elapsed = System.currentTimeMillis() - started
            val path = result["path"] as String
            println(
                "SELFTEST mix ok: format=${result["format"]} " +
                    "duration=${result["durationMs"]}ms bytes=${result["bytes"]} " +
                    "progress=${progress.size}次/${progress.lastOrNull()} " +
                    "elapsed=${elapsed}ms out=$path",
            )
            check(result["format"] == "m4a") { "没有编成 m4a：${result["warning"]}" }
            check(progress.last() == 1f) { "进度没有走到 1：${progress.lastOrNull()}" }
        } finally {
            accWav.delete()
            accM4a.delete()
            recWav.delete()
        }
    }

    /**
     * 解码开头，返回"第一个明显有声音的样本"之前的毫秒数。
     *
     * AAC 编码器会在开头塞一段 priming 静音，容器里是实打实的时长。只听录音
     * 时听不出来，但将来做视频作品就会变成音画不同步，所以这里量出来记进文档。
     */
    private fun leadingSilenceMs(file: File): Int {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(file.path)
            var track = -1
            for (i in 0 until extractor.trackCount) {
                val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
                if (mime?.startsWith("audio/") == true) {
                    track = i
                    break
                }
            }
            if (track < 0) return -1
            extractor.selectTrack(track)
            val format = extractor.getTrackFormat(track)
            val decoder = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            codec = decoder
            decoder.configure(format, null, null, 0)
            decoder.start()

            val info = MediaCodec.BufferInfo()
            var channels = 1
            var sampleRate = WavLayout.SAMPLE_RATE
            var framesSeen = 0L
            var inputDone = false
            var guard = 0
            while (guard++ < 5000) {
                if (!inputDone) {
                    val inIdx = decoder.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val buffer = decoder.getInputBuffer(inIdx)!!
                        buffer.clear()
                        val size = extractor.readSampleData(buffer, 0)
                        if (size < 0) {
                            decoder.queueInputBuffer(
                                inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputDone = true
                        } else {
                            decoder.queueInputBuffer(inIdx, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val outIdx = decoder.dequeueOutputBuffer(info, 10_000)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val out = decoder.outputFormat
                        channels = out.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        sampleRate = out.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    }

                    outIdx >= 0 -> {
                        if (info.size > 0) {
                            val buffer = decoder.getOutputBuffer(outIdx)!!
                            buffer.position(info.offset)
                            buffer.limit(info.offset + info.size)
                            val hit = firstLoudFrame(buffer, channels)
                            decoder.releaseOutputBuffer(outIdx, false)
                            if (hit >= 0) {
                                return ((framesSeen + hit) * 1000L / sampleRate).toInt()
                            }
                            framesSeen += info.size / (channels * 2)
                        } else {
                            decoder.releaseOutputBuffer(outIdx, false)
                        }
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return -1
                    }
                }
            }
            return -1
        } finally {
            try {
                codec?.stop()
            } catch (_: Exception) {
                // 忽略
            }
            try {
                codec?.release()
            } catch (_: Exception) {
                // 忽略
            }
            extractor.release()
        }
    }

    /**
     * 在解码块里找第一个超过阈值（约 3% 满幅）的样本，返回帧内偏移；没有则 -1。
     *
     * 只按 16bit 读：AAC 解码器默认输出 16bit（要 FLOAT 得显式请求），自检够用。
     */
    private fun firstLoudFrame(buffer: ByteBuffer, channels: Int): Int {
        val shorts = buffer.order(ByteOrder.nativeOrder()).asShortBuffer()
        val frames = shorts.remaining() / channels
        for (f in 0 until frames) {
            if (kotlin.math.abs(shorts.get(f * channels).toInt()) > 1000) return f
        }
        return -1
    }

    /** 单频正弦，音量 0.3，避免削波影响码率观察。 */
    private fun writeSine(file: File, frames: Int, hz: Double = 440.0) {
        val dataBytes = frames.toLong() * WavLayout.BYTES_PER_FRAME
        RandomAccessFile(file, "rw").use { raf ->
            raf.setLength(WavLayout.HEADER_SIZE + dataBytes)
            raf.seek(0)
            raf.write(WavLayout.header(dataBytes))
            val bytes = ByteArray(dataBytes.toInt())
            val shorts = ByteBuffer.wrap(bytes)
                .order(ByteOrder.LITTLE_ENDIAN)
                .asShortBuffer()
            for (i in 0 until frames) {
                val v = sin(2 * PI * hz * i / WavLayout.SAMPLE_RATE) * 0.3 * Short.MAX_VALUE
                shorts.put(i, v.toInt().toShort())
            }
            raf.seek(WavLayout.HEADER_SIZE.toLong())
            raf.write(bytes)
        }
    }
}
