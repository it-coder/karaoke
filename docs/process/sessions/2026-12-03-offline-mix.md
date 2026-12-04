# 2026-12-03 · 离线混音（P1a：解码 + 对齐 + 相加，输出 WAV）

- 级别：L1
- 关联变更：`CHANGELOG` 2026-12-03 · Added（离线混音 P1a）
- 关联决策：`ADR-013-recording-and-review.md` 第 6 节、里程碑 M1-S4-13

## 背景

P0 / P0.5 之后，用户唱完能听到"现场录音"，但戴耳机唱的是干声——没有伴奏，听起来不像成品。
ADR-013 把离线混音列为 P1，原方案是 `MediaExtractor` → 相加 → `MediaCodec` 编 AAC →
`MediaMuxer` 出 `.m4a`。

## 这次卡在哪：环境跑不了构建

`flutter build apk` / `flutter run` 全部失败：

```
Brokered two-path operation is not allowed by file policy
[sandbox] 命令被沙箱拦截：/Users/lih/.sdk/flutter/bin/cache/engine.stamp.tmp.xxxxx (file-unlink)
```

flutter 工具每次构建都会重写 SDK 缓存里的 `engine.stamp`（写 tmp → rename），文件策略拒了
这一步。`dangerouslyDisableSandbox` 也不放行；`flutter test` / `flutter analyze` / `pub get`
正常，`./gradlew :app:testDebugUnitTest` 与 `:app:compileDebugKotlin` 也能跑（不经过 flutter 工具）。

结论：**能编译、能跑 JVM 单测，不能装真机**。这直接决定了这次的切分方式。

## 决策：先落 P1a（WAV），编码留 P1b

编码器（`MediaCodec` + `MediaMuxer`）的失败是**静默**的：文件能生成，但时长不对、
开头少几百毫秒、或者 `muxer.stop()` 抛异常留下 0 字节文件。这类问题只能在真机上听出来，
当前环境验不了。而"解码 + 对齐 + 相加"这段是能算错的纯逻辑，正好可以完全用 JVM 单测锁住。

所以这次把可测的部分做实，编码单独排期：

| | P1a（本次） | P1b（后续） |
|---|---|---|
| 解码伴奏 | ✅ `MediaExtractor` + `MediaCodec` | 同 |
| 降混 / 重采样 | ✅ `PcmMixer`（JVM 单测） | 同 |
| 对齐 / 相加 / 限幅 | ✅ `MixEngine`（JVM 单测） | 同 |
| 输出 | WAV（5.3MB/分钟） | AAC `.m4a`（约 1MB/分钟） |

代价是一首 3 分钟约 16MB 缓存，与 P0 的录音同量级，页面销毁即删，可接受。

## 实现要点

### 1. 拉式对齐，不做时间戳插值

录音是按歌曲时间轴**稀疏写**的，它的长度就是"唱到哪儿"。所以混音循环只需要：

```
while 还没写完:
    vocal  = 读录音一块（8192 帧）
    acc    = 从伴奏源读同样多帧
    mixed  = vocal * 1.0 + acc * 0.7  → 限幅
    写到输出 WAV 的对应位置
```

两条时间轴天然同步，不需要按时间戳把伴奏"摆"到某个位置。伴奏短了尾部只剩人声，
长了直接截断——都以录音长度为准。

### 2. 三个容易悄悄错的地方

- **降混取平均**，不是只取左声道。伴奏的贝斯、和声经常偏在一边，砍掉一半声道会让混音版
  听起来比原曲单薄，而这种缺陷很容易被当成"混音做坏了"。
- **重采样器必须有状态**。解码器一次只给一块，块边界要延续相位；否则每 1024 帧少/多一个
  样本，整首会明显变快或变慢，或者出现周期性咔哒声。`PcmMixerTest` 里有一条
  「分块与整块结果完全一致」专门守这个。
- **复用缓冲区要清零**。伴奏读不满一块时，尾部残留着上一块的数据，直接相加就是随机爆音。
  `MixEngine` 里在 `source.read` 之后显式 `Arrays.fill(..., 0)`。

### 3. 事件带 token

混音可能比面板打开得晚，也可能在用户重唱之后才跑完。原生推 `mixProgress` / `mixDone` 时
带一个 Dart 侧自增的 `token`，演唱页只接受当前 token 的事件——否则上一遍的成品会被当成
这一遍的，用户点「混音版」听到的是上一遍唱的歌。

### 4. 面板不偷偷换音源

混音在面板打开之后完成时，只把「混音版」开关点亮，**不**自动切换正在播的音源——正在听现场版
的人不该被突然换掉。切换时保留当前进度与播放状态。

## 验证

- Kotlin **22 项**（新增 17）：`PcmMixerTest` 11（降混取平均、限幅不回绕、短读补零、
  常量信号重采样不变、48k→44.1k 一秒误差 ≤1 帧、分块=整块、斜坡保持单调）、
  `MixEngineTest` 6（真实 WAV 读写：增益相加、伴奏短于录音时尾部只剩人声且无残留、
  超幅夹边界、进度单调到 1、取消删半成品、空录音报错）。
- Flutter **102 项**（新增 7）：`audio_service_test` 3（startMix 参数、cancelMix、
  事件解码与 token）、`review_sheet_test` 4（就绪默认播成品并可切回现场版、进行中显示进度
  且不给无效开关、打开后完成不打断现场版、失败提示）。
- **未做**：真机/模拟器实听。`flutter build` 被环境拦住，需要用户在本地跑一遍确认音质与
  时长对齐。

## 遗留

- P1b：WAV → AAC（`MediaCodec` + `MediaMuxer`），注意 `muxer.stop()` 失败要删掉半成品。
- 采集链路仍无 AGC / 降噪，小声唱的回放偏轻，混音也没补偿（ADR 明确不做归一化）。
- 外放串音依旧存在：混音版会把"录音里已经有的伴奏"再叠一次伴奏，低频会略厚。这是物理串音的
  结果，不是混音 bug，面板文案已说明。
