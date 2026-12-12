#!/usr/bin/env python3
"""Generate and check the test tiers' Xcode test plans from TestPlans/tiers.json.

tiers.json holds the shape (areas in order, titles, smoke); each area's paths and
tests live in its own fragment, TestPlans/tiers.d/<area>.json (also core, perf,
motion and lab), merged on read so branches filing tests in different areas never
edit the same file.

  scripts/test-plans.py               regenerate TestPlans/*.xctestplan
  scripts/test-plans.py --check       fail if a plan is stale, a UI test has no tier, or
                                      TestPlans/quarantine.json is malformed (scripts/quarantine.py)
  scripts/test-plans.py --list PLAN   print PLAN's OpenCodeUITests identifiers, one per line
  scripts/test-plans.py --changed [BASE]
                                      areas the diff from BASE (default: merge-base with
                                      anomaly/main, plus uncommitted changes) touches, one per
                                      line: area names, then `motion` and/or `full` when
                                      motion or shared plumbing changed

A UI test file needn't touch tiers.json: a `// test-tier: <area|perf|motion|lab>`
line near its top files every test in it that tiers.json doesn't name, and
classes named *CompareTests, *TourTests, *DemoTests or *StillsTests default to
lab. tiers.json still wins for anything it lists.

Plans: Unit (scheme OpenCode, every OpenCodeTests test) and, for scheme
OpenCodeApprovals, All (every UI test, the scheme's default, so any
-only-testing still works), Smoke, Full (every UI test but motion and lab),
Motion, and one plan per area. See TestPlans/README.md.
"""
import fnmatch, json, re, subprocess, sys, uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PLANS = ROOT / "TestPlans"


def merge_tiers(base, extra, where="tiers"):
    """Objects merge key by key (base's order first), lists concatenate without repeats."""
    if isinstance(base, dict) and isinstance(extra, dict):
        out = dict(base)
        for key, value in extra.items():
            out[key] = merge_tiers(base[key], value, f"{where}.{key}") if key in base else value
        return out
    if isinstance(base, list) and isinstance(extra, list):
        return base + [x for x in extra if x not in base]
    if base == extra:
        return base
    raise SystemExit(f"TestPlans/tiers.d: `{where}` is set twice with different values")


def load_tiers():
    """tiers.json plus every TestPlans/tiers.d/*.json fragment, in name order."""
    tiers = json.loads((PLANS / "tiers.json").read_text())
    for frag in sorted((PLANS / "tiers.d").glob("*.json")):
        tiers = merge_tiers(tiers, json.loads(frag.read_text()), frag.stem)
    return tiers


TIERS = load_tiers()
UI = "OpenCodeUITests"
UNIT = "OpenCodeTests"


TIER_HEADER = re.compile(r"^//\s*test-tier:\s*(\S+)\s*$")
LAB_SUFFIXES = ("CompareTests", "TourTests", "DemoTests", "StillsTests")
FILE_TIERS = {}  # class: tier from its file's `// test-tier:` line


def ui_tests():
    """{class: [test methods]} for every XCTestCase subclass declared in OpenCodeUITests."""
    classes = {}
    for f in sorted((ROOT / UI).glob("*.swift")):
        current = None
        lines = f.read_text().splitlines()
        tier = next((m.group(1) for line in lines[:20] if (m := TIER_HEADER.match(line))), None)
        for line in lines:
            m = re.match(r"^(?:final )?class (\w+)\s*:\s*(\w+)", line)
            if m:
                current = m.group(1)
                classes.setdefault(current, [])
                if tier:
                    FILE_TIERS[current] = tier
                continue
            # A class's tests split across files (`SessionLabTests+Steering.swift`).
            m = re.match(r"^extension (\w+)\s*\{", line)
            if m:
                current = m.group(1)
                classes.setdefault(current, [])
                continue
            m = re.match(r"^\s*(?:@MainActor )?func (test\w+)\(", line)
            if m and current:
                classes[current].append(m.group(1))
    return {c: t for c, t in classes.items() if t}


