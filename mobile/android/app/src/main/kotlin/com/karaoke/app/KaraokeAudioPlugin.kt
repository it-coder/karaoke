package com.karaoke.app

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.net.Uri
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder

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

    /** 试听用的第三个实例，与伴奏 / 原唱完全隔离：试听时那两轨是暂停的。 */
    private var reviewPlayer: ExoPlayer? = null

    /**
     * 录音落盘（P0）。
     *
     * 采集线程唯一写者，`stopCapture` 会在主线程关文件，故共用一把锁。
     * 文件按整首时长预分配，没唱到的区间天然是 0（静音）。
     */
    private val recordLock = Any()
    private var recordFile: RandomAccessFile? = null
    private var recordPath: String? = null
    private var recordDataBytes = 0L

    /** 已写入的最大结束位置（相对数据区首字节）。提前结束时据此截断，避免长尾静音。 */
    private var recordWrittenEnd = 0L

    /** 超出预分配长度说明包里的 duration 偏小，记一笔供上层提示。 */
    @Volatile
    private var recordTruncated = false

    /** 暂停期间采集线程继续读设备（保持热机），但丢弃数据、不写文件。 */
    @Volatile
    private var capturePaused = false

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

    /** 反向调用（混音进度 / 完成）要用同一个通道。 */
    private var channel: MethodChannel? = null

    /** 离线混音线程（P1）。同一时刻只允许跑一个。 */
    private var mixThread: Thread? = null

    @Volatile
    private var mixCancelled = false

    companion object {
        private const val CHANNEL = "com.karaoke.app/audio"
        private const val REQ_RECORD_AUDIO = 1001
        private const val MAX_SAMPLES = 20000

        fun register(engine: FlutterEngine, activity: Activity): KaraokeAudioPlugin {
            val plugin = KaraokeAudioPlugin(activity)
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
            channel.setMethodCallHandler(plugin)
            plugin.channel = channel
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
            "beginRecording" -> {
                val startMs = (call.argument<Number>("songPositionMs") ?: 0).toInt()
                val durationMs = (call.argument<Number>("durationMs") ?: 0).toInt()
                beginRecording(startMs, durationMs, result)
            }
            "setCapturePaused" -> {
                capturePaused = call.argument<Boolean>("paused") ?: false
                result.success(null)
            }
            "stopCapture" -> stopCapture(result)
            // ---- 试听（P0.5）-------------------------------------------------
            "openReview" -> {
                val path = call.argument<String>("path")
                if (path == null) {
                    result.error("NO_PATH", "missing recording path", null)
                    return
                }
                try {
                    releaseReview()
                    reviewPlayer = buildPlayer().apply {
                        setMediaItem(MediaItem.fromUri(Uri.fromFile(File(path))))
                        prepare()
                    }
                    result.success(null)
                } catch (e: Exception) {
                    releaseReview()
                    result.error("REVIEW_FAILED", e.message, null)
                }
            }
            "reviewPlay" -> {
                val player = reviewPlayer
                if (player == null) {
                    result.error("NO_REVIEW", "no recording opened", null)
                    return
                }
                // 播完之后再点播放，从头开始，而不是停在末尾不动。
                if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
                player.play()
                result.success(null)
            }
            "reviewPause" -> {
                reviewPlayer?.pause()
                result.success(null)
            }
            "reviewSeek" -> {
                val ms = (call.argument<Number>("positionMs") ?: 0).toLong()
                reviewPlayer?.seekTo(ms.coerceAtLeast(0))
                result.success(null)
            }
            "reviewSnapshot" -> {
                val player = reviewPlayer
                result.success(
                    mapOf(
                        "positionMs" to (player?.currentPosition ?: 0L).coerceAtLeast(0L),
                        "playing" to (player?.isPlaying ?: false),
                        "ended" to (player?.playbackState == Player.STATE_ENDED),
                    ),
                )
            }
            "closeReview" -> {
                releaseReview()
                result.success(null)
            }
            // ---- 离线混音（P1）-----------------------------------------------
            "startMix" -> {
                val recording = call.argument<String>("recording")
                val accompaniment = call.argument<String>("accompaniment")
                val token = (call.argument<Number>("token") ?: 0).toInt()
                startMix(recording, accompaniment, token, result)
            }
            "cancelMix" -> {
                mixCancelled = true
                result.success(null)
            }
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
        // 上一次录音若没被取走（换歌、异常中断），这里连带删掉，避免缓存目录堆积。
        stopCaptureInternal()?.let { stale ->
            (stale["path"] as? String)?.takeIf { it.isNotEmpty() }?.let { File(it).delete() }
        }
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
                    val baseMs = captureBaseMs
                    // 取这一块缓冲的中点作为它的时间戳，比用块首或块尾少半个缓冲的偏差。
                    val offsetMs = (consumed + read / 2) * 1000L / rate
                    samples.add(mapOf("time_ms" to (baseMs + offsetMs).toInt(), "midi" to 60))
                    if (samples.size > MAX_SAMPLES) {
                        synchronized(samples) { if (samples.isNotEmpty()) samples.removeAt(0) }
                    }
                    // 暂停期间设备照读（保持热机），但这一块不进文件。
                    if (!capturePaused) writePcm(consumed, baseMs, data, read)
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
     *
     * 录音文件不需要额外处理：写位置由「基准 + 帧数」算出，基准一挪，
     * 后续数据自然写到新的歌曲位置上，不会在文件里留下错位的片段。
     */
    private fun resetCapture(songPositionMs: Int) {
        synchronized(samples) { samples.clear() }
        captureFrames = 0L
        captureBaseMs = songPositionMs
        capturePaused = false
    }

    /**
     * 按歌曲时间轴把一块 PCM 稀疏写进预分配的 WAV。
     *
     * 不做拼接：写偏移 = 歌曲位置换算的字节数，暂停续播 / 中途起录 / 跳转
     * 都只是换一个基准，文件里不会出现"接缝"。
     */
    private fun writePcm(framesSoFar: Long, baseMs: Int, data: ShortArray, count: Int) {
        val bytes = ByteArray(count * WavLayout.BYTES_PER_FRAME)
        ByteBuffer.wrap(bytes)
            .order(ByteOrder.LITTLE_ENDIAN)
            .asShortBuffer()
            .put(data, 0, count)
        synchronized(recordLock) {
            val file = recordFile ?: return
            val abs = WavLayout.frameOffsetBytes(baseMs, framesSoFar)
            val dataOffset = abs - WavLayout.HEADER_SIZE
            if (dataOffset < 0) return
            try {
                if (dataOffset + bytes.size > recordDataBytes) {
                    // 包里的 duration 比实际音频短：只写放得下的部分，并让上层提示。
                    recordTruncated = true
                    val room = (recordDataBytes - dataOffset).toInt()
                    if (room <= 0) return
                    file.seek(abs)
                    file.write(bytes, 0, room)
                    recordWrittenEnd = maxOf(recordWrittenEnd, dataOffset + room)
                    return
                }
                file.seek(abs)
                file.write(bytes)
                recordWrittenEnd = maxOf(recordWrittenEnd, dataOffset + bytes.size)
            } catch (e: Exception) {
                // 单块写失败不该让整首歌崩掉：放弃落盘，评分与歌词照常。
                recordTruncated = true
            }
        }
    }

    /**
     * 开始落盘。只建文件、不动录音设备——设备在 [startCapture] 时就已打开，
     * 倒数期间录到的是环境声，不该写进成品。
     */
    private fun beginRecording(songPositionMs: Int, durationMs: Int, result: MethodChannel.Result) {
        var path: String? = null
        var error: String? = null
        synchronized(recordLock) {
            closeRecordFile()
            try {
                val dir = File(activity.cacheDir, "recordings")
                if (!dir.exists() && !dir.mkdirs()) {
                    error = "无法创建录音目录：${dir.path}"
                } else {
                    val file = File(dir, "rec_${System.currentTimeMillis()}.wav")
                    // duration 缺失时按 5 分钟兜底；写超了会被截断而不是越界。
                    val dataBytes =
                        WavLayout.dataBytes(if (durationMs > 0) durationMs else 300_000)
                    val raf = RandomAccessFile(file, "rw")
                    raf.setLength(WavLayout.HEADER_SIZE + dataBytes)
                    raf.seek(0)
                    raf.write(WavLayout.header(dataBytes))
                    recordFile = raf
                    recordPath = file.path
                    recordDataBytes = dataBytes
                    recordWrittenEnd = 0
                    recordTruncated = false
                    capturePaused = false
                    captureBaseMs = songPositionMs
                    captureFrames = 0L
                    synchronized(samples) { samples.clear() }
                    path = file.path
                }
            } catch (e: Exception) {
                error = e.message ?: "录音文件创建失败"
            }
        }
        if (path == null) {
            result.error("RECORD_FAILED", error, null)
        } else {
            result.success(path)
        }
    }

    private fun closeRecordFile() {
        try {
            recordFile?.close()
        } catch (_: Exception) {
            // 已经关过或磁盘异常，忽略。
        }
        recordFile = null
    }

    private fun stopCapture(result: MethodChannel.Result) {
        result.success(stopCaptureInternal())
    }

    /**
     * 停止采集并收尾录音文件。
     *
     * @return 有录音时返回 `{path, durationMs, bytes, truncated}`，否则 null。
     */
    private fun stopCaptureInternal(): Map<String, Any>? {
        capturePaused = true
        try {
            recorder?.stop()
        } catch (_: IllegalStateException) {
            // 未 start 就 stop 会抛，忽略即可。
        }
        recorder?.release()
        recorder = null
        val thread = recordingThread
        recordingThread = null
        if (thread != null && thread !== Thread.currentThread()) {
            // 等它退出循环再关文件，避免关掉之后还有一块在写。
            try {
                thread.join(400)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }

        var info: Map<String, Any>? = null
        synchronized(recordLock) {
            val raf = recordFile
            val path = recordPath
            if (raf != null) {
                val written = recordWrittenEnd.coerceIn(0L, recordDataBytes)
                if (written > 0) {
                    try {
                        // 提前结束（用户点「结束」）时截掉尾部预分配的静音，
                        // 否则回放会在唱完后拖几十秒无声。
                        if (written < recordDataBytes) {
                            raf.setLength(WavLayout.HEADER_SIZE + written)
                            raf.seek(0)
                            raf.write(WavLayout.header(written))
                        }
                    } catch (_: Exception) {
                        // 截断失败不影响已写入的内容。
                    }
                    info = mapOf(
                        "path" to (path ?: ""),
                        "durationMs" to (written * 1000L /
                            WavLayout.BYTES_PER_FRAME / WavLayout.SAMPLE_RATE).toInt(),
                        "bytes" to (written + WavLayout.HEADER_SIZE),
                        "truncated" to recordTruncated,
                    )
                } else if (path != null) {
                    // 一个字都没写（刚开录就结束），删掉空文件。
                    File(path).delete()
                }
                try {
                    raf.close()
                } catch (_: Exception) {
                    // 忽略
                }
            }
            recordFile = null
            recordPath = null
            recordDataBytes = 0
            recordWrittenEnd = 0
            recordTruncated = false
        }
        return info
    }

    // ---- 试听 ---------------------------------------------------------------

    private fun releaseReview() {
        reviewPlayer?.release()
        reviewPlayer = null
    }

    // ---- 离线混音 -----------------------------------------------------------

    /**
     * 收尾后在后台把录音与伴奏混成一条成品。
     *
     * 立刻返回，不阻塞结果页：用户看分数、点回放的这几秒正好够跑完一首。
     * 进度与结果都通过通道反向推给 Dart（`mixProgress` / `mixDone`），
     * 因为混音可能比面板打开得晚——轮询的话要么漏掉完成、要么一直空转。
     */
    private fun startMix(
        recordingPath: String?,
        accompanimentPath: String?,
        token: Int,
        result: MethodChannel.Result,
    ) {
        if (recordingPath.isNullOrEmpty() || accompanimentPath.isNullOrEmpty()) {
            result.error("NO_PATH", "missing recording or accompaniment path", null)
            return
        }
        if (mixThread?.isAlive == true) {
            result.error("MIX_BUSY", "mixing already running", null)
            return
        }
        mixCancelled = false
        val dir = File(activity.cacheDir, "recordings")
        mixThread = Thread {
            try {
                var lastReported = -1
                val out = OfflineMixer(dir).mix(
                    recordingPath = recordingPath,
                    accompanimentPath = accompanimentPath,
                    onProgress = { progress ->
                        // 5% 一档：一块 186ms，逐块上报会让通道每秒走五六次。
                        val bucket = (progress * 20).toInt()
                        if (bucket != lastReported) {
                            lastReported = bucket
                            emit(
                                "mixProgress",
                                mapOf("token" to token, "progress" to progress),
                            )
                        }
                    },
                    isCancelled = { mixCancelled },
                )
                emit("mixDone", mapOf("token" to token, "ok" to true) + out)
                // 编码不可用时是静默降级（成品仍是 WAV，只是大）：留一条日志，
                // 否则真机上"文件为什么这么大"没法查。
                if (out["format"] == "wav") {
                    Log.w("KaraokeMix", "AAC 编码失败，退回 WAV：${out["warning"]}")
                }
            } catch (e: InterruptedException) {
                emit(
                    "mixDone",
                    mapOf(
                        "token" to token,
                        "ok" to false,
                        "cancelled" to true,
                        "error" to "已取消",
                    ),
                )
            } catch (e: Exception) {
                emit(
                    "mixDone",
                    mapOf(
                        "token" to token,
                        "ok" to false,
                        "error" to (e.message ?: "混音失败"),
                    ),
                )
            }
        }.apply {
            isDaemon = true
            name = "karaoke-mix"
            start()
        }
        result.success(null)
    }

    /** 反向调用必须在主线程：MethodChannel 的 invokeMethod 不是线程安全的。 */
    private fun emit(method: String, payload: Map<String, Any?>) {
        val ch = channel ?: return
        activity.runOnUiThread {
            try {
                ch.invokeMethod(method, payload)
            } catch (_: Exception) {
                // 引擎已销毁（用户直接退出应用），丢弃即可。
            }
        }
    }

    /** Activity 销毁时释放，避免 ExoPlayer 持有解码器泄漏。 */
    fun dispose() {
        mixCancelled = true
        stopCaptureInternal()
        releasePlayers()
        releaseReview()
    }
}
