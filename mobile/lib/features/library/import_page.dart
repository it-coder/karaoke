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

  /// 从 baseUrl 到**当前所在目录**的路径段，空表示 baseUrl 本身。
  ///
  /// 用段列表而不是拼好的字符串：面包屑每一级都要能回退，拼成字符串之后
  /// 还得再拆一次，且目录名里含 `/`（某些服务端允许）时会拆错。
  List<String> _path = const [];

  /// 当前目录可显示的条目：子目录 + `.kpkg`，列表直接渲染它。
  List<WebDavEntry> _entries = const [];

  /// 当前目录远端返回的**全量**条目，不过滤。
  ///
  /// 只留 kpkg 会让"列表是空的"变成黑盒：目录空、放错目录、文件后缀被改过
  /// 这三种情况看起来一模一样。空态与"另有 N 个文件"提示都靠它。
  List<WebDavEntry> _remoteEntries = const [];

  /// 路径 → 该目录的全量条目。退回上一级时不必重新 PROPFIND。
  ///
  /// NAS 的目录响应常在几百毫秒量级，翻进翻出都重拉一次，返回键会明显发滞。
  final Map<String, List<WebDavEntry>> _cache = {};

  final ScrollController _crumbScroll = ScrollController();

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
    _crumbScroll.dispose();
    _client?.close();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loading = true;
      _error = null;
      _needsSetup = false;
      // 重新配置之后旧目录树可能整棵都变了，缓存与路径一起清掉。
      _path = const [];
      _entries = const [];
      _remoteEntries = const [];
      _cache.clear();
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
      if (!mounted) return;
      setState(() => _localNames = localNames);
      await _openDirectory(const [], force: true);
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

  /// 进入 [path] 指向的目录（空列表 = baseUrl 本身）。
  ///
  /// 命中缓存就直接切换，不发请求；[force] 为真时绕过缓存（刷新用）。
  Future<void> _openDirectory(List<String> path, {bool force = false}) async {
    final client = _client;
    if (client == null) return;

    final key = path.join('/');
    if (!force) {
      final cached = _cache[key];
      if (cached != null) {
        _apply(path, cached);
        return;
      }
    }

    final previous = _path;
    setState(() {
      _loading = true;
      _error = null;
      // 清空列表而不是继续显示上一级：加载慢的时候留着旧列表，用户会以为
      // 已经进到新目录了，看到的是别处的歌。
      _entries = const [];
      _remoteEntries = const [];
    });

    try {
      final entries = await client.list(path: key);
      if (!mounted) return;
      _cache[key] = entries;
      _apply(path, entries);
    } on WebDavException catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      if (path.isEmpty) {
        // 根目录打不开等于配置错了，给整页错误态（含"检查设置"入口）。
        setState(() => _error = e);
        return;
      }
      // 进子目录失败时留在原地：把整页切成错误态会连已经加载好的上一级一起
      // 丢掉，用户还得退回去重来一遍。上一级一定在缓存里——刚从那进来。
      final fallback = _cache[previous.join('/')];
      if (fallback != null) _apply(previous, fallback);
      _toast('打不开「${path.last}」：${e.message}');
    }
  }

  void _apply(List<String> path, List<WebDavEntry> entries) {
    setState(() {
      _path = path;
      _remoteEntries = entries;
      _entries = entries
          .where((entry) => entry.isCollection || entry.isKpkg)
          .toList();
      _loading = false;
      _error = null;
    });
    _scrollCrumbsToEnd();
  }

  /// 只刷当前目录，不回到根：用户翻到第三层点刷新，不该被打回第一层。
  Future<void> _refresh() => _openDirectory(_path, force: true);

  void _goUp() {
    if (_path.isEmpty) return;
    _openDirectory(_path.sublist(0, _path.length - 1));
  }

  /// 面包屑第一级的名字。用户填的是 `/dav/曲库`，显示 `曲库` 比显示 `dav`
  /// 或整个 URL 更贴近他的心理模型；根路径没有段时退回主机名。
  String _rootLabel() {
    final uri = _client?.baseUri;
    if (uri == null) return '根目录';
    final segments =
        uri.pathSegments.where((segment) => segment.isNotEmpty).toList();
    return segments.isEmpty ? uri.host : segments.last;
  }

  void _scrollCrumbsToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_crumbScroll.hasClients) return;
      _crumbScroll.animateTo(
        _crumbScroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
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
    // 只导当前目录：`_entries` 里还混着子目录，不筛掉会拿目录去发 GET。
    final pending =
        _entries.where((entry) => entry.isKpkg && !_isImported(entry)).toList();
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
    final hasKpkg = _entries.any((entry) => entry.isKpkg);
    // 系统返回键在子目录里先退一级，而不是直接离开导入页——
    // 否则翻到第三层按一下返回就回到曲库，等于把导航栈丢了。
    return PopScope(
      canPop: _path.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _goUp();
      },
      child: Scaffold(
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
              onPressed: (_loading || _downloading != null || _client == null)
                  ? null
                  : _refresh,
            ),
          ],
        ),
        floatingActionButton: (!hasKpkg || _loading)
            ? null
            : FloatingActionButton.extended(
                onPressed: _downloading != null ? null : _downloadAll,
                icon: const Icon(Icons.cloud_download_outlined),
                label: const Text('导入本目录'),
              ),
        body: Column(
          children: [
            // 配置还没就绪时不给面包屑：那时没有"根目录"可言，
            // 先渲染一个占位名字再被真名替换，看起来像闪了一下。
            if (_client != null && !_needsSetup) _buildBreadcrumbs(),
            if (_downloading != null) _buildProgress(),
            Expanded(child: _buildBody()),
          ],
        ),
      ),
    );
  }

  /// 面包屑：`曲库 / 流行 / 周杰伦`。每一级都可点回退，末级是当前目录。
  ///
  /// 横向滚动而不是换行：目录名可能很长（`2026年新歌合集`），换行会把
  /// 列表往下推，翻目录时页面高度一直在跳。
  Widget _buildBreadcrumbs() {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final crumbs = <_Crumb>[
      _Crumb(label: _rootLabel(), path: const [], isRoot: true),
      for (var i = 0; i < _path.length; i++)
        _Crumb(label: _path[i], path: _path.sublist(0, i + 1)),
    ];
    // 下载中禁止换目录：进度条只认一个文件名，切走之后它指的那首在别处，
    // 用户会以为下的是眼前这层的东西。
    final canNavigate = _downloading == null && !_loading;

    return Container(
      height: 46,
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        border: Border(
          bottom: BorderSide(color: theme.dividerColor, width: 0.5),
        ),
      ),
      child: SingleChildScrollView(
        controller: _crumbScroll,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          children: [
            for (var i = 0; i < crumbs.length; i++) ...[
              if (i > 0)
                Icon(
                  Icons.chevron_right,
                  size: 16,
                  color: scheme.outline,
                ),
              _crumbButton(
                crumbs[i],
                isCurrent: i == crumbs.length - 1,
                enabled: canNavigate,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _crumbButton(
    _Crumb crumb, {
    required bool isCurrent,
    required bool enabled,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: (isCurrent || !enabled) ? null : () => _openDirectory(crumb.path),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (crumb.isRoot) ...[
              Icon(
                Icons.cloud_outlined,
                size: 14,
                color: isCurrent ? scheme.primary : scheme.outline,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              crumb.label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                color: isCurrent ? scheme.onSurface : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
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

    // 非 kpkg 文件（封面、说明、压缩包）不占列表行，但要说清有几项被藏了：
    // 全都不显示会让"我的歌怎么不见了"无从查起。
    final hidden = _remoteEntries.length - _entries.length;

    return ListView.separated(
      padding: const EdgeInsets.only(bottom: 88),
      itemCount: _entries.length + (hidden > 0 ? 1 : 0),
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, index) {
        if (index >= _entries.length) return _hiddenFooter(hidden);
        final entry = _entries[index];
        return entry.isCollection ? _dirTile(entry) : _fileTile(entry);
      },
    );
  }

  Widget _dirTile(WebDavEntry entry) {
    return ListTile(
      leading: Icon(
        Icons.folder_outlined,
        color: Theme.of(context).colorScheme.primary,
      ),
      title: Text(entry.name),
      trailing: const Icon(Icons.chevron_right, size: 18),
      onTap: _downloading == null
          ? () => _openDirectory([..._path, entry.name])
          : null,
    );
  }

  Widget _fileTile(WebDavEntry entry) {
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
  }

  Widget _hiddenFooter(int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
      child: Text(
        '另有 $count 个非 .kpkg 文件未列出',
        style: Theme.of(context)
            .textTheme
            .bodySmall
            ?.copyWith(color: Theme.of(context).hintColor),
      ),
    );
  }

  /// 空态。必须能回答"到底是目录空，还是文件不对"——否则用户只能猜。
  ///
  /// 子目录现在会出现在列表里，所以"只有子目录"不再是空态：用户直接点进去
  /// 就行，不用再改设置里的地址。
  Widget _emptyState() {
    final remote = _remoteEntries;
    final inSubdir = _path.isNotEmpty;

    if (remote.isEmpty) {
      return _MessageState(
        icon: Icons.folder_off_outlined,
        title: inSubdir ? '「${_path.last}」是空的' : '远端目录是空的',
        message: '服务器在该地址下返回了 0 个条目。\n'
            '坚果云要填到具体目录，形如 '
            'https://dav.jianguoyun.com/dav/曲库。',
        actionLabel: '刷新',
        onAction: _refresh,
        secondaryLabel: inSubdir ? '上一级' : '检查设置',
        onSecondary: inSubdir ? _goUp : _openSettings,
      );
    }

    final files = remote.where((entry) => !entry.isCollection).toList();
    // 后缀被改过（.kpkg.zip、.kpkg.part、以及"xxx.kpkg (1)"这类）最难自查，
    // 单独点名。
    final suspicious =
        files.map((entry) => entry.name).where(_looksLikeKpkg).toList();

    final lines = <String>[
      '这个目录下有 ${remote.length} 个文件，但没有可导入的 .kpkg。',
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
      onAction: _refresh,
      secondaryLabel: inSubdir ? '上一级' : '检查设置',
      onSecondary: inSubdir ? _goUp : _openSettings,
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

/// 面包屑的一级。[path] 是点它之后要去的目录，`const []` 表示根。
class _Crumb {
  const _Crumb({required this.label, required this.path, this.isRoot = false});

  final String label;
  final List<String> path;
  final bool isRoot;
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
