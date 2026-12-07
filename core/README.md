# core — Rust 核心引擎

家庭 K 歌应用的算法与数据层。负责 `.kpkg` 解析与校验、词级时间轴渲染状态计算、评分算法和评分参考数据模型；**不负责** UI 渲染、平台音频驱动、遥控器焦点导航。

crate 名 `karaoke-core`，库名 `karaoke_core`，产出 `rlib` / `cdylib` / `staticlib` 三种形式，分别用于本地测试、Android JNI 加载和 iOS 静态链接。

## 一、本地编译

### 1. 环境要求

- Rust 1.95（edition 2021）
- 依赖由 `Cargo.toml` / `Cargo.lock` 锁定：`flutter_rust_bridge =2.13.0`、`serde`、`serde_json`、`zip`（仅 deflate）
- Android 交叉编译另需：Android NDK `28.2.13676358`、target `aarch64-linux-android`
- iOS 交叉编译另需：target `aarch64-apple-ios`

### 2. 宿主机构建与测试

```bash
cd core
cargo build                 # 开发构建
cargo build --release       # 发布构建
cargo test                  # 单元测试（25 项）
```

### 3. Android 动态库（推荐走项目根脚本）

```bash
# 在 karaoke/ 根目录执行
./scripts/build_android.sh
# 产物：mobile/android/app/src/main/jniLibs/arm64-v8a/libkaraoke_core.so
```

脚本会设置 NDK 工具链、`CC/CXX/AR` 与链接器，并处理本机 NDK 缺 sysroot 时 `dart-sys` 找不到 `assert.h` 的问题（用 `scripts/android-sysroot-shim/include` 兜底）。

手动等价命令：

```bash
rustup target add aarch64-linux-android
cd core && cargo build --release --target aarch64-linux-android
cp target/aarch64-linux-android/release/libkaraoke_core.so \
  ../mobile/android/app/src/main/jniLibs/arm64-v8a/
```

### 4. iOS 静态库

```bash
rustup target add aarch64-apple-ios
cd core && cargo build --release --target aarch64-apple-ios
# 将 libkaraoke_core.a 加入 Runner target 的 Link Binary With Libraries
```

### 5. Flutter 桥接代码生成

`src/api.rs` 是 Dart 可见的唯一入口，也是唯一允许手改的对外 API 文件。改完后**必须**在项目根重新生成，禁止手改生成物：

```bash
cd karaoke
export PATH=/Users/lih/.sdk/flutter/bin:$PATH
flutter_rust_bridge_codegen generate
```

配置见 `../flutter_rust_bridge.yaml`：`rust_root: core`、`dart_output: mobile/lib/core`、`c_output: mobile/ios/Runner/bridge_generated.h`、`dart_entrypoint_class_name: KaraokeCore`。

> 改过 `core/` 但忘了重跑 `build_android.sh`，App 会卡在启动页并报 `Content hash on Dart side (...) is different from Rust side (...)`——frb 的 hash sanity check，不是播放器问题。

## 二、使用手册

### 1. 模块结构

| 文件 | 职责 |
|---|---|
| `src/api.rs` | frb 对外 API，Dart 唯一可见入口；镜像类型 + 稳定错误码 `KaraokeError` |
| `src/kpkg.rs` | `.kpkg`（ZIP 容器）解析、结构校验、伴奏 / 原唱轨提取 |
| `src/timeline.rs` | 词轴渲染状态 `render_state`（16ms 热路径）、行索引二分查找 |
| `src/score.rs` | 逐行评分：用户音高 vs 参考音高，行时间窗对齐；无参考音高时降级为节奏评分 |
| `src/model.rs` | 内部数据模型（Manifest / LyricTimeline / PitchData / ScoreData 等） |
| `src/ffi.rs` | 旧 C ABI，保留作对照，Flutter 已不调用 |
| `src/frb_generated.rs` | 生成物，勿手改 |

### 2. 对外 API（`src/api.rs`）

| 函数 | 同步性 | 说明 |
|---|---|---|
| `open_kpkg(path) -> KpkgSession` | async | 打开并解析包，返回 opaque 会话（Dart 侧无需手动释放句柄） |
| `get_info(&KpkgSession) -> KpkgInfo` | async | 读取快照：manifest、词轴、可选音高 / 评分参考、伴奏字节数 |
| `render(&KpkgSession, position_ms) -> RenderState` | **sync** | 计算当前播放位置的逐字渲染状态，供 16ms ticker 调用 |
| `score(&KpkgSession, samples) -> Vec<PhraseScore>` | async | 逐行评分，输入用户音高采样序列 |
| `extract_accompaniment(&KpkgSession, out_path)` | async | 提取伴奏到目标路径供原生播放器读取 |
| `extract_vocal(&KpkgSession, out_path)` | async | 提取原唱轨；无原唱轨时返回错误，调用方应先看 `manifest.files.vocal` |
| `extract_cover(&KpkgSession, out_path)` | async | 提取封面；封面是可选项，缺失时返回错误，调用方按「无封面」处理即可 |

**关键约定**：opaque 会话必须用借用 `&KpkgSession`，不能写 `Arc<KpkgSession>`。后者会被 frb 生成为 `Auto_Owned` 编码，每次调用都消费掉 Dart 侧句柄，第二次调用即抛 `DroppableDisposedException`。返回类型同理必须是 `KpkgSession` 而非 `Arc<KpkgSession>`。只传路径与结构化类型，不传 JSON 字符串、不传 PCM 流。

错误码 `KaraokeError` 有 `InvalidHandle` / `Kpkg(String)` / `Io(String)` / `Config(String)` 四类，Dart 侧由 `bridge.dart` 统一包装为 `KaraokeBridgeException`。

### 3. 开发期工具：`inspect_kpkg`

用端侧真实解析器打开一个 kpkg，打印 manifest / 词轴 / 音高 / 评分参考摘要，跑一次 `render_state`，并做结构校验（行词时间单调、不跨行、不重叠）。

```bash
cd core
cargo run --quiet --example inspect_kpkg -- ../dist/demo-001.kpkg
```

输出示例要点：`schema`、`song_id`、时长、伴奏字节、原唱轨、词轴行数/词数、参考音符数、评分帧数、`render@<ms>` 命中情况，末行 `结论 : 通过（端侧解析无异常）`。

> **每次改动打包器的时间轴或音高逻辑后必须重跑**：打包器自检通过不代表端侧行为没变，语义漂移不会报错。

### 4. 微基准：`bench_hot`

```bash
cd core
cargo run --release --example bench_hot -- ../dist/tuichu-004-autalign.kpkg
```

关注三类数字：`open`（打开包）、`render`（演唱期每 16ms 一次的热路径）、`score`（收尾一次）。实测整首 11464 帧 `render_state` 合计约 0.8ms（约 70ns/帧），`active_line_index` 二分后约 4.5ns/次。

### 5. 验收基线

- `cargo test`：25 项通过
- 端侧 `inspect_kpkg` 对真实产物（`夏婉安 - 退出`）通过，`render@500ms` 命中倒数行
- Android 侧 `libkaraoke_core.so` 仅提供 `arm64-v8a`，其余 ABI 已在 Gradle 中排除

详细设计见 `../docs/design/api.md`、`../docs/design/kpkg-format.md` 与 ADR-002 / 003 / 006 / 011 / 012。
