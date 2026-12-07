import 'dart:convert';
import 'dart:io';

import 'package:karaoke_mobile/data/safe_name.dart';

/// `kpkg/.imported.json`：远端文件名 → song_id。
///
/// 落盘名是 `<song_id>.kpkg`（同 ID 天然覆盖），远端名可能是任意名字
/// （`tuichu-001.kpkg`），两者对不上。只按文件名比对会导致重进导入页后
/// 「已在本地」全部消失，用户反复重下十几 MB。所以另存一份映射。
///
/// 删除歌曲时也要从这里摘掉对应条目，否则导入页会一直把远端文件标成
/// 「已在本地」，而本地其实已经没有它了。
class ImportedIndex {
  ImportedIndex(this.root);

  static const String fileName = '.imported.json';

  /// 曲库目录（`documents/kpkg`）。
  final Directory root;

  File get _file => File('${root.path}/$fileName');

  /// 读映射。损坏或缺失时返回空表——这只是体验优化，绝不能因为索引读不出来
  /// 就让导入或曲库加载失败。
  Map<String, String> read() {
    if (!_file.existsSync()) return <String, String>{};
    try {
      final decoded = jsonDecode(_file.readAsStringSync());
      if (decoded is! Map) return <String, String>{};
      final items = decoded['items'];
      if (items is! Map) return <String, String>{};
      return {
        for (final entry in items.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    } catch (_) {
      return <String, String>{};
    }
  }

  void put(String remoteName, String songId) {
    final items = read();
    items[remoteName] = songId;
    _write(items);
  }

  /// 删掉指向 [songId] 的所有映射，返回移除条数。
  ///
  /// 一个 song_id 可能对应多个远端文件名（同一个包被改过名），所以是过滤
  /// 而不是删单条。
  int removeSong(String songId) {
    final items = read();
    final before = items.length;
    items.removeWhere((_, value) => value == songId);
    final removed = before - items.length;
    if (removed > 0) _write(items);
    return removed;
  }

  /// 按**本地包文件名**摘映射。
  ///
  /// 删坏包时只知道文件名（`<song_id>.kpkg`），不知道原始 song_id——反过来
  /// 按 [safeFileName] 还原不出来。这里用与 `localFileNames()` 相同的匹配规则。
  int removeByLocalFile(String localFileName) {
    final items = read();
    final before = items.length;
    items.removeWhere(
      (_, songId) => '${safeFileName(songId)}.kpkg' == localFileName,
    );
    final removed = before - items.length;
    if (removed > 0) _write(items);
    return removed;
  }

  void _write(Map<String, String> items) {
    try {
      _file.writeAsStringSync(
        jsonEncode({'version': 1, 'items': items}),
        flush: true,
      );
    } on FileSystemException {
      // 索引写不进去不影响主流程，最多下次多下一次。
    }
  }
}
