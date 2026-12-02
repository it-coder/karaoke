# 2026-12-01 · 原唱（导唱）轨：kpkg 双轨化

- 级别：L2（数据模型 + 对外接口变更）
- 关联变更：ADR-010；`CHANGELOG.md` 2026-12-01「Added（原唱 / 导唱轨，阶段 1 数据侧）」

## 背景

用户在一次真实试唱后提了两条：

1. **未做原唱支持**——`kpkg` 从定义起只有一条 `accompaniment`，端侧无法回答"原唱在哪"，
   既不能先听一遍学，也不能在演唱中切回去对照。
2. **"启动播放是不是就是演唱"**——演唱页三个按钮各管一段：`播放` 只放伴奏不录音、
   `开始演唱` 只开麦不管伴奏、`结束并评分` 才一次性出分，顺序错了就得重来。

两条指向同一个根因：演唱页缺少完整的会话状态机，而 `MediaPlayer` 底座
（`prepare()` 同步解码 15.7MB FLAC 实测冻结约 12 秒）撑不起"切轨"与"精准进度"。

**本轮只做第 1 条的数据侧**：先把原唱轨做进包里并能验证对齐；端侧播放要等音频底座
换成 media3，否则切轨就是卡十几秒，做了也没法验。

## 目标

- `kpkg` 能携带原唱轨，格式向后兼容（老客户端读新包不报错）。
- 原唱轨与伴奏**严格等长**，且这条约束由打包自检强制，不靠人眼。
- 用真实曲目产出一个包并验证两轨对齐，供试听。

## 方案

见 ADR-010。核心取舍：

- 存**带伴奏的成品混音**（`(Original)`），不是纯人声 stem。纯人声当原唱播，切过去只剩清唱。
- 源优先级 `(Original)` 无损 > 有损 > `instrumental + lead_vocals` 现场混音。
- AAC 192k、采样率**跟随伴奏**，两条轨采样率一致，切轨时解码器不需要重配输出。
- `files.vocal` 是可选字段，`schema_version` 保持 1。

## 实现

- `packager/src/karaoke_packager/audio.py`：新增 `AudioFormat` / `probe_audio_format`（读第一条音轨的
  时长、采样率、声道）与 `transcode_aac`（支持 `mix_with` 混音，`amix normalize=0`）。
- `packager/src/karaoke_packager/probe.py`：`TrackInputs` 新增 `vocal_guide` / `vocal_guide_kind`；
  新增 `_score_vocal_guide` 与 `VOCAL_GUIDE_EXT_PRIORITY`（同分取无损源）；排除 `(Padded)`、
  `(With Vocals)`、任何 `instrumental` 命名；无 `(Original)` 时按 kind=`mixed` 兜底。
  **与 `_score_vocals` 彻底分开**——后者找的是给 YIN 用的纯人声。
- `packager/src/karaoke_packager/build.py`：转码到临时目录的 `vocal.m4a` 后以 STORE 写入；
  manifest 增加 `files.vocal`；`BuildResult` 新增 `vocal_stats`；临时目录用 `try/finally` 清理。
- `packager/src/karaoke_packager/verify.py`：`files.vocal` 纳入引用校验；音频校验改为同时探测
  两条轨，时长差 > `VOCAL_ALIGN_TOLERANCE_MS`（100ms）报 error，并把 `vocal_drift_ms` 写进报告。
- `packager/src/karaoke_packager/cli.py`：新增 `--vocal-guide` / `--no-vocal`；输出原唱轨统计。
- `core/src/model.rs`：`ManifestFiles` 增加 `vocal: Option<String>`。
- `core/src/kpkg.rs`：`KpkgInfo` 增加 `vocal_bytes`；提取逻辑泛化为 `extract_entry`，
  新增 `extract_vocal`；**顺手改字节数来源为 ZIP 中央目录的 `size()`**，
  不再为报个数字把 15MB 伴奏整段读进内存（演唱页首帧延迟正是被打包体积拖的）。
