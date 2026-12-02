import 'package:shared_preferences/shared_preferences.dart';

/// WebDAV 连接配置（ADR-007 决策 1、7）。
///
/// 凭证以**明文**存放在平台偏好设置中（Android SharedPreferences /
/// iOS UserDefaults），不是安全存储。设置页必须显式告知用户。
class WebDavSettings {
  /// 远端目录地址，例如 `http://192.168.1.10:5005/karaoke`。
  final String baseUrl;
  final String username;
  final String password;

  const WebDavSettings({
    this.baseUrl = '',
    this.username = '',
    this.password = '',
  });

  static const WebDavSettings empty = WebDavSettings();

  bool get isConfigured => baseUrl.trim().isNotEmpty;

  bool get hasCredentials => username.trim().isNotEmpty || password.isNotEmpty;

  WebDavSettings copyWith({
    String? baseUrl,
    String? username,
    String? password,
  }) {
    return WebDavSettings(
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      password: password ?? this.password,
    );
  }

  /// 归一化用户输入：补协议、去尾斜杠、去掉误粘的片段。
  ///
  /// 家庭 NAS 大多没有 TLS，也常常只给 IP 和端口，所以缺协议时补 `http://`
  /// 而不是报错——但设置页会针对 http 给出告警。
  static String normalizeBaseUrl(String raw) {
    var value = raw.trim();
    if (value.isEmpty) return '';
    if (!value.contains('://')) {
      value = 'http://$value';
    }
    final uri = Uri.tryParse(value);
    if (uri == null) return value;
    var path = uri.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return uri.replace(path: path).toString();
  }

  /// 返回用户可读的错误说明；`null` 表示可用。
  static String? validate(String raw) {
    final normalized = normalizeBaseUrl(raw);
    if (normalized.isEmpty) return '请填写服务器地址';
    final uri = Uri.tryParse(normalized);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return '地址格式不正确，示例：http://192.168.1.10:5005/karaoke';
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return '只支持 http 或 https';
    }
    return null;
  }

  static bool isInsecure(String raw) =>
      normalizeBaseUrl(raw).startsWith('http://');
}

/// 配置持久化。键名带前缀，避免与其他模块的偏好项冲突。
class WebDavSettingsStore {
  const WebDavSettingsStore();

  static const _keyBaseUrl = 'webdav.base_url';
  static const _keyUsername = 'webdav.username';
  static const _keyPassword = 'webdav.password';

  Future<WebDavSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    return WebDavSettings(
      baseUrl: prefs.getString(_keyBaseUrl) ?? '',
      username: prefs.getString(_keyUsername) ?? '',
      password: prefs.getString(_keyPassword) ?? '',
    );
  }

  Future<void> save(WebDavSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    final baseUrl = WebDavSettings.normalizeBaseUrl(settings.baseUrl);
    if (baseUrl.isEmpty) {
      await prefs.remove(_keyBaseUrl);
    } else {
      await prefs.setString(_keyBaseUrl, baseUrl);
    }
    if (settings.username.isEmpty) {
      await prefs.remove(_keyUsername);
    } else {
      await prefs.setString(_keyUsername, settings.username);
    }
    if (settings.password.isEmpty) {
      await prefs.remove(_keyPassword);
    } else {
      await prefs.setString(_keyPassword, settings.password);
    }
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyBaseUrl);
    await prefs.remove(_keyUsername);
    await prefs.remove(_keyPassword);
  }
}
