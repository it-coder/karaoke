/// song_id 可能含 `/`、`:` 等在 Android 文件系统里非法或危险，也可能很长。
///
/// 包文件、封面副本都用它做文件名，必须保证同一 song_id 永远映射到同一个
/// 安全名字——否则删歌时按 song_id 找封面就会漏。
String safeFileName(String songId) {
  final replaced = songId.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
  final collapsed = replaced.replaceAll(RegExp(r'\s+'), '_').trim();
  final trimmed = collapsed.replaceAll(RegExp(r'^_+|_+$'), '');
  final base = trimmed.isEmpty ? 'song' : trimmed;
  return base.length > 80 ? base.substring(0, 80) : base;
}
