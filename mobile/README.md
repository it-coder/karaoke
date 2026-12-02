# karaoke mobile — 一期手机端主体功能

## 当前实现范围

| 功能 | 状态 | 位置 |
|---|---|---|
| 曲库扫描（本地 .kpkg） | 已实现 | `lib/data/song_repository.dart` |
| **WebDAV 导入**（配置 / 列目录 / 下载落盘） | 已实现，**release 包端到端验证通过** | `lib/data/webdav_client.dart`、`lib/data/song_import_service.dart`、`lib/features/library/import_page.dart` |
| kpkg 解析 / 伴奏提取 | 已实现（Rust） | `../core/src/kpkg.rs` |
| 词轴逐字高亮 | 已实现（Rust + Flutter）；排版铺满整屏，当前句放大、唱过的一直金色 | `../core/src/timeline.rs`、`lib/features/sing/lyrics_view.dart` |
| 基础评分（节奏 + 音准） | 已实现（Rust） | `../core/src/score.rs` |
| Dart ↔ Rust 桥接 | **flutter_rust_bridge v2（ADR-002 accepted）** | `lib/core/bridge.dart`、`../core/src/api.rs` |
| 伴奏播放 / 麦克风采集 | 平台骨架（功能可通，延迟不达标） | `android/.../KaraokeAudioPlugin.kt`、`ios/Runner/KaraokeAudioPlugin.swift` |
| 低延迟耳返 / 音高提取 | **未实现**，按 ADR-005 / 006 后续落地 | — |

## 验证状态（2026-12-01，真机实测）

设备：荣耀 9X（HLK-AL00），Android 10，arm64-v8a。

| 项 | 结果 |
|---|---|
| 安装启动 | 通过，无 `UnsatisfiedLinkError`，Rust 库正常加载 |
| 曲库扫描 | 列出 `样例曲目（合成伴奏）`，时长 0:20 |
| 演唱页 | 词轴渲染，当前行高亮、上下行淡显 |
| 伴奏播放 | `MediaPlayer` 正常起播，有声音（2026-12-01 已换 media3 ExoPlayer，见下方「播放底座」） |
| 逐字扫光 | 随播放换行，当前字按 `wordProgress` 部分着色 |
| 录音 | `AudioRecord` 启动，系统状态栏显示麦克风占用 |
| 评分 | 输出非零总分，`ScorePanel` 正常刷新 |
| release 包 | 同样通过，非 debug 特例 |

自动化验证：

- `cargo test`：15 项通过；
- `flutter test`：49 项通过（LyricsView 3 项 + 进度时钟 9 项 + WebDAV 客户端 20 项 + 导入服务 10 项 + 导入页 4 项 + 其余 3 项）；
- `flutter analyze`：无 error / warning（仅 `material.dart` 弃用提示，全项目一致）。

工具链版本：Flutter 3.50.1 / Dart 3.14.0（`/Users/lih/.sdk/flutter`）、
Android SDK（`/Users/lih/.sdk/android-sdk`，platform 36 / build-tools 36.0.0 /
NDK 28.2.13676358）、JDK 17（Liberica 17.0.16）、Rust 1.95。

## 播放底座：media3 双实例

`KaraokeAudioPlugin.kt` 用两个 media3 ExoPlayer 实例（伴奏 / 原唱），`load()` 时一起
`prepare()`（异步）。切轨只做「取当前 `currentPosition` → 暂停旧实例 → 对方 `seekTo` →
播放」，不重新解码；**不用 `setVolume(0)` 静音切换**，两个解码器同时跑会各自累加
AudioTrack 时钟偏差，切回来就不同步。详见 ADR-005「补记」。

进度只有一个来源：

- 原生 `getPosition` 读 ExoPlayer 的 `currentPosition`；
- Dart 侧 `PlaybackClock`（`lib/services/playback_clock.dart`）拿它当锚点，两次采样之间
  用本地单调时钟外推，每 200ms 校正一次（偏差 <80ms 不重置，避免高亮回跳）；
- 16ms ticker 只写 `ValueNotifier`，`LyricsView` / `ScorePanel` 各自监听，
  **不要再整页 `setState`**——那是播放中 48% CPU 的来源。

采集用 `startCapture(songPositionMs)`，时间戳以歌曲轴为基准，中途起录不会和歌词错位。

## 歌词排版

`lyrics_view.dart` 把「算位置」和「画」分开了：`layoutLyricSlots()` 是纯函数（`@visibleForTesting`），
painter 只按 slot 画。改排版先改这个函数，`widget_test.dart` 里 5 项算例守住
「≥10 行、索引连续、首尾不越界、全部落在可视区」。

