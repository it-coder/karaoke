import 'dart:async';

import 'package:flutter/services.dart';

/// 一次演唱的现场录音（P0）。
///
/// 内容是麦克风原始 PCM 直接落盘的 WAV：外放时必然混有伴奏串音，
/// 戴耳机时则是干净人声。所以文案要写「现场录音」，不能让用户以为是混音成品。
class Recording {
  final String path;

  /// 实际写入的音频时长（不是文件预分配长度）。
  final int durationMs;

  /// 含 44 字节 WAV 头的文件字节数。
  final int bytes;

  /// 文件被预分配长度截断过（包里的 duration 偏小）。
  final bool truncated;

  const Recording({
    required this.path,
    required this.durationMs,
    required this.bytes,
    this.truncated = false,
  });
}

/// 试听播放器的一次状态快照。每 100ms 取一次，驱动的只是进度条与按钮。
class ReviewSnapshot {
  final int positionMs;
  final bool playing;
  final bool ended;

  const ReviewSnapshot({
    this.positionMs = 0,
    this.playing = false,
    this.ended = false,
  });

  bool get atEndWithoutPlaying => ended && !playing;
}

/// 离线混音（P1）的一次进度 / 结果事件。
///
/// 混音在原生后台线程跑，可能比试听面板打开得晚，也可能在用户重唱之后才完成，
/// 所以每条事件都带回 [token]：演唱页每次开混自增一个号，收到不匹配的事件直接
/// 丢掉，避免上一遍的成品被当成这一遍的。
class MixEvent {
  final int token;
  final bool done;
  final bool ok;

  /// 0..1；[done] 时恒为 1。
  final double progress;

  /// 混音成品路径。失败时为 null。
  final String? path;
  final int durationMs;

  /// 成品容器：`m4a`（AAC）或 `wav`（编码不可用时的降级）。
  final String? format;
  final String? error;
  final bool cancelled;

  const MixEvent.progress(this.token, this.progress)
      : done = false,
        ok = false,
        path = null,
        durationMs = 0,
        format = null,
        error = null,
        cancelled = false;

  const MixEvent.done({
    required this.token,
    required this.ok,
    this.path,
    this.durationMs = 0,
    this.format,
    this.error,
    this.cancelled = false,
  })  : done = true,
        progress = 1;
}

/// 混音状态，直接喂给结果页与试听面板。
class MixState {
  final bool running;
  final double progress;

  /// 成品路径。非空即可切到「混音版」。
  final String? path;

  /// 成品容器：`m4a` / `wav`。用于在面板里说明"为什么这条这么大"。
  final String? format;
  final String? error;

  const MixState({
    this.running = false,
    this.progress = 0,
    this.path,
    this.format,
    this.error,
  });

  bool get ready => path != null;

  /// 编码失败退回 WAV：成品能听，但体积是 AAC 的七八倍。
  bool get uncompressed => ready && format == 'wav';

  static const idle = MixState();
}

/// 平台音频接口。Android/iOS 原生实现负责伴奏播放与麦克风采集。
/// 对应 ADR-005：低延迟音频不经过 Dart 层。
///
/// 播放底座是 media3 ExoPlayer 的双实例（伴奏 + 原唱），见
/// `KaraokeAudioPlugin.kt`。`positionMs` 直接读播放器的 `currentPosition`，
/// 是歌词高亮的唯一时间源——不要再用「每帧 +16ms」自增，那样整首会漂。
class AudioService {
  static const MethodChannel _channel = MethodChannel('com.karaoke.app/audio');

