import 'package:flutter/material.dart';

import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/data/song_repository.dart';
import 'package:karaoke_mobile/features/library/import_page.dart';
import 'package:karaoke_mobile/features/settings/webdav_settings_page.dart';
import 'package:karaoke_mobile/features/sing/sing_page.dart';
import 'package:karaoke_mobile/features/works/works_page.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  final SongRepository _repository = LocalSongRepository();
  late Future<List<SongInfo>> _songs;

  @override
  void initState() {
    super.initState();
    _songs = _repository.loadAll();
  }

  void _reload() {
    setState(() => _songs = _repository.loadAll());
  }

  Future<void> _openImport() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ImportPage(onImported: _reload),
      ),
    );
    // 导入页里可能改了配置或删了包，回来统一重扫一次。
    _reload();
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
            onPressed: _reload,
          ),
          IconButton(
            tooltip: 'WebDAV 设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: FutureBuilder<List<SongInfo>>(
        future: _songs,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(child: Text('读取曲库失败：${snapshot.error}'));
          }
          final songs = snapshot.data ?? [];
          if (songs.isEmpty) {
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
                    Text(
                      '曲库还是空的',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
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
          return ListView.separated(
            itemCount: songs.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final song = songs[index];
              return ListTile(
                leading: const Icon(Icons.music_note),
                title: Text(song.title),
                subtitle: Text(song.artist ?? '未知歌手'),
                trailing: Text(_formatDuration(song.durationMs)),
                onTap: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => SingPage(song: song),
                    ),
                  );
                },
              );
            },
          );
        },
      ),
    );
  }

  String _formatDuration(int ms) {
    final total = ms ~/ 1000;
    final minutes = total ~/ 60;
    final seconds = total % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}
