import 'dart:convert';
import 'dart:io';

import 'package:karaoke_mobile/core/bridge.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/data/imported_index.dart';
import 'package:karaoke_mobile/data/safe_name.dart';
import 'package:karaoke_mobile/services/perf_probe.dart';
import 'package:path_provider/path_provider.dart';

/// 一个打不开的包。
///
/// 以前坏包被静默跳过，用户只看到「少了一首」，既不知道哪首、也不知道为什么。
/// 曲库把坏包单独列出来，用户能直接删掉重新导入。
class BrokenPackage {
  const BrokenPackage({
    required this.fileName,
    required this.bytes,
    required this.reason,
  });

  final String fileName;
  final int bytes;

  /// 人类可读的原因，不是 Rust 的原始错误串。
  final String reason;
}

/// 一次扫描的结果：能用的歌 + 打不开的包。
class LibrarySnapshot {
  const LibrarySnapshot({
    this.songs = const <SongInfo>[],
    this.broken = const <BrokenPackage>[],
  });

  final List<SongInfo> songs;
  final List<BrokenPackage> broken;

  /// 曲库总占用（只算能打开的包）。
  int get bytes => songs.fold<int>(0, (sum, song) => sum + song.bytes);

  bool get isEmpty => songs.isEmpty && broken.isEmpty;
}

/// 读一个包：解析元数据 + 把封面解到 [covers] 目录。
///
/// 抽成函数是为了单测能绕开 Rust 核心——widget 测试跑在 FakeAsync 里，
/// 推不动真实文件 IO 的回调。
typedef PackageReader = Future<SongInfo> Function(File file, Directory covers);

/// 一期曲库：扫描本地目录中的 .kpkg 文件。对应 ADR-007 的 SongRepository 抽象，
/// 三期切换到对象存储时只需替换本类实现。
abstract class SongRepository {
  Future<LibrarySnapshot> loadAll();

  /// 删除一首歌：包文件、封面副本、索引条目一起清。
  Future<void> delete(SongInfo song);

  /// 删掉一个打不开的包。用户没法打开它，唯一的处置方式就是删掉重下。
  Future<void> deleteBroken(BrokenPackage broken);
}

class LocalSongRepository implements SongRepository {
  LocalSongRepository({
    Directory? directory,
    PackageReader? reader,
    bool useCache = true,
  })  : _directoryOverride = directory,
        _reader = reader,
        _useCache = useCache;

  final Directory? _directoryOverride;
  final PackageReader? _reader;
  final bool _useCache;

  /// 并发打开的上限。
  ///
  /// 打开一个包实测约 13ms（解压 manifest、词轴、评分参考），串行时曲库加载
  /// 时间就是「包数 × 13ms」——50 首要 650ms，列表才出来。打开本身是异步的
  /// （Rust 侧线程池），这里加有界并发把等待压到百毫秒级；限制在 4 是为了
  /// 不在低端机上把线程池与解压缓冲区一起挤爆。
  static const int _concurrency = 4;

  /// 元数据缓存。键是包文件名，值带上 size/mtime——包被覆盖导入后必然变化，
  /// 不需要额外的失效协议。
  static const String _cacheFileName = '.library.json';

  /// 封面副本目录（曲库目录下）。`Image.file` 读不了 ZIP 内部条目，
  /// 只能先解出来。
  static const String _coverDirName = 'covers';

  Future<Directory> _directory() async {
    final override = _directoryOverride;
    if (override != null) {
      if (!override.existsSync()) override.createSync(recursive: true);
      return override;
    }
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/kpkg');
    if (!dir.existsSync()) await dir.create(recursive: true);
    return dir;
  }

