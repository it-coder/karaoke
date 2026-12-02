import 'package:flutter/services.dart';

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
  Future<void> resetCapture(int songPositionMs) => _channel.invokeMethod(
      'resetCapture', {'songPositionMs': songPositionMs});

  Future<void> stopCapture() => _channel.invokeMethod('stopCapture');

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
