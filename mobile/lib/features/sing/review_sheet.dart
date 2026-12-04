import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:karaoke_mobile/services/audio_service.dart';

/// 面板里可切换的一条音轨。
///
/// 演唱页的音轨是**动态**的（混音在后台跑，跑完才多一条），所以那里走 [MixState]；
/// 作品页的音轨是**静态**的（保存时就把两条都放进作品目录了），直接给一个列表。
/// 两种场景共用同一套切换 UI，避免"结果页能切、作品页不能切"的不一致。
@immutable
class ReviewTrack {
  final String label;
  final String path;

  const ReviewTrack({required this.label, required this.path});
}

/// 演唱结束后的现场录音试听面板（P0.5）。
///
/// 播的是[录音文件][Recording]，不是伴奏：外放唱歌时麦克风会同时拾到伴奏，
/// 所以听起来"有伴奏但很现场"；戴耳机录的则是干声。这一点必须写在面板里，
/// 否则用户会以为是混音做坏了（见 ADR-013）。
///
/// P1 起多一个「混音版」：收尾后原生在后台把录音与伴奏混成成品，混好之前
/// 只有现场版可听。切换只重开试听播放器，不动演唱状态。
class ReviewSheet extends StatefulWidget {
  final AudioService audio;
  final Recording recording;

  /// 混音进度与结果。为空表示不支持（测试或旧平台），只显示现场版。
  final ValueListenable<MixState>? mix;

  /// 固定音轨列表。给了它就忽略 [mix]，用于作品回放（两条音轨都已落盘）。
  final List<ReviewTrack>? tracks;

  /// 打开后自动播放。点「回放」的人本来就想马上听到。
  final bool autoPlay;

  /// 覆盖标题。作品回放时传歌名——那里没有「混音版 / 现场版」可选，
  /// 写死成「现场录音」会让人以为作品只有现场版。
  final String? headerTitle;

  /// 覆盖底部说明。作品的说明是分数与保存时间，不是录音的串音提示。
  final String? caption;

  const ReviewSheet({
    super.key,
    required this.audio,
    required this.recording,
    this.mix,
    this.tracks,
    this.autoPlay = true,
    this.headerTitle,
    this.caption,
  });

  @override
  State<ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<ReviewSheet> {
  Timer? _poller;
  ReviewSnapshot _snap = const ReviewSnapshot();
  bool _ready = false;
  String? _error;
  bool _dragging = false;
  bool _closing = false;

  /// 当前选中的音轨标签。
  ///
  /// 存标签而不是下标：演唱页的音轨列表会随混音完成**变长**（现场版 → 混音版
  /// 插到前面），用下标的话列表一变，用户正在听的那条就悄悄换了。标签是稳定的。
  String _selected = '现场版';

  MixState _mix = MixState.idle;

  int get _durationMs => widget.recording.durationMs;

  /// 当前可选的音轨。显式 [ReviewSheet.tracks] 优先，否则由录音 + 混音状态推导。
  List<ReviewTrack> get _tracks {
    final explicit = widget.tracks;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    return [
      if (_mix.ready) ReviewTrack(label: '混音版', path: _mix.path!),
      ReviewTrack(label: '现场版', path: widget.recording.path),
    ];
  }

  String get _path {
    for (final track in _tracks) {
      if (track.label == _selected) return track.path;
    }
    return _tracks.first.path;
  }

  bool get _mixed => _selected == '混音版';

  @override
  void initState() {
    super.initState();
    final explicit = widget.tracks;
    if (explicit != null && explicit.isNotEmpty) {
      _selected = explicit.first.label;
    }
    final listenable = widget.mix;
    if (listenable != null) {
      _mix = listenable.value;
      // 已经混好就直接给混音版：那是用户想要的成品。
      if (explicit == null || explicit.isEmpty) {
        _selected = _mix.ready ? '混音版' : '现场版';
      }
      listenable.addListener(_onMixChanged);
    }
    unawaited(_open());
  }

  void _onMixChanged() {
    final next = widget.mix?.value;
    if (next == null || !mounted) return;
    setState(() => _mix = next);
  }

  Future<void> _open() async {
    try {
      await widget.audio.openReview(_path);
      if (!mounted) return;
      setState(() => _ready = true);
      if (widget.autoPlay) await widget.audio.reviewPlay();
      // 100ms 一次：进度条与时间文字够顺，又不至于让平台通道成为负担。
      _poller = Timer.periodic(const Duration(milliseconds: 100), (_) {
        unawaited(_refresh());
      });
      await _refresh();
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '无法打开录音');
    }
  }

