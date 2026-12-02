import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show PlatformInt64Util;

import 'api.dart' as frb;

import 'models.dart';

/// Rust 核心桥接层（ADR-002：flutter_rust_bridge v2）。
///
/// 上层调用方（SongRepository / SingPage）仍使用本文件原来的接口：
/// open / close / info / lines / render / extractAccompaniment / score。
/// 内部由 C ABI + dart:ffi 改为 frb 生成的类型化 API，不传 JSON 字符串、
/// 不传 PCM 流。错误信息统一包装为 [KaraokeBridgeException]。
class KaraokeBridge {
  KaraokeBridge._();

  static final KaraokeBridge instance = KaraokeBridge._();

  final Map<int, frb.KpkgSession> _sessions = <int, frb.KpkgSession>{};
  final Map<int, Map<String, dynamic>> _infos = <int, Map<String, dynamic>>{};
  final Map<int, List<LyricLine>> _lines = <int, List<LyricLine>>{};
  int _nextHandle = 1;

  /// 打开 kpkg 并缓存快照，返回与旧 C ABI 版本兼容的整型 handle。
  Future<int> open(String path) async {
    try {
      final session = await frb.openKpkg(path: path);
      final info = await frb.getInfo(session: session);
      final handle = _nextHandle++;
      _sessions[handle] = session;
      _infos[handle] = _toInfoJson(info, path);
      _lines[handle] = info.timeline.lines.map(_toLyricLine).toList();
      return handle;
    } catch (e) {
      throw KaraokeBridgeException(_message(e));
    }
  }

  /// 释放 Dart 侧引用。frb 的 opaque 对象由 Arc 管理，无需手动 free。
  void close(int handle) {
    _sessions.remove(handle);
    _infos.remove(handle);
    _lines.remove(handle);
  }

  Map<String, dynamic> info(int handle) => _infos[handle] ?? const <String, dynamic>{};

  List<LyricLine> lines(int handle) => _lines[handle] ?? const <LyricLine>[];

  /// 16ms tick 调用：Rust 侧用 #[frb(sync)] 暴露，Dart 侧同步返回。
  RenderState render(int handle, int positionMs) {
    final session = _sessions[handle];
    if (session == null) return const RenderState(wordProgress: 0);
    final state = frb.render(
      session: session,
      positionMs: PlatformInt64Util.from(positionMs),
    );
    return RenderState(
      lineIndex: state.lineIndex?.toInt(),
      wordIndex: state.wordIndex?.toInt(),
      wordProgress: state.wordProgress,
      lineText: state.lineText,
      currentWord: state.currentWord,
    );
  }

  Future<bool> extractAccompaniment(int handle, String outPath) async {
    final session = _sessions[handle];
    if (session == null) return false;
    try {
      await frb.extractAccompaniment(session: session, outPath: outPath);
      return true;
    } catch (e) {
      throw KaraokeBridgeException(_message(e));
    }
  }

  /// 提取原唱（导唱）轨。包内没有原唱轨时返回 false，不抛异常。
  Future<bool> extractVocal(int handle, String outPath) async {
    final session = _sessions[handle];
    if (session == null) return false;
    final files = (info(handle)['manifest'] as Map<String, dynamic>?)?['files'] as Map<String, dynamic>?;
    if ((files?['vocal'] as String?)?.isNotEmpty != true) return false;
    try {
      await frb.extractVocal(session: session, outPath: outPath);
      return true;
    } catch (e) {
      throw KaraokeBridgeException(_message(e));
    }
  }

  Future<List<PhraseScore>> score(int handle, List<UserPitchSample> samples) async {
    final session = _sessions[handle];
    if (session == null) return const <PhraseScore>[];
    try {
      final frbSamples = samples
          .map(
            (s) => frb.UserPitchSample(
              timeMs: PlatformInt64Util.from(s.timeMs),
              midi: s.midi,
            ),
          )
          .toList();
      final scores = await frb.score(session: session, samples: frbSamples);
      return scores
          .map(
            (s) => PhraseScore(
              startMs: s.startMs.toInt(),
              endMs: s.endMs.toInt(),
              pitchScore: s.pitchScore,
              rhythmScore: s.rhythmScore,
              total: s.total,
              sampleCount: s.sampleCount.toInt(),
            ),
          )
          .toList();
    } catch (e) {
      throw KaraokeBridgeException(_message(e));
    }
  }

  // ---- frb 类型 -> 上层兼容模型 ------------------------------------------

  LyricLine _toLyricLine(frb.LyricLine line) => LyricLine(
        startMs: line.startMs.toInt(),
        endMs: line.endMs.toInt(),
        text: line.text,
        translation: line.translation,
        words: line.words
            .map(
              (w) => LyricWord(
                startMs: w.startMs.toInt(),
                endMs: w.endMs.toInt(),
                text: w.text,
              ),
            )
            .toList(),
      );

  /// 保持与上一版一致的 JSON 形状，避免改动 SongInfo 与演唱页的模拟采样逻辑。
  Map<String, dynamic> _toInfoJson(frb.KpkgInfo info, String path) => <String, dynamic>{
        'manifest': <String, dynamic>{
          'schema_version': info.manifest.schemaVersion.toInt(),
          'song_id': info.manifest.songId,
          'title': info.manifest.title,
          'artist': info.manifest.artist,
          'duration_ms': info.manifest.durationMs.toInt(),
          'files': <String, dynamic>{
            'accompaniment': info.manifest.files.accompaniment,
            'vocal': info.manifest.files.vocal,
            // 评分参考数据的路径（ADR-011）。逐帧数组留在 Rust 侧，
            // 评分本体的实现不该把 9000 个整数搬进 Dart。
            'score': info.manifest.files.score,
            'lyrics': info.manifest.files.lyrics,
            'pitch': info.manifest.files.pitch,
            'cover': info.manifest.files.cover,
          },
        },
        'timeline': <String, dynamic>{
          'lines': info.timeline.lines
              .map(
                (l) => <String, dynamic>{
                  'start_ms': l.startMs.toInt(),
                  'end_ms': l.endMs.toInt(),
                  'text': l.text,
                  'translation': l.translation,
                  'words': l.words
                      .map(
                        (w) => <String, dynamic>{
                          'start_ms': w.startMs.toInt(),
                          'end_ms': w.endMs.toInt(),
                          'text': w.text,
                        },
                      )
                      .toList(),
                },
              )
              .toList(),
        },
        'pitch': info.pitch == null
            ? null
            : <String, dynamic>{
                'notes': info.pitch!.notes
                    .map(
                      (n) => <String, dynamic>{
                        'start_ms': n.startMs.toInt(),
                        'end_ms': n.endMs.toInt(),
                        'midi': n.midi,
                        'confidence': n.confidence,
                      },
                    )
                    .toList(),
              },
        'accompaniment_bytes': info.accompanimentBytes.toInt(),
        'vocal_bytes': info.vocalBytes?.toInt(),
        'source_path': info.sourcePath.isEmpty ? path : info.sourcePath,
      };

  String _message(Object error) => error.toString().replaceFirst('Exception: ', '');
}

class KaraokeBridgeException implements Exception {
  final String message;
  KaraokeBridgeException(this.message);

  @override
  String toString() => 'KaraokeBridgeException: $message';
}
