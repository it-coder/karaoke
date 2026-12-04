package com.karaoke.app

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteOrder
import kotlin.math.abs

/**
 * 把混音产出的 WAV 编成 AAC，封装成 `.m4a`（P1b）。
 *
 * 体积从 5.3MB/分钟降到约 0.7MB/分钟（96kbps 单声道）。动机不只是省空间：
 * 5 分钟的歌留一条 26MB 的 WAV 在缓存里，用户点"保存"时就得复制这 26MB。
 *
 * 这条链路最大的问题是**失败是静默的**。编码器配置错、输入缓冲喂不满、没送
 * EOS，都不会抛异常：文件照样生成，只是时长少几百毫秒、或者干脆 0 字节。所以
 * 这里编完必须回读一遍时长，对不上就当失败——宁可退回 WAV，也不能把一条被
 * 截断的成品交给用户（那种错用户只会觉得"我唱的时候明明没停"）。
 */
internal object AacEncoder {

    /** 96kbps 单声道：人声为主的素材在这个码率下听不出压缩痕迹。 */
    private const val BIT_RATE = 96_000

    private const val TIMEOUT_US = 10_000L

    /** 一次读多少帧（≈186ms），与混音循环保持一致。 */
    private const val READ_CHUNK = 8192

    /** 允许的时长误差：编码器按 1024 帧一块对齐，几十毫秒出入是正常的。 */
    private const val DURATION_TOLERANCE_MS = 200

    /** 连续多少次既没喂进也没吐出东西就判定卡死（2000 × 10ms ≈ 20s）。 */
    private const val STALL_LIMIT = 2000

