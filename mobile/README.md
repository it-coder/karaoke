# karaoke mobile — Flutter 手机端

家庭 K 歌 App 的手机端实现：曲库浏览与导入、伴奏播放、逐字歌词高亮、演唱采集、评分、录音试听与作品沉淀。Rust 核心引擎见 [`../core/`](../core/README.md)，PC 侧打包工具见 [`../packager/`](../packager/README.md)。

## 一、本地编译

### 1. 环境准备

| 组件 | 本机默认路径 / 版本 |
|---|---|
| Flutter | `/Users/lih/.sdk/flutter`（3.50.1 / Dart 3.14.0） |
| Android SDK | `/Users/lih/.sdk/android-sdk`（platform 36、build-tools 36.0.0、NDK 28.2.13676358） |
| JDK | `/Users/lih/Library/Java/JavaVirtualMachines/liberica-17.0.16`（17） |
| Rust | 1.95 + target `aarch64-linux-android`，用于产出 `libkaraoke_core.so` |

```bash
export PATH=/Users/lih/.sdk/flutter/bin:$PATH
flutter pub get
```

### 2. Flutter 侧检查

```bash
flutter analyze                 # 无 error / warning（仅 material.dart 弃用提示）
flutter test                    # 177 项通过
```

Android 原生层单测（纯 JVM，不需要设备）：

```bash
cd android && ./gradlew :app:testDebugUnitTest   # 41 项通过
```

### 3. 打 APK（必须走项目根脚本）

```bash
cd ..                              # 回到 karaoke/
./scripts/build_android.sh         # 1) Rust → jniLibs/arm64-v8a/libkaraoke_core.so
./scripts/build_apk.sh release     # 2) → dist/karaoke-0.1.0-arm64-v8a-release.apk
./scripts/build_apk.sh debug       #    debug 变体
```

> **不要直接 `flutter build apk`**：会踩 exFAT 卷的 AppleDouble 文件导致资源合并失败，以及 ABI 过滤被 Flutter Gradle 插件覆盖（体积从 19.4MB 涨到 52.5MB，运行期 dlopen 失败）。脚本已自动 rsync 到 APFS 临时目录并带 `-Pdisable-abi-filtering=true`。
>
> 改过 `core/` 必须先重跑 `build_android.sh`，否则 App 卡在启动页并报 `Content hash on Dart side (...) is different from Rust side (...)`。

产物默认只含 `arm64-v8a`。iOS 工程目前**未构建**：`AppDelegate.swift` 的插件注册未接，WebDAV 所需 ATS 例外也未配。

### 4. 桥接代码生成（改 `core/src/api.rs` 后必做）

```bash
cd ..                                   # karaoke/ 根目录
flutter_rust_bridge_codegen generate
```

配置见 `../flutter_rust_bridge.yaml`；生成物 `lib/core/api.dart`、`api.freezed.dart`、`frb_generated*.dart` 与 `ios/Runner/bridge_generated.h` 禁止手改。修改后回到第 3 步重新构建。

## 二、使用手册

### 1. 安装与首次导入

1. 安装 `dist/karaoke-0.1.0-arm64-v8a-release.apk`；
2. 曲库页右上角 → **WebDAV 设置**：填地址、账号、密码 → **测试连接**；
   - 成功会显示 `DAV 1,2 · 3 首可导入 · 共 5 个条目` 之类的摘要；
   - `目录为空` = 路径空 / 填到空目录；`N 个条目，但没有 .kpkg` = 地址大概率填到了上一级。
3. 返回曲库 → 右上角导入图标 → 列出远端目录与 `.kpkg`（子目录可点进去）→ 单首导入或「导入本目录」；
4. 导入完成后曲库自动刷新，点歌即进入演唱页。

正式包只能走 WebDAV；`adb push` + `run-as` 只对 debug 包可用。

### 2. 联调 WebDAV 服务

```bash
# 项目根执行，把 dist/ 作为远端目录
python3 scripts/dev/webdav_server.py --dir dist --port 8099 \
  --user karaoke --password karaoke

# 模拟器用 adb reverse，App 里填 http://127.0.0.1:8099/
adb reverse tcp:8099 tcp:8099
```

详见 [`../scripts/README.md`](../scripts/README.md) 与下文「WebDAV 导入」章节（含坚果云限制与目录语义）。

### 3. 曲库页

- 列出本地 `.kpkg`：封面缩略图 / 歌名 / 歌手 / 时长，按歌名排序；顶部显示「共 N 首 · X MB」；
- **搜索**：歌名 + 歌手，空格分词全部命中（「周杰伦 东风」可搜到《东风破》）；
- **删除**：长按任意一首 → 确认（写明释放体积）→ 包、封面副本、缓存、导入映射一起清；
- **坏包**：打不开的包不进列表，顶部横幅提示「N 个包打不开」，点开可看文件名、原因、体积并逐个删除；
- 右上角可进入我的作品、WebDAV 导入、刷新、设置；下拉可刷新。

### 4. 演唱页

1. 选择伴奏 / 原唱：包内有 `vocal.m4a` 时，播放器中可切换原唱（导唱）与伴奏，切轨不重新解码、不同步丢失；
2. 播放伴奏：逐字歌词按词轴高亮——唱过的字保持金色，当前字扫光，未唱字淡显；
3. 开始演唱：麦克风采集，时间戳以歌曲轴为基准，中途起录不与歌词错位；
4. 结束并评分：结果页显示总分与逐行表现。

进度条、逐字扫光与评分面板各自订阅 `ValueNotifier`，播放中不会整页重建。

