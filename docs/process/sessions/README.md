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
- `2026-12-03-recording-review.md` — 演唱录音落盘与结束试听（P0 + P0.5）（L2）
- `2026-12-03-offline-mix.md` — 离线混音 P1a：解码 + 对齐 + 相加，输出 WAV（L2）
- `2026-12-03-aac-encode.md` — 离线混音 P1b：WAV → AAC，成品降到 1/7（L2）
- `2026-12-03-device-test.md` — 真机打包测试（荣耀 9X）与 AAC 伪帧修复（L2）
- `2026-12-04-works-p2.md` — 作品化 P2：保存、评级、我的作品（L2）
- `2026-12-04-dual-track.md` — 一条作品两条音轨（P2.1）：保存时不选、回放时切（L2）
- `2026-12-04-readme-documentation.md` — 补全各子工程 README（本地编译 + 使用手册）（L1）
- `2026-12-07-webdav-browse.md` — WebDAV 目录浏览：子目录混排 + 面包屑（L2）
- `2026-12-07-library-s3.md` — S3 曲库管理闭环：搜索 / 封面 / 删除 / 坏包 / 缓存（L2）
- `2026-12-07-cover-source.md` — 封面来源修正：视频标题帧 → 音频内嵌封面（L2）
