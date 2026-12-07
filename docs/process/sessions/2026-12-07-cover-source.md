# 2026-12-07 · 封面来源修正（视频标题帧 → 音频内嵌封面）

## 起点

S3-04 把封面接上列表后，模拟器上「泡沫」显示的是**纯黑底、两个方框字**的卡片。
第一反应是端侧渲染有问题，实际是包里那张 `cover.jpg` 本身就不对。

顺着产物目录翻，真相很清楚：

```
泡沫/
├── 泡沫 (Title).jpg          ← 4K 16:9 黑底字幕卡，字体缺字 → 两个字全是 tofu
├── 泡沫 (Original).mp3       ← ID3 APIC 里躺着 500×500 的正版专辑图
├── 泡沫 (Instrumental ...).flac
└── 泡沫 (Karaoke).lrc
```

打包器选了前者，理由是 `_score_cover` 里有一条「文件名含 `title` +6 分」——
写这段时把「标题图」当成了「专辑图」的同义词。更根本的是：**整条探测链路没有
「音频内嵌封面」这个概念**，只看目录里的图片文件，所以哪怕 `(Original).mp3` 里有
正确的专辑图也永远选不到。

## 做了什么

### probe

- `_score_cover` 重写：`VIDEO_FRAME_HINTS = (title, end, final, karaoke, preview, intro)`
  命中即 `-10`，且**必须在 `cover`/`album` 加分之前判断**——`(Title).jpg` 也含 `title`，
  先加分就永远排不掉。
- 目录图片只认明确命名的：stem 精确等于 `cover`/`folder`/`front`/`album`/`artwork`，
  或包含 `cover`/`album`/`artwork`。其余返回负分——随手放的截图不该当封面。
- 新增 `cover_audio` 字段：`_find_cover_audio()` 在候选音频里找第一个带 `attached_pic` 的，
  `(Original)` 优先，其次按体积降序（伴奏 stem 体积小且通常没封面，自然排在后面）。

### audio

- `has_embedded_cover()`：ffprobe 只查 `stream_disposition=attached_pic`，不解码。
  调用方要在一堆音频里挑一个，先问比先抽便宜。
- `extract_embedded_cover()`：`-map 0:v:0 -frames:v 1` 抽第一帧，抽不出来返回 `False`。
- `downscale_cover()`：任意来源图片统一转 640px 内 JPEG。
- `_cover_scale()` 是上面两个共用的滤镜：
  `scale=w='min(640,iw)':h='min(640,ih)':force_original_aspect_ratio=decrease`。

### build

- `_prepare_cover()` 收口：`inputs.cover` → `downscale_cover`；否则 `inputs.cover_audio`
  → `extract_embedded_cover`；转码失败降级原文件直塞。
- `cover_stats` 记 `from_embedded` / `bytes`，并接进 CLI 输出：`--json` 多一个 `cover` 段，
  人读输出多一行「封面：音频内嵌 · 26 KB · 莫艳琳 - 爱一点 (Original).mp3」。
  （`cover_stats` 一开始只进了 `BuildResult`，CLI 没读，等于留痕是假的——补上了。）

### mobile

- `library_page.dart` 的 `Image.file` 加 `cacheWidth`。包内图现在 ≤640，但历史包还有
  4K 原图：按原尺寸解码 4K 约 33MB 一张，列表一屏十几张直接 OOM 风险。

## 几个判断

**为什么必须判负分，不能只是"不加分"。** 目录里的图片如果只是不加分，它仍然可能因为
「唯一候选」而被选中。事故里 `(Title).jpg` 就是唯一图片，排除必须显式。

**为什么优先内嵌而不是"分辨率最大的图"。** 4K 标题帧永远赢，分辨率与「是不是专辑图」
无关。反过来内嵌 APIC 是上游写进音频的元数据，它按定义就是这张专辑的封面。

**为什么统一缩到 640 而不是原样拷贝。** 列表缩略图只有 44px，4K 图进包白占 100–250KB，
PNG 封面动辄 1MB。640 够详情页用，且单首 <100KB。

**为什么缩图必须写 `min(640, iw)`。** `scale=640:640` 会把 300×300 的源图**放大**到 640，
体积变大、图还更糊。这是第一版就踩的坑，测试里专门断言了 `demo` 夹具不被放大。

**为什么不裁剪。** 1:1 圆角是端侧的显示选择（`BoxFit.cover`），包里存完整图；
裁进打包器，将来详情页要整图就只能重打包。

## 验证

`packager` 测试 **93 → 96 项**：

- 新夹具 `track_dir_embedded_cover`：目录里只有 64×64 的 `(Title).jpg`，真封面藏在
  `(Original).mp3` 的 APIC 里（300×300），复刻「泡沫」事故。
- `test_video_frames_are_not_covers`：只有标题帧时不选它，退到内嵌封面。
- `test_embedded_cover_found_when_only_video_frames_exist`：`probe.cover` 为空、
  `probe.cover_audio` 指向 `(Original).mp3`。