### 5. 结果页与作品

- **试听**：结果页可切「混音版 / 现场版」。现场版是麦克风原声——外放时会拾到伴奏，戴耳机则是干声；混音版是录音与伴奏离线合成（人声 1.0 / 伴奏 0.7，AAC-LC 96kbps `.m4a`，失败自动降级 WAV）。外放录音的混音版**物理上劣于**现场版（梳状滤波 + 削波），不是 bug。
- **保存作品**：点「保存作品」把音频与成绩一起存到 `documents/works/`。混音就绪时主音轨（`<id>.m4a`）与副音轨（`<id>-live.wav`）都留，回放时再切；混音失败时只存现场版 WAV。混音**进行中**禁止保存。
- **我的作品**：列表显示等级徽章（S/A/B/C/D，≥90/80/70/60）、歌名、歌手、时长、格式、时间与分数；点开回放，左滑删除带确认框。录音在 `cacheDir`，重唱或退出即删；作品在 `documents/`，只有用户主动删才消失。

### 6. 当前体验限制

- 平台层仍写死 `midi=60`，评分不反映真实演唱质量（音高提取待 ADR-006 落地）；
- 演唱入口还是三个独立按钮，播放 / 开始 / 结束评分不联动；
- 未开麦也可能出分（`_simulatedSamples()` 用参考音高伪造采样）；
- 倒数 / 制作信息行会计 0 分；
- 耳返延迟未满足 <30ms 目标；变速通路已通但无 UI 入口；
- 仅支持 arm64-v8a；WebDAV 凭证明文存 `shared_preferences`，导入无断点续传。

## 三、实现与验证记录（原始技术笔记）

## 当前实现范围

| 功能 | 状态 | 位置 |
|---|---|---|
| 曲库扫描（本地 .kpkg） | 已实现 | `lib/data/song_repository.dart` |
| **WebDAV 导入**（配置 / 列目录 / 下载落盘） | 已实现，**release 包端到端验证通过** | `lib/data/webdav_client.dart`、`lib/data/song_import_service.dart`、`lib/features/library/import_page.dart` |
| kpkg 解析 / 伴奏提取 | 已实现（Rust） | `../core/src/kpkg.rs` |
| 词轴逐字高亮 | 已实现（Rust + Flutter）；排版铺满整屏，当前句放大、唱过的一直金色 | `../core/src/timeline.rs`、`lib/features/sing/lyrics_view.dart` |
| 基础评分（节奏 + 音准） | 已实现（Rust） | `../core/src/score.rs` |
| Dart ↔ Rust 桥接 | **flutter_rust_bridge v2（ADR-002 accepted）** | `lib/core/bridge.dart`、`../core/src/api.rs` |
| 伴奏播放 / 麦克风采集 | 平台骨架（功能可通，延迟不达标） | `android/.../KaraokeAudioPlugin.kt`、`ios/Runner/KaraokeAudioPlugin.swift` |
| 低延迟耳返 / 音高提取 | **未实现**，按 ADR-005 / 006 后续落地 | — |

## 验证状态（2026-12-01，真机实测）

设备：荣耀 9X（HLK-AL00），Android 10，arm64-v8a。

| 项 | 结果 |
|---|---|
| 安装启动 | 通过，无 `UnsatisfiedLinkError`，Rust 库正常加载 |
| 曲库扫描 | 列出 `样例曲目（合成伴奏）`，时长 0:20 |
| 演唱页 | 词轴渲染，当前行高亮、上下行淡显 |
| 伴奏播放 | `MediaPlayer` 正常起播，有声音（2026-12-01 已换 media3 ExoPlayer，见下方「播放底座」） |
| 逐字扫光 | 随播放换行，当前字按 `wordProgress` 部分着色 |
| 录音 | `AudioRecord` 启动，系统状态栏显示麦克风占用 |
| 评分 | 输出非零总分，`ScorePanel` 正常刷新 |
| release 包 | 同样通过，非 debug 特例 |

自动化验证：

- `cargo test`：23 项通过；
- `flutter test`：177 项通过（歌词排版 5 + 结果页 13 + 混音与试听 17 + 作品存储 16 +
  曲库仓储 14 + 曲库页 14 + WebDAV 客户端 26 + 导入页 11 + 其余若干）；
- `./gradlew :app:testDebugUnitTest`：41 项通过（WAV 布局 5 + 混音数学 11 + 混音循环 6 +
  WAV 读取 5 + 编码换算 7 + 混音编排 7）；
- `flutter analyze`：无 error / warning（仅 `material.dart` 弃用提示，全项目一致）。

工具链版本：Flutter 3.50.1 / Dart 3.14.0（`/Users/lih/.sdk/flutter`）、
Android SDK（`/Users/lih/.sdk/android-sdk`，platform 36 / build-tools 36.0.0 /
NDK 28.2.13676358）、JDK 17（Liberica 17.0.16）、Rust 1.95。

## 播放底座：media3 双实例

`KaraokeAudioPlugin.kt` 用两个 media3 ExoPlayer 实例（伴奏 / 原唱），`load()` 时一起
`prepare()`（异步）。切轨只做「取当前 `currentPosition` → 暂停旧实例 → 对方 `seekTo` →
播放」，不重新解码；**不用 `setVolume(0)` 静音切换**，两个解码器同时跑会各自累加
AudioTrack 时钟偏差，切回来就不同步。详见 ADR-005「补记」。

进度只有一个来源：

