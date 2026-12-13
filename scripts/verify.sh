#!/usr/bin/env bash
# POTags v2 统一自动化门禁脚本：随模块落地逐步激活各层校验

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$CODE_ROOT"

source scripts/dev-env.sh

echo "== [1/6] 校验契约目录、SQLite DDL 与 JSON/Fixtures =="
test -f contracts/db/schema_v1.sql
test -f contracts/rpc/protocol_v1.json
test -f contracts/mcp/tools_v1.json

# 真机内存库校验 SQLite DDL 无语法与外键错误
sqlite3 :memory: < contracts/db/schema_v1.sql
echo "  OK: contracts/db/schema_v1.sql (sqlite3 :memory:)"

# 校验所有 JSON 契约与黄金样例语法合法
for jf in contracts/rpc/*.json contracts/mcp/*.json contracts/fixtures/*.json; do
  if [[ -f "$jf" ]]; then
    jq empty "$jf"
    echo "  OK: $jf"
  fi
done

echo "== [2/6] 模块解耦与分层动态单文件行数门禁 =="
python3 scripts/check-file-size.py

echo "== [3/6] Apple 第一方 UI 卫生与控件规范硬门禁 =="
python3 scripts/check-ui-hygiene.py

echo "== [4/6] Rust 后端测试 (code/backend) =="
if [[ -f backend/Cargo.toml ]]; then
  cargo test --manifest-path backend/Cargo.toml
else
  echo "  跳过：backend/Cargo.toml 尚未初始化"
fi

echo "== [5/6] Rust MCP Server 测试 (code/mcp-server) =="
if [[ -f mcp-server/Cargo.toml ]]; then
  cargo test --manifest-path mcp-server/Cargo.toml
else
  echo "  跳过：mcp-server/Cargo.toml 尚未初始化"
fi

echo "== [6/6] Swift 客户端测试 (code/apple-app) =="
if [[ -f apple-app/Package.swift ]]; then
  swift test --package-path apple-app --scratch-path "$POTAGS_SWIFT_BUILD"
else
  echo "  跳过：apple-app/Package.swift 尚未初始化"
fi

echo "[PASS] POTags v2 门禁检查完成"