  /// 加载伴奏与原唱轨。两轨一起 prepare（异步），返回包里是否有原唱。
  ///
  /// [vocal] 为 null 时只加载伴奏，之后 [setVocalEnabled] 会失败。
  Future<bool> load({required String accompaniment, String? vocal}) async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>('load', {
      'accompaniment': accompaniment,
      'vocal': vocal,
    });
    return result?['hasVocal'] == true;
  }

  /// 从 0 起播。暂停后续播请用 [resume]。
  Future<void> play() => _channel.invokeMethod('play');

  Future<void> resume() => _channel.invokeMethod('resume');
  Future<void> pause() => _channel.invokeMethod('pause');

  Future<void> seek(int positionMs) =>
      _channel.invokeMethod('seek', {'positionMs': positionMs});

  Future<void> setSpeed(double speed) =>
      _channel.invokeMethod('setSpeed', {'speed': speed});

  /// 切换原唱（带伴奏的成品混音）/ 伴唱。播放中可随时切，不影响进度。
  Future<void> setVocalEnabled(bool enabled) =>
      _channel.invokeMethod('setVocalEnabled', {'enabled': enabled});

  Future<int> get positionMs async {
    final value = await _channel.invokeMethod<int>('getPosition');
    return value ?? 0;
  }

  Future<bool> get isPlaying async =>
      (await _channel.invokeMethod<bool>('isPlaying')) ?? false;

  /// 释放两个播放器实例。页面退出时必须调用，否则解码器会泄漏。
  Future<void> release() => _channel.invokeMethod('release');

  /// 开始采集。
  ///
  /// [songPositionMs] 是起录点在**歌曲时间轴**上的位置。采样时间戳以此为基准，
  /// 这样中途开始录也不会和歌词错位（S4-07）。
  Future<void> startCapture(int songPositionMs) => _channel.invokeMethod(
      'startCapture', {'songPositionMs': songPositionMs});

  /// 把采样时间轴的基准挪到 [songPositionMs]，并丢弃已采样本。
  ///
  /// 暂停时录音设备不跟着停（停了再开有 100–300ms 起录延迟），续播时用它
  /// 对齐回歌曲位置，把暂停期间采到的、时间戳已经错位的数据丢掉。
  ///
  /// 录音文件不需要额外处理：写位置由「基准 + 帧数」算出，基准一挪，
  /// 后续数据自然写到正确位置。
  Future<void> resetCapture(int songPositionMs) => _channel.invokeMethod(
      'resetCapture', {'songPositionMs': songPositionMs});

  /// 开始落盘，返回 WAV 路径。
  ///
  /// 在**真正开唱**时调用，而不是申请麦克风时：倒数那几秒录到的是环境声，
  /// 不该进成品。设备本身在 [startCapture] 就已热机，这里只建文件。
  Future<String?> beginRecording(
    int songPositionMs, {
    required int durationMs,
  }) async {
    return _channel.invokeMethod<String>('beginRecording', {
      'songPositionMs': songPositionMs,
      'durationMs': durationMs,
    });
  }

  /// 暂停期间停写。设备照读（保持热机），但数据不落盘，
  /// 否则会在文件里留下一段与歌曲位置对不上的内容。
  Future<void> setCapturePaused(bool paused) =>
      _channel.invokeMethod('setCapturePaused', {'paused': paused});

  /// 停止采集并收尾录音文件。没有录到任何内容时返回 null。
  Future<Recording?> stopCapture() async {
    final raw =
        await _channel.invokeMethod<Map<Object?, Object?>>('stopCapture');
    if (raw == null) return null;
    final path = raw['path'] as String?;
    if (path == null || path.isEmpty) return null;
    return Recording(
      path: path,
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      bytes: (raw['bytes'] as num?)?.toInt() ?? 0,
      truncated: raw['truncated'] == true,
    );
  }

  // ---- 试听 ---------------------------------------------------------------

  /// 打开录音准备试听。失败抛 [PlatformException]。
  Future<void> openReview(String path) =>
      _channel.invokeMethod('openReview', {'path': path});

  Future<void> reviewPlay() => _channel.invokeMethod('reviewPlay');

  Future<void> reviewPause() => _channel.invokeMethod('reviewPause');

  Future<void> reviewSeek(int positionMs) =>
      _channel.invokeMethod('reviewSeek', {'positionMs': positionMs});

  Future<ReviewSnapshot> reviewSnapshot() async {
    final raw = await _channel
        .invokeMethod<Map<Object?, Object?>>('reviewSnapshot');
    if (raw == null) return const ReviewSnapshot();
    return ReviewSnapshot(
      positionMs: (raw['positionMs'] as num?)?.toInt() ?? 0,
      playing: raw['playing'] == true,
      ended: raw['ended'] == true,
    );
  }

  Future<void> closeReview() => _channel.invokeMethod('closeReview');

  // ---- 离线混音（P1）------------------------------------------------------

  static final StreamController<MixEvent> _mixController =
      StreamController<MixEvent>.broadcast();
  static bool _mixHandlerInstalled = false;

  /// 混音进度与结果。原生侧用 `mixProgress` / `mixDone` 反向调用同一个通道。
  ///
  /// 用事件而不是轮询：混音可能比面板打开得晚，轮询要么漏掉完成、要么空转。
  static Stream<MixEvent> get mixEvents {
    _installMixHandler();
    return _mixController.stream;
  }

  static void _installMixHandler() {
    if (_mixHandlerInstalled) return;
    _mixHandlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments as Map<Object?, Object?>?;
      final token = (args?['token'] as num?)?.toInt() ?? 0;
      switch (call.method) {
        case 'mixProgress':
          _mixController.add(MixEvent.progress(
            token,
            ((args?['progress'] as num?) ?? 0).toDouble(),
          ));
        case 'mixDone':
          _mixController.add(MixEvent.done(
            token: token,
            ok: args?['ok'] == true,
            path: args?['path'] as String?,
            durationMs: (args?['durationMs'] as num?)?.toInt() ?? 0,
            format: args?['format'] as String?,
            error: args?['error'] as String?,
            cancelled: args?['cancelled'] == true,
          ));
      }
      return null;
    });
  }

  /// 启动后台混音：录音 + 伴奏 → 成品。立刻返回，结果走 [mixEvents]。
  ///
  /// [token] 由调用方自增，原样回传，用来丢弃上一遍的迟到事件。
  Future<void> startMix({
    required String recording,
    required String accompaniment,
    required int token,
  }) =>
      _channel.invokeMethod('startMix', {
        'recording': recording,
        'accompaniment': accompaniment,
        'token': token,
      });

  /// 取消正在跑的混音（重唱、退出页面）。没有在跑时是空操作。
  Future<void> cancelMix() => _channel.invokeMethod('cancelMix');

  /// 返回原生层提取的音高采样，格式由平台插件按 ADR-006 约定输出。
  ///
  /// [sinceMs] 非空时只返回时间戳大于它的采样。演唱中每秒都要重算实时分，
  /// 每次都把整首的采样搬过通道会让 CPU 出现尖峰。
  ///
  /// 注意：不能直接用 `invokeListMethod<Map<String, dynamic>>`。平台通道把
  /// Kotlin 的 `Map<String, Any>` 解码成 `Map<Object?, Object?>`，泛型强转会抛
  /// TypeError（不是 PlatformException，调用方的 `on PlatformException` 接不住）。
  /// 这里先取原始 dynamic 列表再逐项转换。
  Future<List<Map<String, dynamic>>> readPitchSamples({int? sinceMs}) async {
    final raw = await _channel.invokeMethod<List<dynamic>>(
        'readPitchSamples', {'sinceMs': sinceMs});
    if (raw == null) return [];
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((entry) => entry.map((k, v) => MapEntry(k.toString(), v)))
        .toList();
  }
}