- 原生 `getPosition` 读 ExoPlayer 的 `currentPosition`；
- Dart 侧 `PlaybackClock`（`lib/services/playback_clock.dart`）拿它当锚点，两次采样之间
  用本地单调时钟外推，每 200ms 校正一次（偏差 <80ms 不重置，避免高亮回跳）；
- 16ms ticker 只写 `ValueNotifier`，`LyricsView` / `ScorePanel` 各自监听，
  **不要再整页 `setState`**——那是播放中 48% CPU 的来源。

采集用 `startCapture(songPositionMs)`，时间戳以歌曲轴为基准，中途起录不会和歌词错位。

## 录音与试听（ADR-013）

采集线程把 PCM **直接落盘**成 WAV（44.1kHz / 单声道 / 16bit），不经过编码器：

- 文件按整首时长**预分配**，写偏移 = `44 + (歌曲位置 × 44.1 + 已采帧数) × 2`。
  暂停续播 / 中途起录 / 跳转只是换基准，不会在文件里留接缝。
- 起录点是**真正开唱**那一刻（`beginRecording`），倒数期间设备已热机但不建文件——
  否则开头会录进环境声。
- 暂停时 `setCapturePaused(true)`：设备照读，数据不写文件。
- 收尾按最大已写位置截断并重写头，提前结束不会拖长尾静音。
- 位置在 `cacheDir/recordings/rec_<时间戳>.wav`，**离开页面即删**；重唱前删上一遍。
  落盘失败不影响评分，结果页不显示「回放」并提示。

试听是**第三个** ExoPlayer 实例（`openReview / reviewPlay / reviewPause / reviewSeek /
reviewSnapshot / closeReview`），与伴奏、原唱完全隔离。面板 `review_sheet.dart` 每 100ms
取一次 `reviewSnapshot`，只驱动进度条与按钮。

> 回放是**现场录音**，不是混音成品：外放时麦克风会拾到伴奏，戴耳机则是干声。
> 面板里明确写了这一点，别让用户以为是混音做坏了。

字节布局在 `core/.../WavLayout.kt`，是纯函数，`./gradlew :app:testDebugUnitTest` 覆盖
偏移、头字段与负值夹取——偏移错半秒从听感上几乎发现不了，必须靠单测锁住。

## 离线混音（P1）

收尾后在原生后台把录音与伴奏混成一条成品，结果页的「回放」可切「混音版 / 现场版」。

- **输入**：录音 WAV（44.1k 单声道）+ 伴奏文件（AAC/FLAC 等，包内解出来的那一份）。
- **解码**：`MediaExtractor` → `MediaCodec`，输出可能是 48k 立体声，先降混（各声道取平均，
  不是只取左声道）再线性插值重采样到 44.1k。重采样器**有状态**：块边界要延续相位，
  否则每 1024 帧咔一下。
- **对齐**：以**录音长度**为基准，一次读一块人声、再读等长伴奏。录音本来就是按歌曲
  时间轴稀疏写的，两条时间轴天然同步，不需要时间戳插值。
- **混音**：人声 1.0 / 伴奏 0.7，Float 相加后硬限幅到 16bit（回绕会变成刺耳爆音）。
- **编码**：混完先落临时 WAV，再整体编成 AAC-LC（44.1k 单声道 96kbps）封装 `.m4a`，
  成功后删临时 WAV。**写样本前必须跳过 `BUFFER_FLAG_CODEC_CONFIG`**：华为/麒麟的硬件
  编码器会额外吐一个 2 字节的 AudioSpecificConfig 样本，当成普通帧写进 mdat 会让解码器
  报 `Input buffer exhausted`，还白占 1024 帧时长。模拟器的软件编码器不吐这个样本，
  所以这个问题只在真机暴露。
- **输出**：`cacheDir/recordings/mix_<时间戳>.m4a`，生命周期跟录音一致（重唱、退出页面都删）。

`PcmMixer`（降混 / 重采样 / 相加）、`MixEngine`（分块读写循环）、`WavReader`、`AacFeed`
（时间戳与缓冲换算）都是纯 `java.io` + 数学，不碰 Android API，所以能跑 JVM 单测：
分块与整块结果必须一致、短读要补零、超幅要夹边界、取消要删半成品、编码失败要退回 WAV。
`OfflineMixer` 的伴奏源与编码器做成可注入，编排逻辑也能单测；只剩 `MediaCodec` 要真机。

> **编码失败必须退回 WAV，不能报错**：`MediaCodec` 配错是**静默失败**——文件能生成但
> 时长不对、或开头少几百毫秒。所以编完回读容器时长，与源差超 200ms 就删产物抛异常，
> 上层接住后返回 WAV（`format=wav`），面板照常能听，只提示"本次未压缩"。老设备没有
> AAC 编码器时也是这条路。

真机验证不用驱动 UI：`android/app/src/debug/kotlin/.../EncoderSelfTest.kt` 用
`app_process` 把 APK 当 classpath 直接跑（仅 debug 变体）：

```bash
APK=$(adb shell pm path com.karaoke.karaoke_mobile | tr -d '\r' | sed 's/package://')
adb shell "CLASSPATH=$APK app_process /system/bin com.karaoke.app.EncoderSelfTest /data/local/tmp/selftest.m4a"
```

模拟器（arm64 / Android 16）实测：3s 正弦 264KB → **40KB**（95.9kbps）；4s 端到端
（AAC 伴奏解码 + 相加 + 编码）1.5s 完成；220Hz 伴奏 / 660Hz 人声的成品带通能量差
**3.1dB**，与 `20·log10(0.7)` 一致，说明增益与两轨混音都生效。

