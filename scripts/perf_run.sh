#!/usr/bin/env bash
set -euo pipefail

# 采集演唱期的帧耗时与关键路径耗时。
#
# 前置：装的是带探针的包（构建时加 --dart-define=PERF_LOG=true）：
#   FLUTTER_ARGS="--dart-define=PERF_LOG=true" SUFFIX=-perf ./scripts/build_apk.sh release
#
# 为什么不用 dumpsys gfxinfo：Flutter 把画面画在独立 SurfaceView 上，
# gfxinfo 恒为 0 帧；SurfaceFlinger --latency 又要求精确 layer 名。
# 探针走 engine 的 FrameTiming，release 包也能拿到 UI/raster 两条线程的真实耗时。
#
# 用法：
#   ./scripts/perf_run.sh                 # 默认跑 45 秒
#   DUR=90 ./scripts/perf_run.sh          # 唱久一点，覆盖副歌
#   SONG_Y=573 PLAY_Y=2154 ./scripts/perf_run.sh   # 不同分辨率的点击坐标
#
# 坐标默认值对应模拟器 1080×2400：曲库列表第一首、演唱页主按钮。
# 换设备请先用 `adb shell uiautomator dump` 或截图量一次。

PKG="${PKG:-com.karaoke.karaoke_mobile}"
APK="${APK:-dist/karaoke-0.1.0-arm64-v8a-release-perf.apk}"
DUR="${DUR:-45}"
SONG_X="${SONG_X:-533}"
SONG_Y="${SONG_Y:-573}"
PLAY_X="${PLAY_X:-532}"
PLAY_Y="${PLAY_Y:-2154}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ ! -f "$APK" ]]; then
  echo "缺少探针包：$APK" >&2
  echo "先执行：FLUTTER_ARGS=\"--dart-define=PERF_LOG=true\" SUFFIX=-perf ./scripts/build_apk.sh release" >&2
  exit 1
fi

if ! adb get-state >/dev/null 2>&1; then
  echo "没有连接的设备" >&2
  exit 1
fi

echo "==> 安装探针包"
adb install -r "$APK" >/dev/null

echo "==> 启动并进入演唱（${DUR}s）"
adb logcat -c
adb shell am force-stop "$PKG"
adb shell am start -n "$PKG/.MainActivity" >/dev/null
sleep 5
adb shell input tap "$SONG_X" "$SONG_Y"
sleep 5
adb shell input tap "$PLAY_X" "$PLAY_Y"
sleep "$DUR"

LOG="$(mktemp -t karaoke_perf)"
adb logcat -d -s flutter:I >"$LOG" 2>&1 || true

echo "==> 关键路径"
grep -oE '\[perf\] (open_kpkg|extract_tracks|player_load|score|library_scan)=[^\r]*' "$LOG" | sort -u || true

echo "==> 帧耗时（每 120 帧一个窗口）"
python3 - "$LOG" <<'PY'
import re, sys

text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
rows = []
for m in re.finditer(
    r'frames=(\d+) build p50=([\d.]+) p95=([\d.]+) max=([\d.]+) \| '
    r'raster p50=([\d.]+) p95=([\d.]+) max=([\d.]+) \| '
    r'span p95=([\d.]+) \| jank=([\d.]+)%',
    text,
):
    rows.append([float(x) for x in m.groups()])

if not rows:
    print("没有采到帧数据：确认 APK 是用 PERF_LOG=true 构建的，且已真的进入演唱状态。")
    sys.exit(1)

names = ["frames", "build_p50", "build_p95", "build_max",
         "raster_p50", "raster_p95", "raster_max", "span_p95", "jank%"]
means = [sum(r[i] for r in rows) / len(rows) for i in range(len(names))]

print(f"窗口数 {len(rows)}，帧数合计 {int(means[0] * len(rows))}")
print(f"{'指标':<12}{'均值':>10}{'最好':>10}{'最差':>10}")
for i, name in enumerate(names):
    col = [r[i] for r in rows]
    print(f"{name:<12}{means[i]:>10.2f}{min(col):>10.2f}{max(col):>10.2f}")
PY

rm -f "$LOG"
