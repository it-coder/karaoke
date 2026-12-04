# 2026-12-04 · 补全各子工程 README（本地编译 + 使用手册）

- 级别：L1
- 关联变更：`docs/process/CHANGELOG.md` 2026-12-04 · Added（子工程 README）

## 背景

仓库原有 `mobile/README.md`、`packager/README.md` 信息详实，但结构偏「实现记录 / 踩坑笔记」，缺少新成员和 AI Coding 会话一眼能找到的「本地编译」与「使用手册」入口；`core/`、`scripts/`、`dist/` 及仓库根没有 README，工程导航只能靠 `AGENTS.md`。

## 目标

让每个一级目录都有 README，且每个子工程 README 都包含可直接执行的本地编译步骤和面向使用者的操作手册；不丢失原有技术记录。

## 方案

- 新建仓库根 `README.md` 作为导航总览（子工程表、数据链路、完整构建顺序、两条硬约束、用户视角使用路径）。
- 新建 `core/README.md`、`scripts/README.md`、`dist/README.md`。
- `mobile/README.md`、`packager/README.md` 采用「前置新章节 + 原内容完整保留」的方式改写：新增 `一、本地编译` / `二、使用手册`，原技术笔记原样留在后文。

## 实现

- `README.md`：新建，工程总览与快速上手。
- `core/README.md`：新建，宿主机构建、Android / iOS 交叉编译、frb codegen、`inspect_kpkg` / `bench_hot` 用法、API 表与 `&KpkgSession` 借用约定、验收基线。
- `mobile/README.md`：前置本地编译（环境 / 测试 / APK / codegen）与使用手册（安装导入、WebDAV、曲库、演唱、结果页与作品、当前限制）；原有 500 行技术笔记完整保留。
- `packager/README.md`：前置本地安装（`.deps` / `PYTHON` 覆盖 / 验证）与使用手册入口；原有参数表、输入约定、时间轴推导、自检与验证记录完整保留。补充了 `run.sh` 默认解释器 `python3.12` 可用 `PYTHON=python3` 覆盖这一点。
- `scripts/README.md`：新建，脚本清单、APK 构建环境变量、两条硬约束、样例包、WebDAV 联调、性能复测、真机自检。
- `dist/README.md`：新建，产物命名与生成命令、使用方式；注明该目录被 `.gitignore` 忽略。
- `docs/README.md`：原有索引内容完整、无需改动。

## 关键决策

- 不重排原有 README 的大段技术记录：那些内容包含真机实测数值、踩坑根因与决策依据，重写只会丢失信息；用「前置手册 + 保留原笔记」兼顾可发现性与完整性。
- `dist/` 整体被 `.gitignore` 忽略，仍补一份本地 README 说明产物来源与使用，避免用户误以为这些二进制文件受版本管理。
- README 中的命令均取自现有脚本与 `AGENTS.md`，未发明新的构建路径；明确写出「不要手工拼 `flutter build apk`」。

## 验证

- 命令 / 步骤：逐文件核对 README 中的路径与命令是否与 `AGENTS.md`、`scripts/*.sh`、`packager/run.sh`、`core/examples/*` 一致；检查每个一级目录 README 是否存在。
- 结果：6 个新增 / 更新的 README 齐备；`karaoke/`、`core/`、`mobile/`、`packager/`、`scripts/`、`dist/`、`docs/` 均有 README。未执行完整构建与测试（本次仅文档改动，未改代码）。

## 遗留问题

- 无。
