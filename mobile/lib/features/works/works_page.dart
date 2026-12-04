import 'dart:async';

import 'package:flutter/material.dart';

import 'package:karaoke_mobile/data/work.dart';
import 'package:karaoke_mobile/data/work_repository.dart';
import 'package:karaoke_mobile/features/sing/review_sheet.dart';
import 'package:karaoke_mobile/services/audio_service.dart';

/// 我的作品（P2）：演唱结束后保存下来的成品。
///
/// 这里的每一项都是用户明确点过「保存作品」的，所以默认行为是**不自动清理**。
/// 存储只受设备空间限制，列表顶部显示总占用，让用户自己决定删哪条。
class WorksPage extends StatefulWidget {
  /// 注入用于测试；生产用默认构造（`documents/works`）。
  final WorkRepository? repository;
  final AudioService? audio;

  /// 覆盖列表来源。默认读 [repository]。
  ///
  /// 存在这个口子是因为 `testWidgets` 跑在 FakeAsync 里，`dart:io` 的完成回调
  /// 不会被推进——widget 测试里读真实磁盘会永远停在 loading。磁盘语义交给
  /// `work_repository_test` 用真实文件覆盖，这里只测渲染与交互。
  final Future<List<Work>> Function()? loader;

  const WorksPage({
    super.key,
    this.repository,
    this.audio,
    this.loader,
  });

  @override
  State<WorksPage> createState() => _WorksPageState();
}

class _WorksPageState extends State<WorksPage> {
  late final WorkRepository _repo = widget.repository ?? WorkRepository();
  late final AudioService _audio = widget.audio ?? AudioService();
  late Future<List<Work>> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<Work>> _load() => (widget.loader ?? _repo.loadAll)();

  void _reload() {
    setState(() => _future = _load());
  }

  Future<void> _play(Work work) async {
    final path = _repo.resolvedAudioPath(work) ?? await _repo.audioPathOf(work);
    final tracks = <ReviewTrack>[
      ReviewTrack(label: work.mixed ? '混音版' : '现场版', path: path),
    ];
    if (work.hasAlt) {
      final alt =
          _repo.resolvedAltPath(work) ?? await _repo.altAudioPathOf(work);
      final altLabel = work.altFormat == 'm4a' ? '混音版' : '现场版';
      tracks.add(ReviewTrack(
        // 极端情况（两条同格式）下加后缀，避免 chips 出现两个一样的标签，
        // 那样点了也分不清切没切。
        label: altLabel == tracks.first.label ? '另一版' : altLabel,
        path: alt,
      ));
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => ReviewSheet(
        audio: _audio,
        // 作品的两条音轨都已经落盘，是静态列表，不走混音进度那套。
        tracks: tracks,
        recording: Recording(
          path: path,
          durationMs: work.durationMs,
          bytes: work.bytes,
          truncated: false,
        ),
        headerTitle: work.songTitle,
        caption: _captionOf(work),
      ),
    );
    // 面板关闭后释放播放器，否则它会一直占着解码器。
    try {
      await _audio.closeReview();
    } catch (_) {
      // 已关闭或平台不支持，忽略。
    }
  }

