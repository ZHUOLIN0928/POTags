#!/usr/bin/env python3
"""Check parity between JSON-RPC methods dispatched in backend/src/rpc.rs
and method schemas declared across contracts/rpc/*.json.

Usage:
  python3 scripts/check-contract-parity.py           # Warn on drift, exit 0
  python3 scripts/check-contract-parity.py --strict  # Fail (exit 1) on any drift
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

CODE_ROOT = Path(__file__).resolve().parent.parent
RPC_RS_PATH = CODE_ROOT / "backend" / "src" / "rpc.rs"
RPC_CONTRACTS_DIR = CODE_ROOT / "contracts" / "rpc"

MATCH_START_RE = re.compile(r"match\s+(?:request\.method|method_name)\.as_str\(\)\s*\{")
ARM_METHOD_RE = re.compile(r'^\s*"([a-zA-Z0-9_.-]+)"\s*=>')


def strip_comments_and_strings(line: str) -> str:
    """Remove // line comments and string literals for accurate brace counting."""
    out: list[str] = []
    i = 0
    in_str = False
    escaped = False
    n = len(line)
    while i < n:
        ch = line[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == "/" and i + 1 < n and line[i + 1] == "/":
            break
        if ch == '"':
            in_str = True
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def extract_rpc_rs_methods(rpc_path: Path) -> tuple[set[str], list[str]]:
    if not rpc_path.is_file():
        raise FileNotFoundError(f"Missing Rust RPC dispatcher: {rpc_path}")

    lines = rpc_path.read_text(encoding="utf-8").splitlines()
    in_match = False
    depth = 0
    methods: set[str] = set()
    duplicates: list[str] = []

    for line in lines:
        if not in_match:
            m = MATCH_START_RE.search(line)
            if m:
                in_match = True
                tail = strip_comments_and_strings(line[m.end() :])
                depth = 1 + tail.count("{") - tail.count("}")
                if depth <= 0:
                    break
            continue

        if depth == 1:
            arm = ARM_METHOD_RE.match(line)
            if arm:
                method = arm.group(1)
                if method in methods:
                    duplicates.append(method)
                methods.add(method)

        clean = strip_comments_and_strings(line)
        depth += clean.count("{") - clean.count("}")
        if depth <= 0:
            break

    if not in_match:
        raise RuntimeError(
            f"Could not locate `match request.method.as_str()` in {rpc_path}"
        )
    if not methods:
        raise RuntimeError(f"No RPC methods extracted from {rpc_path}")

    return methods, duplicates


def extract_contract_methods(
    contracts_dir: Path,
) -> tuple[set[str], dict[str, list[str]]]:
    if not contracts_dir.is_dir():
        raise FileNotFoundError(f"Missing contracts directory: {contracts_dir}")

    contract_files = sorted(contracts_dir.glob("*.json"))
    if not contract_files:
        raise RuntimeError(f"No contract JSON files found in {contracts_dir}")

    methods_to_files: dict[str, list[str]] = defaultdict(list)
    for jf in contract_files:
        data = json.loads(jf.read_text(encoding="utf-8"))
        methods_obj = data.get("methods")
        if not isinstance(methods_obj, dict):
            continue
        for name in methods_obj.keys():
            methods_to_files[name].append(jf.name)

    if not methods_to_files:
        raise RuntimeError(f"No methods declared in {contracts_dir}/*.json")

    duplicates = {k: v for k, v in methods_to_files.items() if len(v) > 1}
    return set(methods_to_files.keys()), duplicates


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Check parity between backend/src/rpc.rs and contracts/rpc/*.json"
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit non-zero if any drift or duplicate method is detected",
    )
    args = parser.parse_args()

    try:
        rpc_methods, rpc_dups = extract_rpc_rs_methods(RPC_RS_PATH)
        contract_methods, contract_dups = extract_contract_methods(RPC_CONTRACTS_DIR)
    except Exception as exc:
        print(f"  [FAIL] RPC 契约一致性检查无法完成: {exc}", file=sys.stderr)
        return 1

    in_rpc_only = sorted(rpc_methods - contract_methods)
    in_contract_only = sorted(contract_methods - rpc_methods)
    matched = len(rpc_methods & contract_methods)

    print(
        f"  RPC 方法对齐检查: rpc.rs={len(rpc_methods)}, "
        f"contracts/rpc={len(contract_methods)}, 已对齐={matched}"
    )

    has_drift = bool(in_rpc_only or in_contract_only or rpc_dups or contract_dups)
    level = "FAIL" if args.strict else "WARN"

    if rpc_dups:
        print(f"  [{level}] rpc.rs 存在重复分支: {', '.join(sorted(rpc_dups))}")
    if contract_dups:
        dup_desc = ", ".join(
            f"{m} ({'/'.join(files)})" for m, files in sorted(contract_dups.items())
        )
        print(f"  [{level}] contracts/rpc 存在重复声明: {dup_desc}")
    if in_rpc_only:
        print(
            f"  [{level}] 已在 backend/src/rpc.rs 分发但未写入 contracts/rpc/*.json ({len(in_rpc_only)}):"
        )
        for name in in_rpc_only:
            print(f"    - {name}")
    if in_contract_only:
        print(
            f"  [{level}] 已在 contracts/rpc/*.json 声明但未在 backend/src/rpc.rs 分发 ({len(in_contract_only)}):"
        )
        for name in in_contract_only:
            print(f"    - {name}")

    if has_drift:
        if args.strict:
            print("  [BLOCKED] 存在 RPC 契约漂移（--strict 模式阻断）")
            return 1
        print("  [WARN] 检测到 RPC 契约漂移（当前非严格模式放行，可使用 --strict 开启硬阻断）")
        return 0

    print("  OK: RPC 契约与 backend/src/rpc.rs 完全一致")
    return 0


if __name__ == "__main__":
    sys.exit(main())
