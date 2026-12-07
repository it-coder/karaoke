# 变更记录

按时间倒序记录，格式约定见 `AGENTS.md` 第 4.5 节。

## [Unreleased]

### 2026-12-07 · Fixed（封面取错：视频标题帧 → 音频内嵌封面）
- **封面优先取音频内嵌图（ID3 APIC / FLAC PICTURE / MP4 covr）**：`ProbeResult` 新增 `cover_audio`，`_find_cover_audio()` 在候选音频里找第一个带 `attached_pic` 的，`(Original)` 优先、其次按体积降序。真封面只存在于 `(Original).mp3` 的 ID3 里，而旧逻辑只看目录图片，所以永远选不到（影响：`packager/src/karaoke_packager/probe.py`、`audio.py`、`build.py`）
- **视频帧一律不当封面**：`VIDEO_FRAME_HINTS = (title, end, final, karaoke, preview, intro)` 命中即 `-10`，且必须在 `cover`/`album` 加分**之前**判断——`(Title).jpg` 也含 `title`，先加分就排不掉。事故现场：4K 16:9 黑底字幕卡，渲染时字体缺字，两个字全是方框，端侧原样显示成「两张错误图」
- **目录图片只认明确命名**：stem 精确等于 `cover`/`folder`/`front`/`album`/`artwork`，或包含 `cover`/`album`/`artwork`；其余判负分。宁可没有封面，也不要放错图——放错图比缺图更糟，用户会以为曲库坏了
- **任何来源统一转 640px 内 JPEG**：`_cover_scale()` 用 `scale=w='min(640,iw)':h='min(640,ih)':force_original_aspect_ratio=decrease`。**必须显式 `min(640, iw)`**，`scale=640:640` 会把 300×300 源图放大到 640，体积更大还更糊；只缩不裁，1:1 圆角留给端侧 `BoxFit.cover`
- **`cover_stats` 留痕并接进 CLI**：`from_embedded` / `bytes` 进 `--json` 的 `cover` 段，人读输出多一行「封面：音频内嵌 · 26 KB · <源文件>」；转码失败降级原文件直塞，不让一首歌因为图而没封面（影响：`packager/src/karaoke_packager/cli.py`）
- **端侧缩略图补 `cacheWidth`**：包内图现在 ≤640，但历史包还有 4K 原图，按原尺寸解码一张约 33MB（影响：`mobile/lib/features/library/library_page.dart`）
- **真实曲目验证 + `dist` 同步**：`爱一点` 旧包封面字节数与 `(Title).jpg` 完全一致（268910）坐实事故；重打包后 640×640 / 26KB，取自 `(Original).mp3` 内嵌 APIC。模拟器上 泡沫 500×500（源图小于 640 **未被放大**）、爱一点 640×640、退出 640×640，缓存按 size 变化失效并重解；`dist/` 里 泡沫 / 退出 / 爱一点 三个包已换成修正版
- **自检补封面形状校验**：`verify` 读包内 `cover.*` 宽高（JPEG 扫 SOF / PNG 读 IHDR，不引 Pillow），非方图（比例偏离 1:1 >10%）或任一边 >640px 给 warning。16:9 缩完是 640×360，这是「选错图」唯一稳定的机器可判特征——上游把标题帧直接命名成 `cover.jpg` 时，选择规则会「正确地」选中它，只能靠形状发现（影响：`packager/src/karaoke_packager/verify.py`）
- 测试：packager 93 → **98 项**（新夹具 `track_dir_embedded_cover` 复刻泡沫事故；视频帧不当封面、只剩标题帧时干脆不出封面、内嵌封面提取、4K 缩到 640 且 <100KB、非方图被自检点名、方图不误报；旧断言「`(Title).jpg` 就是封面」被纠正）（影响：`packager/tests/`；关联：`ADR-016`、`sessions/2026-12-07-cover-source.md`）

### 2026-12-07 · Changed（S3 曲库管理闭环：搜索 / 封面 / 删除 / 坏包提示 / 列表缓存）
- **`loadAll()` 返回 `LibrarySnapshot { songs, broken }`**：坏包不再静默跳过，带上文件名、体积与人话原因（`missing entry: manifest.json` → 「缺少 manifest.json，不是 kpkg 包」）。顶部横幅「N 个包打不开，已从曲库跳过」，明细里可逐个删除——坏包用户打不开，唯一处置方式就是删掉重下（影响：`data/song_repository.dart`、`features/library/library_page.dart`）
- **元数据缓存 `kpkg/.library.json`**：键为包文件名，值是 `size + mtime + 元数据 + 封面相对路径`；命中就不打开包。判据用 size **和** mtime 两个：重新打包时 song_id 常常不变，而 `adb push` 会保留原 mtime。缓存损坏/字段缺失/版本不认识一律全量重扫并覆盖写，写失败也不报错（缓存是纯优化）
- **封面展示**：Rust 新增 `kpkg::extract_cover` / `api::extract_cover`（frb codegen 重生成绑定），扫目录时把包内 `cover.*` 解到 `kpkg/covers/<song_id>.<ext>`，列表 44px 圆角缩略图；无封面或解压失败退回音符图标，**不**把该歌算成坏包
- **删除歌曲**：长按 → 确认（写明释放体积）→ 删包 + 封面副本 + 缓存条目 + `.imported.json` 映射。顺序是**先删文件再改索引**，与作品相反：曲库索引是从目录派生的，留下孤儿包会让用户再也看不见它
- **搜索**：歌名 + 歌手，大小写不敏感，空格分词全部命中（「周杰伦 东风」可搜到《东风破》）；纯内存过滤不发请求。统计行在「共 N 首 · X MB」与「匹配 M / N 首」间切换，右侧常驻「长按歌曲可删除」
- **`KpkgError::Missing` 改携带 `String`**：`read_json` 原来一律报 `"json entry"`，前端只能显示「缺少 json」。现在报真实条目名（影响：`core/src/kpkg.rs`）
- **抽出共用件**：`core/format.dart`（`formatBytes` / `formatDuration`，曲库与作品同口径）、`data/safe_name.dart`（导入服务 `export` 它，旧调用方不变）、`data/imported_index.dart`（导入服务与曲库删除共用 `.imported.json`）
- 测试：Flutter 149 → **177 项**（`song_repository_test` 新增 14、`library_page_test` 新增 14）；`cargo test` 23 → **25 项**（封面提取 2）
- 模拟器端到端：4 首列出且封面正常 → 搜 `demo` 只剩一首 → 清空恢复 → 长按删 Demo Song（释放 162 KB、统计同步）→ 放入 3 个坏包重启见横幅与明细 → 明细内删一个 → `.library.json` 4 条且封面 mtime 多次重启不变（缓存命中）（影响：文档；关联：`ADR-015`、`sessions/2026-12-07-library-s3.md`）
- **已知限制**：跨目录同名文件仍误标「已在本地」（`.imported.json` 键是远端文件名，未改成相对路径）；首次扫描仍是全量解包（50 首约 650ms）

