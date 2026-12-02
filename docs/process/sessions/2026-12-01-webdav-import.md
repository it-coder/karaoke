# 2026-12-01 · WebDAV 导入通道（L2）

- 关联：ADR-007（曲库分发，accepted）、`docs/product/milestone-1.md` S2
- 目标：让"歌曲制作完 → 上传到应用 → 演唱"里的**上传**变成产品能力，而不是开发调试技巧

## 背景

上一轮真机验证复现了一个硬事实：release 包 `run-as` 报 `package not debuggable`，
也就是说正式包**一首歌都装不进去**。唯一的通路 `adb push` 只对 debuggable 包有效。
ADR-007 已定走"应用内配置 WebDAV + 整包下载"，本轮把它实现出来。

## 做了什么

### 数据层（三个新文件）

| 文件 | 职责 | 关键点 |
|---|---|---|
| `lib/data/webdav_settings.dart` | 配置模型 + 归一化 + 校验 + 持久化 | 缺协议补 `http://`；去尾斜杠；只允许 http/https |
| `lib/data/webdav_client.dart` | PROPFIND 列目录、GET 流式下载、错误分类 | 不解析 kpkg（那是核心的活） |
| `lib/data/song_import_service.dart` | 下载 → 探测 → 原子落盘 → 去重 | `.part` 临时名；同 `song_id` 覆盖且可回滚 |

### UI（两个新页面 + 曲库入口）

- `features/settings/webdav_settings_page.dart`：地址/账号/密码 + "测试连接"
- `features/library/import_page.dart`：远端列表、单首/全部导入、进度条、失败原因与"去设置"跳转
- `features/library/library_page.dart`：顶部加导入与设置入口，空态给引导按钮

### 平台配置

- `AndroidManifest.xml` 补 `INTERNET` 权限
- `android:usesCleartextTraffic="true"`（家庭 NAS 普遍是 http）

## 六个只有动手才会撞上的坑

1. **release 包没有网络权限**。Flutter 模板把 `INTERNET` 只放在 `debug/` 与 `profile/`
   的 Manifest 里，release 的主 Manifest 没有。不加这一行，导入会永远失败，而且
   **没有任何提示**（不是权限弹窗被拒，是根本没权限可拒）。
2. **`Uri.path` 返回的是百分号编码形式**。中文文件名要走 `pathSegments` 才是解码后的。
   测试里断言 `uri.path == '退出...'` 会失败，真机上则表现为"文件名对不上、去重失效"。
3. **普通网页也可能返回 207 且是合法 XML**。只判断状态码会把 `<html>` 当 multistatus，
   结果是"连接成功、0 个条目"。必须校验根元素是 `multistatus`。
4. **服务器若对响应做 gzip，`content-length` 是压缩后的长度**，进度条会提前到 100% 然后卡住。
   下载时显式 `Accept-Encoding: identity`。
5. **命名空间前缀不统一**。群晖/坚果云/`wsgidav` 分别用 `D:`、`d:`、`lp1:` 或无前缀，
   所以解析按 `localName` 匹配，不能字符串匹配 `<d:href>`。
6. **半截下载会污染曲库**。`LocalSongRepository` 扫的是 `*.kpkg`，所以临时文件必须用
   `.part` 后缀并放在 `.incoming/` 子目录；只有探测通过才原子改名。

## 错误分类（ADR-007 明确要求）

| 情况 | 分类 | 用户看到的 |
|---|---|---|
| 401 | unauthorized | 认证失败，去改账号密码；提示 NAS 可能要用应用专用密码 |
| 403 | forbidden | 没有访问权限 |
| 404 | notFound | 路径不存在，检查目录名与大小写 |
| 405 / 501 | unsupported | 该地址不支持 WebDAV，提示群晖 5005 / 坚果云 dav 地址 |
| 自签证书 | certificate | 证书校验失败，建议改用 http 或配置可信 CA |
| 断网 / DNS | network | 无法连接，检查同网络与端口 |
| 超时 | timeout | 连接超时 |
| 5xx | serverError | 服务器内部错误 |
| 返回 HTML | badResponse | 该地址可能是普通网页 |

设置页的"测试连接"会显示 `DAV` 头与服务器名，便于确认对端到底是什么。

## 验证

### 单测

- `flutter test` **37 项通过**（新增 34 项）
  - `webdav_client_test.dart`：用**真实 `HttpServer`** 起服务，覆盖 multistatus 三种前缀、
    中文名解码、Depth 0/1、Basic 头、401/403/404/405/500/连不上、下载内容与进度单调性、
    HTML 响应拒绝、URL 归一化、连接测试的条目/ kpkg 计数
  - `song_import_service_test.dart`：正常落盘、同 ID 覆盖、探测失败不污染曲库、
    0 字节拒绝、`.part` 清理、`safeFileName` 非法字符与截断
  - `import_page_test.dart`：未配置引导、401 给"检查设置"入口、列 kpkg 并标记已本地、
    探测失败不写曲库

