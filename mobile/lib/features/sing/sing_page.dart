import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'package:karaoke_mobile/core/bridge.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/data/work.dart';
import 'package:karaoke_mobile/data/work_repository.dart';
import 'package:karaoke_mobile/features/sing/lyrics_view.dart';
import 'package:karaoke_mobile/features/sing/result_overlay.dart';
import 'package:karaoke_mobile/features/sing/review_sheet.dart';
import 'package:karaoke_mobile/features/sing/score_panel.dart';
import 'package:karaoke_mobile/features/sing/sing_session.dart';
import 'package:karaoke_mobile/services/audio_service.dart';
import 'package:karaoke_mobile/services/perf_probe.dart';
import 'package:karaoke_mobile/services/playback_clock.dart';

/// 演唱页。
///
/// 入口收成一个按钮：点「开始演唱」→ 准备（提取两轨 / 加载播放器 / 申请麦克风）
/// → 倒数 → 伴奏与采集同时开始 → 唱完自动停麦出分。原来的「播放 / 开始演唱 /
/// 结束并评分」是三个互不相干的按钮，点了播放并没在录音，先开麦再播放还会让
/// 采集时间轴与伴奏错位（S4-20）。
///
/// 状态规则都在 [SingSession] 里，本文件只负责把状态映射到播放器、麦克风与界面。
class SingPage extends StatefulWidget {
  final SongInfo song;

  const SingPage({super.key, required this.song});

  @override
  State<SingPage> createState() => _SingPageState();
}

class _SingPageState extends State<SingPage> {
  final AudioService _audio = AudioService();
  final KaraokeBridge _bridge = KaraokeBridge.instance;
  final SingSession _session = SingSession();

  /// 唯一的进度来源。原生播放器是权威时钟，两次采样之间本地外推。
  late final PlaybackClock _clock =
      PlaybackClock(readNative: () => _audio.positionMs);

  /// 歌词与评分各自监听，16ms 一次的重绘不再整页 setState。
  final ValueNotifier<int> _position = ValueNotifier<int>(0);
  final ValueNotifier<RenderState> _render =
      ValueNotifier<RenderState>(const RenderState(wordProgress: 0));

  int? _handle;
  int _durationMs = 0;
  List<LyricLine> _lines = [];
  List<PhraseScore> _scores = [];
  List<UserPitchSample> _samples = [];

  String? _accompanimentPath;
  String? _vocalPath;
  String? _trackError;
  Future<void>? _tracksFuture;
  bool _hasVocal = false;
  bool _vocalEnabled = false;

  bool _loaded = false;
  bool _nativeAvailable = true;
  bool _micReady = false;

  /// 用户已明确选择「仅跟唱，不评分」。记住之后重唱不再重复弹权限框。
  bool _practiceOnly = false;

  /// 上一次收尾是否真的采到了数据（决定结果页显示分数还是「未计分」）。
  bool _scored = false;

  /// 本次演唱的现场录音。为空表示没录（仅跟唱、无麦权限、或落盘失败）。
  Recording? _recording;

  /// 离线混音（P1）：收尾后在原生后台跑，结果页与试听面板都看它。
  final ValueNotifier<MixState> _mix = ValueNotifier<MixState>(MixState.idle);

  /// 每次开混自增，原生事件原样带回，用来丢掉上一遍的迟到结果。
  int _mixToken = 0;
  StreamSubscription<MixEvent>? _mixSub;

  /// 作品保存（P2）。
  final WorkRepository _works = WorkRepository();

  /// 正在复制音频。复制 2MB 在真机上是几十毫秒，但按钮要立刻有反应。
  bool _saving = false;

  /// 这一遍已保存成的作品。非空表示按钮该显示「已保存」，重唱时清空。
  Work? _savedWork;

  bool _syncing = false;
  bool _finishing = false;

  /// 每次开唱自增，用来让歌词把「当前句」锚点拉回开头。
  int _runId = 0;

  Timer? _ticker;
  Timer? _syncTicker;
  Timer? _countdownTimer;
  Timer? _scoreTicker;

  @override
  void initState() {
    super.initState();
    _durationMs = widget.song.durationMs;
    _openSong();
    _mixSub = AudioService.mixEvents.listen(_onMixEvent);
    _ticker = Timer.periodic(const Duration(milliseconds: 16), (_) => _tick());
    // 每 200ms 用真实播放位置校正一次外推。
    _syncTicker = Timer.periodic(
        const Duration(milliseconds: 200), (_) => _syncPosition());
  }

  // ---- 打开与准备 ---------------------------------------------------------

