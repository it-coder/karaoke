import 'dart:io';

import 'package:karaoke_mobile/core/bridge.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:path_provider/path_provider.dart';

/// 一期曲库：扫描本地目录中的 .kpkg 文件。对应 ADR-007 的 SongRepository 抽象，
/// 三期切换到对象存储时只需替换本类实现。
abstract class SongRepository {
  Future<List<SongInfo>> loadAll();
}

class LocalSongRepository implements SongRepository {
  LocalSongRepository();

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
    final songs = <SongInfo>[];

    for (final file in files) {
      final handle = await KaraokeBridge.instance.open(file.path);
      if (handle <= 0) continue;
      try {
        final info = KaraokeBridge.instance.info(handle);
        songs.add(SongInfo.fromInfoJson(info, file.path));
      } on KaraokeBridgeException {
        // 单个损坏包不影响整个曲库。
      } finally {
        KaraokeBridge.instance.close(handle);
      }
    }

    songs.sort((a, b) => a.title.compareTo(b.title));
    return songs;
  }

  bool _isKpkg(File file) => file.path.toLowerCase().endsWith('.kpkg');
}
