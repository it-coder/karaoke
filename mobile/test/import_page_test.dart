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
}