  Future<bool> _confirmDelete(Work work) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除作品？'),
        content: Text('「${work.songTitle}」的录音与成绩会一起删除，无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _delete(Work work) async {
    try {
      await _repo.delete(work);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删除失败：$e')));
      }
    }
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('我的作品'),
        actions: [
          FutureBuilder<List<Work>>(
            future: _future,
            builder: (_, snapshot) {
              final works = snapshot.data;
              if (works == null || works.isEmpty) return const SizedBox.shrink();
              final total = works.fold<int>(0, (sum, w) => sum + w.totalBytes);
              return Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Center(
                  child: Text(
                    '${works.length} 首 · ${formatBytes(total)}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              );
            },
          ),
        ],
      ),
      body: FutureBuilder<List<Work>>(
        future: _future,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return _message(
              icon: Icons.error_outline,
              title: '读取作品失败',
              detail: '${snapshot.error}',
            );
          }
          final works = snapshot.data ?? const <Work>[];
          if (works.isEmpty) {
            return _message(
              icon: Icons.library_music_outlined,
              title: '还没有作品',
              detail: '唱完一首后，在结果页点「保存作品」就会出现在这里。',
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: works.length,
            separatorBuilder: (_, __) => const Divider(height: 1, indent: 72),
            itemBuilder: (_, index) => _tile(works[index]),
          );
        },
      ),
    );
  }

  Widget _tile(Work work) {
    return Dismissible(
      key: ValueKey(work.id),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) => _confirmDelete(work),
      onDismissed: (_) => unawaited(_delete(work)),
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        color: const Color(0xFFB3261E),
        child: const Icon(Icons.delete_outline, color: Colors.white),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        leading: _badge(work),
        title: Text(
          work.songTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text(
            workSubtitle(work),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
        ),
        trailing: Text(
          work.scored ? '${work.score}' : '—',
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: work.scored ? _gradeColor(work.grade) : Colors.grey,
          ),
        ),
        onTap: () => unawaited(_play(work)),
      ),
    );
  }

  /// 等级徽章。未计分的作品显示破折号——它不是 D 级，是"没测"。
  Widget _badge(Work work) {
    final color = work.scored ? _gradeColor(work.grade) : Colors.grey;
    return Container(
      width: 44,
      height: 44,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        work.scored ? work.grade : '—',
        style: TextStyle(
          color: color,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _message({
    required IconData icon,
    required String title,
    required String detail,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 44, color: Colors.grey.shade400),
            const SizedBox(height: 14),
            Text(title, style: const TextStyle(fontSize: 16)),
            const SizedBox(height: 8),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
            ),
          ],
        ),
      ),
    );
  }

  String _captionOf(Work work) {
    final parts = <String>[
      if (work.scored) '${work.grade} · ${work.score} 分' else '未计分',
      if (work.hasAlt)
        '两条音轨可切换（混音版 + 现场版）'
      else if (work.mixed)
        '混音版（人声 + 伴奏）'
      else
        '现场版（未与伴奏混音，体积偏大）',
      '${formatDate(work.createdAt)} 保存',
    ];
    return parts.join(' · ');
  }
}

/// 等级配色。S 金 / A 绿 / B 蓝 / C、D 灰阶。
Color _gradeColor(String grade) {
  switch (grade) {
    case 'S':
      return const Color(0xFFE6A700);
    case 'A':
      return const Color(0xFF1D9E75);
    case 'B':
      return const Color(0xFF3B82F6);
    case 'C':
      return const Color(0xFF6B7280);
    default:
      return const Color(0xFF9CA3AF);
  }
}

/// 列表副标题：`歌手 · 3:12 · 混音版 · 12-04 10:20`。
///
/// 抽成纯函数是因为空歌手很容易拼出 `· 3:12` 这种前导分隔符，而这种小瑕疵
/// 只有在真机上才看得见。
String workSubtitle(Work work) {
  final parts = <String>[
    if (work.artist.trim().isNotEmpty) work.artist.trim(),
    formatDuration(work.durationMs),
    if (work.hasAlt)
      '混音版 + 现场版'
    else
      work.mixed ? '混音版' : '现场版',
    formatDate(work.createdAt),
  ];
  return parts.join(' · ');
}

/// `192000` → `3:12`。
String formatDuration(int ms) {
  final total = (ms / 1000).floor().clamp(0, 359999);
  final minutes = total ~/ 60;
  final seconds = total % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// 字节数 → `1.4 MB` / `860 KB`。作品列表只用来看"占了多少"，不需要更细。
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(0)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}

/// `12-04 10:20`。不显示年份：作品都是近期录的，年份挤占宽度。
String formatDate(DateTime time) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
}
