import 'dart:io';

import 'package:karaoke_mobile/core/bridge.dart';
import 'package:karaoke_mobile/services/perf_probe.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:path_provider/path_provider.dart';

/// 一期曲库：扫描本地目录中的 .kpkg 文件。对应 ADR-007 的 SongRepository 抽象，
/// 三期切换到对象存储时只需替换本类实现。
abstract class SongRepository {
  Future<List<SongInfo>> loadAll();
}

class LocalSongRepository implements SongRepository {
  LocalSongRepository();

  /// 并发打开的上限。
  ///
  /// 打开一个包实测约 13ms（解压 manifest、词轴、评分参考），串行时曲库加载
  /// 时间就是「包数 × 13ms」——50 首要 650ms，列表才出来。打开本身是异步的
  /// （Rust 侧线程池），这里加有界并发把等待压到百毫秒级；限制在 4 是为了
  /// 不在低端机上把线程池与解压缓冲区一起挤爆。
  static const int _concurrency = 4;

  Future<Directory> get _directory async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/kpkg');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  @override
  Future<List<SongInfo>> loadAll() async {
    final dir = await _directory;
    final files = dir.listSync().whereType<File>().where(_isKpkg).toList();
    if (files.isEmpty) return const <SongInfo>[];

    final span = PerfProbe.start('library_scan');
    final songs = <SongInfo>[];
    var next = 0;
    // 共享游标 + 有限 worker：Dart 单线程，自增之间没有 await，不存在竞态。
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= files.length) return;
        final song = await _openOne(files[index]);
        if (song != null) songs.add(song);
      }
    }

    await Future.wait([
      for (var i = 0; i < _concurrency && i < files.length; i++) worker(),
    ]);

    songs.sort((a, b) => a.title.compareTo(b.title));
    span.done('files=${files.length} ok=${songs.length}');
    return songs;
  }

  /// 读一个包的元数据。单个损坏包返回 null，不影响整个曲库。
  Future<SongInfo?> _openOne(File file) async {
    int? handle;
    try {
      handle = await KaraokeBridge.instance.open(file.path);
      if (handle <= 0) return null;
      return SongInfo.fromInfoJson(
        KaraokeBridge.instance.info(handle),
        file.path,
      );
    } on KaraokeBridgeException {
      return null;
    } catch (_) {
      return null;
    } finally {
      if (handle != null && handle > 0) {
        KaraokeBridge.instance.close(handle);
      }
    }
  }

  bool _isKpkg(File file) => file.path.toLowerCase().endsWith('.kpkg');
}
