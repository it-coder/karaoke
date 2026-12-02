# AGENTS.md — karaoke 项目

> 本文件是 `karaoke` 项目的权威入口，记录项目定位、已确认需求、技术方案与 AI Coding 开发约定。
> 任何 AI Coding 会话在开始编码前**必须完整阅读本文件**，并在结束时遵守第 4 节的记录义务。
> 文档语言：简体中文。

## 0. AI Coding 必读顺序

1. 本文件（`AGENTS.md`）
2. `docs/README.md`（文档索引与记录分级）
3. `docs/process/CHANGELOG.md` 最近 20 条（了解当前状态）
4. 与本次任务相关的 `docs/design/*.md`、`docs/design/decisions/*.md`
5. 与本任务相关的源码

阅读完再动手。不要跳过记录义务，不要凭空假设接口。

---

## 1. 项目定位

**一句话**：基于 `karaoke-gen` 产物构建的家庭 K 歌软件，TV 端与手机端功能一致，同时支持两端。

**最终目标**：一套完整的家庭 K 歌应用——制作完成的歌曲能在应用内被找到、被唱、被打分，成绩与数据可沉淀；TV 与手机功能对等，共享同一份曲库。

- **上游项目**：`/Volumes/san/workspace/todo/kalaok/karaoke-gen`（只读参考，**不是本仓库的子模块，禁止修改其源码**）。
- **核心洞察**：`karaoke-gen` 的成品视频（4K MP4/MKV）字幕由 libass 烧录进画面，不能作为交互式 K 歌源。真正可用的是同一次运行产出的中间产物，需离线打包为轻量的 `song.kpkg`。成品视频仅用于分享/回放。
- **双端关系**：TV 与手机功能集合完全一致，**各自独立使用、共享同一份曲库**。两端之间不做实时协同。
- **项目边界**：本项目只做消费端（播放、演唱、评分、曲库管理）。内容生产仍由 `karaoke-gen` 完成。

### 1.1 里程碑（决定"先做哪一块"）

| 里程碑 | 内容 | 状态 |
|---|---|---|
| **M1 歌曲入库与演唱闭环** | karaoke-gen 产物 → `song.kpkg` → 应用内导入 → 曲库 → 播放 / 词轴 / 采集 / 评分 | 进行中，清单见 `docs/product/milestone-1.md` |
| M2 TV 端功能对等 | 蓝牙麦实测、大屏 UI、遥控器焦点导航 | 未启动 |
| M3 内容与数据层 | 家庭云曲库、扫码点歌、成绩沉淀与排行、练唱报告 | 未启动 |

M1 对应 3.4 一期中的**前置子集**，当前所有开发工作以 M1 闭环为准；M1 完成前不启动 M2/M3 相关工作。
具体到哪些功能已做、哪些没做、哪些是 P0，以 `docs/product/milestone-1.md` 为唯一清单，开工前先看该表。

## 2. 需求（已确认，范围锁定）

> 里程碑一的逐项完成状态、P0 阻塞项与验收标准见 `docs/product/milestone-1.md`。
> 本节定义"要什么"，该文档定义"做到哪一步了"。

### 2.1 双端共有功能

- 曲库浏览与搜索
- 伴奏播放与变速
- 逐字歌词高亮（由词级时间轴驱动）
- 麦克风采集
- 低延迟耳返（目标 < 30ms）
- 音准评分与录音

### 2.2 端差异（仅硬件差异，不是功能差异）

| 端 | 采集 | 耳返 | 显示 |
|---|---|---|---|
| 手机 | 内置麦克风 | 原生低延迟通路（AAudio / AVAudioEngine） | 逐字歌词、分数 |
| TV | 蓝牙麦克风 | 麦克风自带 3.5mm 监听口，本地零延迟闭环；人声不经电视音频输出 | 大屏逐字歌词、分数 |

- TV 端伴奏从电视扬声器输出，与人声监听存在时间差，必须提供 **audio offset 手动校准**。
- TV 端遥控器 D-pad 焦点导航由 UI 层自行处理。

### 2.3 明确不做（范围外，禁止擅自实现）

- 房间同步 / 跨端实时协同
- 手机作为 TV 的无线麦克风
- 直接拿烧录成品视频做 K 歌源
- 多麦合唱、对战、云端实时排名

> 若确需调整本清单，必须先走需求变更流程（见 4.3 L3），更新 `docs/product/` 后再实现。

## 3. 技术方案

### 3.1 技术栈（已定）

