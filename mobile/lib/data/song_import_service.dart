import 'dart:convert';
import 'dart:io';

import 'package:karaoke_mobile/core/bridge.dart';
import 'package:karaoke_mobile/data/webdav_client.dart';
import 'package:path_provider/path_provider.dart';

/// 下载能力的最小接口，便于在单测里替换掉真实网络。
abstract class WebDavDownloader {
  Future<int> download(
    WebDavEntry entry,
    File target, {
    void Function(int received, int total)? onProgress,
  });
}

/// 把 [WebDavClient] 适配成下载接口，避免数据层互相反向依赖。
class WebDavClientDownloader implements WebDavDownloader {
  WebDavClientDownloader(this.client);

  final WebDavClient client;

  @override
  Future<int> download(
    WebDavEntry entry,
    File target, {
    void Function(int received, int total)? onProgress,
  }) {
    return client.download(entry, target, onProgress: onProgress);
  }
}

/// kpkg 探测结果。只保留导入所需字段。
class KpkgProbeInfo {
  final String songId;
  final String title;
  final String? artist;
  final int durationMs;

  const KpkgProbeInfo({
    required this.songId,
    required this.title,
    this.artist,
    required this.durationMs,
  });
}

typedef KpkgProbe = Future<KpkgProbeInfo> Function(File file);

enum ImportErrorKind {
  /// 网络 / 服务器错误，原始 [WebDavException] 在 `cause` 里。
  download,

  /// 下载完但打不开：文件损坏、不是 kpkg、或 schema 不兼容。
  invalidPackage,

  /// 本地写入失败（空间不足、权限）。
  storage,
}

class ImportException implements Exception {
  final ImportErrorKind kind;
  final String message;
  final String? hint;
  final Object? cause;

  const ImportException(this.kind, this.message, {this.hint, this.cause});

  @override
  String toString() => message;
}

class ImportOutcome {
  final KpkgProbeInfo info;
  final int bytes;
  final bool overwritten;
  final String targetPath;
  final Duration elapsed;

  const ImportOutcome({
    required this.info,
    required this.bytes,
    required this.overwritten,
    required this.targetPath,
    required this.elapsed,
  });
}

/// WebDAV 条目 → 本地 kpkg 目录。
///
/// 关键设计：**先下载到 `.incoming/*.part`，校验通过后才原子改名**。
/// 这样半截下载不会污染曲库——`LocalSongRepository` 只扫 `*.kpkg`，
/// 而 `.part` 永远不匹配这一条件。
class SongImportService {
  SongImportService({
    required WebDavDownloader downloader,
    KpkgProbe? probe,
    Directory? directory,
  })  : _downloader = downloader,
        _probe = probe ?? probeWithCore,
        _directoryOverride = directory;

  final WebDavDownloader _downloader;
  final KpkgProbe _probe;
  final Directory? _directoryOverride;