真机（荣耀 9X / 麒麟 810 / Android 10）：3s → 2995ms（误差 5ms）、4s 端到端 2.2s 完成、
能量差 3.2dB。**自检里带 `minSample` 断言**（小于 100B 直接失败），因为"某个设备特有的
小样本"JVM 单测和模拟器都看不到。设备上跑完记得把产物拉回主机过一遍
`ffmpeg -v warning -i x.m4a -f null -`：能播不等于没有静默错误。

> 已知偏差：AAC 编码器 priming 让成品开头多 **46ms 静音**（ffmpeg 独立测得 46.5ms），
> 末尾再约 19ms 末块对齐。只听录音不可闻；将来做视频作品要按 edit list 抵消。

## 我的作品

演唱结束后点「保存作品」，把音频与成绩一起留下来。与录音的区别是**生命周期**：
录音在 `cacheDir`，重唱或退出就删；作品在 `documents/works/`，只有用户自己删才消失。

```
documents/works/
├── index.json                    # 索引（数组，每条一首作品）
├── 1796294835849.m4a             # 主音轨：混音成品（首选）
├── 1796294835849-live.wav        # 副音轨：现场原声（与主音轨同一条记录）
└── 1796294900123.wav             # 混音失败时只有这一条
```

- **一条作品两条音轨**：混音就绪时保存两条——主音轨是成品（`<id>.m4a`），副音轨是现场
  原声（`<id>-live.wav`）。索引里仍然只有一条记录，回放时在面板里切换。**保存时不问用户
  选哪个**：那一刻他刚看完分数，最没判断力；两条都留，决策推迟到他自己听得出来的时候。
- **副音轨必须换名**：同扩展名时若都用 `<id>.<ext>`，第二次复制会覆盖第一次，最后只剩
  一条却写着两条。
- **副音轨一律降级**：源文件不存在或复制失败时只存主音轨；`loadAll()` 发现副音轨文件丢了
  就返回 `withoutAlt()` 的副本。留着「可切换」的假象、点开才发现打不开，比少一条更糟。
- **索引只存文件名**，不存绝对路径：应用私有目录的绝对路径会在重装/升级后变化，
  存绝对路径会让所有作品同时失效。取用时由 `WorkRepository.resolvedAudioPath()` 拼。
- **原子写**：`index.json.tmp` → rename。直接覆写时进程被杀会丢掉整张列表。
  写操作还串行化（`_serialized`），连点两下保存不会互相覆盖。
- **保存是复制**：源文件在 cache 里归演唱页管，挪走会让它的清理逻辑与试听指向空路径。
  原声也必须现在复制——离开页面 cache 就清了，副音轨再也补不回来。
- **混音生成中禁止保存**：此时只有现场版 WAV（5.3MB/分钟），而用户期待的是成品。
  混音**失败**时才允许存现场版，作品页标明格式。
- **删除先改索引再删文件**：反过来一旦写索引失败会留下"索引有、文件没有"的死条目。
- **坏数据降级**：索引损坏 → 复制 `.bad` 留档当空列表；单条缺字段 → 跳过；
  音频不存在 → 不列出；`grade` 缺失 → 按分数补算。打不开列表比丢一条更糟。

> **外放录音的混音版会劣于现场版**，这是物理限制不是 bug：麦克风已经录到伴奏，再叠加
> 干净伴奏会形成梳状滤波（5–30ms 声学延迟），固定增益相加还会削波。两条音轨并存至少
> 让用户能选到好的那条。详见 `ADR-014` 第 11 条。

评级 `gradeFor()` 给 S/A/B/C/D（≥90/80/70/60），阈值必须与 `ResultSummary.commentFor`
的分档一致，否则会出现「90 分评 S 但文案说唱得不错」。

> **测试注意**：`testWidgets` 跑在 FakeAsync 里，`dart:io` 的完成回调**不会**被推进，
> 读真实磁盘的页面会永远停在 loading（`pumpAndSettle` 直接超时）。所以 `WorksPage`
> 留了 `loader` 注入口，磁盘语义（原子写、坏索引、删除顺序）交给
> `work_repository_test` 用真实文件覆盖。

## 歌词排版

`lyrics_view.dart` 把「算位置」和「画」分开了：`layoutLyricSlots()` 是纯函数（`@visibleForTesting`），
painter 只按 slot 画。改排版先改这个函数，`widget_test.dart` 里 5 项算例守住
「≥10 行、索引连续、首尾不越界、全部落在可视区」。

- 当前句顶在 `height * 0.33`，向上向下按 `slot(d)` 铺到边界，**行数不写死**；
  字号档位 `d=0: 34 / d=1: 24 / d≥2: 20`，行高 `58 / 43 / 37`。
- 语义：唱过 = 金色（0.90→0.55）、当前 = 亮白 + 已唱字金色 + 扫光、未唱 = 白（0.42→0.13）。
- `lineIndex` 在行间气口会变 `null`，所以锚点由 `StatefulWidget` 记住最近命中的行；
  `runId` 变化（重唱）时回收到 0。
- `CustomPaint` 默认不裁剪，外面必须套 `ClipRect`，否则靠边的行会画到进度条上。

## 绘制性能

扫光是 60fps 的活，所以 `lyrics_view.dart` 的结构是按「每帧只碰一行」设计的，
改动时别退回「一个画布画全屏」：

