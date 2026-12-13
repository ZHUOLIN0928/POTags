#!/usr/bin/env bash
# 外置盘一键构建并拉起 POTagsApp（默认 --release 全模块 -O 优化，零内置盘写入）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$CODE_ROOT"

source scripts/dev-env.sh

CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
  CONFIG="debug"
fi

echo "== 构建 POTagsApp ($CONFIG) -> $POTAGS_SWIFT_BUILD =="
swift build -c "$CONFIG" --package-path apple-app --scratch-path "$POTAGS_SWIFT_BUILD" --product POTagsApp

BIN_PATH="$POTAGS_SWIFT_BUILD/$CONFIG/POTagsApp"
pkill -x POTagsApp || true
nohup "$BIN_PATH" >/dev/null 2>&1 &
sleep 0.6
pgrep -fl POTagsApp
