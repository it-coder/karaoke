import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/features/sing/lyrics_view.dart';

/// 测试里用一个可以中途改值的 notifier，模拟演唱期的扫光推进。
ValueNotifier<RenderState> _state(RenderState value) =>
    ValueNotifier<RenderState>(value);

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

    test('边缘渐隐：中段满不透明，靠边按位置递减', () {
      // 完全在中间：不受渐隐影响。
      expect(edgeFadeFor(300, 43, 700), 1.0);
      // 顶部带（700×8%=56）内：中心越靠上越淡。
      final nearTop = edgeFadeFor(-10, 43, 700); // 中心 11.5 → 0.21
      final topEdge = edgeFadeFor(-20, 43, 700); // 中心 1.5 → 0.03
      expect(nearTop, lessThan(1.0));
      expect(topEdge, lessThan(nearTop));
      expect(topEdge, greaterThanOrEqualTo(0.0));
      // 中心已在可视区外：完全透明，不会画出一条半透明的边。
      expect(edgeFadeFor(-40, 43, 700), 0.0);
      // 底部同理。
      expect(edgeFadeFor(680, 43, 700), lessThan(1.0));
      // 尺寸未知时不做渐隐，避免除零。
      expect(edgeFadeFor(10, 20, 0), 1.0);
    });

    test('布局结果自带渐隐系数，中间行保持 1', () {
      final slots = layoutLyricSlots(lineCount: 40, anchor: 20, height: 700);
      final current = slots.firstWhere((s) => s.distance == 0);
      expect(current.fade, 1.0);
      // 屏幕上一定存在被渐隐的行（顶部或底部），否则说明边缘没算。
      expect(slots.any((s) => s.fade < 1.0), isTrue);
      expect(slots.every((s) => s.fade >= 0.0 && s.fade <= 1.0), isTrue);
    });

    test('静态层只在排版结果真的变化时才重绘', () {
      final a = layoutLyricSlots(lineCount: 40, anchor: 20, height: 700);
      final same = layoutLyricSlots(lineCount: 40, anchor: 20, height: 700);
      // 同一锚点、同一高度：扫光推进不该让整屏重画。
      expect(lyricSlotsChanged(a, same), isFalse);

      final moved = layoutLyricSlots(lineCount: 40, anchor: 21, height: 700);
      expect(lyricSlotsChanged(a, moved), isTrue);

      // 行数不同的清单也必须算变化（切歌）。
      expect(lyricSlotsChanged(a, a.take(3).toList()), isTrue);
    });

    test('空歌词不产出任何行', () {
      expect(layoutLyricSlots(lineCount: 0, anchor: 0, height: 600), isEmpty);
      expect(layoutLyricSlots(lineCount: 5, anchor: 0, height: 0), isEmpty);
    });
  });

  testWidgets('LyricsView 在无歌词时也能正常构建', (tester) async {
    await tester.pumpWidget(
      LyricsView(lines: const [], render: _state(const RenderState(wordProgress: 0))),
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(LyricsView), findsOneWidget);
  });

  testWidgets('LyricsView 按高亮状态重绘且不抛异常', (tester) async {
    final render = _state(const RenderState(
      lineIndex: 0,
      wordIndex: 1,
      wordProgress: 0.5,
      lineText: '小河淌水',
      currentWord: '淌水',
    ));
    await tester.pumpWidget(LyricsView(lines: _lines, render: render));
    expect(tester.takeException(), isNull);

    // 扫光推进：不重建 widget，只让当前层重绘。
    render.value = const RenderState(
      lineIndex: 0,
      wordIndex: 1,
      wordProgress: 0.75,
      lineText: '小河淌水',
      currentWord: '淌水',
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 切换到第二行，验证 painter 会随状态重建。
    render.value =
        const RenderState(lineIndex: 1, wordProgress: 0, lineText: '月亮出来');
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌词行没有词级数据时退化为整行绘制', (tester) async {
    await tester.pumpWidget(
      LyricsView(
        lines: _lines,
        render: _state(const RenderState(lineIndex: 1, wordProgress: 0)),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('前奏无当前句时仍能绘制第一句作预告', (tester) async {
    // 真实曲目前奏 14.8 秒都没有当前行（倒数行已在打包期剔除）。
    // 这条路径以前是「把第一句当当前句高亮」，看起来像歌词提前亮了。
    final render = _state(const RenderState(wordProgress: 0));
    await tester.pumpWidget(LyricsView(lines: _lines, render: render));
    expect(tester.takeException(), isNull);
    expect(find.byType(LyricsView), findsOneWidget);

    // 播放推进到第一句后，同一份 lines 必须能正常切到"当前句"。
    render.value =
        const RenderState(lineIndex: 0, wordIndex: 1, wordProgress: 0.5);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('静态行与当前行拆成两张画布，扫光推进不重建静态层', (tester) async {
    // 之前整屏一个 CustomPaint，且 RenderState 没实现 ==，shouldRepaint
    // 每帧都为真——扫光的 60fps 变成了整屏 14 行的重绘。这里锁住分层结构。
    final lines = List<LyricLine>.generate(
      30,
      (i) => LyricLine(
        startMs: i * 1000,
        endMs: i * 1000 + 900,
        text: '第 $i 句',
        words: const <LyricWord>[],
      ),
    );
    final render = _state(
      const RenderState(lineIndex: 15, wordIndex: 0, wordProgress: 0.1),
    );
    Widget build() => Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 400,
            height: 700,
            child: LyricsView(lines: lines, render: render),
          ),
        );

    await tester.pumpWidget(build());
    expect(tester.takeException(), isNull);
    final canvases = find.descendant(
      of: find.byType(LyricsView),
      matching: find.byType(CustomPaint),
    );
    // 一层画所有静态行，一层画当前句的扫光。
    expect(canvases, findsNWidgets(2));
    expect(
      find.descendant(
        of: find.byType(LyricsView),
        matching: find.byType(RepaintBoundary),
      ),
      findsNWidgets(2),
    );

    // 只推进扫光：连 widget 都不重建（没有 setState），结构不变。
    final elementBefore = tester.element(find.byType(LyricsView));
    render.value =
        const RenderState(lineIndex: 15, wordIndex: 0, wordProgress: 0.6);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(canvases, findsNWidgets(2));
    expect(identical(tester.element(find.byType(LyricsView)), elementBefore),
        isTrue);
  });
}
