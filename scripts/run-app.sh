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

escape_ere() {
  printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'
}

stop_matching_processes() {
  local label="$1"
  local mode="$2"
  local pattern="$3"
  if ! pgrep "$mode" "$pattern" >/dev/null 2>&1; then
    return 0
  fi
  echo "  正在优雅停止运行中的 $label..."
  pkill -TERM "$mode" "$pattern" >/dev/null 2>&1 || true
  local i=0
  while (( i < 30 )); do
    if ! pgrep "$mode" "$pattern" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  echo "  [WARN] $label 未在 3s 内退出，发送 SIGKILL" >&2
  pkill -KILL "$mode" "$pattern" >/dev/null 2>&1 || true
  sleep 0.1
}

BIN_ERE="$(escape_ere "$BIN_PATH")"
TMPDIR_ERE="$(escape_ere "${TMPDIR%/}")"
DEV_BUNDLE="${POTAGS_DEV_APP_DIR:-$HOME/Applications}/POTags.app"
DEV_BUNDLE_ERE="$(escape_ere "$DEV_BUNDLE")"

stop_matching_processes "POTagsApp ($BIN_PATH)" -f "$BIN_ERE"
stop_matching_processes "POTagsApp" -x "POTagsApp"
stop_matching_processes "potagsd (bundle)" -f "${DEV_BUNDLE_ERE}/Contents/Resources/potagsd"
stop_matching_processes "potagsd (default socket)" -f "potagsd.*--socket[= ](/tmp/potagsd(-[0-9a-f]{8})?\.sock|${TMPDIR_ERE}/potagsd\.sock|/var/folders/[^ ]+/potagsd\.sock)"

nohup "$BIN_PATH" >/dev/null 2>&1 &
sleep 0.6
pgrep -fl POTagsApp
