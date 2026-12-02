# Rust 核心对外接口（flutter_rust_bridge v2）

- 关联：ADR-002（accepted，2026-11-30）
- Rust 唯一入口：`core/src/api.rs`
- Dart 门面：`mobile/lib/core/bridge.dart`（上层只依赖此文件）
- 生成物：`core/src/frb_generated.rs`、`mobile/lib/core/{api.dart,api.freezed.dart,frb_generated.dart,frb_generated.io.dart,frb_generated.web.dart}`、`mobile/ios/Runner/bridge_generated.h`（**禁止手改**）
- 生成命令：项目根执行 `flutter_rust_bridge_codegen generate`，配置见 `flutter_rust_bridge.yaml`

## 约定

- 只暴露 `crate::api` 模块；`kpkg` / `timeline` / `score` / `model` 为内部模块，通过 api.rs 中的镜像结构体转换后暴露。
- 参数只传路径与结构化类型；**不传 JSON 字符串、不传 PCM 流**。用户音高以 `Vec<UserPitchSample>` 传入。
- `PlatformInt64` 在 native 是 `int`、web 是 `BigInt`；Dart 侧统一用 `PlatformInt64Util.from()` 写入、`.toInt()` 读出。
- Rust `Result<T, KaraokeError>` 映射为 Dart `KaraokeError`（frb 生成），由 `bridge.dart` 统一包装为 `KaraokeBridgeException`。
- 耗时操作为 async；`render` 为同步，供 16ms tick 调用。
- **会话参数必须写 `&KpkgSession`（借用），不能写 `Arc<KpkgSession>`（所有权）**。
  frb 对 opaque 类型的所有权参数生成 *Auto_Owned* 编码，每调用一次就消费掉 Dart 侧
  句柄，第二次调用抛 `DroppableDisposedException: Try to use RustArc<dynamic> after it
  has been disposed`。`open_kpkg` 按值返回 `KpkgSession`，与借用参数是同一个 Dart 类型；
  若返回 `Arc<KpkgSession>` 会生成另一个包装类型 `ArcKpkgSession`，两者不可互相赋值。

## 函数

### `Future<KpkgSession> openKpkg({required String path})`

打开并解析 kpkg，返回 opaque 会话（Rust 侧 `#[frb(opaque)] struct KpkgSession`）。
失败抛出 `KaraokeError.kpkg / .io`。

### `Future<KpkgInfo> getInfo({required KpkgSession session})`

返回 manifest、词轴、可选参考音高、可选评分参考数据、伴奏/原唱轨字节数与源文件路径。

`manifest.files.vocal != null` 表示包内含原唱轨，端侧据此显示原唱/伴唱开关；
`vocalBytes` 为 `null` 表示没有。

`score != null` 表示包内含评分参考数据（ADR-011）：`pitch`（逐帧 MIDI×100，0=未发声）、
`energy`（逐帧整数 dBFS）、`phrases`（逐行/逐词的 `voicedRatio`、`onsetMs`、`voicedMs`）。
**当前只解析、不参与 `score()`**——评分算法（ADR-006）定案后从这里取参考，
不要再用 `pitch.notes` 反推音分或发声段。取帧换算：

```dart
final index = (timeMs - score.frameOffsetMs) ~/ score.frameMs; // frameOffsetMs 通常为 32
```

`score == null`（老包）时端侧行为与引入该字段之前一致：`score()` 仍按音符 + 行时间窗。

### `RenderState render({required KpkgSession session, required PlatformInt64 positionMs})`

同步返回当前歌词渲染状态：

```dart
(lineIndex: 0, wordIndex: 1, wordProgress: 0.5,
 lineText: '歌词文本', currentWord: '词')
```

### `Future<List<PhraseScore>> score({required KpkgSession session, required List<UserPitchSample> samples})`

逐行评分。`pitchScore == null` 表示参考音高缺失或窗口无采样，已降级为节奏评分。

### `Future<void> extractAccompaniment({required KpkgSession session, required String outPath})`

将包内伴奏提取到目标路径，供原生播放器读取。

### `Future<void> extractVocal({required KpkgSession session, required String outPath})`

将包内原唱（导唱）轨提取到目标路径。原唱轨是**带伴奏的成品混音**，与伴奏等长，
端侧切「原唱」时整轨替换播放（ADR-010）。

包内没有原唱轨时返回 `KaraokeError.kpkg`；调用方应先用 `manifest.files.vocal`
判断，不要靠捕获这个错误来探测能力。

## 错误码

| Rust variant | Dart 异常 | 含义 |
|---|---|---|
| `InvalidHandle` | `KaraokeError.invalidHandle` | 会话不可用（Dart 门面层拦截） |
| `Kpkg(String)` | `KaraokeError.kpkg` | 包解析、条目缺失 |
| `Io(String)` | `KaraokeError.io` | 文件读写 |
| `Config(String)` | `KaraokeError.config` | 配置错误（预留） |

## bridge.dart 对上层保持的接口

为隔离生成物，上层仍使用旧门面接口；`open` / `score` / `extractAccompaniment`
因 frb 改为 `Future`，上层调用处已加 `await`。`close` 只清理 Dart 侧引用，
Rust 侧 opaque 对象由 frb 的生命周期管理，无需手动释放。

| 方法 | 签名 | 说明 |
|---|---|---|
| `open` | `Future<int>` | 返回兼容旧版的整型 handle，并缓存 info / lines |
| `close` | `void` | 清理 Dart 侧缓存 |
| `info` | `Map<String, dynamic>` | 缓存快照，形状与旧版一致 |
| `lines` | `List<LyricLine>` | 缓存词轴，供 UI 一次性渲染 |
| `render` | `RenderState` | 同步转调 frb `render` |
| `extractAccompaniment` | `Future<bool>` | 成功 true，失败抛异常 |
| `extractVocal` | `Future<bool>` | 无原唱轨时返回 false（不抛异常），提取失败抛异常 |
| `score` | `Future<List<PhraseScore>>` | 结构化采样进、结构化评分出 |

## 评分规则（当前实现）

- 采样间隔基准：20ms；
- 音准容差：±2 个半音，超出记 0 分；
- 总分：音准 70% + 节奏 30%；参考音高缺失时只算节奏分。

详见 `core/src/score.rs`。

## 旧 C ABI

`core/src/ffi.rs` 的 `karaoke_open` / `karaoke_info` / `karaoke_render` / `karaoke_score` /
`karaoke_extract_accompaniment` / `karaoke_free` 暂予保留作对照与调试入口，
Flutter 已不调用；后续清理属于 L1 改动。
