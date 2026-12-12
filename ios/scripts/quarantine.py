#!/usr/bin/env python3
"""UI test quarantine (TestPlans/quarantine.json), read by the release gates.

  scripts/quarantine.py --check                  validate the file (run by correct-check
                                                 and test-plans.py --check)
  scripts/quarantine.py list                     active and expired entries
  scripts/quarantine.py classify smoke|tap|inset LOG
                                                 exit 0 when every failure in a failed gate's
                                                 log is a quarantined UI test (prints one
                                                 `quarantined:` line each); exit 1 otherwise

An entry names one UI test, why it's quarantined, the card tracking the fix, the
day it was added and when it expires, at most 7 days later. A failure in an
active entry's test warns instead of blocking the release gates (smoke UI, tap
audit, inset audit). Unit tests, the build, lint and correct-check always block,
and so does a gate whose log shows anything but quarantined test failures. An
expired entry blocks again: fix the test or renew the entry with a new date and
a reason.
"""
from __future__ import annotations

import datetime as dt
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FILE = ROOT / "TestPlans" / "quarantine.json"
MAX_DAYS = 7
ID = re.compile(r"^OpenCodeUITests/[A-Za-z_][A-Za-z0-9_]*/test[A-Za-z0-9_]*$")
CARD = re.compile(r"^OC-\d+$")
CASE = re.compile(r"Test Case '-\[OpenCodeUITests\.(\w+) (\w+)\]' (passed|failed|skipped)")
FINISHED = {
    "smoke": re.compile(r"^test-tier: smoke finished in \d+ s, exit (\d+)"),
    "tap": re.compile(r"^tap-audit: finished in \d+ s, exit (\d+)"),
    "inset": re.compile(r"^inset-audit: finished in \d+ s, exit (\d+)"),
}
# Anything like these in the deciding attempt means more went wrong than a test failing.
HARD = re.compile(r"\*\* BUILD FAILED \*\*|unexpected exit|Test crashed|crashed with signal|"
                  r"never began executing tests|Testing failed:|test-tier: build-for-testing failed")
# What the job runner prints after the run: its result bundle summaries, where
# `  x <id>: …` names each failed test (a unit test there doesn't match, so it blocks).
# Each gate attempt is its own job, so these lines belong to the deciding attempt.
# Only these known runner lines may follow it; anything else blocks.
_B = r"[\w./-]+\.xcresult"
_SIZE = r"\d+(\.\d+)? (B|KB|MB|GB)"
EXIT_LINE = re.compile(r"^mac-remote: exit (\d+) · out \S+ \(log and summary: hivemind fetch [\d-]+\)$")
AFTER_OK = re.compile(
    rf"^mac-remote: (?:[\w.-]+/)*(?!unit-)[\w.-]+\.xcresult: (Passed|Failed) · \d+ passed, \d+ failed, \d+ skipped \(\d+s\)$"
    rf"|^mac-remote: (?:[\w.-]+/)*unit-\d+\.xcresult: Passed · \d+ passed, 0 failed, \d+ skipped \(\d+s\)$"
    rf"|^mac-remote: {_B} \({_SIZE}\) stays on [\w-]+; summary in {_B}\.summary\.json"
    rf"(, \d+ failure attachment\(s\) \({_SIZE}\) in {_B}\.failed-attachments)?; fetch it: hivemind fetch [\d-]+ {_B}$"
    r"|^mac-remote: exit \d+ · out \S+ \(log and summary: hivemind fetch [\d-]+\)$"
    r"|^mac-remote: releasing lane \d+$"
    r"|^  x OpenCodeUITests/\w+/\w+: "
    r"|^k=\d+$"
    r"|^ControlSocket \S+ already exists, disabling multiplexing$")
SUMMARY_FAIL = re.compile(r"^  x (OpenCodeUITests/\w+/\w+)")


def load(path: Path = FILE) -> list[dict]:
    if not path.exists():
        return []
    data = json.loads(path.read_text())
    if not isinstance(data, dict) or not isinstance(data.get("tests"), list):
        raise ValueError(f"{path.name}: expected an object with a \"tests\" list")
    return data["tests"]


