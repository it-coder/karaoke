import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:karaoke_mobile/data/webdav_client.dart';
import 'package:karaoke_mobile/data/webdav_settings.dart';

/// 起一个真实的 HTTP 服务端，而不是 mock 掉 HttpClient——
/// PROPFIND 这种自定义 method、207 状态码、multistatus 解析，
/// 只有走真实 socket 才能验证到位。
Future<HttpServer> _startServer(
  FutureOr<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      await handler(request);
    } catch (_) {
      // 测试里 handler 内部错误不应导致监听器崩溃。
    }
  });
  return server;
}

Future<void> _write(HttpRequest request, int status, String body,
    {String contentType = 'application/xml; charset=utf-8'}) async {
  request.response.statusCode = status;
  request.response.headers.set(HttpHeaders.contentTypeHeader, contentType);
  request.response.write(body);
  await request.response.close();
}

String _multiStatus(List<String> responseBlocks) => '''
<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
${responseBlocks.join('\n')}
</D:multistatus>
''';

String _fileResponse(String href,
    {int size = 1024, String modified = 'Mon, 01 Dec 2026 03:00:00 GMT'}) {
  return '''
  <D:response>
    <D:href>$href</D:href>
    <D:propstat>
      <D:prop>
        <D:getcontentlength>$size</D:getcontentlength>
        <D:getlastmodified>$modified</D:getlastmodified>
        <D:resourcetype/>
      </D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>''';
}

String _dirResponse(String href) => '''
  <D:response>
    <D:href>$href</D:href>
    <D:propstat>
      <D:prop>
        <D:resourcetype><D:collection/></D:resourcetype>
      </D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>''';

WebDavSettings _settings(int port, {String path = '/karaoke'}) => WebDavSettings(
      baseUrl: 'http://127.0.0.1:$port$path',
      username: 'u',
      password: 'p',
    );