1. **只订阅不重建**。`LyricsView` 收的是 `ValueListenable<RenderState>`，不是
   一份快照。扫光推进只触发 painter 重绘（`CustomPainter(repaint: ...)`），
   widget 树不动；只有换句（锚点变）才 `setState` 一次。
   之前传快照 + `RenderState` 没实现 `==`，`shouldRepaint` 每帧恒真。
2. **两层画布**。静态层画除当前句外的所有行，`shouldRepaint` 比 `layoutLyricSlots`
   的结果；当前层**收缩到一行高**（`Positioned(top: slot.top - 20, height: 58 + 40)`）
   再套 `RepaintBoundary`。收缩这一步不能省：铺满整块区域时虽然只画一行字，
   但每帧仍要重新光栅化整块离屏 surface，实测 raster 反而从 2.4ms 涨到 4.6ms。
3. **按行算边缘渐隐**（`edgeFadeFor`），替换掉整屏 `ShaderMask` 的那次全屏
   `saveLayer`。只有真落在渐隐带里的两三行才走局部 `saveLayer`。
4. **文本排版缓存键用行索引**（`_TextCache`），不是「文本+字号+颜色」拼的字符串——
   后者每帧给每个字拼一次 key，纯 CPU 浪费。换歌、改窗口宽度时整体失效。

实测（模拟器 1080×2400，release，同曲目同 30 秒）：

| 指标 | 优化前 | 优化后 |
| --- | --- | --- |
| build p50 | 0.56 ms | **0.22 ms** |
| build p95 | 1.03 ms | **0.61 ms** |
| raster p50 | 2.39 ms | 2.40 ms |
| raster p95（窗口均值） | 7.26 ms | **4.61 ms** |
| span p95（窗口均值） | 11.88 ms | **6.64 ms** |
| jank | 0.61% | **0.48%** |

Rust 侧不是瓶颈：`render_state` 整首 11464 帧合计 0.8ms（约 70ns/帧），
打开包 0.5–13ms，评分 0.8ms。`active_line_index` 已改成二分（9.3 → 4.5 ns/次），
为的是行数增长时不悄悄变慢。

### 怎么复测

```bash
# 1. 打探针包（默认包不含探针，零开销）
FLUTTER_ARGS="--dart-define=PERF_LOG=true" SUFFIX=-perf ./scripts/build_apk.sh release
# 2. 自动装机、进歌、唱 30 秒、汇总
DUR=30 ./scripts/perf_run.sh
```

`perf_run.sh` 会打出关键路径（`open_kpkg` / `extract_tracks` / `player_load` /
`score` / `library_scan`）与每 120 帧一个窗口的 p50/p95/max。
坐标默认对应 1080×2400 模拟器（曲库第一首 y=573、主按钮 y=2154），换设备先量一次。

Rust 侧的微基准：`cd core && cargo run --release --example bench_hot -- ../dist/<song>.kpkg`。

注意 `dumpsys gfxinfo` 在 Flutter 上恒为 0 帧（画面在独立 SurfaceView 上），
别拿它当指标；`SurfaceFlinger --latency` 要精确 layer 名，模拟器上也不稳。

## 目录结构

```
karaoke/
├── flutter_rust_bridge.yaml    codegen 配置（项目根）
├── core/
│   ├── src/api.rs              frb 对外 API（唯一 Dart 可见入口）
│   ├── src/frb_generated.rs    生成物，勿手改
│   ├── src/{kpkg,timeline,score,model}.rs
│   └── src/ffi.rs              旧 C ABI，保留作对照，Flutter 已不调用
└── mobile/
    ├── lib/
    │   ├── main.dart           Kotlin/Swift 插件注册与 KaraokeCore.init()
    │   ├── core/
    │   │   ├── bridge.dart     对上层稳定的门面（唯一改过的桥接文件）
    │   │   ├── api.dart        frb 生成，勿手改
    │   │   ├── api.freezed.dart、frb_generated*.dart   生成物，勿手改
    │   │   └── models.dart     UI 层数据模型
    │   ├── data/               song_repository.dart（曲库抽象）
    │   ├── services/           audio_service.dart（MethodChannel 接口）
    │   └── features/           曲库列表页、演唱页、逐字歌词、评分面板
    ├── android/.../            Kotlin 音频插件骨架
    └── ios/Runner/             Swift 音频插件骨架 + bridge_generated.h
```

## 代码生成（ADR-002）

`core/src/api.rs` 是 Rust 暴露给 Dart 的唯一入口。修改后**必须**重新生成，禁止手改生成文件：

```bash
# 在项目根 karaoke/ 执行
export PATH=/Users/lih/.sdk/flutter/bin:$PATH
flutter_rust_bridge_codegen generate
```

配置见 `../flutter_rust_bridge.yaml`：`rust_root: core`、`dart_output: mobile/lib/core`、
`dart_entrypoint_class_name: KaraokeCore`、`c_output: mobile/ios/Runner/bridge_generated.h`。
依赖：`flutter_rust_bridge ^2.13.0`、`freezed ^3.0.0`、`build_runner ^2.4.0`（Dart），
`flutter_rust_bridge = "2.13.0"`（Rust）。

接口约定（详见 `../docs/design/api.md`）：

- 耗时操作 `openKpkg` / `getInfo` / `score` / `extractAccompaniment` 为 async；
- `render` 用 `#[flutter_rust_bridge::frb(sync)]` 暴露，供 16ms tick 同步调用；
- 只传路径与结构化类型，不传 JSON 字符串、不传 PCM 流；
- `PlatformInt64` 在 native 是 `int`、web 是 `BigInt`，`bridge.dart` 统一用
  `PlatformInt64Util.from()` / `.toInt()` 转换；