def validate(entries: list[dict], today: dt.date, known: set[str] | None = None) -> tuple[list[str], list[str]]:
    """Returns (errors, warnings). Expired entries are warnings here; the gates block on them."""
    errors, warnings, seen = [], [], set()
    for i, e in enumerate(entries):
        where = f"quarantine.json entry {i + 1}"
        if not isinstance(e, dict):
            errors.append(f"{where}: not an object")
            continue
        extra = set(e) - {"id", "reason", "card", "added", "expires"}
        if extra:
            errors.append(f"{where}: unknown fields {sorted(extra)}")
        tid = e.get("id", "")
        if not isinstance(tid, str) or not ID.match(tid):
            errors.append(f"{where}: id must be OpenCodeUITests/<Class>/<test…>, got {tid!r}")
        elif tid in seen:
            errors.append(f"{where}: {tid} is listed twice")
        elif known is not None and tid not in known:
            errors.append(f"{where}: {tid} isn't a UI test")
        seen.add(tid)
        if not isinstance(e.get("reason"), str) or not e["reason"].strip():
            errors.append(f"{where}: reason is required")
        if not isinstance(e.get("card"), str) or not CARD.match(e["card"]):
            errors.append(f"{where}: card must look like OC-123, got {e.get('card')!r}")
        try:
            added = dt.date.fromisoformat(e.get("added", ""))
            expires = dt.date.fromisoformat(e.get("expires", ""))
        except (TypeError, ValueError):
            errors.append(f"{where}: added and expires must be YYYY-MM-DD dates")
            continue
        if added > today:
            errors.append(f"{where}: added {added} is in the future")
        if expires < added:
            errors.append(f"{where}: expires {expires} is before added {added}")
        elif (expires - added).days > MAX_DAYS:
            errors.append(f"{where}: expires {expires} is more than {MAX_DAYS} days after added {added}")
        if expires < today:
            warnings.append(f"{where}: {tid} expired on {expires} and blocks the gates again")
    return errors, warnings


def active(entries: list[dict], today: dt.date) -> dict[str, dict]:
    return {e["id"]: e for e in entries if dt.date.fromisoformat(e["expires"]) >= today}


def failed_tests(log: str) -> list[str]:
    last: dict[str, str] = {}
    for m in CASE.finditer(log):
        last[f"OpenCodeUITests/{m.group(1)}/{m.group(2)}"] = m.group(3)
    return sorted(t for t, s in last.items() if s == "failed")


def classify(kind: str, log: str, entries: list[dict], today: dt.date) -> tuple[bool, list[str]]:
    """(warn_only, lines). warn_only is True only when every failure is a quarantined UI test."""
    lines = log.splitlines()
    ends = [i for i, l in enumerate(lines) if FINISHED[kind].match(l)]
    if not ends:
        return False, [f"{kind}: the run didn't finish its tests (build, lint, harness or infrastructure)"]
    # Decide on the last attempt alone (the inset gate retries once), and only
    # when nothing but the job runner's own lines follows it.
    last = ends[-1]
    start = ends[-2] + 1 if len(ends) > 1 else 0
    attempt, after = lines[start:last + 1], lines[last + 1:]
    if any(l.strip() and not AFTER_OK.match(l) for l in after):
        return False, [f"{kind}: more ran after the last finished attempt (a retry or a later failure)"]
    code = FINISHED[kind].match(lines[last]).group(1)
    exits = [m.group(1) for l in after if (m := EXIT_LINE.match(l))]
    if any(l.startswith("mac-remote: ") for l in after) and exits != [code]:
        return False, [f"{kind}: the job's exit ({', '.join(exits) or 'missing'}) isn't the tests' exit {code} (infrastructure)"]
    hard = next((l for l in attempt if HARD.search(l)), None)
    if hard:
        return False, [f"{kind}: {hard.strip()[:160]}"]
    if kind == "smoke":
        if "test-tier: unit exit 0" not in attempt:
            return False, ["smoke: unit tests didn't pass (or didn't run)"]
    failed = sorted(set(failed_tests("\n".join(attempt)))
                    | {m.group(1) for l in after if (m := SUMMARY_FAIL.match(l))})
    if not failed:
        return False, [f"{kind}: failed without a failed UI test (crash, timeout or harness)"]
    quarantined = active(entries, today)
    every = {e["id"]: e for e in entries}
    out, blocking = [], []
    for t in failed:
        e = quarantined.get(t)
        if e:
            out.append(f"quarantined: {t} failed ({e['card']}, until {e['expires']}): {e['reason']}")
        elif t in every:
            blocking.append(f"{t} failed; its quarantine expired on {every[t]['expires']}")
        else:
            blocking.append(f"{t} failed")
    if blocking:
        return False, blocking + out
    return True, out


