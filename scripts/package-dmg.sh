#!/usr/bin/env bash
# POTags v2 标准 .dmg 安装镜像一键打包脚本（产物落盘外置盘 dist/，绝不占系统盘或污染 Git）
# 用法：bash code/scripts/package-dmg.sh [可选: 二进制路径] [可选: .icns 路径]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$CODE_ROOT/.." && pwd)"
source "$SCRIPT_DIR/dev-env.sh"

DIST_DIR="$PROJECT_ROOT/dist"
STAGING_DIR="$TMPDIR/potags-dmg-staging"
DMG_NAME="${POTAGS_DMG_NAME:-POTags-v2.dmg}"
DMG_OUT="$DIST_DIR/$DMG_NAME"
VOLUME_NAME="POTags"

mkdir -p "$DIST_DIR"
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR"

# 1. 先复用 install-dev-app.sh 在外置盘临时目录组装干净的 POTags.app
POTAGS_DEV_APP_DIR="$STAGING_DIR" bash "$SCRIPT_DIR/install-dev-app.sh" "${1:-}" "${2:-}"

# 2. 创建指向 /Applications 的快捷方式，实现标准 macOS 拖拽安装体验
ln -s /Applications "$STAGING_DIR/Applications"

# 3. 打包高压缩只读 UDZO .dmg
rm -f "$DMG_OUT"
hdiutil create \
  -volname "$VOLUME_NAME" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_OUT"

# 4. 校验镜像完整性并清理临时暂存目录
hdiutil verify "$DMG_OUT" >/dev/null
rm -rf "$STAGING_DIR"

DMG_SIZE="$(du -h "$DMG_OUT" | awk '{print $1}')"
echo "[PASS] DMG 打包并校验完成: $DMG_OUT ($DMG_SIZE)"
