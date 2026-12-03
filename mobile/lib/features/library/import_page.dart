import 'package:flutter/material.dart';

import 'package:karaoke_mobile/data/song_import_service.dart';
import 'package:karaoke_mobile/data/webdav_client.dart';
import 'package:karaoke_mobile/data/webdav_settings.dart';
import 'package:karaoke_mobile/features/settings/webdav_settings_page.dart';

/// 从 WebDAV 选择并导入 kpkg（ADR-007 决策 1）。
class ImportPage extends StatefulWidget {
  const ImportPage({
    super.key,
    this.onImported,
    this.settingsStore = const WebDavSettingsStore(),
    this.clientFactory,
    this.serviceFactory,
  });

  /// 每成功导入一首就回调，让曲库立即刷新，不必等用户返回。
  final VoidCallback? onImported;
  final WebDavSettingsStore settingsStore;

  /// 测试注入点：替换网络客户端。
  final WebDavClient Function(WebDavSettings settings)? clientFactory;

  /// 测试注入点：替换导入服务（真实的会用到 path_provider 与 Rust 核心）。
  final SongImportService Function(WebDavDownloader downloader)? serviceFactory;

  @override
  State<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends State<ImportPage> {
  WebDavClient? _client;
  SongImportService? _service;

  bool _loading = true;
  bool _needsSetup = false;
  WebDavException? _error;

  /// 可导入的条目（只含 `.kpkg`），列表直接渲染它。
  List<WebDavEntry> _entries = const [];

  /// 远端返回的**全量**条目，不过滤。
  ///
  /// 只留 kpkg 会让"列表是空的"变成黑盒：目录空、放错目录、文件后缀被改过
  /// 这三种情况看起来一模一样。空态要靠它把实际情况说出来。
  List<WebDavEntry> _remoteEntries = const [];

  /// 当前配置的地址，空态里拼"建议改成的路径"用。
  String _baseUrl = '';

  Set<String> _localNames = <String>{};
  final Set<String> _importedNow = <String>{};

  String? _downloading;
  int _received = 0;
  int _total = 0;
  int _bulkDone = 0;
  int _bulkTotal = 0;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  @override
  void dispose() {
    _client?.close();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loading = true;
      _error = null;
      _needsSetup = false;
    });

    final WebDavSettings settings;
    try {
      settings = await widget.settingsStore.load();
    } catch (e) {
      _fail('读取 WebDAV 配置失败：$e', '重新保存一次配置');
      return;
    }
    if (!mounted) return;

    if (!settings.isConfigured) {
      setState(() {
        _loading = false;
        _needsSetup = true;
      });
      return;
    }

    _client?.close();
    _client = null;
    _service = null;

