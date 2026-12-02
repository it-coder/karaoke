# ADR-005 · 低延迟音频与耳返实现路径

- 日期：2026-11-30
- 状态：proposed
- 优先级：一期阻塞
- 项目阶段：一期、二期

## 背景

耳返延迟超过约 30ms 人就会跑调，这是 K 歌体验的成败点。`AGENTS.md` 已约定低延迟音频不经过 Flutter/Dart 层，由平台原生插件直调系统音频 API。本 ADR 明确具体路径与混音归属。

## 待讨论点

1. **插件来源**：自研最小平台插件 vs 第三方（flutter_sound / just_audio / opus_flutter）？第三方通常无法保证 <30ms。
2. **Android 通路**：AAudio（exclusive / sharing mode）vs OpenSLES？不同电视与手机上的实测延迟差异如何？
3. **iOS 通路**：AVAudioEngine vs RemoteIO 直接调用？
4. **混音位置**：人声与伴奏的耳返混音放在原生层（延迟最低）还是 Rust 核心（算法统一）？
5. **伴奏解码位置**：原生 decoder 还是 Rust decoder？是否复用同一个解码器给播放和耳返？
6. **蓝牙设备补偿**：蓝牙耳机/音响固有延迟如何补偿——只靠用户手动 offset，还是做自动探测？
7. **TV 端特殊性**：TV 耳返走蓝牙麦本地监听口（模拟通路，零延迟），原生插件只需负责伴奏播放与人声采集上行，是否意味着 TV 端不需要低延迟耳返插件？

## 初步倾向

自研最小原生插件：Android 用 AAudio、iOS 用 AVAudioEngine；耳返混音在原生层完成、不走 Rust；伴奏解码也在原生层；Rust 核心只接收提取好的音高特征做评分。TV 端因耳返走麦克风本地监听，原生层只需保证伴奏播放稳定与人声采集可用。两端都提供手动 offset 校准，自动探测作为增强项。

## 备选方案

- 用 Rust 做混音 DSP：算法统一、可复用，但增加一次跨层往返，延迟风险高。
- 统一用第三方音频插件：开发快，但 <30ms 目标大概率达不到。

## 后果

该决策决定原生插件的接口边界，也决定 Rust 核心是否能保持平台无关。建议先把「采集 → 耳返」闭环在原生层跑通并实测延迟，再接评分。

> 本 ADR 尚未决策。讨论确定后更新状态为 accepted，并补写「决策」小节。

## 补记（2026-12-01）：播放底座已定为 media3 ExoPlayer

本 ADR 讨论的是**耳返链路**，仍未决策。但「伴奏与原唱怎么播」这一层已经先定下来，
记在这里以免后续重复讨论；这层结论不约束耳返方案。

| 项 | 结论 | 理由 |
|---|---|---|
| 播放器 | `androidx.media3:media3-exoplayer` 1.5.1 | `prepare()` 天然异步 |
| 原唱切换 | 伴奏 / 原唱**两个实例**都提前 `prepare` | 切换只做 seek，不重新解码 |
| 进度来源 | ExoPlayer 的 `currentPosition` | 唯一时间源，词轴只认它 |
| 变速 | `PlaybackParameters(speed, pitch = 1.0f)` | 内置 Sonic，变速不变调 |
| 音频焦点 | `setAudioAttributes(..., handleAudioFocus = true)` | 来电/其他应用抢占时自动暂停 |

几条明确排除的做法：

- **不用 `MediaPlayer`**：`prepare()` 同步解码，15.7MB FLAC 实测冻结主线程约 12 秒；
  切轨必须重新 `prepare`，演唱中切原唱会停顿数秒。
- **不用 `setVolume(0)` 做静音切换**：两个解码器同时跑会各自累加 AudioTrack 时钟偏差，
  切回来就不同步；而且一直解码耗电。切换时暂停旧实例、让对方 `seekTo` 才是对的。
- **不用 `just_audio` / `audioplayers` 之类的高层封装**：切轨需要精确控制两个实例的
  `currentPosition` 对齐，封装层反而挡路。

实现见 `mobile/android/app/src/main/kotlin/com/karaoke/app/KaraokeAudioPlugin.kt`，
Dart 侧薄封装在 `mobile/lib/services/audio_service.dart`，进度外推在
`mobile/lib/services/playback_clock.dart`。

耳返（人声与伴奏在原生层混音、<30ms）**仍未实现**，上面这些问题一个都没解决——
真要做耳返时，播放器很可能要换成 AAudio 直通，届时 ExoPlayer 只保留给「不戴耳机的外放场景」。