- Rust `KaraokeError` 映射为 Dart `KaraokeBridgeException`。

## 构建 Android 产物

两个脚本覆盖完整链路，路径默认值已适配本机（`~/.sdk` + Liberica 17）：

```bash
cd karaoke
./scripts/build_android.sh          # 1) 交叉编译 Rust 动态库 → jniLibs/arm64-v8a
./scripts/build_apk.sh release      # 2) 构建 APK → dist/karaoke-<版本>-arm64-v8a-release.apk
./scripts/build_apk.sh debug        # debug 变体
```

环境变量可覆盖：`FLUTTER_SDK`、`ANDROID_SDK_ROOT`、`JAVA_HOME`、`ABI`、`KARAOKE_BUILD_DIR`。

> **不要绕过 `build_apk.sh` 直接 `flutter build apk`。** 那样会同时踩两个坑：
> APK 里混进 AppleDouble（见下）导致构建随机失败；以及 ABI 过滤被 Flutter Gradle 插件覆盖，
> 体积从 19.4MB 涨到 52.5MB。
>
> 同理，**改过 `core/` 就必须先重跑 `./scripts/build_android.sh`**。忘了的话应用会卡在
> Flutter 启动页，日志里是 `Bad state: Content hash on Dart side (...) is different from
> Rust side (...)`——那是 frb 的 sanity check，不是播放器的问题。

两点必须知道：

1. **APK 构建在 APFS 临时目录里进行**（默认 `/tmp/karaoke_apfs_build`）。本仓库在 exFAT 卷上，
   macOS 会为每个文件生成 `._*` 伴随文件，AGP 资源合并与 CMake 会把它们当成真实输入而失败。
   脚本先 rsync 到 APFS 再构建，产物最后拷回 `dist/`。
2. **必须带 `-Pdisable-abi-filtering=true`**（脚本已内置）。Flutter Gradle 插件默认清空并按全量
   ABI 列表写回 `abiFilters`，而一期只有 arm64 有 `libkaraoke_core.so`，两者会被打包进 APK
   在运行期 dlopen 失败。`build.gradle.kts` 里的 `abiFilters = arm64-v8a` 只有在关掉该覆盖后生效。

### Rust 动态库（手动方式）

```bash
# 也可直接调脚本：./scripts/build_android.sh
rustup target add aarch64-linux-android
cd core && cargo build --release --target aarch64-linux-android
cp target/aarch64-linux-android/release/libkaraoke_core.so \
  ../mobile/android/app/src/main/jniLibs/arm64-v8a/
```

## 联调用的样例包

```bash
python3 scripts/make_sample_kpkg.py     # 产出 dist/sample-001.kpkg（约 197KB）
```

内容是程序合成的 20 秒和弦伴奏（FLAC）+ 5 行词级词轴 + 24 个参考音高，**不是**
ADR-008 要决定的生产级打包器，只用于开发联调与回归。

推到设备（仅 debug 包可用 `run-as`）：

```bash
adb push dist/sample-001.kpkg /data/local/tmp/
adb shell run-as com.karaoke.karaoke_mobile \
  cp /data/local/tmp/sample-001.kpkg ./app_flutter/kpkg/
```

注意：**点击座标别凭截图比例估算**。`medium_phone` 模拟器是 1080×2400，演唱页主按钮
（86dp 圆形）的中心在 **y≈2154**；按截图（展示尺寸 486×1080）目测会把 y 算成 2044，
正好落在按钮上方的空隙里，表现为"点了没反应"——这一轮又踩了一次。

不想 dump 语义树时，也可以直接对截图取色算 bbox，比目测可靠：

```bash
python3 - <<'PY'
from PIL import Image
im = Image.open('/tmp/shot.png').convert('RGB'); w,h = im.size; px = im.load()
xs=[];ys=[]
for y in range(0,h,4):
    for x in range(0,w,4):
        r,g,b = px[x,y]
        if 90<r<150 and 50<g<110 and b>200:   # 0x7C4DFF 主按钮
            xs.append(x); ys.append(y)
print('center', (min(xs)+max(xs))//2, (min(ys)+max(ys))//2)
PY
```

**正确做法：直接问 uiautomator 要坐标**。Flutter 的 semantics 节点会出现在
Android 的控件树里，`content-desc` 就是 widget 的语义标签，`bounds` 是物理像素：

```bash
adb shell uiautomator dump /sdcard/ui.xml && adb pull /sdcard/ui.xml /tmp/ui.xml
# 把 content-desc / text 和 bounds 一起打出来
python3 - <<'PY'
import re
xml = open('/tmp/ui.xml', encoding='utf-8').read()
for m in re.finditer(r'content-desc="([^"]+)"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', xml):
    d, x1, y1, x2, y2 = m.group(1), *map(int, m.groups()[1:])
    print(f"{d[:30]:32} center=({(x1+x2)//2},{(y1+y2)//2})")
PY
```

它同时解决两个问题：坐标精确，以及**用文本判断状态而不是靠看截图**
（例如按钮 label 从"播放"变"暂停"，`grep content-desc` 即可断言）。

另一个真实教训：表单页的坐标**不能一次算完再连点**。控件提示文字出现/消失会改变
布局高度（如填完地址后多出一行"当前使用 http…"警告），后续点击会落到别的输入框里。
每步操作后重新 dump 一次，或至少每填完一栏重新取坐标。

## WebDAV 导入（正常路径）

