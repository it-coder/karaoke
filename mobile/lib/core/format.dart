/// 体积与时长格式化。曲库、作品、导入页共用一套口径，避免同一个 15MB 的包
/// 在一处显示 `15.3 MB`、在另一处显示 `15360 KB`。
library;

/// 字节数 → `1.4 MB` / `860 KB`。列表只用来看"占了多少"，不需要更细。
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(0)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}

/// `192000` → `3:12`。
String formatDuration(int ms) {
  final total = (ms / 1000).floor().clamp(0, 359999);
  final minutes = total ~/ 60;
  final seconds = total % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}
