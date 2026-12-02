#!/usr/bin/env bash
# 打包器统一入口。避免每次手敲 PYTHONPATH。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PYTHON="${PYTHON:-python3.12}"

if [ ! -d "$HERE/.deps/numpy" ]; then
  echo "缺少依赖，先执行：" >&2
  echo "  python3.12 -m pip install --target packager/.deps numpy pytest" >&2
  exit 1
fi

export PYTHONPATH="$HERE/.deps:$HERE/src${PYTHONPATH:+:$PYTHONPATH}"
exec "$PYTHON" -m karaoke_packager "$@"