  @override
  Future<LibrarySnapshot> loadAll() async {
    final dir = await _directory();
    final files = dir
        .listSync()
        .whereType<File>()
        .where(_isKpkg)
        // 固定顺序，避免并发回填让列表每次刷新都换序。
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    final cache = _useCache ? _readCache(dir) : <String, _CacheEntry>{};
    if (files.isEmpty) {
      if (cache.isNotEmpty) _writeCache(dir, const <String, _CacheEntry>{});
      return const LibrarySnapshot();
    }

    final span = PerfProbe.start('library_scan');
    final covers = Directory('${dir.path}/$_coverDirName');
    final reader = _reader ?? _readWithCore;

    final songs = <SongInfo>[];
    final broken = <BrokenPackage>[];
    final nextCache = <String, _CacheEntry>{};
    var hits = 0;
    var next = 0;

    // 共享游标 + 有限 worker：Dart 单线程，自增之间没有 await，不存在竞态。
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= files.length) return;
        final file = files[index];
        final name = _fileNameOf(file);

        final FileStat stat;
        try {
          stat = file.statSync();
        } on FileSystemException {
          // 扫描期间被删掉了（另一处正在清理），跳过。
          continue;
        }

        final cached = cache[name];
        if (cached != null && cached.matches(stat) && cached.coverExists(dir)) {
          songs.add(cached.toSong(file.path, dir));
          nextCache[name] = cached;
          hits++;
          continue;
        }