  Future<Directory> _kpkgDirectory() async {
    final override = _directoryOverride;
    if (override != null) {
      if (!override.existsSync()) override.createSync(recursive: true);
      return override;
    }
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/kpkg');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  Future<Directory> _incomingDirectory(Directory root) async {
    final dir = Directory('${root.path}/.incoming');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// 本地已有、且**能对应回远端文件名**的集合，用于在列表里标"已在本地"。
  ///
  /// 落盘名是 `<song_id>.kpkg`（同 ID 天然覆盖），远端名可能是任意名字
  /// （`tuichu-001.kpkg`），两者对不上。只按文件名比对会导致重进导入页后
  /// "已在本地"全部消失，用户反复重下十几 MB。所以另存一份
  /// `远端名 → song_id` 的索引，跨会话也能识别。
  Future<Set<String>> localFileNames() async {
    final root = await _kpkgDirectory();
    final localFiles = root
        .listSync()
        .whereType<File>()
        .where((file) => file.path.toLowerCase().endsWith('.kpkg'))
        .map((file) => file.uri.pathSegments.last)
        .toSet();

    // 手工 push / 直接放进目录的包，文件名与远端一致，靠这一条命中。
    final result = <String>{...localFiles};
    final index = _readIndex(root);
    index.forEach((remoteName, songId) {
      final expected = '${safeFileName(songId)}.kpkg';
      if (localFiles.contains(expected)) result.add(remoteName);
    });
    return result;
  }

  Future<ImportOutcome> import(WebDavEntry entry,
      {void Function(int received, int total)? onProgress}) async {
    final started = DateTime.now();
    final root = await _kpkgDirectory();
    final incoming = await _incomingDirectory(root);
    final partPath = '${incoming.path}/${DateTime.now().microsecondsSinceEpoch}.part';
    final part = File(partPath);

    int bytes;
    try {
      bytes = await _downloader.download(entry, part, onProgress: onProgress);
    } on WebDavException catch (e) {
      _silentDelete(part);
      throw ImportException(
        ImportErrorKind.download,
        e.message,
        hint: e.hint,
        cause: e,
      );
    } on ImportException {
      _silentDelete(part);
      rethrow;
    } catch (e) {
      _silentDelete(part);
      throw ImportException(
        ImportErrorKind.download,
        '下载失败：$e',
        hint: '确认网络未中断，然后重试',
        cause: e,
      );
    }

    if (bytes == 0) {
      _silentDelete(part);
      throw const ImportException(
        ImportErrorKind.invalidPackage,
        '下载到的文件是空的（0 字节）',
        hint: '远端文件可能不完整，重新打包后再上传',
      );
    }

    final KpkgProbeInfo info;
    try {
      info = await _probe(part);
    } catch (e) {
      _silentDelete(part);
      throw ImportException(
        ImportErrorKind.invalidPackage,
        '文件不是有效的 kpkg：$e',
        hint: '确认远端是打包器产出的 .kpkg，而不是音乐文件或压缩包',
        cause: e,
      );
    }

    final target = File('${root.path}/${safeFileName(info.songId)}.kpkg');
    final overwritten = target.existsSync();

    try {
      _replace(part, target);
    } on FileSystemException catch (e) {
      _silentDelete(part);
      throw ImportException(
        ImportErrorKind.storage,
        '写入本地曲库失败：${e.osError?.message ?? e.message}',
        hint: '检查手机剩余空间',
        cause: e,
      );
    }

    // 记下「远端名 → song_id」，下次进导入页才能标出"已在本地"。
    _writeIndexEntry(root, entry.name, info.songId);

    return ImportOutcome(
      info: info,
      bytes: bytes,
      overwritten: overwritten,
      targetPath: target.path,
      elapsed: DateTime.now().difference(started),
    );
  }

  static const _indexFileName = '.imported.json';

  File _indexFile(Directory root) => File('${root.path}/$_indexFileName');

  /// 读「远端名 → song_id」。损坏或缺失时返回空表——这只是体验优化，
  /// 绝不能因为索引读不出来就让导入失败。
  Map<String, String> _readIndex(Directory root) {
    final file = _indexFile(root);
    if (!file.existsSync()) return {};
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return {};
      final items = decoded['items'];
      if (items is! Map) return {};
      return {
        for (final entry in items.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    } catch (_) {
      return {};
    }
  }

  void _writeIndexEntry(Directory root, String remoteName, String songId) {
    final items = _readIndex(root);
    items[remoteName] = songId;
    try {
      _indexFile(root).writeAsStringSync(
        jsonEncode({'version': 1, 'items': items}),
        flush: true,
      );
    } on FileSystemException {
      // 索引写不进去不影响本次导入，最多下次多下一次。
    }
  }

  /// 清理上次异常退出残留的 `.part`。
  Future<int> cleanupStaleParts() async {
    final root = await _kpkgDirectory();
    final incoming = await _incomingDirectory(root);
    var removed = 0;
    for (final file in incoming.listSync().whereType<File>()) {
      try {
        file.deleteSync();
        removed++;
      } on FileSystemException {
        // 正在被占用就跳过，下次再清。
      }
    }
    return removed;
  }

  /// 用新文件替换旧文件。中途失败会回滚到旧文件，避免"旧的删了、新的没到位"。
  ///
  /// 用同步 IO：调用点本来就在下载完成之后，文件只有几 MB 的改名/删除，
  /// 而异步版本会让 widget 测试（FakeAsync）无法推进。
  void _replace(File part, File target) {
    if (!target.existsSync()) {
      part.renameSync(target.path);
      return;
    }

    final backup = File('${target.path}.bak');
    if (backup.existsSync()) backup.deleteSync();
    target.renameSync(backup.path);
    try {
      part.renameSync(target.path);
    } catch (e) {
      if (backup.existsSync()) backup.renameSync(target.path);
      rethrow;
    }
    _silentDelete(backup);
  }

  void _silentDelete(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // 删除失败不影响主流程，`.part` 下次 clean 时会被清掉。
    }
  }
}

/// song_id 可能含 `/`、`:` 等在 Android 文件系统里非法或危险，也可能很长。
String safeFileName(String songId) {
  final replaced = songId.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
  final collapsed = replaced.replaceAll(RegExp(r'\s+'), '_').trim();
  final trimmed = collapsed.replaceAll(RegExp(r'^_+|_+$'), '');
  final base = trimmed.isEmpty ? 'song' : trimmed;
  return base.length > 80 ? base.substring(0, 80) : base;
}

/// 默认探测：交给 Rust 核心解析，与本地曲库走完全相同的路径
/// （ADR-007 决策 4：不引入第二套解析）。
Future<KpkgProbeInfo> probeWithCore(File file) async {
  final handle = await KaraokeBridge.instance.open(file.path);
  if (handle <= 0) {
    throw const ImportException(ImportErrorKind.invalidPackage, '无法打开 kpkg');
  }
  try {
    final info = KaraokeBridge.instance.info(handle);
    final manifest = info['manifest'];
    if (manifest is! Map) {
      throw const ImportException(
        ImportErrorKind.invalidPackage,
        'kpkg 缺少 manifest',
      );
    }
    final songId = manifest['song_id'];
    if (songId is! String || songId.isEmpty) {
      throw const ImportException(
        ImportErrorKind.invalidPackage,
        'kpkg 缺少 song_id',
      );
    }
    return KpkgProbeInfo(
      songId: songId,
      title: (manifest['title'] as String?) ?? songId,
      artist: manifest['artist'] as String?,
      durationMs: (manifest['duration_ms'] as num?)?.toInt() ?? 0,
    );
  } finally {
    KaraokeBridge.instance.close(handle);
  }
}
