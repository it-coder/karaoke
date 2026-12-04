# scripts — 构建与联调脚本

项目根的构建入口和开发联调工具。**构建 APK 请一律走这里的脚本，不要手工拼命令**（原因见第 4 节）。

## 一、脚本清单

| 脚本 | 作用 | 典型用法 |
|---|---|---|
| `build_android.sh` | Rust → Android arm64 动态库，复制到 Flutter jniLibs | `./scripts/build_android.sh` |
| `build_apk.sh` | Flutter → APK，自动处理 APFS 与 ABI，产物落 `dist/` | `./scripts/build_apk.sh release` |
| `perf_run.sh` | 装机、进歌、唱 N 秒、汇总帧耗时 | `DUR=30 ./scripts/perf_run.sh` |
| `make_sample_kpkg.py` | 生成 20 秒合成伴奏的联调样例包 | `python3 scripts/make_sample_kpkg.py` |
| `dev/webdav_server.py` | 标准库实现的最小 WebDAV 服务，验证导入链路 | `python3 scripts/dev/webdav_server.py --dir dist --port 8099 --user karaoke --password karaoke` |
| `android-sysroot-shim/include/` | NDK 缺 sysroot 时的最小标准头兜底 | 由 `build_android.sh` 自动启用 |

## 二、本地编译

### 1. 交叉编译 Rust 动态库

前置：Android SDK（NDK `28.2.13676358`）、Rust target `aarch64-linux-android`。

```bash
# 项目根执行
./scripts/build_android.sh
# → mobile/android/app/src/main/jniLibs/arm64-v8a/libkaraoke_core.so
```

脚本自动定位 SDK（默认 `/Users/lih/.sdk/android-sdk`，可用 `ANDROID_SDK_ROOT` 覆盖），设置 NDK 的 `CC/CXX/AR` 与链接器；本机 NDK 缺 `assert.h` 时自动加 `-isystem scripts/android-sysroot-shim/include`。

### 2. 构建 APK

前置：Flutter SDK、Android SDK、JDK 17、**已产出 `libkaraoke_core.so`**。

```bash
./scripts/build_apk.sh              # release（默认）
./scripts/build_apk.sh debug        # debug 变体
./scripts/build_apk.sh release -- ... # 见下方环境变量
```

产物命名：`dist/karaoke-<version>-<abi>-<mode><suffix>.apk`，例如 `karaoke-0.1.0-arm64-v8a-release.apk`。

支持的环境变量：

| 变量 | 作用 | 默认值 |
|---|---|---|
| `ANDROID_SDK_ROOT` | Android SDK 路径 | `/Users/lih/.sdk/android-sdk` |
| `FLUTTER_SDK` | Flutter SDK 路径 | `/Users/lih/.sdk/flutter` |
| `JAVA_HOME` | JDK 17 路径 | `/Users/lih/Library/Java/JavaVirtualMachines/liberica-17.0.16` |
| `ABI` | 目标 ABI | `arm64-v8a` |
| `KARAOKE_BUILD_DIR` | APFS 临时构建目录 | `/tmp/karaoke_apfs_build` |
| `FLUTTER_ARGS` | 透传额外 `flutter build` 参数 | 空 |
| `SUFFIX` | APK 文件名后缀 | 空 |

带帧耗时探针的性能包（默认包不含探针，零开销）：

```bash
FLUTTER_ARGS="--dart-define=PERF_LOG=true" SUFFIX=-perf ./scripts/build_apk.sh release
```

### 3. 两条硬约束（脚本已内置）