### 2026-12-07 · Changed（WebDAV 导入页支持进子目录 + 面包屑）
- **`WebDavClient.list({String? path})` 支持目录参数**：`path` 是相对 `baseUrl` 的路径（`流行/周杰伦`），用 `Uri.replace(pathSegments:)` 逐段编码，不用字符串拼接——目录名带空格、`#`、`%` 时拼接会被当成 URL 语法（`#` 之后整段变 fragment，请求打到上一级）。同时拒绝 `..` 越过 `baseUrl`（影响：`data/webdav_client.dart`、`features/library/import_page.dart`）
- **子目录与 kpkg 混排**：目录在前（文件夹图标 + 箭头），文件在后，名字比较忽略大小写；非 `.kpkg` 文件不占行，末尾折成「另有 N 个非 .kpkg 文件未列出」。原来把目录整个滤掉，真实曲库按语言/歌手分文件夹放时列表直接空白，只能回去改设置里的地址——把「浏览」推给配置是设计错位
- **面包屑导航**：`曲库 / 流行 / 周杰伦`，横向滚动、进入深层自动滚到末端；第一级取 baseUrl 最后一段（`/dav/曲库` 显示 `曲库`）。系统返回键在子目录里先退一级（`PopScope`），不直接离开导入页
- **进子目录失败留在原地**：403 只影响那一层，切成整页错误态会把已加载的上一级一起丢掉；改成 SnackBar 提示，列表保持原样。根目录失败才给整页错误态
- **退上一层走内存缓存**：NAS 的 PROPFIND 常在几百毫秒量级，翻进翻出都重拉会让返回键发滞；刷新时才绕过
- **解析基准补尾斜杠**：服务端返回 `x.kpkg` 这种相对 href 时，基准不带斜杠会把 `/dav/曲库/x.kpkg` 解析成 `/dav/x.kpkg`，下载地址直接错
- **「全部导入」改名「导入本目录」**：不递归；FAB 只在当前层有 kpkg 时出现
- 测试：Flutter 139 → **149 项**（`webdav_client_test` +6：中文段编码、混排排序、相对 href、`splitPath` 边界、`..` 不越界、`#` 不被当 fragment；`import_page_test` +4 / 改 1：目录导航、面包屑回退走缓存、进子目录失败留在原地、非 kpkg 折叠、空子目录入口）
- 模拟器端到端验证：根目录混排 → 进两层 → 系统返回退一级 → 面包屑跳根 → 进 `New Songs #1`（空格 + `#`）→ 子目录内下载成功（影响：文档；关联：`sessions/2026-12-07-webdav-browse.md`、`ADR-007`）
- **已知限制**：「已在本地」仍按远端文件名比对、不区分目录，跨目录同名文件会误标

### 2026-12-04 · Added（子工程 README：每个目录都有本地编译与使用手册）
- 新增仓库根 `README.md` 作为工程导航：子工程一览、数据链路、完整构建顺序、工具链默认值、两条硬约束、用户视角使用路径（影响：文档；关联：`sessions/2026-12-04-readme-documentation.md`）
- 新增 `core/README.md`：宿主机构建 / Android + iOS 交叉编译 / frb codegen / `inspect_kpkg` 与 `bench_hot` 用法 / 对外 API 表与 `&KpkgSession` 借用约定（影响：文档）
- 新增 `scripts/README.md`：脚本清单、APK 构建环境变量、APFS 与 ABI 两条硬约束、样例包 / WebDAV / 性能复测 / 真机自检（影响：文档）
- 新增 `dist/README.md`：产物命名与生成命令、导入方式、被 `.gitignore` 忽略的说明（影响：文档）
- `mobile/README.md`、`packager/README.md` 前置「本地编译 / 本地安装 + 使用手册」章节，原有技术记录完整保留；补充 `run.sh` 的 `PYTHON` 覆盖方式（影响：文档）
- 未改任何代码，未重跑构建与测试

### 2026-12-04 · Changed（一条作品两条音轨：保存时不选，回放时切）
- **混音就绪时保存两条音轨**：主音轨是混音成品（`<id>.m4a`），副音轨是现场原声（`<id>-live.wav`）。索引里仍然只有一条记录，新增可选字段 `altAudio` / `altFormat` / `altBytes`（影响：`data/work.dart`、`data/work_repository.dart`、`features/sing/review_sheet.dart`、`features/works/works_page.dart`、`features/sing/sing_page.dart`）
- **为什么不做「保存时二选一」**：保存那一刻用户刚看完分数，注意力在成绩上，而且「混音版 / 现场版」这组词本身需要解释——让他在最没判断力的时候做一个听不懂的选择等于随机。正确的位置是试听时（结果页已经有音源切换），两条都留下才能把决策推迟到他有判断力的时候
- **为什么不拆成两条作品**：一次演唱就是一件事，拆开之后列表里会出现歌名、分数、时间完全相同的两行，用户分不清也删不干净
- **副音轨命名加 `-live` 后缀**：同扩展名时若都用 `<id>.<ext>`，第二次复制会覆盖第一次，最后只剩一条却写着两条
- **`ReviewSheet` 支持静态音轨列表**：新增 `ReviewTrack` 与 `tracks` 参数，作品回放直接给两条；选中态从 `bool _mixed` 改成 `String _selected`——演唱页的音轨列表会随混音完成变长（混音版插到前面），用下标的话用户正在听的那条会悄悄换掉
- **副音轨一律降级、绝不阻断保存**：源文件不存在或复制失败时只存主音轨；`loadAll()` 发现副音轨文件丢了就返回 `withoutAlt()` 的副本。留着「可切换」的假象、点开才发现打不开，比直接少一条更糟
- **总占用改用 `totalBytes`**：只算主音轨会让列表顶部的体积明显小于实际目录大小
- **记录外放录音的根因**：混音版劣于现场版不是编码器问题——麦克风已录到伴奏，叠加干净伴奏形成梳状滤波（5–30ms 声学延迟），固定增益相加还必然削波。详见 `ADR-014` 第 11 条与 `sessions/2026-12-04-dual-track.md`
- 测试：Flutter 129 → **139 项**（`work_repository_test` +5：双音轨存取、删除两条一起删、副音轨缺失降级、副音轨被删后列表降级、老索引兼容；`works_page_test` +2：双音轨副标题与总占用、回放切音轨；`review_sheet_test` +2：静态双音轨切换、单音轨不显示切换）
- **已知代价**：WAV 5.3MB/分钟，一首 4 分钟两条合计约 24MB；削波尚未修，外放时混音版仍劣于现场版

