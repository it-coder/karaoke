# 2026-12-03 · 真机打包测试（荣耀 9X）与 AAC 伪帧修复

- 级别：L1
- 关联变更：`CHANGELOG` 2026-12-03 · Fixed（真机 AAC 成品开头有个 2 字节伪帧）
- 关联决策：`ADR-013-recording-and-review.md` 第 6 节

## 背景

P1b 的编码链路只在模拟器（arm64 / Android 16）上验过。模拟器的 AAC 编码器是软件实现，
与真机的硬件编码器行为可能不同，所以要把 release 包打到真机（荣耀 9X / 麒麟 810 /
Android 10）跑一遍。

## 构建与安装

上一轮卡住的 `flutter build` 已确认根因是 Gradle daemon 继承了带 shim 的 `PATH`，流程固定下来：

```bash
# 1. 杀掉继承了旧环境的 daemon
cd mobile/android && ./gradlew --stop

# 2. 干净 PATH 前台构建（后台任务不享受沙箱豁免，必须前台）
cd mobile && env -u CODEBUDDY_SAFE_DELETE_ENABLED \
  PATH="$JAVA_HOME/bin:$FLUTTER_SDK/bin:$ANDROID_SDK/platform-tools:/usr/bin:/bin:/usr/sbin:/sbin" \
  flutter build apk --release -Pdisable-abi-filtering=true

# 3. 装真机
adb -s C7Y6R19B08010230 install -r dist/karaoke-0.1.0-arm64-v8a-release.apk
```

release 用的是 debug 签名（`build.gradle.kts` 里 `signingConfig = signingConfigs.getByName("debug")`），
所以 debug 包与 release 包可以互相覆盖安装、数据不丢——这让我们能"装 debug 跑自检 → 装回 release"。

## UI 自动化没走通

设备锁屏需要密码（`uiautomator dump` 看到 `text="输入密码"` 与数字键盘），无法解锁。
另外踩了两点：

- `mWakefulness=Awake` 不等于屏幕亮。要看 `dumpsys power` 里的 `Display Power: state=ON`，
  用 `input keyevent 26`（电源键）而不是 `KEYCODE_WAKEUP` 才能点亮；
- 屏幕 OFF 时 `screencap` 返回纯白 PNG（1080×2340 只有 9945 字节）。

结论：真机 UI 驱动不可行，改走设备侧自检——这条路不依赖界面，反而更适合验编码器。

## 真机自检发现的问题

`app_process` 跑 `EncoderSelfTest` 后，数字看起来"还行"（3s → 3018ms），但把产物拉回主机用
`ffmpeg` 解码就露了：

```
[aac] Input buffer exhausted before END element found
[aist#0:0/aac] Error submitting packet to decoder: Invalid data found when processing input
```

模拟器同期的产物解码零警告。解析 m4a 的 `stsz` 找到原因：

```
samples: 173  sum: 47928  min: 2  max: 305
first 6: [2, 278, 305, 253, 279, 279]     ← 第一个样本只有 2 字节
```

2 字节那个是 `BUFFER_FLAG_CODEC_CONFIG`（AudioSpecificConfig）。华为的硬件编码器会把它当
一个独立输出样本吐出来，而 `AacEncoder` 只看 `info.size > 0` 就写进 muxer。它同时造成：

1. 解码器读到那条"2 字节帧"必报错；
2. 它白占 `stts` 里 1024 帧的时长（23ms），所以成品时长偏长；
3. 若拿它去算 priming，会把 46ms 误读成"伪帧 + priming"的合成值。

修复就是写样本前跳过这个 flag：

```kotlin
val isConfig = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
if (info.size > 0 && muxStarted && !isConfig) { ... }
```

`MediaMuxer` 文档本来就要求不要把 CODEC_CONFIG 写给 muxer——配置数据由
`addTrack(outputFormat)` 写进 `csd-0`。

## 修复后

| 指标 | 修复前 | 修复后 |
|---|---|---|
| 样本数（3s 源） | 130 | 129 |
| 最小样本 | 2B | 278B |
| 时长（期望 3000ms） | 3018ms | **2995ms** |
| ffmpeg 完整解码 | 3 条错误 | **零输出** |
| leadingSilence | 46ms | 46ms（真实 priming，与伪帧无关） |

端到端（4s，220Hz 伴奏 + 660Hz 人声）：2.2s 跑完、产物 51KB、`ffmpeg` 零警告、带通测能量
差 3.2dB（= `20·log10(0.7)`）。真机比模拟器快约 30%。

## 自检加了断言

`EncoderSelfTest` 现在遍历全部样本并打印 `minSample`，小于 100B 直接 `check` 失败：

```kotlin
check(minSample >= 100) { "封装里有 ${minSample}B 的伪样本（CODEC_CONFIG 没被跳过）" }
```

理由：这类"某设备特有样本"JVM 单测看不到（不碰 `MediaCodec`），模拟器也看不到（软件编码器
不吐），只有设备侧自检能抓。以后换机型跑一次就知道有没有新花样。

## 教训

- **"能播"不等于"正确"**：成品在 Android 播放器里听着没问题，ffmpeg 一解就报错。设备侧
  自检之后必须接一步主机侧交叉验证（`ffprobe` / 完整解码 / 频谱），否则静默错误会一直躺着。
- **同一份代码在不同设备上的编码器输出可以不一样**。软件编码器与硬件编码器对"哪些 buffer
  该写进 muxer"的理解并不总一致，标准写法（跳过 CODEC_CONFIG）才是两边都安全的。
