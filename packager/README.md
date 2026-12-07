# packager — karaoke-gen 产物 → `song.kpkg`

把 `karaoke-gen` 的一次运行产物目录打包成端侧可消费的 `song.kpkg`。
**它不是 App 的一部分**，在 PC 上离线运行，产出物通过 WebDAV 投递到手机 / TV（见 ADR-007）。

格式契约：`../docs/design/kpkg-format.md`；决策依据：ADR-003（时间轴）、ADR-004（参考音高）、ADR-008（本工具）、ADR-011（评分参考数据）、ADR-012（词轴对齐）。

## 一、本地安装

### 1. 依赖

- Python ≥ 3.10
- `ffmpeg` / `ffprobe` 在 `PATH` 中（解码人声 stem、读取时长）
- `numpy`（音高分析的向量化运算），开发测试另需 `pytest`

打包器**不依赖 librosa**：YIN 用 numpy 自己实现，避免为一次离线任务拉几百 MB 依赖。

### 2. 安装到项目内 `.deps`

本仓库位于 exFAT 卷，venv 里的 `ensurepip` 会被沙箱挡住，因此用 `--target` 方式安装：

```bash
cd karaoke
python3 -m pip install --target packager/.deps numpy pytest
```

`run.sh` 会自动把 `packager/.deps` 与 `packager/src` 加进 `PYTHONPATH`。脚本默认解释器是 `python3.12`；本机若只有其他版本，用环境变量覆盖：

```bash
PYTHON=python3 ./packager/run.sh --version
```

也可安装为 Python 包（`pyproject.toml` 已声明 `karaoke-packager` 控制台命令）：

```bash
python3 -m pip install -e ./packager
karaoke-packager --version
```

### 3. 验证安装

```bash
./packager/run.sh --version                                  # 输出 karaoke-packager 0.1.0
cd packager && PYTHONPATH=.deps:src .deps/bin/pytest -q      # 93 项测试
```

## 二、使用手册

统一入口 `packager/run.sh`（自动设好 `PYTHONPATH`）。**标准三步**：先探测、再打包、最后校验。

```bash
# 1) 先看探测到什么，不打包
./packager/run.sh probe /path/to/jobs/<job_id>

# 2) 打包（默认输出 dist/<song_id>.kpkg，打包后自动自检）
./packager/run.sh build /path/to/jobs/<job_id>

# 3) 只校验已有包
./packager/run.sh verify dist/demo-001.kpkg
```

不加 `run.sh` 的等价方式：

```bash
PYTHONPATH=packager/.deps:packager/src python3 -m karaoke_packager build /path/to/jobs/<job_id>
```

### build 常用参数

| 参数 | 说明 |
|---|---|
| `-o/--output` | 输出路径，默认 `dist/<song_id>.kpkg` |
| `--song-id` | 覆盖 song_id（默认由歌手+曲名派生 `<slug>-<8位hash>`） |
| `--title` / `--artist` | 覆盖元数据（默认自动推断，见下） |
| `--instrumental` | 指定伴奏文件 |
| `--selection` | `auto` / `clean` / `with-backing`，默认 auto（custom > clean > with_backing） |
| `--vocals` | 指定人声 stem（只用于抽参考音高，不会进包） |
| `--vocal-guide` | 指定原唱（导唱）轨，通常是 `(Original)` 成品混音；默认自动探测 |
| `--no-vocal` | 不打包原唱轨（包小 4MB 左右，但端侧没有原唱/伴唱切换） |
| `--lrc` | 指定歌词文件 |
| `--cover` | 指定封面图 |
| `--no-pitch` | 跳过参考音高抽取（端侧会降级为节奏评分） |
| `--no-score` | 不写 `score.json`（逐帧音高/能量与发声段；缺了只能重打包补，不建议用） |
| `--no-align` | 跳过词轴与音频的自动对齐（默认会用参考音高反推偏移并纠正，同时剔装饰行） |
| `--word-gap-ms` | 词间气口，默认 60 |
| `--min-word-ms` | 单字最短时长，默认 120 |
| `--max-tail-ms` | 行末词最大尾长，默认 2500 |
| `--default-tail-ms` | 行末词默认尾长，默认 800 |
| `--keep-credits` | 保留「作词/作曲」字幕行（默认丢弃） |
| `--json` | 机器可读输出 |
| `--no-verify` | 跳过打包后自检 |