1. **必须在 APFS 卷构建**。仓库在 exFAT（`/Volumes/san`），macOS 会生成 `._*` AppleDouble 文件，AGP 资源合并与 CMake 会误当输入并抛 `IllegalArgumentException`。`build_apk.sh` 先 `rsync --exclude '._*'` 到 `/tmp/karaoke_apfs_build` 再构建，最后拷回 `dist/`。
2. **必须带 `-Pdisable-abi-filtering=true`**。Flutter Gradle 插件默认清空并按全量 ABI 写回 `abiFilters`，而一期只有 arm64 有 `libkaraoke_core.so`。该参数让 `build.gradle.kts` 的 `abiFilters = arm64-v8a` 生效，否则 APK 从 19.4MB 涨到 52.5MB 且运行期 dlopen 失败。

## 三、使用手册

### 1. 生成联调样例包

```bash
python3 scripts/make_sample_kpkg.py                  # → dist/sample-001.kpkg（约 197KB）
python3 scripts/make_sample_kpkg.py -o /tmp/x.kpkg
```

内容是程序合成的 20 秒和弦伴奏（FLAC）+ 5 行词级词轴 + 24 个参考音高，**不是生产级打包器**，只用于验证端侧解析、逐字高亮与评分链路。

推到设备（仅 debug 包可用 `run-as`）：

```bash
adb push dist/sample-001.kpkg /data/local/tmp/
adb shell run-as com.karaoke.karaoke_mobile \
  cp /data/local/tmp/sample-001.kpkg ./app_flutter/kpkg/
```

### 2. 起一个联调 WebDAV 服务

正式包导入歌曲靠 WebDAV（`run-as` 只对 debuggable 包有效）。

```bash
# 把 dist/ 作为远端目录暴露，带 Basic 认证
python3 scripts/dev/webdav_server.py --dir dist --port 8099 \
  --user karaoke --password karaoke

# 验证错误分类提示
python3 scripts/dev/webdav_server.py --dir dist --port 8099 --fail 401
python3 scripts/dev/webdav_server.py --dir dist --port 8099 --fail 405
```

只实现 `OPTIONS / PROPFIND / GET / HEAD`，没有锁、Range、TLS、分块上传，**不要用于生产**。

手机连接任选一条：

```bash
# 同一 WiFi：App 里填电脑局域网 IP
ipconfig getifaddr en0        # 例如 http://10.73.151.41:8099/

# USB + adb reverse（模拟器必须用这条）
adb reverse tcp:8099 tcp:8099   # App 里填 http://127.0.0.1:8099/
```

App 内操作：曲库页 → **WebDAV 设置** → 填地址/账号/密码 → **测试连接** → 返回曲库 → 导入图标 → 选 `.kpkg`。

### 3. 性能复测

```bash
# 前置：装带探针的包（见「本地编译」）
DUR=30 ./scripts/perf_run.sh
# 分辨率不是 1080×2400 时先量坐标
SONG_Y=573 PLAY_Y=2154 ./scripts/perf_run.sh
```

脚本自动装机、清日志、启动、进歌、唱 `DUR` 秒，然后打印：

- 关键路径：`open_kpkg` / `extract_tracks` / `player_load` / `score` / `library_scan`
- 帧耗时：每 120 帧一个窗口的 build / raster / span p50、p95、max 与 jank

默认坐标对应 1080×2400 模拟器（曲库第一首 y≈573、演唱页主按钮 y≈2154）。不要按截图比例目测，先用 `adb shell uiautomator dump` 取 `content-desc` 与 `bounds`。

`dumpsys gfxinfo` 在 Flutter 上恒为 0 帧（画面在独立 SurfaceView 上），不要拿它当指标。

### 4. 真机 AAC 编码器自检（debug 包）

```bash
APK=$(adb shell pm path com.karaoke.karaoke_mobile | tr -d '\r' | sed 's/package://')
adb shell "CLASSPATH=$APK app_process /system/bin \
  com.karaoke.app.EncoderSelfTest /data/local/tmp/selftest.m4a"
adb pull /data/local/tmp/selftest.m4a /tmp/
ffmpeg -v warning -i /tmp/selftest.m4a -f null -
```

能播不等于没有静默错误，产物一定要拉回主机过一遍 `ffmpeg`。
