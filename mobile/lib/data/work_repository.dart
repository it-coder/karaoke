import 'dart:convert';
import 'dart:io';

import 'package:karaoke_mobile/data/work.dart';
import 'package:path_provider/path_provider.dart';

/// 作品的持久化：音频文件 + `index.json` 索引。
///
/// 为什么用索引文件而不是"扫目录"：音频文件本身没有元数据（m4a 里塞歌名要写
/// ID3/iTunes atom，编码器与封装都得改），而分数、评级、唱了几句这些信息只存在
/// 于内存里，不落盘就永远丢了。一张 JSON 表比改封装格式便宜得多。
///
/// 为什么放在 `documents/` 而不是 `cache/`：系统可以在任意时刻清空 cache，
/// 用户明确保存的作品被清掉是不可接受的。
class WorkRepository {
  /// 注入根目录用于测试；生产走 `documents/works`。
  WorkRepository({Directory? root}) : _rootOverride = root;

  final Directory? _rootOverride;

  static const _indexName = 'index.json';

  /// 写索引是「读-改-写」，并发保存会互相覆盖，所以串行化。
  /// 用户连点两下「保存」不至于丢掉一条。
  Future<void> _serial = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _serial.then((_) => action());
    // 前一个任务失败不能卡死后面的：错误只交给调用方，链本身要继续走。
    _serial = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<Directory> get directory async {
    final cached = _cachedRoot;
    if (cached != null) return cached;
    final root = _rootOverride ?? await _defaultRoot();
    if (!await root.exists()) await root.create(recursive: true);
    _cachedRoot = root;
    return root;
  }

  Directory? _cachedRoot;

  static Future<Directory> _defaultRoot() async {
    final base = await getApplicationDocumentsDirectory();
    return Directory('${base.path}/works');
  }

  /// 根目录已确定时的同步路径；未确定返回 null，调用方再走异步。
  ///
  /// 播放、分享这些动作都在点击路径上，不该为了拼一个字符串再等一次异步——
  /// 而 `loadAll()` 已经解析过目录，缓存命中就是同步的。
  String? resolvedAudioPath(Work work) {
    final root = _cachedRoot ?? _rootOverride;
    if (root == null) return null;
    return '${root.path}/${work.audioFile}';
  }

  /// 作品音频的绝对路径。索引里只存文件名，取用时才拼目录——
  /// 应用私有目录的绝对路径会在重装/升级后变化。
  Future<String> audioPathOf(Work work) async {
    final dir = await directory;
    return '${dir.path}/${work.audioFile}';
  }

  /// 副音轨的同步路径；没有副音轨或根目录未确定时返回 null。
  String? resolvedAltPath(Work work) {
    final alt = work.altAudioFile;
    if (alt == null || alt.isEmpty) return null;
    final root = _cachedRoot ?? _rootOverride;
    if (root == null) return null;
    return '${root.path}/$alt';
  }

  /// 副音轨的绝对路径。没有副音轨时抛异常——调用方必须先看 [Work.hasAlt]。
  Future<String> altAudioPathOf(Work work) async {
    final alt = work.altAudioFile;
    if (alt == null || alt.isEmpty) {
      throw StateError('这条作品没有副音轨');
    }
    final dir = await directory;
    return '${dir.path}/$alt';
  }

  /// 读取全部作品，按时间倒序。索引损坏或缺失时返回空列表而不是抛异常——
  /// 打不开作品列表比丢一条记录更糟。
  Future<List<Work>> loadAll() async {
    final dir = await directory;
    final index = File('${dir.path}/$_indexName');
    if (!await index.exists()) return const <Work>[];

    final List<dynamic> raw;
    try {
      final text = await index.readAsString();
      final decoded = jsonDecode(text);
      if (decoded is! List) return const <Work>[];
      raw = decoded;
    } catch (_) {
      // 半截文件（写入时被杀）或手改坏了：留一份现场再当空处理。
      await _quarantine(index);
      return const <Work>[];
    }

    final works = <Work>[];
    for (final item in raw) {
      if (item is! Map) continue;
      var work = Work.fromJson(item.cast<String, Object?>());
      if (work == null) continue;
      // 文件被外部删掉了就不列出来，免得点开报错。
      if (!await File('${dir.path}/${work.audioFile}').exists()) continue;
      // 副音轨没了就降级成单音轨：留着"可切换"的假象比直接少一条更糟。
      final alt = work.altAudioFile;
      if (alt != null && !await File('${dir.path}/$alt').exists()) {
        work = work.withoutAlt();
      }
      works.add(work);
    }
    works.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return works;
  }

  /// 把索引文件复制一份再删原文件，便于事后排查。
  Future<void> _quarantine(File index) async {
    try {
      await index.copy('${index.path}.bad');
      await index.delete();
    } catch (_) {
      // 挪不动就算了，下次 loadAll 还会再试一遍。
    }
  }