- 当前句顶在 `height * 0.33`，向上向下按 `slot(d)` 铺到边界，**行数不写死**；
  字号档位 `d=0: 34 / d=1: 24 / d≥2: 20`，行高 `58 / 43 / 37`。
- 语义：唱过 = 金色（0.90→0.55）、当前 = 亮白 + 已唱字金色 + 扫光、未唱 = 白（0.42→0.13）。
- `lineIndex` 在行间气口会变 `null`，所以锚点由 `StatefulWidget` 记住最近命中的行；
  `runId` 变化（重唱）时回收到 0。
- `CustomPaint` 默认不裁剪，外面必须套 `ClipRect`，否则靠边的行会画到进度条上。

## 目录结构

```
karaoke/
├── flutter_rust_bridge.yaml    codegen 配置（项目根）
├── core/
│   ├── src/api.rs              frb 对外 API（唯一 Dart 可见入口）
│   ├── src/frb_generated.rs    生成物，勿手改
│   ├── src/{kpkg,timeline,score,model}.rs
│   └── src/ffi.rs              旧 C ABI，保留作对照，Flutter 已不调用
└── mobile/
    ├── lib/
    │   ├── main.dart           Kotlin/Swift 插件注册与 KaraokeCore.init()
    │   ├── core/
    │   │   ├── bridge.dart     对上层稳定的门面（唯一改过的桥接文件）
    │   │   ├── api.dart        frb 生成，勿手改
    │   │   ├── api.freezed.dart、frb_generated*.dart   生成物，勿手改
    │   │   └── models.dart     UI 层数据模型
    │   ├── data/               song_repository.dart（曲库抽象）
    │   ├── services/           audio_service.dart（MethodChannel 接口）
    │   └── features/           曲库列表页、演唱页、逐字歌词、评分面板
    ├── android/.../            Kotlin 音频插件骨架
    └── ios/Runner/             Swift 音频插件骨架 + bridge_generated.h
```

## 代码生成（ADR-002）

`core/src/api.rs` 是 Rust 暴露给 Dart 的唯一入口。修改后**必须**重新生成，禁止手改生成文件：

```bash
# 在项目根 karaoke/ 执行
export PATH=/Users/lih/.sdk/flutter/bin:$PATH
flutter_rust_bridge_codegen generate
```

配置见 `../flutter_rust_bridge.yaml`：`rust_root: core`、`dart_output: mobile/lib/core`、
`dart_entrypoint_class_name: KaraokeCore`、`c_output: mobile/ios/Runner/bridge_generated.h`。
依赖：`flutter_rust_bridge ^2.13.0`、`freezed ^3.0.0`、`build_runner ^2.4.0`（Dart），
`flutter_rust_bridge = "2.13.0"`（Rust）。

接口约定（详见 `../docs/design/api.md`）：

- 耗时操作 `openKpkg` / `getInfo` / `score` / `extractAccompaniment` 为 async；
- `render` 用 `#[flutter_rust_bridge::frb(sync)]` 暴露，供 16ms tick 同步调用；
- 只传路径与结构化类型，不传 JSON 字符串、不传 PCM 流；
- `PlatformInt64` 在 native 是 `int`、web 是 `BigInt`，`bridge.dart` 统一用
  `PlatformInt64Util.from()` / `.toInt()` 转换；
- Rust `KaraokeError` 映射为 Dart `KaraokeBridgeException`。

## 构建 Android 产物

两个脚本覆盖完整链路，路径默认值已适配本机（`~/.sdk` + Liberica 17）：

```bash
cd karaoke
./scripts/build_android.sh          # 1) 交叉编译 Rust 动态库 → jniLibs/arm64-v8a
./scripts/build_apk.sh release      # 2) 构建 APK → dist/karaoke-<版本>-arm64-v8a-release.apk
./scripts/build_apk.sh debug        # debug 变体
```

环境变量可覆盖：`FLUTTER_SDK`、`ANDROID_SDK_ROOT`、`JAVA_HOME`、`ABI`、`KARAOKE_BUILD_DIR`。

> **不要绕过 `build_apk.sh` 直接 `flutter build apk`。** 那样会同时踩两个坑：
> APK 里混进 AppleDouble（见下）导致构建随机失败；以及 ABI 过滤被 Flutter Gradle 插件覆盖，
> 体积从 19.4MB 涨到 52.5MB。
>
> 同理，**改过 `core/` 就必须先重跑 `./scripts/build_android.sh`**。忘了的话应用会卡在
> Flutter 启动页，日志里是 `Bad state: Content hash on Dart side (...) is different from
> Rust side (...)`——那是 frb 的 sanity check，不是播放器的问题。

两点必须知道：

