# 2026-12-01 · 阶段 2：音频底座换 media3 ExoPlayer

- 级别：L2（原生插件重写 + Dart 接口变更）
- 关联变更：ADR-005「播放底座」补记；`CHANGELOG.md` 2026-12-01「Changed（音频底座换 media3 ExoPlayer，阶段 2）」
- 前序：`2026-12-01-vocal-guide.md`（阶段 1 数据侧，包里已有 `vocal.m4a`）

## 背景

阶段 1 把原唱轨做进了包，但端侧播不出来：`KaraokeAudioPlugin` 用的是 `MediaPlayer`，

- `prepare()` 在主线程同步解码，15.7MB FLAC 实测冻结 UI 约 12 秒；
- 切轨必须换数据源重新 `prepare`，演唱中切原唱会停顿数秒；
- 进度靠 Dart 侧 `_positionMs += 16` 自增，实测整首漂移约 2 秒（P0-5）；
- `setSpeed` 是空实现加 `TODO`。

这四条都不是"再补一点"能解决的，只能换底座。计划里这是阶段 2，做完才有可验证的切轨。

## 目标

- 点播放立刻出声（不再冻结主线程）。
- 演唱中切原唱/伴唱，进度连续、不重新解码。
- 歌词高亮以播放器时间为唯一来源，删掉自增时钟。
- 顺带把"整页 `setState` 导致 48% CPU"收掉。

## 方案

见 ADR-005「补记」一节。要点：

1. **两个 ExoPlayer 实例**，`load()` 时都 `setMediaItem + prepare()`（异步）；
2. **切换 = 主时钟交接**：`pos = 旧.currentPosition → 旧.pause() → 新.seekTo(pos) → 新.play()`；
3. **绝不用 `setVolume(0)` 静音切换**——两个解码器同时跑会各自累加 AudioTrack 时钟偏差，切回来就不同步；
4. `getPosition` 直读 `currentPosition`；
5. `setSpeed` 用 `PlaybackParameters(speed, pitch = 1.0f)`；
6. 采集接口从 `startMicrophone()` 改成 `startCapture(songPositionMs)`，时间戳以歌曲轴为基准。

Dart 侧改动：

- `AudioService` 接口按 `load / play / resume / pause / seek / setSpeed / setVocalEnabled /
  release / startCapture / stopCapture` 重写。`play()` 从 0 起播，续播走 `resume()`——
  两者分开，否则"暂停→继续"会重头开始。
- 新增 `PlaybackClock`：锚点 + 本地单调时钟外推 + 每 200ms 用真实位置校正
  （偏差 <80ms 不重置，避免高亮每 200ms 轻微回跳一下）。
- `sing_page` 的 16ms ticker 只写两个 `ValueNotifier`，`LyricsView` / `ScorePanel`
  各自监听，整页 `setState` 只在状态切换时发生。

## 实施

| 文件 | 改动 |
|---|---|
| `mobile/android/app/build.gradle.kts` | 加 `androidx.media3:media3-exoplayer:1.5.1` |
| `KaraokeAudioPlugin.kt` | 全量重写：双实例、切轨、`PlaybackParameters`、`startCapture(songPositionMs)`、`release()` |
| `mobile/lib/services/audio_service.dart` | 接口重写 |
| `mobile/lib/services/playback_clock.dart` | 新增，纯逻辑可单测 |
| `mobile/lib/features/sing/sing_page.dart` | 真实时钟、局部重建、原唱开关、加载两轨 |
| `mobile/test/playback_clock_test.dart` | 新增 9 项 |

## 验证（模拟器 `medium_phone` / Android 16 arm64 / release 包）

用 `dist/tuichu-002.kpkg`（19.5MB，含原唱轨），WebDAV 导入后进演唱页：

| 项 | 结果 |
|---|---|
| 起播延迟 | 点击后 **<1s** 已出声、按钮转"暂停"、首行歌词已高亮（旧实现冻结约 12s） |
| 原唱切换 | 点"伴唱"→"原唱"，扫光字符从"靠"继续到"到"，**无回跳**；日志里 `AudioTrack` 从 27 换到 29 |
| 切回伴唱 | 右上角回"伴唱"，进度继续（`AudioTrack` 新建 45，因暂停时释放） |
| 暂停 | 停在「我退出单恋的剧本」的"本"字，等 3 秒位置不动 |
| 续播 | 从暂停位置继续到下一行「安静的做个透明人」，未重头 |
| 生命周期 | 退出页面：两实例 `Release`；重进：两实例 `Init`；再点播放立刻出声 |
| 无原唱包的兼容 | 旧包（`tuichu-001`）进入演唱页，右上角**不显示**开关 |
| 采集 + 评分 | 1 分半处起录，「结束并评分」出分（分数低是 `midi=60` 占位，属 S4-08） |
| CPU（播放中） | **7~20%**（旧实现 48%） |

