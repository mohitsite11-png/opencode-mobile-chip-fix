#!/usr/bin/env python3
"""Git merge drivers for the files every branch touches but nobody edits by hand.

  scripts/merge-driver.py install      point this clone's git config at the drivers
                                        (shared by every worktree; idempotent)
  scripts/merge-driver.py self-test    check each driver on fixtures

Git calls the rest through .gitattributes with the base (%O), ours (%A, which
receives the result) and theirs (%B). A driver exits 0 when it merged cleanly
and 1 to leave a normal conflict.

  ratchets O A B    scripts/ratchets.d/*.txt: per line, the lower ceiling wins; a line
                    either side removed (its file split or shrank) stays removed.
  plan O A B        TestPlans/*.xctestplan: a three-way merge of each target's
                    selected and skipped tests. `scripts/test-plans.py --check` vouches
                    for the result.
  json O A B        TestPlans/tiers.json and tiers.d/*.json: a three-way merge of objects and string
                    lists (both sides' additions kept, in order).

Note: `OpenCode.xcodeproj` is generated deterministically from `Project.swift`
via `scripts/ensure-project.sh` and gitignored, so `project.pbxproj` never
needs a merge driver.
"""
import json, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

DRIVERS = {
    "ratchets": ("ratchets: lower ceiling wins", "ratchets"),
    "testplan": ("generated test plans", "plan"),
    "tiersjson": ("test tiers JSON", "json"),
}


def install() -> int:
    for name, (label, command) in DRIVERS.items():
        # An older checkout without this script still gets an ordinary text merge.
        driver = (f"test -f scripts/merge-driver.py && python3 scripts/merge-driver.py {command} %O %A %B"
                  f" || git merge-file -L ours -L base -L theirs %A %O %B")
        for key, value in ((f"merge.{name}.name", label), (f"merge.{name}.driver", driver)):
            current = subprocess.run(["git", "config", "--get", key], cwd=ROOT, capture_output=True, text=True).stdout.strip()
            if current != value:
                subprocess.run(["git", "config", key, value], cwd=ROOT, check=True)
    print("merge-driver: installed " + ", ".join(DRIVERS))
    return 0


# ---- three-way helpers ----

def merge_list(base: list, ours: list, theirs: list) -> list:
    """Ours in order plus theirs' additions; drops what either side removed."""
    removed = {x for x in base if x not in ours or x not in theirs}
    out = [x for x in ours if x not in removed]
    out += [x for x in theirs if x not in removed and x not in out]
    return out


class Conflict(Exception):
    pass


def merge_value(base, ours, theirs):
    if ours == theirs:
        return ours
    if ours == base:
        return theirs
    if theirs == base:
        return ours
    if isinstance(ours, dict) and isinstance(theirs, dict):
        base = base if isinstance(base, dict) else {}
        out = {}
        for key in list(ours) + [k for k in theirs if k not in ours]:
            missing = object()
            b, o, t = base.get(key, missing), ours.get(key, missing), theirs.get(key, missing)
            if o is missing or t is missing:
                if key in base and (o is missing and t == b or t is missing and o == b):
                    continue  # one side deleted it, the other left it alone
                if key not in base:
                    out[key] = o if t is missing else t
                    continue
                raise Conflict(key)
            out[key] = merge_value(None if b is missing else b, o, t)
        return out
    if isinstance(ours, list) and isinstance(theirs, list) and all(isinstance(x, str) for x in ours + theirs):
        return merge_list(base if isinstance(base, list) else [], ours, theirs)
    if isinstance(ours, list) and isinstance(theirs, list) and isinstance(base, list) and len(base) == len(ours) == len(theirs):
        return [merge_value(b, o, t) for b, o, t in zip(base, ours, theirs)]  # a plan's test targets
    raise Conflict(repr(ours)[:60])


# ---- ratchets ----

def parse_ratchets(text: str) -> dict[tuple[str, str], int]:
    out = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        rule, path, count = line.split()
        out[(rule, path)] = int(count)
    return out


