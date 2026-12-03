import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:karaoke_mobile/services/audio_service.dart';

/// 演唱结束后的现场录音试听面板（P0.5）。
///
/// 播的是[录音文件][Recording]，不是伴奏：外放唱歌时麦克风会同时拾到伴奏，
/// 所以听起来"有伴奏但很现场"；戴耳机录的则是干声。这一点必须写在面板里，
/// 否则用户会以为是混音做坏了（见 ADR-013）。
class ReviewSheet extends StatefulWidget {
  final AudioService audio;
  final Recording recording;

  /// 打开后自动播放。点「回放」的人本来就想马上听到。
  final bool autoPlay;

  const ReviewSheet({
    super.key,
    required this.audio,
    required this.recording,
    this.autoPlay = true,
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

  int get _durationMs => widget.recording.durationMs;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      await widget.audio.openReview(widget.recording.path);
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
                const Icon(Icons.graphic_eq,
                    color: Color(0xFFFFD54F), size: 18),
                const SizedBox(width: 8),
                const Text(
                  '现场录音',
                  style: TextStyle(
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
                widget.recording.truncated
                    ? '回放为现场录音（未与伴奏混音）。本次录音超出包时长，尾部可能被截断。'
                    : '回放为现场录音（未与伴奏混音）。外放演唱时录音会带上伴奏，戴耳机则是清唱。',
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

  String _fmt(int ms) {
    final total = (ms / 1000).floor().clamp(0, 359999);
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