### 2026-12-04 · Added（作品化 P2：唱完能存下来，有评级，有历史）
- **结果页新增「保存作品」**：把这一遍的音频与成绩存进「我的作品」。优先存混音成品（m4a，3 分钟约 2MB），混音失败则降级存现场版 WAV（作品页标明格式）。存完按钮变「已保存」并禁用，一次演唱只对应一份作品（影响：新增 `data/work.dart`、`data/work_repository.dart`、`features/works/works_page.dart`，改动 `result_overlay.dart`、`sing_page.dart`、`library_page.dart`、`review_sheet.dart`）
- **混音生成中禁止保存**：此时只能拿到现场版 WAV，而用户期待的是成品；按钮禁用并显示「混音生成中 45%，完成后才能保存成品」，进度走 `ValueListenableBuilder` 实时更新
- **存储位置是 `documents/works/`，不是 cache**：系统会清 cache，用户主动保存的东西不能被清掉。代价是会一直占空间，所以作品页顶部显示「N 首 · X MB」，删不删由用户决定，不做自动清理
- **元数据走 `index.json`，不扫目录**：音频文件本身不带元数据，往 m4a 塞歌名要改封装器；分数、评级、唱了几句只存在于内存里。索引只存**文件名**不存绝对路径——应用私有目录的绝对路径会在重装/升级后变化
- **索引原子写 + 写操作串行化**：`index.json.tmp` → rename，进程被杀不会丢掉整张列表；「读-改-写」串成一条链，连点两下「保存」不会互相覆盖
- **保存是复制不是移动**：源文件在 cache 里归演唱页管（重唱、退出都删），挪走会让清理逻辑与试听指向不存在的路径
- **评级 S/A/B/C/D**：≥90/80/70/60，阈值与 `ResultSummary.commentFor` 的分档对齐，避免「90 分评 S 但文案说唱得不错」。未计分显示破折号——它不是 D 级，是"没测"
- **删除先改索引再删文件**：反过来一旦写索引失败会留下"索引有、文件没有"的死条目；这个顺序最多留一个孤儿文件
- **坏数据一律降级**：索引损坏 → 复制 `.bad` 留档当空列表；单条缺字段 → 跳过该条；音频文件不存在 → 不列出；`grade` 缺失 → 按分数补算
- **我的作品页**：列表（等级徽章 / 歌名 / 歌手 · 时长 · 格式 · 时间 / 分数）、点击回放（复用试听面板，标题换成歌名）、左滑删除带确认框、空态说明怎么产生作品
- 测试：Flutter 103 → **129 项**（`work_repository_test` 11：复制保留源文件、并发保存、删除顺序、坏索引留档、坏条目跳过、幽灵文件不列出；`works_page_test` 10：三个格式化纯函数、空态、列表、未计分破折号、点开回放、滑动删除确认；`result_overlay_test` +5：保存按钮五态）
- **踩到的测试坑**：`testWidgets` 跑在 FakeAsync 里，`dart:io` 的完成回调不会被推进，读真实磁盘的页面会永远停在 loading（`pumpAndSettle` 直接超时）。所以 `WorksPage` 留了 `loader` 注入口，磁盘语义交给数据层的真实文件测试

### 2026-12-03 · Fixed（真机 AAC 成品开头有个 2 字节伪帧）
- **症状**：模拟器上一切正常，装到真机（荣耀 9X / 麒麟 810 / Android 10）后成品能播，但 `ffmpeg` 解码到第一帧就报 `Input buffer exhausted before END element found`，最后一包 `Invalid data found`。同时成品时长比源长 18ms
- **根因**：华为的硬件 AAC 编码器会额外输出一个 `BUFFER_FLAG_CODEC_CONFIG` 样本（AudioSpecificConfig，2 字节），而模拟器的软件编码器不吐。`AacEncoder` 只看 `info.size > 0` 就写进 muxer，于是 mdat 里多了一条 2 字节的"帧"——解码器读到它必报错，它还白占 1024 帧的时长（23ms）（影响：`mobile/android/.../AacEncoder.kt`）
- **改法**：写样本前跳过 `BUFFER_FLAG_CODEC_CONFIG`（配置数据已由 `addTrack(outputFormat)` 写进 `csd-0`，这也是 `MediaMuxer` 文档的明确要求）
- **验证**：真机重跑自检，样本数 130 → 129、最小样本 2B → **278B**、时长误差 18ms → **5ms**；`ffmpeg` 完整解码零警告、解出 172 帧、220Hz/660Hz 能量差仍是 3.2dB（= `20·log10(0.7)`）
- **自检加断言**：`EncoderSelfTest` 遍历样本报 `minSample`，小于 100B 直接判失败——这类"某个设备特有样本"只有设备侧自检能抓住，JVM 单测和模拟器都看不到
- **记录**：`leadingSilence` 仍是 **46ms**，那是编码器真实的 priming（约 2112 样本），与伪帧无关

### 2026-12-03 · Changed（离线混音 P1b：成品从 WAV 改压成 m4a，体积降到 1/7）
- **混音成品改为 AAC-LC 单声道 96kbps 的 `.m4a`**：一首 3 分钟的歌从约 16MB 降到约 2MB（影响：新增 `AacEncoder.kt`、`AacFeed.kt`、`WavReader.kt`、`OfflineMixer.kt`、`KaraokeAudioPlugin.kt`、`audio_service.dart`、`sing_page.dart`、`review_sheet.dart`）
- **分两遍而不是边混边编**：先按原逻辑混出临时 WAV，再整体编码，成功后删源。混音那段是能单测的纯运算，编码那段只能真机跑——分开之后前者出错单测能抓，后者出错退回 WAV 照常能听
- **编码失败必须降级，不能报错**：`MediaCodec` 配错是静默失败（文件能生成但时长不对），所以编完回读容器时长，与源差超 200ms 就删产物抛异常；`OfflineMixer` 接住后返回 WAV（`format=wav`），面板照常能听，只提示"本次未压缩"。老设备没有 AAC 编码器时也走这条路
- **`WavReader` 抽出共用**：混音循环与编码器都按块读同一个 WAV，`read` 的"不保证读满"语义用真实文件锁住（任意块大小读出的序列必须与整块一致）
- **`AacFeed` 承接易错的算术**：帧→微秒时间戳（整数运算，避免逐块漂移）、一次读多少帧、输入缓冲能放多少帧（容量算出 0 会让喂数据的循环空转）
- **面板区分两种成品**：`MixState.format` 为 `wav` 时说明"未能压成 AAC、体积偏大"，避免用户把降级当成失败
- **真机验证（模拟器 arm64 / Android 16）**：新增 debug-only 的 `EncoderSelfTest`，用 `app_process` 把 APK 当 classpath 直接跑，绕开 UI——3s 正弦 264KB → **40KB**（95.9kbps，ffprobe 确认）；4s 端到端（AAC 伴奏解码 + 相加 + 编码）1.5s 完成、产物 52KB；用 220Hz 当伴奏 / 660Hz 当人声，带通测能量差 **3.1dB**，与 `20·log10(0.7)` 完全对上，证明增益与两轨混音都真的生效
- **已知偏差**：AAC 编码器 priming 让成品开头多 **46ms 静音**（ffmpeg 独立测得 46.5ms），末尾再约 19ms 末块对齐。只听录音不可闻，P2 做视频作品时要按 edit list 抵消
- 测试：Kotlin 22 → **41 项**（`WavReaderTest` 5、`AacFeedTest` 7、`OfflineMixerTest` 7：编码成功删临时 WAV、编码失败退回 WAV 且成品可听、混音/编码两阶段取消都清场、进度覆盖两段）、Flutter 102 → **103 项**（`review_sheet_test` +1：降级时说明未压缩且不报"失败"）