  /// 把 [sourcePath] 复制进作品目录并登记。
  ///
  /// 用**复制**而不是移动：源文件在 `cacheDir` 里由演唱页管理（重唱、退出都会
  /// 删），挪走之后演唱页的清理逻辑会指向一个不存在的路径，回放也会失败。
  /// 一首 3 分钟的成品约 2MB，复制耗时在几十毫秒量级。
  ///
  /// [altSourcePath] 是第二条音轨（混音成品之外的现场原声）。两条挂在同一条
  /// 记录上，回放时切换，列表里仍然只有一行。副音轨复制失败**不致命**：只存
  /// 主音轨、索引不写 alt 字段，用户至少还有一条能听，而不是整次保存失败。
  Future<Work> save({
    required String sourcePath,
    required String songTitle,
    required String artist,
    required int score,
    required int sungLines,
    required int durationMs,
    required String format,
    String? altSourcePath,
    String? altFormat,
  }) {
    return _serialized(() async {
      final source = File(sourcePath);
      if (!await source.exists()) {
        throw const FileSystemException('音频文件不存在，无法保存');
      }
      final dir = await directory;
      final id = '${DateTime.now().millisecondsSinceEpoch}';
      final ext = format == 'm4a' ? 'm4a' : 'wav';
      final target = File('${dir.path}/$id.$ext');

      await source.copy(target.path);

      File? altTarget;
      String? altExt;
      if (altSourcePath != null && altSourcePath.isNotEmpty) {
        final altSource = File(altSourcePath);
        if (await altSource.exists()) {
          altExt = altFormat == 'm4a' ? 'm4a' : 'wav';
          // 加 `-live` 后缀：主副同扩展名时不能都用 `<id>.<ext>`，否则第二次
          // 复制会覆盖第一次，最后只剩一条却写着两条。
          final candidate = File('${dir.path}/$id-live.$altExt');
          try {
            await altSource.copy(candidate.path);
            altTarget = candidate;
          } catch (_) {
            // 副音轨复制失败：降级成单音轨，不打断保存。
            altExt = null;
          }
        }
      }

      final work = Work(
        id: id,
        songTitle: songTitle,
        artist: artist,
        score: score,
        grade: score > 0 ? gradeFor(score) : '',
        sungLines: sungLines,
        durationMs: durationMs,
        createdAt: DateTime.now(),
        audioFile: '$id.$ext',
        format: ext,
        bytes: await target.length(),
        altAudioFile: altTarget == null ? null : '$id-live.$altExt',
        altFormat: altExt,
        altBytes: altTarget == null ? 0 : await altTarget.length(),
      );

      try {
        final existing = await _readIndexRaw(dir);
        existing.insert(0, work.toJson());
        await _writeIndex(dir, existing);
      } catch (_) {
        // 索引没写成功，刚复制的音频就是孤儿：删掉再抛，避免目录里堆无主文件。
        try {
          await target.delete();
        } catch (_) {}
        try {
          await altTarget?.delete();
        } catch (_) {}
        rethrow;
      }
      return work;
    });
  }

  /// 删除一条作品：先改索引再删文件。
  ///
  /// 顺序不能反：先删文件再改索引，一旦写索引失败就会留下"索引有、文件没有"的
  /// 死条目。反过来最多留一个孤儿文件，不影响列表。
  Future<void> delete(Work work) {
    return _serialized(() async {
      final dir = await directory;
      final existing = await _readIndexRaw(dir);
      existing.removeWhere((item) => item['id'] == work.id);
      await _writeIndex(dir, existing);
      final files = <String>[
        work.audioFile,
        if (work.altAudioFile != null && work.altAudioFile!.isNotEmpty)
          work.altAudioFile!,
      ];
      for (final name in files) {
        try {
          final file = File('${dir.path}/$name');
          if (await file.exists()) await file.delete();
        } catch (_) {
          // 文件被播放器占着或已删，忽略：索引里已经没有了，不会再显示。
        }
      }
    });
  }

  Future<List<Map<String, Object?>>> _readIndexRaw(Directory dir) async {
    final index = File('${dir.path}/$_indexName');
    if (!await index.exists()) return <Map<String, Object?>>[];
    try {
      final decoded = jsonDecode(await index.readAsString());
      if (decoded is! List) return <Map<String, Object?>>[];
      return [
        for (final item in decoded)
          if (item is Map) item.cast<String, Object?>(),
      ];
    } catch (_) {
      return <Map<String, Object?>>[];
    }
  }

  /// 原子写：先写 `.tmp` 再 rename。直接覆写时若进程被杀，用户会丢掉整张列表。
  Future<void> _writeIndex(
    Directory dir,
    List<Map<String, Object?>> entries,
  ) async {
    final tmp = File('${dir.path}/$_indexName.tmp');
    await tmp.writeAsString(jsonEncode(entries), flush: true);
    await tmp.rename('${dir.path}/$_indexName');
  }
}
