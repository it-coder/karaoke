import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// 帧耗时探针。默认关闭，只在 `--dart-define=PERF_LOG=true` 时启用。
///
/// 为什么自己采：Android 的 `dumpsys gfxinfo` 统计的是应用自己的 RenderNode，
/// 而 Flutter 把整块画面画在独立 SurfaceView 上，gfxinfo 恒为 0 帧；
/// `SurfaceFlinger --latency` 在模拟器上又要求精确 layer 名。FrameTiming 由
/// engine 直接上报 UI 线程与 raster 线程的真实耗时，且 release 包也能拿到。
///
/// 记账方式：每条采样塞进定长环形缓冲，每 [reportEvery] 帧打一行 logcat
/// 汇总（p50/p95/max + jank 数）。只在采样窗口内做，避免长期占用内存。
class PerfProbe {
  static const bool enabled = bool.fromEnvironment('PERF_LOG');

  /// 每多少帧输出一次累计汇总。120 帧 ≈ 2 秒，够看出趋势又不刷屏。
  static const int reportEvery = 120;

  /// 官方 jank 判据：单帧总跨度的 2 倍超过刷新周期，即用户感知到掉帧。
  static const double frameBudgetMs = 16.667;

  static final List<double> _build = <double>[];
  static final List<double> _raster = <double>[];
  static final List<double> _span = <double>[];
  static int _frames = 0;
  static int _janky = 0;
  static int _worstBuildUs = 0;
  static int _worstRasterUs = 0;
  static bool _installed = false;

  /// 在 `runApp` 之前调用。未开启时是个空操作。
  static void install({String tag = 'perf'}) {
    if (!enabled || _installed) return;
    _installed = true;
    SchedulerBinding.instance.addTimingsCallback((timings) {
      for (final t in timings) {
        _add(t);
      }
      if (_frames >= reportEvery) _flush();
    });
    debugPrint('[perf] probe installed (tag=$tag)');
  }

  static void _add(FrameTiming t) {
    final buildMs = t.buildDuration.inMicroseconds / 1000.0;
    final rasterMs = t.rasterDuration.inMicroseconds / 1000.0;
    final spanMs = t.totalSpan.inMicroseconds / 1000.0;
    _build.add(buildMs);
    _raster.add(rasterMs);
    _span.add(spanMs);
    _frames++;
    if (t.buildDuration.inMicroseconds > _worstBuildUs) {
      _worstBuildUs = t.buildDuration.inMicroseconds;
    }
    if (t.rasterDuration.inMicroseconds > _worstRasterUs) {
      _worstRasterUs = t.rasterDuration.inMicroseconds;
    }
    if (spanMs > frameBudgetMs * 1.5) _janky++;
  }

  static void _flush() {
    final b = List<double>.from(_build)..sort();
    final r = List<double>.from(_raster)..sort();
    final s = List<double>.from(_span)..sort();
    final jankPct = _janky * 100.0 / _frames;
    debugPrint(
      '[perf] frames=$_frames '
      'build p50=${_pct(b, 0.50).toStringAsFixed(2)} '
      'p95=${_pct(b, 0.95).toStringAsFixed(2)} '
      'max=${(_worstBuildUs / 1000).toStringAsFixed(2)} | '
      'raster p50=${_pct(r, 0.50).toStringAsFixed(2)} '
      'p95=${_pct(r, 0.95).toStringAsFixed(2)} '
      'max=${(_worstRasterUs / 1000).toStringAsFixed(2)} | '
      'span p95=${_pct(s, 0.95).toStringAsFixed(2)} | '
      'jank=${jankPct.toStringAsFixed(1)}%',
    );
    _build.clear();
    _raster.clear();
    _span.clear();
    _frames = 0;
    _janky = 0;
    _worstBuildUs = 0;
    _worstRasterUs = 0;
  }

  static double _pct(List<double> sorted, double p) {
    if (sorted.isEmpty) return 0;
    final i = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
    return sorted[i];
  }

  /// 开始一段耗时统计。未开启时返回的 span 不做任何事，调用方无需判空。
  ///
  /// 用于那些"一次性但用户要等"的路径：打开包、提取音轨、加载播放器、
  /// 申请麦克风、结束评分。这些不进帧耗时，但直接决定点击后的等待感。
  static PerfSpan start(String label) =>
      PerfSpan._(label, enabled ? (Stopwatch()..start()) : null);
}

/// 一对 start/done 的耗时区间，见 [PerfProbe.start]。
class PerfSpan {
  final String label;
  final Stopwatch? _sw;

  PerfSpan._(this.label, this._sw);

  /// [extra] 会原样附在日志尾部，用来记录当时的量级（行数、采样数等）。
  void done([String extra = '']) {
    final sw = _sw;
    if (sw == null) return;
    sw.stop();
    final tail = extra.isEmpty ? '' : ' $extra';
    debugPrint('[perf] $label=${sw.elapsedMilliseconds}ms$tail');
  }
}
