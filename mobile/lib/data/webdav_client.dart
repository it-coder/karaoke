import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

import 'webdav_settings.dart';

/// WebDAV 失败原因的**分类**。ADR-007 明确要求：401 / 404 / 自签证书 / 断网
/// 必须给出不同提示，不能一句"导入失败"。
enum WebDavErrorKind {
  notConfigured,
  invalidUrl,
  unauthorized,
  forbidden,
  notFound,
  unsupported,
  certificate,
  network,
  timeout,
  serverError,
  badResponse,
  cancelled,
}

class WebDavException implements Exception {
  final WebDavErrorKind kind;

  /// 面向用户的一句话说明。
  final String message;

  /// 技术细节（状态码、异常类型），用于排障，可折叠显示。
  final String? detail;

  /// 下一步该做什么。设置类错误会引导去设置页。
  final String? hint;

  const WebDavException(this.kind, this.message, {this.detail, this.hint});

  /// 是否属于"配置错了"，UI 应直接给跳转设置页的入口。
  bool get isConfigurationIssue =>
      kind == WebDavErrorKind.notConfigured ||
      kind == WebDavErrorKind.invalidUrl ||
      kind == WebDavErrorKind.unauthorized ||
      kind == WebDavErrorKind.forbidden ||
      kind == WebDavErrorKind.notFound;

  @override
  String toString() => message;
}

/// 远端目录中的一项。
class WebDavEntry {
  final String name;
  final Uri uri;
  final int sizeBytes;
  final DateTime? lastModified;
  final bool isCollection;

  const WebDavEntry({
    required this.name,
    required this.uri,
    required this.sizeBytes,
    this.lastModified,
    required this.isCollection,
  });

  bool get isKpkg => !isCollection && name.toLowerCase().endsWith('.kpkg');