  /// 切换音源。保持当前进度与播放状态，避免"点了切换就从头开始"。
  Future<void> _switchSource(String label) async {
    if (label == _selected) return;
    // 目标音轨不存在就不动：混音还没跑完时点了也没东西可放。
    if (!_tracks.any((t) => t.label == label)) return;
    final wasPlaying = _snap.playing;
    final position = _snap.positionMs;
    setState(() {
      _selected = label;
      _ready = false;
      _error = null;
    });
    try {
      await widget.audio.openReview(_path);
      if (!mounted) return;
      setState(() => _ready = true);
      if (position > 0) await widget.audio.reviewSeek(position);
      if (wasPlaying) await widget.audio.reviewPlay();
      await _refresh();
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '无法打开音频');
    }
  }

  Future<void> _refresh() async {
    if (_dragging || _closing) return;
    try {
      final snap = await widget.audio.reviewSnapshot();
      if (!mounted) return;
      // 播到结尾后 ExoPlayer 会停在末尾：把进度钉在总时长上，
      // 否则最后一帧的 currentPosition 可能略小于 duration，看起来像差一点。
      setState(() => _snap = snap);
    } catch (_) {
      // 单次查询失败忽略，下一次再取。
    }
  }

  Future<void> _toggle() async {
    try {
      if (_snap.playing) {
        await widget.audio.reviewPause();
      } else {
        await widget.audio.reviewPlay();
      }
      await _refresh();
    } on PlatformException catch (e) {
      if (mounted) setState(() => _error = e.message ?? '播放失败');
    }
  }

  Future<void> _seekTo(double ratio) async {
    final target = (_durationMs * ratio).round();
    try {
      await widget.audio.reviewSeek(target);
      if (!mounted) return;
      setState(() => _snap = ReviewSnapshot(
            positionMs: target,
            playing: _snap.playing,
            ended: false,
          ));
    } catch (_) {
      // 忽略：进度条位置以播放器下一次回报为准。
    }
  }

  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    _poller?.cancel();
    try {
      await widget.audio.closeReview();
    } catch (_) {
      // 已经释放或平台不支持，忽略。
    }
    if (mounted) Navigator.of(context).maybePop();
  }

  @override
  void dispose() {
    _poller?.cancel();
    widget.mix?.removeListener(_onMixChanged);
    // 面板被下滑关闭时不会走 _close，这里再兜一次；重复调用是幂等的。
    unawaited(widget.audio.closeReview().catchError((_) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = _durationMs > 0
        ? _durationMs
        : widget.recording.durationMs;
    final position = _snap.positionMs.clamp(0, duration <= 0 ? 1 : duration);
    final ratio = duration <= 0 ? 0.0 : position / duration;
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF161B29),
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(_mixed ? Icons.album : Icons.graphic_eq,
                    color: const Color(0xFFFFD54F), size: 18),
                const SizedBox(width: 8),
                Text(
                  widget.headerTitle ?? (_mixed ? '混音版' : '现场录音'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                IconButton(
                  onPressed: _close,
                  icon: const Icon(Icons.close, color: Colors.white54),
                  tooltip: '关闭',
                ),
              ],
            ),
            if (widget.mix != null || _tracks.length > 1) _trackRow(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              )
            else ...[
              const SizedBox(height: 6),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 6),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 14),
                  activeTrackColor: const Color(0xFFFFD54F),
                  inactiveTrackColor: Colors.white24,
                  thumbColor: const Color(0xFFFFD54F),
                ),
                child: Slider(
                  value: ratio.clamp(0.0, 1.0),
                  onChanged: _durationMs <= 0
                      ? null
                      : (v) {
                          // 拖动期间暂停轮询，否则手指还在拖、进度条被播放器
                          // 的位置反复拉回去。
                          _dragging = true;
                          setState(() => _snap = ReviewSnapshot(
                                positionMs: (v * _durationMs).round(),
                                playing: _snap.playing,
                              ));
                        },
                  onChangeEnd: (v) {
                    _dragging = false;
                    unawaited(_seekTo(v));
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(_fmt(position),
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 12)),
                    Text(_fmt(duration),
                        style: const TextStyle(
                            color: Colors.white38, fontSize: 12)),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Center(
                child: IconButton.filled(
                  onPressed: _ready ? _toggle : null,
                  style: IconButton.styleFrom(
                    backgroundColor: const Color(0xFFFFD54F),
                    foregroundColor: const Color(0xFF161B29),
                    minimumSize: const Size(56, 56),
                  ),
                  iconSize: 28,
                  icon: Icon(
                    _snap.playing ? Icons.pause : Icons.play_arrow,
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                widget.caption ??
                    (_mixed
                        ? (_mix.uncompressed
                            ? '混音版：现场人声与伴奏已混合（人声 1.0 / 伴奏 0.7）。'
                                '本次未能压成 AAC，保留的是 WAV，体积偏大。'
                            : '混音版：现场人声与伴奏已混合（人声 1.0 / 伴奏 0.7）。'
                                '外放演唱时人声里本来就带着伴奏串音，属正常现象。')
                        : widget.recording.truncated
                            ? '回放为现场录音（未与伴奏混音）。本次录音超出包时长，尾部可能被截断。'
                            : '回放为现场录音（未与伴奏混音）。外放演唱时录音会带上伴奏，戴耳机则是清唱。'),
                style: const TextStyle(
                  color: Colors.white38,
                  fontSize: 11,
                  height: 1.5,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 音源切换 / 混音进度。混音没就绪时只显示进度，不给一个点了没反应的开关。
  Widget _trackRow() {
    final tracks = _tracks;
    if (tracks.length > 1) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final track in tracks) _sourceChip(track.label),
          ],
        ),
      );
    }
    final mix = _mix;
    if (mix.running) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Row(
          children: [
            const SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                valueColor: AlwaysStoppedAnimation<Color>(Colors.white38),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '正在生成混音版 ${(mix.progress * 100).round()}%',
              style: const TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ],
        ),
      );
    }
    if (mix.error != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          '混音失败：${mix.error}（可听现场版）',
          style: const TextStyle(color: Colors.white38, fontSize: 11),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _sourceChip(String label) {
    final selected = _selected == label;
    return GestureDetector(
      onTap: () => unawaited(_switchSource(label)),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? const Color(0x33FFD54F) : Colors.white10,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? const Color(0xFFFFD54F) : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: selected ? const Color(0xFFFFD54F) : Colors.white54,
          ),
        ),
      ),
    );
  }

  String _fmt(int ms) {
    final total = (ms / 1000).floor().clamp(0, 359999);
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