### 2026-12-03 · Added（离线混音 P1a：唱完能听「人声 + 伴奏」）
- **收尾后自动起混音**：`stopCapture` 之后在原生后台线程把录音与伴奏合成为一条成品，结果页先出分、混好后再把试听面板的「混音版」点亮（影响：`KaraokeAudioPlugin.kt`、新增 `OfflineMixer.kt`、`PcmMixer.kt`、`sing_page.dart`、`review_sheet.dart`）
- **解码链路**：`MediaExtractor` → `MediaCodec` 解伴奏；输出可能是 48k 立体声，先降混（各声道**平均**，不是只取左声道——伴奏的贝斯和和声经常偏在一边）再线性插值重采样到 44.1k。重采样器**有状态**，块边界延续相位，否则每 1024 帧咔一下
- **对齐规则**：以**录音长度**为基准，一次读一块人声、再读等长伴奏。录音本来就是按歌曲时间轴稀疏写的，两条时间轴天然同步，不需要时间戳插值；伴奏短了尾部按静音，长了直接截断
- **混音参数**：人声 1.0 / 伴奏 0.7，Float 相加后硬限幅到 16bit。不做整体归一化（要扫两遍才知道峰值，而混音是边解边写）
- **事件带 token**：`mixProgress` / `mixDone` 由原生反向推到 Dart，带自增 token；重唱之后上一遍的迟到结果会被丢弃，不会把旧成品当成新一遍的
- **可测性**：`PcmMixer`（降混 / 重采样 / 相加）与 `MixEngine`（分块读写循环）只用 `java.io` 与数学，不碰 Android API。新增 Kotlin 单测 **17 项**（`PcmMixerTest` 11 + `MixEngineTest` 6，含「分块与整块结果一致」「短读补零」「超幅夹边界」「取消删半成品」）
- **输出是 WAV 不是 m4a**：`MediaCodec` + `MediaMuxer` 配错是静默失败（文件能生成但时长不对），而本机 `flutter build` 被文件策略拦住（flutter 要重写 SDK 缓存里的 `engine.stamp`），验不了真机。先把能算错的部分做实，编码留 P1b。代价是一首 3 分钟约 16MB 缓存，与录音同量级
- 测试：Flutter 95 → **102 项**（`audio_service_test` +3、`review_sheet_test` +4：混音就绪默认播成品、进行中显示进度、打开后完成不打断现场版、失败提示）、Kotlin 5 → **22 项**

### 2026-12-03 · Fixed（结果页没盖住底部控制区）
- **症状**：唱完出分后，结果层只铺在歌词区里，底部「伴唱 / 结束」还露在外面——用户能点到已经失效的开关，视觉上也像"没唱完"（影响：`mobile/lib/features/sing/sing_page.dart`）
- **改法**：结果层从歌词区的 `Stack` 提到页面级 `Stack`，`Positioned.fill` 连表头、进度条、控制区一起盖住；外层 `GestureDetector(behavior: opaque)` 吃掉下层点击，避免误触。内容包 `SafeArea` + `SingleChildScrollView`，矮屏 / 横屏不再溢出
- **顺带**：表头被盖住后看不出是哪首，结果页顶部补回歌名；三种收尾文案（未计分 / 未评分 / 正常出分）抽成 `ResultSummary.from`，结果层独立为 `result_overlay.dart`，`sing_page` 只负责算分和传回调
- 测试：Flutter 87 → **95 项**（`result_overlay_test` 8 项：三态文案、评价分档、整页尺寸、点击不穿透、无录音时隐藏「回放」、小屏不溢出、重唱 / 返回回调）

### 2026-12-03 · Added（演唱录音落盘 + 结束试听，ADR-013）
- **采集线程直接落盘 WAV**（44.1kHz / 单声道 / 16bit），不再"只取一个采样点就丢弃"（影响：`android/.../KaraokeAudioPlugin.kt`、新增 `WavLayout.kt`）
- **按歌曲时间轴稀疏写**：文件按整首时长预分配，写偏移 = `44 + (歌曲位置 × 44.1 + 已采帧数) × 2`。暂停 / 续播 / 中途起录 / 跳转只换基准，文件里不会留接缝，也不需要事后拼接
- **起录点后移到真正开唱**：设备在倒数前已热机（`startCapture`），但文件在伴奏起播时才建（`beginRecording`）——倒数期间录到的是环境声，不该进成品
- **暂停停写**：新增 `setCapturePaused`，暂停时设备照读、数据不落盘；续播 `resetCapture` 同时恢复写入
- **收尾截断**：按最大已写位置重写 WAV 头并截断，提前结束不会在回放里拖几十秒静音；落盘失败不打断演唱，结果页自动隐藏「回放」并提示
- **试听**：结果页新增「回放录音」→ `review_sheet.dart` 底部面板，独立的第三个 ExoPlayer 实例，100ms 轮询进度，支持播放/暂停/拖动，面板注明"现场录音、未与伴奏混音"
- **文件生命周期跟页面走**：`cacheDir/recordings/rec_<ts>.wav`，重唱前删上一遍，离开页面即删（不持久化，P2 才做作品）
- **验证**：模拟器实跑——唱 37 秒结束，回放总长 **0:37**；重唱后「唱 8s → 暂停 3s → 继续 5s → 结束」回放总长 **0:22**（暂停没有拉长文件，证明确实停写且基准重置正确）；进度 0:02→0:06 实时推进
- 测试：Flutter 77 → **87 项**（`audio_service_test` 4 + `review_sheet_test` 6）、Kotlin 新增 **5 项**（`WavLayoutTest`，偏移/头字段/负值夹取）；`flutter analyze` 0 error/warning

### 2026-12-02 · Fixed（WebDAV 导入空列表说不清原因）
- **症状**：接坚果云后导入页显示"远端目录里没有 .kpkg"，用户无法判断是目录空、地址填到了上一级、还是文件名被改了后缀（影响：`mobile/lib/features/library/import_page.dart`）
- **原因**：页面把远端条目 `where(isKpkg)` 之后才存进 state，非 kpkg 条目全部丢弃，空态只剩一句结论，没有任何可自查的信息；另外 `Depth: 1` 只列当前层，kpkg 在子目录时必然为空却毫无提示
- **改法**：保留全量 `_remoteEntries`，空态按实际情况分支——`0 项` → "远端目录是空的"；`只有子目录` → 列出子目录名并**直接拼出应该填的地址**（`<base>/<子目录>`）；`后缀不对`（名字含 kpkg 但不以 `.kpkg` 结尾）→ 单独点名；其余列出实际文件名。`_MessageState` 外套 `SingleChildScrollView` 防小屏溢出
- **验证**：导入页测试 4 → 7 项（三种空态各一条），全量 77 项通过；模拟器接入真实坚果云，空态准确报出"13 项、13 个子目录：TV/ coin/ dist/ 等"

