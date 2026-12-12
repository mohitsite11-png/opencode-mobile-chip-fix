#!/usr/bin/env python3
"""Source paths named in docs must exist.

Checks docs/*.md and every AGENTS.md: a backticked `OpenCode…/….swift` path (also .metal,
.h, .md, with an optional `:line`) must be a file, and a backticked bare `Name.swift` must
be some tracked file's name. `scripts/correct-check.py` runs `check` and `run_self_tests`.
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

PATH_RE = re.compile(r"`(OpenCode\w*/[\w+./-]+\.(?:swift|metal|h|md))(?::\d+(?:-\d+)?)?`")
NAME_RE = re.compile(r"`([\w+-]+\.swift)(?::\d+(?:-\d+)?)?`")


def stale_paths(text: str, exists, names: set[str]) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for number, line in enumerate(text.splitlines(), 1):
        found += [(number, m[1]) for m in PATH_RE.finditer(line) if not exists(m[1])]
        found += [(number, m[1]) for m in NAME_RE.finditer(line) if m[1] not in names]
    return found


def run_self_tests() -> None:
    real = {"OpenCode/Core/Theme/Theme.swift"}
    names = {"Theme.swift"}
    text = "\n".join([
        "See `OpenCode/Core/Theme/Theme.swift:420` and `Theme.swift`.",
        "Moved: `OpenCode/PromptBar.swift`, `LivePrompts.swift`.",
        "Globs are fine: `OpenCode/Voice/*.swift` and `OpenCode/<Area>/`.",
    ])
    assert stale_paths(text, real.__contains__, names) == [
        (2, "OpenCode/PromptBar.swift"), (2, "LivePrompts.swift"),
    ], stale_paths(text, real.__contains__, names)


def check(errors: list[str]) -> None:
    # The tree, not `git ls-files`: remote test workers get a copy without .git.
    sources = [
        *ROOT.glob("*.swift"),
        *(p for top in ROOT.glob("OpenCode*") if top.is_dir() for p in top.rglob("*")),
    ]
    names = {p.name for p in sources if p.suffix == ".swift"}
    docs = [p.relative_to(ROOT).as_posix() for p in sorted((ROOT / "docs").glob("*.md"))]
    docs += [p.relative_to(ROOT).as_posix() for p in [ROOT / "AGENTS.md", ROOT / "scripts" / "AGENTS.md", *sources]
             if p.name == "AGENTS.md" and p.is_file()]
    errors += [
        f"{doc}:{number}: doc-path: `{path}` doesn't exist; point it at the file's current path."
        for doc in docs
        for number, path in stale_paths((ROOT / doc).read_text(encoding="utf-8"), lambda p: (ROOT / p).is_file(), names)
    ]