## 输入约定

兼容两种布局，靠**文件名打分**定位，不写死路径：

```
云端 job                                   本地 CLI（真实产物）
jobs/<job_id>/                             <Artist> - <Title>/
├── stems/instrumental_clean.flac          ├── <Artist> - <Title> (Instrumental <model>).flac
├── stems/instrumental_with_backing.flac   ├── <Artist> - <Title> (Instrumental +BV <model>).flac
├── stems/lead_vocals.flac                 ├── <Artist> - <Title> (Instrumental +BV <model>) (Padded).flac
├── stems/vocals_clean.flac                ├── lyrics/<Artist> - <Title> (Karaoke).lrc
├── lyrics/<Artist> - <Title> (Karaoke).lrc├── <Artist> - <Title> (Karaoke).lrc   ← 可能是旧版本
└── title.jpg                              ├── stems/<Artist> - <Title> (Lead Vocals <model>).flac
                                           └── <Artist> - <Title> (Title).jpg
```

选择优先级：

- **伴奏**：`custom_instrumental` > 纯净版（`instrumental_clean`，**或名字里没有伴唱标记的** `(Instrumental <model>)`）
  > 带伴唱（`with_backing` / `+BV`）；名字带 `preview` / `review-audio` / `backing_vocals` 的排除。
  - **`(Padded)` 版一律排除**：它是给视频片头补静音的版本，实测比原始伴奏长整整 3 秒
    （183.409s → 186.409s）。选它，整首歌的词轴会晚 3 秒。只能用 `--instrumental` 显式指定。
  - 注意「没有 `clean` 字样」≠ 带伴唱：上游纯净版就叫 `(Instrumental <model>).flac`。
- **人声**：`lead_vocals` > `vocals_clean` > `vocals`。
  **必须优先 lead**：`vocals_clean` 混了和声，YIN 会在两个基频之间跳。
- **原唱（导唱）轨**：`(Original)` 无损（wav/flac）> `(Original)` 有损（mp3）> 用 `instrumental + lead_vocals`
  现场混音。`(Padded)` 与 `(With Vocals)` 导出一律排除。**注意这不是纯人声 stem**：
  纯人声只给 YIN 用，当原唱播会让伴奏消失。
- **歌词**：`lyrics/` 目录内 > `(Karaoke)` 后缀 > `[re:MidiCo]` 头 > 词级行数，`translate` 减分。
  - `lyrics/` 是最终修正版所在地，**给足权重**：真实产物里根目录还躺着一份上一轮的旧 `.lrc`，
    两份内容完全不同（旧版歌词甚至是别的歌）。命中多个 `.lrc` 时会比对内容，
    内容不一致就在探测结果里点名警告。
- **曲名/歌手**：CLI > `metadata.json`/`job.json` > **LRC 文件名** > 目录名。
  云端 job 目录名是 UUID，所以 LRC 文件名比目录名更可信；目录名形似 UUID 时直接忽略。
- **封面**（ADR-016）：`--cover` > 目录里**明确命名**的图（stem 为 `cover`/`folder`/`front`/
  `album`/`artwork`，或含 `cover`/`album`/`artwork`）> **音频内嵌封面**（`(Original)` 优先）。
  - **视频帧一律不当封面**：`title`/`end`/`final`/`karaoke`/`preview`/`intro` 命中即判负分。
    `(Title).jpg` 是 4K 16:9 黑底字幕卡，由视频渲染器用字幕字体画字，字体缺字时整张是方框
    （真实事故：「泡沫」的封面就是两个 tofu 方块）。分辨率与「是不是专辑图」无关，
    所以也不按「选最大的图」来挑。
  - **真封面常在音频里**：`(Original).mp3` 的 ID3 APIC、`.flac` 的 PICTURE 里是正版专辑图，
    目录里反而没有 `cover.jpg`。用 ffprobe 查 `attached_pic` 只探测不解码，
    `--json` 的 `cover.from_embedded` 会标出这张图是抽的还是目录里拿的。
  - 其它图片（截图、海报、随手放的照片）**不**当封面：宁可没有图，也不要放错图。
  - 所有来源统一转 **640px 以内 JPEG**（只缩不裁），见下「封面尺寸」。

