#!/usr/bin/env bash
set -euo pipefail

# 构建 Android arm64 所需的 Rust 动态库，并复制到 Flutter 工程的 jniLibs。
# 前置：Android CLI (`android`)、NDK 28.2.13676358、Rust 工具链。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NDK_VERSION="28.2.13676358"
# 与 android/app/build.gradle.kts 的 minSdk 保持一致。
API_LEVEL="24"

if [[ -z "${ANDROID_SDK_ROOT:-}" ]]; then
  ANDROID_SDK_ROOT="/Users/lih/.sdk/android-sdk"
fi
if [[ -z "${ANDROID_SDK_ROOT:-}" ]]; then
  ANDROID_SDK_ROOT="$(android info 2>/dev/null | awk '/^sdk:/{print $2}')"
fi
if [[ -z "${ANDROID_SDK_ROOT:-}" ]]; then
  echo "无法定位 Android SDK：请设置 ANDROID_SDK_ROOT" >&2
  exit 1
fi

NDK_DIR="$ANDROID_SDK_ROOT/ndk/$NDK_VERSION"
if [[ ! -d "$NDK_DIR" ]]; then
  echo "NDK 未安装：$NDK_DIR（android sdk install ndk/$NDK_VERSION）" >&2
  exit 1
fi

case "$(uname -s)" in
  Darwin) HOST_TAG="darwin-x86_64" ;;
  Linux) HOST_TAG="linux-x86_64" ;;
  *) echo "不支持的宿主系统" >&2; exit 1 ;;
esac

NDK_BIN="$NDK_DIR/toolchains/llvm/prebuilt/$HOST_TAG/bin"
export PATH="$NDK_BIN:$PATH"

# 本机 NDK 若缺少 sysroot，dart-sys 的 C 文件编译会因找不到 assert.h 失败。
# 这里提供最小标准头兜底；完整 NDK 优先使用原生 sysroot。
SHIM="$ROOT/scripts/android-sysroot-shim/include"
if [[ ! -e "$NDK_DIR/toolchains/llvm/prebuilt/$HOST_TAG/sysroot/usr/include/assert.h" ]]; then
  export CFLAGS_aarch64_linux_android="-isystem $SHIM"
  echo "警告：NDK 缺少 sysroot，使用最小头文件 shim：$SHIM" >&2
fi
export CC_aarch64_linux_android="aarch64-linux-android${API_LEVEL}-clang"
export CXX_aarch64_linux_android="aarch64-linux-android${API_LEVEL}-clang++"
export AR_aarch64_linux_android="llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="aarch64-linux-android${API_LEVEL}-clang++"

rustup target add aarch64-linux-android
cd "$ROOT/core"
cargo build --release --target aarch64-linux-android

DEST="$ROOT/mobile/android/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$DEST"
cp target/aarch64-linux-android/release/libkaraoke_core.so "$DEST/"
ls -lh "$DEST/libkaraoke_core.so"
