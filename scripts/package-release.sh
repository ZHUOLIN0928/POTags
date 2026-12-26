#!/usr/bin/env bash
# POTags v2 发布包一键组装 + Ed25519 签名脚本（产物落盘外置盘 dist/，私钥留在 Git 外）
# 用法:
#   bash scripts/package-release.sh <版本号, 例如 2.2.0> [可选: POTagsApp 二进制] [可选: potagsd 二进制] [--allow-debug]

set -euo pipefail

ALLOW_DEBUG=0
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --allow-debug)
      ALLOW_DEBUG=1
      shift
      ;;
    -h|--help)
      echo "用法: bash scripts/package-release.sh <version> [POTagsApp-bin] [potagsd-bin] [--allow-debug]"
      exit 0
      ;;
    -*)
      echo "[FAIL] 未知参数: $1" >&2
      exit 1
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

VERSION="${POSITIONAL[0]:-}"
if [[ -z "$VERSION" ]]; then
  echo "用法: bash scripts/package-release.sh <version> [POTagsApp-bin] [potagsd-bin] [--allow-debug]" >&2
  exit 1
fi

RELEASE_CHANNEL="${RELEASE_CHANNEL:-stable}"
case "$RELEASE_CHANNEL" in
  stable|beta) ;;
  *)
    echo "[FAIL] 非法的 RELEASE_CHANNEL: '$RELEASE_CHANNEL'（仅支持 stable 或 beta）" >&2
    exit 1
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$CODE_ROOT/.." && pwd)"
source "$SCRIPT_DIR/dev-env.sh"

PRIV_KEY="${POTAGS_RELEASE_PRIV_KEY:-/Volumes/ZHUOLIN/AppData/POTags-Secrets/release-ed25519.key}"
if [[ ! -f "$PRIV_KEY" ]]; then
  echo "[FAIL] 未找到 Ed25519 私钥: $PRIV_KEY" >&2
  echo "请先运行: swift scripts/sign-release.swift keygen \"$PRIV_KEY\"" >&2
  exit 1
fi

APP_BIN_ARG="${POSITIONAL[1]:-}"
DAEMON_BIN_ARG="${POSITIONAL[2]:-}"

if [[ -n "$APP_BIN_ARG" ]]; then
  APP_BIN="$APP_BIN_ARG"
  if [[ ! -x "$APP_BIN" ]]; then
    echo "[FAIL] 指定的 POTagsApp 二进制不可执行: $APP_BIN" >&2
    exit 1
  fi
elif [[ -x "$POTAGS_SWIFT_BUILD/release/POTagsApp" ]]; then
  APP_BIN="$POTAGS_SWIFT_BUILD/release/POTagsApp"
elif [[ "$ALLOW_DEBUG" -eq 1 && -x "$POTAGS_SWIFT_BUILD/debug/POTagsApp" ]]; then
  echo "[WARN] 未找到 Release 版 POTagsApp，已按 --allow-debug 使用 Debug 构建" >&2
  APP_BIN="$POTAGS_SWIFT_BUILD/debug/POTagsApp"
else
  echo "[FAIL] 缺少 Release 版 POTagsApp 二进制: $POTAGS_SWIFT_BUILD/release/POTagsApp" >&2
  echo "请先执行: swift build -c release --package-path apple-app --scratch-path \"$POTAGS_SWIFT_BUILD\" --product POTagsApp" >&2
  echo "（如需临时使用 Debug 二进制，请显式传入 --allow-debug）" >&2
  exit 1
fi

if [[ -n "$DAEMON_BIN_ARG" ]]; then
  DAEMON_BIN="$DAEMON_BIN_ARG"
  if [[ ! -x "$DAEMON_BIN" ]]; then
    echo "[FAIL] 指定的 potagsd 二进制不可执行: $DAEMON_BIN" >&2
    exit 1
  fi
elif [[ -x "$POTAGS_SHARED_DEV_DIR/cargo-target/release/potagsd" ]]; then
  DAEMON_BIN="$POTAGS_SHARED_DEV_DIR/cargo-target/release/potagsd"