    try {
      // 客户端与服务的构造也放进 try：HttpClient 创建本身就可能抛
      // （平台不支持、代理配置异常），在外面抛会让页面永远停在 loading。
      final client =
          widget.clientFactory?.call(settings) ?? WebDavClient(settings: settings);
      final downloader = WebDavClientDownloader(client);
      final service = widget.serviceFactory?.call(downloader) ??
          SongImportService(downloader: downloader);
      _client = client;
      _service = service;

      // 下载残留不会污染曲库，但会占空间，顺手清掉。
      await service.cleanupStaleParts();
      final localNames = await service.localFileNames();
      final entries = await client.list();
      if (!mounted) return;
      setState(() {
        _localNames = localNames;
        _remoteEntries = entries;
        _entries = entries.where((entry) => entry.isKpkg).toList();
        _baseUrl = settings.baseUrl;
        _loading = false;
      });
    } on WebDavException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    } catch (e) {
      // 任何非网络异常（本地目录不可写等）也必须结束 loading，
      // 否则页面会永远停在转圈上，用户只能强杀。
      _fail('准备导入时出错：$e', '检查应用存储权限后重试');
    }
  }

  void _fail(String message, String hint) {
    if (!mounted) return;
    setState(() {
      _error = WebDavException(
        WebDavErrorKind.badResponse,
        message,
        hint: hint,
      );
      _loading = false;
    });
  }

  Future<void> _openSettings() async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => WebDavSettingsPage(store: widget.settingsStore),
      ),
    );
    if (changed == true) await _bootstrap();
  }

  bool _isImported(WebDavEntry entry) => _localNames.contains(entry.name);

  /// 提示语里显示的歌名：去掉 `.kpkg` 后缀，比整串文件名好读。
  String _stem(String name) => name.toLowerCase().endsWith('.kpkg')
      ? name.substring(0, name.length - 5)
      : name;

  Future<void> _download(WebDavEntry entry) async {
    final service = _service;
    if (service == null || _downloading != null) return;

    setState(() {
      _downloading = entry.name;
      _received = 0;
      _total = entry.sizeBytes;
    });

    try {
      final outcome = await service.import(
        entry,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            // 服务器没给 content-length 时按远端大小估算，仍能显示大致进度。
            _total = total > 0 ? total : entry.sizeBytes;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        // 集合里装的是**远端文件名**；落盘名是 song_id，映射由服务层的索引负责。
        _localNames.add(entry.name);
        _importedNow.add(entry.name);
        _downloading = null;
      });
      widget.onImported?.call();
      _toast(
        '${outcome.overwritten ? '已覆盖' : '已导入'}《${outcome.info.title}》'
        '· ${_mb(outcome.bytes)} · ${outcome.elapsed.inMilliseconds}ms',
      );
    } on ImportException catch (e) {
      if (!mounted) return;
      setState(() => _downloading = null);
      _showFailure(entry, e);
    }
  }

  Future<void> _downloadAll() async {
    final pending = _entries.where((entry) => !_isImported(entry)).toList();
    if (pending.isEmpty) {
      _toast('远端歌曲都已在本地');
      return;
    }
    final failures = <String>[];
    for (var index = 0; index < pending.length; index++) {
      if (!mounted) return;
      setState(() {
        _bulkDone = index;
        _bulkTotal = pending.length;
      });
      final entry = pending[index];
      final before = _importedNow.length;
      await _download(entry);
      if (_importedNow.length == before) failures.add(entry.name);
    }
    if (!mounted) return;
    setState(() {
      _bulkDone = 0;
      _bulkTotal = 0;
    });
    _toast(failures.isEmpty
        ? '全部导入完成：${pending.length} 首'
        : '完成 ${pending.length - failures.length} 首，失败 ${failures.length} 首');
  }

  void _showFailure(WebDavEntry entry, ImportException e) {
    final isNetwork = e.kind == ImportErrorKind.download;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('《${_stem(entry.name)}》导入失败：${e.message}'),
        duration: const Duration(seconds: 6),
        action: SnackBarAction(
          label: isNetwork ? '去设置' : '重试',
          onPressed: isNetwork ? _openSettings : () => _download(entry),
        ),
      ),
    );
  }

  void _toast(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('从 WebDAV 导入'),
        actions: [
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
          IconButton(
            tooltip: '刷新',
            // 下载中刷新会关掉 HttpClient，把正在下载的那首打断。
            icon: const Icon(Icons.refresh),
            onPressed: _loading || _downloading != null ? null : _bootstrap,
          ),
        ],
      ),
      floatingActionButton: (_entries.isEmpty || _loading)
          ? null
          : FloatingActionButton.extended(
              onPressed: _downloading != null ? null : _downloadAll,
              icon: const Icon(Icons.cloud_download_outlined),
              label: const Text('全部导入'),
            ),
      body: Column(
        children: [
          if (_downloading != null) _buildProgress(),
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  Widget _buildProgress() {
    final ratio = _total > 0 ? (_received / _total).clamp(0.0, 1.0) : null;
    final percent = ratio == null ? null : '${(ratio * 100).toStringAsFixed(0)}%';
    final bulk = _bulkTotal > 0 ? '（${_bulkDone + 1}/$_bulkTotal）' : '';
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '正在下载$bulk $_downloading',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              Text(
                '${_mb(_received)}${percent == null ? '' : ' · $percent'}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: ratio),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());

    if (_needsSetup) {
      return _MessageState(
        icon: Icons.cloud_off_outlined,
        title: '还没有配置 WebDAV',
        message: '在家庭 NAS 上启用 WebDAV，把打包好的 .kpkg 放进一个目录，\n'
            '再把该目录地址填进来。',
        actionLabel: '去设置',
        onAction: _openSettings,
      );
    }

    if (_error != null) {
      return _MessageState(
        icon: Icons.error_outline,
        title: _error!.message,
        message: _error!.hint ?? '检查配置后重试',
        detail: _error!.detail,
        actionLabel: '重试',
        onAction: _bootstrap,
        secondaryLabel: '检查设置',
        onSecondary: _openSettings,
      );
    }

    if (_entries.isEmpty) return _emptyState();

    return ListView.separated(
      padding: const EdgeInsets.only(bottom: 88),
      itemCount: _entries.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final entry = _entries[index];
        final imported = _isImported(entry);
        final busy = _downloading == entry.name;
        return ListTile(
          leading: Icon(
            imported ? Icons.check_circle : Icons.audiotrack,
            color: imported ? Theme.of(context).colorScheme.primary : null,
          ),
          title: Text(_stem(entry.name)),
          subtitle: Text(
            [
              entry.sizeLabel,
              if (entry.lastModified != null) _formatDate(entry.lastModified!),
              if (imported) '已在本地',
            ].join(' · '),
          ),
          trailing: busy
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : IconButton(
                  tooltip: imported ? '重新下载' : '下载',
                  icon: Icon(imported
                      ? Icons.download_for_offline_outlined
                      : Icons.download_outlined),
                  onPressed: _downloading == null ? () => _download(entry) : null,
                ),
          onTap: _downloading == null ? () => _download(entry) : null,
        );
      },
    );
  }

  /// 空态。必须能回答"到底是目录空，还是文件不对"——否则用户只能猜。
  Widget _emptyState() {
    final remote = _remoteEntries;

    if (remote.isEmpty) {
      return _MessageState(
        icon: Icons.folder_off_outlined,
        title: '远端目录是空的',
        message: '服务器在该地址下返回了 0 个条目。\n'
            '坚果云要填到具体目录，形如 '
            'https://dav.jianguoyun.com/dav/曲库。',
        actionLabel: '刷新',
        onAction: _bootstrap,
        secondaryLabel: '检查设置',
        onSecondary: _openSettings,
      );
    }

    final dirs = remote.where((entry) => entry.isCollection).toList();
    final files = remote.where((entry) => !entry.isCollection).toList();
    // 后缀被改过（.kpkg.zip、.kpkg.part、以及"xxx.kpkg (1)"这类）最难自查，
    // 单独点名。
    final suspicious = files
        .map((entry) => entry.name)
        .where(_looksLikeKpkg)
        .toList();

    final lines = <String>[
      '这个目录下有 ${remote.length} 项，但没有可导入的 .kpkg。',
      if (dirs.isNotEmpty)
        '其中 ${dirs.length} 个子目录：${dirs.take(3).map((e) => '${e.name}/').join('、')}'
            '${dirs.length > 3 ? ' 等' : ''}。\n'
            '本页只列当前目录，不进子目录——把地址填到子目录即可。',
      if (dirs.length == 1)
        '例如 ${WebDavSettings.normalizeBaseUrl(_baseUrl)}/${dirs.first.name}',
      if (suspicious.isNotEmpty)
        '「${suspicious.first}」看着像 kpkg，但后缀不对；'
            '导入只认以 .kpkg 结尾的文件名。',
      if (files.isNotEmpty && suspicious.isEmpty)
        '文件：${files.take(5).map((e) => e.name).join('、')}'
            '${files.length > 5 ? ' 等' : ''}',
    ];

    return _MessageState(
      icon: Icons.folder_open_outlined,
      title: '这个目录里没有 .kpkg',
      message: lines.first,
      detail: lines.skip(1).join('\n\n'),
      actionLabel: '刷新',
      onAction: _bootstrap,
      secondaryLabel: '检查设置',
      onSecondary: _openSettings,
    );
  }

  /// 名字里带 `kpkg` 但不是以 `.kpkg` 结尾——多半是上传/解压时被加了后缀。
  static bool _looksLikeKpkg(String name) {
    final lower = name.toLowerCase();
    return lower.contains('kpkg') && !lower.endsWith('.kpkg');
  }

  String _formatDate(DateTime date) {
    final local = date.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }
}

class _MessageState extends StatelessWidget {
  const _MessageState({
    required this.icon,
    required this.title,
    required this.message,
    this.detail,
    required this.actionLabel,
    required this.onAction,
    this.secondaryLabel,
    this.onSecondary,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? detail;
  final String actionLabel;
  final VoidCallback onAction;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  @override
  Widget build(BuildContext context) {
    // 空态的诊断文案可能很长（目录名一多就换行），套滚动避免小屏溢出。
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 44, color: Theme.of(context).colorScheme.outline),
            const SizedBox(height: 14),
            Text(
              title,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (detail != null && detail!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                detail!,
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: Theme.of(context).hintColor),
              ),
            ],
            const SizedBox(height: 20),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton.tonal(onPressed: onAction, child: Text(actionLabel)),
                if (secondaryLabel != null) ...[
                  const SizedBox(width: 12),
                  TextButton(onPressed: onSecondary, child: Text(secondaryLabel!)),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}
