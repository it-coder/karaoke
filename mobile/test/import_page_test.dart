import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:karaoke_mobile/data/song_import_service.dart';
import 'package:karaoke_mobile/data/webdav_client.dart';
import 'package:karaoke_mobile/features/library/import_page.dart';

/// 只验证导入页的状态机：未配置 → 引导、401 → 错误页、列表 → 下载 → 标记已导入，
/// 以及目录导航（进子目录 / 面包屑回退 / 失败留在原地）。
///
/// 网络协议本身由 `webdav_client_test.dart` 用真实 HttpServer 覆盖；
/// 这里换成 fake client，避免在 widget test 的 FakeAsync 环境里等真实 socket
/// （那样会永久挂起）。
class _FakeClient extends WebDavClient {
  _FakeClient({
    required super.settings,
    this.entries = const [],
    this.failure,
    this.tree = const {},
  });

  /// 根目录的条目。`tree` 里没有 `''` 时用它。
  final List<WebDavEntry> entries;
  final WebDavException? failure;

  /// 相对路径 → 该目录的条目。键为空串表示根目录。
  final Map<String, List<WebDavEntry>> tree;

  /// 记录每次实际请求的路径，用来验证缓存与 `..` 处理。
  final List<String> requested = <String>[];

  /// 假包体：只要是非空 ZIP 即可，探测逻辑由 song_import_service_test 覆盖。
  static const bytes = [1, 2, 3, 4];

  int downloadCount = 0;

  @override
  Future<List<WebDavEntry>> list({String? path}) async {
    final key = path ?? '';
    requested.add(key);
    if (failure != null) throw failure!;
    final listed = tree[key];
    if (listed != null) return listed;
    if (key.isEmpty) return entries;
    throw WebDavException(
      WebDavErrorKind.notFound,
      '服务器上找不到该路径（404）',
      detail: '/$key → HTTP 404',
    );
  }

  @override
  Future<int> download(
    WebDavEntry entry,
    File target, {
    void Function(int received, int total)? onProgress,
  }) async {
    downloadCount++;
    if (failure != null) throw failure!;
    target.parent.createSync(recursive: true);
    target.writeAsBytesSync(bytes);
    onProgress?.call(bytes.length, bytes.length);
    return bytes.length;
  }

  @override
  void close() {}
}