### 2026-12-02 · Performance（演唱页绘制：build −61%、span p95 −44%）
- **根因是 `shouldRepaint` 每帧恒真**：`_LyricsPainter` 用 `oldDelegate.state != state` 比较，而 `RenderState` 是普通类没有 `==`，引用比较必然不等 —— 60fps 的扫光变成每秒 60 次「重画 14 行 + 全屏 `ShaderMask` 的一次 `saveLayer`」（影响：`mobile/lib/features/sing/lyrics_view.dart`）
- **改成只订阅不重建**：`LyricsView` 入参从 `state: RenderState` 换成 `render: ValueListenable<RenderState>`，当前层 painter 走 `CustomPainter(repaint: ...)`。扫光推进时 widget 树一帧都不重建，只有换句才 `setState`（build p50 0.56 → **0.22ms**）
- **拆成两层画布，当前层收缩到一行高**：静态层（除当前句外所有行）只在换句时重绘；当前层 `Positioned(top: slot.top - 20, height: 98)` 后再套 `RepaintBoundary`。**这一步不能省**——第一版让当前层铺满整个歌词区，虽然只画一行字，但每帧仍要重新光栅化整块离屏 surface，实测 raster 从 2.39 反涨到 4.59ms
- **边缘渐隐从整屏 `ShaderMask` 改为按行算 alpha**（`edgeFadeFor`），省掉每帧一次全屏离屏合成；只有真落在渐隐带的两三行才走局部 `saveLayer`
- **排版缓存键从字符串改成行索引**：原来 `'$text\0$fontSize\0$color…'` 每帧给每个字拼一次插值串（每秒上万次分配），现在 `_TextCache` 按行索引、`_StyleCache` 按 distance、`_slotsFor` 按 (行数,锚点,高度) 缓存，零字符串；顺带解决了旧缓存上限 800 且切歌不清导致的 TextPainter 累积
- **实测**（模拟器 1080×2400 / release / 同曲目同 30 秒）：build p50 0.56→0.22、p95 1.03→0.61；raster p50 2.39→2.40（持平，省掉的是另外 13 行）；raster p95 7.26→4.61；span p95 11.88→6.64；jank 0.61%→0.48%
- **新增性能测量工具**：`mobile/lib/services/perf_probe.dart`（`PERF_LOG=true` 时用 `FrameTiming` 采 UI/raster 耗时，正式包零开销）、`scripts/perf_run.sh`（一键装机+演唱+汇总）、`core/examples/bench_hot.rs`（Rust 微基准）。`build_apk.sh` 支持 `FLUTTER_ARGS` / `SUFFIX` 出探针包。**`dumpsys gfxinfo` 在 Flutter 上恒为 0 帧，不能当指标**
- **Rust 行定位改二分**：`active_line_index` / `active_word_index` 从线性扫描换成二分（9.3 → 4.5 ns/次），为的是歌词行数增长时不悄悄变慢；新增 `binary_search_matches_linear_scan` 用 3300 个位置与线性结果逐点对齐
- **顺带**：`KaraokeBridge._toInfoJson` 不再展开 timeline/pitch（无人读，但每次开歌都把 42 行/337 词包成 Map 常驻内存）；曲库扫描从串行改有界并发（4），加载时间不再线性叠加
- **修一个测试抓到的真 bug**：换歌时清了 `_slots` 却漏清缓存键，下一次 `_slotsFor` 命中「参数没变」直接返回空列表 → 整首歌不显示歌词。抽 `_resetSlots()` 一起清
- 测试：Flutter 70 → **74 项**、Rust 22 → **23 项**（关联：`sessions/2026-12-02-perf-tuning.md`）

### 2026-12-02 · Changed（演唱页表头：显示歌名与原唱者，底色不再是纯黑）
- 表头从「居中一行歌名」改成左对齐两行：**歌名（17 号 w600）** + 一枚金色小标签 `原唱` + **歌手名**（`SongInfo.artist`，缺失时退化为「未知歌手」）。原来只有歌名，伴奏一响就不知道在唱谁的版本（影响：`mobile/lib/features/sing/sing_page.dart`）
- 表头底色从透明色块换成 `白色 5.5%` 叠加 + `9%` 分隔线，靠明度差和下方歌词区分开；整页背景换成靛蓝→近黑的竖向渐变（`#1E2334 → #151926 → #0E1018`），顶部不再是一块死黑
- 结果浮层原本是平涂 `#10121A`，在渐变页面上会留下一道接缝，改成同色系渐变收尾
- 模拟器验证：表头在任何演唱阶段都可读，歌词不会滑到表头下方（表头是独立的 Column 子节点，不是悬浮层）；结果页无缝

### 2026-12-02 · Changed（原唱开关从顶栏移到主按钮左侧）
- 演唱页的「原唱 / 伴唱」从分数行右侧挪到播放键左边，控件形状与右侧「结束」对齐（26 号图标 + 11 号小字），形成 `[原唱] [播放] [结束]` 的对称布局；开原唱时整块转金色。顶栏分数区因此恢复整行宽度（影响：`mobile/lib/features/sing/sing_page.dart`；模拟器验证：切到原唱后图标与文字转金、顶部出现「跟唱模式」提示条、切轨后歌词继续推进）
- 无原唱轨的包仍保留 72dp 占位，主按钮不会因少一个控件而偏移

### 2026-12-02 · Changed（歌词区铺满屏幕：从固定 3 行到 14 行，当前句放大，唱过的一直金色）
- **排版从"固定三行"改成"以当前句为锚点向外铺满"**：原来只画「上/当前/下」三行、行高 76px，屏幕上下大半空着；现在按可用高度算行数，当前句顶在 33% 处，向上向下各铺到边界。手机上单屏 **14 行**（平板/TV 自然更多）。字号分档 `34 / 24 / 20`，当前句接近相邻行的 1.5 倍（影响：`mobile/lib/features/sing/lyrics_view.dart`）
- **唱过的句子全部保持金色**：之前只有正在扫光的那个字是金色，本行前面已唱的字和唱完的整句立刻掉回 `white24`；现在已唱句金色（按距离 0.90→0.55 缓降）、当前行已唱的字也金色、未唱句低透明白（0.42→0.13）。顶部/底部加 8% 渐隐，密集歌词滚到边缘不硬切
- **修掉行间气口闪回第一句**：`lineIndex` 在 LRC 行末到下一句起点（默认 60ms）会变 `null`，旧代码 `center = lineIndex ?? 0` 会让整块歌词每句之间闪一下第一句。改成 `StatefulWidget` 记住最近命中的行作锚点；新增 `runId`，重唱时把锚点回收到第一句
- **CustomPaint 补 `ClipRect`**：默认不裁剪，靠边的行会直接画到进度条上（实测第一行压在 0:41 的时间轴上）
- 超宽行按可用宽度的 92% 等比缩字号（下限 12 号），长句不再被裁
- 测试：移动端 65 → **70 项**（新增 5 项排版算例：≥10 行、高度越大行越多、首尾不越界、全部落在可视区、空歌词不产出）（关联：`sessions/2026-12-02-lyrics-layout-density.md`）
- 已知限制：前奏阶段（尚无已唱句）上方仍留约 1/3 空白；未做长句自动换行；`translation` 字段未展示

### 2026-12-02 · Fixed（词轴整首晚 3 秒：在打包期自动对齐，源头解决）
- **根因：LRC 的时间零点归的是转录用的那条音频，不是打包用的音频。** `karaoke-gen` 的转录器读 `(Padded)` 版（片头带 3 秒「3…2…1…」倒数画面），打包选的伴奏/原唱是正常版，于是整份词轴平移 **3000ms**：伴奏唱到「结局」，屏幕才亮「从靠近」。之前查不出来是因为 `verify.py` 只校验结构（时长一致、词不重叠），「晚 3 秒」和「完全正确」在这些检查上表现一模一样（影响：`packager/src/karaoke_packager/align.py`、`build.py`、`verify.py`）
- **打包期自动反推偏移**（ADR-012）：从 `lead_vocals` 的逐帧 YIN 取**发声段起点**（先填平 ≤60ms 短空洞），对 ±5000ms/10ms 的候选偏移算「句首能否紧贴起唱点」的平均截断距离，平滑取粗峰后回原始曲线精修；只有 `|X| ≥ 120ms`、代价改善 ≥ 25%、命中句数不下降、且不落搜索边界才采纳。采纳后整份 timeline（行 + 词）一起平移，写入 `manifest.lyrics_offset_ms` 留痕
- **判据不能用「最近音符」**：音符密度 2.4 个/秒，任意偏移下覆盖率都是 81–84%，目标函数退化成平原。实测用发声段起点后，偏移 0 时 38/42 命中（中位 −28ms、IQR [−118,+97]），−3000 时 **42/42 命中（中位 +2ms、IQR [−53,+57]）**
- **剔除 `3…2…1…` 装饰行**：文本匹配 `^[\d\s.。…]+$` **且**该行区间发声帧占比 ≤10%（音频里确实没人唱）。第二个条件避免误伤「1234」「365 天」。这类行留着不只是难看——它会把对齐算法拽向 0，也会给按行评分多埋一个必然 0 分的行
- **自检新增「词轴与音频同源」门禁**：用 `score.json` 的逐帧发声标记统计句首命中率与距离中位，命中率 <40% **且**中位 >150ms 判 error。实测未对齐 25%/362ms、对齐后 70%/12ms，两个指标都拉开数倍，只在都差时报错以免误伤「一行从长音中间开始」
- `score.py` 把音高越界的帧压成「未发声」（YIN 会在分离残留的低频嗡鸣上锁到 MIDI 1.3 这种荒唐值），新增 `out_of_range_frames` 计数；`verify` 的 `ALIGN_WARN_SHARE` 同时放宽到 45%，避免真实对齐的包被误报
- **真实事故包端到端复跑**：重建产物目录（音频 + 未对齐 LRC + stem）走新流水线，自动得出 **−3030ms**（真值 −3000，差 30ms 源自近似 stem 的起音抖动），句首距离中位 2ms，自动剔掉 `3... 2... 1...`，首句 17830 → 14830ms，自检零 error 零 warning；`--no-align` 时同一个包被自检直接判 error，门禁有效
- 测试：打包器 81 → **93 项**（新增 9 项对齐单测 + 3 项端到端：晚 3 秒的包被自动纠正、已对齐的包不被"优化"出偏移、关掉对齐时自检必须拦下）
- 已知限制：对齐依赖 `lead_vocals`，无 stem 时只能 warning 说明「未做词轴对齐校验」；残余误差约 30ms（20ms 帧栅格 + stem 起音抖动）；**不修上游**——正确做法是转录与 stem 分离用同一条音频