  Future<void> _openSong() async {
    final openSpan = PerfProbe.start('open_kpkg');
    final handle = await _bridge.open(widget.song.filePath);
    openSpan.done();
    if (!mounted) return;
    if (handle <= 0) {
      _showMessage('无法打开歌曲文件');
      return;
    }
    final info = _bridge.info(handle);
    final manifest = info['manifest'] as Map<String, dynamic>?;
    final duration = (manifest?['duration_ms'] as num?)?.toInt() ?? 0;
    setState(() {
      _handle = handle;
      _lines = _bridge.lines(handle);
      if (_durationMs <= 0) _durationMs = duration;
    });
    _tracksFuture = _prepareTracks(handle);
  }

  /// 把伴奏与原唱轨提取到临时目录。播放器只认文件路径。
  Future<void> _prepareTracks(int handle) async {
    final files = (_bridge.info(handle)['manifest']
        as Map<String, dynamic>?)?['files'] as Map<String, dynamic>?;
    final accompanimentName = (files?['accompaniment'] as String?) ?? '';
    final vocalName = files?['vocal'] as String?;

    if (accompanimentName.isEmpty) {
      _trackError = '包内缺少伴奏';
      if (mounted) setState(() {});
      return;
    }

    final dir = await getTemporaryDirectory();
    final accompanimentPath =
        '${dir.path}/${widget.song.songId}.${_extOf(accompanimentName)}';
    final vocalPath = vocalName == null
        ? null
        : '${dir.path}/${widget.song.songId}.vocal.${_extOf(vocalName)}';

    final extractSpan = PerfProbe.start('extract_tracks');
    try {
      if (!File(accompanimentPath).existsSync()) {
        await _bridge.extractAccompaniment(handle, accompanimentPath);
      }
      if (vocalPath != null && !File(vocalPath).existsSync()) {
        await _bridge.extractVocal(handle, vocalPath);
      }
    } on KaraokeBridgeException catch (e) {
      _trackError = '音轨提取失败：${e.message}';
    }
    extractSpan.done('vocal=${vocalPath != null}');
    if (!mounted) return;
    setState(() {
      _accompanimentPath = accompanimentPath;
      _vocalPath = vocalPath;
      _hasVocal = vocalPath != null;
    });
  }

  String _extOf(String name) =>
      name.contains('.') ? name.split('.').last : 'bin';

  /// 首次播放前加载两轨。ExoPlayer 的 prepare 是异步的，这里不会卡 UI。
  Future<bool> _ensureLoaded() async {
    if (_loaded) return _nativeAvailable ? _accompanimentPath != null : true;
    final path = _accompanimentPath;
    if (path == null) return false;
    final loadSpan = PerfProbe.start('player_load');
    try {
      final hasVocal =
          await _audio.load(accompaniment: path, vocal: _vocalPath);
      loadSpan.done();
      if (!mounted) return false;
      setState(() {
        _loaded = true;
        _hasVocal = hasVocal;
      });
      return true;
    } on MissingPluginException {
      // 非 Android 环境（widget 测试、桌面）：退回本地时钟驱动歌词，
      // 无声音但流程可验证。
      _nativeAvailable = false;
      _loaded = true;
      _hasVocal = false;
      return true;
    } on PlatformException catch (e) {
      _trackError = '音轨加载失败：${e.message}';
      return false;
    }
  }

