# 2026-12-03 · 演唱录音落盘与结束试听（P0 + P0.5）

- 级别：L1
- 关联变更：`CHANGELOG` 2026-12-03 · Added（录音与试听）
- 关联决策：`ADR-013-recording-and-review.md`、里程碑 M1-S4-13

## 背景

用户反馈"缺 k 歌录制结束后试听的功能"。查下来不是漏了一个按钮，而是整条录音链路不存在：

| 事实 | 位置 | 含义 |
|---|---|---|
| 采集线程读完 PCM 直接丢弃 | `KaraokeAudioPlugin.startCaptureInternal` | 只留 `{time_ms, midi: 60}`，`data` 用完就扔 |
| 全仓无 `MediaCodec` / `MediaMuxer` / 文件写入 | grep 为空 | 不具备编码或落盘能力 |
| 结果页只有「重唱 / 返回曲库」 | `sing_page._resultOverlay` | 没有回放入口 |

里程碑里 `M1-S4-13 演唱音频落盘` 早就标 ❌（"实际只保留内存采样列表，唱完即丢"），属于已识别未实现。

## 一个决定方案走向的分叉

试听好不好听，取决于唱歌时戴不戴耳机：

- **外放**：麦克风必然拾到伴奏（物理串音），录音本身就是「人声 + 伴奏」的现场版，直接放就有伴奏。
- **戴耳机**：录音是干净人声，直接放没有伴奏，必须离线混音才好听。

所以先做 P0（落盘）+ P0.5（原样回放现场录音），混音留到 P1：一天内能听到东西，也能先验证稀疏写是否正确。

## 方案

### 1. 落盘：按歌曲时间轴稀疏写（P0）

不做事后拼接，而是"位置算对，文件自然对"：

```
文件长度 = 44 + durationMs × 44100 ÷ 1000 × 2
写偏移   = 44 + (歌曲位置ms × 44.1 + 已采帧数) × 2
```

- 预分配后没写到的区间天然是 0（静音）；
- 暂停续播、中途起录、跳转都只是换基准（`resetCapture`），不会在文件里留接缝；
- 收尾按「最大已写位置」截断并重写头，提前结束不会拖长尾静音。

**起录点后移到"真正开唱"**：设备在倒数前已热机（`startCapture`，省 100–300ms），
但文件在伴奏起播时才建（`beginRecording`）。倒数期间录到的是环境声，进了成品开头会很怪。

**暂停要停写**：`setCapturePaused(true)`，设备照读但数据不落盘。不停写的后果是：
暂停 3 秒后直接结束，文件总长会比实际演唱位置多 3 秒（那段是环境声）。

### 2. 试听：独立的第三个播放器（P0.5）

伴奏 / 原唱两个实例在收尾时已 `pause`，试听另建 `reviewPlayer`：

- `openReview(path)` / `reviewPlay` / `reviewPause` / `reviewSeek` / `reviewSnapshot` / `closeReview`；
- Dart 每 100ms 取一次快照，只驱动进度条与按钮；
- 面板固定写一句「回放为现场录音（未与伴奏混音）」，否则用户第一反应是混音做坏了。

不复用伴奏实例：`load()` 会 `releasePlayers()`，试听插进去会让下次重唱重新 prepare 两轨。

### 3. 文件生命周期跟页面走

`cacheDir/recordings/rec_<时间戳>.wav`：重唱前删上一遍，离开页面即删，**不持久化**。
落盘失败不打断演唱——评分照常，结果页隐藏「回放」并提示"本次录音未能保存"。

## 验证

模拟器（1080×2400，release，曲目《泡沫》4:18）：

| 场景 | 结果 |
|---|---|
| 唱 37 秒 → 结束 → 回放 | 总长 **0:37**，进度 0:02 → 0:06 实时推进，波形正常 |
| 重唱：唱 8s → 暂停 3s → 继续 5s → 结束 → 回放 | 总长 **0:22**，与结束位置一致 |

第二个场景是关键判据：若暂停期间仍在写，帧数会累积到 25 秒，总长会变成 0:25。
实测 0:22，说明停写 + `resetCapture` 基准重置都成立。

测试：

- Flutter **87 项**（新增 `audio_service_test` 4 项、`review_sheet_test` 6 项）；
- Kotlin **5 项**（`WavLayoutTest`：数据区换算、偏移含头、负位置夹取、头字段、头部随数据长度变化）；
- `flutter analyze` 0 error / 0 warning。

## 踩到的坑

1. **Kotlin 单测跑不起来**：`./gradlew :app:testDebugUnitTest` 首次在 `compileDebugKotlin`
   报 `ClasspathEntrySnapshotTransform` 的 `IllegalArgumentException`。删掉
   `mobile/build/jni_flutter` 后恢复（Flutter 插件中间产物与 Gradle 缓存不一致）。
2. **构建时报 `mv: rename engine.stamp.tmp → engine.stamp: Operation not permitted`**：
   不是权限问题，是 Gradle daemon 继承了早先沙箱会话的限制。`./gradlew --stop`（再 kill
   残留 daemon）后重新构建即通过。**以后构建失败先看是不是常驻 daemon 被限制了。**
3. **模拟器没有 root**，`/data/data/<pkg>/cache` 读不到，无法直接把 WAV pull 出来用 ffprobe 验证。
   改用"回放总时长"做判据——总长与歌曲位置一致即证明稀疏写与截断都正确。

## 遗留

- **P1 离线混音**：`MediaExtractor` 解伴奏 → 与人声逐样本相加 → `MediaCodec`/`MediaMuxer` 出 `.m4a`。
  风险最高的是编码器配置与两轨长度对齐。
- **P2 作品化**：保留、重听、分享，与 `S4-12 成绩保存` 一起做。
- 采集没有增益控制/降噪：小声唱回放会偏小，大声可能削波。
- `S4-08/09` 音高仍是占位值：试听会让用户第一次直接听出"评分和实际唱得准不准"的落差。
