import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/features/sing/result_overlay.dart';

/// 结果页的三种收尾文案与整页覆盖行为。
///
/// 覆盖这一条是有来历的：结果页早先只铺在歌词区，底部「伴唱 / 结束」还露在
/// 外面，用户能点到已经失效的开关。这里锁住「铺满整页 + 吃掉下层点击」。
void main() {
  group('ResultSummary', () {
    test('没采到麦克风数据时显示未计分', () {
      final s = ResultSummary.from(scored: false, sungCount: 0, average: 0);
      expect(s.scoreText, '未计分');
      expect(s.isNumber, isFalse);
      expect(s.subtitle, contains('不计分'));
    });

    test('开了麦但一句都没唱完时显示未评分', () {
      final s = ResultSummary.from(scored: true, sungCount: 0, average: 0);
      expect(s.scoreText, '未评分');
      expect(s.isNumber, isFalse);
    });

    test('正常出分时主文案是平均分并带评价', () {
      final s = ResultSummary.from(scored: true, sungCount: 12, average: 87);
      expect(s.scoreText, '87');
      expect(s.isNumber, isTrue);
      expect(s.sungCount, 12);
      expect(s.subtitle, ResultSummary.commentFor(87));
    });

    test('评价按分数分档，边界不跳档', () {
      expect(ResultSummary.commentFor(90), contains('原唱'));
      expect(ResultSummary.commentFor(89), isNot(contains('原唱')));
      expect(ResultSummary.commentFor(75), contains('尾音'));
      expect(ResultSummary.commentFor(60), contains('多练'));
      expect(ResultSummary.commentFor(59), contains('找回来'));
    });
  });

  testWidgets('结果页铺满整屏并挡住下层的按钮', (tester) async {
    var underlyingTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            // 模拟被盖住的底部控制区。
            Positioned.fill(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: TextButton(
                  onPressed: () => underlyingTaps++,
                  child: const Text('伴唱'),
                ),
              ),
            ),
            Positioned.fill(
              child: ResultOverlay(
                title: '小河淌水',
                summary: ResultSummary.from(
                  scored: true,
                  sungCount: 8,
                  average: 82,
                ),
                hasRecording: true,
                onReview: () {},
                onRestart: () {},
                onExit: () {},
              ),
            ),
          ],
        ),
      ),
    );

    // 尺寸必须与整屏一致，否则底部会露出控制区。
    final size = tester.getSize(find.byType(ResultOverlay));
    final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
    expect(size.width, screen.width);
    expect(size.height, screen.height);

    // 点「伴唱」原来的位置：事件被结果层吃掉，下层收不到。
    await tester.tapAt(
      tester.getCenter(find.text('伴唱'), warnIfMissed: false),
    );
    await tester.pumpAndSettle();
    expect(underlyingTaps, 0);

    // 结果层自己的出口照常可用。
    expect(find.text('82'), findsOneWidget);
    expect(find.text('回放录音'), findsOneWidget);
    expect(find.text('重唱'), findsOneWidget);
  });

  testWidgets('没有录音时不显示回放入口', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ResultOverlay(
          title: '小河淌水',
          summary: ResultSummary.from(scored: false, sungCount: 0, average: 0),
          hasRecording: false,
          onReview: () {},
          onRestart: () {},
          onExit: () {},
        ),
      ),
    );
    expect(find.text('回放录音'), findsNothing);
    expect(find.text('未计分'), findsOneWidget);
  });

  testWidgets('小屏下不溢出（内容可滚动）', (tester) async {
    tester.view.physicalSize = const Size(320, 420);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: ResultOverlay(
          title: '一首名字特别长的歌曲用来测试省略号',
          summary: ResultSummary.from(scored: true, sungCount: 24, average: 96),
          hasRecording: true,
          onReview: () {},
          onRestart: () {},
          onExit: () {},
        ),
      ),
    );
    // 溢出会以异常形式暴露（RenderFlex overflowed）。
    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(find.text('96'), findsOneWidget);
  });

  testWidgets('重唱与返回都能触发回调', (tester) async {
    var restarts = 0;
    var exits = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ResultOverlay(
          title: '小河淌水',
          summary: ResultSummary.from(scored: true, sungCount: 3, average: 70),
          hasRecording: false,
          onReview: () {},
          onRestart: () => restarts++,
          onExit: () => exits++,
        ),
      ),
    );
    await tester.tap(find.text('重唱'));
    await tester.pump();
    await tester.tap(find.text('返回曲库'));
    await tester.pump();
    expect(restarts, 1);
    expect(exits, 1);
  });
}
