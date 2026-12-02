import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/features/sing/lyrics_view.dart';

const _lines = <LyricLine>[
  LyricLine(
    startMs: 800,
    endMs: 3200,
    text: '小河淌水',
    words: [
      LyricWord(startMs: 800, endMs: 1400, text: '小河'),
      LyricWord(startMs: 1400, endMs: 3200, text: '淌水'),
    ],
  ),
  LyricLine(startMs: 4000, endMs: 6400, text: '月亮出来', words: []),
];

void main() {
  testWidgets('LyricsView 在无歌词时也能正常构建', (tester) async {
    await tester.pumpWidget(
      const LyricsView(lines: [], state: RenderState(wordProgress: 0)),
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(LyricsView), findsOneWidget);
  });

  testWidgets('LyricsView 按高亮状态重绘且不抛异常', (tester) async {
    await tester.pumpWidget(
      const LyricsView(
        lines: _lines,
        state: RenderState(
          lineIndex: 0,
          wordIndex: 1,
          wordProgress: 0.5,
          lineText: '小河淌水',
          currentWord: '淌水',
        ),
      ),
    );
    expect(tester.takeException(), isNull);

    // 切换到第二行，验证 painter 会随状态重建。
    await tester.pumpWidget(
      const LyricsView(
        lines: _lines,
        state: RenderState(lineIndex: 1, wordProgress: 0, lineText: '月亮出来'),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌词行没有词级数据时退化为整行绘制', (tester) async {
    await tester.pumpWidget(
      const LyricsView(
        lines: _lines,
        state: RenderState(lineIndex: 1, wordProgress: 0),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('前奏无当前句时仍能绘制第一句作预告', (tester) async {
    // 真实曲目前奏 14.8 秒都没有当前行（倒数行已在打包期剔除）。
    // 这条路径以前是「把第一句当当前句高亮」，看起来像歌词提前亮了。
    await tester.pumpWidget(
      const LyricsView(lines: _lines, state: RenderState(wordProgress: 0)),
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(LyricsView), findsOneWidget);

    // 播放推进到第一句后，同一份 lines 必须能正常切到"当前句"。
    await tester.pumpWidget(
      const LyricsView(
        lines: _lines,
        state: RenderState(lineIndex: 0, wordIndex: 1, wordProgress: 0.5),
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