## 时间轴推导

上游 LRC 每个词只有**起点**，`timeline.json` 需要 `start_ms`+`end_ms`，规则（ADR-003）：

1. 词终点 = 下一词起点 − `word_gap_ms`；
2. 行末词终点 = 下一行起点 − gap；跨度 > `max_tail_ms` 时退化为 `start + default_tail_ms`（间奏保护）；
3. 全曲最后一个词 = `min(start + default_tail_ms, duration_ms)`；
4. 保证单字 ≥ `min_word_ms`，且不与下一词重叠；
5. **制作信息行整行丢弃**（`--keep-credits` 可关闭）。

这些是**打包期**决策，端侧只消费结果。COMMON 症状：若不做第 2 条，间奏前最后一个字会一直"扫光"到下一句开头。

第 5 条的理由是端侧按行评分、没人唱的行直接 0 分（`core/src/score.rs:145`）。真实产物前 3 行是
「3...2...1...」「作词 林佳凝」「作词/作曲」这样的字幕，留着等于给总分埋 2 个必然为 0 的行。
判定只认**行首特征词 + 行长 ≤24 字**，避免误伤「我想为你作曲写一首歌」这类正常歌词。

## 词轴对齐（ADR-012）

LRC 的时间零点归的是**转录时用的那条音频**。如果它跟打包选的伴奏不是同一条，
整份词轴就会平移——真实事故里转录读的是 `(Padded)` 版（片头带 3 秒倒数画面），
打包用的是正常版，于是整首晚 **3000ms**：伴奏唱到「结局」，屏幕才亮「从靠近」。

打包时会自动反推并纠正：

1. 从 `lead_vocals` 的逐帧 YIN 结果取**发声段起点**（先把 ≤60ms 的短空洞填平，避免气声/颤音切成假边沿）；
2. 对 ±5000ms 内每个候选偏移（10ms 步长），算「每句行首平移后能否紧贴一个发声段起点」的平均截断距离；
3. 代价曲线先 ±2 格平滑取粗峰，再回原始曲线精修（平滑抗噪但会把谷底拉偏一格）；
4. 只有 `|X| ≥ 120ms`、代价改善 ≥ 25%、命中句数不下降、且不落搜索边界时才采纳。

采纳后整份 timeline（行与词一起）平移，并写入 `manifest.lyrics_offset_ms` 留痕。

> **不要用「最近音符」当判据**：音符密度约 2.4 个/秒，任何位置 ±200ms 内都有音符，
> 目标函数退化成平原。实测覆盖率曲线在任意偏移下都是 81–84%，扫不出峰。

顺带剔除 `3… 2… 1…` 这类纯数字装饰行：文本匹配 `^[\d\s.。…]+$` **且**该行区间发声帧占比 ≤10%
（音频里确实没人唱）。第二个条件是为了不误伤「1234」「365 天」这类正常数字歌词。

## 参考音高

`lead_vocals` → ffmpeg 解码为 16kHz 单声道 → YIN（64ms 窗 / **20ms 帧移**）→ 逐音符合并。

- 20ms 帧移是有意与 `core/src/score.rs` 的 `SAMPLE_INTERVAL_MS` 对齐的，否则节奏分会系统性偏差；
- 置信度 < 0.35 的帧丢弃，音符短于 60ms 丢弃，同音高断点 < 60ms 合并；
- **八度误判修正**（ADR-004 第 9 条）：帧级按 ±140ms 中值判八度，音符级再补一层修乐句边缘的
  孤立尖刺。真实曲目实测把八度级跳变从 18 处压到 6 处；