void main() {
  group('WebDavClient.list', () {
    test('解析 multistatus：排除目录自身、解码中文名、读出大小与时间', () async {
      final server = await _startServer((request) async {
        expect(request.method, 'PROPFIND');
        expect(request.headers.value('Depth'), '1');
        await request.drain<void>();
        await _write(
          request,
          207,
          _multiStatus([
            _dirResponse('/karaoke/'),
            _fileResponse('/karaoke/%E9%80%80%E5%87%BA-8f2f99cd.kpkg',
                size: 15360000),
            _fileResponse('/karaoke/abc.kpkg', size: 2048),
          ]),
        );
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final entries = await client.list();
      client.close();

      expect(entries, hasLength(2));
      // 目录在前；文件名按码点排序（中文排在 ASCII 之后）。
      expect(entries.map((e) => e.name), ['abc.kpkg', '退出-8f2f99cd.kpkg']);
      final chinese = entries.last;
      expect(chinese.sizeBytes, 15360000);
      expect(chinese.isKpkg, isTrue);
      expect(chinese.lastModified, isNotNull);
      // Uri.path 保留百分号编码，解码后的名字在 pathSegments 与 name 上。
      expect(chinese.uri.pathSegments.last, '退出-8f2f99cd.kpkg');
      expect(chinese.uri.toString(), contains('%E9%80%80'));
    });

    test('命名空间前缀不同（无前缀 / lp1）都能解析', () async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(
          request,
          207,
          '<?xml version="1.0"?>'
              '<multistatus xmlns="DAV:" xmlns:lp1="DAV:">'
              '<response><lp1:href>/karaoke/a.kpkg</lp1:href>'
              '<propstat><prop><lp1:getcontentlength>10</lp1:getcontentlength>'
              '<lp1:resourcetype/></prop></propstat></response>'
              '</multistatus>',
        );
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final entries = await client.list();
      client.close();

      expect(entries, hasLength(1));
      expect(entries.single.name, 'a.kpkg');
      expect(entries.single.sizeBytes, 10);
    });

    test('空目录只返回自身，被过滤后为空列表', () async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(request, 207, _multiStatus([_dirResponse('/karaoke/')]));
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      expect(await client.list(), isEmpty);
      client.close();
    });

    test('带 Basic 鉴权头', () async {
      String? auth;
      final server = await _startServer((request) async {
        auth = request.headers.value(HttpHeaders.authorizationHeader);
        await request.drain<void>();
        await _write(request, 207, _multiStatus([]));
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      await client.list();
      client.close();

      expect(auth, 'Basic ${base64Encode(utf8.encode('u:p'))}');
    });
  });

  group('WebDavClient.list 目录参数', () {
    test('path 拼到 baseUrl 之后，中文段被百分号编码', () async {
      Uri? requested;
      final server = await _startServer((request) async {
        requested = request.uri;
        await request.drain<void>();
        await _write(request, 207, _multiStatus([]));
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      await client.list(path: '流行/周杰伦');
      client.close();

      expect(requested!.pathSegments, ['karaoke', '流行', '周杰伦']);
      // 原始 path 必须仍是编码形态，否则空格/中文会以非法字符发出去。
      expect(requested!.path, contains('%E6%B5%81%E8%A1%8C'));
    });

    test('目录与文件混排，目录在前，名字忽略大小写排序', () async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(
          request,
          207,
          _multiStatus([
            _dirResponse('/karaoke/'),
            _fileResponse('/karaoke/beta.kpkg', size: 10),
            _dirResponse('/karaoke/Zebra/'),
            _dirResponse('/karaoke/apple/'),
            _fileResponse('/karaoke/Alpha.kpkg', size: 20),
          ]),
        );
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final entries = await client.list();
      client.close();

      expect(
        entries.map((e) => '${e.isCollection ? 'D' : 'F'}:${e.name}'),
        ['D:apple', 'D:Zebra', 'F:Alpha.kpkg', 'F:beta.kpkg'],
      );
    });

    test('服务端返回不带前导斜杠的相对 href 也能落到当前目录', () async {
      // 少了尾斜杠作解析基准，`a.kpkg` 会被解析成 /karaoke/a.kpkg，
      // 目录名整段丢失——下载地址就会指向不存在的文件。
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(
          request,
          207,
          _multiStatus([
            _fileResponse('a.kpkg', size: 7),
            _dirResponse('sub/'),
          ]),
        );
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final entries = await client.list(path: '流行');
      client.close();

      expect(entries, hasLength(2));
      // 目录排在前，所以 sub/ 先出现；两者都必须带完整的 `流行/` 前缀。
      expect(
        entries.map((e) => e.uri.path),
        ['/karaoke/%E6%B5%81%E8%A1%8C/sub/', '/karaoke/%E6%B5%81%E8%A1%8C/a.kpkg'],
      );
    });

    test('`..` 不会越过 baseUrl，`.` 与空段被忽略', () {
      expect(WebDavClient.splitPath('../..'), isEmpty);
      expect(WebDavClient.splitPath('流行/../摇滚'), ['摇滚']);
      expect(WebDavClient.splitPath('/流行//周杰伦/'), ['流行', '周杰伦']);
      expect(WebDavClient.splitPath('.'), isEmpty);
      expect(WebDavClient.splitPath(null), isEmpty);
    });

    test('path 里的 .. 实际请求仍停在配置目录内', () async {
      String? requestedPath;
      final server = await _startServer((request) async {
        requestedPath = request.uri.path;
        await request.drain<void>();
        await _write(request, 207, _multiStatus([]));
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      await client.list(path: '../../../etc');
      client.close();

      // `..` 全部被吃掉，只剩 etc，仍然挂在 /karaoke 下面。
      expect(requestedPath, '/karaoke/etc');
    });

    test('目录名带空格与 # 时按路径段编码，不当作 URL 语法', () async {
      Uri? requested;
      final server = await _startServer((request) async {
        requested = request.uri;
        await request.drain<void>();
        await _write(request, 207, _multiStatus([]));
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      await client.list(path: 'New Songs #1');
      client.close();

      // 字符串拼接会把 #1 变成 fragment，请求实际打到 /karaoke/New Songs。
      expect(requested!.fragment, isEmpty);
      expect(requested!.pathSegments.last, 'New Songs #1');
    });
  });

  group('WebDavClient 错误分类', () {
    Future<WebDavErrorKind> kindFor(int status) async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(request, status, 'nope');
      });
      addTearDown(() => server.close(force: true));
      final client = WebDavClient(settings: _settings(server.port));
      try {
        await client.list();
        fail('应当抛错');
      } on WebDavException catch (e) {
        return e.kind;
      } finally {
        client.close();
      }
    }

    test('401 → unauthorized', () async {
      expect(await kindFor(401), WebDavErrorKind.unauthorized);
    });

    test('403 → forbidden', () async {
      expect(await kindFor(403), WebDavErrorKind.forbidden);
    });

    test('404 → notFound', () async {
      expect(await kindFor(404), WebDavErrorKind.notFound);
    });

    test('405 → unsupported（地址不是 WebDAV）', () async {
      expect(await kindFor(405), WebDavErrorKind.unsupported);
    });

    test('500 → serverError', () async {
      expect(await kindFor(500), WebDavErrorKind.serverError);
    });

    test('连不上的端口 → network，且提示里不含 401/404 之类的误导', () async {
      // 先占一个端口再关掉，确保没人监听。
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();

      final client = WebDavClient(settings: _settings(port));
      try {
        await client.list();
        fail('应当抛错');
      } on WebDavException catch (e) {
        expect(e.kind, WebDavErrorKind.network);
        expect(e.message, isNot(contains('401')));
      } finally {
        client.close();
      }
    });

    test('未配置直接报 notConfigured，不发请求', () async {
      final client = WebDavClient(settings: WebDavSettings.empty);
      try {
        await client.list();
        fail('应当抛错');
      } on WebDavException catch (e) {
        expect(e.kind, WebDavErrorKind.notConfigured);
        expect(e.isConfigurationIssue, isTrue);
      } finally {
        client.close();
      }
    });
  });

  group('WebDavClient.download', () {
    test('落盘内容与远端一致，进度回调单调递增到总长', () async {
      final payload = List<int>.generate(300 * 1024, (i) => i % 251);
      final server = await _startServer((request) async {
        expect(request.method, 'GET');
        request.response.statusCode = 200;
        request.response.headers.contentLength = payload.length;
        request.response.add(payload);
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));

      final temp = await Directory.systemTemp.createTemp('karaoke_dl');
      addTearDown(() => temp.delete(recursive: true));
      final target = File('${temp.path}/a.kpkg');

      final progress = <int>[];
      final client = WebDavClient(settings: _settings(server.port));
      final entry = WebDavEntry(
        name: 'a.kpkg',
        uri: Uri.parse('http://127.0.0.1:${server.port}/karaoke/a.kpkg'),
        sizeBytes: payload.length,
        isCollection: false,
      );
      final written = await client.download(
        entry,
        target,
        onProgress: (received, total) => progress.add(received),
      );
      client.close();

      expect(written, payload.length);
      expect(await target.length(), payload.length);
      expect(await target.readAsBytes(), payload);
      expect(progress, isNotEmpty);
      expect(progress.last, payload.length);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
      }
    });

    test('GET 返回 404 → notFound，不留下成功假象', () async {
      final server = await _startServer((request) async {
        await _write(request, 404, 'gone', contentType: 'text/plain');
      });
      addTearDown(() => server.close(force: true));

      final temp = await Directory.systemTemp.createTemp('karaoke_dl404');
      addTearDown(() => temp.delete(recursive: true));
      final target = File('${temp.path}/missing.kpkg');

      final client = WebDavClient(settings: _settings(server.port));
      try {
        await client.download(
          WebDavEntry(
            name: 'missing.kpkg',
            uri: Uri.parse('http://127.0.0.1:${server.port}/karaoke/missing.kpkg'),
            sizeBytes: 0,
            isCollection: false,
          ),
          target,
        );
        fail('应当抛错');
      } on WebDavException catch (e) {
        expect(e.kind, WebDavErrorKind.notFound);
      } finally {
        client.close();
      }
    });
  });

  group('testConnection', () {
    test('Depth=1 统计 kpkg 数量，不把目录自身算进去', () async {
      final server = await _startServer((request) async {
        expect(request.headers.value('Depth'), '1');
        await request.drain<void>();
        request.response.headers.set('DAV', '1,2');
        await _write(
          request,
          207,
          _multiStatus([
            _dirResponse('/karaoke/'),
            _dirResponse('/karaoke/sub/'),
            _fileResponse('/karaoke/abc.kpkg', size: 2048),
            _fileResponse('/karaoke/notes.txt', size: 10),
          ]),
        );
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final info = await client.testConnection();
      client.close();

      expect(info.davHeader, '1,2');
      expect(info.entryCount, 3, reason: '目录自身必须排除');
      expect(info.kpkgCount, 1);
      expect(info.summary, contains('DAV 1,2'));
      expect(info.summary, contains('1 首可导入'));
    });

    test('目录为空时明确说"目录为空"，而不是"0 个条目"', () async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(request, 207, _multiStatus([_dirResponse('/karaoke/')]));
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final info = await client.testConnection();
      client.close();

      expect(info.entryCount, 0);
      expect(info.summary, contains('目录为空'));
    });

    test('有文件但没有 kpkg 时提示路径可能填错', () async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(
          request,
          207,
          _multiStatus([
            _dirResponse('/karaoke/'),
            _fileResponse('/karaoke/cover.jpg', size: 100),
          ]),
        );
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      final info = await client.testConnection();
      client.close();

      expect(info.entryCount, 1);
      expect(info.kpkgCount, 0);
      expect(info.summary, contains('没有 .kpkg'));
    });

    test('返回 HTML 页面而不是 multistatus → badResponse', () async {
      final server = await _startServer((request) async {
        await request.drain<void>();
        await _write(request, 207, '<html><body>hello</body></html>',
            contentType: 'text/html');
      });
      addTearDown(() => server.close(force: true));

      final client = WebDavClient(settings: _settings(server.port));
      try {
        await client.testConnection();
        fail('应当抛错');
      } on WebDavException catch (e) {
        expect(e.kind, WebDavErrorKind.badResponse);
      } finally {
        client.close();
      }
    });
  });

  group('WebDavSettings.normalizeBaseUrl', () {
    test('缺协议补 http，去尾斜杠', () {
      expect(WebDavSettings.normalizeBaseUrl('192.168.1.10:5005/karaoke/'),
          'http://192.168.1.10:5005/karaoke');
      expect(WebDavSettings.normalizeBaseUrl('  https://nas.local/dav/  '),
          'https://nas.local/dav');
      expect(WebDavSettings.normalizeBaseUrl('http://nas.local'), 'http://nas.local');
    });

    test('校验能区分空、非法协议、正常', () {
      expect(WebDavSettings.validate(''), isNotNull);
      expect(WebDavSettings.validate('ftp://nas.local'), isNotNull);
      expect(WebDavSettings.validate('http://192.168.1.10:5005/karaoke'), isNull);
    });

    test('http 被识别为不安全传输', () {
      expect(WebDavSettings.isInsecure('192.168.1.10'), isTrue);
      expect(WebDavSettings.isInsecure('https://nas.local'), isFalse);
    });
  });
}
