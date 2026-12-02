# 2026-12-01 · 真实产物打包与真机演唱验证（L2）

## 背景

打包器之前只在**合成夹具**上验证过（正弦音 + 占位歌词），M1 验收第一条
「用一首真实 karaoke-gen 产物打包」一直没勾。本次拿真实产物跑通，并把
"合成数据看不出来"的问题一次性修掉。

输入：`/Users/lih/github/python/karaoke-gen/夏婉安 - 退出`
（本地 CLI 产物，3:03，含 stems / lyrics / 成片视频 / 封面）

## 真实产物长什么样

```
夏婉安 - 退出/
├── stems/
│   ├── 夏婉安 - 退出 (Lead Vocals mel_band_roformer_...sdr_10.1956.ckpt).flac   12.7MB
│   ├── 夏婉安 - 退出 (Backing Vocals mel_band_roformer_...).flac                 7.8MB
│   ├── 夏婉安 - 退出 (Vocals htdemucs_6s.yaml).flac                             14.1MB
│   └── Drums / Bass / Guitar / Piano / Other（htdemucs_6s）
├── lyrics/
│   ├── 夏婉安 - 退出 (Karaoke).lrc            ← 成品，45 行 / 342 词
│   ├── 夏婉安 - 退出 (Karaoke).ass
│   ├── 夏婉安 - 退出 (Lyrics Corrections).json  234KB
│   └── (Lyrics Corrected/Uncorrected).txt
├── 夏婉安 - 退出 (Instrumental model_bs_roformer_...sdr_12.9755.ckpt).flac       183.409s
├── 夏婉安 - 退出 (Instrumental +BV mel_band_roformer_...).flac                    183.409s
├── 夏婉安 - 退出 (Instrumental +BV mel_band_roformer_...).(Padded).flac          186.409s  ← 多 3 秒
├── 夏婉安 - 退出 (Karaoke).lrc                                                    ← 旧版本，内容完全不同
└── 夏婉安 - 退出 (Title).jpg / (End).jpg
```

LRC 是 MidiCo 词级格式，**每个词一行**、只有起点，行首用 `1:/` 标记：

```
[re:MidiCo]
[00:00.100]1:/3... 2... 1...
[00:03.000]1:/作 词
[00:06.000]1:林佳凝
[00:17.860]1:/从
[00:18.220]1:靠
```

## 修掉的四个探测缺陷

| # | 缺陷 | 后果 | 修法 |
|---|---|---|---|
| 1 | `(Padded)` 版被当作候选 | 它比原始伴奏**长整 3 秒**（片头留白），选中则整首词轴晚 3 秒 | 名字含 `padded` 直接排除，只能 `--instrumental` 显式指定 |
| 2 | `+BV` 未被识别为带伴唱 | `--selection with-backing` 找不到候选，静默退回 clean | 标记集合加 `+bv` / `+ bv` |
| 3 | 纯净版没有 `clean` 字样时按低分处理 | 默认选择被打反，`+BV` 反超纯净版 | 「无伴唱标记」= 纯净版，同分；`clean` 路径改为 else 分支 |
| 4 | 根目录残留旧 `.lrc` | 两份同分，靠目录顺序决定用哪个——选错就是**整首歌词是别的歌** | `lyrics/` 权重 2→6；命中多个时比对内容差异并点名警告 |

第 3 条的教训：上游纯净版叫 `(Instrumental <model>).flac`，**根本没有 clean 字样**。
旧逻辑只给显式 `clean` 加分，导致"没标记"的文件和带伴唱的一样低分。

## 新增：制作信息行丢弃

真实产物前 3 行是 `3... 2... 1...`、`作词 林佳凝`、`作曲 林佳凝`。
端侧 `score.rs:145` 对"没有采样"的行给 **0 分**，所以这两行字幕是总分里必然的 0。

处理：
- 默认整行丢弃，`--keep-credits` 可保留；
- 判定 = **行首**特征词（作词/作曲/编曲/制作人/出品/原唱/监制/录音/混音/母带/lyricist/composer/arranger…）
  + 行长 ≤24 字，或行内出现 `词：`/`曲：` 这类冒号写法；
- 倒数行 `3... 2... 1...` 保留——只有 800ms，且对演唱确实有用。

实测 45 行 → 43 行，338 词。

## 新增：YIN 八度误判修正

`midi 38/39` 出现在女声主唱里不合理。查下来是**孤立尖刺**：前后邻居都在 58–75，
只有中间一帧/一小段掉到 38–48。真人 60ms 内唱不了 16 半音，是起音气声把 YIN 锁到了 1/2 频率。

两层修正（ADR-004 第 9 条）：