        try {
          final song = await reader(file, covers);
          songs.add(song);
          nextCache[name] = _CacheEntry.fromSong(song, stat, dir);
        } on KaraokeBridgeException catch (e) {
          broken.add(
            BrokenPackage(
              fileName: name,
              bytes: stat.size,
              reason: describePackageError(e.message),
            ),
          );
        } catch (e) {
          broken.add(
            BrokenPackage(
              fileName: name,
              bytes: stat.size,
              reason: describePackageError('$e'),
            ),
          );
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _concurrency && i < files.length; i++) worker(),
    ]);

    songs.sort((a, b) => a.title.compareTo(b.title));
    broken.sort((a, b) => a.fileName.compareTo(b.fileName));

    if (_useCache) _writeCache(dir, nextCache);

    span.done(
      'files=${files.length} ok=${songs.length} broken=${broken.length} cached=$hits',
    );
    return LibrarySnapshot(songs: songs, broken: broken);
  }

  @override
  Future<void> delete(SongInfo song) async {
    final dir = await _directory();

    // 先删包：包不在了，索引条目下次扫描自然被剪掉；反过来先删索引再删文件，
    // 一旦删文件失败就留下一个「磁盘上有、索引里没有」的孤儿包。
    final file = File(song.filePath);
    if (file.existsSync()) file.deleteSync();

    // 封面按 song_id 前缀清。不用 song.coverPath：缓存里的路径可能是上一版
    // 留下的（扩展名不同），按前缀清才能保证不留垃圾。
    final covers = Directory('${dir.path}/$_coverDirName');
    if (covers.existsSync()) {
      final prefix = safeFileName(song.songId);
      for (final entry in covers.listSync()) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (name == prefix || name.startsWith('$prefix.')) {
          try {
            entry.deleteSync();
          } on FileSystemException {
            // 被占用就留着，下次删歌或清目录时再处理。
          }
        }
      }
    }

    final cache = _readCache(dir)..remove(_fileNameOf(file));
    _writeCache(dir, cache);

    // 导入页的「已在本地」按「远端名 → song_id」判定。不摘掉这条映射，
    // 删掉的歌在导入页里仍标着「已在本地」，点下载又提示覆盖。
    ImportedIndex(dir).removeSong(song.songId);
  }

  @override
  Future<void> deleteBroken(BrokenPackage broken) async {
    final dir = await _directory();
    final file = File('${dir.path}/${broken.fileName}');
    if (file.existsSync()) file.deleteSync();

    final cache = _readCache(dir)..remove(broken.fileName);
    _writeCache(dir, cache);

    // 坏包也可能占着一条「已在本地」映射（曾经是好的，被覆盖坏了）。
    ImportedIndex(dir).removeByLocalFile(broken.fileName);
  }

  // ---- 默认实现：走 Rust 核心 -------------------------------------------

  Future<SongInfo> _readWithCore(File file, Directory covers) async {
    final handle = await KaraokeBridge.instance.open(file.path);
    if (handle <= 0) {
      throw KaraokeBridgeException('无法打开 kpkg');
    }
    try {
      final json = KaraokeBridge.instance.info(handle);
      final info = SongInfo.fromInfoJson(json, file.path);
      final coverName = _coverNameOf(json);
      final coverPath = await _extractCover(
        handle,
        songId: info.songId,
        coverName: coverName,
        covers: covers,
      );
      int bytes;
      try {
        bytes = file.lengthSync();
      } on FileSystemException {
        bytes = 0;
      }
      return info.copyWith(bytes: bytes, coverPath: coverPath);
    } finally {
      KaraokeBridge.instance.close(handle);
    }
  }

  String? _coverNameOf(Map<String, dynamic> info) {
    final manifest = info['manifest'];
    if (manifest is! Map) return null;
    final files = manifest['files'];
    if (files is! Map) return null;
    final cover = files['cover'];
    return cover is String && cover.isNotEmpty ? cover : null;
  }

  Future<String?> _extractCover(
    int handle, {
    required String songId,
    required String? coverName,
    required Directory covers,
  }) async {
    if (coverName == null) return null;
    try {
      if (!covers.existsSync()) covers.createSync(recursive: true);
      final target =
          '${covers.path}/${safeFileName(songId)}.${_coverExtension(coverName)}';
      final ok = await KaraokeBridge.instance.extractCover(handle, target);
      return ok ? target : null;
    } catch (_) {
      // 封面解不出来只影响缩略图，不该让这首歌变成坏包。
      return null;
    }
  }

  /// 只认常见图片后缀，其余统一成 `img`（解码器按内容判断格式，后缀只用于
  /// 让文件管理器里好看一点）。
  String _coverExtension(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return 'img';
    final ext = name.substring(dot + 1).toLowerCase();
    return const {'jpg', 'jpeg', 'png', 'webp'}.contains(ext) ? ext : 'img';
  }

  // ---- 缓存 --------------------------------------------------------------

  Map<String, _CacheEntry> _readCache(Directory dir) {
    final file = File('${dir.path}/$_cacheFileName');
    if (!file.existsSync()) return <String, _CacheEntry>{};
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map || decoded['version'] != 1) {
        return <String, _CacheEntry>{};
      }
      final entries = decoded['entries'];
      if (entries is! Map) return <String, _CacheEntry>{};
      final result = <String, _CacheEntry>{};
      entries.forEach((key, value) {
        if (key is! String) return;
        final entry = _CacheEntry.fromJson(value);
        if (entry != null) result[key] = entry;
      });
      return result;
    } catch (_) {
      // 缓存坏了就当没有：全量重扫一次即可，不能让曲库打不开。
      return <String, _CacheEntry>{};
    }
  }

  void _writeCache(Directory dir, Map<String, _CacheEntry> entries) {
    final file = File('${dir.path}/$_cacheFileName');
    final tmp = File('${file.path}.tmp');
    try {
      tmp.writeAsStringSync(
        jsonEncode({
          'version': 1,
          'entries': {
            for (final entry in entries.entries) entry.key: entry.value.toJson(),
          },
        }),
        flush: true,
      );
      // 原子替换：直接覆写时进程被杀会留下半截 JSON，下次启动全量重扫。
      tmp.renameSync(file.path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }
  }

  String _fileNameOf(File file) => file.uri.pathSegments.last;

  bool _isKpkg(File file) => file.path.toLowerCase().endsWith('.kpkg');
}