### release 包端到端（模拟器 `medium_phone`，Android 16 / arm64）

模拟器在 NAT 网段（`10.0.2.16`），访问宿主机用 `adb reverse tcp:8099 tcp:8099`，
服务端 `scripts/dev/webdav_server.py` 指向 `dist/`。

| 步骤 | 结果 |
|---|---|
| 安装 release APK | ✅ 18.9 MB，直接装上，非 debug 包 |
| 空曲库点"从 WebDAV 导入" | ✅ 未配置时**直接跳设置页**，不是空白列表 |
| 填地址/账号/密码 | ✅ 归一化为 `http://127.0.0.1:8099` |
| 测试连接 | ✅ `karaoke-dev-webdav/0.1 Python/3.13.12 · 3 首可导入 · 共 5 个条目` |
| 列目录 | ✅ 3 个 kpkg，名称/大小/时间正确 |
| 下载 `tuichu-001` 15.3 MB | ✅ 进度正常，完成后标"已在本地"并换成重下按钮 |
| 退出导入页再进 | ✅ 仍标"已在本地"（`.imported.json` 索引，修复了只在内存里记映射的问题） |
| 重导同一首 | ✅ 提示「已覆盖《退出》· 15.3 MB · 177ms」，本地只有 1 个文件 |
| 返回曲库 | ✅ 立即出现「退出 / 夏婉安 / 3:03」 |
| 进演唱页 | ✅ 真实歌词渲染，播放 22s 后高亮推进到「没想偏偏也轮到了我和你」 |

**这一轮第一次证明：release 包能自己装歌，不需要 adb、不需要电脑。**

## 本轮修掉的四个缺陷（都是端到端才暴露的）

1. **重进导入页后"已在本地"全部消失**。落盘名是 `<song_id>.kpkg`（为了同 ID 覆盖），
   远端名是 `tuichu-001.kpkg`，原实现只比文件名，映射又只存在 `_localNames` 内存里，
   一离开页面就丢，用户会以为没导入过、反复重下十几 MB。
   新增 `kpkg/.imported.json` 记录「远端名 → song_id」，跨会话可识别；
   索引损坏或指向的文件已删除时安全降级（不抛错，最多多下一次）。
2. **"0 个条目"是假信息**。`testConnection` 用 `Depth=0`，只回目录自身，条目数恒为 0，
   用户会以为目录是空的（真实是 5 个文件）。改成 `Depth=1` 并把文案分三档：
   `目录为空` / `N 个条目，但没有 .kpkg`（说明路径填到了上一级）/ `N 首可导入`。
   后者能直接告诉用户"地址对了、歌在"。
3. **播放按钮图标永远不变**。`_controlButton(Icons.play_arrow, '播放/暂停', ...)` 硬编码，
   点播放后仍是三角，用户不知道在不在播。改成 `_isPlaying ? pause : play_arrow`，标签同步切。
4. **点播放后 UI 无反馈**。原 `_togglePlay` 先 `await` 原生 `playAccompaniment` 再 `setState`，
   而 Android 侧 `prepare()` 是主线程同步解码（真机 15.7MB FLAC 约 12 秒）——
   **这 12 秒里按钮和歌词一动不动，看起来就是"点了没反应"**。
   改成先 `setState` 再 `await`，回来再处理失败（置 `_nativeAvailable=false` 走演示模式）。

## 顺手量到的两个新问题（未修，已入 milestone）

- **播放期间 CPU 48%**：`Timer.periodic(16ms)` 里整页 `setState`，`LyricsView` 与 `ScorePanel`
  每帧全量重建。应改 `ValueNotifier` 只重建歌词区，或降到 30fps（S4-17）。
- **倒数行会被计 0 分**：真实产物首行是「3... 2... 1...」，用户不会唱，
  但 `score.rs:145` 对无人声的行直接给 0 分并计入总分（S4-18）。
  打包器已经会丢"作词/作曲"字幕行，但倒数行是有效前奏信息，不能一丢了之——
  需要"装饰行"标记，让端侧跳过而不计分。

## 没做 / 待办

- **真机 WiFi 下的大包下载耗时未测**：模拟器走 `adb reverse` 是 loopback，不代表 WiFi
- iOS 的 ATS 未配（`NSAllowsArbitraryLoads`），iOS 本来也还没构建
- 凭证仍是明文偏好设置，未接 Keystore / Keychain
- 无断点续传、无并发下载、无容量上限与 LRU（ADR-007 决策 5 明确一期不做）
- 删除歌曲仍在 S3-05 里挂着：现在能导入，导错了还是只能重装或 adb
- **重名导入提示未验**：需再导入同一首 `tuichu-001` 走一遍覆盖路径
