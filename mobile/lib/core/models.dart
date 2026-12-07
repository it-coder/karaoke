class SongInfo {
  final String songId;
  final String title;
  final String? artist;
  final int durationMs;
  final String filePath;

  /// 包文件大小（字节）。删除确认、曲库占用统计都要用，扫目录时顺手取。
  final int bytes;

  /// 已解出的封面文件绝对路径；包里没有封面或解压失败时为 null。
  ///
  /// 存的是曲库目录下 `covers/` 里的副本，不是包内路径——`Image.file`
  /// 读不了 ZIP 内部条目。
  final String? coverPath;

  const SongInfo({
    required this.songId,
    required this.title,
    this.artist,
    required this.durationMs,
    required this.filePath,
    this.bytes = 0,
    this.coverPath,
  });

  SongInfo copyWith({int? bytes, String? coverPath}) => SongInfo(
        songId: songId,
        title: title,
        artist: artist,
        durationMs: durationMs,
        filePath: filePath,
        bytes: bytes ?? this.bytes,
        coverPath: coverPath ?? this.coverPath,
      );

  factory SongInfo.fromInfoJson(Map<String, dynamic> json, String filePath) {
    final manifest = json['manifest'] as Map<String, dynamic>;
    return SongInfo(
      songId: manifest['song_id'] as String,
      title: manifest['title'] as String,
      artist: manifest['artist'] as String?,
      durationMs: (manifest['duration_ms'] as num?)?.toInt() ?? 0,
      filePath: filePath,
    );
  }
}

class LyricWord {
  final int startMs;
  final int endMs;
  final String text;

  const LyricWord({required this.startMs, required this.endMs, required this.text});

  factory LyricWord.fromJson(Map<String, dynamic> json) => LyricWord(
        startMs: (json['start_ms'] as num).toInt(),
        endMs: (json['end_ms'] as num).toInt(),
        text: json['text'] as String,
      );
}

class LyricLine {
  final int startMs;
  final int endMs;
  final String text;
  final String? translation;
  final List<LyricWord> words;

  const LyricLine({
    required this.startMs,
    required this.endMs,
    required this.text,
    this.translation,
    required this.words,
  });

  factory LyricLine.fromJson(Map<String, dynamic> json) => LyricLine(
        startMs: (json['start_ms'] as num).toInt(),
        endMs: (json['end_ms'] as num).toInt(),
        text: json['text'] as String,
        translation: json['translation'] as String?,
        words:
            (json['words'] as List<dynamic>? ?? []).map((w) => LyricWord.fromJson(w as Map<String, dynamic>)).toList(),
      );
}

class RenderState {
  final int? lineIndex;
  final int? wordIndex;
  final double wordProgress;
  final String? lineText;
  final String? currentWord;

  const RenderState({
    this.lineIndex,
    this.wordIndex,
    required this.wordProgress,
    this.lineText,
    this.currentWord,
  });

  factory RenderState.fromJson(Map<String, dynamic> json) => RenderState(
        lineIndex: (json['line_index'] as num?)?.toInt(),
        wordIndex: (json['word_index'] as num?)?.toInt(),
        wordProgress: (json['word_progress'] as num?)?.toDouble() ?? 0.0,
        lineText: json['line_text'] as String?,
        currentWord: json['current_word'] as String?,
      );
}

class PhraseScore {
  final int startMs;
  final int endMs;
  final double? pitchScore;
  final double rhythmScore;
  final double total;
  final int sampleCount;

  const PhraseScore({
    required this.startMs,
    required this.endMs,
    this.pitchScore,
    required this.rhythmScore,
    required this.total,
    required this.sampleCount,
  });

  factory PhraseScore.fromJson(Map<String, dynamic> json) => PhraseScore(
        startMs: (json['start_ms'] as num).toInt(),
        endMs: (json['end_ms'] as num).toInt(),
        pitchScore: (json['pitch_score'] as num?)?.toDouble(),
        rhythmScore: (json['rhythm_score'] as num).toDouble(),
        total: (json['total'] as num).toDouble(),
        sampleCount: (json['sample_count'] as num).toInt(),
      );
}

class UserPitchSample {
  final int timeMs;
  final int midi;

  const UserPitchSample({required this.timeMs, required this.midi});

  Map<String, dynamic> toJson() => {'time_ms': timeMs, 'midi': midi};
}