- `test_cover_extracted_from_embedded_audio`：包内 `cover.jpg` 解出来是 300×300 的
  非方框图（断言尺寸，防止再被放大或裁掉）。
- `test_cover_is_downscaled_to_640`：4K 源图进包后 ≤640 且 <100KB。
- 旧断言「`(Title).jpg` 就是封面」被纠正——它正是事故的成因。

`cargo test` 25 项、`flutter test` 177 项、`flutter analyze` 无 error/warning
（15 条均为既有的 `material.dart` 弃用提示）。

### 端到端（真实曲目「爱一点」）

曲目目录里 `(Title).jpg` 是 268910 字节的 4K 标题帧，旧包的 `cover.jpg` 与它**字节数完全一致**
——直接坐实「封面就是那张标题帧」。

重打包后：

```
已生成 /tmp/aiyidian-fixed.kpkg（19.2 MB）
  词轴对齐：句首命中 31/39，距离中位 2ms，偏移 -3090ms
  封面：音频内嵌 · 26 KB · 莫艳琳 - 爱一点 (Original).mp3
  原唱轨：original · 44100Hz · 192k · 5.8 MB
```

包内 `cover.jpg` 640×640 / 26573 字节，画面是粉底「爱一点 / WiFi 歪歪 / 很美味」的正版封面。

模拟器（emulator-5554 / arm64 / Android 16）上替换该包后：

| 曲目 | 封面尺寸 | 来源 | 结果 |
|---|---|---|---|
| 泡沫 | 500×500 / 51KB | 内嵌 APIC | G.E.M.《THE BEST OF 2008-2012》专辑图；**源图小于 640 未被放大** |
| 爱一点 | 640×640 / 26KB | 内嵌 APIC | 粉底正版封面；缓存按 size 变化失效、重新解出（268910 → 26573） |
| 退出 | 640×640 / 71KB | 内嵌 APIC | 蓝底手写体封面，字正常（不再是 tofu） |
| 样例曲目 | — | 无 | 音符图标（dev fixture 本来就没封面） |

换回 release 包后重启，4 首封面全部保持正确（`.library.json` 命中，未重复解包）。

### 后续打包行为复核（四种输入布局）

用真实曲目目录复制出两个变体（`(Original).mp3` 是内嵌封面的唯一来源，移除它即模拟
「上游没给成品混音」），确认修复后各种情况都不会再退回错图：

| 布局 | `probe.cover` | `probe.cover_audio` | 打包结果 |
|---|---|---|---|
| 完整目录（默认） | `None` | `(Original).mp3` | **封面：音频内嵌 · 26 KB**，640×640 |
| 去掉 `(Original).mp3`，只剩 `(Title).jpg` | `None` | `None` | **封面：未找到**——宁可没图，也不拿标题帧顶上 |
| 上一行 + 目录里放一张正确命名的 `cover.jpg` | `cover.jpg` | `None` | 封面：目录图片 · 26 KB |
| 只有视频帧（`track_dir_upstream` 夹具） | `None` | `None` | 无封面（单测 `test_video_frames_are_not_covers`） |

第二行是这轮最该确认的一条：旧逻辑在这里会选中 `(Title).jpg`，现在的行为是**没有封面**。

### 新增：自检的形状校验

选择规则管不到「上游直接把标题帧命名成 `cover.jpg`」——那种情况规则会「正确地」选中它。
所以 `verify` 补了一条：读包内 `cover.*` 宽高，非方图或超过 640px 给 warning。

拿真实包跑：

```
旧包 dist/tuichu-003-aligned.kpkg
  cover_size = 3840x2160
  WARN: 封面 3840×2160 不是方图，多半是视频标题帧而不是专辑图（ADR-016）
  WARN: 封面 3840×2160 超过 640px，没有走缩图（历史包或转码兜底）

新包 dist/爱一点-d0a1a757.kpkg
  cover_size = 640x640  bytes = 26573
  封面相关警告 = []
```

实现上不引 Pillow：JPEG 扫到 SOF 段取宽高、PNG 读 IHDR。打包器本来只依赖 ffmpeg，
为两个整数装一个图像库不值当。

## 遗留

- **多张内嵌图**（APIC 可有多帧）只取第一张。
- **`--cover` 给动图**（GIF/WebP）取第一帧，不校验尺寸是否够 640（小图不放大）。
- **端侧 `covers/` 仍是原图副本**，没有做缩略图降采样（ADR-015 那条限制仍在，
  只是单张体积从 150–270KB 降到 <100KB）。
- **`dist/tuichu-001…004*.kpkg` 仍是旧包**：这些是历史对齐/自检实验产物，封面还是 4K 标题帧。
  当前设备上用的是 `退出-8f2f99cd.kpkg`（已修正并同步到 dist），旧编号那几个没动——
  谁再导入它们会看到错封面，确认没用后应删掉。
- **泡沫 / 退出的源目录已不在本机**：这两个包是从设备私有目录拉回来替换 dist 的，
  无法用当前打包器重打一遍来复核其余字段。
