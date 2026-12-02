/// 播放进度时钟。
///
/// 之前歌词区自己维护 `_positionMs += 16`，每帧加固定值：只要帧率不足 60fps
/// 就落后、ticker 卡一下就永久偏移，实测整首歌漂移约 2 秒（P0-5）。
///
/// 现在原生播放器（ExoPlayer）是唯一时间源，但这个类不每帧去问它——
/// 每次跨平台调用都有开销，16ms 一次没有必要。做法是：
///
/// 1. 拿到一次原生位置作为锚点（[start] / [seek] / [correct]）；
/// 2. 两次锚点之间用本地单调时钟外推，得到平滑的高亮进度；
/// 3. 定时用真实位置校正，偏差超过阈值才重置锚点，避免来回抖。
///
/// 外推误差只取决于本地时钟与音频时钟的速率差（ppm 级），
/// 单次校正周期内可以忽略。
class PlaybackClock {
  /// 读取原生播放器位置（毫秒）。
  final Future<int> Function() readNative;

  /// 单调时钟，单位毫秒。测试可注入。
  final int Function() nowMs;

  static final Stopwatch _sinceBoot = Stopwatch()..start();

  PlaybackClock({required this.readNative, int Function()? nowMs})
      : nowMs = nowMs ?? (() => _sinceBoot.elapsedMilliseconds);

  /// 校正阈值：外推值与真实值差小于它就不动锚点。
  /// 太灵敏会让高亮每 200ms 轻微回跳，太迟钝则漂移累积。
  static const int defaultToleranceMs = 80;

  int _anchorPositionMs = 0;
  int _anchorAtMs = 0;
  bool _running = false;

  bool get isRunning => _running;

  /// 当前播放进度（毫秒）。暂停时返回暂停瞬间的位置。
  int get positionMs {
    if (!_running) return _anchorPositionMs;
    final delta = nowMs() - _anchorAtMs;
    return _anchorPositionMs + (delta > 0 ? delta : 0);
  }

  /// 从指定位置开始计时。
  void start(int nativePositionMs) {
    _anchorPositionMs = nativePositionMs < 0 ? 0 : nativePositionMs;
    _anchorAtMs = nowMs();
    _running = true;
  }

  /// 暂停：把外推值固化成锚点。
  void pause() {
    _anchorPositionMs = positionMs;
    _anchorAtMs = nowMs();
    _running = false;
  }

  /// 跳转：进度立即生效，不必等下一次校正。
  void seek(int positionMs) {
    _anchorPositionMs = positionMs < 0 ? 0 : positionMs;
    _anchorAtMs = nowMs();
  }

  /// 用真实位置校正。返回是否发生了重置。
  ///
  /// 暂停时不校正：此时原生位置可能还在 seek 过程中，会打乱锚点。
  bool correct(int nativePositionMs, {int toleranceMs = defaultToleranceMs}) {
    if (!_running) return false;
    final drift = nativePositionMs - positionMs;
    if (drift.abs() < toleranceMs) return false;
    _anchorPositionMs = nativePositionMs < 0 ? 0 : nativePositionMs;
    _anchorAtMs = nowMs();
    return true;
  }

  /// 归零（重唱、换曲）。
  void reset() {
    _anchorPositionMs = 0;
    _anchorAtMs = nowMs();
    _running = false;
  }
}