def merge_ratchets(base: str, ours: str, theirs: str) -> str:
    b, o, t = parse_ratchets(base), parse_ratchets(ours), parse_ratchets(theirs)
    out = {}
    for key in o.keys() | t.keys():
        if key in o and key in t:
            # Three-way: a side that left the line alone takes the other
            # side's change, so a raise on main survives an older branch.
            if key in b and o[key] == b[key]:
                out[key] = t[key]
            elif key in b and t[key] == b[key]:
                out[key] = o[key]
            else:
                out[key] = min(o[key], t[key])
        elif key not in b:
            out[key] = o.get(key, t.get(key))
        # else: one side removed the line, so the file is under the limit there.
    return "".join(f"{rule} {path} {n}\n" for (rule, path), n in sorted(out.items()))


# ---- test plans ----

def merge_plan(base: str, ours: str, theirs: str) -> str:
    b, o, t = json.loads(base) if base.strip() else {}, json.loads(ours), json.loads(theirs)
    merged = merge_value(b, o, t)
    for target in merged.get("testTargets", []):
        for key in ("selectedTests", "skippedTests"):
            if key in target:
                target[key] = sorted(target[key])
    return json.dumps(merged, indent=2, sort_keys=True) + "\n"


def merge_json(base: str, ours: str, theirs: str) -> str:
    b = json.loads(base) if base.strip() else {}
    return json.dumps(merge_value(b, json.loads(ours), json.loads(theirs)), indent=2, ensure_ascii=False) + "\n"


# ---- entry ----

MERGERS = {"ratchets": merge_ratchets, "plan": merge_plan, "json": merge_json}


def self_test() -> int:
    assert merge_list(["a", "b"], ["a", "b", "c"], ["a", "d"]) == ["a", "c", "d"]
    base = "file-length A.swift 1500\nfile-length B.swift 1300\nfile-length C.swift 1400\n"
    ours = "file-length A.swift 1490\nfile-length B.swift 1310\nfile-length C.swift 1400\nfile-length D.swift 1250\n"
    theirs = "file-length A.swift 1495\nfile-length B.swift 1290\nempty-catch E.swift 1\n"
    assert merge_ratchets(base, ours, theirs) == (
        "empty-catch E.swift 1\nfile-length A.swift 1490\nfile-length B.swift 1290\nfile-length D.swift 1250\n"
    ), merge_ratchets(base, ours, theirs)
    raised = "file-length A.swift 1510\nfile-length B.swift 1300\nfile-length C.swift 1400\n"
    assert merge_ratchets(base, raised, base) == raised, "a raise survives a side that left it alone"
    assert merge_ratchets(base, base, raised) == raised
    plan = lambda tests: json.dumps({"testTargets": [{"selectedTests": tests, "target": {"name": "UI"}}], "version": 1})
    merged = json.loads(merge_plan(plan(["A", "B"]), plan(["A", "B", "C"]), plan(["B", "D"])))
    assert merged["testTargets"][0]["selectedTests"] == ["B", "C", "D"], merged
    tiers = lambda **kw: json.dumps({"areas": {"voice": {"tests": ["A"], **kw}}})
    assert json.loads(merge_json(tiers(), tiers(paths=["x"]), tiers(tests=["A", "B"])))["areas"]["voice"] == {
        "tests": ["A", "B"], "paths": ["x"]}
    try:
        merge_json(json.dumps({"x": 1}), json.dumps({"x": 2}), json.dumps({"x": 3}))
        raise AssertionError("a scalar both sides changed must conflict")
    except Conflict:
        pass
    print("merge-driver: self-tests ok")
    return 0


def main(argv: list[str]) -> int:
    if argv[:1] == ["install"]:
        return install()
    if argv[:1] == ["self-test"]:
        return self_test()
    if len(argv) < 4 or argv[0] not in MERGERS:
        print(__doc__, file=sys.stderr)
        return 2
    base, ours, theirs = (Path(p).read_text(encoding="utf-8") for p in argv[1:4])
    try:
        Path(argv[2]).write_text(MERGERS[argv[0]](base, ours, theirs), encoding="utf-8")
    except Exception as reason:  # Conflict, or input it can't read: never leave %A without markers.
        print(f"merge-driver {argv[0]}: {reason}; falling back to a text merge", file=sys.stderr)
        return 1 if subprocess.run(["git", "merge-file", "-L", "ours", "-L", "base", "-L", "theirs", *argv[2:3], argv[1], argv[3]]).returncode else 0
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
