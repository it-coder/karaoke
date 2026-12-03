import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:karaoke_mobile/data/song_import_service.dart';
import 'package:karaoke_mobile/data/webdav_client.dart';
import 'package:karaoke_mobile/data/webdav_settings.dart';
import 'package:karaoke_mobile/features/library/import_page.dart';

/// 只验证导入页的状态机：未配置 → 引导、401 → 错误页、列表 → 下载 → 标记已导入。
///
/// 网络协议本身由 `webdav_client_test.dart` 用真实 HttpServer 覆盖；
/// 这里换成 fake client，避免在 widget test 的 FakeAsync 环境里等真实 socket
/// （那样会永久挂起）。
class _FakeClient extends WebDavClient {
  _FakeClient({
    this.entries = const [],
    this.failure,
  }) : super(settings: const WebDavSettings(baseUrl: 'http://fake.local'));

  final List<WebDavEntry> entries;
  final WebDavException? failure;

  /// 假包体：只要是非空 ZIP 即可，探测逻辑由 song_import_service_test 覆盖。
  static const bytes = [1, 2, 3, 4];

  int downloadCount = 0;

  @override
  Future<List<WebDavEntry>> list() async {
    if (failure != null) throw failure!;
    return entries;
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

Future<void> _pumpFrames(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

WebDavEntry _entry(String name, {int size = 1024}) => WebDavEntry(
      name: name,
      uri: Uri.parse('http://fake.local/$name'),
      sizeBytes: size,
      isCollection: false,
    );

WebDavEntry _dir(String name) => WebDavEntry(
      name: name,
      uri: Uri.parse('http://fake.local/$name/'),
      sizeBytes: 0,
      isCollection: true,
    );

/// 准备一个"地址已配置、远端条目由参数决定"的导入页。
Widget _page(List<WebDavEntry> entries, Directory temp) {
  SharedPreferences.setMockInitialValues({
    'webdav.base_url': 'http://fake.local',
  });
  return MaterialApp(
    home: ImportPage(
      // 同一个测试里换一批远端条目重 pump 时，没有 key 会复用旧 State，
      // 页面仍显示上一次的结果。
      key: UniqueKey(),
      clientFactory: (_) => _FakeClient(entries: entries),
      serviceFactory: (downloader) => SongImportService(
        downloader: downloader,
        probe: (_) async => const KpkgProbeInfo(
          songId: 'unused',
          title: 'unused',
          durationMs: 0,
        ),
        directory: temp,
      ),
    ),
  );
}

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

    SharedPreferences.setMockInitialValues({
      'webdav.base_url': 'http://fake.local',
      'webdav.username': 'bad',
      'webdav.password': 'bad',
    });

    await tester.pumpWidget(
      MaterialApp(
        home: ImportPage(
          clientFactory: (_) => _FakeClient(
            failure: const WebDavException(
              WebDavErrorKind.unauthorized,
              '认证失败（401）：账号或密码不正确',
              detail: '/ → HTTP 401',
              hint: '到设置里重新填写用户名与密码',
            ),
          ),
          serviceFactory: (downloader) => SongImportService(
            downloader: downloader,
            probe: (_) async => const KpkgProbeInfo(
              songId: 'unused',
              title: 'unused',
              durationMs: 0,
            ),
            directory: temp,
          ),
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

    SharedPreferences.setMockInitialValues({
      'webdav.base_url': 'http://fake.local',
    });

    var importedCallbacks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ImportPage(
          onImported: () => importedCallbacks++,
          clientFactory: (_) => _FakeClient(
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

    SharedPreferences.setMockInitialValues({
      'webdav.base_url': 'http://fake.local',
    });

    await tester.pumpWidget(
      MaterialApp(
        home: ImportPage(
          clientFactory: (_) => _FakeClient(entries: [_entry('broken.kpkg')]),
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

  // 下面三条锁住"空列表要能自证原因"。之前只显示一句"没有 .kpkg"，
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

  testWidgets('只有子目录时，直接给出应该填的地址', (tester) async {
    // 最常见的踩坑：kpkg 放在下级目录，而 Depth=1 只列当前层。
    final temp = Directory.systemTemp.createTempSync('import_page_subdir');
    addTearDown(() => temp.deleteSync(recursive: true));

    await tester.pumpWidget(_page([_dir('曲库'), _entry('readme.txt')], temp));
    await _pumpFrames(tester);

    expect(find.textContaining('2 项'), findsOneWidget);
    expect(find.textContaining('曲库/'), findsOneWidget);
    expect(find.textContaining('http://fake.local/曲库'), findsOneWidget);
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
}