### 2026-12-02 · Added（评分参考数据先落包，评分放到最后做）
- **kpkg 新增可选 `score.json`**（ADR-011）：逐帧参考音高（MIDI×100，0=未发声）+ 逐帧参考能量（整数 dBFS，-96=静音）+ 逐行/逐词发声锚点（`voiced_ratio` / `onset_ms` / `voiced_ms`）。`manifest.files.score` 为可选字段，`schema_version` 仍为 1。3 分钟曲目原始 98KB / 包内 deflate 后 **24KB**（占 19.5MB 包的 0.12%），打包耗时不变（复用 `pitch.json` 那次 YIN 分析）
- **只存客观测量，不存评分策略**：容差、权重、难度、调性判定都留给 ADR-006，不进包——否则每次调参都要重打全部曲目。端侧目前**只解析不使用**，`score()` 口径未变（影响：`packager/`、`core/`、`docs/design/`；关联：`sessions/2026-12-02-scoring-reference-data.md`、ADR-011）
- `pitch.py` 的 `_fix_octave_jumps` 改为 `_octave_shifts`（返回每帧的半音平移量）：同一组修正同时作用于量化音符与音分曲线，避免出现「音符是 C4、曲线是 C5」；`F0Track` 增带 `rms`，`PitchExtraction` 增 `frames`
- `PitchFrames` 铺成覆盖全曲的矩形栅格（`frame_offset_ms=32` 起、20ms 步长），人声 stem 截尾时按静音补齐并统计 `tail_padded_frames`（>100ms 出 warning），端侧取帧只有 `(t - offset) / frame_ms` 一种情况
- `verify.py` 新增 score 一致性校验：数组长度 == `frame_count`、帧栅格 20ms、音高/能量不越界、`phrases` 与歌词行数一致且逐行区间对得上、逐词不越行
- `inspect_kpkg` 打印评分参考摘要（帧数 / 发声帧占比 / 首个有声句的起唱偏移 / 某时刻的 `pitch`+`energy`）
- 测试：打包器 70 → **81 项**，core 15 → **22 项**；旧包 `dist/tuichu-002.kpkg` 复验通过（仅多一条"无 score.json"warning），确认向后兼容

### 2026-12-01 · Changed（音频底座换 media3 ExoPlayer，阶段 2）
- **`KaraokeAudioPlugin` 从 `MediaPlayer` 换成 media3 ExoPlayer 双实例**（ADR-005 补记）：伴奏与原唱各一个实例，`load()` 时一起 `prepare()`（异步），切轨只做「取 `currentPosition` → 暂停旧实例 → 对方 `seekTo` → 播放」，不重新解码、不用 `setVolume(0)`。模拟器 release 包实测：点播放 **<1s** 出声（旧实现冻结主线程约 12 秒）、切原唱后扫光字符继续前进无回跳、双向切换正常、退出页面两实例 `release` 重进重新 `Init`（影响：`mobile/android/app/src/main/kotlin/com/karaoke/app/KaraokeAudioPlugin.kt`、`app/build.gradle.kts`）
- **删掉 `_positionMs += 16` 自增时钟**（P0-5）：新增 `PlaybackClock`，以播放器 `currentPosition` 为唯一权威源，锚点 + 本地单调时钟外推 + 每 200ms 校正（偏差 <80ms 不重置以免高亮回跳）。纯逻辑 9 项单测覆盖（影响：`mobile/lib/services/playback_clock.dart`、`sing_page.dart`）
- **采集时间基改到歌曲轴**（S4-07）：`startMicrophone` → `startCapture(songPositionMs)`，采样时间戳 = 起录点 + 帧数换算时长；1 分半处起录仍能正常出分（旧实现整体错位）
- **渲染不再整页 `setState`**（S4-17）：16ms ticker 只写两个 `ValueNotifier`，重建面收窄到 `LyricsView` / `ScorePanel`；播放中进程 CPU **48% → 7~20%**
- **演唱页出现原唱开关**（S4-19）：包里 `files.vocal` 存在时显示，切轨零重解码；无原唱轨的旧包自动隐藏（已实测）
- `setSpeed` 接到 `PlaybackParameters(speed, pitch=1.0f)`（S4-06 代码通路），变速不变调由 ExoPlayer 内置 Sonic 保证，**未做主观听测**
- 移动端测试 40 → **49 项**

### 2026-12-01 · Fixed（构建必须走脚本，别直接 flutter build）
- **直接 `flutter build apk` 会同时踩两个坑**，本轮排查记录在案：① 仓库在 exFAT 卷上，macOS 给每个新建文件生成 `._*`（AppleDouble），javac 产物旁的 `._Xxx.class` 会被打进 jar 并被 Kotlin 的 ASM 快照读取而抛 `IllegalArgumentException (no error message)`，AGP 资源合并则把 `._drawable-v21` 当目录；② Flutter Gradle 插件会覆盖 `abiFilters`，不带 `-Pdisable-abi-filtering=true` 时 APK 从 19.4MB 涨到 **52.5MB**（多出三个 ABI 的引擎库）。`scripts/build_apk.sh` 本来就把这两件事都处理了（rsync 到 APFS + 该参数），文档补上"不要绕过它"（影响：`mobile/README.md`、`docs/process/sessions/2026-12-01-media3-playback.md`）
- 改过 `core/` 后忘记重跑 `./scripts/build_android.sh` 会让应用卡在启动页，日志是 `Bad state: Content hash on Dart side (...) is different from Rust side (...)`——frb 的 sanity check，不是播放器问题
- `test/` 下的 `._*` 会让 `flutter test` 把元数据当测试源码读而整体失败（`Failed to decode data using encoding 'utf-8'`），已清理并记入 README

