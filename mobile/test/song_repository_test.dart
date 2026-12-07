import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/core/bridge.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/data/imported_index.dart';
import 'package:karaoke_mobile/data/song_repository.dart';

/// 记录每次真正打开包的次数，用来验证缓存有没有生效。
class _FakeReader {
  _FakeReader(this.handler);

  final Future<SongInfo> Function(File file, Directory covers) handler;
  final List<String> calls = <String>[];

  Future<SongInfo> call(File file, Directory covers) {
    calls.add(file.uri.pathSegments.last);
    return handler(file, covers);
  }
}

SongInfo _song(
  File file, {
  String? id,
  String? title,
  String? artist,
  String? cover,
}) {
  return SongInfo(
    songId: id ?? file.uri.pathSegments.last.replaceAll('.kpkg', ''),
    title: title ?? '歌名',
    artist: artist,
    durationMs: 183000,
    filePath: file.path,
    bytes: file.lengthSync(),
    coverPath: cover,
  );
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('karaoke_lib_');
  });

  tearDown(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  File writeKpkg(String name, {int size = 64}) {
    final file = File('${temp.path}/$name');
    file.writeAsBytesSync(List<int>.filled(size, 0));
    return file;
  }

  LocalSongRepository repo(_FakeReader reader) =>
      LocalSongRepository(directory: temp, reader: reader.call);

  group('扫描', () {
    test('按标题排序，坏包单独列出而不是静默丢掉', () async {
      writeKpkg('a.kpkg');
      writeKpkg('b.kpkg');
      writeKpkg('broken.kpkg');
      final reader = _FakeReader((file, _) async {
        final name = file.uri.pathSegments.last;
        if (name == 'broken.kpkg') {
          throw KaraokeBridgeException('kpkg error: zip error: invalid');
        }
        return _song(file, title: name == 'a.kpkg' ? '月亮代表我的心' : '爱一点');
      });

      final snapshot = await repo(reader).loadAll();

      expect(snapshot.songs.map((s) => s.title), ['月亮代表我的心', '爱一点']);
      expect(snapshot.broken, hasLength(1));
      expect(snapshot.broken.single.fileName, 'broken.kpkg');
      expect(snapshot.broken.single.reason, contains('ZIP 结构损坏'));
    });

    test('非 kpkg 文件不参与扫描', () async {
      writeKpkg('a.kpkg');
      File('${temp.path}/readme.txt').writeAsStringSync('x');
      File('${temp.path}/a.kpkg.bak').writeAsBytesSync([1, 2, 3]);
      final reader = _FakeReader((file, _) async => _song(file));

      final snapshot = await repo(reader).loadAll();

      expect(snapshot.songs, hasLength(1));
      expect(reader.calls, ['a.kpkg']);
    });

    test('空目录返回空快照，不写缓存', () async {
      final reader = _FakeReader((file, _) async => _song(file));
      final snapshot = await repo(reader).loadAll();

      expect(snapshot.isEmpty, isTrue);
      expect(File('${temp.path}/.library.json').existsSync(), isFalse);
    });

    test('总占用只算能打开的包', () async {
      writeKpkg('a.kpkg', size: 100);
      writeKpkg('bad.kpkg', size: 900);
      final reader = _FakeReader((file, _) async {
        if (file.path.endsWith('bad.kpkg')) {
          throw KaraokeBridgeException('kpkg error: missing entry: manifest.json');
        }
        return _song(file);
      });

      final snapshot = await repo(reader).loadAll();

      expect(snapshot.bytes, 100);
      expect(snapshot.broken.single.bytes, 900);
    });
  });

  group('缓存', () {
    test('第二次扫描不再打开未变化的包', () async {
      writeKpkg('a.kpkg');
      writeKpkg('b.kpkg');
      final reader = _FakeReader((file, _) async => _song(file));
      final repository = repo(reader);

      await repository.loadAll();
      expect(reader.calls, hasLength(2));

      final second = await repository.loadAll();
      expect(reader.calls, hasLength(2), reason: '命中缓存就不该再解析');
      expect(second.songs, hasLength(2));
      expect(File('${temp.path}/.library.json').existsSync(), isTrue);
    });

    test('包被覆盖（大小变化）后重新解析', () async {
      final file = writeKpkg('a.kpkg', size: 64);
      final reader = _FakeReader((file, _) async => _song(file, title: '旧标题'));
      final repository = repo(reader);

      await repository.loadAll();
      // 覆盖导入：内容变短，mtime 与 size 至少变一个。
      file.writeAsBytesSync(List<int>.filled(32, 1));
      final second = await repository.loadAll();

      expect(reader.calls, hasLength(2));
      expect(second.songs.single.title, '旧标题');
    });

    test('封面文件丢了会重新解析，而不是返回一个指向空文件的路径', () async {
      writeKpkg('a.kpkg');
      final covers = Directory('${temp.path}/covers')..createSync();
      final cover = File('${covers.path}/a.jpg')..writeAsBytesSync([1, 2, 3]);
      final reader = _FakeReader(
        (file, _) async => _song(file, cover: cover.path),
      );
      final repository = repo(reader);

      await repository.loadAll();
      expect(reader.calls, hasLength(1));

      cover.deleteSync();
      await repository.loadAll();
      expect(reader.calls, hasLength(2));
    });

    test('缓存损坏时全量重扫，不抛异常', () async {
      writeKpkg('a.kpkg');
      File('${temp.path}/.library.json').writeAsStringSync('{ 坏掉的 json');
      final reader = _FakeReader((file, _) async => _song(file));

      final snapshot = await repo(reader).loadAll();

      expect(snapshot.songs, hasLength(1));
      expect(reader.calls, hasLength(1));
    });

    test('包被外部删掉后，缓存条目跟着消失', () async {
      final file = writeKpkg('a.kpkg');
      final reader = _FakeReader((file, _) async => _song(file));
      final repository = repo(reader);

      await repository.loadAll();
      file.deleteSync();
      final second = await repository.loadAll();

      expect(second.songs, isEmpty);
      final cache = jsonDecode(
        File('${temp.path}/.library.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect((cache['entries'] as Map).containsKey('a.kpkg'), isFalse);
    });

    test('useCache=false 时每次都重新解析', () async {
      writeKpkg('a.kpkg');
      final reader = _FakeReader((file, _) async => _song(file));
      final repository = LocalSongRepository(
        directory: temp,
        reader: reader.call,
        useCache: false,
      );

      await repository.loadAll();
      await repository.loadAll();

      expect(reader.calls, hasLength(2));
      expect(File('${temp.path}/.library.json').existsSync(), isFalse);
    });
  });

  group('删除', () {
    test('删歌会同时清掉包、封面、缓存与导入映射', () async {
      final file = writeKpkg('退出.kpkg', size: 128);
      final covers = Directory('${temp.path}/covers')..createSync();
      final cover = File('${covers.path}/退出.jpg')..writeAsBytesSync([1]);
      final reader = _FakeReader(
        (file, _) async => _song(file, id: '退出', title: '退出', cover: cover.path),
      );
      final repository = repo(reader);
      final snapshot = await repository.loadAll();

      ImportedIndex(temp).put('tuichu-001.kpkg', '退出');
      expect(ImportedIndex(temp).read(), hasLength(1));

      await repository.delete(snapshot.songs.single);

      expect(file.existsSync(), isFalse);
      expect(cover.existsSync(), isFalse);
      expect(ImportedIndex(temp).read(), isEmpty);
      final cache = jsonDecode(
        File('${temp.path}/.library.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(cache['entries'], isEmpty);

      final after = await repository.loadAll();
      expect(after.songs, isEmpty);
      expect(after.broken, isEmpty);
    });

    test('删歌不会误删别的歌的封面', () async {
      writeKpkg('a.kpkg');
      writeKpkg('b.kpkg');
      final covers = Directory('${temp.path}/covers')..createSync();
      final coverA = File('${covers.path}/a.jpg')..writeAsBytesSync([1]);
      final coverB = File('${covers.path}/b.jpg')..writeAsBytesSync([2]);
      final reader = _FakeReader((file, _) async {
        final isA = file.path.endsWith('a.kpkg');
        return _song(
          file,
          id: isA ? 'a' : 'b',
          title: isA ? 'A' : 'B',
          cover: isA ? coverA.path : coverB.path,
        );
      });
      final repository = repo(reader);
      final snapshot = await repository.loadAll();

      await repository.delete(snapshot.songs.firstWhere((s) => s.songId == 'a'));

      expect(coverA.existsSync(), isFalse);
      expect(coverB.existsSync(), isTrue);
    });

    test('删坏包：文件消失、映射摘掉，好的歌不受影响', () async {
      writeKpkg('good.kpkg');
      writeKpkg('bad.kpkg');
      final reader = _FakeReader((file, _) async {
        if (file.path.endsWith('bad.kpkg')) {
          throw KaraokeBridgeException('kpkg error: json error: bad manifest');
        }
        return _song(file, id: 'good', title: '好歌');
      });
      final repository = repo(reader);
      final snapshot = await repository.loadAll();

      ImportedIndex(temp).put('bad-remote.kpkg', 'bad');
      await repository.deleteBroken(snapshot.broken.single);

      expect(File('${temp.path}/bad.kpkg').existsSync(), isFalse);
      expect(ImportedIndex(temp).read(), isEmpty);

      final after = await repository.loadAll();
      expect(after.broken, isEmpty);
      expect(after.songs.single.title, '好歌');
    });
  });

  group('错误文案', () {
    test('常见错误翻译成人话', () {
      expect(
        describePackageError('kpkg error: missing entry: manifest.json'),
        '缺少 manifest.json，不是 kpkg 包',
      );
      expect(
        describePackageError('kpkg error: missing entry: timeline.json'),
        '缺少 timeline.json，包不完整',
      );
      expect(
        describePackageError('kpkg error: zip error: invalid Zip archive'),
        contains('ZIP 结构损坏'),
      );
      expect(
        describePackageError('kpkg error: json error: expected value'),
        contains('JSON 解析失败'),
      );
      expect(describePackageError(''), '无法打开（原因未知）');
      // 认不出来的原样透出，总比显示"未知错误"有用。
      expect(
        describePackageError('KaraokeBridgeException: 磁盘满了'),
        '磁盘满了',
      );
    });
  });
}
