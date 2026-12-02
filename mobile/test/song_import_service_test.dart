import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:karaoke_mobile/data/song_import_service.dart';
import 'package:karaoke_mobile/data/webdav_client.dart';

class _FakeDownloader implements WebDavDownloader {
  _FakeDownloader({
    this.payload = const [1, 2, 3, 4],
    this.error,
  });

  List<int> payload;
  final Object? error;
  int calls = 0;

  @override
  Future<int> download(
    WebDavEntry entry,
    File target, {
    void Function(int received, int total)? onProgress,
  }) async {
    calls++;
    if (error != null) throw error!;
    await target.parent.create(recursive: true);
    await target.writeAsBytes(payload);
    onProgress?.call(payload.length, payload.length);
    return payload.length;
  }
}

WebDavEntry _entry(String name) => WebDavEntry(
      name: name,
      uri: Uri.parse('http://nas.local/karaoke/$name'),
      sizeBytes: 1024,
      isCollection: false,
    );

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('karaoke_import');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  SongImportService serviceWith({
    required WebDavDownloader downloader,
    required KpkgProbe probe,
  }) {
    return SongImportService(
      downloader: downloader,
      probe: probe,
      directory: root,
    );
  }

  group('成功路径', () {
    test('用 song_id 命名落盘，且不留 .part', () async {
      final downloader = _FakeDownloader();
      final service = serviceWith(
        downloader: downloader,
        probe: (_) async => const KpkgProbeInfo(
          songId: '退出-8f2f99cd',
          title: '退出',
          artist: '夏婉安',
          durationMs: 183409,
        ),
      );

      final outcome = await service.import(_entry('whatever.kpkg'));

      expect(outcome.info.title, '退出');
      expect(outcome.overwritten, isFalse);
      expect(outcome.bytes, 4);
      expect(outcome.targetPath, endsWith('/退出-8f2f99cd.kpkg'));
      expect(await File(outcome.targetPath).exists(), isTrue);

      final incoming = Directory('${root.path}/.incoming');
      expect(incoming.listSync(), isEmpty);
    });

    test('同 song_id 再导入 → 覆盖，内容换新，无 .bak 残留', () async {
      final downloader = _FakeDownloader(payload: const [1, 2, 3]);
      final service = serviceWith(
        downloader: downloader,
        probe: (_) async => const KpkgProbeInfo(
          songId: 'same-id',
          title: '同名',
          durationMs: 1000,
        ),
      );

      await service.import(_entry('v1.kpkg'));
      downloader.payload = const [9, 9, 9, 9, 9];
      final second = await service.import(_entry('v2.kpkg'));

      expect(second.overwritten, isTrue);
      expect(await File(second.targetPath).readAsBytes(), [9, 9, 9, 9, 9]);
      expect(File('${second.targetPath}.bak').existsSync(), isFalse);
      expect(
        root.listSync().whereType<File>().where((f) => f.path.endsWith('.kpkg')),
        hasLength(1),
      );
    });

    test('localFileNames 反映实际落盘文件名', () async {
      final service = serviceWith(
        downloader: _FakeDownloader(),
        probe: (_) async => const KpkgProbeInfo(
          songId: 'a',
          title: 'A',
          durationMs: 1000,
        ),
      );
      await service.import(_entry('x.kpkg'));
      expect(await service.localFileNames(), {'a.kpkg', 'x.kpkg'});
    });

    test('远端名与落盘名不同时，重建服务后仍能标出"已在本地"', () async {
      // 真实情况：远端叫 `tuichu-001.kpkg`，落盘叫 `<song_id>.kpkg`。
      // 只按文件名比对会让用户重进导入页后看到"未导入"，反复重下十几 MB。
      Future<KpkgProbeInfo> probe(File _) async => const KpkgProbeInfo(
            songId: '退出-8f2f99cd',
            title: '退出',
            durationMs: 183409,
          );
      await serviceWith(downloader: _FakeDownloader(), probe: probe)
          .import(_entry('tuichu-001.kpkg'));

      // 新实例模拟"退出页面再进来"。
      final reopened =
          serviceWith(downloader: _FakeDownloader(), probe: probe);
      final names = await reopened.localFileNames();

      expect(names, contains('tuichu-001.kpkg'));
      expect(names, contains('退出-8f2f99cd.kpkg'));
    });

    test('索引文件损坏时不影响判断，也不抛错', () async {
      final service = serviceWith(
        downloader: _FakeDownloader(),
        probe: (_) async => const KpkgProbeInfo(
          songId: 'b',
          title: 'B',
          durationMs: 1000,
        ),
      );
      await service.import(_entry('y.kpkg'));
      File('${root.path}/.imported.json').writeAsStringSync('{ 坏掉的 json');

      expect(await service.localFileNames(), contains('b.kpkg'));
    });

    test('索引指向的文件已被删除时，不再标"已在本地"', () async {
      final service = serviceWith(
        downloader: _FakeDownloader(),
        probe: (_) async => const KpkgProbeInfo(
          songId: 'c',
          title: 'C',
          durationMs: 1000,
        ),
      );
      final outcome = await service.import(_entry('z.kpkg'));
      File(outcome.targetPath).deleteSync();

      expect(await service.localFileNames(), isNot(contains('z.kpkg')));
    });
  });

  group('失败路径', () {
    test('探测失败 → invalidPackage，曲库不新增文件', () async {
      final service = serviceWith(
        downloader: _FakeDownloader(),
        probe: (_) async => throw Exception('zip 损坏'),
      );

      await expectLater(
        service.import(_entry('bad.kpkg')),
        throwsA(
          isA<ImportException>().having(
            (e) => e.kind,
            'kind',
            ImportErrorKind.invalidPackage,
          ),
        ),
      );

      expect(
        root.listSync().whereType<File>().where((f) => f.path.endsWith('.kpkg')),
        isEmpty,
      );
      expect(Directory('${root.path}/.incoming').listSync(), isEmpty);
    });

    test('下载抛 WebDavException → 归类为 download 并保留原始异常', () async {
      const networkError = WebDavException(
        WebDavErrorKind.network,
        '无法连接到服务器',
        hint: '检查地址',
      );
      final service = serviceWith(
        downloader: _FakeDownloader(error: networkError),
        probe: (_) async => const KpkgProbeInfo(
          songId: 'a',
          title: 'A',
          durationMs: 1000,
        ),
      );

      try {
        await service.import(_entry('a.kpkg'));
        fail('应当抛错');
      } on ImportException catch (e) {
        expect(e.kind, ImportErrorKind.download);
        expect(e.message, '无法连接到服务器');
        expect(e.hint, '检查地址');
        expect(e.cause, same(networkError));
      }
    });

    test('0 字节 → invalidPackage，不写入曲库', () async {
      final service = serviceWith(
        downloader: _FakeDownloader(payload: const []),
        probe: (_) async => const KpkgProbeInfo(
          songId: 'a',
          title: 'A',
          durationMs: 1000,
        ),
      );

      await expectLater(
        service.import(_entry('empty.kpkg')),
        throwsA(
          isA<ImportException>().having(
            (e) => e.kind,
            'kind',
            ImportErrorKind.invalidPackage,
          ),
        ),
      );
      expect(
        root.listSync().whereType<File>().where((f) => f.path.endsWith('.kpkg')),
        isEmpty,
      );
    });

    test('cleanupStaleParts 清掉遗留临时文件', () async {
      final incoming = Directory('${root.path}/.incoming');
      await incoming.create(recursive: true);
      await File('${incoming.path}/1.part').writeAsBytes([0]);
      await File('${incoming.path}/2.part').writeAsBytes([0]);

      final service = serviceWith(
        downloader: _FakeDownloader(),
        probe: (_) async => const KpkgProbeInfo(
          songId: 'a',
          title: 'A',
          durationMs: 1000,
        ),
      );
      expect(await service.cleanupStaleParts(), 2);
      expect(incoming.listSync(), isEmpty);
    });
  });

  group('safeFileName', () {
    test('去掉路径分隔符等非法字符', () {
      expect(safeFileName('a/b:c*d?'), 'a_b_c_d');
      expect(safeFileName('../../etc/passwd'), '.._.._etc_passwd');
    });

    test('中文保留，超长截断', () {
      expect(safeFileName('退出-8f2f99cd'), '退出-8f2f99cd');
      expect(safeFileName('x' * 200).length, 80);
    });

    test('空值兜底为 song', () {
      expect(safeFileName('   '), 'song');
      expect(safeFileName('___'), 'song');
    });
  });
}
