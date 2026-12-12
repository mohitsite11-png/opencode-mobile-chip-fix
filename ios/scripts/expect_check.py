"""Find `#expect` conditions that Swift Testing compiles into a check nobody reads.

`#expect((x?["k"] as? String ?? "").contains("v"))` expands to
`__checkFunctionCall((…).self, calling: { $0?.contains($1) }, …)`. When the
parenthesised receiver contains optional chaining (`?.` or `?[`), the closure
type-checks as returning nothing, so the Bool is dropped and the test always
passes (the compiler only warns "result of call to 'contains' is unused").
Hoist the receiver into a `let` and expect on that.

Flagged shape: the first argument of `#expect`/`#require` is exactly
`(<receiver containing ?. or ?[>).member` or `….member(args)`, with no operator,
`!` or trailing closure. Lexical, not a type checker.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

from glass_check import code_only

MACRO_RE = re.compile(r"#(?:expect|require)\(")
PREFIX_RE = re.compile(r"^(?:try[?!]?|await)\s+")
MEMBER_RE = re.compile(r"\.\s*[A-Za-z_]\w*")
OPEN, CLOSE = "([{", ")]}"

MESSAGE = (
    "[expect-swallowed] `#expect((…?.…).member(…))` compiles to a check whose result is dropped, "
    "so it always passes. Bind the receiver with a separate `let`, then `#expect(value.member(…))`."
)


def matching(text: str, start: int) -> int:
    depth = 0
    for i in range(start, len(text)):
        if text[i] in OPEN:
            depth += 1
        elif text[i] in CLOSE:
            depth -= 1
            if depth == 0:
                return i
    return -1


def first_argument(text: str, start: int, end: int) -> str:
    depth = 0
    for i in range(start, end):
        if text[i] in OPEN:
            depth += 1
        elif text[i] in CLOSE:
            depth -= 1
        elif text[i] == "," and depth == 0:
            return text[start:i]
    return text[start:end]


def swallowed(condition: str) -> bool:
    cond = condition.strip()
    while (m := PREFIX_RE.match(cond)):
        cond = cond[m.end():]
    if not cond.startswith("("):
        return False
    close = matching(cond, 0)
    if close < 0:
        return False
    group = cond[1:close]
    if not re.search(r"\?\s*[.\[]", group):
        return False
    rest = cond[close + 1:].strip()
    member = MEMBER_RE.match(rest)
    if not member:
        return False
    rest = rest[member.end():].strip()
    if rest.startswith("("):
        end = matching(rest, 0)
        return end == len(rest) - 1
    return rest == ""


def check_expect_swallowed(path: str, source: str, errors: list[str]) -> None:
    masked = code_only(source)
    for m in MACRO_RE.finditer(masked):
        open_paren = m.end() - 1
        close = matching(masked, open_paren)
        if close < 0:
            continue
        if swallowed(first_argument(masked, open_paren + 1, close)):
            line = source.count("\n", 0, m.start()) + 1
            errors.append(f"{path}:{line}: {MESSAGE}")


def check(errors: list[str], root: Path | None = None) -> int:
    root = root or Path(__file__).resolve().parent.parent
    count = 0
    for directory in ("OpenCodeTests", "OpenCodeUITests"):
        for path in sorted((root / directory).rglob("*.swift")):
            count += 1
            check_expect_swallowed(path.relative_to(root).as_posix(), path.read_text(encoding="utf-8"), errors)
    return count


if __name__ == "__main__":
    problems: list[str] = []
    check(problems)
    for problem in problems:
        print(problem, file=sys.stderr)
    sys.exit(1 if problems else 0)
