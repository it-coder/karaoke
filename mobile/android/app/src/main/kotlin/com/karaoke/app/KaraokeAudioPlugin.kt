package com.karaoke.app

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.net.Uri
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackParameters
import androidx.media3.exoplayer.ExoPlayer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 手机端音频插件：伴奏 / 原唱双轨播放 + 麦克风采集。
 *
 * 播放底座是 media3 ExoPlayer，两个实例在 `load` 时一起 prepare：
 * - 伴奏走 `instrumental`，原唱走带伴奏的成品混音（`vocal`，见 ADR-010）；
 * - 切轨 = 取当前实例进度 → 暂停 → 对方 seekTo(pos) → 播放，
 *   另一实例保持已加载状态，下次切回直接 seek，不再重新解码；
 * - 不用 `setVolume(0)` 做静音切换：两个解码器同时跑会各自累加音频时钟偏差，
 *   切回来就不同步了。
 *
 * `getPosition` 直接读 ExoPlayer 的 `currentPosition`，是歌词高亮的唯一时间源。
 * 之前用 Dart 侧 `_positionMs += 16` 自增，实测整首漂移约 2 秒。
 *
 * 低延迟耳返（ADR-005）仍未实现：这里只保证播放与采集可用，
 * 采集侧音高仍是占位值（S4-08）。
 */
class KaraokeAudioPlugin(private val activity: Activity) : MethodChannel.MethodCallHandler {
    private var accompanimentPlayer: ExoPlayer? = null
    private var vocalPlayer: ExoPlayer? = null
    private var vocalEnabled = false

    private var recorder: android.media.AudioRecord? = null
    private var recordingThread: Thread? = null

    /**
     * 采集线程写、主线程读/清，必须同步。
     * 裸 `ArrayList` 在 `clear()` 与 `add()` 并发时会抛
     * `ConcurrentModificationException` 甚至写出空洞。
     */
    private val samples: MutableList<Map<String, Any>> =
        java.util.Collections.synchronizedList(mutableListOf())

    /** 起录点对应的**歌曲时间轴**位置（毫秒），由 [resetCapture] 重设。 */
    @Volatile
    private var captureBaseMs = 0

    /** 重基准之后已采样的帧数，用来把采样位置换算成时间戳。 */
    @Volatile
    private var captureFrames = 0L
    private var pendingRecordResult: MethodChannel.Result? = null
    private var pendingCaptureStartMs = 0

    companion object {
        private const val CHANNEL = "com.karaoke.app/audio"
        private const val REQ_RECORD_AUDIO = 1001
        private const val MAX_SAMPLES = 20000

        fun register(engine: FlutterEngine, activity: Activity): KaraokeAudioPlugin {
            val plugin = KaraokeAudioPlugin(activity)
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
            channel.setMethodCallHandler(plugin)
            return plugin
        }
    }

