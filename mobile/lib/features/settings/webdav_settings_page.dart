import 'package:flutter/material.dart';

import 'package:karaoke_mobile/data/webdav_client.dart';
import 'package:karaoke_mobile/data/webdav_settings.dart';

/// WebDAV 配置页（ADR-007 决策 1、7）。
///
/// 两个必须显式表达的东西：凭证**不是安全存储**、http 为**明文传输**。
/// 不做静默忽略，也不做"看起来很安全"的伪装。
class WebDavSettingsPage extends StatefulWidget {
  const WebDavSettingsPage({
    super.key,
    this.store = const WebDavSettingsStore(),
  });

  final WebDavSettingsStore store;

  @override
  State<WebDavSettingsPage> createState() => _WebDavSettingsPageState();
}

class _WebDavSettingsPageState extends State<WebDavSettingsPage> {
  final TextEditingController _baseUrl = TextEditingController();
  final TextEditingController _username = TextEditingController();
  final TextEditingController _password = TextEditingController();

  bool _loading = true;
  bool _testing = false;
  bool _obscurePassword = true;
  String? _formError;
  String? _testSuccess;
  WebDavException? _testFailure;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final settings = await widget.store.load();
    if (!mounted) return;
    setState(() {
      _baseUrl.text = settings.baseUrl;
      _username.text = settings.username;
      _password.text = settings.password;
      _loading = false;
    });
  }

  WebDavSettings get _current => WebDavSettings(
        baseUrl: WebDavSettings.normalizeBaseUrl(_baseUrl.text),
        username: _username.text.trim(),
        password: _password.text,
      );

  Future<void> _test() async {
    final error = WebDavSettings.validate(_baseUrl.text);
    if (error != null) {
      setState(() => _formError = error);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _formError = null;
      _testing = true;
      _testSuccess = null;
      _testFailure = null;
    });

    final client = WebDavClient(settings: _current);
    try {
      final info = await client.testConnection();
      if (!mounted) return;
      setState(() => _testSuccess = info.summary);
    } on WebDavException catch (e) {
      if (!mounted) return;
      setState(() => _testFailure = e);
    } finally {
      client.close();
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    final error = WebDavSettings.validate(_baseUrl.text);
    if (error != null) {
      setState(() => _formError = error);
      return;
    }
    await widget.store.save(_current);
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('WebDAV 设置'),
        actions: [
          TextButton(
            onPressed: _loading ? null : _save,
            child: const Text('保存'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
              children: [
                _buildPrivacyNotice(context),
                const SizedBox(height: 16),
                TextField(
                  controller: _baseUrl,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'http://192.168.1.10:5005/karaoke',
                    helperText: '填到存放 .kpkg 的目录，不需要协议时默认 http',
                    errorText: _formError,
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.cloud_outlined),
                  ),
                  onChanged: (_) {
                    if (_formError != null) setState(() => _formError = null);
                    setState(() {});
                  },
                ),
                if (WebDavSettings.isInsecure(_baseUrl.text)) ...[
                  const SizedBox(height: 8),
                  _InlineWarning(
                    text: '当前使用 http，账号密码与流量在局域网内是明文。'
                        '家庭内网可接受，跨网络请改用 https。',
                  ),
                ],
                const SizedBox(height: 16),
                TextField(
                  controller: _username,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '用户名',
                    helperText: '没有鉴权可留空',
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.person_outline),
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _password,
                  obscureText: _obscurePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: '密码',
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.key_outlined),
                    suffixIcon: IconButton(
                      icon: Icon(_obscurePassword
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined),
                      onPressed: () =>
                          setState(() => _obscurePassword = !_obscurePassword),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                FilledButton.tonalIcon(
                  onPressed: _testing ? null : _test,
                  icon: _testing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.wifi_tethering),
                  label: Text(_testing ? '正在连接…' : '测试连接'),
                ),
                if (_testSuccess != null) ...[
                  const SizedBox(height: 16),
                  _ResultCard(
                    success: true,
                    title: '连接成功',
                    message: _testSuccess!,
                  ),
                ],
                if (_testFailure != null) ...[
                  const SizedBox(height: 16),
                  _ResultCard(
                    success: false,
                    title: _testFailure!.message,
                    message: _testFailure!.hint ?? '检查地址与账号密码后重试',
                    detail: _testFailure!.detail,
                  ),
                ],
                const SizedBox(height: 28),
                Text(
                  '群晖：套件中心启用 WebDAV Server，地址形如 '
                  'http://NAS地址:5005/共享文件夹名\n'
                  '坚果云：https://dav.jianguoyun.com/dav，密码需使用应用密码',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
    );
  }

  Widget _buildPrivacyNotice(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.error.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, color: scheme.error, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '账号密码以明文保存在应用偏好设置里，不是安全存储。'
              '共享设备请勿保存，后续版本会迁移到系统钥匙串 / Keystore。',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}

class _InlineWarning extends StatelessWidget {
  const _InlineWarning({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline, size: 16, color: scheme.tertiary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            text,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: scheme.tertiary),
          ),
        ),
      ],
    );
  }
}

class _ResultCard extends StatelessWidget {
  const _ResultCard({
    required this.success,
    required this.title,
    required this.message,
    this.detail,
  });

  final bool success;
  final String title;
  final String message;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = success ? scheme.primary : scheme.error;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(success ? Icons.check_circle_outline : Icons.error_outline,
                  color: color, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(color: color, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(message, style: Theme.of(context).textTheme.bodySmall),
          if (detail != null && detail!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              detail!,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: Theme.of(context).hintColor),
            ),
          ],
        ],
      ),
    );
  }
}