### 2026-12-01 · Added（原唱 / 导唱轨，阶段 1 数据侧）
- **kpkg 新增可选原唱轨 `vocal.m4a`**（ADR-010）：上游 `(Original)` 成品混音转 AAC-LC 192k、采样率跟随伴奏；`manifest.files.vocal` 是可选字段，`schema_version` 保持 1（老客户端忽略、新客户端读到 `null` 即隐藏开关）。真实曲目「夏婉安 - 退出」重打包 15.3MB → **19.5MB**，原唱轨与伴奏时长差 **0ms**、能量包络互相关偏移 **0 帧**（影响：`packager/`、`core/`、`docs/design/`；关联：`sessions/2026-12-01-vocal-guide.md`、ADR-010）
- 打包器新增原唱源探测：`(Original)` 无损 > `(Original)` 有损 > `instrumental + lead_vocals` 现场混音（`amix normalize=0`，否则人声被压掉一半）；`(Padded)` 与 `(With Vocals)` 导出一律排除。**与 pitch 用的纯人声 stem 严格分离**——把纯人声当原唱播，切过去只剩清唱
- 打包自检新增两轨时长对齐校验：相差 > **100ms** 直接 error，挡的是上游 `(Padded)` 多 3 秒那类错位
- core 新增 `extract_vocal` 与 `KpkgInfo.vocal_bytes`，提取逻辑泛化为 `extract_entry`；打开包改用 ZIP 中央目录的 `size()` 拿字节数，不再为报个数字把 15MB 伴奏整段读进内存
- 测试：打包器 56 → **70 项**，core 11 → **15 项**；`inspect_kpkg` 输出新增原唱轨一行

### 2026-12-01 · Verified（WebDAV 在 release 包上端到端跑通）
- **第一次证明 release 包能自己装歌**：模拟器 `medium_phone`（Android 16 / arm64）+ 本地 WebDAV（`adb reverse tcp:8099`）走完「配置 → 连接 → 列目录 → 下载 15.3MB → 落盘 → 曲库出现 → 演唱页逐字高亮」，全程无 adb push、无电脑。M1 P0-1 达成（影响：docs/product/milestone-1.md；关联：`sessions/2026-12-01-webdav-import.md`）
- 实测确认：下载后曲库立即出现「退出 / 夏婉安 / 3:03」；播放 22s 后歌词高亮推进到「没想偏偏也轮到了我和你」

### 2026-12-01 · Fixed（端到端验证中暴露）
- **重进导入页后"已在本地"全部消失**：落盘名是 `<song_id>.kpkg`、远端名是 `tuichu-001.kpkg`，原实现只比文件名且映射只存在内存里，离开页面即丢，用户会反复重下十几 MB。新增 `kpkg/.imported.json` 记「远端名 → song_id」，跨会话可识别；索引损坏或指向的文件已删时安全降级（影响：mobile/lib/data/song_import_service.dart）
- **"0 个条目"是假信息**：`testConnection` 用 `Depth=0` 只回目录自身，条目数恒为 0，真实是 5 个文件。改 `Depth=1`，文案分三档：`目录为空` / `N 个条目，但没有 .kpkg`（地址填到上一级）/ `N 首可导入`（影响：mobile/lib/data/webdav_client.dart）
- **播放按钮图标永不变化**：`_controlButton(Icons.play_arrow, '播放/暂停', ...)` 硬编码，点播放后仍是三角。改为 `_isPlaying ? pause : play_arrow` 且标签同步切换
- **点播放后 UI 无反馈**：原 `_togglePlay` 先 `await` 原生 `prepare()` 再 `setState`，而 `prepare()` 是主线程同步解码（15.7MB FLAC 真机约 12 秒），这期间按钮与歌词完全不动，表现为"点了没反应"。改为先 `setState` 再 `await`，失败回退演示模式（影响：mobile/lib/features/sing/sing_page.dart）
- 移动端测试 31 → **40 项**（新增连接测试三档断言、索引跨会话/损坏/文件被删三项）

### 2026-12-01 · Added（WebDAV 导入）
- **应用内 WebDAV 导入通道**（ADR-007 落地）：设置页配置地址/账号/密码 + Depth=1 连通性测试；导入页 PROPFIND 列 `*.kpkg`、单首/全部下载、进度条、失败分类与"去设置"跳转；曲库页加入口与空态引导。至此"上传到应用"成为产品能力，不再依赖 `adb push`（影响：mobile/lib/data、mobile/lib/features、docs/product；关联：`sessions/2026-12-01-webdav-import.md`）
- 新增 `scripts/dev/webdav_server.py`：标准库实现的最小 WebDAV 联调服务（OPTIONS/PROPFIND/GET/HEAD + Basic 认证 + `--fail` 模拟错误码），无第三方依赖
- **`AndroidManifest.xml` 补 `INTERNET` 权限**：Flutter 模板只在 debug/profile 的 Manifest 里有，release 包缺失时导入永远失败且无任何提示；同时加 `usesCleartextTraffic="true"` 支持家庭 NAS 的 http
- 移动端新增 28 项测试（总计 31）：用真实 `HttpServer` 验证 multistatus 三种命名空间前缀、中文名解码、Basic 头、401/403/404/405/500/断网分类、下载内容与进度单调性、HTML 响应拒绝、URL 归一化；导入侧覆盖同 `song_id` 覆盖回滚、探测失败不污染曲库、`.part` 清理

### 2026-12-01 · Fixed（WebDAV 实现中暴露）
- **普通网页返回 207 且是合法 XML 会被当成空目录**：只校验状态码会得到"连接成功、0 个条目"；改为校验根元素必须是 `multistatus`
- **`Uri.path` 保留百分号编码**：中文文件名必须走 `pathSegments`，否则去重与显示都会错
- **下载进度会被 gzip 骗**：服务器压缩时 `content-length` 是压缩后长度，进度提前到 100% 后卡住；下载显式 `Accept-Encoding: identity`

### 2026-12-01 · Fixed（真实产物暴露）
- **`(Padded)` 伴奏被当作候选**：实测比原始伴奏长整 3 秒（183.409s → 186.409s，视频片头留白），选中则整首词轴晚 3 秒；改为默认排除，只能 `--instrumental` 显式指定
- **`+BV` 未被识别为带伴唱**：`--selection with-backing` 找不到候选并静默退回 clean；标记集合补 `+bv`
- **纯净版默认选择被打反**：上游纯净版叫 `(Instrumental <model>).flac`、**没有 `clean` 字样**，旧打分让它与 `+BV` 同分。改为「无伴唱标记即纯净版」
- **根目录残留旧 `.lrc`**：真实产物里 `lyrics/` 与根目录两份 `.lrc` 内容完全不同（旧版是别的歌），旧打分只差 2 分靠目录顺序定胜负；`lyrics/` 权重 2→6，命中多个时比对内容并点名警告
- **YIN 八度误判**：真实曲目 448 音符中 18 处 ≥12 半音跳变、3 个 `midi<48` 孤立尖刺（`58→74→58`，60ms）。新增帧级 + 音符级两层修正，跳变 18→6、`midi<48` 3→1（影响：packager/src；关联：`sessions/2026-12-01-real-song-packaging.md`）

### 2026-12-01 · Added
- 打包器新增「制作信息行丢弃」：`作词/作曲/编曲…` 字幕行默认整行丢弃（`--keep-credits` 保留）。端侧 `score.rs:145` 对无人唱的行给 0 分，真实曲目前 3 行正是倒数与字幕，留着等于给总分埋 2 个必然 0 分；判定只认行首特征词 + 行长 ≤24 字，避免误伤「我想为你作曲写一首歌」。真实曲目 45 行 → 43 行
- 真实产物 `夏婉安 - 退出` 完成端到端验证：15.3MB kpkg、43 行 338 词、445 音符、覆盖率 0.647，端侧解析通过，真机曲库与演唱页逐字扫光正确（关联：`sessions/2026-12-01-real-song-packaging.md`）
- 新增 `track_dir_upstream` 测试夹具，复刻上游本地 CLI 命名（`+BV` / `(Padded)` / 残留旧 `.lrc` / `Lead Vocals`）；pytest 39 → 56 项

