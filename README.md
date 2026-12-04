# karaoke — 家庭 K 歌应用（消费端）

基于 `karaoke-gen` 产物构建的家庭 K 歌软件：手机与 Android TV 功能对等，各自独立使用、共享同一份曲库。本项目**只做消费端**（播放、演唱、评分、曲库管理），内容生产由上游 `karaoke-gen` 完成。

> 上游项目：`../karaoke-gen`（只读参考，不是本仓库子模块，禁止修改其源码）。
> 项目定位、需求边界与技术决策的权威文档是 [`AGENTS.md`](AGENTS.md)，本文只做工程导航与快速上手。

## 1. 子工程一览

| 目录 | 技术栈 | 作用 | 独立 README |
|---|---|---|---|
| [`core/`](core/README.md) | Rust（flutter_rust_bridge v2） | 核心引擎：kpkg 解析、词轴渲染状态、评分算法、音频 DSP | ✅ |
| [`mobile/`](mobile/README.md) | Flutter / Dart + Kotlin / Swift | 手机端 App：曲库、WebDAV 导入、演唱、评分、录音与作品 | ✅ |
| [`packager/`](packager/README.md) | Python 3.10+ / numpy | PC 侧离线打包器：karaoke-gen 产物 → `song.kpkg` | ✅ |
| [`scripts/`](scripts/README.md) | Bash / Python | 构建 APK、交叉编译、性能探针、联调 WebDAV 服务等 | ✅ |
| [`docs/`](docs/README.md) | Markdown | 需求、设计、ADR、会话与验证记录 | ✅ |
| `dist/` | 二进制产物 | APK 与 `.kpkg` 歌曲包（被 `.gitignore` 忽略，见 [说明](dist/README.md)） | ✅ |

生成物 `core/src/frb_generated.rs`、`mobile/lib/core/api.dart`、`api.freezed.dart`、`frb_generated*.dart`、`mobile/ios/Runner/bridge_generated.h` **入库但禁止手改**，改动 Rust API 后必须重新生成。

## 2. 数据链路

```
karaoke-gen 产物目录
      │  packager/（PC 离线打包）
      ▼
  song.kpkg ──WebDAV──▶ 端侧缓存 ──▶ core/ 解析 ──▶ 播放 / 逐字高亮 / 评分
      │
      └── dist/*.apk（scripts/ 构建）──▶ 安装到手机 / TV
```

`kpkg` 格式契约见 [`docs/design/kpkg-format.md`](docs/design/kpkg-format.md)，设计决策见 [`docs/design/decisions/`](docs/design/decisions/README.md)。

## 3. 本地构建（完整顺序）

所有命令在 `karaoke/` 根目录执行。**不要手工拼 `flutter build apk`**，必须走脚本（原因见第 5 节）。

```bash
# 0) 一次性依赖
rustup target add aarch64-linux-android
python3 -m pip install --target packager/.deps numpy pytest
export PATH=/Users/lih/.sdk/flutter/bin:$PATH

# 1) Rust 核心交叉编译 → mobile/android/app/src/main/jniLibs/arm64-v8a/
./scripts/build_android.sh

# 2) 构建 APK → dist/karaoke-0.1.0-arm64-v8a-release.apk
./scripts/build_apk.sh release

# 3) PC 侧：把上游产物打成 kpkg
./packager/run.sh probe /path/to/jobs/<job_id>   # 先看探测到了什么
./packager/run.sh build /path/to/jobs/<job_id>   # 产出 dist/<song_id>.kpkg

# 4) 端侧解析器交叉验证（改过打包器必做）
cd core && cargo run --quiet --example inspect_kpkg -- ../dist/<song_id>.kpkg
```

改动 `core/src/api.rs` 后，先在项目根执行 `flutter_rust_bridge_codegen generate`，再回到第 1 步。

## 4. 工具链（脚本默认值，可用环境变量覆盖）

| 组件 | 默认路径 / 版本 |
|---|---|
| Flutter | `/Users/lih/.sdk/flutter`（3.50.1 / Dart 3.14.0） |
| Android SDK | `/Users/lih/.sdk/android-sdk`（platform 36、build-tools 36.0.0、NDK 28.2.13676358） |
| JDK | `/Users/lih/Library/Java/JavaVirtualMachines/liberica-17.0.16`（17） |
| Rust | 1.95，Android target `aarch64-linux-android` |
| Python | 系统 `python3`；打包器依赖装在 `packager/.deps`（`--target` 方式） |
| ffmpeg / ffprobe | 需在 `PATH`，打包器用它解码人声 stem、读取时长 |

## 5. 两条硬约束

1. **APK 必须在 APFS 卷上构建**。仓库位于 exFAT（`/Volumes/san`），macOS 会生成 `._*` AppleDouble 文件，AGP 资源合并与 CMake 会误当输入而失败。`build_apk.sh` 已自动 rsync 到 `/tmp/karaoke_apfs_build` 再构建。
2. **必须带 `-Pdisable-abi-filtering=true`**。Flutter Gradle 插件会清空并按全量 ABI 写回 `abiFilters`，而一期只有 arm64 有 `libkaraoke_core.so`。脚本已内置该参数。

改过 `core/` 忘了重跑 `build_android.sh`，应用会卡在 Flutter 启动页并报 `Content hash on Dart side (...) is different from Rust side (...)`——这是 frb 的 sanity check，不是播放器问题。

## 6. 使用方式（用户视角）

1. 安装 `dist/karaoke-*-release.apk`；
2. 曲库页右上角 → **WebDAV 设置**：填地址、账号、密码 → **测试连接**；
3. 返回曲库 → 右上角导入图标 → 选择远端 `.kpkg` → 单首或全部导入；
4. 点歌进入演唱页：伴奏播放、逐字歌词高亮、开始演唱、结束评分；
5. 结果页可试听「现场版 / 混音版」，点「保存作品」把音频与成绩留到「我的作品」。

详见 [`mobile/README.md` 的使用手册](mobile/README.md#二使用手册)。

## 7. 里程碑与范围

| 里程碑 | 内容 | 状态 |
|---|---|---|
| M1 | 歌曲入库与演唱闭环 | 进行中，唯一清单见 [`docs/product/milestone-1.md`](docs/product/milestone-1.md) |
| M2 | TV 端功能对等（蓝牙麦、大屏 UI、遥控器导航） | 未启动 |
| M3 | 内容与数据层（家庭云曲库、扫码点歌、成绩排行） | 未启动 |

明确不做：房间同步 / 跨端实时协同、手机当 TV 无线麦、拿烧录成品视频做 K 歌源、多麦合唱与云端实时排名。

## 8. 开发约定

任何 AI Coding 会话开始编码前必须完整阅读 [`AGENTS.md`](AGENTS.md)，并按改动规模（L0/L1/L2/L3）在 `docs/process/` 留下记录——**没有写记录 = 任务未完成**。

已知风险：电视蓝牙麦输入能力需在 M2 启动前实测目标机型；曲库音源多为上游抓取，自用无碍、商用必须换成自有或已授权曲库。
