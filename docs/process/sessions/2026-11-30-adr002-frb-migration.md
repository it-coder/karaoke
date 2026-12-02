# 2026-11-30 · ADR-002 决策与 flutter_rust_bridge 桥接迁移

- 级别：L2
- 关联变更：CHANGELOG `2026-11-30 · Changed`
- 关联设计：`docs/design/decisions/ADR-002-dart-rust-bridge.md`、`docs/design/api.md`

## 背景

用户确认 Flutter SDK 已安装，并拍板 ADR-002 走 `flutter_rust_bridge`。一期手机端起初以 C ABI + `dart:ffi` 临时直连，需要按决策迁移，且不能改动上层调用方的职责边界。

## 目标

1. ADR-002 转 accepted，补写决策与实施结果；
2. Rust 核心以 frb v2 暴露类型化 API，替代 C ABI 作为 Flutter 的调用路径；
3. Dart 侧仅替换 `lib/core/bridge.dart`，上层 `SongRepository` / `SingPage` 保持原有接口；
4. 在现有工具链下完成编译验证。

## 方案

- 工具链：Flutter 3.50.1 / Dart 3.14.0，位于 `/Volumes/san/workspace/sdk/flutter/flutter/bin`（未加入 PATH）；`cargo install flutter_rust_bridge_codegen --locked` 安装 2.13.0。
- 配置：项目根新增 `flutter_rust_bridge.yaml`，`rust_input: crate::api`、`rust_root: core`、`dart_output: mobile/lib/core`、`dart_entrypoint_class_name: KaraokeCore`。
- Rust API：`core/src/api.rs` 作为唯一 Dart 可见入口，用镜像结构体转换内部类型；耗时函数 async，`render` 用 `#[flutter_rust_bridge::frb(sync)]` 保持 16ms tick 同步调用；错误用 `KaraokeError` 枚举。
- 生成物入库并禁止手改；C ABI（`ffi.rs`）保留作对照，Flutter 不再调用。
- Dart 门面：`bridge.dart` 内部改走 frb，对外保留 `open/close/info/lines/render/extractAccompaniment/score`；因 frb 为 async，上层三处调用补 `await`，`render` 仍同步。

## 实现

**Rust 侧**
- `core/Cargo.toml`：新增 `flutter_rust_bridge = "2.13.0"`。
- `core/src/api.rs`：新增 `KpkgSession`（opaque）、`KaraokeError`、10 个镜像结构体、`From` 转换、5 个对外函数、1 个单元测试。
- `core/src/lib.rs`：新增 `pub mod api`，codegen 注入 `mod frb_generated`。
- `core/src/frb_generated.rs`：生成物。
- `core/src/ffi.rs`：保留未改。

**Dart 侧**
- `mobile/pubspec.yaml`：新增 `flutter_rust_bridge ^2.13.0`、`freezed_annotation ^3.0.0`、`build_runner ^2.4.0`、`freezed ^3.0.0`。
- `mobile/lib/core/bridge.dart`：重写为 frb 门面，缓存 info / lines，转换 `PlatformInt64`。
- `mobile/lib/main.dart`：`main()` 改 async，调用 `KaraokeCore.init()`。
- `mobile/lib/data/song_repository.dart`、`mobile/lib/features/sing/sing_page.dart`：三处调用补 `await`。
- 生成物：`api.dart`、`api.freezed.dart`、`frb_generated.dart`、`frb_generated.io.dart`、`frb_generated.web.dart`、`ios/Runner/bridge_generated.h`。

**文档**
- `docs/design/decisions/ADR-002-dart-rust-bridge.md`：状态 accepted，补「决策」「实施结果」。
- `docs/design/decisions/README.md`：ADR-002 标记 accepted 并加入决策摘要。
- `docs/design/api.md`：重写为 frb 接口契约。
- `AGENTS.md` 3.1：明确 codegen 命令与生成物规则。
- `mobile/README.md`：更新目录、验证状态与构建步骤。

## 关键决策

- 上层接口不变，只在 `bridge.dart` 内部换实现；代价是三处调用从同步变 `Future`。
- 用 api.rs 镜像结构体而不是让 frb 直接解析内部模块类型，避免 codegen 报「无法解析外部 crate 类型」。
- `PlatformInt64` 用 `PlatformInt64Util.from()` / `.toInt()` 统一转换，避免 web 端 `BigInt` 与 native `int` 不兼容。
- 没有把 C ABI 删除，避免一次 L2 同时做两件事；后续清理单独走 L1。

## 验证

- `cd core && cargo test`：`test result: ok. 11 passed; 0 failed`（原 10 项 + api.rs 新增 1 项）。
- `flutter analyze`：无 error，仅 5 条 Flutter 3.50 对 `material.dart` 的弃用 info。
- Dart 编译：在临时副本中 `flutter create . --platforms web` 后 `flutter build web --release` 成功（未改动项目源码）。
- 未做 Android/iOS 原生构建：本机缺少 Android SDK 与完整 Xcode。

## 遗留问题

1. Android SDK / Xcode 补齐后需做真机构建，确认动态库加载与 frb 初始化正常。
2. 代码生成要求 freezed/build_runner，Dart 依赖数量增加；后续评估是否可切到 frb 的非 freezed 模式。
3. 旧 C ABI（`ffi.rs`）仍占用维护成本，确认稳定后单独清理。
4. 暂无真实 `song.kpkg` 样本，frb 全链路仍以合成包验证。