- 输出 `{start_ms, end_ms, midi, confidence}`，与 `PitchNote` 对应。

## 评分参考数据（score.json）

**评分算法还没定案（ADR-006），但评分要用的原始输入必须现在落进包**——其中逐帧音高与响度
只能从分离出的 `lead_vocals` 算，`lead_vocals` 一旦丢失就只能重新分离，端侧永远补不出来。

同一次 YIN 分析顺带产出 `score.json`（ADR-011），只存客观测量、不存任何评分策略：

| 字段 | 内容 | 用途 |
|---|---|---|
| `pitch[]` | 逐帧 MIDI×100，`0` = 未发声 | 音分级容差、颤音/滑音（`pitch.json` 已量化到半音，做不到） |
| `energy[]` | 逐帧整数 dBFS，`-96` = 静音 | 判断「这里原唱到底有没有唱」，间奏/气口不该给分 |
| `phrases[].voiced_ratio` | 行内发声帧占比 | 识别倒数、制作信息这类没人唱的行（比字符判断可靠） |
| `phrases[].onset_ms` / `words[].onset_ms` | 首个发声帧**相对区间起点**的偏移 | 逐字评分的局部对齐容差（词轴起点含辅音） |

- 20ms 栅格、`frame_offset_ms=32`（64ms 分析窗的中心），与端侧 `SAMPLE_INTERVAL_MS` 对齐；
- 铺成**覆盖全曲的矩形栅格**，人声 stem 截尾时尾部按静音补齐（`tail_padded_frames` > 5 帧会 warning）；
- 曲线与音符共用同一组八度修正（`pitch.py:_octave_shifts` 返回修正量，两处同时施加），
  否则会出现「音符是 C4、曲线是 C5」的自相矛盾参考；
- 体积：3 分钟曲目原始约 98KB，包内 deflate 后 **24KB**（0.12%），打包耗时不变；
- 端侧目前**只解析不使用**，`score()` 口径未变。详见 `../docs/design/decisions/ADR-011-scoring-reference-data.md`。

## 输出包

| 条目 | 压缩方式 | 说明 |
|---|---|---|
| `manifest.json` | deflate | `schema_version=1` |
| `timeline.json` | deflate | 行嵌套词 |
| `pitch.json` | deflate | 无人声 stem 时不写，manifest 对应字段为 `null` |
| `score.json` | deflate | 评分参考数据；无人声 stem 或 `--no-score` 时不写 |
| `instrumental.<ext>` | **store** | 原字节拷贝，不转码（FLAC 再压缩收益≈0） |
| `vocal.m4a` | **store** | 可选。原唱轨，AAC 192k、采样率跟随伴奏，**必须与伴奏等长（±100ms）** |
| `cover.<ext>` | **store** | 可选。统一为 ≤640px JPEG（抽内嵌封面时固定 `.jpg`） |

`song_id` 默认 `<曲名slug>-<歌手+曲名 sha1 前 8 位>`，稳定可复现，重打包不会漂。

### 封面尺寸

`audio._cover_scale()` 统一用：

```
scale=w='min(640,iw)':h='min(640,ih)':force_original_aspect_ratio=decrease
```

- **必须显式 `min(640, iw)`**：`scale=640:640` 会把 300×300 的源图**放大**到 640，
  体积更大、图还更糊。
- **只缩不裁**：1:1 圆角是端侧的显示选择（`BoxFit.cover`），包里存完整图，
  详情页将来要用。
- **转码失败降级原文件直塞**：宁可图大一点，也别让一首歌没封面。
- 实测单首 <100KB（此前 4K 标题帧可达 250KB+）。

## 自检（verify）

打包后自动执行，也可单独跑。`error` 阻断（包不可用），`warning` 放行但可疑：

