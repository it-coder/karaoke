# 2026-12-02 · 演唱页绘制性能：从每帧整屏重画到每帧只碰一行

## 起因

用户要求「进行性能测试和优化」。先测后改，避免凭感觉调优。

## 怎么测的

`dumpsys gfxinfo` 在 Flutter 上**恒为 0 帧**——Flutter 把画面画在独立
`SurfaceView` 上，gfxinfo 统计的是应用自己的 RenderNode。`SurfaceFlinger
--latency` 要精确 layer 名（`SurfaceView[...](BLAST)#539`），模拟器上取不到
pending frames。

改用 engine 自己上报的 `FrameTiming`：加 `lib/services/perf_probe.dart`，
用 `SchedulerBinding.addTimingsCallback` 收 UI / raster 两条线程的真实耗时，
每 120 帧打一行 logcat 汇总。由 `--dart-define=PERF_LOG=true` 控制，正式包零开销
（`install()` 直接 return）。

配 `scripts/perf_run.sh` 一键复测：装机 → 进歌 → 唱 N 秒 → 抓 logcat → 汇总。

Rust 侧另写 `core/examples/bench_hot.rs`（手搓 `Instant`，不引入 criterion）。

## 基线（优化前）

- **build p50 0.56ms / p95 1.03ms**
- **raster p50 2.39ms / p95（窗口均值）7.26ms**
- span p95 11.88ms，jank 0.61%
- 冷启动 204–211ms（`am start -W`，三次）
- 内存 115.2MB PSS（Native Heap 40.6MB）
- Rust：打开包 0.5ms、`render_state` 70ns/帧、评分 0.78ms、行定位 9.3ns

结论：**Rust 核心完全不是瓶颈**（整首 11464 帧的 `render_state` 合计 0.8ms）。
问题全在 Flutter 绘制路径。

## 找到的三个真问题

### 1. `shouldRepaint` 每帧恒真

`_LyricsPainter.shouldRepaint` 写的是 `oldDelegate.state != state`，而
`RenderState` 是普通类，没有 `==` → 每次都按引用比较，新对象必然不等。
于是 60fps 的扫光变成了「每秒 60 次重画 14 行」。

### 2. 文本排版缓存用字符串当键

`_layoutCache` 的 key 是
`'$text\u0000${style.fontSize}\u0000${style.fontWeight}\u0000...'`——
每帧对每个字拼一次插值字符串。一首歌 14 行 × 10 字，等于每秒上万次字符串分配，
换来的只是命中一个 Map。

顺带：`_styleFor(distance)` 每帧给每行新建 `TextStyle` + `Color`，
`layoutLyricSlots` 每帧重算并排序（14 元素）。

### 3. 全屏 `ShaderMask`

上下 8% 渐隐用 `ShaderMask` 实现，等价于每帧一次全屏 `saveLayer`（1080×2400）。

## 改法

**a. 只订阅不重建**
`LyricsView` 的入参从 `state: RenderState` 改成 `render: ValueListenable<RenderState>`，
当前层 painter 用 `super(repaint: render)`。扫光推进只让这一层重绘，widget 树
一帧都不重建（测试里用 `identical(element, before)` 锁住）。只有换句才 `setState`。

**b. 两层画布**
静态层（除当前句外所有行）`shouldRepaint` 比 `layoutLyricSlots` 的结果；
当前层单独一层。第一版把当前层也铺满整个歌词区，**结果 raster 从 2.39 涨到 4.59**——
虽然只画一行字，但每帧仍要清空并重新光栅化整块离屏 surface。改成
`Positioned(top: slot.top - 20, height: 58 + 40)` 收缩到一行高后才真正生效。

**c. 按行算渐隐**
新增 `edgeFadeFor(top, slot, height)`，把"边缘变淡"变成每行的 alpha 系数，
删掉整屏 `ShaderMask`。只有落在渐隐带里的两三行才走局部 `saveLayer`。

**d. 缓存键改整数**
`_TextCache` 按行索引缓存 TextPainter（当前行还缓存一份金色版本）；
`_StyleCache` 按 distance 缓存 TextStyle；`_slotsFor` 按 (行数, 锚点, 高度) 缓存排版。
全部零字符串分配，且换歌/改宽度时整体失效——顺带解决了旧缓存上限 800 条、
切歌不清导致的 TextPainter 长期累积。

## 结果（同设备同曲目同 30 秒）

| 指标 | 优化前 | 优化后 | 变化 |
| --- | --- | --- | --- |
| build p50 | 0.56 ms | **0.22 ms** | −61% |
| build p95 | 1.03 ms | **0.61 ms** | −41% |
| raster p50 | 2.39 ms | 2.40 ms | 持平 |
| raster p95（窗口均值） | 7.26 ms | **4.61 ms** | −37% |
| raster max（窗口均值） | 14.68 ms | **9.99 ms** | −32% |
| span p95（窗口均值） | 11.88 ms | **6.64 ms** | −44% |
| jank | 0.61% | **0.48%** | — |

raster p50 持平是预期的：每帧仍然要合成一行新内容，省掉的是另外 13 行。

## 顺带修的两处非绘制开销

- **`KaraokeBridge._toInfoJson` 不再展开 timeline / pitch**。没有任何调用方读它们
  （逐行歌词走 `lines()`），但每打开一首歌都会把 42 行 / 337 词重新包成 Map
  常驻 `_infos`。改成只留 `line_count` / `has_pitch` / `has_score`。
- **曲库扫描改成有界并发（4）**。原来串行 `await open`，加载时间 = 包数 × 13ms，
  50 首要 650ms 才出列表。改后 2 个包 15ms → 6ms（数据量小，主要是去掉串行等待）。

## 测试

- Flutter 70 → **74 项**：新增「边缘渐隐系数」「布局自带 fade」「静态层只在排版变化时重绘」
  「两条画布 + 扫光推进不重建（`identical` 断言）」。
- Rust 22 → **23 项**：`binary_search_matches_linear_scan`，用 0..120000 步长 37
  的 3300 个位置把二分和原来的线性扫描逐点对齐，覆盖前奏、行起点、行末、气口。
- `flutter analyze`：0 error / 0 warning（只剩全仓库同款的 material 弃用 info）。

## 踩到的坑

1. **测试抓到真 bug**：换歌时清了 `_slots` 却没清缓存键（`_slotLineCount/_slotAnchor/_slotHeight`），
   下一次 `_slotsFor` 命中「参数都没变」的分支，直接返回空列表——整首歌不显示歌词。
   抽了 `_resetSlots()` 一起清。
2. `Stack` 默认 `alignment` 是 `AlignmentDirectional.topStart`，脱离 `MaterialApp`
   单独测试时缺 `Directionality` 会抛错，显式给 `Alignment.topLeft`。
3. 重写时一度丢掉 `ClipRect`（靠边行会画到进度条上），补回。
4. 「性能更好」不能只看 build：第一版分层后 build 降了 64%，但 raster 涨了 92%，
   span 几乎没动。**必须两头一起看**。

## 复测

```bash
FLUTTER_ARGS="--dart-define=PERF_LOG=true" SUFFIX=-perf ./scripts/build_apk.sh release
DUR=30 ./scripts/perf_run.sh
```

Rust：`cd core && cargo run --release --example bench_hot -- ../dist/tuichu-004-autalign.kpkg`
