import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/core/format.dart';
import 'package:karaoke_mobile/data/work.dart';
import 'package:karaoke_mobile/data/work_repository.dart';
import 'package:karaoke_mobile/features/works/works_page.dart';
import 'package:karaoke_mobile/services/audio_service.dart';

class _FakeAudio extends AudioService {
  String? opened;
  int closeCount = 0;

  @override
  Future<void> openReview(String path) async {
    opened = path;
  }

  @override
  Future<void> reviewPlay() async {}

  @override
  Future<void> reviewPause() async {}

  @override
  Future<void> reviewSeek(int positionMs) async {}

  @override
  Future<ReviewSnapshot> reviewSnapshot() async => const ReviewSnapshot();

  @override
  Future<void> closeReview() async {
    closeCount++;
  }
}

/// 作品页测试。
///
/// 列表数据走 `loader` 注入而不是真读磁盘：`testWidgets` 跑在 FakeAsync 里，
/// `dart:io` 的完成回调不会被推进，页面会永远停在 loading。磁盘语义（原子写、
/// 坏索引、删除顺序）由 `work_repository_test` 用真实文件覆盖。
void main() {
  late Directory root;
  late WorkRepository repo;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('karaoke_works_page');
    repo = WorkRepository(root: Directory('${root.path}/works'));
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Work make({
    String title = '退出',
    String artist = '夏婉安',
    int score = 88,
    String format = 'm4a',
    int durationMs = 192000,
    DateTime? at,
    bool withAlt = false,
  }) {
    return Work(
      id: '${at?.millisecondsSinceEpoch ?? 1}',
      songTitle: title,
      artist: artist,
      score: score,
      grade: score > 0 ? gradeFor(score) : '',
      sungLines: 10,
      durationMs: durationMs,
      createdAt: at ?? DateTime(2026, 12, 4, 8, 5),
      audioFile: '1.$format',
      format: format,
      bytes: 2048,
      altAudioFile: withAlt ? '1-live.wav' : null,
      altFormat: withAlt ? 'wav' : null,
      altBytes: withAlt ? 4096 : 0,
    );
  }

  Future<void> pumpPage(
    WidgetTester tester, {
    AudioService? audio,
    List<Work> works = const <Work>[],
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: WorksPage(
        repository: repo,
        audio: audio ?? _FakeAudio(),
        loader: () async => works,
      ),
    ));
    // Future.value 在 microtask 里完成，pump 一次就够切出 loading。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  group('纯函数', () {
    test('时长格式', () {
      expect(formatDuration(0), '0:00');
      expect(formatDuration(192000), '3:12');
      expect(formatDuration(61000), '1:01');
      expect(formatDuration(-5), '0:00');
    });

    test('体积格式', () {
      expect(formatBytes(512), '512 B');
      expect(formatBytes(2048), '2 KB');
      expect(formatBytes(1572864), '1.5 MB');
    });

    test('日期不带年份', () {
      expect(formatDate(DateTime(2026, 12, 4, 8, 5)), '12-04 08:05');
    });

    test('副标题：空歌手不会留下前导分隔符', () {
      final work = make(artist: '', score: 0, format: 'wav', durationMs: 1000);
      final text = workSubtitle(work);
      expect(text.startsWith('0:01'), isTrue);
      expect(text.contains('现场版'), isTrue);
    });

    test('副标题包含歌手、格式与时间', () {
      expect(
        workSubtitle(make()),
        '夏婉安 · 3:12 · 混音版 · 12-04 08:05',
      );
    });

    test('双音轨作品的副标题标明两条都可听', () {
      expect(
        workSubtitle(make(withAlt: true)),
        '夏婉安 · 3:12 · 混音版 + 现场版 · 12-04 08:05',
      );
    });
  });

  group('页面', () {
    testWidgets('空态给出怎么产生作品', (tester) async {
      await pumpPage(tester);

      expect(find.text('还没有作品'), findsOneWidget);
      expect(find.textContaining('保存作品'), findsOneWidget);
    });

    testWidgets('列出作品：歌名、分数、副标题与总占用', (tester) async {
      await pumpPage(tester, works: [make()]);

      expect(find.text('退出'), findsOneWidget);
      expect(find.text('88'), findsOneWidget);
      expect(find.text('A'), findsOneWidget, reason: '等级徽章');
      expect(find.textContaining('3:12'), findsOneWidget);
      expect(find.textContaining('1 首'), findsOneWidget);
      expect(find.textContaining('2 KB'), findsOneWidget);
    });

    testWidgets('未计分作品显示破折号而不是 D', (tester) async {
      await pumpPage(tester, works: [make(score: 0, format: 'wav')]);

      expect(find.text('—'), findsWidgets);
      expect(find.text('D'), findsNothing);
    });

    testWidgets('总占用把两条音轨都算进去', (tester) async {
      await pumpPage(tester, works: [make(withAlt: true)]);

      // 2048 + 4096 = 6144 → 6 KB。只算主音轨会显示 2 KB。
      expect(find.textContaining('6 KB'), findsOneWidget);
      expect(find.textContaining('1 首'), findsOneWidget);
    });

    testWidgets('点条目打开回放面板，标题用歌名', (tester) async {
      final audio = _FakeAudio();
      await pumpPage(tester, audio: audio, works: [make()]);

      await tester.tap(find.text('退出'));
      // 面板里有 100ms 的进度轮询，不能用 pumpAndSettle。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(audio.opened, isNotNull);
      expect(audio.opened, endsWith('1.m4a'));
      expect(find.text('退出'), findsWidgets);

      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(audio.closeCount, greaterThanOrEqualTo(1));
    });

    testWidgets('双音轨作品回放：默认成品，可切到现场版', (tester) async {
      final audio = _FakeAudio();
      await pumpPage(tester, audio: audio, works: [make(withAlt: true)]);

      await tester.tap(find.text('退出'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(audio.opened, endsWith('1.m4a'));

      await tester.tap(find.text('现场版'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(audio.opened, endsWith('1-live.wav'));
      expect(audio.opened, isNot(endsWith('1.m4a')));

      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('滑动删除会先弹确认框，取消后条目还在', (tester) async {
      await pumpPage(tester, works: [make()]);

      await tester.drag(find.byType(Dismissible), const Offset(-500, 0));
      await tester.pumpAndSettle();

      expect(find.text('删除作品？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(find.text('退出'), findsOneWidget);
    });
  });
}