  String get sizeLabel {
    if (sizeBytes <= 0) return '大小未知';
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

class WebDavConnectionInfo {
  final String? davHeader;
  final String? serverHeader;

  /// 配置目录下的**子项**数量，不含目录自身。
  final int entryCount;

  /// 其中 `.kpkg` 的数量。为 0 说明路径填错了（或还没打包上传）。
  final int kpkgCount;

  const WebDavConnectionInfo({
    this.davHeader,
    this.serverHeader,
    this.entryCount = 0,
    this.kpkgCount = 0,
  });

  String get summary {
    final parts = <String>[];
    if (davHeader != null && davHeader!.isNotEmpty) parts.add('DAV $davHeader');
    if (serverHeader != null && serverHeader!.isNotEmpty) parts.add(serverHeader!);
    // 必须区分「空目录」和「有文件但没有 kpkg」：只报条目数会让用户以为
    // 路径没问题却找不到歌，实际是把地址填到了上一级目录。
    if (entryCount == 0) {
      parts.add('目录为空');
    } else if (kpkgCount == 0) {
      parts.add('$entryCount 个条目，但没有 .kpkg');
    } else {
      parts.add('$kpkgCount 首可导入');
      if (entryCount > kpkgCount) parts.add('共 $entryCount 个条目');
    }
    return parts.join(' · ');
  }
}

/// 只做两件事：列目录（PROPFIND）、整包下载（GET）。不解析 kpkg 内容，
/// 那是 [SongImportService] 与 Rust 核心的职责（ADR-007 决策 3）。
///
/// 目录用**相对 baseUrl 的路径**表示（`流行/周杰伦`），而不是绝对 URL：
/// 绝对 URL 一旦拼错就绕过了设置里的配置目录，而相对路径永远被约束在
/// 用户填的那棵子树里。
class WebDavClient {
  WebDavClient({
    required this.settings,
    HttpClient? httpClient,
    this.timeout = const Duration(seconds: 20),
  }) : _http = httpClient ?? HttpClient() {
    _http.connectionTimeout = const Duration(seconds: 8);
    _http.idleTimeout = const Duration(seconds: 8);
    _http.userAgent = 'karaoke-mobile/0.1';
  }

  final WebDavSettings settings;
  final Duration timeout;
  final HttpClient _http;

  static const _propfindBody = '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:displayname/><d:getcontentlength/><d:getlastmodified/><d:resourcetype/>'
      '</d:prop></d:propfind>';

  Uri get baseUri {
    final normalized = WebDavSettings.normalizeBaseUrl(settings.baseUrl);
    return Uri.parse(normalized);
  }

  /// 连通性测试：对配置目录做 Depth=1 的 PROPFIND。
  ///
  /// 用 Depth=1 而不是 0，是因为用户真正想知道的是"这个路径下有没有歌"。
  /// Depth=0 只回目录自身，条目数永远是 0，会让人误以为目录是空的。
  Future<WebDavConnectionInfo> testConnection() async {
    _ensureConfigured();
    return _guard(() async {
      final response = await _openPropfind(baseUri, depth: 1);
      final entries = parseMultiStatus(
        response.body,
        _asDirectoryUri(baseUri),
        selfUri: baseUri,
      );
      return WebDavConnectionInfo(
        davHeader: response.davHeader,
        serverHeader: response.serverHeader,
        entryCount: entries.length,
        kpkgCount: entries.where((entry) => entry.isKpkg).length,
      );
    });
  }

  /// 把相对路径解析成远端目录的绝对 URI。
  ///
  /// 逐段拼而不是 `Uri.parse('$baseUrl/$path')`：目录名里带空格、`#`、`%`
  /// 时，字符串拼接会把它们当成 URL 语法（`#` 之后整段变 fragment，请求直接
  /// 打到上一级）。用 `pathSegments` 让 [Uri] 负责百分号编码。
  Uri resolveDirectory(String? relativePath) {
    final segments = splitPath(relativePath);
    final base = baseUri;
    if (segments.isEmpty) return base;
    final baseSegments =
        base.pathSegments.where((segment) => segment.isNotEmpty).toList();
    return base.replace(pathSegments: [...baseSegments, ...segments]);
  }

  /// 拆解相对路径：丢掉空段与 `.`，`..` 回退一级但**不会越过 baseUrl**。
  ///
  /// 越界保护不是洁癖：路径来自远端返回的目录名，服务端返回一个 `..`
  /// 就能让应用去列配置目录之外的东西（群晖的 `/` 根目录含所有共享文件夹）。
  static List<String> splitPath(String? raw) {
    final segments = <String>[];
    for (final segment in (raw ?? '').split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (segments.isNotEmpty) segments.removeLast();
        continue;
      }
      segments.add(segment);
    }
    return segments;
  }

  /// 列出目录下的条目，**目录与文件混排**（目录在前）。
  ///
  /// [path] 是相对 baseUrl 的路径，为空表示 baseUrl 本身。返回值包含子目录
  /// 自身（`isCollection == true`），由调用方决定怎么展示——导入页需要它们
  /// 才能进入下一层。
  Future<List<WebDavEntry>> list({String? path}) async {
    _ensureConfigured();
    return _guard(() async {
      final target = resolveDirectory(path);
      final response = await _openPropfind(target, depth: 1);
      // 解析基准必须带尾斜杠：服务端可能返回 `x.kpkg` 这种相对 href，
      // 按 RFC 3986 会相对"最后一个 `/` 之后"解析。少了斜杠就会把
      // `/dav/曲库/x.kpkg` 解析成 `/dav/x.kpkg`。
      final entries = parseMultiStatus(
        response.body,
        _asDirectoryUri(target),
        selfUri: target,
      );
      entries.sort(_compareEntries);
      return entries;
    });
  }

  static Uri _asDirectoryUri(Uri uri) =>
      uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');

  /// 目录优先，其次按名字（忽略大小写，让 `Abba` 与 `abba` 相邻）。
  static int _compareEntries(WebDavEntry a, WebDavEntry b) {
    if (a.isCollection != b.isCollection) return a.isCollection ? -1 : 1;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  /// 整包下载到 [target]。返回实际字节数。
  ///
  /// 失败时 [target] 会留下残缺文件，由调用方负责删除（服务层使用
  /// `.part` 临时名，能天然规避这个问题）。
  Future<int> download(
    WebDavEntry entry,
    File target, {
    void Function(int received, int total)? onProgress,
  }) async {
    _ensureConfigured();
    return _guard(() async {
      final request = await _http.getUrl(entry.uri);
      _applyHeaders(request);
      // 关掉压缩：否则 contentLength 是压缩后的长度，进度条会飙到 100% 后卡住。
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw _statusException(response.statusCode, entry.name);
      }

      final total = response.contentLength;
      await target.parent.create(recursive: true);
      final sink = target.openWrite();
      var received = 0;
      try {
        await for (final chunk in response) {
          received += chunk.length;
          sink.add(chunk);
          onProgress?.call(received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      return received;
    });
  }

  void close() => _http.close(force: true);

  // ---- 内部 --------------------------------------------------------------

  void _ensureConfigured() {
    if (!settings.isConfigured) {
      throw const WebDavException(
        WebDavErrorKind.notConfigured,
        '尚未配置 WebDAV 服务器',
        hint: '先在设置里填写家庭 NAS 的地址',
      );
    }
    final error = WebDavSettings.validate(settings.baseUrl);
    if (error != null) {
      throw WebDavException(
        WebDavErrorKind.invalidUrl,
        error,
        hint: '检查地址是否包含 http:// 或 https://，以及端口是否正确',
      );
    }
  }

  Future<_PropfindResponse> _openPropfind(Uri uri, {required int depth}) async {
    final request = await _http.openUrl('PROPFIND', uri);
    _applyHeaders(request);
    request.headers.set('Depth', '$depth');
    request.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/xml; charset=utf-8',
    );
    final bytes = utf8.encode(_propfindBody);
    request.headers.contentLength = bytes.length;
    request.add(bytes);

    final response = await request.close().timeout(timeout);
    final davHeader = response.headers.value('dav');
    final serverHeader = response.headers.value(HttpHeaders.serverHeader);

    if (response.statusCode != 207 &&
        response.statusCode != 200 &&
        response.statusCode != 204) {
      await response.drain<void>();
      throw _statusException(response.statusCode, uri.path);
    }

    final body = await response.transform(utf8.decoder).join();
    return _PropfindResponse(
      body: body,
      davHeader: davHeader,
      serverHeader: serverHeader,
    );
  }

  void _applyHeaders(HttpClientRequest request) {
    if (settings.hasCredentials) {
      final token = base64Encode(
        utf8.encode('${settings.username}:${settings.password}'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Basic $token');
    }
  }

  WebDavException _statusException(int status, String target) {
    switch (status) {
      case 401:
        return WebDavException(
          WebDavErrorKind.unauthorized,
          '认证失败（401）：账号或密码不正确',
          detail: '${target.isEmpty ? '/' : target} → HTTP 401',
          hint: '到设置里重新填写用户名与密码；群晖等 NAS 需要使用应用专用密码',
        );
      case 403:
        return WebDavException(
          WebDavErrorKind.forbidden,
          '没有访问权限（403）',
          detail: '$target → HTTP 403',
          hint: '确认该账号对此目录有读权限，或路径是否被服务器策略拦截',
        );
      case 404:
        return WebDavException(
          WebDavErrorKind.notFound,
          '服务器上找不到该路径（404）',
          detail: '$target → HTTP 404',
          hint: '检查地址末尾的目录名是否存在、大小写是否正确',
        );
      case 405:
      case 501:
        return WebDavException(
          WebDavErrorKind.unsupported,
          '该地址不支持 WebDAV（$status）',
          detail: '$target → HTTP $status，PROPFIND 被拒绝',
          hint: '确认填的是 WebDAV 端口（群晖 5005/5006、坚果云 dav.jianguoyun.com/dav）',
        );
      case 423:
        return WebDavException(
          WebDavErrorKind.badResponse,
          '资源被服务器锁定（423）',
          detail: '$target → HTTP 423',
          hint: '稍后重试，或检查是否有同步任务正在写入',
        );
    }
    if (status >= 500) {
      return WebDavException(
        WebDavErrorKind.serverError,
        '服务器内部错误（$status）',
        detail: '$target → HTTP $status',
        hint: '稍后重试；若持续出现，查看 NAS 的 WebDAV 服务日志',
      );
    }
    return WebDavException(
      WebDavErrorKind.badResponse,
      '服务器返回了意外状态（$status）',
      detail: '$target → HTTP $status',
    );
  }

  Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on WebDavException {
      rethrow;
    } on HandshakeException catch (e) {
      throw WebDavException(
        WebDavErrorKind.certificate,
        'HTTPS 证书校验失败',
        detail: e.message,
        hint: '自签证书不会被系统信任；改用 NAS 的 http 地址，或为证书配置可信 CA',
      );
    } on TlsException catch (e) {
      throw WebDavException(
        WebDavErrorKind.certificate,
        'TLS 握手失败',
        detail: e.message,
        hint: '确认端口是否真的是 HTTPS；http 端口配成 https 会出现此错误',
      );
    } on SocketException catch (e) {
      throw WebDavException(
        WebDavErrorKind.network,
        '无法连接到服务器',
        detail: '${e.message}${e.osError == null ? '' : ' · ${e.osError!.message}'}',
        hint: '确认手机与 NAS 在同一网络、地址与端口正确、NAS 未被防火墙拦截',
      );
    } on TimeoutException catch (e) {
      throw WebDavException(
        WebDavErrorKind.timeout,
        '连接超时',
        detail: e.toString(),
        hint: '网络较慢或服务器无响应；局域网内超时通常是地址错误或端口未开放',
      );
    } on HttpException catch (e) {
      throw WebDavException(
        WebDavErrorKind.network,
        '连接被中断',
        detail: e.message,
      );
    } on XmlException catch (e) {
      throw WebDavException(
        WebDavErrorKind.badResponse,
        '服务器返回的响应不是可识别的 WebDAV 格式',
        detail: e.message,
        hint: '该地址可能是普通网页或 API，而不是 WebDAV 文件目录',
      );
    } on FormatException catch (e) {
      throw WebDavException(
        WebDavErrorKind.badResponse,
        '服务器响应无法解析',
        detail: e.message,
      );
    }
  }

  /// 解析 `<D:multistatus>`。前缀可能是 `d:`、`D:`、`lp1:` 或无前缀，
  /// 所以按 `localName` 匹配，不做字符串匹配。
  static List<WebDavEntry> parseMultiStatus(
    String body,
    Uri baseUri, {
    Uri? selfUri,
  }) {
    final document = XmlDocument.parse(body);
    final root = document.rootElement;
    // 普通网页也可能返回 207/200 且是合法 XML（例如 <html>），
    // 不校验根元素就会"成功导入 0 首歌"，比报错更难排障。
    if (root.localName != 'multistatus') {
      throw WebDavException(
        WebDavErrorKind.badResponse,
        '服务器返回的不是 WebDAV 目录信息',
        detail: '根元素是 <${root.localName}>，期望 <multistatus>',
        hint: '该地址可能是普通网页或文件列表页，请填 WebDAV 服务地址',
      );
    }
    final entries = <WebDavEntry>[];

    final responses = document.descendants
        .whereType<XmlElement>()
        .where((element) => element.localName == 'response');

    for (final response in responses) {
      final hrefElement = _firstDescendant(response, 'href');
      if (hrefElement == null) continue;
      final hrefText = hrefElement.innerText.trim();
      if (hrefText.isEmpty) continue;

      final Uri resolved;
      try {
        resolved = baseUri.resolve(hrefText);
      } on FormatException {
        continue;
      }
      if (selfUri != null && _samePath(resolved, selfUri)) continue;

      final resourceType = _firstDescendant(response, 'resourcetype');
      final isCollection = resourceType != null &&
          resourceType.descendants
              .whereType<XmlElement>()
              .any((element) => element.localName == 'collection');

      final name = _nameOf(resolved);
      if (name.isEmpty) continue;

      final sizeText = _firstDescendant(response, 'getcontentlength')?.innerText.trim();
      final modifiedText = _firstDescendant(response, 'getlastmodified')?.innerText.trim();

      entries.add(
        WebDavEntry(
          name: name,
          uri: resolved,
          sizeBytes: int.tryParse(sizeText ?? '') ?? 0,
          lastModified: modifiedText == null ? null : _parseHttpDate(modifiedText),
          isCollection: isCollection,
        ),
      );
    }
    return entries;
  }

  static XmlElement? _firstDescendant(XmlElement parent, String localName) {
    for (final element in parent.descendants.whereType<XmlElement>()) {
      if (element.localName == localName) return element;
    }
    return null;
  }

  static String _nameOf(Uri uri) {
    final segments = uri.pathSegments.where((segment) => segment.isNotEmpty).toList();
    if (segments.isEmpty) return '';
    return segments.last;
  }

  static bool _samePath(Uri a, Uri b) {
    String normalize(Uri uri) {
      var path = uri.path;
      while (path.length > 1 && path.endsWith('/')) {
        path = path.substring(0, path.length - 1);
      }
      return Uri.decodeComponent(path);
    }

    return normalize(a) == normalize(b);
  }

  static DateTime? _parseHttpDate(String value) {
    try {
      return HttpDate.parse(value);
    } catch (_) {
      return null;
    }
  }
}

class _PropfindResponse {
  final String body;
  final String? davHeader;
  final String? serverHeader;

  const _PropfindResponse({
    required this.body,
    this.davHeader,
    this.serverHeader,
  });
}
