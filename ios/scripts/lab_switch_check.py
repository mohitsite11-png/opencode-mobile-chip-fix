#!/usr/bin/env python3
"""Lab launch switches (`OPENCODE_LAB_*` environment, `-lab-*` arguments) are DEBUG-only.

A lab switch read outside `#if DEBUG` ships in Release, where anything that sets the
variable or argument can change the app (for example deleting the transcript cache).

`scripts/correct-check.py` runs `check` and `run_self_tests`.

`LAB_SWITCH_RATCHET` holds the remaining sites outside `#if DEBUG` per file; counts may
only go down. A line may also opt out with `// lab-switch: release <reason>`.
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

LAB_SWITCH_RE = re.compile(r'OPENCODE_LAB_|"-lab-')
IF_RE = re.compile(r"^\s*#if\b(?P<cond>.*)")
ELSEIF_RE = re.compile(r"^\s*#elseif\b(?P<cond>.*)")
ELSE_RE = re.compile(r"^\s*#else\b")
ENDIF_RE = re.compile(r"^\s*#endif\b")
OPT_OUT = "// lab-switch: release"

# Release-reachable lab switch reads per file. Lower these as sites move under `#if DEBUG`.
LAB_SWITCH_RATCHET: dict[str, int] = {}


def _debug_condition(cond: str) -> bool | None:
    """True for `DEBUG`, False for `!DEBUG`, None for conditions that don't mention DEBUG."""
    cond = cond.split("//", 1)[0].strip()
    if re.fullmatch(r"!\s*DEBUG", cond):
        return False
    if re.fullmatch(r"\(?\s*DEBUG\s*\|\|\s*PERF\s*\)?", cond):
        return True  # PERF is the gauntlet's internal build; it never ships.
    if "||" in cond or not re.search(r"(?<!!)\bDEBUG\b", cond):
        return None
    return True  # `DEBUG`, `DEBUG && targetEnvironment(simulator)` and friends.


def release_hits(lines: list[str]) -> list[int]:
    """1-based line numbers with a lab switch reachable when DEBUG is off."""
    # Each frame is the DEBUG-ness of the active branch: True (debug only), False/None (release).
    stack: list[tuple[bool | None, bool | None]] = []  # (branch state, `#if` condition)
    hits: list[int] = []
    for number, line in enumerate(lines, 1):
        if m := IF_RE.match(line):
            cond = _debug_condition(m["cond"])
            stack.append((cond, cond))
            continue
        if ELSEIF_RE.match(line) and stack:
            stack[-1] = (None, stack[-1][1])
            continue
        if ELSE_RE.match(line) and stack:
            opening = stack[-1][1]
            stack[-1] = ((not opening) if opening is not None else None, opening)
            continue
        if ENDIF_RE.match(line) and stack:
            stack.pop()
            continue
        if not LAB_SWITCH_RE.search(line) or OPT_OUT in line:
            continue
        stripped = line.lstrip()
        if stripped.startswith("//") or stripped.startswith("///"):
            continue
        if not any(state is True for state, _ in stack):
            hits.append(number)
    return hits


def swift_files() -> list[Path]:
    return sorted((ROOT / "OpenCode").rglob("*.swift"))


def check(errors: list[str]) -> None:
    seen: set[str] = set()
    for path in swift_files():
        rel = path.relative_to(ROOT).as_posix()
        hits = release_hits(path.read_text(encoding="utf-8").splitlines())
        if hits:
            seen.add(rel)
        allowed = LAB_SWITCH_RATCHET.get(rel, 0)
        if len(hits) > allowed:
            where = ", ".join(str(n) for n in hits[:8])
            errors.append(
                f"{rel}: lab-switch: {len(hits)} lab launch switch read(s) outside `#if DEBUG` "
                f"(allowed {allowed}; lines {where}). Wrap them in `#if DEBUG`."
            )
        elif len(hits) < allowed:
            errors.append(
                f"{rel}: lab-switch: ratchet allows {allowed} but found {len(hits)}; "
                f"lower LAB_SWITCH_RATCHET in scripts/lab_switch_check.py."
            )
    for rel in sorted(set(LAB_SWITCH_RATCHET) - seen):
        if LAB_SWITCH_RATCHET[rel] and not (ROOT / rel).exists():
            errors.append(f"{rel}: lab-switch: ratchet entry for a missing file; remove it.")


def run_self_tests() -> None:
    cases: list[tuple[str, list[int]]] = [
        ('let x = env["OPENCODE_LAB_THEME"]', [1]),
        ('args.firstIndex(of: "-lab-theme")', [1]),
        ('#if DEBUG\nlet x = env["OPENCODE_LAB_THEME"]\n#endif', []),
        ('#if DEBUG\n#else\nlet x = env["OPENCODE_LAB_THEME"]\n#endif', [3]),
        ('#if !DEBUG\nlet a = 1\n#else\nlet x = env["OPENCODE_LAB_THEME"]\n#endif', []),
        ('#if DEBUG\n#if os(iOS)\nlet x = "-lab-foo"\n#endif\n#endif', []),
        ('#if os(iOS)\nlet x = "-lab-foo"\n#endif', [1 + 1]),
        ('#if DEBUG && targetEnvironment(simulator)\nlet x = "-lab-foo"\n#endif', []),
        ('#if DEBUG || TESTING\nlet x = "-lab-foo"\n#endif', [2]),
        ('#if DEBUG || PERF\nlet x = "-lab-foo"\n#else\nlet y = "-lab-bar"\n#endif', [4]),
        ('/// Reads `OPENCODE_LAB_THEME` in DEBUG.', []),
        ('let x = "-lab-foo" // lab-switch: release seeded by UI tests', []),
        ('let x = "-layout-foo"', []),
    ]
    for source, expected in cases:
        actual = release_hits(source.splitlines())
        assert actual == expected, f"lab_switch_check self-test: {source!r} -> {actual}, expected {expected}"