Future<void> _pumpFrames(WidgetTester tester, {int frames = 16}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

const _baseUrl = 'http://fake.local/karaoke';

WebDavEntry _entry(String name, {int size = 1024}) => WebDavEntry(
      name: name,
      uri: Uri.parse('$_baseUrl/$name'),
      sizeBytes: size,
      isCollection: false,
    );

WebDavEntry _dir(String name) => WebDavEntry(
      name: name,
      uri: Uri.parse('$_baseUrl/$name/'),
      sizeBytes: 0,
      isCollection: true,
    );

SongImportService _service(WebDavDownloader downloader, Directory temp) {
  return SongImportService(
    downloader: downloader,
    probe: (_) async => const KpkgProbeInfo(
      songId: 'unused',
      title: 'unused',
      durationMs: 0,
    ),
    directory: temp,
  );
}

/// 准备一个"地址已配置、远端条目由参数决定"的导入页。
Widget _page(
  List<WebDavEntry> entries,
  Directory temp, {
  Map<String, List<WebDavEntry>> tree = const {},
}) {
  SharedPreferences.setMockInitialValues({'webdav.base_url': _baseUrl});
  return MaterialApp(
    home: ImportPage(
      // 同一个测试里换一批远端条目重 pump 时，没有 key 会复用旧 State，
      // 页面仍显示上一次的结果。
      key: UniqueKey(),
      clientFactory: (settings) {
        final client =
            _FakeClient(settings: settings, entries: entries, tree: tree);
        _lastClient = client;
        return client;
      },
      serviceFactory: (downloader) => _service(downloader, temp),
    ),
  );
}

/// 最近一次构造的 fake client，测试里用来读请求记录。
_FakeClient? _lastClient;

void main() {
  testWidgets('未配置时给出引导，而不是空白列表', (tester) async {
    SharedPreferences.setMockInitialValues({});

    await tester.pumpWidget(const MaterialApp(home: ImportPage()));
    await _pumpFrames(tester);

    expect(find.text('还没有配置 WebDAV'), findsOneWidget);
    expect(find.text('去设置'), findsOneWidget);
  });

  testWidgets('401 显示认证失败，并给出检查设置的入口', (tester) async {
    final temp = Directory.systemTemp.createTempSync('import_page_401');
    addTearDown(() => temp.deleteSync(recursive: true));

    SharedPreferences.setMockInitialValues({'webdav.base_url': _baseUrl});

    await tester.pumpWidget(
      MaterialApp(
        home: ImportPage(
          clientFactory: (settings) => _FakeClient(
            settings: settings,
            failure: const WebDavException(
              WebDavErrorKind.unauthorized,
              '认证失败（401）：账号或密码不正确',
              detail: '/ → HTTP 401',
              hint: '到设置里重新填写用户名与密码',
            ),
          ),
          serviceFactory: (downloader) => _service(downloader, temp),
        ),
      ),
    );
    await _pumpFrames(tester);

    expect(find.textContaining('认证失败'), findsOneWidget);
    expect(find.text('检查设置'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('只列 kpkg；下载成功后标记已在本地并回调刷新', (tester) async {
    final temp = Directory.systemTemp.createTempSync('import_page');
    addTearDown(() => temp.deleteSync(recursive: true));

    SharedPreferences.setMockInitialValues({'webdav.base_url': _baseUrl});

    var importedCallbacks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ImportPage(
          onImported: () => importedCallbacks++,
          clientFactory: (settings) => _FakeClient(
            settings: settings,
            entries: [_entry('退出-8f2f99cd.kpkg', size: 4), _entry('notes.txt')],
          ),
          serviceFactory: (downloader) => SongImportService(
            downloader: downloader,
            probe: (_) async => const KpkgProbeInfo(
              songId: '退出-8f2f99cd',
              title: '退出',
              artist: '夏婉安',
              durationMs: 183409,
            ),
            directory: temp,
          ),
        ),
      ),
    );
    await _pumpFrames(tester);

    expect(find.text('退出-8f2f99cd'), findsOneWidget);
    expect(find.text('notes.txt'), findsNothing);

    await tester.tap(find.byTooltip('下载'));
    await _pumpFrames(tester);

    expect(find.textContaining('已在本地'), findsOneWidget);
    expect(importedCallbacks, 1);
    expect(File('${temp.path}/退出-8f2f99cd.kpkg').existsSync(), isTrue);
    expect(Directory('${temp.path}/.incoming').listSync(), isEmpty);
  });

  testWidgets('探测失败时提示不是有效 kpkg，且不写入曲库', (tester) async {
    final temp = Directory.systemTemp.createTempSync('import_page_bad');
    addTearDown(() => temp.deleteSync(recursive: true));

    SharedPreferences.setMockInitialValues({'webdav.base_url': _baseUrl});

    await tester.pumpWidget(
      MaterialApp(
        home: ImportPage(
          clientFactory: (settings) =>
              _FakeClient(settings: settings, entries: [_entry('broken.kpkg')]),
          serviceFactory: (downloader) => SongImportService(
            downloader: downloader,
            probe: (_) async => throw Exception('不是 zip'),
            directory: temp,
          ),
        ),
      ),
    );
    await _pumpFrames(tester);

    expect(find.text('broken'), findsOneWidget);
    await tester.tap(find.byTooltip('下载'));
    await _pumpFrames(tester);

    expect(find.textContaining('不是有效的 kpkg'), findsOneWidget);
    expect(
      temp.listSync().whereType<File>().where((f) => f.path.endsWith('.kpkg')),
      isEmpty,
    );
  });

  // 下面两条锁住"空列表要能自证原因"。之前只显示一句"没有 .kpkg"，
  // 用户分不清是目录空、放错目录、还是后缀被改过。
  testWidgets('目录空与"有文件但没有 kpkg"给不同提示', (tester) async {
    final empty = Directory.systemTemp.createTempSync('import_page_empty');
    addTearDown(() => empty.deleteSync(recursive: true));

    await tester.pumpWidget(_page(const [], empty));
    await _pumpFrames(tester);
    expect(find.text('远端目录是空的'), findsOneWidget);
    expect(find.text('这个目录里没有 .kpkg'), findsNothing);

    final temp = Directory.systemTemp.createTempSync('import_page_nokpkg');
    addTearDown(() => temp.deleteSync(recursive: true));
    await tester.pumpWidget(_page([_entry('notes.txt')], temp));
    await _pumpFrames(tester);
    expect(find.text('这个目录里没有 .kpkg'), findsOneWidget);
    expect(find.textContaining('notes.txt'), findsOneWidget);
  });

  testWidgets('后缀被改过时点名提示，而不是只说没有 kpkg', (tester) async {
    final temp = Directory.systemTemp.createTempSync('import_page_suffix');
    addTearDown(() => temp.deleteSync(recursive: true));

    await tester.pumpWidget(
      _page([_entry('退出-8f2f99cd.kpkg.zip')], temp),
    );
    await _pumpFrames(tester);

    expect(find.textContaining('后缀不对'), findsOneWidget);
    expect(find.textContaining('退出-8f2f99cd.kpkg.zip'), findsOneWidget);
  });

  group('目录导航', () {
    testWidgets('子目录与 kpkg 混排，点进去后列表换成子目录内容', (tester) async {
      final temp = Directory.systemTemp.createTempSync('import_page_nav');
      addTearDown(() => temp.deleteSync(recursive: true));

      await tester.pumpWidget(_page(
        const [],
        temp,
        tree: {
          '': [_dir('流行'), _entry('root.kpkg')],
          '流行': [_dir('周杰伦'), _entry('qinghuaci.kpkg')],
        },
      ));
      await _pumpFrames(tester);

      // 根目录：目录排在文件前面。
      expect(find.text('流行'), findsOneWidget);
      expect(find.text('root'), findsOneWidget);

      await tester.tap(find.text('流行'));
      await _pumpFrames(tester);

      // 面包屑变成 karaoke / 流行，列表换成下一层。
      expect(find.text('周杰伦'), findsOneWidget);
      expect(find.text('qinghuaci'), findsOneWidget);
      expect(find.text('root'), findsNothing);
      expect(find.text('karaoke'), findsOneWidget);
      // 当前目录名同时出现在面包屑与列表里的上一级，故至少一个。
      expect(find.text('流行'), findsOneWidget);
    });

    testWidgets('点面包屑根回到上一层，且走缓存不重复请求', (tester) async {
      final temp = Directory.systemTemp.createTempSync('import_page_crumb');
      addTearDown(() => temp.deleteSync(recursive: true));

      await tester.pumpWidget(_page(
        const [],
        temp,
        tree: {
          '': [_dir('流行')],
          '流行': [_entry('a.kpkg')],
        },
      ));
      await _pumpFrames(tester);
      await tester.tap(find.text('流行'));
      await _pumpFrames(tester);
      expect(find.text('a'), findsOneWidget);

      final requestsAfterEnter = _lastClient!.requested.length;
      await tester.tap(find.text('karaoke'));
      await _pumpFrames(tester);

      expect(find.text('流行'), findsOneWidget);
      expect(find.text('a'), findsNothing);
      // 退回上一层用缓存：NAS 上每次 PROPFIND 几百毫秒，退一步就重拉会明显发滞。
      expect(_lastClient!.requested.length, requestsAfterEnter);
    });

    testWidgets('进子目录失败时留在原地并提示，不把整页切成错误态', (tester) async {
      final temp = Directory.systemTemp.createTempSync('import_page_fail');
      addTearDown(() => temp.deleteSync(recursive: true));

      await tester.pumpWidget(_page(
        const [],
        temp,
        // `坏目录` 不在 tree 里，fake 会抛 404。
        tree: {
          '': [_dir('坏目录'), _entry('ok.kpkg')],
        },
      ));
      await _pumpFrames(tester);

      await tester.tap(find.text('坏目录'));
      await _pumpFrames(tester);

      expect(find.textContaining('打不开「坏目录」'), findsOneWidget);
      // 上一级还在：用户不用退回去重来。
      expect(find.text('ok'), findsOneWidget);
      expect(find.text('检查设置'), findsNothing);
    });

    testWidgets('非 kpkg 文件折叠成一行提示，不占列表行', (tester) async {
      final temp = Directory.systemTemp.createTempSync('import_page_hidden');
      addTearDown(() => temp.deleteSync(recursive: true));

      await tester.pumpWidget(_page(
        [_entry('a.kpkg'), _entry('cover.jpg'), _entry('notes.txt')],
        temp,
      ));
      await _pumpFrames(tester);

      expect(find.text('a'), findsOneWidget);
      expect(find.text('cover.jpg'), findsNothing);
      expect(find.text('另有 2 个非 .kpkg 文件未列出'), findsOneWidget);
    });

    testWidgets('子目录是空的时提示带"上一级"入口', (tester) async {
      final temp = Directory.systemTemp.createTempSync('import_page_empty_sub');
      addTearDown(() => temp.deleteSync(recursive: true));

      await tester.pumpWidget(_page(
        const [],
        temp,
        tree: {
          '': [_dir('空文件夹')],
          '空文件夹': const [],
        },
      ));
      await _pumpFrames(tester);
      await tester.tap(find.text('空文件夹'));
      await _pumpFrames(tester);

      expect(find.text('「空文件夹」是空的'), findsOneWidget);
      expect(find.text('上一级'), findsOneWidget);
      expect(find.text('检查设置'), findsNothing);
    });
  });
}