### 2026-12-01 · Changed
- ADR-003 决策新增第 9 条（制作信息行丢弃）；ADR-004 决策新增第 9 条（两层八度修正与实测数字）
- `docs/product/milestone-1.md` 重核：新增 M1-S1-09，S4-02 由 ✅ 降为 ⚠️（真机实测 `prepare()` 阻塞主线程约 12 秒），S4-03 补实测漂移数据（35s 处早约 3s、52s 处早约 2s），总账 11 ✅ / 9 ⚠️ / 22 ❌（42 项），DoD 首条与时间轴校验条勾选

### 2026-12-01 · Added
- 新增离线打包器 `packager/`（Python + numpy，CLI + 可导入库）：探测式输入兼容云端 job 与本地 CLI 两种目录布局，MidiCo LRC → 词轴（`end_ms` 按 ADR-003 推导，含间奏尾长保护），`lead_vocals` → 自研 YIN 抽取 `pitch.json`（20ms 帧移对齐端侧评分基准），ZIP 组装 + 自检；39 项 pytest 通过，`dist/demo-001.kpkg` 经端侧 `inspect_kpkg` 复核通过（影响：packager/、core/examples、docs/design、docs/product；关联：`sessions/2026-12-01-packager.md`）
- 新增 `core/examples/inspect_kpkg.rs`：用端侧真实解析器打开 kpkg 并做结构校验，供打包器改动后回归

### 2026-12-01 · Changed
- ADR-003（词轴 `end_ms` 推导规则）、ADR-004（自研 YIN + 逐音符 + 20ms 栅格）、ADR-007（一期曲库走应用内 WebDAV 整包下载）、ADR-008（`karaoke/packager/` + Python + 探测式输入）转 accepted，决策索引重写；`kpkg-format.md` 同步 end_ms 规则、音高生成参数与 store 策略
- `docs/product/milestone-1.md` 重核：S1 打包 8 项转 ✅（封面展示仍 ⚠️），总账 11 ✅ / 8 ⚠️ / 22 ❌，P0-2/3 与 P0-4 参考侧标记完成

### 2026-12-01 · Added
- 明确最终目标与 M1/M2/M3 里程碑划分；新增 `docs/product/milestone-1.md`，按「打包 → 投递 → 曲库 → 演唱 → 工程」五段盘点出 41 项功能点（4 完成 / 7 半成品 / 30 未开始）与 5 个 P0 阻塞项（应用内导入通道、生产级打包器、时间轴 end_ms 规则、真实音高采集与时间基对齐、播放进度同源），并给出 M1 验收标准（影响：AGENTS.md、docs/product、docs/process；关联：`sessions/2026-12-01-milestone1-gap-analysis.md`）

### 2026-12-01 · Fixed
- 真机验证发现并修复两个阻塞缺陷：① frb 会话参数由 `Arc<KpkgSession>` 改为借用 `&KpkgSession` 并给结构体加 `#[frb(opaque)]`，`open_kpkg` 改按值返回，修复第二次调用抛 `DroppableDisposedException`（原实现每次调用都消费掉 Dart 句柄）；② `AudioService.readPitchSamples` 改从 `List<dynamic>` 手动转换，修复平台通道 `Map<Object?,Object?>` 强转 `TypeError` 导致评分中断，并把插件的 `MissingPluginException` 一并纳入降级（影响：core/src/api.rs、mobile/lib、design/api.md、AGENTS.md；关联：`sessions/2026-12-01-device-verify.md`）

### 2026-12-01 · Added
- 新增 `scripts/make_sample_kpkg.py`，产出 `dist/sample-001.kpkg`（合成伴奏 FLAC + 5 行词级词轴 + 24 个参考音高），补齐"无真实包无法联调"的空白；新增 3 项 LyricsView widget 测试替换 `flutter create` 遗留模板；补 `flutter_lints` 开发依赖（关联：`sessions/2026-12-01-device-verify.md`）

### 2026-12-01 · Changed
- 真机（荣耀 9X / Android 10 / arm64-v8a）实测通过：曲库扫描、演唱页渲染、伴奏播放、逐字扫光、录音、评分、release 包复验；`_openSong` 增加 `mounted` 守卫，伴奏临时文件扩展名改为按 manifest 取（影响：mobile/lib/features/sing）

### 2026-12-01 · Added
- 首次产出可安装 Android APK：工具链迁移到 `~/.sdk`（Flutter / Android SDK），新增 `scripts/build_apk.sh`（APFS 临时目录构建 + `-Pdisable-abi-filtering=true`），`build.gradle.kts` 收敛为 `abiFilters = arm64-v8a`；release 16.9MB / debug 77MB 均含 `lib/arm64-v8a/libkaraoke_core.so`，未做真机验证（影响：AGENTS.md、mobile/、scripts/、dist/；关联：`sessions/2026-12-01-android-build.md`）

### 2026-12-01 · Changed
- Rust Android 交叉编译 API level 由 35 调整为 24 以对齐 `minSdk`；`scripts/build_android.sh` 新增 SDK 默认路径与 `CC/CXX/AR/LINKER` 显式导出；iOS `Generated.xcconfig` 与 `flutter_export_environment.sh` 同步新 Flutter 路径（影响：core/.cargo、scripts/、mobile/ios）

### 2026-11-30 · Changed
- ADR-002 转 accepted 并完成桥接迁移：Rust 以 flutter_rust_bridge v2 暴露类型化 API，Dart 侧仅替换 bridge.dart 内部实现（上层三处补 await）；新增 flutter_rust_bridge.yaml、生成物入库、PlatformInt64 跨平台转换；Rust 11 项测试通过、flutter analyze 无 error、临时副本 Web 编译成功（影响：core/、mobile/、design/、AGENTS.md；关联：`sessions/2026-11-30-adr002-frb-migration.md`）

### 2026-11-30 · Added
- 实现一期手机端主体功能：Rust 核心（kpkg 解析、词轴高亮、评分、C ABI，10 项测试通过）+ Flutter 端源码（曲库、演唱页、逐字歌词、评分面板、平台音频插件骨架）+ 设计文档 kpkg-format.md 与 api.md（影响：core/、mobile/、design/；关联：`sessions/2026-11-30-mobile-phase1.md`）

### 2026-11-30 · Changed
- ADR-009 转为 accepted：采用纯蓝牙麦克风路径，排除 USB 接收器兜底；新增独立真机验证方案作为二期 Go/No-Go 判据（影响：design/decisions、process/verification；关联：`sessions/2026-11-30-adr009-decision.md`）

### 2026-11-30 · Added
- 产出 9 份 proposed 状态 ADR，列出一期阻塞项与二期硬约束的待讨论点，并更新决策索引与建议讨论顺序（影响：design/decisions；关联：`sessions/2026-11-30-adr-proposals.md`）

### 2026-11-30 · Added
- 项目初始化：新建 karaoke 项目，编写 AGENTS.md 与 docs 文档骨架，固化项目定位、已确认需求、Flutter + Rust 技术方案及 AI Coding 开发约定（影响：全项目；关联：`sessions/2026-11-30-project-init.md`）
