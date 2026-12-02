# 会话记录索引

每次 L1 及以上级别的 AI Coding 任务在此目录生成一份 `YYYY-MM-DD-<slug>.md`，模板见 `AGENTS.md` 第 4.4 节。

## 已有记录

- `2026-11-30-project-init.md` — 项目初始化与开发约定固化（L1）
- `2026-11-30-adr-proposals.md` — 架构决策点清单（L2）
- `2026-11-30-adr009-decision.md` — ADR-009 决策：采用纯蓝牙路径（L2）
- `2026-11-30-mobile-phase1.md` — 一期手机端主体功能实现（L2）
- `2026-11-30-adr002-frb-migration.md` — ADR-002 决策与 flutter_rust_bridge 桥接迁移（L2）
- `2026-12-01-android-build.md` — Android 工具链迁移与首个可安装 APK 构建（L2）
- `2026-12-01-device-verify.md` — 真机验证与 frb 会话/通道解析两个阻塞缺陷修复（L2）
- `2026-12-01-milestone1-gap-analysis.md` — 里程碑一缺口盘点：入库与演唱闭环还差什么（L1）
- `2026-12-01-packager.md` — 打包器落地：产物目录 → song.kpkg，含时间轴与音高抽取（L2）
- `2026-12-01-real-song-packaging.md` — 真实曲目 `夏婉安 - 退出` 打包与真机演唱：修 Padded/+BV/残留 LRC/八度误判，另发现移动端 prepare 阻塞与时钟漂移（L2）
- `2026-12-01-webdav-import.md` — WebDAV 导入通道：配置页、PROPFIND 列目录、整包下载与错误分类；含 release 包在模拟器上的端到端验证与三个缺陷修复（L2）
- `2026-12-01-vocal-guide.md` — 原唱（导唱）轨：kpkg 双轨化，`(Original)` 选源、AAC 转码与两轨对齐硬校验（L2）
- `2026-12-01-media3-playback.md` — 音频底座换 media3 ExoPlayer：双实例切轨、进度同源、采集时间基、CPU 48%→7~20%；含 exFAT 上 AppleDouble 破坏构建的排查与构建目录迁移（L2）
