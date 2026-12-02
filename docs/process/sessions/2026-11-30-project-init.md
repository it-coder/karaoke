# 2026-11-30 · 项目初始化与开发约定固化

- 级别：L1
- 关联变更：CHANGELOG `2026-11-30 · Added`

## 背景

用户已完成对 `karaoke-gen` 的学习与家庭 K 歌软件的技术方案论证，确认走 Flutter + Rust 路线，并要求新建 `karaoke` 项目，把前几轮的项目定位、需求与方案设计固化下来，同时建立 AI Coding 的过程与变更记录约定。

## 目标

1. 在 `/Volumes/san/workspace/todo/kalaok/` 下新建 `karaoke` 项目；
2. 编写 `AGENTS.md`，覆盖项目定位、已确认需求、技术方案与 AI Coding 约定；
3. 建立 `docs/` 目录骨架，使后续 AI Coding 的过程与变更记录有明确落点。

## 方案

- 采用单一权威入口：`AGENTS.md` 保存定位、需求、方案与约定，`docs/` 只记录过程与变更，不重复维护副本。
- 记录按改动规模分 L0–L3 四级，避免小改动也要写长文档，同时保证架构变更必有 ADR 与同步设计文档。

## 实现

- `AGENTS.md`：新建。含 0 必读顺序、1 项目定位、2 需求（含明确不做清单）、3 技术方案（Flutter + Rust、kpkg 数据链路、Rust 职责边界、三期分期、风险）、4 AI Coding 开发约定。
- `docs/README.md`：新建。文档索引、记录分级表、命名约定、维护原则。
- `docs/product/`、`docs/design/`、`docs/design/decisions/`、`docs/process/sessions/`：新建目录骨架。
- `docs/process/CHANGELOG.md`：新建，写入初始化条目。
- 本文件：新建，作为首份会话记录示范。

未创建任何应用源码；未修改 `karaoke-gen`。

## 关键决策

- 保留前几轮已确认的全部范围约束：双端功能一致、各自独立使用、不做房间同步、不做手机无线麦。
- 技术栈以用户最新确认的 Flutter + Rust 为准（替代此前方案中的 C++ 内核表述）。
- Rust 通过 `flutter_rust_bridge` 暴露给 Dart；低延迟音频走平台原生插件，不经过 Dart。

## 验证

- 命令：`find /Volumes/san/workspace/todo/kalaok/karaoke -type f | sort`
- 结果：AGENTS.md 与 4 份 docs 文件均已落盘，目录骨架完整。

## 遗留问题

- **二期前必须实测电视型号是否支持蓝牙麦克风输入（HFP/HSP sink 或 BLE Audio）**，否则 TV 端方案不成立。
- `docs/design/kpkg-format.md`、`api.md`、`architecture.md` 尚未建立，待对应模块开始设计时按 L2 流程创建。
- 商用前需解决音源版权问题。