- **UI**：Flutter，一套 UI 覆盖手机与 Android TV。
- **核心引擎**：Rust，通过 `flutter_rust_bridge` v2 暴露给 Dart（ADR-002 已 accepted）；唯一入口是 `core/src/api.rs`，生成物入库且禁止手改，改动后必须在项目根执行 `flutter_rust_bridge_codegen generate`（配置 `flutter_rust_bridge.yaml`）。
- **frb 会话参数必须是借用**：opaque 会话一律写 `&KpkgSession`，禁止写 `Arc<KpkgSession>`。后者生成 Auto_Owned 编码，每次调用都会消费掉 Dart 侧句柄，第二次调用即抛 `DroppableDisposedException`。详见 `docs/design/api.md` 的「约定」。
- **低延迟音频**：不走 Flutter/Dart 层，由平台原生插件直调 Android AAudio / iOS AVAudioEngine；Rust 核心负责音频 DSP。
- **数据交换**：Dart 与 Rust 之间只传必要的控制指令与结构化数据，不传 PCM 流。

### 3.2 数据链路

```
karaoke-gen 产物 → 打包器（packager/）→ song.kpkg → WebDAV → 端侧缓存 → 播放 / 高亮 / 评分
```

> 打包与投递都已定案：打包器见 `packager/README.md`（ADR-008），投递走应用内配置的 WebDAV（ADR-007）。

`song.kpkg` 内容约定（详细格式见 `docs/design/kpkg-format.md`，尚未建立时以本节为准）：

- 伴奏音频：`Instrumental FLAC`
- 词级时间轴：来自 `corrections.json` 与 `(Karaoke).lrc` 的 `start/end`
- 歌词文本、封面、元数据
- 参考音高 `pitch.json`：现有产物缺失，需从 `Vocals` stem 离线用 CREPE/pYIN 抽取
- 评分参考数据 `score.json`（ADR-011）：逐帧音高（MIDI×100）与能量（dBFS）、逐行/逐词发声锚点。
  **这些量只有离线从分离人声才算得出来**，端侧补不回来，所以评分算法（ADR-006）定案前就要落进包
- 原唱（导唱）轨 `vocal.m4a`（ADR-010）：`(Original)` 成品混音转 AAC 192k，端侧双实例切轨
- 词轴时间基准（ADR-012）：打包期用 `lead_vocals` 的发声段起点反推偏移并自动平移，
  平移量记在 `manifest.lyrics_offset_ms`。**上游转录与 stem 分离必须用同一条音频**——
  用 `(Padded)` 版会引入 3 秒片头，打包器只兜底、不能替代

### 3.3 Rust 核心职责边界

负责：

- `kpkg` 解析与校验
- 词轴时间线与逐字高亮计算
- 评分算法（用户音高 YIN/自相关 vs 参考音高，词级时间窗对齐）
- 音频 DSP、缓存管理

不负责：UI 渲染、平台音频驱动、遥控器焦点导航。

### 3.4 分期

- **一期｜手机单机闭环**：采集、低延迟耳返、逐字联动、音准评分、录音；同时抽象出 `KaraokeCore`。
- **二期｜TV 端功能对等**：蓝牙麦接入、本地监听耳返、大屏逐字与评分；两端独立共享曲库。
- **三期｜内容与数据层**：家庭云端曲库、扫码点歌、分数沉淀与排行、练唱报告。

### 3.5 已知风险

1. **电视蓝牙麦输入**：多数 Android TV 只支持 A2DP source（连耳机/音箱），不支持蓝牙麦克风作为音频输入（HFP/HSP sink 或 BLE Audio）。**二期启动前必须实测目标电视型号，否则方案不成立**。优先选支持 aptX LL / LC3 的麦克风与电视。
2. **版权**：现有音源多来自 YouTube/RED/OPS（flacfetch）。自用无碍，商用必须换成自有或已授权曲库。

### 3.6 构建与工具链

本机工具链位置（脚本默认值，可用环境变量覆盖）：

| 组件 | 路径 / 版本 |
|---|---|
| Flutter | `/Users/lih/.sdk/flutter`（3.50.1 / Dart 3.14.0） |
| Android SDK | `/Users/lih/.sdk/android-sdk`（platform 36、build-tools 36.0.0、NDK 28.2.13676358） |
| JDK | `/Users/lih/Library/Java/JavaVirtualMachines/liberica-17.0.16`（17） |
| Rust | 1.95，Android target `aarch64-linux-android` |
| Python（打包器） | 系统 `python3`（3.13），依赖装在 `packager/.deps`（`--target` 方式，见 `packager/README.md`） |
| ffmpeg / ffprobe | 打包器解码人声 stem 与读取时长，需在 PATH |

构建入口，**不要手工拼命令**：

```bash
./scripts/build_android.sh     # Rust 交叉编译 → mobile/android/app/src/main/jniLibs/arm64-v8a/
./scripts/build_apk.sh release # APK → dist/karaoke-<版本>-arm64-v8a-release.apk
```

打包器（PC 侧离线工具，不属于 App）：

```bash
python3 -m pip install --target packager/.deps numpy pytest   # 首次
./packager/run.sh probe <产物目录>      # 只探测输入
./packager/run.sh build <产物目录>      # 打包 + 自检 → dist/<song_id>.kpkg
./packager/run.sh verify <xx.kpkg>      # 只校验
cd core && cargo run --example inspect_kpkg -- ../dist/xx.kpkg  # 端侧解析器复核
```

