#!/usr/bin/env bash
set -euo pipefail

# 构建 Android APK。
#
# 为什么要在临时目录里构建：
#   本仓库位于 exFAT 卷（/Volumes/san），macOS 每写一个文件都会额外生成
#   AppleDouble 伴随文件（`._*`）。AGP 的资源合并与 CMake 会把它们当成
#   真实输入，导致 InstrumentationAnalysisTransform / packaged_res 阶段
#   报 IllegalArgumentException。把工程同步到 APFS 卷（默认 /tmp）再构建
#   可以彻底规避，产物最后再拷回仓库 dist/。
#
# 用法：
#   ./scripts/build_apk.sh              # release（默认）
#   ./scripts/build_apk.sh debug
#   ABI=arm64-v8a ./scripts/build_apk.sh
#   FLUTTER_ARGS="--dart-define=PERF_LOG=true" SUFFIX=-perf \
#     ./scripts/build_apk.sh            # 带帧耗时探针的性能测试包
#
# 前置：
#   - Flutter SDK           默认 /Users/lih/.sdk/flutter
#   - Android SDK           默认 /Users/lih/.sdk/android-sdk
#   - JDK 17                默认 /Users/lih/Library/Java/JavaVirtualMachines/liberica-17.0.16
#   - Rust 动态库已产出     ./scripts/build_android.sh

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-release}"
ABI="${ABI:-arm64-v8a}"

FLUTTER_SDK="${FLUTTER_SDK:-/Users/lih/.sdk/flutter}"
ANDROID_SDK="${ANDROID_SDK_ROOT:-/Users/lih/.sdk/android-sdk}"
JAVA_HOME="${JAVA_HOME:-/Users/lih/Library/Java/JavaVirtualMachines/liberica-17.0.16}"
WORKDIR="${KARAOKE_BUILD_DIR:-/tmp/karaoke_apfs_build}"

if [[ ! -d "$FLUTTER_SDK" ]]; then
  echo "找不到 Flutter SDK：$FLUTTER_SDK" >&2; exit 1
fi
if [[ ! -d "$ANDROID_SDK/platforms" ]]; then
  echo "找不到 Android SDK：$ANDROID_SDK" >&2; exit 1
fi
if [[ ! -x "$JAVA_HOME/bin/java" ]]; then
  echo "找不到 JDK 17：$JAVA_HOME" >&2; exit 1
fi
if [[ ! -f "$ROOT/mobile/android/app/src/main/jniLibs/$ABI/libkaraoke_core.so" ]]; then
  echo "缺少 Rust 动态库，请先执行 ./scripts/build_android.sh" >&2; exit 1
fi

export JAVA_HOME ANDROID_HOME="$ANDROID_SDK" ANDROID_SDK_ROOT="$ANDROID_SDK"
export PATH="$JAVA_HOME/bin:$FLUTTER_SDK/bin:$ANDROID_SDK/platform-tools:$PATH"

echo "==> 同步工程到 APFS：$WORKDIR"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
rsync -a \
  --exclude 'build' --exclude '.dart_tool' --exclude '._*' \
  "$ROOT/mobile/" "$WORKDIR/"

cd "$WORKDIR"
flutter pub get >/dev/null

# Flutter Gradle 插件默认会清空并在 defaultConfig 里写回全量 ABI 列表
# （arm64-v8a / armeabi-v7a / x86_64）。一期只有 arm64 有 libkaraoke_core.so，
# 因此必须用 -Pdisable-abi-filtering=true 保住 build.gradle.kts 里的 abiFilters。
echo "==> 构建 ${MODE}（ABI=${ABI}）"
# FLUTTER_ARGS 透传额外的 flutter build 参数（如 --dart-define=PERF_LOG=true），
# 让性能测试包与正式包共用同一份代码与同一套构建流程。
# shellcheck disable=SC2086
flutter build apk "--$MODE" -Pdisable-abi-filtering=true ${FLUTTER_ARGS:-}

APK="$WORKDIR/build/app/outputs/flutter-apk/app-$MODE.apk"
if [[ ! -f "$APK" ]]; then
  echo "构建产物缺失：$APK" >&2; exit 1
fi

DEST="$ROOT/dist"
mkdir -p "$DEST"
VERSION="$(awk '/^version:/{print $2}' "$ROOT/mobile/pubspec.yaml" | cut -d+ -f1)"
OUT="$DEST/karaoke-${VERSION}-${ABI}-${MODE}${SUFFIX:-}.apk"
cp "$APK" "$OUT"

echo "==> 产物：$OUT"
ls -lh "$OUT"
