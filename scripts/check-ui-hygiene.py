#!/usr/bin/env python3
"""POTags v2 macOS SwiftUI UI 卫生与第一方规范自动化硬门禁。

强检 rules (阻断任何违反 Apple 第一方设计宪法的工程拼装写法):
1. 禁止 window.toolbar = nil 与 window.isMovableByWindowBackground = true；
2. 禁止在 Views/** 中使用裸 .buttonStyle(.plain)（必须使用 DesignSystem 封装的带 hover/press/disabled 状态的 ButtonStyle）；
3. 禁止在 Views/** 中散写硬编码 .font(.system(size:（必须使用 POTagsTheme 语义字号梯度或明确封装于 DesignSystem）；
4. 禁止在 Views/Sidebar/** 中叠加 .glassEffect / nativeLiquidGlassCapsule（防 Glass-on-Glass）；
5. 禁止在照片网格单元（AsyncThumbnailView / PhotoGridCell）中挂 .shadow(（保 120Hz ProMotion 帧率）；
6. 禁止在 Views/Sheets/** 中使用 try? 静默吞错；
7. 禁止在 Views/** 中使用 DispatchQueue.main.asyncAfter 做聚焦/弹窗时序补丁；
8. 禁止在 Views/** 中使用 POTAGS-GATE-ALLOW-LINES 绕过 400 行单文件拆分红线。

若极少数底层系统封装确有正当理由，可在该行末尾显式注明 `// POTAGS-UI-ALLOW: <理由>` 供审签。
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

CODE_ROOT = Path(__file__).resolve().parent.parent
APP_ROOT = CODE_ROOT / "apple-app" / "Sources" / "POTagsApp"
VIEWS_ROOT = APP_ROOT / "Views"

ALLOW_MARKER = "POTAGS-UI-ALLOW:"

RULES: list[tuple[str, re.Pattern[str], str, str]] = [
    (
        "NO-TOOLBAR-NIL",
        re.compile(r"\bwindow\.toolbar\s*=\s*nil\b"),
        "app",
        "禁止清空原生窗口 toolbar（会销毁侧栏折叠键并引发红绿灯碰撞）",
    ),
    (
        "NO-WINDOW-BG-DRAG",
        re.compile(r"\bisMovableByWindowBackground\s*=\s*true\b"),
        "app",
        "禁止开启全局 isMovableByWindowBackground（会与文本划选和网格框选冲突）",
    ),
    (
        "NO-PLAIN-BUTTON",
        re.compile(r"\.buttonStyle\(\s*\.plain\s*\)"),
        "views",
        "禁止在 Views 中使用裸 .buttonStyle(.plain)，请改用 DesignSystem/ButtonStyles.swift 语义样式",
    ),
    (
        "NO-ADHOC-FONT-SIZE",
        re.compile(r"\.font\(\s*\.system\(\s*size\s*:"),
        "views",
        "禁止在 Views 中硬编码 .font(.system(size:))，请使用 POTagsTheme.font* 语义字号梯度",
    ),
    (
        "NO-SIDEBAR-GLASS-ON-GLASS",
        re.compile(r"\.(?:glassEffect|nativeLiquidGlassCapsule)\b"),
        "sidebar",
        "禁止在 Sidebar 内叠加 Liquid Glass（违背 WWDC25 Glass-on-Glass 红线）",
    ),
    (
        "NO-GRID-CELL-SHADOW",
        re.compile(r"\.shadow\("),
        "grid_cell",
        "禁止在照片墙高频滚动单元内使用 .shadow()（保 120Hz ProMotion 流畅度）",
    ),
    (
        "NO-SHEET-SILENT-TRY",
        re.compile(r"\btry\?\s+"),
        "sheets",
        "禁止在弹窗视图中使用 try? 静默吞错，请改用 do/catch + InlineFeedbackBanner",
    ),
    (
        "NO-ASYNC-AFTER-HACK",
        re.compile(r"DispatchQueue\.main\.asyncAfter"),
        "views",
        "禁止在 Views 中使用 DispatchQueue.main.asyncAfter 做聚焦/弹窗时序补丁，请改用结构化 Task",
    ),
    (
        "NO-VIEW-SIZE-WAIVER",
        re.compile(r"POTAGS-GATE-ALLOW-LINES"),
        "views",
        "禁止在 Views 中申请单文件行数豁免，请按单一职责拆分视图组件",
    ),
]


def scope_matches(rel_posix: str, scope: str) -> bool:
    if scope == "app":
        return rel_posix.startswith("apple-app/Sources/POTagsApp/")
    if scope == "views":
        return rel_posix.startswith("apple-app/Sources/POTagsApp/Views/")
    if scope == "sidebar":
        return rel_posix.startswith("apple-app/Sources/POTagsApp/Views/Sidebar/")
    if scope == "grid_cell":
        return rel_posix.endswith("Views/Gallery/AsyncThumbnailView.swift") or rel_posix.endswith(
            "Views/Gallery/PhotoGridCell.swift"
        )
    if scope == "sheets":
        return rel_posix.startswith("apple-app/Sources/POTagsApp/Views/Sheets/")
    return False


def main() -> int:
    if not APP_ROOT.is_dir():
        print("  跳过：apple-app/Sources/POTagsApp 尚未初始化")
        return 0

    violations: list[str] = []
    allows: list[str] = []
    checked_files = 0

    for dirpath, dirnames, filenames in os.walk(APP_ROOT):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
        for fname in sorted(filenames):
            if not fname.endswith(".swift"):
                continue
            fpath = Path(dirpath) / fname
            rel = fpath.relative_to(CODE_ROOT).as_posix()
            checked_files += 1
            lines = fpath.read_text(encoding="utf-8", errors="replace").splitlines()
            for lineno, line in enumerate(lines, start=1):
                stripped = line.strip()
                if stripped.startswith("//") and "POTAGS-GATE-ALLOW-LINES" not in stripped:
                    continue
                for rule_id, pattern, scope, hint in RULES:
                    if not scope_matches(rel, scope):
                        continue
                    if pattern.search(line):
                        if ALLOW_MARKER in line:
                            allows.append(f"  [ALLOW] [{rule_id}] {rel}:{lineno} -> {stripped}")
                        else:
                            violations.append(f"  [FAIL]  [{rule_id}] {rel}:{lineno}: {hint}")

    print(f"  已检 {checked_files} 个 SwiftUI 源码文件 (9 条 Apple 第一方 UI 卫生强检规则)")
    for item in allows:
        print(item)
    for item in violations:
        print(item)

    if violations:
        print(f"  [BLOCKED] 发现 {len(violations)} 处 UI 卫生与第一方规范违规，门禁阻断！")
        return 1

    print("  OK: Apple 第一方 UI 卫生与控件规范门禁通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
