# ADR-002 · Dart 与 Rust 核心的桥接方式

- 日期：2026-11-30
- 状态：accepted
- 优先级：一期阻塞
- 项目阶段：一期

## 背景

Flutter UI 需要调用 Rust 核心（kpkg 解析、词轴计算、评分）。`AGENTS.md` 已确定 Flutter + Rust 的大方向，但具体桥接机制、线程模型和数据传递边界尚未定。本 ADR 明确这些边界。

## 待讨论点

1. **桥接方案**：`flutter_rust_bridge` 自动生成 vs 手写 `dart:ffi` + C ABI vs UniFFI（后者主要面向 Kotlin/Swift，对 Dart 支持有限）？
2. **线程模型**：解析大包和评分计算不能阻塞 UI 线程。是 Rust 侧 async + Dart 侧 await，还是 Dart 侧 `compute`/Isolate 调用同步 Rust 函数？
3. **数据传递**：传文件路径 + 结构化 JSON 字符串，还是传生成的 FFI 结构体？是否允许传字节数组（封面、词轴）？
4. **禁止项确认**：`AGENTS.md` 已约定 PCM 流不跨桥。评分所需的用户音高特征由谁提取、在哪个线程提取？
5. **错误映射**：Rust `Result<T, E>` 如何映射为 Dart 异常？错误码是否需要稳定枚举？
6. **版本耦合**：Rust crate 与生成的 Dart 绑定版本强耦合，CI 如何保证一致（生成物是否入库、是否校验哈希）？

## 初步倾向

采用 `flutter_rust_bridge`，暴露 async API，参数只传路径与结构化数据，不传 PCM、不传大字节数组；Rust 侧使用 `tokio` 或线程池执行耗时任务；错误映射为带稳定 code 的 Dart 异常。生成物入库并在 CI 校验一致性。

## 备选方案

- 手写 `dart:ffi`：可控性最高，但每个接口都要维护 C ABI 与两侧类型映射，长期成本高。
- 全同步调用 + Dart Isolate：实现简单，但 Isolate 间传递大对象仍有拷贝开销。

## 后果

桥接方式决定核心引擎的接口风格。一旦大量接口生成，切换成本很高，建议一期先把接口收敛到少数几个粗粒度入口（如 `openKpkg`、`getTimeline`、`scorePhrase`），避免细粒度频繁跨桥。

## 决策（2026-11-30）

用户确认采用 **flutter_rust_bridge v2**，替代一期临时实现的 `dart:ffi` + C ABI 直连。具体约定：

1. **接口位置**：Rust 侧只暴露 `core/src/api.rs` 中的粗粒度函数；内部模块（`kpkg` / `timeline` / `score` / `model`）不直接暴露给 Dart。
2. **线程模型**：解析、打开、评分等耗时操作使用 `async fn`（由 frb 放入 tokio 线程池）；`render` 为纯内存计算，使用同步函数，便于 16ms tick 低开销调用。
3. **数据边界**：使用 frb 生成的类型化结构体（`KpkgInfo` / `RenderState` / `LyricLine` / `PhraseScore` / `UserPitchSample`），不再把整个 payload 塞进 JSON 字符串。**PCM 流不跨桥**，一期仍由平台插件给出音高采样序列。
4. **错误映射**：Rust 侧返回 `Result<T, KaraokeError>`，错误枚举包含稳定 code（`InvalidHandle` / `Kpkg` / `Io` / `Config`）；Dart 侧由 `lib/core/bridge.dart` 统一包装为 `KaraokeBridgeException`。
5. **生成物管理**：`mobile/lib/core/bridge_generated.dart`、`mobile/lib/core/frb_generated.dart`、`core/src/frb_generated.rs` 等生成物**入库**；修改 `core/src/api.rs` 后必须重新运行 codegen，禁止手改生成物。CI 校验生成物一致性。
6. **不删除的状态**：C ABI（`core/src/ffi.rs`）暂予保留作为对照与调试入口，但不再被 Flutter 调用；后续确认稳定后可单独清理（L1 改动）。

## 实施结果（2026-11-30）

- 工具链：Flutter 3.50.1 / Dart 3.14.0（`/Volumes/san/workspace/sdk/flutter/flutter/bin`）；codegen 由 `cargo install flutter_rust_bridge_codegen --locked` 安装。
- 配置文件：`karaoke/flutter_rust_bridge.yaml`（项目根，`rust_root: core`，`dart_root: mobile`）。
- 生成命令：项目根执行 `flutter_rust_bridge_codegen generate`。
- 上层调用方（`SongRepository` / `SingPage`）无需改动，仅替换 `lib/core/bridge.dart` 内部实现。
