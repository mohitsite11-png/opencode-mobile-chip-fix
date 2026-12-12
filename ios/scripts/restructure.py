#!/usr/bin/env python3
"""Lint OpenCode/'s subsystem layout (the OC-392 reorg; its one-time tooling is in git history).

Fails on a loose file or folder at OpenCode/'s root, a missing AGENTS.md, or a
Project.swift path that doesn't exist. `scripts/correct-check.py` runs `check` and
`run_self_tests`.
"""
from __future__ import annotations

import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SUBSYSTEMS: tuple[str, ...] = (
    "App", "Core", "Server", "Session", "Transcript", "Composer", "Drawer",
    "Settings", "Voice", "Media", "Browser", "System", "Tuning", "Diagnostics",
)

# Not code, or needed at OpenCode/'s root by Project.swift.
ROOT_KEEP: frozenset[str] = frozenset({
    "AGENTS.md", "Info.plist", "OpenCode.entitlements", "OpenCode-Bridging-Header.h",
    "PrivacyInfo.xcprivacy", "Assets.xcassets", "ProviderIcons.xcassets", "Fonts",
})

# Root folders waiting for a subsystem. Move them, then delete the entry.
# MarkLoading: fix/simple-session-loading and feat/server-title-switch edit it (Oct 20).
LOOSE_ALLOWLIST: frozenset[str] = frozenset({"MarkLoading"})

EXPECTED_AGENTS_MD: tuple[str, ...] = (
    "AGENTS.md",
    *(f"OpenCode/{s}/AGENTS.md" for s in SUBSYSTEMS),
    "OpenCodeShare/AGENTS.md", "OpenCodeWidgets/AGENTS.md", "OpenCodeNotifications/AGENTS.md",
    "OpenCodeTests/AGENTS.md", "OpenCodeUITests/AGENTS.md", "scripts/AGENTS.md",
)

PROJECT_PATH_RE = re.compile(
    r'"(OpenCode\w*/[^"*\s]+\.(?:swift|metal|xcprivacy|plist|h|entitlements))"'
)


def layout_problems(files: list[str], existing: set[str], project_spec: str) -> list[str]:
    problems: list[str] = []
    loose: set[str] = set()
    for f in files:
        parts = f.split("/")
        if parts[0] != "OpenCode" or len(parts) < 2:
            continue
        name = parts[1]
        if name not in ROOT_KEEP and name not in SUBSYSTEMS and name not in LOOSE_ALLOWLIST:
            loose.add(f"OpenCode/{name}" + ("/" if len(parts) > 2 else ""))
    problems += [f"{p} is outside a subsystem folder ({', '.join(SUBSYSTEMS)})" for p in sorted(loose)]
    problems += [f"missing {rel}" for rel in EXPECTED_AGENTS_MD if rel not in existing]
    problems += [
        f"Project.swift references a missing file: {m.group(1)}"
        for m in PROJECT_PATH_RE.finditer(project_spec)
        # Build-time registries (scripts/registries.py) are gitignored.
        if m.group(1) not in existing and not m.group(1).endswith(".generated.swift")
    ]
    return problems


def run_self_tests() -> None:
    agents = set(EXPECTED_AGENTS_MD)
    ok = ["OpenCode/Core/A.swift", "OpenCode/Info.plist", "OpenCode/Fonts/x.ttf"]
    assert layout_problems(ok, agents | set(ok), "") == []
    assert layout_problems(["OpenCode/Loose.swift"], agents, "") == [
        f"OpenCode/Loose.swift is outside a subsystem folder ({', '.join(SUBSYSTEMS)})"
    ]
    assert layout_problems(["OpenCode/Odd/B.swift"], agents, "")[0].startswith("OpenCode/Odd/ is outside")
    assert layout_problems([], agents - {"OpenCode/Core/AGENTS.md"}, "") == ["missing OpenCode/Core/AGENTS.md"]
    assert layout_problems([], agents, 'sharedSources: ["OpenCode/Core/Gone.swift"]\n') == [
        "Project.swift references a missing file: OpenCode/Core/Gone.swift"
    ]


def check(errors: list[str]) -> None:
    tracked = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, text=True)
    if tracked.returncode != 0:
        return  # Remote test workers get a synced copy without .git, which may keep stale folders.
    files = [p for p in tracked.stdout.split("\0") if p]
    existing = {f for f in files if (ROOT / f).exists()}
    errors += [f"OpenCode/: layout: {p}" for p in layout_problems(files, existing, (ROOT / "Project.swift").read_text())]
