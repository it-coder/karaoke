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
  group('歌词排版', () {
    test('手机高度下能看到十行以上，且当前句固定在锚点', () {
      final slots = layoutLyricSlots(lineCount: 40, anchor: 20, height: 620);
      expect(slots.length, greaterThanOrEqualTo(10));

      final current = slots.firstWhere((s) => s.distance == 0);
      expect(current.index, 20);
      expect(current.top, closeTo(620 * 0.33, 0.5));

      // 行序必须和索引一致，且连续无空洞。
      final sorted = [...slots]..sort((a, b) => a.index.compareTo(b.index));
      for (var i = 1; i < sorted.length; i++) {
        expect(sorted[i].index, sorted[i - 1].index + 1);
      }
    });

    test('高度越大展示的行数越多', () {
      final short = layoutLyricSlots(lineCount: 60, anchor: 30, height: 320);
      final tall = layoutLyricSlots(lineCount: 60, anchor: 30, height: 900);
      expect(tall.length, greaterThan(short.length));
    });

    test('第一句与最后一句不会越界', () {
      final head = layoutLyricSlots(lineCount: 12, anchor: 0, height: 600);
      expect(head.every((s) => s.index >= 0), isTrue);
      expect(head.every((s) => s.distance >= 0), isTrue);

      final tail = layoutLyricSlots(lineCount: 12, anchor: 11, height: 600);
      expect(tail.every((s) => s.index <= 11), isTrue);
      expect(tail.every((s) => s.distance <= 0), isTrue);
    });

    test('所有行都落在可视区域内', () {
      final slots = layoutLyricSlots(lineCount: 30, anchor: 15, height: 700);
      for (final slot in slots) {
        expect(slot.top, greaterThanOrEqualTo(-60));
        expect(slot.top, lessThanOrEqualTo(700));
      }
    });

    test('空歌词不产出任何行', () {
      expect(layoutLyricSlots(lineCount: 0, anchor: 0, height: 600), isEmpty);
      expect(layoutLyricSlots(lineCount: 5, anchor: 0, height: 0), isEmpty);
    });
  });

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