- `core/src/api.rs`：镜像类型同步，新增 `extract_vocal`。
- `mobile/lib/core/bridge.dart`：`info()` 增加 `files.vocal` 与 `vocal_bytes`；新增 `extractVocal`
  （无原唱轨时返回 false，不抛异常）。
- 生成物：`flutter_rust_bridge_codegen generate` 重新生成（`frb_generated.rs`、`api.dart` 等）。
- 测试：`packager/tests/conftest.py` 增加 `(Original).wav/.mp3` 与 `(With Vocals).m4a` 干扰项，
  新增 `track_dir_no_original` / `track_dir_without_any_vocal` 两个夹具；
  `test_probe.py` +7 项、`test_build.py` +7 项、`kpkg.rs` +3 项。

## 关键决策

1. **不存纯人声分轨**：实时混音能做人声增益连续调节，但要多写一套解码混音，体积还更大
   （15.7+12.7=28MB），且分离残留听起来比成品混音脏。
2. **时长对齐卡 100ms 且是 error**：两条轨是可互换的，差一帧切换就跳位；上游 `(Padded)`
   多 3 秒正是这条要防的。
3. **不升 `schema_version`**：`vocal` 是纯增量可选字段，老客户端忽略、新客户端读到 `null`
   就隐藏开关。为一次向后兼容的增量制造迁移成本不值得。
4. **`extractVocal` 无轨时返回 false 而不是抛错**：能力探测应该看 manifest，不该靠 catch 异常。

## 验证

```bash
./packager/run.sh probe  "/Users/lih/github/python/karaoke-gen/夏婉安 - 退出"
./packager/run.sh build  "/Users/lih/github/python/karaoke-gen/夏婉安 - 退出" -o dist/tuichu-002.kpkg
cd core && cargo run --quiet --example inspect_kpkg -- ../dist/tuichu-002.kpkg
cd packager && PYTHONPATH=.deps:src python3 -m pytest tests -q
cd core && cargo test
```

结果：

| 项 | 结果 |
|---|---|
| 探测 | `vocal_guide: … (Original).wav`，`vocal_guide_kind: original`（未误取 `(Padded)` / `Lead Vocals`） |
| 打包 | 19.5MB（原 15.3MB + 原唱 4.2MB），原唱轨 44100Hz / 192k |
| 打包自检 | 通过；`vocal_duration_ms: 183409`、`vocal_drift_ms: 0` |
| 端侧 `inspect_kpkg` | `原唱轨: vocal.m4a / 4434620 字节`，词轴 43 行 338 词，结论通过 |
| 两轨对齐（独立复核） | 前 8 秒能量包络互相关最佳偏移 **0 帧（0ms）**；原唱 RMS 0.2102 vs 伴奏 0.1663（**+2dB**，人声叠加的合理量级） |
| 音量 | `mean_volume -11.5 dB / max_volume 0.0 dB`，确认转码没有静音或走样 |
| 测试 | 打包器 **70 项**、core **15 项** 全部通过 |

试听件：`dist/退出-原唱.m4a`（4.2MB，从包内原样解出）。

## 遗留问题

- **端侧还不播原唱**（S4-19）。需先换 media3 ExoPlayer：`MediaPlayer.prepare()` 同步解码
  会让切轨卡十几秒，双实例与 `prepareAsync` 是前提。
- **混音兜底没有真实样本验证**：真实曲目有 `(Original)`，`kind=mixed` 只在合成夹具上跑过。
- **包体 +27%**：本地曲库无感，M3 云曲库需要"原唱轨按需下载"（字段已就位，加远端地址即可）。
- **导唱会抬高分数**：外放时原唱串入麦克风，音准分虚高。M1 用 UI 标注「仅参考」兜住，
  真正的解决要等采集侧方案（ADR-006）与蓝牙麦（ADR-009）。
