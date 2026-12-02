# song.kpkg 格式（一期实现版）

- 关联：ADR-001（proposed）、ADR-003（accepted，词轴）、ADR-004（accepted，音高）、ADR-008（accepted，打包器）、ADR-010（accepted，原唱轨）、ADR-011（accepted，评分参考数据）、ADR-012（accepted，词轴对齐）
- 状态：已由 `packager/` 实现并通过端侧解析回归
- 实现：`core/src/kpkg.rs`、`core/src/model.rs`（端侧解析）；`packager/src/karaoke_packager/`（打包）

## 容器

ZIP 归档，UTF-8 文件名。

- `manifest.json` / `timeline.json` / `pitch.json` 用 deflate；
- 伴奏、原唱轨与封面用 **store**（本身已是压缩格式，deflate 收益≈0 却要几十秒 CPU）。

## 文件清单

| 路径 | 必需 | 说明 |
|---|---|---|
| `manifest.json` | 是 | 包清单 |
| `timeline.json` | 是（路径由 manifest 指定） | 词轴 |
| `pitch.json` | 否 | 参考音高（逐音符，量化到半音） |
| `score.json` | 否 | 评分参考数据（逐帧音高/能量 + 发声段），见下文 |
| `instrumental.<ext>` | 是（路径由 manifest 指定） | 伴奏，扩展名跟随源文件（flac/wav…） |
| `vocal.m4a` | 否（路径由 manifest 指定） | 原唱（导唱）轨，带伴奏的成品混音，见下文 |
| `cover.<ext>` | 否 | 封面 |

> 伴奏扩展名不写死 `.flac`：打包器原字节拷贝源文件，manifest 里的值就是真实文件名，
> 端侧按扩展名选解码器。


## manifest.json

```json
{
  "schema_version": 1,
  "song_id": "string",
  "title": "string",
  "artist": "string | null",
  "duration_ms": 0,
  "lyrics_offset_ms": 0,
  "files": {
    "accompaniment": "instrumental.flac",
    "vocal": "vocal.m4a | null",
    "score": "score.json | null",
    "lyrics": "timeline.json",
    "pitch": "pitch.json | null",
    "cover": "cover.jpg | null"
  }
}
```

`schema_version` 从第一天起携带，后续格式演进据此判断兼容性。
`vocal`、`score`、`lyrics_offset_ms` 都是纯增量可选字段，**不改变 `schema_version`**：
老客户端忽略它们，新客户端读到 `null` 时分别隐藏原唱/伴唱开关、退回原有评分口径。
决策见 ADR-010、ADR-011、ADR-012。

`lyrics_offset_ms` 是打包期为了让词轴贴上音频而施加的平移量（正数=往后推）。
它只用于排查留痕：`timeline.json` 里存的**已经是平移后的绝对时间**，端侧不需要读这个字段。
非 0 说明转录所用音频与打包伴奏的时间零点不同——上游 `(Padded)` 版比正常版长 3 秒就是典型来源。

`song_id` 由打包器生成，默认 `<曲名 slug>-<歌手+曲名 sha1 前 8 位>`，稳定可复现（重打包不漂），
可用 `--song-id` 覆盖。端侧以 `song_id` 作为本地缓存文件名的一部分。

## timeline.json

行嵌套词，时间单位毫秒整数。

```json
{
  "lines": [
    {
      "start_ms": 1000,
      "end_ms": 4000,
      "text": "歌词文本",
      "translation": null,
      "words": [
        { "start_ms": 1000, "end_ms": 2000, "text": "歌", "confidence": null }
      ]
    }
  ]
}
```

**上游只有词起点**（MidiCo LRC），`end_ms` 由打包器按 ADR-003 的规则推导：

1. 词终点 = 下一词起点 − 60ms；
2. 行末词终点 = 下一行起点 − 60ms；跨度 > 2500ms 时退化为 `start + 800ms`（间奏保护）；
3. 全曲最后一个词 = `min(start + 800ms, duration_ms)`；
4. 单字 ≥ 120ms，且不与下一词重叠。

时间基准由打包器自校准（ADR-012）：若转录所用音频与打包伴奏差一个片头
（典型是 `(Padded)` 版的 3 秒倒数），整份 `timeline.json` 会被平移，
`manifest.lyrics_offset_ms` 记录该平移量。**端侧拿到的永远是相对伴奏的绝对时间**，
不需要再做任何换算。

`3… 2… 1…` 这类纯数字装饰行（且音频里确实无人声）不会写入 `timeline.json`。

约束（端侧 `verify` 与打包器自检都会检查）：行内词时间严格递增、词不跨行、行不重叠、行 `end > start`。

## pitch.json

逐音符 MIDI 整数 + 起止时间 + 置信度。缺失时客户端降级为节奏评分。

```json
{
  "notes": [
    { "start_ms": 1000, "end_ms": 2000, "midi": 60, "confidence": 0.9 }
  ]
}
```

生成方式（ADR-004）：`lead_vocals` → 16kHz 单声道 → YIN（64ms 窗、20ms 帧移）→
置信度 < 0.35 帧丢弃 → 同音高片段合并（断点 < 60ms）→ 短于 60ms 的音符丢弃。
20ms 帧移与 `core/src/score.rs` 的采样基准一致。