- **帧级** `_fix_octave_jumps`：与 ±140ms 内有效帧中值差 ≥9 半音，且平移整数八度后落到中值 ±3 内 → 平移；
- **音符级** `_fix_note_octaves`：词与词之间有气口，帧级窗口拿不到足够有效帧，补一层——
  片段 ≤300ms + 邻居一致（差 ≤5 半音）+ 相差 ≥10 半音 → 按八度平移。

| 指标 | 修正前 | 修正后 |
|---|---|---|
| 八度级跳变（12–24 半音） | 18 / 448 | **6 / 445** |
| `midi < 48` 音符 | 3 | **1** |
| 音高范围 | 38–77 | 39–77 |

剩下 6 处都处在「两侧邻居本身不同音高」的乐句转折，缺上下文时**不猜**。

## 产物与端侧复核

```
dist/tuichu-001.kpkg   15.3 MB
  song_id   退出-8f2f99cd
  词轴      43 行 / 338 词，行末裁剪 3 处，重叠修正 9 处
  音高      445 音符，有效帧 0.702，覆盖率 0.647，八度修正 118 帧
  自检      通过（时长 183409ms 与伴奏一致）
```

端侧真实解析器 `core/examples/inspect_kpkg`：

```
行0: 100–900ms    「3... 2... 1...」
行1: 17860–21480ms「从 靠 近 走 到 结 局 告 别 的 话」
行2: 21540–23210ms「不 想 听」
render@500ms: line=0 word=0 progress=0.50
结论: 通过（端侧解析无异常）
```

`--selection with-backing` 在真实文件上也验过：正确选中 `+BV` 且**不是** Padded 版（31.6MB）。

## 真机验证（荣耀 9X / Android 10）

release 包 `run-as` 不可用（正是 P0-1 导入通道缺失的后果），改装 debug 包后灌包：

- 曲库正确显示「退出 / 夏婉安 / 3:03」；
- 演唱页渲染真实歌词，逐字扫光到「也」「弃」都正确，上下句接续正常；
- 伴奏有声音（MediaPlayer 正常 start）。

### 顺带发现的两个移动端缺陷

1. **`playAccompaniment` 阻塞主线程约 12 秒**
   `KaraokeAudioPlugin.kt:56-60` 在主线程同步 `setDataSource/prepare/start`。
   15.7MB FLAC 的 `prepare()` 把 UI 冻住 12 秒，且 Dart 侧 `await` 直到那时才返回，
   `_isPlaying` 也就一直没置真——表现为"点了播放，界面纹丝不动，但声音后来又响了"。
   修法：`prepareAsync()` + `setOnPreparedListener`（内部 `start()`，回调里 `result.success`）。
   合成夹具 5 秒音频看不出来，只有真实长度才暴露。

2. **自增时钟实测漂移**
   墙钟 35s 时 UI 停在约 32s（早约 3s），52s 时约 50s。即 P0-5
   「`_positionMs += 16` 与音频不同源」在真实曲目上确实会漂，**debug 包约 8%**。
   这同时是 `AudioService.getPosition()` 实现了却没人调用的直接证据。

两项都属移动端，本次未改，已记入 `milestone-1.md` 的 S4 段落作为 P0-5 的实证。

## 验证命令

```bash
# 打包器测试
cd packager && PYTHONPATH=.deps:src .deps/bin/pytest -q     # 56 项

# 真实产物
./packager/run.sh probe "/Users/lih/github/python/karaoke-gen/夏婉安 - 退出"
./packager/run.sh build "/Users/lih/github/python/karaoke-gen/夏婉安 - 退出" -o dist/tuichu-001.kpkg

# 端侧复核
cd core && cargo run --quiet --example inspect_kpkg -- ../dist/tuichu-001.kpkg

# 真机灌包（debug 包）
adb install -r dist/karaoke-0.1.0-arm64-v8a-debug.apk
adb push dist/tuichu-001.kpkg /data/local/tmp/
adb shell run-as com.karaoke.karaoke_mobile cp /data/local/tmp/tuichu-001.kpkg ./app_flutter/kpkg/
```

## 文档变更

- `packager/README.md`：输入布局换成真实命名；新增 Padded/`+BV`/残留 `.lrc` 的规则说明；
  新增制作信息行与八度修正小节；测试数 39 → 56；补"真实产物验证记录"表。
- `docs/design/decisions/ADR-003`：决策新增第 9 条（制作信息行丢弃）。
- `docs/design/decisions/ADR-004`：决策新增第 9 条（两层八度修正及实测数字）。
- `docs/product/milestone-1.md`：S1 条目按实际结果改判。
