# 2026-12-01 · Android 工具链迁移与首个可安装 APK 构建

## 背景

一期手机端源码已完成（Rust 核心 + Flutter UI + frb 桥接），但从未产出过可安装的 Android 包。
此前多次尝试失败，根因被逐个定位：

1. Android SDK 内的 NDK 安装不完整（缺 `toolchains/llvm/prebuilt/*/sysroot`），C 头文件与系统库都找不到；
2. Android CLI 把 `platforms/android-35` 解压成了嵌套目录（`android-35/android-35`），AGP 找不到 `android.jar`；
3. 工程与 SDK 都在 exFAT 卷上，macOS 生成的 `._*` AppleDouble 文件被 Gradle / CMake 当成真实输入，
   触发 `InstrumentationAnalysisTransform` 的 `IllegalArgumentException`。

本次用户把 Flutter 与 Android SDK 迁移到 APFS 卷的 `/Users/lih/.sdk`，集中解决了 1、2 与"SDK 侧 `._*`"问题。

## 目标

- 工具链路径全部切到 `/Users/lih/.sdk`；
- 产出可安装的 arm64 APK（debug + release）；
- 把构建流程固化为脚本，避免下次重踩同样的坑。

## 方案

| 环节 | 做法 |
|---|---|
| 路径 | `android/local.properties`、`core/.cargo/config.toml`、`scripts/build_android.sh`、iOS 的 `Generated.xcconfig` / `flutter_export_environment.sh` 全部改为新路径 |
| 交叉编译 API | 由 `android35` 降为 `android24`，与 `minSdk` 对齐，避免链接到高于最低支持版本的系统符号 |
| APK 构建位置 | rsync 到 `/tmp/karaoke_apfs_build`（APFS）构建，产物拷回 `dist/` |
| ABI 收敛 | `build.gradle.kts` 声明 `abiFilters = arm64-v8a`，并加 `-Pdisable-abi-filtering=true` 让声明生效 |

## 实现

- `scripts/build_android.sh`：新增 `API_LEVEL=24`、SDK 默认路径、`CC/CXX/AR/LINKER` 显式导出。
- `scripts/build_apk.sh`（新增）：参数化 `release|debug`，自动准备环境、同步 APFS、构建、取回产物到 `dist/`。
- `mobile/android/app/src/main/AndroidManifest.xml`：已有 `RECORD_AUDIO` 权限（前一轮加入，本次确认生效）。
- `mobile/android/app/build.gradle.kts`：新增 `ndk.abiFilters` 与说明注释。
- `mobile/ios/Flutter/{Generated.xcconfig,flutter_export_environment.sh}`：更新 `FLUTTER_ROOT`。

## 关键决策

1. **API level 用 24 而非 NDK 最高的 35**：链接 API 35 的系统库会把最低运行要求隐性抬高到 35，
   与 `minSdk = 24` 矛盾。取 24 才是安全的。
2. **ABI 只保留 arm64-v8a**：其它 ABI 没有 `libkaraoke_core.so`，装上去会在 `KaraokeCore.init()`
   dlopen 阶段崩溃。宁可构建面收窄，也不要"能装上但一开就崩"。
3. **在 APFS 临时目录构建而非挪仓库**：挪动仓库属于超出任务范围的破坏性操作；
   `/tmp` 构建 + 产物回拷即可规避，`dist/` 是唯一对外交付点。

## 验证

| 项目 | 结果 |
|---|---|
| `cargo test` | 11 项通过 |
| `scripts/build_android.sh` | 产出 `libkaraoke_core.so`，ELF aarch64，1.6MB，NEEDED 仅 libc/libm/libdl |
| `scripts/build_apk.sh debug` | 成功，77MB，含 `lib/arm64-v8a/libkaraoke_core.so` |
| `scripts/build_apk.sh release` | 成功，16.9MB；`aapt2 badging` 显示 `native-code: arm64-v8a`、`launchable-activity: com.karaoke.karaoke_mobile.MainActivity`、权限含 `RECORD_AUDIO` |
| 真机运行 | **未验证**，本机无连接设备/模拟器 |

产物：`dist/karaoke-0.1.0-arm64-v8a-release.apk`
SHA-256：`f54dc9e790fefbef5d357cc4aeab0d4a4379a8ab73f1617a4e7a9a11a8ed1d95`

## 遗留问题

- 未做真机安装与运行验证（含 `KaraokeCore.init()` 是否成功加载 `.so`）；
- 其它 ABI（armeabi-v7a / x86_64）未做交叉编译，模拟器因此不可用；
- iOS 侧仍未构建，`AppDelegate` 插件注册未接；
- 低延迟耳返、YIN 音高提取、变速不变调三项按 ADR-005/006 待实现。

## 影响文档

- `AGENTS.md`：新增 3.6「构建与工具链」小节（含两条硬约束）。
- `mobile/README.md`：重写验证状态、构建章节与已知限制。
- `docs/process/CHANGELOG.md`：追加本条。
- `docs/process/sessions/README.md`：登记本文件。
