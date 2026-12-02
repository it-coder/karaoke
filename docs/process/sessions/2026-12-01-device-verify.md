# 2026-12-01 · 真机验证与两个阻塞级缺陷修复

## 背景

首个 APK 已能构建，但从未在设备上跑过。接入荣耀 9X（HLK-AL00 / Android 10 / arm64-v8a）
做真机验证时，暴露出两个会让一期链路完全不可用的问题——都不是构建问题，是代码问题。

## 目标

- 在真机上跑通「曲库 → 演唱页 → 播放 → 逐字高亮 → 录音 → 评分」全链路；
- 修掉阻塞链路的缺陷；
- 产出可复用的样例 kpkg，补上"没有真实包无法验证"的空白；
- 用 release 包复验，确认不是 debug 特例。

## 缺陷一：frb opaque 会话被消费，第二次调用即崩

**现象**：进入演唱页后，16ms tick 的 `render` 抛

```
DroppableDisposedException: Try to use `RustArc<dynamic>` after it has been disposed
```

`extractAccompaniment`、`score` 同样触发。曲库列表能正常显示（只调用了一次 `getInfo`）。

**根因**：`core/src/api.rs` 里会话参数写成 `Arc<KpkgSession>`。frb 对 opaque 类型的
所有权参数生成 **Auto_Owned** 编码，即每次调用都把 Dart 侧句柄消费掉。`bridge.open()`
内部先调 `getInfo`，句柄当场作废，后续所有调用必然失败。

**修复**：

1. 结构体标注 `#[flutter_rust_bridge::frb(opaque)]`；
2. 会话参数全部改为借用 `&KpkgSession`；
3. `open_kpkg` 改为按值返回 `KpkgSession`（返回 `Arc<KpkgSession>` 会生成另一个
   Dart 包装类型 `ArcKpkgSession`，与借用参数的 `KpkgSession` 不可互相赋值）。

修复后生成物里参数走 `Auto_Ref_RustOpaque`，只有返回值保留 `Auto_Owned`。

## 缺陷二：平台通道采样解析抛 TypeError，评分中断

**现象**：点「结束并评分」后无分数，日志有未捕获异常，堆栈落在
`_stopAndScore` 的 `map(...).toList()`。

**根因**：`AudioService.readPitchSamples` 用了
`invokeListMethod<Map<String, dynamic>>`。平台通道把 Kotlin 的 `Map<String, Any>`
解码成 `Map<Object?, Object?>`，泛型强转抛 `TypeError`——它不是 `PlatformException`，
调用方 `on PlatformException` 接不住，异常直接逃逸。

**修复**：改取原始 `List<dynamic>`，用 `whereType<Map<Object?, Object?>>()` +
键名 `toString()` 重组；`_stopAndScore` / `_togglePlay` / `_startMicrophone` 的
捕获范围放宽为 `catch (_)`（插件缺失抛的是 `MissingPluginException`，同样不是
`PlatformException`）。顺带在评分结束时补 `stopMicrophone()`。

## 配套修复

- `_openSong` 增加 `mounted` 守卫，避免页面已销毁仍写文件；
- 伴奏临时文件扩展名改为按 manifest 的 `files.accompaniment` 取，不再写死 `.flac`
  （包内可能是 wav，原生播放器按扩展名选解码器）。

## 新增：样例 kpkg 生成器

`scripts/make_sample_kpkg.py` 产出 `dist/sample-001.kpkg`（197KB）：
合成伴奏 FLAC（20 秒和弦）+ 5 行词级时间轴 + 24 个参考音高音符。
**明确不是 ADR-008 要决定的生产级打包器**，只用于开发联调与回归。

## 验证

设备：荣耀 9X（HLK-AL00），Android 10，arm64-v8a。

| 项 | 结果 |
|---|---|
| 安装启动 | 通过，Flutter 首帧正常，无 `UnsatisfiedLink` |
| 曲库扫描 | 列出 `样例曲目（合成伴奏）` / `karaoke dev fixture` / 0:20 |
| 打开演唱页 | 词轴渲染，当前行高亮、上下行淡显 |
| 伴奏播放 | `MediaPlayer` started，音频实际出声 |
| 逐字高亮 | 随播放推进换行；当前字按 `wordProgress` 部分扫光 |
| 录音 | `AudioRecord` 启动，系统状态栏显示麦克风占用中 |
| 评分 | 输出非零总分（实测 12），`ScorePanel` 正常显示 |
| release 包 | 同样通过（无 DEBUG 横幅），确认非 debug 特例 |
| `flutter test` | 3 项 widget 测试通过（LyricsView 空态/高亮态/整行退化） |
| `flutter analyze` | 无 error / warning |

## 关键决策

1. **样例包放 `scripts/` 且显式声明非生产打包器**——避免与 ADR-008 的范围混淆；
2. **`catch (_)` 而非精确捕获**——一期阶段插件缺失、权限拒绝、格式异常都应退化为
   可验证路径，而不是把异常抛到 UI 层；
3. **评分分数当前无业务意义**——平台层仍写死 `midi=60`，这轮只验证数据流贯通，
   真实评分等 ADR-006 的 YIN 实现。

## 遗留问题

- 平台层音高提取仍是 `midi=60` 常量，评分不反映演唱质量（ADR-006）；
- 耳返延迟未优化，仍是 MediaPlayer/AudioRecord 骨架（ADR-005）；
- 点击控件时曾因坐标换算错误多次误判，最终靠裁剪截图定位按钮真实位置
  （物理 y≈2130），排查时注意别把「点空了」当成应用无响应；
- iOS 未构建、AppDelegate 插件注册未接；
- 其它 ABI 未交叉编译，无模拟器回归能力。

## 影响文档

- `AGENTS.md` 3.1：新增 frb 会话参数必须借用的硬规则。
- `docs/design/api.md`：会话类型改为 `KpkgSession`，补充 Auto_Owned 陷阱说明。
- `mobile/README.md`：验证状态改为真机实测结果，补充样例包与测试命令。
- `docs/process/CHANGELOG.md`、`docs/process/sessions/README.md`：登记本条。
