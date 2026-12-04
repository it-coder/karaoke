import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/data/work.dart';
import 'package:karaoke_mobile/data/work_repository.dart';

/// 作品数据层：真实文件系统（临时目录），不 mock。
///
/// 这里最容易错的是「索引与文件的一致性」——索引写了文件没复制、文件删了索引
/// 还留着。这类问题在 UI 上表现为"点开报错"或"列表里多一条空白"，很难复现，
/// 只能靠真实文件断言。
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('karaoke_works_test');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<File> makeSource(String name, {int bytes = 64}) async {
    final file = File('${root.path}/$name');
    await file.writeAsBytes(List<int>.filled(bytes, 7));
    return file;
  }

  WorkRepository repo() => WorkRepository(root: Directory('${root.path}/works'));

  group('评级', () {
    test('阈值与评价分档对齐', () {
      expect(gradeFor(100), 'S');
      expect(gradeFor(90), 'S');
      expect(gradeFor(89), 'A');
      expect(gradeFor(80), 'A');
      expect(gradeFor(79), 'B');
      expect(gradeFor(70), 'B');
      expect(gradeFor(69), 'C');
      expect(gradeFor(60), 'C');
      expect(gradeFor(59), 'D');
      expect(gradeFor(0), 'D');
    });
  });

  group('保存', () {
    test('复制音频并写入索引，原文件保留', () async {
      final source = await makeSource('mix_1.m4a', bytes: 128);
      final work = await repo().save(
        sourcePath: source.path,
        songTitle: '退出',
        artist: '夏婉安',
        score: 88,
        sungLines: 12,
        durationMs: 61000,
        format: 'm4a',
      );

      expect(work.grade, 'A');
      expect(work.mixed, isTrue);
      expect(work.bytes, 128);
      expect(await source.exists(), isTrue, reason: '源文件属于 cache，不能挪走');

      final saved = File('${root.path}/works/${work.audioFile}');
      expect(await saved.exists(), isTrue);

      final all = await repo().loadAll();
      expect(all, hasLength(1));
      expect(all.single.songTitle, '退出');
      expect(all.single.score, 88);
      expect(all.single.sungLines, 12);
    });

    test('未计分时评级为空', () async {
      final source = await makeSource('rec.wav');
      final work = await repo().save(
        sourcePath: source.path,
        songTitle: '泡沫',
        artist: '',
        score: 0,
        sungLines: 0,
        durationMs: 30000,
        format: 'wav',
      );
      expect(work.grade, '');
      expect(work.scored, isFalse);
      expect(work.mixed, isFalse);
      expect(work.audioFile, endsWith('.wav'));
    });

    test('多条按时间倒序，最新的在最前', () async {
      final a = await makeSource('a.m4a');
      final b = await makeSource('b.m4a');
      final repository = repo();
      await repository.save(
        sourcePath: a.path,
        songTitle: '第一首',
        artist: '',
        score: 70,
        sungLines: 5,
        durationMs: 1000,
        format: 'm4a',
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await repository.save(
        sourcePath: b.path,
        songTitle: '第二首',
        artist: '',
        score: 80,
        sungLines: 6,
        durationMs: 2000,
        format: 'm4a',
      );

      final all = await repository.loadAll();
      expect(all.map((w) => w.songTitle), ['第二首', '第一首']);
    });

    test('源文件不存在时报错且不留下索引条目', () async {
      final repository = repo();
      await expectLater(
        repository.save(
          sourcePath: '${root.path}/nope.m4a',
          songTitle: 'x',
          artist: '',
          score: 1,
          sungLines: 1,
          durationMs: 1,
          format: 'm4a',
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await repository.loadAll(), isEmpty);
    });

    test('并发保存不会互相覆盖索引', () async {
      final repository = repo();
      final sources = <File>[
        for (var i = 0; i < 4; i++) await makeSource('c$i.m4a'),
      ];
      await Future.wait([
        for (var i = 0; i < sources.length; i++)
          repository.save(
            sourcePath: sources[i].path,
            songTitle: '歌$i',
            artist: '',
            score: 60 + i,
            sungLines: 1,
            durationMs: 1000,
            format: 'm4a',
          ),
      ]);
      expect(await repository.loadAll(), hasLength(4));
    });
  });

  group('删除', () {
    test('删掉索引条目与音频文件', () async {
      final source = await makeSource('x.m4a');
      final repository = repo();
      final work = await repository.save(
        sourcePath: source.path,
        songTitle: 'x',
        artist: '',
        score: 90,
        sungLines: 3,
        durationMs: 1000,
        format: 'm4a',
      );

      await repository.delete(work);
      expect(await repository.loadAll(), isEmpty);
      expect(
        await File('${root.path}/works/${work.audioFile}').exists(),
        isFalse,
      );
    });

    test('文件已被外部删掉时删除不报错', () async {
      final source = await makeSource('y.m4a');
      final repository = repo();
      final work = await repository.save(
        sourcePath: source.path,
        songTitle: 'y',
        artist: '',
        score: 90,
        sungLines: 3,
        durationMs: 1000,
        format: 'm4a',
      );
      await File('${root.path}/works/${work.audioFile}').delete();

      await repository.delete(work);
      expect(await repository.loadAll(), isEmpty);
    });
  });

  group('容错', () {
    test('索引损坏时返回空列表并把坏文件留档', () async {
      final dir = Directory('${root.path}/works');
      await dir.create(recursive: true);
      await File('${dir.path}/index.json').writeAsString('{"不是": "数组"');

      expect(await repo().loadAll(), isEmpty);
      expect(await File('${dir.path}/index.json.bad').exists(), isTrue);
    });

    test('坏条目被跳过，好条目照常列出', () async {
      final dir = Directory('${root.path}/works');
      await dir.create(recursive: true);
      await File('${dir.path}/1.m4a').writeAsBytes([1, 2, 3]);
      await File('${dir.path}/index.json').writeAsString(jsonEncode([
        {'id': '1', 'audio': '1.m4a', 'title': '好条目', 'score': 80},
        {'title': '缺 id 与音频'},
        'not a map',
      ]));

      final all = await repo().loadAll();
      expect(all, hasLength(1));
      expect(all.single.songTitle, '好条目');
      expect(all.single.grade, 'A', reason: 'grade 缺失时按 score 补算');
    });

    test('音频文件不见了就不列出来', () async {
      final dir = Directory('${root.path}/works');
      await dir.create(recursive: true);
      await File('${dir.path}/index.json').writeAsString(jsonEncode([
        {'id': '1', 'audio': '1.m4a', 'title': '幽灵', 'score': 80},
      ]));
      expect(await repo().loadAll(), isEmpty);
    });
  });
}