def self_test() -> None:
    today = dt.date(2026, 10, 21)
    good = {"id": "OpenCodeUITests/TapTargetAuditTests/testA", "reason": "flaky", "card": "OC-1",
            "added": "2026-10-21", "expires": "2026-10-28"}
    assert validate([good], today) == ([], [])
    assert validate([{**good, "expires": "2026-10-29"}], today)[0], "more than 7 days is rejected"
    assert validate([{**good, "card": "471"}], today)[0]
    assert validate([{**good, "id": "TapTargetAuditTests/testA"}], today)[0]
    assert validate([good, good], today)[0], "duplicates are rejected"
    assert validate([good], today, known={"OpenCodeUITests/X/testB"})[0], "unknown tests are rejected"
    old = {**good, "added": "2026-10-10", "expires": "2026-10-17"}
    errors, warnings = validate([old], today)
    assert not errors and len(warnings) == 1, "an expired entry is valid but warned about"
    fail = "Test Case '-[OpenCodeUITests.TapTargetAuditTests testA]' failed (1.0 seconds).\n"
    passed_b = "Test Case '-[OpenCodeUITests.TapTargetAuditTests testB]' passed (1.0 seconds).\n"
    tap_done = "tap-audit: finished in 10 s, exit 65 (result bundle x)\n"
    assert classify("tap", fail + passed_b + tap_done, [good], today)[0]
    assert not classify("tap", fail + tap_done, [old], today)[0], "expired blocks"
    assert not classify("tap", fail + tap_done, [], today)[0]
    assert not classify("tap", fail, [good], today)[0], "an unfinished run blocks"
    assert not classify("tap", tap_done, [good], today)[0], "no failed test blocks"
    other = "Test Case '-[OpenCodeUITests.Other testC]' failed (1.0 seconds).\n"
    assert not classify("tap", fail + other + tap_done, [good], today)[0], "any other failure blocks"
    retried = fail + "Test Case '-[OpenCodeUITests.Other testC]' passed (1.0 seconds).\n"
    assert classify("tap", retried + tap_done, [good], today)[0]
    smoke_done = "test-tier: smoke finished in 10 s, exit 65 (result bundles in x)\n"
    assert classify("smoke", "test-tier: unit exit 0\n" + fail + smoke_done, [good], today)[0]
    assert not classify("smoke", "test-tier: unit exit 65\n" + fail + smoke_done, [good], today)[0], "unit blocks"
    assert not classify("smoke", fail + smoke_done, [good], today)[0], "no unit result blocks"
    assert not classify("smoke", "test-tier: unit exit 0\ntest-tier: build-for-testing failed Smoke\n"
                        + fail + smoke_done, [good], today)[0], "a UI build failure blocks"
    inset_done = "inset-audit: finished in 10 s, exit 65 (crops)\n"
    inset_fail = "Test Case '-[OpenCodeUITests.TapTargetAuditTests testA]' failed (1.0 seconds).\n"
    retry_build_failed = inset_fail + inset_done + "gates: inset audit failed once; retrying\n** BUILD FAILED **\n"
    assert not classify("inset", retry_build_failed, [good], today)[0], "a failed retry after a finished attempt blocks"
    retried_ok = "Test Case '-[OpenCodeUITests.Other testC]' failed (1.0 seconds).\n" + inset_done \
        + "gates: inset audit failed once; retrying\n" + inset_fail + inset_done \
        + "mac-remote: exit 65 · out /o (log and summary: hivemind fetch 1-2-3)\n"
    assert classify("inset", retried_ok, [good], today)[0], "only the last attempt decides"
    summary_other = fail + tap_done + "  x OpenCodeUITests/Other/testC: failed\n"
    ex = "mac-remote: exit 65 · out /o (log and summary: hivemind fetch 1-2-3)\n"
    assert classify("tap", fail + tap_done + ex, [good], today)[0]
    assert not classify("tap", fail + tap_done + ex.replace(")\n", "); fetch failed\n"), [good], today)[0], "suffixes block"
    assert not classify("tap", fail + tap_done + "mac-remote: releasing lane 7\n", [good], today)[0], "runner output without its exit blocks"
    mux = "mux_client_request_session: session request failed: Session open refused by peer\n"
    assert not classify("tap", fail + tap_done + mux + ex, [good], today)[0], "ssh failures block"
    assert not classify("tap", summary_other, [good], today)[0], "a failure only the bundle summary names blocks"
    summary_unit = fail + tap_done + "  x OpenCodeTests/UnitSuite/testD: failed\n"
    assert not classify("tap", summary_unit, [good], today)[0], "a unit failure in the summary blocks"
    assert not classify("tap", fail + tap_done + "mac-remote: exit 1 · out /o (log and summary: hivemind fetch 1-2-3)\n",
                        [good], today)[0], "infra exit blocks"
    assert not classify("tap", fail + tap_done + "hivemind: exit 1\n", [good], today)[0], "runner lines block"
    assert not classify("tap", fail + tap_done + "mac-remote: fetch failed\n", [good], today)[0], "runner errors block"
    assert not classify("tap", fail + tap_done + "mac-remote: runner crashed\n", [good], today)[0], "unknown runner lines block"
    assert not classify("tap", fail + tap_done + "mac-remote: connection lost\n", [good], today)[0]
    bundle = "mac-remote: tap-audit-1.xcresult: Failed · 3 passed, 1 failed, 0 skipped (450s)\n"
    kept = ("mac-remote: tap-audit-1.xcresult (57.4 MB) stays on mini; summary in tap-audit-1.xcresult.summary.json, "
            "1 failure attachment(s) (412 B) in tap-audit-1.xcresult.failed-attachments; fetch it: hivemind fetch 1-2-3 tap-audit-1.xcresult\n")
    assert classify("tap", fail + tap_done + bundle + kept + ex, [good], today)[0]
    unit_failed = "mac-remote: unit-9.xcresult: Failed · 3 passed, 1 failed, 0 skipped (5s)\n"
    assert not classify("tap", fail + tap_done + unit_failed + ex, [good], today)[0], "a failed unit bundle blocks"
    for prefixed in ("./unit-9", "out/unit-9", "a/b/unit-9"):
        line = unit_failed.replace("unit-9", prefixed)
        assert not classify("tap", fail + tap_done + line + ex, [good], today)[0], f"{prefixed} failing blocks"
    crash = fail + "Restarting after unexpected exit, crash, or test timeout\n" + tap_done
    assert not classify("tap", crash, [good], today)[0], "a crash blocks"