def target_ids():
    pbx_path = ROOT / "OpenCode.xcodeproj" / "project.pbxproj"
    if not pbx_path.exists():
        subprocess.run([str(ROOT / "scripts" / "ensure-project.sh")], cwd=ROOT, check=True)
    pbx = pbx_path.read_text()
    ids = {}
    for name in (UI, UNIT, "OpenCode"):
        m = re.search(r"\n\t\t([0-9A-F]{24}) /\* %s \*/ = \{\n\t\t\tisa = PBXNativeTarget;" % name, pbx)
        if not m:
            sys.exit(f"test-plans: no PBXNativeTarget {name} in project.pbxproj (run scripts/ensure-project.sh)")
        ids[name] = m.group(1)
    return ids


def tier_group(tier):
    """tiers.json's list for a `// test-tier:` value, or None."""
    if tier in TIERS["areas"]:
        return TIERS["areas"][tier]["tests"]
    if tier in ("perf", "motion", "lab"):
        return TIERS[tier]["tests"]
    return None


def file_unlisted(classes):
    """Add each test tiers.json doesn't name to its file's tier (or lab, by name); the problems."""
    listed = set()
    for _, idents in groups():
        for ident in idents:
            listed.update(expand(ident, classes) or [])
    problems = []
    for cls, tests in classes.items():
        tier = FILE_TIERS.get(cls) or ("lab" if cls.endswith(LAB_SUFFIXES) else None)
        unlisted = [f"{cls}/{t}" for t in tests if f"{cls}/{t}" not in listed]
        if not tier or not unlisted:
            continue
        group = tier_group(tier)
        if group is None:
            problems.append(f"{cls}: unknown test-tier `{tier}` (an area, perf, motion or lab)")
            continue
        group.extend([cls] if len(unlisted) == len(tests) else unlisted)
    return problems


def groups():
    """(group name, identifiers) for every tier group that partitions the UI tests."""
    out = [(f"area:{a}", v["tests"]) for a, v in TIERS["areas"].items()]
    out += [("perf", TIERS["perf"]["tests"]), ("motion", TIERS["motion"]["tests"]), ("lab", TIERS["lab"]["tests"])]
    return out


def expand(ident, classes):
    cls, _, method = ident.partition("/")
    if cls not in classes:
        return None
    if method:
        return [ident] if method in classes[cls] else None
    return [f"{cls}/{t}" for t in classes[cls]]


def check_assignments(classes):
    problems = []
    owner = {}
    for name, idents in groups():
        for ident in idents:
            tests = expand(ident, classes)
            if tests is None:
                problems.append(f"{name}: {ident} isn't a UI test")
                continue
            for t in tests:
                if t in owner:
                    problems.append(f"{t} is in both {owner[t]} and {name}")
                owner[t] = name
    for ident in TIERS["smoke"]:
        tests = expand(ident, classes)
        if tests is None:
            problems.append(f"smoke: {ident} isn't a UI test")
        elif any(owner.get(t, "").startswith(("lab", "motion")) for t in tests):
            problems.append(f"smoke: {ident} is a lab or motion test")
    for cls, tests in classes.items():
        for t in tests:
            if f"{cls}/{t}" not in owner:
                problems.append(f"{cls}/{t} has no tier: add `// test-tier: <area|perf|motion|lab>` to its file"
                                " (or list it in TestPlans/tiers.json)")
    return problems


def selected(plan):
    if plan == "Smoke":
        return TIERS["smoke"]
    if plan == "Motion":
        return TIERS["motion"]["tests"]
    if plan == "Full":
        return [i for a in TIERS["areas"].values() for i in a["tests"]] + TIERS["perf"]["tests"]
    for a, v in TIERS["areas"].items():
        if v["title"].split()[0] == plan:
            return v["tests"]
    sys.exit(f"test-plans: no plan {plan}")


def area_plan_name(area):
    return TIERS["areas"][area]["title"].split()[0]