  /// 申请麦克风并顺带把录音设备打开（首次打开要 100–300ms，提前到倒数前做）。
  ///
  /// 返回是否继续本次演唱：拒绝授权时给用户两个选择——退出，或"仅跟唱"。
  Future<bool> _requestMic() async {
    if (_practiceOnly) {
      _micReady = false;
      return true;
    }
    try {
      await _audio.startCapture(0);
      _micReady = true;
      _practiceOnly = false;
      return true;
    } on MissingPluginException {
      _micReady = false;
      return true;
    } on PlatformException {
      _micReady = false;
      if (!mounted) return false;
      final practice = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('需要麦克风权限'),
          content: const Text('演唱要录音才能评分。\n'
              '若刚才拒绝了授权，请在系统「设置 → 应用 → 卡拉OK → 权限」里开启。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('退出演唱'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('仅跟唱，不评分'),
            ),
          ],
        ),
      );
      if (practice == true) _practiceOnly = true;
      return practice == true;
    }
  }

  // ---- 主流程 -------------------------------------------------------------

  bool get _canStartPage =>
      _session.canStart && _accompanimentPath != null && _trackError == null;

  Future<void> _start() async {
    if (!_session.canStart) return;
    setState(() {
      _session.prepare();
      _scores = [];
      _samples = [];
      _scored = false;
      _vocalEnabled = false;
      _runId++;
      _position.value = 0;
      _render.value = const RenderState(wordProgress: 0);
      // 重唱是新的一遍，上一遍的作品不该让这一遍的按钮显示「已保存」。
      _savedWork = null;
      _saving = false;
    });
    _clock.reset();

    // 音轨可能是刚进页面时还在提取，等它。
    await _tracksFuture;
    if (!mounted) return;
    if (_accompanimentPath == null) {
      setState(_session.abort);
      _showMessage(_trackError ?? '音轨还没准备好');
      return;
    }

    final loaded = await _ensureLoaded();
    if (!mounted) return;
    if (!loaded) {
      setState(_session.abort);
      _showMessage(_trackError ?? '伴奏加载失败');
      return;
    }

    final proceed = await _requestMic();
    if (!mounted) return;
    if (!proceed) {
      setState(_session.abort);
      return;
    }

    setState(() {
      _session.startCountdown(from: _needsOwnCountdown ? 3 : 0);
    });
    if (_session.stage == SingStage.countdown) {
      _startCountdownTimer();
      return;
    }
    await _beginSinging();
  }

  /// 真实曲目首行常是「3... 2... 1...」，那种情况下由歌自己倒数，
  /// 再叠一层自造倒数会数两遍。
  bool get _needsOwnCountdown {
    if (_lines.isEmpty) return true;
    final first = _lines.first;
    if (first.startMs > 1500) return true;
    return _hasSingableChar(first.text);
  }

  void _startCountdownTimer() {
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final done = _session.tickCountdown();
      if (!mounted) return;
      setState(() {});
      if (done) {
        _countdownTimer?.cancel();
        unawaited(_beginSinging());
      }
    });
  }

  Future<void> _beginSinging() async {
    _countdownTimer?.cancel();
    if (!_session.isActive && _session.stage != SingStage.singing) return;

    if (_nativeAvailable) {
      try {
        // play() 自带 seekTo(0)，重唱也走这里，不需要额外的状态位。
        await _audio.play();
      } catch (_) {
        _nativeAvailable = false;
      }
    }
    if (_micReady) {
      try {
        await _audio.resetCapture(0);
      } catch (_) {
        _micReady = false;
      }
      // 落盘从真正开唱这一刻起：倒数期间录到的是环境声，不该进成品。
      await _beginRecording();
    }
    _clock.start(0);
    if (mounted) setState(() {});
    _startScoreTicker();
  }

  /// 开一条新的录音文件（P0）。
  ///
  /// 失败不打断演唱：录音只是附加能力，落不了盘照样能评分、能看歌词。
  Future<void> _beginRecording() async {
    if (!_micReady) return;
    await _discardRecording();
    try {
      final path = await _audio.beginRecording(0, durationMs: _durationMs);
      if (path == null) return;
      // 文件名与时长要等收尾才知道，这里只记路径，结果页用的是 stop 的返回值。
      _recordingPath = path;
    } catch (_) {
      // 平台不支持或磁盘满：静默降级，结果页不显示「回放」。
      _recordingPath = null;
    }
  }

  /// 当前录音文件的路径。与 [Recording] 分开是因为收尾前只有路径。
  String? _recordingPath;

  /// 删掉上一遍的录音。重唱时调用，避免缓存目录堆积。
  Future<void> _discardRecording() async {
    await _discardMix();
    _setIfMounted(() => _recording = null);
    final path = _recordingPath ?? _recording?.path;
    _recordingPath = null;
    if (path == null) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 文件已删或正在被播放器占用，忽略。
    }
  }

  /// 只在仍挂载时更新状态，避免收尾阶段的生命周期竞争。
  void _setIfMounted(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  /// 演唱中每秒把已采到的音高送进评分，句末就能看到分。
  ///
  /// 只靠结束时报一次分的话，整首歌期间「总分」永远显示 0——用户看不出自己
  /// 唱得怎么样，也就没法在当下调整。
  void _startScoreTicker() {
    _scoreTicker?.cancel();
    _scoreTicker =
        Timer.periodic(const Duration(seconds: 2), (_) => _refreshLiveScores());
  }

  /// 把原生新采到的样本并入本地累积列表。
  ///
  /// 暂停续播时原生会 `resetCapture` 清空自己的缓冲，若直接用原生返回的
  /// 全量替换，前半首的采样就没了，已唱句子的分会变成 0。
  void _mergeSamples(List<UserPitchSample> incoming) {
    if (incoming.isEmpty) return;
    if (_samples.isEmpty) {
      _samples = incoming;
      return;
    }
    final lastTime = _samples.last.timeMs;
    _samples = [..._samples, ...incoming.where((s) => s.timeMs > lastTime)];
  }

  Future<List<UserPitchSample>> _readNativeSamples() async {
    // 只取增量：整首搬一遍会让每秒一次的实时评分出现 CPU 尖峰。
    final raw = await _audio.readPitchSamples(
      sinceMs: _samples.isEmpty ? null : _samples.last.timeMs,
    );
    return raw
        .map((v) => UserPitchSample(
              timeMs: (v['time_ms'] as num).toInt(),
              midi: (v['midi'] as num).toInt(),
            ))
        .toList();
  }

  Future<void> _refreshLiveScores({bool force = false}) async {
    if (!_micReady) return;
    final handle = _handle;
    if (handle == null) return;
    if (!force && _session.stage != SingStage.singing) return;
    try {
      final before = _samples.length;
      _mergeSamples(await _readNativeSamples());
      if (_samples.length == before && !force) return;
      final scores = await _bridge.score(handle, _samples);
      if (!mounted) return;
      if (!_session.isActive && !force) return;
      setState(() {
        _scores = scores;
        _scored = _samples.isNotEmpty;
      });
    } catch (_) {
      // 单次评分失败不影响演唱，下一秒再试。
    }
  }

  Future<void> _skipCountdown() async {
    if (!_session.skipCountdown()) return;
    _countdownTimer?.cancel();
    setState(() {});
    await _beginSinging();
  }

  Future<void> _pause() async {
    if (_session.stage != SingStage.singing) return;
    final position = _clock.positionMs;
    setState(_session.pause);
    _clock.pause();
    if (_nativeAvailable) {
      try {
        await _audio.pause();
      } catch (_) {
        // 忽略：播放器可能已释放
      }
    }
    // 这里不动采集设备：暂停期间录到的声音没有意义，但重开设备要 100–300ms，
    // 统一在续播时用 resetCapture 把基准挪回来并清掉这段脏数据。
    // 录音文件则显式停写——设备照读，但那段时间不属于歌曲位置。
    if (_micReady) {
      unawaited(_audio.setCapturePaused(true).catchError((_) {}));
    }
    _lastPausePosition = position;
  }

  /// 暂停那一刻的位置，续播时用作采集基准。
  int _lastPausePosition = 0;

  Future<void> _resume() async {
    if (_session.stage != SingStage.paused) return;
    final position = _lastPausePosition;
    setState(_session.resume);
    if (_nativeAvailable) {
      try {
        await _audio.resume();
      } catch (_) {
        _nativeAvailable = false;
      }
    }
    if (_micReady) {
      try {
        await _audio.resetCapture(position);
      } catch (_) {
        _micReady = false;
      }
    }
    _clock.start(position);
  }

  Future<void> _finish({bool auto = false}) async {
    if (_finishing) return;
    if (!_session.isActive) return;
    _finishing = true;
    _countdownTimer?.cancel();
    _scoreTicker?.cancel();

    final endPosition = auto ? _durationMs : _clock.positionMs;
    _clock.pause();
    if (_nativeAvailable) {
      try {
        await _audio.pause();
      } catch (_) {
        // 忽略
      }
    }
    if (mounted) setState(_session.finish);

    Recording? recorded;
    if (_micReady) {
      try {
        // 收尾时再补一次，避免最后不到一秒的采样丢掉。
        _mergeSamples(await _readNativeSamples());
      } catch (_) {
        // 忽略：已有累积的采样仍然可用
      }
      try {
        // 返回值是落盘的现场录音（P0）。没录到东西时为 null。
        recorded = await _audio.stopCapture();
      } catch (_) {
        // 忽略
      }
      _micReady = false;
    }

    final handle = _handle;
    var scores = const <PhraseScore>[];
    if (handle != null) {
      final scoreSpan = PerfProbe.start('score');
      try {
        scores = await _bridge.score(handle, _samples);
        scoreSpan.done('samples=${_samples.length} phrases=${scores.length}');
      } on KaraokeBridgeException catch (e) {
        _showMessage('评分失败：${e.message}');
      }
    }

    if (!mounted) return;
    setState(() {
      _scores = scores;
      _scored = _samples.isNotEmpty;
      _recording = recorded;
      _recordingPath = recorded?.path;
      _position.value = endPosition;
      if (handle != null) {
        _render.value = _bridge.render(handle, endPosition);
      }
      _finishing = false;
    });
    if (recorded == null && _samples.isNotEmpty) {
      // 有麦有采样但没落成文件：说明写盘失败，别让用户以为点了回放没反应。
      _showMessage('本次录音未能保存，无法回放');
    } else if (recorded?.truncated == true) {
      _showMessage('录音超出包时长，回放尾部可能被截断');
    }
    if (!_scored) _showMessage('没有采到麦克风数据，本次不计分');
    // 混音在后台跑，不 await：结果页先出分，混好了再把「混音版」点亮。
    if (recorded != null) unawaited(_startMix(recorded));
  }

  Future<void> _restart() async {
    if (_session.stage != SingStage.finished) return;
    await _start();
  }

  /// 打开现场录音试听（P0.5）。
  ///
  /// 伴奏在收尾时已经暂停，试听用的是独立的第三个播放器实例，
  /// 不共用 `_audio` 的伴奏/原唱槽位，因此不会把演唱状态搅乱。
  Future<void> _openReview() async {
    final rec = _recording;
    if (rec == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => ReviewSheet(
        audio: _audio,
        recording: rec,
        // 混音可能在面板打开之后才完成，交给它自己监听，进度与「混音版」
        // 开关会跟着亮起来。
        mix: _mix,
      ),
    );
    // 面板关闭后释放试听实例，避免它在下次打开前一直占着解码器。
    try {
      await _audio.closeReview();
    } catch (_) {
      // 已关闭或平台不支持，忽略。
    }
  }

  // ---- 离线混音（P1）------------------------------------------------------

  /// 收尾后立刻起混音。不阻塞结果页——用户看分数、点回放的这几秒正好够跑完。
  Future<void> _startMix(Recording rec) async {
    final accompaniment = _accompanimentPath;
    if (accompaniment == null) return;
    final token = ++_mixToken;
    _mix.value = const MixState(running: true, progress: 0);
    try {
      await _audio.startMix(
        recording: rec.path,
        accompaniment: accompaniment,
        token: token,
      );
    } on MissingPluginException {
      // 测试 / 桌面环境没有原生实现：静默降级，只保留现场录音。
      if (token == _mixToken) _mix.value = MixState.idle;
    } on PlatformException catch (e) {
      if (token == _mixToken) {
        _mix.value = MixState(error: e.message ?? '混音启动失败');
      }
    }
  }

  void _onMixEvent(MixEvent event) {
    // 上一遍的迟到结果（用户已经重唱）不能写进这一遍的状态。
    if (event.token != _mixToken) return;
    if (!event.done) {
      _mix.value = MixState(running: true, progress: event.progress);
      return;
    }
    if (event.ok && event.path != null) {
      _mix.value = MixState(
        progress: 1,
        path: event.path,
        format: event.format,
      );
    } else if (event.cancelled) {
      _mix.value = MixState.idle;
    } else {
      _mix.value = MixState(error: event.error ?? '混音失败');
    }
  }

  /// 删掉混音成品。重唱与离开页面都要调，否则缓存目录会堆成品。
  Future<void> _discardMix() async {
    final path = _mix.value.path;
    _mix.value = MixState.idle;
    try {
      await _audio.cancelMix();
    } catch (_) {
      // 没有在跑或平台不支持，忽略。
    }
    if (path == null) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 文件已删或被占用，忽略。
    }
  }

  // ---- 时钟 ---------------------------------------------------------------

  void _tick() {
    if (_session.stage != SingStage.singing) return;
    final handle = _handle;
    if (handle == null) return;
    final position = _clock.positionMs;
    if (_session.shouldAutoFinish(position, _durationMs)) {
      unawaited(_finish(auto: true));
      return;
    }
    // 歌词扫光要 16ms 一帧才顺；评分文字与进度条只要 5fps 就够，
    // 让它们跟着每帧重建会把播放期的 CPU 白白抬高一截。
    if ((position - _position.value).abs() >= 100) {
      _position.value = position;
    }
    _render.value = _bridge.render(handle, position);
  }

  Future<void> _syncPosition() async {
    if (_syncing || _session.stage != SingStage.singing) return;
    if (!_loaded || !_nativeAvailable) return;
    _syncing = true;
    try {
      final real = await _audio.positionMs;
      if (!mounted || _session.stage != SingStage.singing) return;
      _clock.correct(real);
    } catch (_) {
      // 单次读取失败不影响外推，下一轮再校正。
    } finally {
      _syncing = false;
    }
  }

  /// 演唱中切换原唱/伴唱。
  ///
  /// 原生侧会先取当前进度再让另一个实例 seek 到同一位置，两轨都是同一母带
  /// 导出的（打包期已校验时长差），听感上只有一次极短静默。
  Future<void> _toggleVocal() async {
    if (!_hasVocal || !_loaded) return;
    final next = !_vocalEnabled;
    try {
      await _audio.setVocalEnabled(next);
      if (!mounted) return;
      setState(() => _vocalEnabled = next);
      if (_nativeAvailable && _session.isActive) {
        final real = await _audio.positionMs;
        _clock.seek(real);
        _position.value = real;
      }
    } catch (_) {
      if (mounted) _showMessage('切换原唱失败');
    }
  }

  void _showMessage(String text) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _syncTicker?.cancel();
    _countdownTimer?.cancel();
    _scoreTicker?.cancel();
    _mixSub?.cancel();
    _position.dispose();
    _render.dispose();
    // 混音线程可能还在跑：取消并把成品删掉，否则缓存里会留一首谁也用不到的歌。
    unawaited(_discardMix());
    _mix.dispose();
    // 不释放播放器会一直占着解码器与音频输出。
    unawaited(_audio.closeReview().catchError((_) {}));
    // 采集收尾可能刚产出一个录音文件，但页面已经离开、没有回放机会，直接删。
    unawaited(() async {
      try {
        final rec = await _audio.stopCapture();
        final path = rec?.path ?? _recording?.path ?? _recordingPath;
        if (path != null) {
          final file = File(path);
          if (await file.exists()) await file.delete();
        }
      } catch (_) {
        // 文件已删或磁盘异常，忽略。
      }
    }());
    unawaited(_audio.release().catchError((_) {}));
    final handle = _handle;
    if (handle != null) _bridge.close(handle);
    super.dispose();
  }

  // ---- 界面 ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final stage = _session.stage;
    return Scaffold(
      backgroundColor: const Color(0xFF0E1018),
      // 顶部留一点靛蓝再压到近黑：整屏纯黑会让表头和歌词区糊成一块。
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFF1E2334),
              Color(0xFF151926),
              Color(0xFF0E1018),
            ],
            stops: [0.0, 0.38, 1.0],
          ),
        ),
        child: Stack(
          children: [
            SafeArea(
              child: Column(
                children: [
                  _header(),
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                    child: ValueListenableBuilder<int>(
                      valueListenable: _position,
                      builder: (_, position, __) =>
                          ScorePanel(scores: _scores, positionMs: position),
                    ),
                  ),
                  _progressBar(),
                  if (stage.isActive || stage == SingStage.countdown)
                    if (_vocalEnabled || !_micReady) _statusBanner(stage),
                  Expanded(
                    child: Stack(
                      children: [
                        // 直接把 notifier 交给歌词层：扫光推进由 painter 自己监听
                        // 重绘，不再每 16ms 重建一次这里整棵子树。
                        LyricsView(
                          lines: _lines,
                          render: _render,
                          runId: _runId,
                        ),
                        if (stage == SingStage.preparing) _preparingOverlay(),
                        if (stage == SingStage.countdown) _countdownOverlay(),
                      ],
                    ),
                  ),
                  if (!_nativeAvailable)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 4),
                      child: Text('演示模式：本地时钟驱动歌词',
                          style:
                              TextStyle(color: Colors.white38, fontSize: 12)),
                    ),
                  _controls(stage),
                ],
              ),
            ),
            // 结果页盖住整页：表头、进度条、底部「伴唱 / 结束」一起收走。
            // 之前它只铺在歌词区里，结果页下面还露着一排控制按钮，
            // 用户能点到已失效的伴唱开关，看着也像没结束。
            if (stage == SingStage.finished) _resultOverlay(),
          ],
        ),
      ),
    );
  }

  /// 表头：返回键 + 歌名 + 原唱者。
  ///
  /// 原来只有一个居中的歌名，且整块和歌词区同为近黑，翻滚的歌词滑到顶部时
  /// 会和标题糊在一起。这里给表头一层很淡的白色叠加（3.5%）加一条 7% 分隔线，
  /// 靠明度差把"标题区"和"歌词区"分开，不额外占高度。
  Widget _header() {
    final artist = widget.song.artist?.trim();
    final hasArtist = artist != null && artist.isNotEmpty;
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 2, 18, 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.055),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.09)),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back, size: 22),
            color: Colors.white70,
            onPressed: () => Navigator.of(context).pop(),
          ),
          const SizedBox(width: 2),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.song.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                    height: 1.2,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFD54F).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(3),
                      ),
                      child: const Text(
                        '原唱',
                        style: TextStyle(
                          fontSize: 9.5,
                          height: 1.3,
                          color: Color(0xFFFFD54F),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        hasArtist ? artist : '未知歌手',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.2,
                          color: Colors.white.withValues(alpha: 0.55),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _progressBar() {
    return ValueListenableBuilder<int>(
      valueListenable: _position,
      builder: (_, position, __) {
        final total = _durationMs > 0 ? _durationMs : 1;
        final value = (position / total).clamp(0.0, 1.0);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: value,
                  minHeight: 3,
                  backgroundColor: Colors.white12,
                  valueColor:
                      const AlwaysStoppedAnimation<Color>(Color(0xFF7C4DFF)),
                ),
              ),
              const SizedBox(height: 3),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(_fmt(position),
                      style:
                          const TextStyle(color: Colors.white38, fontSize: 11)),
                  Text(_fmt(total),
                      style:
                          const TextStyle(color: Colors.white38, fontSize: 11)),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  String _fmt(int ms) {
    final totalSeconds = (ms / 1000).floor().clamp(0, 359999);
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  Widget _statusBanner(SingStage stage) {
    final guide = _vocalEnabled;
    final text = guide ? '跟唱模式 · 分数仅参考（外放时麦克风会串入原唱）' : '未开启麦克风，本次只播放不计分';
    return Container(
      margin: const EdgeInsets.fromLTRB(20, 6, 20, 2),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0x22FFD54F),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline, size: 13, color: Color(0xFFFFD54F)),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(color: Color(0xFFFFD54F), fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  Widget _preparingOverlay() {
    return Positioned.fill(
      child: Container(
        color: const Color(0xCC10121A),
        child: const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(height: 14),
              Text('正在准备音轨与麦克风…',
                  style: TextStyle(color: Colors.white70, fontSize: 13)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _countdownOverlay() {
    return Positioned.fill(
      child: GestureDetector(
        onTap: _skipCountdown,
        child: Container(
          color: const Color(0xE610121A),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${_session.countdownValue}',
                  style: const TextStyle(
                    fontSize: 96,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFFFD54F),
                    height: 1,
                  ),
                ),
                const SizedBox(height: 10),
                const Text('准备好了就开口',
                    style: TextStyle(color: Colors.white70, fontSize: 14)),
                const SizedBox(height: 8),
                const Text('点击任意位置跳过倒数',
                    style: TextStyle(color: Colors.white38, fontSize: 12)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 结果页：整页接管。
  ///
  /// 早先它只铺在歌词区里，底部「伴唱 / 结束」还露在外面——用户能点到已经失效
  /// 的开关，视觉上也像"还没唱完"。现在作为整页覆盖层，表头、进度条、控制区
  /// 一起收走，只剩分数与出口。
  Widget _resultOverlay() {
    final sung = _sungScores();
    return Positioned.fill(
      // 混音进度走 ValueNotifier，不经过 setState：这里必须自己监听，
      // 否则「混音生成中 45%」会一直停在打开结果页那一刻的数字。
      child: ValueListenableBuilder<MixState>(
        valueListenable: _mix,
        builder: (_, mix, __) {
          // 混音还在跑时不让保存：此刻只能拿到现场版（WAV），而用户点
          // 「保存作品」期待的是成品。等十几秒换一个 1/7 体积的成品，划算。
          final String? blocked = mix.running
              ? '混音生成中 ${(mix.progress * 100).round()}%，完成后才能保存'
              : null;
          return ResultOverlay(
            title: widget.song.title,
            summary: ResultSummary.from(
              scored: _scored,
              sungCount: sung.length,
              average: _averageScore(sung),
            ),
            hasRecording: _recording != null,
            onReview: _openReview,
            onRestart: _restart,
            onExit: () => Navigator.of(context).pop(),
            onSave: _saveWork,
            saving: _saving,
            saved: _savedWork != null,
            saveBlockedHint: blocked,
          );
        },
      ),
    );
  }

  // ---- 作品保存（P2）------------------------------------------------------

  /// 把这一遍的音频存进「我的作品」。
  ///
  /// 混音就绪时**两条都存**：主音轨是混音成品（m4a，3 分钟约 2MB），副音轨是
  /// 现场原声（WAV，3 分钟约 16MB）。这样作品列表仍然只有一行，回放时可以
  /// 在两条之间切换——用户不必在保存那一刻做判断（那时他刚看完分数，最没
  /// 判断力），事后随时能对比、能改主意。
  ///
  /// 混音失败或不支持时只有现场录音一条，作品页会标明格式。
  Future<void> _saveWork() async {
    if (_saving || _savedWork != null) return;
    final rec = _recording;
    if (rec == null) return;

    final mix = _mix.value;
    final hasMix = mix.ready && mix.path != null;
    final sourcePath = hasMix ? mix.path! : rec.path;
    // 老版本的原生实现不带 format 字段，默认按 m4a 处理（P1b 起的唯一产物）。
    final format = hasMix ? (mix.format ?? 'm4a') : 'wav';

    setState(() => _saving = true);
    try {
      final sung = _sungScores();
      final work = await _works.save(
        sourcePath: sourcePath,
        songTitle: widget.song.title,
        artist: widget.song.artist ?? '',
        score: _scored ? _averageScore(sung) : 0,
        sungLines: sung.length,
        durationMs: rec.durationMs,
        format: format,
        // 成品之外把原声也留下。源文件在 cacheDir，离开页面就会被清掉，
        // 只有现在复制一份，作品才有"事后换回原声"的可能。
        altSourcePath: hasMix ? rec.path : null,
        altFormat: hasMix ? 'wav' : null,
      );
      _setIfMounted(() => _savedWork = work);
      _showMessage(
        work.hasAlt
            ? '已保存到我的作品（混音版 + 现场版）'
            : (format == 'm4a' ? '已保存到我的作品' : '已保存到我的作品（现场版）'),
      );
    } catch (e) {
      _showMessage('保存失败：${e is FileSystemException ? (e.message) : e}');
    } finally {
      _setIfMounted(() => _saving = false);
    }
  }

  /// 已经唱到的句子（结束位置之前收尾的行）。
  ///
  /// 与 [ScorePanel] 的「总分」用同一口径：提前结束时不能把还没唱到的句子
  /// 算进平均分，否则顶部显示和结果页会是两个不同的数。
  List<PhraseScore> _sungScores() {
    final position = _position.value;
    return _scores.where((s) => s.endMs <= position).toList();
  }

  int _averageScore(List<PhraseScore> scores) {
    if (scores.isEmpty) return 0;
    final sum = scores.fold<double>(0, (acc, s) => acc + s.total);
    return ((sum / scores.length) * 100).round();
  }

  Widget _controls(SingStage stage) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // 左侧原唱开关、右侧结束，宽度对齐，主按钮始终居中。
          SizedBox(
            width: 72,
            child: _hasVocal ? _vocalToggle() : null,
          ),
          _primaryButton(stage),
          SizedBox(
            width: 72,
            child: stage.isActive
                ? TextButton(
                    onPressed: () => _finish(),
                    child: const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.stop_circle_outlined,
                            color: Colors.white70, size: 26),
                        SizedBox(height: 2),
                        Text('结束',
                            style:
                                TextStyle(color: Colors.white54, fontSize: 11)),
                      ],
                    ),
                  )
                : null,
          ),
        ],
      ),
    );
  }

  Widget _primaryButton(SingStage stage) {
    var icon = Icons.mic;
    var label = '开始演唱';
    Future<void> Function()? onTap;
    var accent = const Color(0xFF7C4DFF);

    switch (stage) {
      case SingStage.idle:
        icon = Icons.mic;
        label = '开始演唱';
        if (_canStartPage) {
          onTap = _start;
        } else if (_trackError != null) {
          label = '音轨异常';
          accent = const Color(0xFF616161);
        } else {
          label = '加载中';
          accent = const Color(0xFF616161);
        }
      case SingStage.preparing:
        icon = Icons.hourglass_top;
        label = '准备中';
        accent = const Color(0xFF616161);
      case SingStage.countdown:
        icon = Icons.skip_next;
        label = '跳过';
        onTap = _skipCountdown;
      case SingStage.singing:
        icon = Icons.pause;
        label = '暂停';
        onTap = _pause;
      case SingStage.paused:
        icon = Icons.play_arrow;
        label = '继续';
        onTap = _resume;
      case SingStage.finished:
        icon = Icons.replay;
        label = '重唱';
        onTap = _restart;
    }

    return GestureDetector(
      onTap: onTap == null ? null : () => onTap!(),
      child: Container(
        width: 86,
        height: 86,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [accent, Color.lerp(accent, Colors.black, 0.35)!],
          ),
          boxShadow: [
            BoxShadow(
              color: accent.withValues(alpha: 0.35),
              blurRadius: 18,
              spreadRadius: 1,
            ),
          ],
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: Colors.white, size: 34),
            const SizedBox(height: 3),
            Text(label,
                style: const TextStyle(color: Colors.white, fontSize: 11)),
          ],
        ),
      ),
    );
  }

  /// 主按钮左侧的「原唱 / 伴唱」开关。
  ///
  /// 形状与右侧「结束」对齐（图标 + 11 号小字），开原唱时整块转金色——演唱中
  /// 没有别的文字提示，颜色是唯一能一眼看到的状态。
  Widget _vocalToggle() {
    final on = _vocalEnabled;
    final enabled = _loaded;
    final color = !enabled
        ? Colors.white24
        : on
            ? const Color(0xFFFFD54F)
            : Colors.white70;
    return TextButton(
      onPressed: enabled ? _toggleVocal : null,
      style: TextButton.styleFrom(
        padding: EdgeInsets.zero,
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            on ? Icons.record_voice_over : Icons.mic_none,
            size: 26,
            color: color,
          ),
          const SizedBox(height: 2),
          Text(
            on ? '原唱' : '伴唱',
            style: TextStyle(fontSize: 11, color: color),
          ),
        ],
      ),
    );
  }
}

/// 判据与 core 的 `is_singable` 保持一致：整行没有任何字母即视为装饰行。
/// 这里只用来决定要不要自造倒数，不参与评分。
bool _hasSingableChar(String text) {
  for (final rune in text.runes) {
    final isAsciiLetter =
        (rune >= 0x41 && rune <= 0x5A) || (rune >= 0x61 && rune <= 0x7A);
    if (isAsciiLetter) return true;
    // CJK 统一表意文字、扩展 A、假名、谚文
    if ((rune >= 0x3400 && rune <= 0x9FFF) ||
        (rune >= 0x3040 && rune <= 0x30FF) ||
        (rune >= 0xAC00 && rune <= 0xD7AF) ||
        rune >= 0x20000) {
      return true;
    }
  }
  return false;
}