elif [[ "$ALLOW_DEBUG" -eq 1 && -x "$POTAGS_SHARED_DEV_DIR/cargo-target/debug/potagsd" ]]; then
  echo "[WARN] 未找到 Release 版 potagsd，已按 --allow-debug 使用 Debug 构建" >&2
  DAEMON_BIN="$POTAGS_SHARED_DEV_DIR/cargo-target/debug/potagsd"
else
  echo "[FAIL] 缺少 Release 版 potagsd 二进制: $POTAGS_SHARED_DEV_DIR/cargo-target/release/potagsd" >&2
  echo "请先执行: cargo build --release --manifest-path backend/Cargo.toml" >&2
  echo "（如需临时使用 Debug 二进制，请显式传入 --allow-debug）" >&2
  exit 1
fi

DIST_DIR="$PROJECT_ROOT/dist/release-$VERSION"
STAGING_DIR="$TMPDIR/potags-release-staging-$VERSION"
ZIP_NAME="POTags-${VERSION}-arm64.zip"
ZIP_OUT="$DIST_DIR/$ZIP_NAME"
META_OUT="$DIST_DIR/POTags-release-meta.json"

trap 'rm -rf "$STAGING_DIR"' EXIT
mkdir -p "$DIST_DIR"
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR"

# 1. 组装干净的 POTags.app 并写入版本号
POTAGS_DEV_APP_DIR="$STAGING_DIR" POTAGS_DAEMON_BIN="$DAEMON_BIN" POTAGS_SKIP_DEFAULT_SOCKET_STOP=1 \
  bash "$SCRIPT_DIR/install-dev-app.sh" "$APP_BIN"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$STAGING_DIR/POTags.app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$STAGING_DIR/POTags.app/Contents/Info.plist"
codesign --force --deep --sign - "$STAGING_DIR/POTags.app"
codesign --verify --deep --strict "$STAGING_DIR/POTags.app"

# 2. 用 ditto 生成保留符号链接与可执行权限的原生 macOS zip（供原生自更新器解包）
rm -f "$ZIP_OUT"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$STAGING_DIR/POTags.app" "$ZIP_OUT"

# 3. 使用 Ed25519 私钥生成 SHA-256 与签名元数据
SIGN_JSON="$(swift "$SCRIPT_DIR/sign-release.swift" sign "$PRIV_KEY" "$ZIP_OUT" "$VERSION")"
PUBLISHED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
DOWNLOAD_URL="https://github.com/ZHUOLIN0928/POTags/releases/download/v${VERSION}/${ZIP_NAME}"

python3 - "$SIGN_JSON" "$VERSION" "$PUBLISHED_AT" "$DOWNLOAD_URL" "$META_OUT" "$RELEASE_CHANNEL" <<'PY'
import json, sys
sign_info = json.loads(sys.argv[1])
meta = {
    "version": sys.argv[2],
    "build": sys.argv[2],
    "tag": "v" + sys.argv[2],
    "channel": sys.argv[6],
    "published_at": sys.argv[3],
    "notes": f"POTags v{sys.argv[2]} 更新发布",
    "download_url": sys.argv[4],
    "sha256": sign_info["sha256"],
    "byte_size": sign_info["byte_size"],
    "ed25519_sig": sign_info["ed25519_sig"],
    "min_macos": "15.0",
}
with open(sys.argv[5], "w", encoding="utf-8") as f:
    json.dump(meta, f, ensure_ascii=False, indent=2)
print(json.dumps(meta, ensure_ascii=False, indent=2))
PY

# 4. 本地自检验签
PUB_KEY="$(swift "$SCRIPT_DIR/sign-release.swift" pubkey "$PRIV_KEY")"
SHA256="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sha256"])' "$META_OUT")"
SIG="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["ed25519_sig"])' "$META_OUT")"
swift "$SCRIPT_DIR/sign-release.swift" verify "$PUB_KEY" "$ZIP_OUT" "$VERSION" "$SHA256" "$SIG"

echo "[PASS] 已生成并验签发布包: $ZIP_OUT"
echo "[PASS] 发布元数据清单: $META_OUT"