1. **APK 构建在 APFS 临时目录里进行**（默认 `/tmp/karaoke_apfs_build`）。本仓库在 exFAT 卷上，
   macOS 会为每个文件生成 `._*` 伴随文件，AGP 资源合并与 CMake 会把它们当成真实输入而失败。
   脚本先 rsync 到 APFS 再构建，产物最后拷回 `dist/`。
2. **必须带 `-Pdisable-abi-filtering=true`**（脚本已内置）。Flutter Gradle 插件默认清空并按全量
   ABI 列表写回 `abiFilters`，而一期只有 arm64 有 `libkaraoke_core.so`，两者会被打包进 APK
   在运行期 dlopen 失败。`build.gradle.kts` 里的 `abiFilters = arm64-v8a` 只有在关掉该覆盖后生效。

### Rust 动态库（手动方式）

```bash
# 也可直接调脚本：./scripts/build_android.sh
rustup target add aarch64-linux-android
cd core && cargo build --release --target aarch64-linux-android
cp target/aarch64-linux-android/release/libkaraoke_core.so \
  ../mobile/android/app/src/main/jniLibs/arm64-v8a/
```

## 联调用的样例包

```bash
python3 scripts/make_sample_kpkg.py     # 产出 dist/sample-001.kpkg（约 197KB）
```

内容是程序合成的 20 秒和弦伴奏（FLAC）+ 5 行词级词轴 + 24 个参考音高，**不是**
ADR-008 要决定的生产级打包器，只用于开发联调与回归。

推到设备（仅 debug 包可用 `run-as`）：

```bash
adb push dist/sample-001.kpkg /data/local/tmp/
adb shell run-as com.karaoke.karaoke_mobile \
  cp /data/local/tmp/sample-001.kpkg ./app_flutter/kpkg/
```

注意：**点击座标别凭截图比例估算**。`medium_phone` 模拟器是 1080×2400，演唱页主按钮
（86dp 圆形）的中心在 **y≈2154**；按截图（展示尺寸 486×1080）目测会把 y 算成 2044，
正好落在按钮上方的空隙里，表现为"点了没反应"——这一轮又踩了一次。

不想 dump 语义树时，也可以直接对截图取色算 bbox，比目测可靠：

```bash
python3 - <<'PY'
from PIL import Image
im = Image.open('/tmp/shot.png').convert('RGB'); w,h = im.size; px = im.load()
xs=[];ys=[]
for y in range(0,h,4):
    for x in range(0,w,4):
        r,g,b = px[x,y]
        if 90<r<150 and 50<g<110 and b>200:   # 0x7C4DFF 主按钮
            xs.append(x); ys.append(y)
print('center', (min(xs)+max(xs))//2, (min(ys)+max(ys))//2)
PY
```

**正确做法：直接问 uiautomator 要坐标**。Flutter 的 semantics 节点会出现在
Android 的控件树里，`content-desc` 就是 widget 的语义标签，`bounds` 是物理像素：

```bash
adb shell uiautomator dump /sdcard/ui.xml && adb pull /sdcard/ui.xml /tmp/ui.xml
# 把 content-desc / text 和 bounds 一起打出来
python3 - <<'PY'
import re
xml = open('/tmp/ui.xml', encoding='utf-8').read()
for m in re.finditer(r'content-desc="([^"]+)"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', xml):
    d, x1, y1, x2, y2 = m.group(1), *map(int, m.groups()[1:])
    print(f"{d[:30]:32} center=({(x1+x2)//2},{(y1+y2)//2})")
PY
```

它同时解决两个问题：坐标精确，以及**用文本判断状态而不是靠看截图**
（例如按钮 label 从"播放"变"暂停"，`grep content-desc` 即可断言）。

另一个真实教训：表单页的坐标**不能一次算完再连点**。控件提示文字出现/消失会改变
布局高度（如填完地址后多出一行"当前使用 http…"警告），后续点击会落到别的输入框里。
每步操作后重新 dump 一次，或至少每填完一栏重新取坐标。

## WebDAV 导入（正常路径）

正式包**必须**走这条路径：`run-as` 只对 debuggable 包有效，release 包装不进任何歌。
并且主 Manifest 必须声明 `INTERNET` 权限（Flutter 模板只在 debug/profile 里有），
否则导入会永远失败且没有任何提示。

### 起一个联调用的 WebDAV 服务

`scripts/dev/webdav_server.py` 只用标准库，实现 OPTIONS / PROPFIND / GET / HEAD：

```bash
# 把 dist/ 作为远端目录暴露出去，带 Basic 认证
python3 scripts/dev/webdav_server.py --dir dist --port 8099 \
  --user karaoke --password karaoke

# 验证错误分类：固定返回 401 / 405
python3 scripts/dev/webdav_server.py --dir dist --port 8099 --fail 401
```