/// 把 Rust 的错误串翻译成用户能看懂的一句话。
///
/// 原始串形如 `kpkg error: missing entry: manifest.json`——直接摆给用户看
/// 既没信息量也没法行动。
String describePackageError(String raw) {
  final text = raw.replaceFirst('KaraokeBridgeException: ', '').trim();
  if (text.contains('missing entry: manifest.json')) {
    return '缺少 manifest.json，不是 kpkg 包';
  }
  final missing = RegExp(r'missing entry: (\S+)').firstMatch(text);
  if (missing != null) {
    return '缺少 ${missing.group(1)}，包不完整';
  }
  if (text.contains('zip error')) {
    return 'ZIP 结构损坏，多半是下载没完成';
  }
  if (text.contains('json error')) {
    return '包内 JSON 解析失败，格式与当前版本不兼容';
  }
  if (text.isEmpty) return '无法打开（原因未知）';
  return text;
}

/// 一条缓存记录。
///
/// 只存展示与删除要用的字段：打开一个包要解 manifest、词轴、评分参考，
/// 而列表只需要标题、歌手、时长和体积。
class _CacheEntry {
  const _CacheEntry({
    required this.fileSize,
    required this.mtimeMs,
    required this.songId,
    required this.title,
    required this.artist,
    required this.durationMs,
    required this.bytes,
    required this.coverFile,
  });

  /// 包文件大小，用于判断缓存是否还有效。
  final int fileSize;

  /// 包文件修改时间（毫秒），与 size 一起构成失效判据。
  final int mtimeMs;

  final String songId;
  final String title;
  final String? artist;
  final int durationMs;

  /// 包体积（与 [fileSize] 相同，分开存是为了将来能从缓存里直接算占用，
  /// 不必再 stat 一次）。
  final int bytes;

  /// 封面相对曲库目录的路径（`covers/xxx.jpg`）；没有封面时为 null。
  final String? coverFile;

  bool matches(FileStat stat) =>
      fileSize == stat.size && mtimeMs == stat.modified.millisecondsSinceEpoch;

  bool coverExists(Directory dir) =>
      coverFile == null || File('${dir.path}/$coverFile').existsSync();

  SongInfo toSong(String path, Directory dir) => SongInfo(
        songId: songId,
        title: title,
        artist: artist,
        durationMs: durationMs,
        filePath: path,
        bytes: bytes,
        coverPath: coverFile == null ? null : '${dir.path}/$coverFile',
      );

  Map<String, Object?> toJson() => {
        'size': fileSize,
        'mtime': mtimeMs,
        'songId': songId,
        'title': title,
        'artist': artist,
        'durationMs': durationMs,
        'bytes': bytes,
        'cover': coverFile,
      };

  static _CacheEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final songId = raw['songId'];
    final title = raw['title'];
    if (songId is! String || songId.isEmpty || title is! String) return null;
    final cover = raw['cover'];
    return _CacheEntry(
      fileSize: (raw['size'] as num?)?.toInt() ?? -1,
      mtimeMs: (raw['mtime'] as num?)?.toInt() ?? -1,
      songId: songId,
      title: title,
      artist: raw['artist'] as String?,
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      bytes: (raw['bytes'] as num?)?.toInt() ?? 0,
      coverFile: cover is String && cover.isNotEmpty ? cover : null,
    );
  }

  static _CacheEntry fromSong(SongInfo song, FileStat stat, Directory dir) {
    String? coverFile;
    final coverPath = song.coverPath;
    if (coverPath != null) {
      final prefix = '${dir.path}/';
      coverFile = coverPath.startsWith(prefix)
          ? coverPath.substring(prefix.length)
          : coverPath;
    }
    return _CacheEntry(
      fileSize: stat.size,
      mtimeMs: stat.modified.millisecondsSinceEpoch,
      songId: song.songId,
      title: song.title,
      artist: song.artist,
      durationMs: song.durationMs,
      bytes: song.bytes > 0 ? song.bytes : stat.size,
      coverFile: coverFile,
    );
  }
}