日志证据（`ExoPlayerImpl`）：`20:03:00` 两实例 `Init`；`20:05:42` 两实例 `Release`；
`20:05:47` 两实例重新 `Init`。

## 踩坑：不要绕过 `scripts/build_apk.sh`

这一轮有大半个小时耗在构建上，与业务代码无关，但结论值得写下来：
**直接 `flutter build apk` 会同时踩两个坑，必须走 `./scripts/build_apk.sh`。**

坑一：exFAT 上的 AppleDouble。项目在 `/Volumes/san`（exFAT，macOS 15+ 的 `fskit` 驱动），
exFAT 没有扩展属性，macOS 把 `com.apple.provenance` 之类的 xattr 落成同目录下的
`._<原名>` 文件——**每个新建文件都会有一个**。于是：

1. javac 输出的每个 `.class` 旁边多出 `._Xxx.class`，Gradle 打包 jar 时一并塞进去，
   Kotlin 增量编译的 classpath 快照用 ASM 解析条目，读到 AppleDouble 内容抛
   `java.lang.IllegalArgumentException (no error message)`——没有任何可读线索；
2. AGP 资源合并把 `._drawable-v21` 当成真实目录，报 `is not a directory`；
3. `flutter test` 会把 `test/._widget_test.dart` 当测试源码读，整体报 UTF-8 解码失败
   （这条与构建无关，但同一个根因）。

我先后试了 `exclude("**/._*")` 和在 jar 任务里 `doFirst` 删文件：AGP 的
`BundleLibraryClassesJar` 不继承 `AbstractArchiveTask`，两道补丁都挂不上；按任务名匹配
修好了 jar，资源那关又冒出来。**逐个任务打补丁是打地鼠。**
`build_apk.sh` 早就是对的解法：`rsync` 到 `/tmp`（APFS）再构建，`--exclude '._*'`。

坑二：ABI 过滤被覆盖。Flutter Gradle 插件默认清空并按全量 ABI 列表写回 `abiFilters`，
必须带 `-Pdisable-abi-filtering=true` 才能保住 `build.gradle.kts` 里的
`abiFilters = arm64-v8a`。我第一版直接 `flutter build apk` 出来 **52.5MB**，
走脚本是 **19.4MB**——差的 33MB 就是三个 ABI 的 flutter 引擎库。功能上看不出区别，
因为一期只有 arm64 有 `libkaraoke_core.so`，但体积翻倍且不符合项目约定。

另外这台机器上没有 `JAVA_HOME` 时 `./gradlew` 直接报 "Unable to locate a Java Runtime"；
脚本里已经写死了 Liberica 17 的默认路径。

最终构建命令与产物：

```bash
./scripts/build_android.sh          # Rust so（改过 core 就必须重跑，否则 frb 的
                                    # content hash 校验会在启动时抛 Bad state）
./scripts/build_apk.sh release      # → dist/karaoke-0.1.0-arm64-v8a-release.apk (19.4MB)
```

> 改 `core/` 之后没重编 `.so` 就装包，应用会卡在 Flutter 启动页，日志里是
> `Bad state: Content hash on Dart side (...) is different from Rust side (...)`。
> 这一轮先遇到的就是这个，排查方向一度跑偏到播放器上。

## 未做 / 遗留

- **S4-20 演唱入口收拢**：仍是三个按钮（播放 / 开始演唱 / 结束并评分）。音频底座已就绪，
  下一步按 `idle → preparing → countdown → singing ⇄ paused → finished` 合并。
- **S4-08 真实音高采集**：`midi = 60` 占位没动，所以分数只有 1 分。
- **S4-11 伪采样降级**：`_simulatedSamples()` 还在，合并入口时必须删掉。
- **长时漂移**：结构上已是 `currentPosition` 单一来源，但模拟器的音频时钟本身有额外延迟，
  拿不到可比的绝对基准；整首不漂移这一条仍要在真机上验收。
- **变速听感**：`setSpeed` 通路已通，无 UI 入口，未做主观听测。
- 切轨时 AAC/FLAC 的 `seekTo` 有几十毫秒静默，实测听不出来，但没做精确测量。