## score.json（评分参考数据）

**只存离线测得的客观量，不含评分策略**（容差、权重、难度都在 ADR-006，还没定案）。
它和 `pitch.json` 的区别是不量化：音高保留到音分、响度逐帧，供后续评分做
音分级容差、颤音/滑音识别与「这里到底有没有唱」的判定。决策见 ADR-011。

```json
{
  "schema_version": 1,
  "frame_ms": 20,
  "frame_offset_ms": 32,
  "frame_count": 9169,
  "duration_ms": 183409,
  "pitch_unit": "centi_semitone",
  "pitch": [0, 0, 5721, 5730, 0],
  "energy": [-96, -96, -18, -17, -96],
  "phrases": [
    {
      "line_index": 0,
      "start_ms": 17860,
      "end_ms": 21400,
      "voiced_ratio": 0.83,
      "mean_db": -20,
      "peak_db": -11,
      "onset_ms": 120,
      "voiced_ms": 2760,
      "words": [
        { "start_ms": 17860, "end_ms": 18220, "onset_ms": 120, "voiced_ms": 300 }
      ]
    }
  ]
}
```

约定：

| 字段 | 含义 |
|---|---|
| `frame_ms` | 帧移，固定 **20**（与 `SAMPLE_INTERVAL_MS`、YIN 的 `HOP_MS` 对齐） |
| `frame_offset_ms` | 第 `i` 帧对应 `frame_offset_ms + i * frame_ms` 时刻。YIN 取 64ms 窗中心，故为 32 |
| `pitch[]` | 逐帧参考音高，**MIDI×100**；`0` = 该帧未发声（人声到不了 MIDI 0） |
| `energy[]` | 逐帧参考响度，整数 dBFS（满幅 0，`-96` = 静音） |
| `phrases[].line_index` | 对应 `timeline.lines` 的下标；`phrases` 与歌词行**一一对应**，不要按"可唱的行"过滤 |
| `phrases[].voiced_ratio` | 行区间内发声帧占比。接近 0 就是没人唱的行（倒数、制作信息） |
| `phrases[].onset_ms` / `words[].onset_ms` | 首个发声帧相对**所属区间起点**的偏移（毫秒） |
| `phrases[].voiced_ms` / `words[].voiced_ms` | 区间内实际发声时长，通常小于词轴窗口（词轴含辅音与气口） |

- 数组长度均为 `frame_count`，并铺成**覆盖全曲的矩形栅格**（尾帧时间 ≥ `duration_ms - frame_ms`）。
  人声 stem 被截尾时尾部按 `pitch=0 / energy=-96` 补齐，打包统计里会给出 `tail_padded_frames`。
  端侧取帧因此只有一种情况：`index = (time_ms - frame_offset_ms) / frame_ms`。
- 缺失时端侧行为与没有该字段之前完全一致（`score()` 仍按音符 + 行时间窗）。
- 体积：3 分钟曲目原始约 **98KB**，包内 deflate 后约 **24KB**（占 19.5MB 包的 0.12%）。

## 原唱（导唱）轨 `vocal`

**是带伴奏的成品混音，不是纯人声 stem。** 端侧「原唱/伴唱」切换是整轨替换播放，
不是把一路人声混进伴奏——后者需要解码混音与相位对齐，且分离残留会让听感变脏（ADR-010）。

约束：

1. **时长必须与伴奏一致**，容差 **100ms**（`verify.py:VOCAL_ALIGN_TOLERANCE_MS`）。
   两条轨是同一时间轴上的可互换轨，差一帧就会在切换时跳位。上游 `(Padded)` 版
   比正常版长 3 秒，是这条约束要防的典型错误。
2. **采样率跟随伴奏**（44.1k 或 48k，与 `instrumental` 相同），声道数为 2。
   采样率不一致会让解码器在切换时重配输出，空档从 100ms 级恶化到几百毫秒。
3. 编码 AAC-LC、192kbps、m4a 容器。原唱是导唱参考，不追求母带音质；
   真实曲目 183s 约 4.2MB。
4. 打包器的源优先级：`(Original)` 无损（wav/flac）→ `(Original)` 有损（mp3）
   → `instrumental + lead_vocals` 现场混音。都没有则不写该字段。

## 端侧读取流程

1. `open_kpkg(path)` → `KpkgSession`
2. `get_info(session)` → manifest + timeline + pitch 摘要 + 可选 `score`（逐帧参考数据）
3. `extract_accompaniment(session, out_path)` → 伴奏落盘供原生播放器使用
4. `extract_vocal(session, out_path)` → 原唱轨落盘（`files.vocal` 为 `null` 时跳过）
5. `render(session, position_ms)` → 当前歌词渲染状态
6. `score(session, samples)` → 逐行评分（**当前仍按音符 + 行时间窗**；`score.json` 只解析未参与，待 ADR-006 定案）

详细接口见 `api.md`。

## 打包与校验

```bash
./packager/run.sh build /path/to/jobs/<job_id>     # 打包 + 自检
./packager/run.sh verify dist/xxx.kpkg             # 只校验
cd core && cargo run --example inspect_kpkg -- ../dist/xxx.kpkg   # 用端侧解析器复核
```

自检项与已知限制见 `packager/README.md`。