    /**
     * @param onProgress 0..1，在调用线程回调
     * @return `{path, durationMs, bytes, format}`；失败时抛异常且不留残留文件
     */
    fun encode(
        wav: File,
        outFile: File,
        onProgress: (Float) -> Unit = {},
        isCancelled: () -> Boolean = { false },
    ): Map<String, Any> {
        WavReader(wav).use { reader ->
            val totalFrames = reader.frames
            if (totalFrames <= 0) throw IllegalStateException("没有可编码的内容")
            val expectedMs = (totalFrames * 1000L / WavLayout.SAMPLE_RATE).toInt()

            val format = MediaFormat.createAudioFormat(
                MediaFormat.MIMETYPE_AUDIO_AAC,
                WavLayout.SAMPLE_RATE,
                1,
            ).apply {
                setInteger(
                    MediaFormat.KEY_AAC_PROFILE,
                    MediaCodecInfo.CodecProfileLevel.AACObjectLC,
                )
                setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, READ_CHUNK * WavLayout.BYTES_PER_FRAME)
            }

            val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            val muxer = MediaMuxer(outFile.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var codecStarted = false
            var muxStarted = false
            var muxerReleased = false
            var ok = false
            try {
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec.start()
                codecStarted = true

                val pcm = ShortArray(READ_CHUNK)
                val info = MediaCodec.BufferInfo()
                var trackIndex = -1
                var bufLen = 0
                var bufOffset = 0
                var queuedFrames = 0L
                var eosQueued = false
                var outputDone = false
                var stalled = 0

                while (!outputDone) {
                    if (isCancelled()) throw InterruptedException("混音已取消")
                    var progressed = false

                    // 1) 送输入：块读满后按输入缓冲容量分次送入。
                    if (!eosQueued && bufOffset >= bufLen) {
                        val want = AacFeed.readSize(totalFrames - queuedFrames, READ_CHUNK)
                        bufLen = if (want > 0) reader.read(pcm, want) else 0
                        bufOffset = 0
                        if (bufLen <= 0) {
                            val idx = codec.dequeueInputBuffer(TIMEOUT_US)
                            if (idx >= 0) {
                                // EOS 的时间戳取"已送帧数"，与最后一块首尾相接。
                                codec.queueInputBuffer(
                                    idx,
                                    0,
                                    0,
                                    AacFeed.ptsUs(queuedFrames),
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                eosQueued = true
                                progressed = true
                            }
                        }
                    } else if (!eosQueued) {
                        val idx = codec.dequeueInputBuffer(TIMEOUT_US)
                        if (idx >= 0) {
                            val buffer = codec.getInputBuffer(idx)
                                ?: throw IllegalStateException("编码器输入缓冲为空")
                            buffer.clear()
                            val cap = AacFeed.capacityFrames(buffer.capacity())
                            val n = minOf(cap, bufLen - bufOffset)
                            buffer.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
                                .put(pcm, bufOffset, n)
                            codec.queueInputBuffer(
                                idx,
                                0,
                                n * WavLayout.BYTES_PER_FRAME,
                                AacFeed.ptsUs(queuedFrames),
                                0,
                            )
                            bufOffset += n
                            queuedFrames += n
                            onProgress((queuedFrames.toFloat() / totalFrames).coerceIn(0f, 1f))
                            progressed = true
                        }
                    }

                    // 2) 收输出：格式一变就先加轨再 start，否则 writeSampleData 会抛。
                    val outIdx = codec.dequeueOutputBuffer(info, TIMEOUT_US)
                    when {
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            trackIndex = muxer.addTrack(codec.outputFormat)
                            muxer.start()
                            muxStarted = true
                            progressed = true
                        }

                        outIdx >= 0 -> {
                            // 必须跳过 CODEC_CONFIG：那是 AudioSpecificConfig（2 字节），
                            // 已经由 addTrack(outputFormat) 写进 csd-0 了。当成普通帧写进
                            // mdat 会变成"1 帧 2 字节"的伪样本——解码器读到它就报
                            // Input buffer exhausted，而且它白占 1024 帧的时长（23ms）。
                            // 模拟器的软件编码器不吐这个样本，华为/麒麟的硬件编码器会吐，
                            // 所以这个问题只在真机上暴露。
                            val isConfig =
                                info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                            if (info.size > 0 && muxStarted && !isConfig) {
                                val out = codec.getOutputBuffer(outIdx)
                                    ?: throw IllegalStateException("编码器输出缓冲为空")
                                muxer.writeSampleData(trackIndex, out, info)
                            }
                            codec.releaseOutputBuffer(outIdx, false)
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                                outputDone = true
                            }
                            progressed = true
                        }
                    }

                    if (!progressed) {
                        if (++stalled > STALL_LIMIT) {
                            throw IllegalStateException("编码器无响应（已送入 $queuedFrames 帧）")
                        }
                    } else {
                        stalled = 0
                    }
                }

                if (!muxStarted) throw IllegalStateException("编码器没有输出音频轨")
                // 有输出帧却没有 EOS 时 muxer 里可能缺尾块，stop 会抛——让它抛，
                // 上层会退回 WAV。
                muxer.stop()
                muxerReleased = true
                muxer.release()
                ok = true

                val actualMs = durationMsOf(outFile)
                if (actualMs < 0 || abs(actualMs - expectedMs) > DURATION_TOLERANCE_MS) {
                    ok = false
                    throw IllegalStateException(
                        "编码时长不符：期望 ${expectedMs}ms，实际 ${actualMs}ms",
                    )
                }
                onProgress(1f)
                return mapOf(
                    "path" to outFile.path,
                    "durationMs" to actualMs,
                    "bytes" to outFile.length(),
                    "format" to "m4a",
                )
            } finally {
                if (codecStarted) {
                    try {
                        codec.stop()
                    } catch (_: Exception) {
                        // 未启动或已停止，忽略。
                    }
                }
                try {
                    codec.release()
                } catch (_: Exception) {
                    // 忽略
                }
                if (!muxerReleased) {
                    try {
                        muxer.release()
                    } catch (_: Exception) {
                        // 忽略
                    }
                }
                // 失败就删干净：0 字节的 m4a 留在缓存里，下次会被人当成成品打开。
                if (!ok) outFile.delete()
            }
        }
    }

    /** 回读封装后的时长（毫秒），读不到返回 -1。 */
    private fun durationMsOf(file: File): Int {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(file.path)
            for (i in 0 until extractor.trackCount) {
                val track = extractor.getTrackFormat(i)
                val mime = track.getString(MediaFormat.KEY_MIME) ?: continue
                if (!mime.startsWith("audio/")) continue
                if (!track.containsKey(MediaFormat.KEY_DURATION)) continue
                return (track.getLong(MediaFormat.KEY_DURATION) / 1000L).toInt()
            }
            return -1
        } catch (_: Exception) {
            return -1
        } finally {
            try {
                extractor.release()
            } catch (_: Exception) {
                // 忽略
            }
        }
    }
}
