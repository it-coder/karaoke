import 'package:flutter/foundation.dart';

/// 一次演唱留下的作品（P2）。
///
/// 与「录音」的区别是**生命周期**：录音是 `cacheDir` 里的临时文件，重唱或退出
/// 页面就删；作品是用户明确保存下来的，放在 `documents/works/`，只有用户自己
/// 删才消失。分数、评级、时长这些"这首歌是谁、唱得怎么样"的元数据必须跟音频
/// 一起存——音频文件本身不带任何上下文，光看文件名分不出是哪首歌。
@immutable
class Work {
  final String id;

  final String songTitle;
  final String artist;

  /// 0 表示未计分（没开麦，或一句都没唱完）。
  final int score;

  /// 评级字母。未计分时为空串。
  final String grade;

  /// 参与计分的句子数。
  final int sungLines;

  final int durationMs;
  final DateTime createdAt;

  /// 音频文件名（相对作品目录），例如 `1796294835849.m4a`。
  ///
  /// 只存文件名不存绝对路径：Android 升级重装后应用私有目录的绝对路径会变
  /// （`/data/user/0/...` 与 `/data/data/...` 之间跳），存绝对路径会全部失效。
  final String audioFile;

  /// `m4a`（混音成品）或 `wav`（混音失败时的降级产物）。
  final String format;

  final int bytes;

  const Work({
    required this.id,
    required this.songTitle,
    required this.artist,
    required this.score,
    required this.grade,
    required this.sungLines,
    required this.durationMs,
    required this.createdAt,
    required this.audioFile,
    required this.format,
    required this.bytes,
  });

  bool get scored => score > 0;

  /// 是不是混音成品。`false` 表示只是现场录音，体积大、音质是"现场感"。
  bool get mixed => format == 'm4a';

  Map<String, Object?> toJson() => {
        'id': id,
        'title': songTitle,
        'artist': artist,
        'score': score,
        'grade': grade,
        'sungLines': sungLines,
        'durationMs': durationMs,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'audio': audioFile,
        'format': format,
        'bytes': bytes,
      };

  /// 解析一条索引记录。缺关键字段返回 null——单个坏条目不该让整张列表消失。
  static Work? fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final audio = json['audio'];
    if (id is! String || id.isEmpty || audio is! String || audio.isEmpty) {
      return null;
    }
    final score = (json['score'] as num?)?.toInt() ?? 0;
    return Work(
      id: id,
      songTitle: json['title'] as String? ?? '未知歌曲',
      artist: json['artist'] as String? ?? '',
      score: score,
      // 评级缺失时按分数补算：索引是手改得动的文本文件，旧版本也可能没写这个
      // 字段，不该因此显示成"没有评级"。
      grade: json['grade'] as String? ?? (score > 0 ? gradeFor(score) : ''),
      sungLines: (json['sungLines'] as num?)?.toInt() ?? 0,
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (json['createdAt'] as num?)?.toInt() ?? 0,
      ),
      audioFile: audio,
      format: json['format'] as String? ?? 'm4a',
      bytes: (json['bytes'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 分数 → 评级。S/A/B/C/D，阈值与 `ResultSummary.commentFor` 的分档保持一致，
/// 否则会出现「90 分评 S，但文案说唱得不错」这种自相矛盾。
String gradeFor(int score) {
  if (score >= 90) return 'S';
  if (score >= 80) return 'A';
  if (score >= 70) return 'B';
  if (score >= 60) return 'C';
  return 'D';
}