def ui_test_ids() -> set[str] | None:
    try:
        sys.path.insert(0, str(ROOT / "scripts"))
        import importlib.util
        spec = importlib.util.spec_from_file_location("test_plans", ROOT / "scripts" / "test-plans.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return {f"OpenCodeUITests/{c}/{t}" for c, tests in mod.ui_tests().items() for t in tests}
    except Exception:
        return None


def check(known: set[str] | None = None) -> list[str]:
    """Errors for test-plans.py --check and correct-check; prints expiry warnings."""
    self_test()
    try:
        entries = load()
    except (ValueError, json.JSONDecodeError) as e:
        return [f"TestPlans/quarantine.json: {e}"]
    errors, warnings = validate(entries, dt.date.today(), known)
    for w in warnings:
        print(f"warning: {w}", file=sys.stderr)
    return errors


def main(argv: list[str]) -> int:
    if argv[:1] == ["--check"]:
        errors = check(ui_test_ids())
        for e in errors:
            print(e, file=sys.stderr)
        if not errors:
            print(f"quarantine: {len(load())} entries, valid")
        return 1 if errors else 0
    if argv[:1] == ["list"]:
        today = dt.date.today()
        for e in load():
            state = "active" if dt.date.fromisoformat(e["expires"]) >= today else "EXPIRED"
            print(f"{state:7} {e['id']} ({e['card']}, until {e['expires']}): {e['reason']}")
        return 0
    if argv[:1] == ["classify"] and len(argv) == 3 and argv[1] in FINISHED:
        try:
            entries = load()
            errors, _ = validate(entries, dt.date.today())
        except (ValueError, json.JSONDecodeError) as e:
            errors = [str(e)]
        if errors:
            print("quarantine.json is invalid, so nothing is quarantined: " + "; ".join(errors))
            return 1
        warn_only, lines = classify(argv[1], Path(argv[2]).read_text(errors="replace"), entries, dt.date.today())
        print("\n".join(lines))
        return 0 if warn_only else 1
    print(__doc__, file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
