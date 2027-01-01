#!/usr/bin/env bash
# POTags v2 开发期 0.5 秒 Spotlight 秒搜轻装脚本
# 用法：bash code/scripts/install-dev-app.sh [可选: 二进制路径] [可选: .icns 图标路径]
# 效果：在 ~/Applications/POTags.app 创建/更新标准 macOS App 包并刷新 Spotlight 索引，
#       开发期改完代码只需重新编译后执行本脚本（0.5 秒），无需每次打 .dmg。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/dev-env.sh"

APP_NAME="POTags"
BUNDLE_ID="com.potags.app"
APP_VERSION="${POTAGS_APP_VERSION:-2.3.0}"
INSTALL_DIR="${POTAGS_DEV_APP_DIR:-$HOME/Applications}"
APP_BUNDLE="$INSTALL_DIR/${APP_NAME}.app"

# 1. 自动寻找最新编译的 POTagsApp 二进制（优先显式参数 -> 所有 release 产物中最新 -> debug 产物中最新）
BIN_PATH="${1:-}"
if [[ -z "$BIN_PATH" ]]; then
  pick_newest_bin() {
    local best=""
    local cand=""
    for cand in "$@"; do
      if [[ -x "$cand" ]]; then
        if [[ -z "$best" || "$cand" -nt "$best" ]]; then
          best="$cand"
        fi
      fi
    done
    printf '%s' "$best"
  }
  BIN_PATH="$(pick_newest_bin \
    "$POTAGS_SWIFT_BUILD/release/POTagsApp" \
    "$CODE_ROOT/apple-app/.build/release/POTagsApp" \
    "$CODE_ROOT/apple-app/.build/arm64-apple-macosx/release/POTagsApp")"
  if [[ -z "$BIN_PATH" ]]; then
    BIN_PATH="$(pick_newest_bin \
      "$POTAGS_SWIFT_BUILD/debug/POTagsApp" \
      "$CODE_ROOT/apple-app/.build/debug/POTagsApp" \
      "$CODE_ROOT/apple-app/.build/arm64-apple-macosx/debug/POTagsApp")"
  fi
  if [[ -z "$BIN_PATH" ]]; then
    echo "[ERROR] 未找到已编译的 POTagsApp，请先执行 swift build。" >&2
    exit 1
  fi
fi

ICON_PATH="${2:-$CODE_ROOT/apple-app/Resources/AppIcon.icns}"

escape_ere() {
  printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'
}

stop_matching_processes() {
  local label="$1"
  local pattern="$2"
  if ! pgrep -f "$pattern" >/dev/null 2>&1; then
    return 0
  fi
  echo "  正在优雅停止运行中的 $label..."
  pkill -TERM -f "$pattern" >/dev/null 2>&1 || true
  local i=0
  while (( i < 30 )); do
    if ! pgrep -f "$pattern" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  echo "  [WARN] $label 未在 3s 内退出，发送 SIGKILL" >&2
  pkill -KILL -f "$pattern" >/dev/null 2>&1 || true
  sleep 0.1
}

# 0. 覆盖或重签已安装的 App 包前，先优雅停止指向该包与默认 socket 的进程，防止 ARM64 代码签名失效触发 SIGKILL
if [[ -d "$APP_BUNDLE" ]]; then
  BUNDLE_ERE="$(escape_ere "$APP_BUNDLE")"
  stop_matching_processes "POTagsApp ($APP_BUNDLE)" "${BUNDLE_ERE}/Contents/MacOS/POTagsApp"
  stop_matching_processes "potagsd ($APP_BUNDLE)" "${BUNDLE_ERE}/Contents/Resources/potagsd"
fi
if [[ -z "${POTAGS_SKIP_DEFAULT_SOCKET_STOP:-}" ]]; then
  TMPDIR_ERE="$(escape_ere "${TMPDIR%/}")"
  stop_matching_processes "potagsd (default socket)" "potagsd.*--socket[= ](/tmp/potagsd(-[0-9a-f]{8})?\.sock|${TMPDIR_ERE}/potagsd\.sock|/var/folders/[^ ]+/potagsd\.sock)"
fi

mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

# 2. 写入标准 macOS Info.plist（让 Spotlight、Dock、通知与窗口标题完整识别）
cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>POTags</string>
    <key>CFBundleExecutable</key>
    <string>POTagsApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>POTags</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>$(date +%Y%m%d%H%M)</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.photography</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>POTags 使用本机离线语音识别为你的本地视频生成字幕与时间轴索引，所有音频均不上传云端。</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# 3. 同步最新可执行文件与后端守护进程 potagsd（拷贝避免跨外置盘卸载失效，且耗时 <0.2s）
rm -f "$APP_BUNDLE/Contents/MacOS/POTagsApp"
cp -f "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/POTagsApp"
chmod +x "$APP_BUNDLE/Contents/MacOS/POTagsApp"

DAEMON_BIN="${POTAGS_DAEMON_BIN:-}"
if [[ -z "$DAEMON_BIN" ]]; then
  for cand in \
    "$POTAGS_SHARED_DEV_DIR/cargo-target/release/potagsd" \
    "$CODE_ROOT/backend/target/release/potagsd" \
    "$POTAGS_SHARED_DEV_DIR/cargo-target/debug/potagsd" \
    "$CODE_ROOT/backend/target/debug/potagsd"; do
    if [[ -x "$cand" ]]; then
      DAEMON_BIN="$cand"
      break
    fi
  done
fi
if [[ -n "$DAEMON_BIN" && -x "$DAEMON_BIN" ]]; then
  rm -f "$APP_BUNDLE/Contents/Resources/potagsd"
  cp -f "$DAEMON_BIN" "$APP_BUNDLE/Contents/Resources/potagsd"
  chmod +x "$APP_BUNDLE/Contents/Resources/potagsd"
else
  echo "[WARN] 未找到已编译的 potagsd（请运行 cargo build --release --manifest-path backend/Cargo.toml）" >&2
fi

# 4. 如有 .icns 与亮/暗色动态 Dock 图标资源则写入 Resources/
if [[ -f "$ICON_PATH" ]]; then
  cp -f "$ICON_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
ICON_DIR="$(dirname "$ICON_PATH")"
for extra_icon in AppIcon-Dark.icns AppIcon-Light.png AppIcon-Dark.png; do
  if [[ -f "$ICON_DIR/$extra_icon" ]]; then
    cp -f "$ICON_DIR/$extra_icon" "$APP_BUNDLE/Contents/Resources/$extra_icon"
  fi
done

# 5. Ad-hoc 本地签名（防止 macOS Gatekeeper 阻拦，同时保持 Dock/权限锚定稳定；严禁吞掉签名错误）
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

# 6. 主动唤醒 Spotlight 与 LaunchServices 刷新索引
touch "$APP_BUNDLE"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE" >/dev/null 2>&1 || true
mdimport "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "[OK] Spotlight 开发壳已同步: $APP_BUNDLE"
echo "     二进制来源: $BIN_PATH"
