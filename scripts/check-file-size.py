#!/usr/bin/env python3
"""POTags v2 分层动态单文件行数门禁检查器。

功能：
1. 读取 scripts/gate-config.env 中的分层阈值（UI 视图 vs 核心逻辑/后端模块）；
2. 扫描生产源码（.swift / .rs / .py），自动跳过测试目录与构建产物；
3. 对 Rust (.rs) 文件自动剔除顶层 `#[cfg(test)]` 之后的内联单元测试段；
4. 支持在文件前 8 行通过显式注释申请豁免，需写明上限与理由，供 Main Agent 合入审签：
   // POTAGS-GATE-ALLOW-LINES: 700 | reason: <不可拆分的合理原因>
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

CODE_ROOT = Path(__file__).resolve().parent.parent
CONFIG_PATH = Path(__file__).resolve().parent / "gate-config.env"

SCAN_ROOTS = [
    "backend/src",
    "mcp-server/src",
    "apple-app/Sources",
    "ml-engines",
]

SOURCE_EXTS = {".swift", ".rs", ".py"}
EXCLUDED_DIR_NAMES = {
    "Tests",
    "tests",
    "fixtures",
    ".build",
    "target",
    ".dev",
    "__pycache__",
    ".venv",
    "node_modules",
}

ALLOW_PATTERN = re.compile(
    r"POTAGS-GATE-ALLOW-LINES:\s*(\d+)\s*\|\s*reason:\s*(.+?)\s*$"
)
RUST_CFG_TEST_PATTERN = re.compile(r"^\s*#\[cfg\(test\)\]")


def load_config(path: Path) -> dict[str, int]:
    defaults = {
        "UI_VIEW_WARN_LINES": 250,
        "UI_VIEW_MAX_LINES": 400,
        "CORE_MODULE_WARN_LINES": 350,
        "CORE_MODULE_MAX_LINES": 550,
    }
    if not path.is_file():
        return defaults
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip().strip('"').strip("'")
        if key in defaults and val.isdigit():
            defaults[key] = int(val)
    return defaults


def classify_file(rel_posix: str, cfg: dict[str, int]) -> tuple[str, int, int]:
    if rel_posix.startswith("apple-app/Sources/POTagsApp/Views/"):
        return ("UI-View", cfg["UI_VIEW_WARN_LINES"], cfg["UI_VIEW_MAX_LINES"])
    return ("Core", cfg["CORE_MODULE_WARN_LINES"], cfg["CORE_MODULE_MAX_LINES"])


def inspect_file(path: Path) -> tuple[int, int | None, str | None]:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()

    allow_limit: int | None = None
    allow_reason: str | None = None
    for header_line in lines[:8]:
        match = ALLOW_PATTERN.search(header_line)
        if match:
            allow_limit = int(match.group(1))
            allow_reason = match.group(2).strip()
            break

    if path.suffix == ".rs":
        prod_count = 0
        for line in lines:
            if RUST_CFG_TEST_PATTERN.match(line):
                break
            prod_count += 1
        return prod_count, allow_limit, allow_reason

    return len(lines), allow_limit, allow_reason


def iter_source_files(root: Path):
    for rel_scan in SCAN_ROOTS:
        scan_dir = root / rel_scan
        if not scan_dir.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(scan_dir):
            dirnames[:] = sorted(
                d for d in dirnames if d not in EXCLUDED_DIR_NAMES and not d.startswith(".")
            )
            for fname in sorted(filenames):
                fpath = Path(dirpath) / fname
                if fpath.suffix in SOURCE_EXTS:
                    yield fpath


def main() -> int:
    cfg = load_config(CONFIG_PATH)
    checked = 0
    warns: list[str] = []
    allows: list[str] = []
    fails: list[str] = []

    for fpath in iter_source_files(CODE_ROOT):
        checked += 1
        rel = fpath.relative_to(CODE_ROOT).as_posix()
        tier, warn_limit, hard_limit = classify_file(rel, cfg)
        line_count, allow_limit, allow_reason = inspect_file(fpath)

        effective_limit = hard_limit
        if allow_limit is not None and allow_reason:
            effective_limit = max(hard_limit, allow_limit)
            if line_count > hard_limit:
                allows.append(
                    f"  [ALLOW] ({tier}) {rel}: {line_count} 行 "
                    f"(默认上限 {hard_limit} -> 豁免上限 {effective_limit} | 理由: {allow_reason})"
                )

        if line_count > effective_limit:
            fails.append(
                f"  [FAIL]  ({tier}) {rel}: {line_count} 行 > 硬阻断阈值 {effective_limit} 行 "
                f"(请按单一职责拆解模块，或在确不可拆时申请 POTAGS-GATE-ALLOW-LINES 审签)"
            )
        elif line_count > warn_limit and line_count <= hard_limit:
            warns.append(
                f"  [WARN]  ({tier}) {rel}: {line_count} 行 > 软告警阈值 {warn_limit} 行 (硬阻断 {hard_limit})"
            )

    print(
        f"  配置阈值: UI-View(WARN {cfg['UI_VIEW_WARN_LINES']} / FAIL {cfg['UI_VIEW_MAX_LINES']}), "
        f"Core(WARN {cfg['CORE_MODULE_WARN_LINES']} / FAIL {cfg['CORE_MODULE_MAX_LINES']}) | 已检 {checked} 个生产源码文件"
    )
    for item in allows:
        print(item)
    for item in warns:
        print(item)
    for item in fails:
        print(item)

    if fails:
        print(f"  [BLOCKED] 发现 {len(fails)} 个超标单体大文件，门禁阻断！")
        return 1

    print("  OK: 模块粒度与单文件行数门禁通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
