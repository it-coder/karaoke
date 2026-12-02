# 2026-11-30 · 一期手机端主体功能实现

- 级别：L2
- 关联变更：CHANGELOG `2026-11-30 · Added`
- 关联设计：`docs/design/kpkg-format.md`、`docs/design/api.md`

## 背景

用户要求先不考虑其他 ADR，直接实现手机端主体功能。本机无 Flutter SDK（只有 Rust 1.95），因此需要分层落地：Rust 核心真实实现并编译测试，Flutter 侧写完整源码但无法本地编译验证。

## 目标

实现一期手机端闭环：曲库浏览 → 打开 kpkg → 伴奏提取与播放 → 逐字歌词高亮 → 结束演唱评分。

## 方案

- Rust 核心：kpkg 解析、词轴时间线、评分算法、C ABI 桥接，全部带单元测试。
- 桥接：ADR-002 尚未拍板 flutter_rust_bridge，先用 C ABI + `dart:ffi` 直连，上层接口保持稳定，后续可替换。
- 数据格式：按 ADR-001/003/004 的初步倾向实现（ZIP + manifest.json、行嵌套词 + 毫秒、逐音符 MIDI）。
- 平台音频：写 Kotlin/Swift 插件骨架打通播放与采集链路，低延迟耳返与音高提取留待 ADR-005/006。

## 实现

**Rust 核心（`core/`）**
- `Cargo.toml`：新建 crate，`rlib/cdylib/staticlib` 三种输出。
- `src/model.rs`：Manifest、LyricTimeline、PitchData、UserPitchSample、PhraseScore 等模型。
- `src/kpkg.rs`：ZIP 读取、伴奏提取、缺 pitch 容错；5 个测试（含合成 kpkg）。
- `src/timeline.rs`：当前行/词查询、逐字高亮进度、渲染状态；3 个测试。
- `src/score.rs`：词级时间窗评分（音准 70% + 节奏 30%，±2 半音容差，参考缺失降级）；4 个测试。
- `src/ffi.rs`：C ABI（open/close/info/render/score/extract/free）+ 1 个 FFI 测试。
- 验证：`cargo test` 10 项全部通过。

**Flutter 端（`mobile/`）**
- `pubspec.yaml`、`lib/main.dart`
- `lib/core/bridge.dart`：FFI 桥接封装，错误 JSON 转异常
- `lib/core/models.dart`：Dart 侧数据模型
- `lib/data/song_repository.dart`：SongRepository 抽象 + 本地 kpkg 扫描实现
- `lib/services/audio_service.dart`：MethodChannel 音频接口
- `lib/features/library/library_page.dart`：曲库列表页
- `lib/features/sing/sing_page.dart`：演唱页，串联播放/采集/评分
- `lib/features/sing/lyrics_view.dart`：CustomPaint 逐字扫光高亮
- `lib/features/sing/score_panel.dart`：分数展示
- `android/.../KaraokeAudioPlugin.kt`、`ios/Runner/KaraokeAudioPlugin.swift`：平台骨架
- `mobile/README.md`：构建与集成说明

**设计文档**
- `docs/design/kpkg-format.md`、`docs/design/api.md`：记录当前实现契约。

## 关键决策

- 未在 Flutter SDK 缺失的情况下假装可编译；明确标注 Dart 代码待验证。
- 桥接采用 C ABI 临时方案，不擅自把 ADR-002 改为 accepted。
- ADR-001 至 ADR-008 仍保持 proposed，代码按其「初步倾向」推进，待正式拍板后同步调整。

## 验证

- 命令：`cd core && cargo test`
- 结果：`test result: ok. 10 passed; 0 failed`
- Flutter 端：未编译验证（本机无 Flutter SDK）。

## 遗留问题

1. 安装 Flutter SDK 后需要 `flutter pub get` 并修复可能的编译问题。
2. Kotlin/Swift 插件的 `setSpeed` 为空实现，低延迟耳返与 YIN 音高提取未实现（ADR-005/006）。
3. 平台插件尚未注册到 MainActivity / AppDelegate，需在 Flutter 工程生成后接入。
4. 暂无 `song.kpkg` 真实样本，需打包器（ADR-008）产出后用真机验证。
