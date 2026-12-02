# 2026-11-30 · 架构决策点清单（proposed ADR）

- 级别：L2
- 关联变更：CHANGELOG `2026-11-30 · Added`

## 背景

用户要求在开工前先产出 ADR 文档，把需要讨论的点列出来。项目处于一期启动前，数据契约与实现路径均未拍板。

## 目标

产出一组 proposed 状态的 ADR，覆盖一期阻塞项与二期硬约束，每项列清待讨论问题、初步倾向与备选方案，供后续讨论后转为 accepted。

## 方案

严格按 `AGENTS.md` 第 4.6 节的一份一决策格式，但将「决策」小节改为「待讨论点」并加「初步倾向」，状态统一设为 `proposed`，文末注明"尚未决策，讨论后补写决策小节"。避免把初步倾向误当成已定结论。

## 实现

- `docs/design/decisions/ADR-001-song-kpkg-container-format.md` — 容器、编码、元数据、版本兼容
- `docs/design/decisions/ADR-002-dart-rust-bridge.md` — 桥接方案、线程模型、数据边界、CI 版本耦合
- `docs/design/decisions/ADR-003-lyrics-timeline-model.md` — 时间单位、结构、多语言、来源冲突、变速
- `docs/design/decisions/ADR-004-reference-pitch-generation.md` — 算法、表示、体积、质量降级
- `docs/design/decisions/ADR-005-low-latency-audio.md` — 平台通路、混音归属、蓝牙补偿、TV 特殊性
- `docs/design/decisions/ADR-006-scoring-algorithm.md` — 维度、对齐、容错、计算位置、展示
- `docs/design/decisions/ADR-007-song-library-distribution.md` — 存储、抽象、缓存、多设备一致性
- `docs/design/decisions/ADR-008-offline-packager.md` — 位置、语言、形态、schema 共享
- `docs/design/decisions/ADR-009-tv-bluetooth-mic-input.md` — 协议路径、Go/No-Go 判据
- `docs/design/decisions/README.md` — 更新为决策清单与建议讨论顺序

## 关键决策

- 本次**不做任何技术拍板**，全部保持 proposed。
- 建议先讨论 ADR-009（真机验证，可并行），再定 ADR-001/003/004（数据契约），最后定实现路径类。

## 验证

- 命令：`find docs/design/decisions -name 'ADR-*.md' | wc -l`
- 结果：9 份 ADR，索引已列出全部条目与优先级。

## 遗留问题

- 所有 ADR 待讨论后转 accepted；转 accepted 时需补写「决策」小节并同步 `docs/design/` 下对应设计文档。
- ADR-009 需用户确认「带 USB 接收器的无线麦克风」是否算作其要求的蓝牙麦克风。