正式包**必须**走这条路径：`run-as` 只对 debuggable 包有效，release 包装不进任何歌。
并且主 Manifest 必须声明 `INTERNET` 权限（Flutter 模板只在 debug/profile 里有），
否则导入会永远失败且没有任何提示。

### 起一个联调用的 WebDAV 服务

`scripts/dev/webdav_server.py` 只用标准库，实现 OPTIONS / PROPFIND / GET / HEAD：

```bash
# 把 dist/ 作为远端目录暴露出去，带 Basic 认证
python3 scripts/dev/webdav_server.py --dir dist --port 8099 \
  --user karaoke --password karaoke

# 验证错误分类：固定返回 401 / 405
python3 scripts/dev/webdav_server.py --dir dist --port 8099 --fail 401
```

### 手机怎么连到电脑

两条路，任选：

1. **同一 WiFi**：App 里填电脑局域网 IP（`ipconfig getifaddr en0`），例如
   `http://10.73.151.41:8099/`；
2. **USB + adb reverse**（无需同网段，最省事）：

   ```bash
   adb reverse tcp:8099 tcp:8099
   # App 里填 http://127.0.0.1:8099/
   ```

   **模拟器必须用这条**：模拟器在 NAT 网段（`10.0.2.16`），填电脑局域网 IP 一般连不上；
   `adb reverse` 让模拟器内的 `127.0.0.1:8099` 直通宿主机。

### App 内操作

1. 曲库页右上角 → `WebDAV 设置`，填地址/账号/密码 → **测试连接**
   （成功会显示 `DAV 1,2 · 3 首可导入 · 共 5 个条目` 之类的摘要；
   `目录为空` 说明路径没错但没歌，`N 个条目，但没有 .kpkg` 说明地址大概率填到了上一级）；
2. 返回曲库 → 右上角导入图标 → 列出远端目录与 `.kpkg`（子目录可点进去）→ 单首或「导入本目录」；
3. 导入完成后曲库自动刷新，直接点歌即可。

失败的提示都带下一步动作：401/403 引导去改配置，404 提示目录名，405 提示地址可能不是
WebDAV（群晖 5005、坚果云 `dav.jianguoyun.com/dav`），证书错误建议改 http 或配置 CA。

### 云盘（坚果云等）的限制与目录语义

坚果云地址是 `https://dav.jianguoyun.com/dav/`，用户名填注册邮箱，密码必须是
「应用密码」（账户信息 → 安全选项 → 第三方应用管理），填登录密码会直接 401。
官方三条硬限制（2026-12 核对）：

| 项 | 限制 | 对本项目的影响 |
|---|---|---|
| 单文件上传 | 默认 500 MB | kpkg 一般 15~30 MB，无影响 |
| 请求频率 | 免费版 600 次 / 30 分钟，付费 1500 次 | 进导入页 1 次 PROPFIND、每首 1 次 GET，正常用远够；连续狂刷刷新才会 429 |
| 单次列目录 | 750 个条目，超出需分页 | 曲库规模远小于此；**当前客户端不分页**，目录超 750 项会漏 |

**扩展名没有黑名单**：`.kpkg` 是自定义后缀，坚果云既不拦也不要求白名单。

真正常见的"看不到 kpkg"是目录语义问题——`PROPFIND Depth: 1` 只列**当前这一层**。
填根地址 `https://dav.jianguoyun.com/dav/` 只能看到根下的文件夹（如 `dist/`），
kpkg 放在子目录里就看不见。地址要填到真正放包的那一层，例如
`https://dav.jianguoyun.com/dav/dist`。

**2026-12-07 起不必再改地址**：导入页会把子目录一起列出来（目录在前，带箭头），点进去就能
浏览下一层，顶部面包屑显示 `曲库 / 流行 / 周杰伦` 并支持逐级回退。系统返回键在子目录里先退一级，
不会直接离开页面。地址仍要填到**曲库的根**——它决定了可浏览的范围，`..` 越不过去。

- 面包屑第一级取地址最后一段（填 `/dav/曲库` 显示 `曲库`）；
- 非 `.kpkg` 文件不占行，列表末尾提示「另有 N 个非 .kpkg 文件未列出」；
- 「导入本目录」**不递归**，只导当前这一层；
- 进子目录失败（403）会留在原地并弹提示，不会把整页切成错误态；
- 退回上一层走内存缓存，不重新 PROPFIND。

排查顺序：

1. 设置页「测试连接」看摘要：`目录为空` = 路径空或填到了空目录；
   `N 个条目，但没有 .kpkg` = 这一层没有，进子目录找；
2. 导入页空态会直接列出远端实际内容（文件名、疑似后缀不对的文件）；
3. 确认文件在坚果云**网页版**可见——客户端可能还在同步；
4. 确认文件名以 `.kpkg` 结尾，`xxx.kpkg.zip` / `xxx.kpkg (1)` 都不算。


iOS（静态库，需在 Xcode 中链接）：

```bash
rustup target add aarch64-apple-ios
cargo build --release --target aarch64-apple-ios
# 将 libkaraoke_core.a 加入 Runner target 的 Link Binary With Libraries
```

## Flutter 集成

1. `export PATH=/Users/lih/.sdk/flutter/bin:$PATH` 后执行 `flutter pub get`；
2. `main()` 已调用 `KaraokeCore.init()`（`WidgetsFlutterBinding.ensureInitialized()` 之后）；
3. Android 插件的注册已在 `MainActivity.kt` 的 `configureFlutterEngine` 完成
   （`KaraokeAudioPlugin.register(flutterEngine)`），无需再改；