改动打包器的时间轴或音高逻辑后，**必须重跑 `pytest` 与 `inspect_kpkg`**：
打包器自检通过不代表端侧行为没变（语义漂移不会报错）。

两条硬约束（违反任一构建立即失败或产物不可用）：

1. **APK 必须在 APFS 卷上构建**。本仓库位于 exFAT（`/Volumes/san`），macOS 会生成 `._*` AppleDouble 文件，
   AGP 资源合并与 CMake 会误当输入而抛出 `IllegalArgumentException`。`build_apk.sh` 已自动 rsync 到
   `/tmp/karaoke_apfs_build` 再构建。
2. **必须加 `-Pdisable-abi-filtering=true`**。Flutter Gradle 插件会清空并按全量 ABI 写回 `abiFilters`，
   而一期只有 arm64 有 `libkaraoke_core.so`；该参数让 `build.gradle.kts` 里的 `abiFilters = arm64-v8a` 生效。

---

## 4. AI Coding 开发约定（强制）

### 4.1 编码规则

- 代码改动范围不得超出第 2.3 节的明确边界。
- 不得修改 `karaoke-gen` 上游源码；需要上游配合时，写入会话记录的"遗留问题"。
- 新增接口、数据模型或状态定义前，先查 `docs/design/`，避免重复或冲突定义。
- 每次改动必须附带可验证手段（测试、构建命令或手动验证步骤），并在会话记录中写明结果。
- 不写"以后再补"的裸 TODO；确需遗留必须登记到会话记录的"遗留问题"小节。

### 4.2 文档目录与用途

```
docs/
├── README.md                     # 文档索引、记录分级约定
├── product/                      # 需求与定位文档；需求变更时更新
├── design/                       # 架构、数据模型、接口设计
│   └── decisions/                # 架构决策记录 ADR（ADR-NNN-*.md）
└── process/
    ├── CHANGELOG.md              # 全项目变更记录（按时间倒序追加）
    ├── sessions/                 # 每次 AI Coding 会话的过程记录
    │   └── YYYY-MM-DD-<slug>.md
    └── verification/             # 真机验证、测试方案与结果
        └── <topic>.md
```

### 4.3 必须输出的记录（按改动规模分级）

**L0 — 微小改动**（typo、格式、单文件小修）
- 只在 `docs/process/CHANGELOG.md` 追加一行。

**L1 — 常规功能 / bugfix**（默认档位）
- 写一份会话记录到 `docs/process/sessions/YYYY-MM-DD-<slug>.md`；
- 在 `docs/process/CHANGELOG.md` 追加条目。

**L2 — 架构 / 接口 / 数据模型变更**
- 完成 L1；
- 新增一份 ADR 到 `docs/design/decisions/ADR-NNN-<slug>.md`；
- 同步更新 `docs/design/` 下对应设计文档（如 `kpkg-format.md`、`api.md`、`architecture.md`）。

**L3 — 需求 / 范围变更**
- 完成 L2；
- 更新 `docs/product/` 下对应文档，并同步修订本文件第 2 节。

> **没有写记录 = 任务未完成**。记录与代码必须在同一次交付中完成。

### 4.4 会话记录模板

文件：`docs/process/sessions/YYYY-MM-DD-<slug>.md`

```markdown
# YYYY-MM-DD · <任务标题>

- 级别：L0 / L1 / L2 / L3
- 关联变更：<CHANGELOG 条目或 ADR 编号>

## 背景
## 目标
## 方案
## 实现
- <文件路径>：<改动摘要>

## 关键决策
## 验证
- 命令 / 步骤：
- 结果：

## 遗留问题
```

### 4.5 CHANGELOG 条目格式

追加到 `docs/process/CHANGELOG.md` 的 `## [Unreleased]` 段顶部：

```markdown
### YYYY-MM-DD · Added / Changed / Fixed / Removed
- <摘要>（影响：<模块>；关联：<会话记录文件名或 ADR 编号>）
```

### 4.6 ADR 格式

文件：`docs/design/decisions/ADR-NNN-<slug>.md`

```markdown
# ADR-NNN · <标题>

- 日期：YYYY-MM-DD
- 状态：proposed / accepted / superseded

## 背景
## 决策
## 备选方案
## 后果
```

### 4.7 提交前自检

- [ ] 已按改动规模完成对应级别的记录
- [ ] `CHANGELOG.md` 已追加
- [ ] 接口 / 数据模型变化已同步设计文档
- [ ] 需求边界变化已同步 `docs/product/` 与 `AGENTS.md` 第 2 节
- [ ] 改动未触及第 2.3 节明确不做的事项
- [ ] 验证步骤与结果已写入会话记录
