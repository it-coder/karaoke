# 2026-12-01 · 里程碑一缺口盘点（歌曲入库与演唱闭环）

- 级别：L1（产出产品侧清单文档，不改代码）
- 关联变更：`docs/product/milestone-1.md`；`AGENTS.md` §1（最终目标与里程碑）、§2（指针）

## 背景

一期主体功能已在真机跑通，但"跑通"依赖四层兜底：合成伴奏样例、`adb` 灌包、16ms 自增时钟、`midi=60` 伪造采样。
用户明确最终目标是**完整的 K 歌应用**，当前要推进的是第一步——"歌曲制作完成后能上传到应用并演唱"。
在继续写代码前，需要先确认这一步还差什么，避免在错误的顺序上投入。

## 目标

- 把"最终目标"和"第一步"固化成可引用的文档，而不是只存在于对话里；
- 按端到端链路逐段核对代码现状，产出可逐项勾掉的功能清单；
- 标出阻塞项（P0）与验收标准，供后续排期。

## 方案

按链路分五段核对，而不是按代码目录核对——因为缺口往往出现在段与段之间（例如打包器与端侧格式的契约、投递通道与正式包的兼容）。

| 段 | 核对方式 |
|---|---|
| S1 打包 | 读 `scripts/make_sample_kpkg.py` 与 `docs/design/kpkg-format.md`，再回上游 `karaoke-gen` 找真实产物格式 |
| S2 投递 | 读 `AndroidManifest.xml`、`pubspec.yaml`、`mobile/README.md` 的灌包步骤 |
| S3 曲库 | 读 `song_repository.dart`、`library_page.dart` |
| S4 演唱 | 读 `sing_page.dart`、`audio_service.dart`、`KaraokeAudioPlugin.kt`、`core/src/score.rs` |
| S5 工程 | 读 `build.gradle.kts`、`docs/design/decisions/` 状态 |

## 关键发现

1. **"上传"这一步在产品上不存在**。唯一通道是 `adb push` + `run-as`，而 `run-as` 只对 debuggable 包有效——
   正式包根本装不进任何歌。这不是体验问题，是 M1 的定义缺口。
2. **上游词级数据没有 `end_ms`**。`karaoke_gen/.../lyrics_file.py:47` 写的是 MidiCo LRC，每词只有起点
   （`[MM:SS.mmm]1:/词`），行首靠 `/` 前缀标记，没有行尾时间。而 `timeline.json` 要求 `start_ms`+`end_ms`。
   这个换算规则不定，打包器和端侧就只能各猜一半——ADR-003 因此是真正的阻塞项。
3. **评分链路每一环都还是假的**：采集时间基与歌曲轴无关、每个 buffer 只产 1 个采样点（与 20ms 基准不符）、
   `midi` 写死 60。算法本体（`score.rs`，11 项测试）反而是唯一靠谱的部分。
4. **进度是合成时钟**。`sing_page.dart:78` 的 `_positionMs += 16` 与音频无关，`AudioService.getPosition`
   实现了却无人调用。这解释了为什么样例包（20 秒）看不出问题——真实歌曲一定会漂。
5. **无麦时的降级会掩盖缺陷**。`_simulatedSamples()` 用参考音高伪造采样，UI 不做区分，看分数分不出真假。

## 汇总

41 项功能点：4 项完成、7 项半成品、30 项未开始。5 个 P0 阻塞项：

1. 应用内导入通道（正式包可用）
2. 生产级打包器
3. 时间轴 `end_ms` 推导规则（ADR-003）
4. 真实音高采集 + 时间基对齐（ADR-006）
5. 播放进度与音频同源

## 验证

- 逐条对照源码行号，已在 `docs/product/milestone-1.md` 每行注明证据文件与行号；
- 未执行构建与真机验证（本轮不改代码）。

## 遗留问题

- 四个待拍板项（导入形态、打包器形态、`pitch.json` 是否 M1 必做、评分降级口径）见 `milestone-1.md` §7；
- ADR-001/003/004/005/006/007/008 仍 proposed，其中 003/004/006 是 M1 直接依赖；
- 清单中的行号会随代码变动失效，后续改动涉及这些文件时同步修订该表。

## 影响文档

- 新增 `docs/product/milestone-1.md`；
- `AGENTS.md` §1 增最终目标与里程碑表，§2 增指针；
- `docs/README.md`、`docs/product/README.md` 索引更新；
- `docs/process/CHANGELOG.md` 追加条目。