4. iOS 插件注册未接：需在 `AppDelegate.swift` 中调用 `KaraokeAudioPlugin.register(...)`；
5. 歌曲通过应用内 WebDAV 导入落到应用文档的 `kpkg/` 目录（见上节）；
   `adb push` 只作为 debug 包的备用手段。

## 曲库索引与封面（ADR-015）

曲库目录里除了包，还有两份**派生数据**，都可以随时删掉重建：

```
documents/kpkg/
├── 退出-8f2f99cd.kpkg     # 包本体（WebDAV 导入时按 <song_id>.kpkg 落盘）
├── .library.json          # 元数据缓存：包名 → size/mtime/标题/歌手/时长/封面
├── .imported.json         # 远端文件名 → song_id（导入页标「已在本地」用）
└── covers/                # 从包内 cover.* 解出来的副本，删歌时按 song_id 前缀清
    └── 退出-8f2f99cd.jpg
```

- **缓存判据是 size + mtime**：重新打包时 song_id 常常不变，按 ID 缓存会一直显示旧时长；
  而 `adb push`、解压工具会保留原 mtime，单看 mtime 又漏判。
- **缓存坏了就全量重扫**：解析失败、版本不认识、字段缺失一律当没有缓存，覆盖写；
  写失败也不报错——缓存是纯优化，打不开曲库才是事故。
- **封面解压失败不算坏包**：封面是可选件（`kpkg-format.md`），解不出来只是少一张图。
- **图对不对由打包期负责**（ADR-016）：包内 `cover.*` 已经是 ≤640px JPEG，来源是
  `--cover` > 目录里明确命名的图 > **音频内嵌封面**（ID3 APIC / FLAC PICTURE）。
  视频标题帧（`(Title).jpg`）在打包期就被排除——它是 4K 黑底字幕卡，字体缺字时整张是方框，
  而且 16:9 裁进 1:1 缩略图会切掉歌名。端侧不猜图，只显示包里那张。
- **列表缩略图必须给 `cacheWidth`**：`SongCover` 按 `size * devicePixelRatio` 解码
  （44px 逻辑像素 → 约 96–132px 物理）。包内图现在 ≤640，但历史包还有 4K 原图——
  按原尺寸解码一张 3840×2160×4 ≈ 33MB，一屏十几张就是 OOM。
- **删除顺序是先删包再改索引**，与作品相反：曲库索引是从目录派生的，包没了下次扫描
  自然剪掉；反过来会留下「磁盘上有、列表里没有」的孤儿包，只能靠 adb 清。
- **坏包单独列出**：`loadAll()` 返回 `{songs, broken}`，横幅 + 明细（文件名 / 人话原因 /
  体积 / 删除）。`KpkgError::Missing` 已改成携带真实条目名，否则只会显示「缺少 json」。

## 已知限制与后续

- **评分不反映演唱质量**：平台层仍写死 `midi=60`，这一轮只验证了数据流贯通，
  真实音高提取需按 ADR-006 实现 YIN（采样时间基已对到歌曲轴，不再错位）。
- **演唱入口还是三个按钮**：播放 / 开始演唱 / 结束并评分互不联动，点播放只放伴奏不录音。
  音频底座已就绪（media3 双实例），下一步按状态机合并（M1 S4-20）。
- **没开麦也会出分**：`_simulatedSamples()` 用参考音高伪造采样，分数虚高且 UI 不区分
  真实/模拟，合并入口时必须删掉（M1 S4-11）。
- **倒数/字幕行会计 0 分**：真实产物首行是「3... 2... 1...」，没人唱也会被计入总分（M1 S4-18）。
- **耳返延迟未优化**：播放是 ExoPlayer、采集是 AudioRecord，不满足 <30ms 要求（ADR-005）。
  真做耳返时播放器可能要换 AAudio 直通。
- **长时播放未在真机验收**：进度已改为播放器 `currentPosition` 单一来源 + 200ms 校正，
  但模拟器音频时钟有额外延迟，整首不漂移这条要在真机上复核。
- **仅 arm64-v8a**：其余 ABI 缺少 `libkaraoke_core.so`，已通过 `abiFilters` 排除。
- **iOS 未构建**：`AppDelegate.swift` 的插件注册也未接；WebDAV 所需的 ATS 例外
  （`NSAllowsArbitraryLoads`，或按域名精确放行）同样未配，iOS 上 http 地址会被系统直接拒绝。
- **凭证是明文**：WebDAV 账号密码存在 `shared_preferences`，不是安全存储；设置页有红框告知，
  后续需迁移 Keystore / Keychain。
- **WebDAV 无断点续传**：中断后重下整个包；15MB 量级可接受，上百 MB 需分段。
- **变速未做听测**：`setSpeed` 走 `PlaybackParameters(speed, pitch=1.0f)`，通路已通但无 UI 入口。
- **曲库首次扫描仍是全量解包**：缓存只省第二次之后（50 首冷启动约 650ms）；要到几百首
  得先渲染旧数据、后台增量刷新。
- **封面是原图副本**：包内图已 ≤640px（ADR-016），单首 <100KB；但 `covers/` 仍是整张拷贝，
  没做缩略图降采样——列表只用 44px，详情页要整图时不必重解。
- **跨目录同名文件误标「已在本地」**：`.imported.json` 的键是远端文件名，不区分目录。
- **ADR 状态**：ADR-002/003/004/007/008/009/010/011/012/013/014/015/016 已 accepted，
  ADR-001/005/006 仍 proposed。