### 手机怎么连到电脑

两条路，任选：

1. **同一 WiFi**：App 里填电脑局域网 IP（`ipconfig getifaddr en0`），例如
   `http://10.73.151.41:8099/`；
2. **USB + adb reverse**（无需同网段，最省事）：

   ```bash
   adb reverse tcp:8099 tcp:8099
   # App 里填 http://127.0.0.1:8099/
   ```

   **模拟器必须用这条**：模拟器在 NAT 网段（`10.0.2.16`），填电脑局域网 IP 一般连不上；
   `adb reverse` 让模拟器内的 `127.0.0.1:8099` 直通宿主机。

### App 内操作

1. 曲库页右上角 → `WebDAV 设置`，填地址/账号/密码 → **测试连接**
   （成功会显示 `DAV 1,2 · 3 首可导入 · 共 5 个条目` 之类的摘要；
   `目录为空` 说明路径没错但没歌，`N 个条目，但没有 .kpkg` 说明地址大概率填到了上一级）；
2. 返回曲库 → 右上角导入图标 → 列出远端 `.kpkg` → 单首或"全部导入"；
3. 导入完成后曲库自动刷新，直接点歌即可。

失败的提示都带下一步动作：401/403 引导去改配置，404 提示目录名，405 提示地址可能不是
WebDAV（群晖 5005、坚果云 `dav.jianguoyun.com/dav`），证书错误建议改 http 或配置 CA。

iOS（静态库，需在 Xcode 中链接）：

```bash
rustup target add aarch64-apple-ios
cargo build --release --target aarch64-apple-ios
# 将 libkaraoke_core.a 加入 Runner target 的 Link Binary With Libraries
```

## Flutter 集成

1. `export PATH=/Users/lih/.sdk/flutter/bin:$PATH` 后执行 `flutter pub get`；
2. `main()` 已调用 `KaraokeCore.init()`（`WidgetsFlutterBinding.ensureInitialized()` 之后）；
3. Android 插件的注册已在 `MainActivity.kt` 的 `configureFlutterEngine` 完成
   （`KaraokeAudioPlugin.register(flutterEngine)`），无需再改；
4. iOS 插件注册未接：需在 `AppDelegate.swift` 中调用 `KaraokeAudioPlugin.register(...)`；
5. 歌曲通过应用内 WebDAV 导入落到应用文档的 `kpkg/` 目录（见上节）；
   `adb push` 只作为 debug 包的备用手段。

## 已知限制与后续

- **评分不反映演唱质量**：平台层仍写死 `midi=60`，这一轮只验证了数据流贯通，
  真实音高提取需按 ADR-006 实现 YIN（采样时间基已对到歌曲轴，不再错位）。
- **演唱入口还是三个按钮**：播放 / 开始演唱 / 结束并评分互不联动，点播放只放伴奏不录音。
  音频底座已就绪（media3 双实例），下一步按状态机合并（M1 S4-20）。
- **没开麦也会出分**：`_simulatedSamples()` 用参考音高伪造采样，分数虚高且 UI 不区分
  真实/模拟，合并入口时必须删掉（M1 S4-11）。
- **倒数/字幕行会计 0 分**：真实产物首行是「3... 2... 1...」，没人唱也会被计入总分（M1 S4-18）。
- **耳返延迟未优化**：播放是 ExoPlayer、采集是 AudioRecord，不满足 <30ms 要求（ADR-005）。
  真做耳返时播放器可能要换 AAudio 直通。
- **长时播放未在真机验收**：进度已改为播放器 `currentPosition` 单一来源 + 200ms 校正，
  但模拟器音频时钟有额外延迟，整首不漂移这条要在真机上复核。
- **仅 arm64-v8a**：其余 ABI 缺少 `libkaraoke_core.so`，已通过 `abiFilters` 排除。
- **iOS 未构建**：`AppDelegate.swift` 的插件注册也未接；WebDAV 所需的 ATS 例外
  （`NSAllowsArbitraryLoads`，或按域名精确放行）同样未配，iOS 上 http 地址会被系统直接拒绝。
- **凭证是明文**：WebDAV 账号密码存在 `shared_preferences`，不是安全存储；设置页有红框告知，
  后续需迁移 Keystore / Keychain。
- **WebDAV 无断点续传**：中断后重下整个包；15MB 量级可接受，上百 MB 需分段。
- **变速未做听测**：`setSpeed` 走 `PlaybackParameters(speed, pitch=1.0f)`，通路已通但无 UI 入口。
- **ADR 状态**：ADR-002/003/004/007/008/009/010 已 accepted，ADR-001/005/006 仍 proposed。