def plan_json(name, target, ident, selected_tests=None, skipped_tests=None, parallelizable=None):
    entry = {}
    if parallelizable is not None:
        entry["parallelizable"] = parallelizable
    if selected_tests is not None:
        entry["selectedTests"] = sorted(f"{t}()" if "/" in t else t for t in selected_tests)
    if skipped_tests is not None:
        entry["skippedTests"] = sorted(f"{t}()" if "/" in t else t for t in skipped_tests)
    entry["target"] = {"containerPath": "container:OpenCode.xcodeproj", "identifier": ident, "name": target}
    plan = {
        "configurations": [{
            "id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"opencode-ios/testplan/{name}")).upper(),
            "name": "Default",
            "options": {},
        }],
        "defaultOptions": {"codeCoverage": False},
        "testTargets": [entry],
        "version": 1,
    }
    return json.dumps(plan, indent=2, sort_keys=True) + "\n"


def generate():
    ids = target_ids()
    ui = lambda name, **kw: plan_json(name, UI, ids[UI], parallelizable=False, **kw)
    plans = {
        "Unit": plan_json("Unit", UNIT, ids[UNIT]),
        "All": ui("All"),
        "Smoke": ui("Smoke", selected_tests=selected("Smoke")),
        "Full": ui("Full", skipped_tests=TIERS["motion"]["tests"] + TIERS["lab"]["tests"]),
        "Motion": ui("Motion", selected_tests=selected("Motion")),
    }
    for area, v in TIERS["areas"].items():
        name = area_plan_name(area)
        plans[name] = ui(name, selected_tests=v["tests"])
    return plans


def changed(base):
    def git(*a):
        return subprocess.run(["git", *a], cwd=ROOT, capture_output=True, text=True).stdout.split()
    if not base:
        mb = git("merge-base", "HEAD", "anomaly/main")
        base = mb[0] if mb else "HEAD"
    files = set(git("diff", "--name-only", base)) | set(git("ls-files", "--others", "--exclude-standard"))
    match = lambda paths: any(fnmatch.fnmatch(f, p) or fnmatch.fnmatch(f, p.replace("/**", "/*")) for f in files for p in paths)
    out = [a for a, v in TIERS["areas"].items() if match(v["paths"])]
    if match(TIERS["motion"]["paths"]):
        out.append("motion")
    if match(TIERS["core"]["paths"]):
        out.append("full")
    return out


def quarantine_problems(classes):
    import importlib.util
    spec = importlib.util.spec_from_file_location("quarantine", ROOT / "scripts" / "quarantine.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.check({f"{UI}/{c}/{t}" for c, tests in classes.items() for t in tests})


def main(argv):
    classes = ui_tests()
    header_problems = file_unlisted(classes)
    if argv[:1] == ["--list"]:
        plan = argv[1]
        idents = selected(plan)
        for i in idents:
            if expand(i, classes) is None:
                sys.exit(f"test-plans: {i} isn't a UI test")
            print(i)
        return 0
    if argv[:1] == ["--changed"]:
        print("\n".join(changed(argv[1] if len(argv) > 1 else None)))
        return 0
    problems = header_problems + check_assignments(classes)
    plans = generate()
    if argv[:1] == ["--check"]:
        for name, text in plans.items():
            path = PLANS / f"{name}.xctestplan"
            if not path.exists() or path.read_text() != text:
                problems.append(f"{path.relative_to(ROOT)} is stale: run scripts/test-plans.py")
        problems += quarantine_problems(classes)
        for p in problems:
            print(p, file=sys.stderr)
        total = sum(len(t) for t in classes.values())
        if not problems:
            print(f"test-plans: {total} UI tests, each in one tier; plans up to date")
        return 1 if problems else 0
    for p in problems:
        print(p, file=sys.stderr)
    for name, text in plans.items():
        (PLANS / f"{name}.xctestplan").write_text(text)
    print(f"test-plans: wrote {len(plans)} plans to TestPlans/")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
