import 'dart:io';

import 'package:flutter/material.dart';

import 'package:karaoke_mobile/core/format.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/data/song_repository.dart';
import 'package:karaoke_mobile/features/library/import_page.dart';
import 'package:karaoke_mobile/features/settings/webdav_settings_page.dart';
import 'package:karaoke_mobile/features/sing/sing_page.dart';
import 'package:karaoke_mobile/features/works/works_page.dart';

/// 曲库（S3）：本地 kpkg 的浏览、搜索、删除。
///
/// 三件事值得说明：
///
/// - **搜索是纯本地过滤**，不发请求也不重扫目录。曲库规模是几十首，
///   在内存里过一遍比重新打开每个包快几个数量级。
/// - **删除要连索引一起清**：包删了但 `kpkg/.imported.json` 里还留着
///   「远端名 → song_id」，导入页就会把那首歌标成「已在本地」。
/// - **坏包单独列出来**，不再静默跳过。用户至少知道少了哪首、为什么少。
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key, this.repository});

  /// 测试注入用。生产走 [LocalSongRepository]。
  final SongRepository? repository;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  late final SongRepository _repository = widget.repository ?? LocalSongRepository();
  final TextEditingController _searchController = TextEditingController();

  LibrarySnapshot? _snapshot;
  Object? _error;
  bool _loading = true;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      // 已经有列表时不闪成转圈：刷新期间保持旧内容，用户看不到跳动。
      _loading = _snapshot == null;
      _error = null;
    });
    try {
      final snapshot = await _repository.loadAll();
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  /// 搜索匹配：标题 + 歌手，空格分隔的多个词要全部命中。
  ///
  /// 「青花瓷 周杰伦」这种输入比单串匹配好用——用户记不清是歌名还是歌手时
  /// 会一起打出来。空查询返回全部。
  List<SongInfo> get _visibleSongs {
    final all = _snapshot?.songs ?? const <SongInfo>[];
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return all;
    final tokens = query.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    return all.where((song) {
      final haystack = '${song.title} ${song.artist ?? ''}'.toLowerCase();
      return tokens.every(haystack.contains);
    }).toList();
  }

  void _clearQuery() {
    _searchController.clear();
    setState(() => _query = '');
  }

  Future<void> _openImport() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ImportPage(onImported: _load),
      ),
    );
    // 导入页里可能改了配置或删了包，回来统一重扫一次。
    await _load();
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const WebDavSettingsPage()),
    );
  }

  Future<void> _openWorks() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const WorksPage()),
    );
  }

  Future<void> _openSong(SongInfo song) async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => SingPage(song: song)),
    );
  }

  void _showMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// 删除确认。
  ///
  /// 不用滑动删除：一首歌是一个十几 MB 的包，误触的代价是重新下载；
  /// 而且列表本来就要支持点击进入，滑动手势容易和滚动抢。长按 + 二次确认
  /// 慢一点，但不会删错。
  Future<void> _confirmDelete(SongInfo song) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('删除《${song.title}》'),
        content: Text(
          '从本机删除这个包，释放 ${formatBytes(song.bytes)}。\n'
          '需要时可以再从 WebDAV 导入，但要重新下载。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    try {
      await _repository.delete(song);
      _showMessage('已删除《${song.title}》，释放 ${formatBytes(song.bytes)}');
      await _load();
    } catch (e) {
      _showMessage('删除失败：$e');
    }
  }

  Future<void> _deleteBroken(BrokenPackage broken) async {
    try {
      await _repository.deleteBroken(broken);
      _showMessage('已删除 ${broken.fileName}');
      await _load();
    } catch (e) {
      _showMessage('删除失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('曲库'),
        actions: [
          IconButton(
            tooltip: '我的作品',
            icon: const Icon(Icons.library_music_outlined),
            onPressed: _openWorks,
          ),
          IconButton(
            tooltip: '从 WebDAV 导入',
            icon: const Icon(Icons.cloud_download_outlined),
            onPressed: _openImport,
          ),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _load,
          ),
          IconButton(
            tooltip: 'WebDAV 设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());

    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline,
                size: 40,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 12),
              Text('读取曲库失败', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                '$error',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              FilledButton.tonal(onPressed: _load, child: const Text('重试')),
            ],
          ),
        ),
      );
    }

    final snapshot = _snapshot;
    if (snapshot == null || snapshot.isEmpty) return _emptyLibrary();

    final visible = _visibleSongs;
    final hasSongs = snapshot.songs.isNotEmpty;

    return Column(
      children: [
        if (snapshot.broken.isNotEmpty) _brokenBanner(snapshot.broken),
        if (hasSongs) _searchField(),
        if (hasSongs) _statsRow(snapshot.songs.length, visible.length),
        Expanded(child: _listOrHint(snapshot, visible)),
      ],
    );
  }

  Widget _searchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: TextField(
        controller: _searchController,
        onChanged: (value) => setState(() => _query = value),
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: '搜索歌名或歌手',
          prefixIcon: const Icon(Icons.search, size: 20),
          suffixIcon: _query.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空搜索',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: _clearQuery,
                ),
          isDense: true,
          filled: true,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide.none,
          ),
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
        ),
      ),
    );
  }

  Widget _statsRow(int total, int matched) {
    final snapshot = _snapshot;
    final text = _query.trim().isEmpty
        ? '共 $total 首 · ${formatBytes(snapshot?.bytes ?? 0)}'
        : '匹配 $matched / $total 首';
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 4),
      child: Row(
        children: [
          Text(
            text,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.outline,
                ),
          ),
          const Spacer(),
          // 长按删除没有任何视觉线索，不写出来没人会发现。
          Text(
            '长按歌曲可删除',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.outline,
                ),
          ),
        ],
      ),
    );
  }

  Widget _listOrHint(LibrarySnapshot snapshot, List<SongInfo> visible) {
    if (snapshot.songs.isEmpty) {
      return _Hint(
        icon: Icons.music_off_outlined,
        title: '曲库里没有可唱的包',
        message: '上面列出的包都打不开，删掉后重新导入即可。',
        actionLabel: '从 WebDAV 导入',
        onAction: _openImport,
      );
    }
    if (visible.isEmpty) {
      return _Hint(
        icon: Icons.search_off,
        title: '没有匹配的歌',
        message: '换个关键词试试，或者清空搜索看全部 ${snapshot.songs.length} 首。',
        actionLabel: '清空搜索',
        onAction: _clearQuery,
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        // 曲库只有几首时也要能下拉刷新。
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 24),
        itemCount: visible.length,
        separatorBuilder: (_, __) => const Divider(height: 1, indent: 76),
        itemBuilder: (context, index) => _SongTile(
          song: visible[index],
          onTap: () => _openSong(visible[index]),
          onLongPress: () => _confirmDelete(visible[index]),
        ),
      ),
    );
  }

  /// 坏包横幅。不是错误页：好歌照常能唱，只是把「少了哪首、为什么」说清楚。
  Widget _brokenBanner(List<BrokenPackage> broken) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.errorContainer.withValues(alpha: 0.35),
      child: InkWell(
        onTap: () => _showBrokenSheet(broken),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 18, color: scheme.error),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${broken.length} 个包打不开，已从曲库跳过',
                  style: TextStyle(fontSize: 12, color: scheme.onSurface),
                ),
              ),
              Text(
                '查看',
                style: TextStyle(fontSize: 12, color: scheme.error),
              ),
              const SizedBox(width: 2),
              Icon(Icons.chevron_right, size: 16, color: scheme.error),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showBrokenSheet(List<BrokenPackage> broken) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                '${broken.length} 个包打不开',
                style: Theme.of(sheetContext).textTheme.titleMedium,
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: broken.length,
                itemBuilder: (_, index) {
                  final pkg = broken[index];
                  return ListTile(
                    leading: const Icon(Icons.broken_image_outlined),
                    title: Text(
                      pkg.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text('${pkg.reason} · ${formatBytes(pkg.bytes)}'),
                    trailing: IconButton(
                      tooltip: '删除这个包',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () {
                        Navigator.pop(sheetContext);
                        _deleteBroken(pkg);
                      },
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _emptyLibrary() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.music_note_outlined,
              size: 44,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 14),
            Text('曲库还是空的', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              '把打包好的 .kpkg 放进 NAS 的 WebDAV 目录，\n'
              '再从应用里导入即可开唱。',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 20),
            FilledButton.tonalIcon(
              onPressed: _openImport,
              icon: const Icon(Icons.cloud_download_outlined),
              label: const Text('从 WebDAV 导入'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一行歌：封面缩略图 + 标题 + 歌手 + 时长。
class _SongTile extends StatelessWidget {
  const _SongTile({
    required this.song,
    required this.onTap,
    required this.onLongPress,
  });

  final SongInfo song;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      onTap: onTap,
      onLongPress: onLongPress,
      leading: SongCover(song: song),
      title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        song.artist?.trim().isNotEmpty == true ? song.artist!.trim() : '未知歌手',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Text(
        formatDuration(song.durationMs),
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}

/// 封面缩略图。没有封面、或文件被清掉时退回音符图标——绝不空出一块。
class SongCover extends StatelessWidget {
  const SongCover({super.key, required this.song, this.size = 44});

  final SongInfo song;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fallback = Container(
      width: size,
      height: size,
      color: scheme.surfaceContainerHighest,
      child: Icon(Icons.music_note, size: size * 0.5, color: scheme.outline),
    );
    final path = song.coverPath;
    // 按显示尺寸解码，不按文件原尺寸：封面可能是 4K 视频帧，一张解出来
    // 就是 3840×2160×4 ≈ 33MB 内存，列表滚两屏就能把中端机压到 OOM。
    final dpr = MediaQuery.of(context).devicePixelRatio;
    final decodeSize = (size * dpr).round();
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: path == null
          ? fallback
          : Image.file(
              File(path),
              width: size,
              height: size,
              cacheWidth: decodeSize,
              cacheHeight: decodeSize,
              fit: BoxFit.cover,
              // 文件在扫完目录之后被删、或解出来的不是图片，都退回图标。
              errorBuilder: (_, __, ___) => fallback,
            ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({
    required this.icon,
    required this.title,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: Theme.of(context).colorScheme.outline),
            const SizedBox(height: 12),
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            FilledButton.tonal(onPressed: onAction, child: Text(actionLabel)),
          ],
        ),
      ),
    );
  }
}
