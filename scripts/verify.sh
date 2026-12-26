#!/usr/bin/env bash
# POTags v2 统一自动化门禁脚本：随模块落地逐步激活各层校验

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$CODE_ROOT"

source scripts/dev-env.sh

echo "== [1/7] 校验契约目录、SQLite DDL、SQL 迁移与 JSON/Fixtures =="
test -f contracts/db/schema_v1.sql
test -f contracts/rpc/protocol_v1.json
test -f contracts/mcp/tools_v1.json

# 真机内存库校验 SQLite DDL 无语法与外键错误
sqlite3 :memory: < contracts/db/schema_v1.sql >/dev/null
echo "  OK: contracts/db/schema_v1.sql (sqlite3 :memory:)"

if [[ -f backend/src/scan_index.sql ]]; then
  {
    echo "PRAGMA foreign_keys = ON;"
    cat contracts/db/schema_v1.sql
    cat backend/src/scan_index.sql
  } | sqlite3 :memory: >/dev/null
  echo "  OK: backend/src/scan_index.sql (sqlite3 :memory:)"
fi

if [[ -f backend/src/batch_edit.sql ]]; then
  {
    echo "PRAGMA foreign_keys = ON;"
    cat contracts/db/schema_v1.sql
    cat <<'SQL'
CREATE TABLE IF NOT EXISTS analysis_user_tags (
    asset_id TEXT NOT NULL,
    tag TEXT NOT NULL,
    polarity INTEGER NOT NULL DEFAULT 1,
    source TEXT NOT NULL DEFAULT 'user_manual',
    note TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, tag)
);
SQL
    cat backend/src/batch_edit.sql
  } | sqlite3 :memory: >/dev/null
  echo "  OK: backend/src/batch_edit.sql (sqlite3 :memory:)"
fi

if compgen -G "cloud-service/migrations/*.sql" >/dev/null; then
  {
    echo "PRAGMA foreign_keys = ON;"
    for mf in cloud-service/migrations/*.sql; do
      cat "$mf"
      echo ""
    done
  } | sqlite3 :memory: >/dev/null
  echo "  OK: cloud-service/migrations/*.sql (sqlite3 :memory:)"
fi

# 校验所有 JSON 契约与黄金样例语法合法
for jf in contracts/rpc/*.json contracts/mcp/*.json contracts/fixtures/*.json; do
  if [[ -f "$jf" ]]; then
    jq empty "$jf"
    echo "  OK: $jf"
  fi
done

# 校验 Rust RPC 分发与 contracts/rpc/*.json 契约一致性（严格阻断漂移）
python3 scripts/check-contract-parity.py --strict

echo "== [2/7] 模块解耦与分层动态单文件行数门禁 =="
python3 scripts/check-file-size.py

echo "== [3/7] Apple 第一方 UI 卫生与控件规范硬门禁 =="
python3 scripts/check-ui-hygiene.py

echo "== [4/7] Rust 后端测试 (code/backend) =="
if [[ -f backend/Cargo.toml ]]; then
  cargo test --manifest-path backend/Cargo.toml
else
  echo "  跳过：backend/Cargo.toml 尚未初始化"
fi

echo "== [5/7] Rust MCP Server 测试 (code/mcp-server) =="
if [[ -f mcp-server/Cargo.toml ]]; then
  cargo test --manifest-path mcp-server/Cargo.toml
else
  echo "  跳过：mcp-server/Cargo.toml 尚未初始化"
fi

echo "== [6/7] Swift 客户端测试 (code/apple-app) =="
if [[ -f apple-app/Package.swift ]]; then
  swift test --package-path apple-app --scratch-path "$POTAGS_SWIFT_BUILD"
else
  echo "  跳过：apple-app/Package.swift 尚未初始化"
fi

echo "== [7/7] Cloud Service 类型与测试校验 (code/cloud-service) =="
if [[ -d cloud-service/node_modules ]]; then
  (cd cloud-service && npx tsc --noEmit)
  echo "  OK: cloud-service (npx tsc --noEmit)"
  if [[ -f cloud-service/package.json ]] && jq -e '.scripts.test // empty' cloud-service/package.json >/dev/null; then
    (cd cloud-service && npm test)
  else
    echo "  提示：cloud-service/package.json 未定义 test 脚本，已跳过 npm test"
  fi
else
  echo "  跳过：cloud-service/node_modules 不存在"
fi

echo "[PASS] POTags v2 门禁检查完成"