- ZIP 可读、必需条目存在、无路径穿越；
- `schema_version == 1`，manifest 指向的文件都在包内；
- 行 / 词时间严格递增、词不跨行、行不重叠；
- `pitch.json` 音符有序、不重叠、midi 在 0–127、不超时长；
- `score.json` 的 `pitch`/`energy` 长度等于 `frame_count`、帧栅格为 20ms、数值不越界，
  `phrases` 与歌词行数一致且逐行区间对得上，逐词时间不越行；
- `manifest.duration_ms` 与实际音频时长误差 ≤ 1s（防"歌词和伴奏不是同一条音轨"）。
- 原唱轨与伴奏时长差 ≤ **100ms**（两条轨是可互换的，差一帧切换就会跳位）。
- **封面形状**（ADR-016）：读包内 `cover.*` 的宽高，**不是方图**（宽高比偏离 1:1 超 10%）
  或**超过 640px** 只给 warning。前者几乎一定是视频标题帧（16:9 缩完是 640×360），
  后者说明没走缩图（历史包或转码兜底）。这是「打包器选错图」唯一能机器判出来的特征，
  实测拿旧包 `tuichu-003-aligned.kpkg` 跑会连报两条。
- **词轴与音频同源**（ADR-012）：用 `score.json` 的逐帧发声标记，统计「句首 ±(200/400)ms 内能否
  找到发声段起点」。命中率 <40% **且**距离中位 >150ms 判 error（整首会平移）；
  任一指标中等偏差只 warning，避免误伤「一行从长音中间开始」这类正常歌词。
  实测：未对齐 25%/362ms，对齐后 70%/12ms。

## 与端侧交叉验证

打包器自检通过 ≠ 端侧能解析。端侧真实解析器有一个开发期工具：

```bash
cd core
cargo run --quiet --example inspect_kpkg -- ../dist/demo-001.kpkg
```

它会打印 manifest / 词轴 / 音高摘要，并在某个时间点跑一次 `render_state`，
最后做结构校验。**每次改动打包器逻辑后都应跑一遍**。

## 测试

```bash
cd packager
PYTHONPATH=.deps:src .deps/bin/pytest -q
```

**98 项**测试，覆盖：LRC 解析（含行级降级）、时间轴四条推导规则的边界、YIN 精度（440Hz/110Hz/静音/噪声/短信号）、
音符切分、探测优先级、端到端打包与自检负例、真实产物命名（`+BV` / `(Padded)` / 残留旧 `.lrc` / `Lead Vocals`）、
八度误判的两层修正、制作信息行丢弃与误伤保护、原唱轨选源（无损优先 / 排除 `(With Vocals)` / 不回落到纯人声 stem）、
两轨时长对齐的 error 负例，评分参考数据（帧级曲线与能量、行/词发声锚点的确定性数值、
矩形栅格补齐、score 块不一致的 error 负例、体积上限），封面来源
（视频帧不当封面、目录里只有标题帧时退到音频内嵌封面、目录里只剩标题帧时**干脆不出封面**、
内嵌 APIC 抽成包内 `cover.jpg`、4K 源图缩到 640 且不放大 300×300 的源图、
非方图封面被自检点名、方图封面不误报），以及词轴对齐
（晚 3 秒的 LRC 能被反推纠正、已对齐的包不被"优化"出偏移、装饰行按「纯数字 + 确实无人声」双条件剔除、
数字歌词不被误伤、`--no-align` 时自检必须拦下这个包）。

测试夹具用 ffmpeg 合成已知基频的正弦音（A4/C5/F4），不含任何真实曲目，无版权问题。
`track_dir_upstream` 夹具专门复刻上游本地 CLI 的命名与目录布局（含 3 秒 Padded 陷阱）。

手工造一个仿云端 job 目录用于联调：

```bash
python3 packager/scripts/make_fixture_job.py -o /tmp/kjob
./packager/run.sh build /tmp/kjob/jobs/demo-001
```

## 已知限制

- **只吃 LRC**：ASS 的 `\kf` 与 `corrections.json` 的 segment 边界都没用上；
  上游若关掉 LRC 输出，只能走行级降级。
