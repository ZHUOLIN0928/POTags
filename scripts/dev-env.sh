#!/usr/bin/env bash
# 使用方式（在 code/ 或任意 git worktree 根目录执行）：
#   source scripts/dev-env.sh
# 确保所有编译缓存、依赖与模型权重全部共享并落在仓库本地 .dev/ 目录（或外置盘），
# 既不写入 256GB 系统盘，也不在多个 worktree 间重复占用外置盘空间。

_potags_script_path="${BASH_SOURCE[0]:-$0}"
_potags_script_dir="$(cd "$(dirname "$_potags_script_path")" && pwd)"
_potags_code_root="$(cd "$_potags_script_dir/.." && pwd)"

# 在 git worktree 下定位主仓库的共享 .dev 目录，避免双份 Rust/Swift 编译缓存吃满外置盘
_potags_git_common="$(git -C "$_potags_code_root" rev-parse --git-common-dir 2>/dev/null || true)"
if [[ -n "$_potags_git_common" ]]; then
  if [[ "$_potags_git_common" != /* ]]; then
    _potags_git_common="$(cd "$_potags_code_root/$_potags_git_common" && pwd)"
  fi
  _potags_shared_root="$(cd "$_potags_git_common/.." && pwd)"
else
  _potags_shared_root="$_potags_code_root"
fi

_potags_dev_dir="$_potags_shared_root/.dev"

export POTAGS_CODE_ROOT="$_potags_code_root"
export POTAGS_SHARED_DEV_DIR="$_potags_dev_dir"

export TMPDIR="$_potags_dev_dir/tmp"
export XDG_CACHE_HOME="$_potags_dev_dir/xdg-cache"
export XDG_DATA_HOME="$_potags_dev_dir/xdg-data"
export XDG_CONFIG_HOME="$_potags_dev_dir/xdg-config"

export CARGO_HOME="$_potags_dev_dir/cargo"
if [[ -d "$_potags_dev_dir/rustup/toolchains" ]] && [[ -n "$(ls -A "$_potags_dev_dir/rustup/toolchains" 2>/dev/null)" ]]; then
  export RUSTUP_HOME="$_potags_dev_dir/rustup"
elif [[ -d "/Volumes/ZHUOLIN/AppData/Rust/.rustup/toolchains" ]] && [[ -n "$(ls -A "/Volumes/ZHUOLIN/AppData/Rust/.rustup/toolchains" 2>/dev/null)" ]]; then
  export RUSTUP_HOME="/Volumes/ZHUOLIN/AppData/Rust/.rustup"
else
  export RUSTUP_HOME="$_potags_dev_dir/rustup"
fi
export CARGO_TARGET_DIR="$_potags_dev_dir/cargo-target"

export PIP_CACHE_DIR="$_potags_dev_dir/pip"
export UV_CACHE_DIR="$_potags_dev_dir/uv"
export HF_HOME="$_potags_dev_dir/huggingface"
export POTAGS_MODEL_DIR="$_potags_dev_dir/models"
export POTAGS_SWIFT_BUILD="$_potags_dev_dir/swift-build"

case ":$PATH:" in
  *":$CARGO_HOME/bin:"*) ;;
  *) export PATH="$CARGO_HOME/bin:$_potags_dev_dir/bin:$PATH" ;;
esac

if [[ -x "/Volumes/ZHUOLIN/AppData/Rust/.cargo/bin/cargo" ]]; then
  case ":$PATH:" in
    *":/Volumes/ZHUOLIN/AppData/Rust/.cargo/bin:"*) ;;
    *) export PATH="/Volumes/ZHUOLIN/AppData/Rust/.cargo/bin:$PATH" ;;
  esac
fi

mkdir -p "$TMPDIR" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" \
  "$CARGO_HOME" "$RUSTUP_HOME" "$CARGO_TARGET_DIR" "$PIP_CACHE_DIR" \
  "$UV_CACHE_DIR" "$HF_HOME" "$POTAGS_MODEL_DIR" "$POTAGS_SWIFT_BUILD" "$_potags_dev_dir/bin"

echo "[POTags v2] 外置盘共享开发环境已就绪: $_potags_dev_dir"

unset _potags_script_path _potags_script_dir _potags_code_root _potags_git_common _potags_shared_root _potags_dev_dir