    /** 当前应该出声的实例。原唱缺失时永远回落到伴奏。 */
    private fun active(): ExoPlayer? =
        if (vocalEnabled && vocalPlayer != null) vocalPlayer else accompanimentPlayer

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQ_RECORD_AUDIO) return
        val pending = pendingRecordResult ?: return
        pendingRecordResult = null
        if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            startCaptureInternal(pendingCaptureStartMs, pending)
        } else {
            pending.error("MIC_PERMISSION_DENIED", "RECORD_AUDIO permission denied", null)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "load" -> load(call, result)
            "play" -> {
                // 从 0 起播；暂停后续播走 resume，两者语义分开，
                // 否则「暂停 → 继续」会被当成重头开始。
                val player = active()
                if (player == null) {
                    result.error("NOT_LOADED", "no track loaded", null)
                    return
                }
                player.seekTo(0)
                player.play()
                result.success(null)
            }
            "resume" -> { active()?.play(); result.success(null) }
            "pause" -> { active()?.pause(); result.success(null) }
            "seek" -> {
                val ms = (call.argument<Number>("positionMs") ?: 0).toLong()
                val player = active()
                if (player == null) {
                    result.error("NOT_LOADED", "no track loaded", null)
                    return
                }
                player.seekTo(ms.coerceAtLeast(0))
                result.success(null)
            }
            "setSpeed" -> {
                val speed = (call.argument<Number>("speed") ?: 1.0).toFloat()
                val params = if (speed == 1.0f) {
                    PlaybackParameters.DEFAULT
                } else {
                    // 第二参数是 pitch，固定 1.0 = 变速不变调（S4-06）。
                    PlaybackParameters(speed, 1.0f)
                }
                listOfNotNull(accompanimentPlayer, vocalPlayer)
                    .forEach { it.playbackParameters = params }
                result.success(null)
            }
            "setVocalEnabled" -> {
                val on = call.argument<Boolean>("enabled") ?: false
                if (on == vocalEnabled) {
                    result.success(null)
                    return
                }
                if (on && vocalPlayer == null) {
                    result.error("NO_VOCAL_TRACK", "package has no vocal track", null)
                    return
                }
                switchTrack(on)
                result.success(null)
            }
            "getPosition" -> result.success((active()?.currentPosition ?: 0L).coerceAtLeast(0L))
            "isPlaying" -> result.success(active()?.isPlaying ?: false)
            "release" -> {
                releasePlayers()
                result.success(null)
            }
            "startCapture" -> {
                val startMs = (call.argument<Number>("songPositionMs") ?: 0).toInt()
                startCapture(startMs, result)
            }
            "resetCapture" -> {
                // 暂停续播、跳转后把采样时间轴的基准挪到当前歌曲位置。
                // 只清表 + 改基准，不重开录音设备（省 100–300ms 起录延迟）。
                val startMs = (call.argument<Number>("songPositionMs") ?: 0).toInt()
                resetCapture(startMs)
                result.success(null)
            }
            "stopCapture" -> stopCapture(result)
            "readPitchSamples" -> {
                // TODO(ADR-005/006): 端侧音高提取（YIN）尚未实现，midi 仍是占位值。
                // 但 time_ms 已经和歌曲时间轴同源（见 startCaptureInternal）。
                //
                // 支持只取增量（sinceMs）：演唱中每秒都要算一次实时分，
                // 整首搬上万个 Map 过通道会让 CPU 出现明显尖峰。
                val since = call.argument<Number>("sinceMs")?.toInt()
                synchronized(samples) {
                    val payload = if (since == null) {
                        samples.toList()
                    } else {
                        samples.filter { (it["time_ms"] as Int) > since }
                    }
                    result.success(payload)
                }
            }
            else -> result.notImplemented()
        }
    }

    // ---- 播放 ---------------------------------------------------------------

    private fun buildPlayer(): ExoPlayer =
        ExoPlayer.Builder(activity).build().apply {
            setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(C.USAGE_MEDIA)
                    .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                    .build(),
                /* handleAudioFocus = */ true,
            )
            setHandleAudioBecomingNoisy(true)
        }

    private fun load(call: MethodCall, result: MethodChannel.Result) {
        val accompanimentPath = call.argument<String>("accompaniment")
        val vocalPath = call.argument<String>("vocal")
        if (accompanimentPath == null) {
            result.error("NO_PATH", "missing accompaniment path", null)
            return
        }
        try {
            releasePlayers()
            accompanimentPlayer = buildPlayer().apply {
                setMediaItem(MediaItem.fromUri(Uri.fromFile(File(accompanimentPath))))
                prepare()
            }
            // prepare() 是异步的：ExoPlayer 在内部加载线程解码，
            // 主线程立刻返回，页面首帧不再被 15MB FLAC 卡住。
            if (vocalPath != null) {
                vocalPlayer = buildPlayer().apply {
                    setMediaItem(MediaItem.fromUri(Uri.fromFile(File(vocalPath))))
                    prepare()
                }
            }
            vocalEnabled = false
            result.success(mapOf("hasVocal" to (vocalPlayer != null)))
        } catch (e: Exception) {
            releasePlayers()
            result.error("LOAD_FAILED", e.message, null)
        }
    }

    /**
     * 切轨：把当前实例的进度交给另一个实例。
     *
     * AAC / FLAC 的 seek 落点误差在几十毫秒内，两轨本来就是同一母带导出的
     * （打包器已校验时长差 ≤100ms），听感上只有一次极短的静默。
     */
    private fun switchTrack(toVocal: Boolean) {
        val from = active()
        if (from == null) {
            vocalEnabled = toVocal
            return
        }
        val position = from.currentPosition
        val wasPlaying = from.isPlaying
        from.pause()

        val to = if (toVocal) vocalPlayer else accompanimentPlayer
        if (to == null) return
        to.seekTo(position.coerceAtLeast(0))
        if (wasPlaying) to.play()
        vocalEnabled = toVocal
    }

    private fun releasePlayers() {
        accompanimentPlayer?.release()
        accompanimentPlayer = null
        vocalPlayer?.release()
        vocalPlayer = null
        vocalEnabled = false
    }

    // ---- 采集 ---------------------------------------------------------------

    private fun startCapture(songPositionMs: Int, result: MethodChannel.Result) {
        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            pendingRecordResult = result
            pendingCaptureStartMs = songPositionMs
            activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_RECORD_AUDIO)
            return
        }
        startCaptureInternal(songPositionMs, result)
    }

    /**
     * 采集时间戳以**歌曲时间轴**为基准，而不是「录音开始后的相对时间」。
     *
     * 之前固定从 0 计，伴奏播到 40 秒才开始录音，采样时间戳仍是 0，
     * 歌词与采样整体错位（S4-07）。现在由调用方传入起录点的歌曲进度。
     *
     * 时间戳按**累计采样帧数**换算，不看挂钟：早先的写法把「本次 read 的时长」
     * 与「挂钟流逝」相加，两段时间本来就是同一段，等于以约 2 倍速前进，
     * 评分窗口会整体对不上。
     */
    private fun startCaptureInternal(songPositionMs: Int, result: MethodChannel.Result) {
        stopCaptureInternal()
        try {
            val rate = 44100
            // getMinBufferSize 返回的是**字节数**，读到 ShortArray 里要除以 2，
            // 否则每次多读一倍，时间戳的量化误差也跟着放大。
            val bufferBytes = android.media.AudioRecord.getMinBufferSize(
                rate,
                android.media.AudioFormat.CHANNEL_IN_MONO,
                android.media.AudioFormat.ENCODING_PCM_16BIT,
            )
            val record = android.media.AudioRecord(
                android.media.MediaRecorder.AudioSource.MIC,
                rate,
                android.media.AudioFormat.CHANNEL_IN_MONO,
                android.media.AudioFormat.ENCODING_PCM_16BIT,
                bufferBytes,
            )
            record.startRecording()
            recorder = record
            synchronized(samples) { samples.clear() }
            captureBaseMs = songPositionMs
            captureFrames = 0L

            recordingThread = Thread {
                val data = ShortArray((bufferBytes / 2).coerceAtLeast(1024))
                while (recorder?.recordingState == android.media.AudioRecord.RECORDSTATE_RECORDING) {
                    val read = record.read(data, 0, data.size)
                    if (read <= 0) continue
                    val consumed = captureFrames
                    captureFrames = consumed + read
                    // 取这一块缓冲的中点作为它的时间戳，比用块首或块尾少半个缓冲的偏差。
                    val offsetMs = (consumed + read / 2) * 1000L / rate
                    samples.add(mapOf("time_ms" to (captureBaseMs + offsetMs).toInt(), "midi" to 60))
                    if (samples.size > MAX_SAMPLES) {
                        synchronized(samples) { if (samples.isNotEmpty()) samples.removeAt(0) }
                    }
                }
            }.also { it.start() }
            result.success(null)
        } catch (e: Exception) {
            stopCaptureInternal()
            result.error("MIC_FAILED", e.message, null)
        }
    }

    /**
     * 把采样时间轴的基准挪到 `songPositionMs`，并清空已采样本。
     *
     * 暂停期间录音设备无法跟随音频一起停（停了再开有 100–300ms 起录延迟），
     * 所以续播时用这个把基准对齐回歌曲位置，把暂停期间采到的脏数据丢掉。
     */
    private fun resetCapture(songPositionMs: Int) {
        synchronized(samples) { samples.clear() }
        captureFrames = 0L
        captureBaseMs = songPositionMs
    }

    private fun stopCapture(result: MethodChannel.Result) {
        stopCaptureInternal()
        result.success(null)
    }

    private fun stopCaptureInternal() {
        try {
            recorder?.stop()
        } catch (_: IllegalStateException) {
            // 未 start 就 stop 会抛，忽略即可。
        }
        recorder?.release()
        recorder = null
        recordingThread = null
    }

    /** Activity 销毁时释放，避免 ExoPlayer 持有解码器泄漏。 */
    fun dispose() {
        stopCaptureInternal()
        releasePlayers()
    }
}
