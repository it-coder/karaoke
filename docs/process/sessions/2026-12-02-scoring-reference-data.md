# 2026-12-02 · 评分参考数据先落包（评分本身延后）

- 级别：L2（数据模型 + 对外接口变更，纯增量）
- 关联变更：ADR-011；`CHANGELOG.md` 2026-12-02「Added（评分参考数据先落包）」

## 背景

阶段 3 收尾时用户明确：**"评分这个放最后在做，歌曲资源包中考虑后续的评分需要的数据。"**

这条约束比听起来重要，因为评分需要的输入分两类：

- 端侧能自己产生的：用户的音高采样、节奏偏差；
- **只有离线从分离人声算得出来的**：原唱在每一帧的准确音高、这一帧到底有没有发声、每个词从第几毫秒真正起唱。

第二类如果不在打包时落进包，等 ADR-006 定案再回来补，就必须把所有曲目重打一遍；
而 `lead_vocals` 一旦随上游 job 一起被清掉，连重打的机会都没有。所以本轮做的是
"把不可后补的原料先存下来"，不是"提前实现评分"。

## 目标

1. 包内带上逐帧参考音高与响度，以及逐行/逐词发声锚点。
2. **不固化任何评分策略**（容差、权重、难度都属于 ADR-006，未定案）。
3. 格式向后兼容：老客户端读新包照常工作，新客户端读老包照旧降级。
4. 端侧能解析并透出，但 `score()` 行为不变。

## 方案

见 ADR-011。核心取舍：

- 新增可选文件 `score.json` + `manifest.files.score`，`schema_version` 仍为 1
  （与 ADR-010 的原唱轨同一个做法）。
- 音高存 **MIDI×100**（保留音分），`0` 表示未发声；`pitch.json` 的逐音符语义不动。
- 响度存逐帧整数 dBFS（`-96` = 静音），直接来自 YIN 分析窗的 RMS，不重新解码。
- `phrases` 与 `timeline.lines` **一一对应**（不按"可唱的行"过滤，否则下标错位）。
- 铺成覆盖全曲的**矩形栅格**，尾部缺失按静音补齐 → 端侧取帧只有一种情况。
- 不做的事：调性/音阶估计、难度分、容差参数。它们要么能从曲线端侧算，要么属于算法。

## 实现

- `packager/src/karaoke_packager/yin.py`：`F0Track` 增带 `rms`（分析窗线性 RMS）。
- `packager/src/karaoke_packager/pitch.py`：新增 `PitchFrames`（帧时间 / MIDI×100 / dBFS / 有效位）；
  `_fix_octave_jumps`（返回修正后数组）改为 `_octave_shifts`（返回每帧半音平移量），
  同一组判定同时作用于量化音符与音分曲线——各判一次会出现"音符是 C4、曲线是 C5"。
- `packager/src/karaoke_packager/score.py`（新）：`build_reference()` 把逐帧结果与词轴
  折成 payload；`_index_range` / `_onset_ms` / `_phrase_stats` 分别算帧区间、起唱偏移、行统计。
- `packager/src/karaoke_packager/build.py`：`with_score` 开关，payload 用
  `separators=(",", ":")` 紧凑序列化后 deflate 写入；`tail_padded_frames` > 5 帧追加 warning。
- `packager/src/karaoke_packager/verify.py`：`_check_score()` 校验长度/栅格/取值范围/行对齐/词归属。
- `packager/src/karaoke_packager/cli.py`：`--no-score`，构建摘要与 `--json` 输出新增 `score` 段。
- `core/src/model.rs`：`ManifestFiles.score`、`ScoreData` / `ScorePhrase` / `ScoreWord`，
  以及 `frame_index()` / `pitch_at()` / `energy_at()` 三个取帧辅助（供后续评分直接用）。
- `core/src/kpkg.rs`：解析可选 `score.json`，`KpkgInfo.score`；老包 `None`。
- `core/src/api.rs`：镜像类型 + 转换；frb 绑定已重新生成。
- `core/examples/inspect_kpkg.rs`：打印帧数、发声帧占比、首个有声句起唱偏移、某时刻的 `pitch`/`energy`。

## 验证

- 合成曲（A4/C5/F4 三个长音）打包：`score.json` 249 帧 / 2 句 / 4 词 / 2.4KB；
  `inspect_kpkg` 在 2500ms 读到 `pitch=72.01`（C5 = MIDI 72）、`energy=-9dBFS`，
  静音帧 `-96`；首词起唱锚点 12ms，与 500ms 处的音符起点吻合。
- 3 分钟曲目体积外推（用旧包的真实 `timeline.json` + 合成曲线）：9169 帧，原始 **98KB**、
  deflate **24KB**、占 19.5MB 包 **0.12%**。
- 打包器 **81 项**通过（新增 11 项）；core **22 项**通过（新增 4 项：帧索引/取值、可选解析、老包兼容）。
- 旧包 `dist/tuichu-002.kpkg` 复验：通过，仅新增一条"无 score.json"warning。
- `flutter analyze`：无新增 error/warning（仅原有的 `material.dart` 弃用 info）。

## 遗留

- **评分本体仍未做**：S4-08（麦克风音高提取仍是 `midi=60` 常量）、S4-09（采样密度不是 20ms）、
  S4-18（装饰行计分）、S4-10（算法输入是假数据）。ADR-006 仍是 proposed。
- **已有曲目需重打包**才有 `score.json`；`dist/` 下的旧包没有，端侧行为不变。
- 端侧 UI 不展示任何"评分参考"信息，也不该展示——它是算法输入，不是用户指标。
- 下一步若要接真机音高采集，采集侧应与本文件的 20ms 栅格对齐（S4-09），否则这份参考数据用不上。