- **翻译行未支持**：`timeline.translation` 恒为 `null`。
- **行末尾长是启发式**：间奏、长音、拖腔都可能被判过长或过短，靠参数手调。
- **封面不裁剪**：存完整图只缩到 640px；方形/圆形裁切由端侧按显示尺寸决定。
- **封面只取一张**：APIC 可有多帧，只抽第一张；`--cover` 给动图（GIF/WebP）也只取第一帧，
  且小图不放大（保持原尺寸）。
- **`with_backing` 需显式选**：`auto` 偏向 clean，因为 clean 在评分时人声残留更少。
- **八度修正不完美**：真实曲目还剩约 6/445 处 ≥12 半音的跳变，都落在「两侧邻居本身不同音高」的
  乐句转折处。缺上下文时宁可不改，也不猜。
- **制作信息行靠特征词**：英文歌的 `Lyrics: …`、日文的 `作詩` 之类还没收录，遇到就在 `--keep-credits` 相同时人工看探测输出。
- **原唱轨可能只是混音兜底**：没有 `(Original)` 时用 `instrumental + lead_vocals` 合成，
  分离残留会让它听起来比成品混音脏；探测输出里 `vocal_guide_kind` 会标成 `mixed` 并给 warning。
- **评分算法未定案**：包里已有逐帧参考数据（`score.json`），但端侧 `score()` 仍是
  「音符 + 行时间窗」的老口径；`score.json` 目前只解析不使用（ADR-011）。
- **对齐依赖 `lead_vocals`**：没有 stem（或 `--no-pitch`）时无法反推偏移，只能在 warning 里
  明说「未做词轴对齐校验」，这类包回归人工抽听。
- **对齐残余误差约 30ms**：来自 20ms 帧栅格与 stem 的起音抖动，不再追。
- **不修上游**：正确做法是让转录与 stem 分离用同一条音频（用 Padded 版就先裁掉 3 秒片头）。
  打包器这里是兜底，不是替代。
- **不校验版权来源**：`AGENTS.md` 3.5 的风险仍由使用者承担。

## 真实产物验证记录

`夏婉安 - 退出`（3:03，本地 CLI 产物）实测：

| 项目 | 结果 |
|---|---|
| 打包 | 15.3 MB，耗时 < 1s（含 YIN） |
| 词轴 | 45 行 → 43 行（丢 2 行制作信息），338 词 |
| 参考音高 | 445 音符，有效帧占比 0.702，覆盖率 0.647 |
| 自检 | 通过；时长 183409ms 与伴奏一致 |
| 端侧解析 | `inspect_kpkg` 通过，`render@500ms` 命中倒数行 |
| 真机 | 曲库显示「退出 / 夏婉安 / 3:03」，演唱页逐字扫光正确 |

过程中发现并修掉的四个坑：`(Padded)` 3 秒偏移、`+BV` 未被识别为带伴唱、
纯净版没有 `clean` 字样导致默认选择被打反、根目录残留旧 `.lrc`。

### 词轴对齐（ADR-012）

同一首曲目后期出现「词轴整首晚 1～2 秒」的反馈，定测为**正好 3000ms**——
`(Padded)` 版问题这次体现在**词轴**上：转录器读了带 3 秒倒数的版本，打包用的是正常版。
用重建的产物目录（音频 + 未对齐 LRC + `lead_vocals`）跑新流水线：

| 项目 | 结果 |
|---|---|
| 自动检测偏移 | **−3030ms**（真值 −3000，差 30ms 源自近似 stem 的起音抖动） |
| 句首命中 | 23/43，距离中位 **2ms** |
| 装饰行 | 自动剔除 `3... 2... 1...`，43 行 → 42 行 |
| 首句落点 | 17830 → 14830ms |
| 自检 | 通过，零 error 零 warning |
| 关闭对齐（`--no-align`） | 自检报 **error**：「词轴与音频不同源」（命中 25%、中位 362ms） |
