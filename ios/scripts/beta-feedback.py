#!/usr/bin/env python3
"""Pull TestFlight beta feedback (screenshots + crashes) for OpenCode iOS.

Wraps the shared `asc` CLI (Anomaly provider, key from providers.json) and
mirrors every submission into `.beta-feedback/` so an agent can read it
locally: metadata, tester comment, screenshots, and crash logs. Crash logs are
symbolicated with `atos` when a matching dSYM is present under
`.beta-feedback/dsyms/<build>/`.

  scripts/beta-feedback.py                 # open (untriaged) items, newest first
  scripts/beta-feedback.py --all           # include done/ignored history
  scripts/beta-feedback.py --since 7d      # recent only
  scripts/beta-feedback.py --build 81      # one build
  scripts/beta-feedback.py --json          # machine-readable summary
  scripts/beta-feedback.py done <id> --commit <sha> [--note "…"]   # mark addressed
  scripts/beta-feedback.py ignore <id> --note "…"                  # mark not actionable
  scripts/beta-feedback.py reopen <id>
  scripts/beta-feedback.py --dsym <path> --build N   # register a dSYM/.xcarchive for a TestFlight build

Triage state lives in .beta-feedback/triage.json (gitignored, per machine).
Submissions stay in App Store Connect so the rest of the team still sees them;
the ledger is what keeps an agent from re-investigating the same report.
"""

from __future__ import annotations

import argparse
import json
from datetime import datetime, timezone
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STORE = ROOT / ".beta-feedback"
LEDGER = STORE / "triage.json"
APP = "ai.opencode.mobilecode"


def load_ledger() -> dict[str, dict]:
    return json.loads(LEDGER.read_text()) if LEDGER.exists() else {}


def save_ledger(ledger: dict[str, dict]) -> None:
    STORE.mkdir(parents=True, exist_ok=True)
    LEDGER.write_text(json.dumps(ledger, indent=2, sort_keys=True) + "\n")


def set_status(submission_id: str, status: str, commit: str | None, note: str | None) -> None:
    ledger = load_ledger()
    if status == "new":
        ledger.pop(submission_id, None)
    else:
        entry = {"status": status, "at": datetime.now(timezone.utc).isoformat(timespec="seconds")}
        if commit:
            entry["commit"] = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", commit], capture_output=True, text=True).stdout.strip() or commit
        if note:
            entry["note"] = note
        ledger[submission_id] = entry
    save_ledger(ledger)
    print(f"{submission_id}: {status}" + (f" ({ledger[submission_id].get('commit', '')} {ledger[submission_id].get('note', '')})".rstrip() if submission_id in ledger else ""))


class AscMissing(Exception):
    """App Store Connect has no such resource (404), e.g. a crash log Apple dropped."""


def asc(*args: str) -> object:
    result = subprocess.run(["asc", *args, "--json"], capture_output=True, text=True)
    if result.returncode != 0:
        message = result.stderr.strip() or result.stdout.strip()
        if "There is no resource of type" in message or "NOT_FOUND" in message:
            raise AscMissing(message)
        sys.exit(f"asc {' '.join(args)} failed:\n{message}")
    return json.loads(result.stdout)


def list_submissions(kind: str, since: str | None, build: str | None) -> list[dict]:
    args = [kind, "list", "--app", APP]
    if since:
        args += ["--since", since]
    if build:
        args += ["--build", build]
    return asc(*args)


def mirror(kind: str, item: dict) -> Path:
    folder = STORE / kind / f"{item['attributes']['createdDate'][:10]}-build{item.get('buildNumber') or 'x'}-{item['id']}"
    meta = folder / "meta.json"
    if not meta.exists():
        folder.mkdir(parents=True, exist_ok=True)
        try:
            asc(kind, "download", "--app", APP, "--id", item["id"], "--output", str(folder))
        except AscMissing as missing:
            print(f"warning: {kind} {item['id']} has no downloadable content in App Store Connect; listing metadata only", file=sys.stderr)
            (folder / "missing.txt").write_text(str(missing) + "\n")
        meta.write_text(json.dumps(item, indent=2) + "\n")
    return folder


def dsym_dir(build: str | None) -> Path | None:
    """Local dSYM folder for a build, fetching it from App Store Connect /
    Xcode Cloud on first use. A `.missing` marker avoids re-asking Apple for
    builds that genuinely have no symbols."""
    if not build:
        return None
    folder = STORE / "dsyms" / str(build)
    if folder.is_dir() and next(folder.rglob("Contents/Resources/DWARF/OpenCode"), None):
        return folder
    if (STORE / "dsyms" / f"{build}.missing").exists():
        return None
    result = subprocess.run(
        ["asc", "builds", "dsym", "--app", APP, "--build", str(build), "--output", str(STORE / "dsyms"), "--json"],
        capture_output=True, text=True,
    )
    if result.returncode != 0 or not folder.is_dir():
        message = (result.stderr or result.stdout).strip()
        if "no dSYM" in message or "dSYMUrl: null" in message or "no ARCHIVE artifact" in message:
            (STORE / "dsyms").mkdir(parents=True, exist_ok=True)
            (STORE / "dsyms" / f"{build}.missing").write_text(message + "\n")
        else:
            print(f"warning: dSYM fetch for build {build} failed transiently: {message.splitlines()[-1][:160]}", file=sys.stderr)
        return None
    for zipped in (STORE / "dsyms").glob(f"{build}-*.zip"):
        zipped.unlink()
    return folder


CRASH_LINE = re.compile(r"^(\d+)\s+OpenCode\s+(0x[0-9a-f]+)\s+(0x[0-9a-f]+)\s+\+\s+\d+$")


def crash_binary_uuid(crash: Path) -> str | None:
    match = re.search(r"^\s+0x[0-9a-f]+ -\s+0x[0-9a-f]+ OpenCode arm64e?\s+<([0-9a-f]{32})>", crash.read_text(errors="replace"), re.M)
    return match.group(1).lower() if match else None


def dsym_uuid(binary: Path) -> str | None:
    out = subprocess.run(["dwarfdump", "--uuid", str(binary)], capture_output=True, text=True).stdout
    match = re.search(r"UUID: ([0-9A-Fa-f-]{36}) \(arm64", out)
    return match.group(1).replace("-", "").lower() if match else None


def symbolicate(crash: Path, dsym: Path) -> Path | None:
    binary = next(dsym.rglob("Contents/Resources/DWARF/OpenCode"), None)
    if binary is None:
        return None
    expected, actual = crash_binary_uuid(crash), dsym_uuid(binary)
    if expected and actual and expected != actual:
        print(f"warning: dSYM UUID {actual} does not match crash binary {expected}; skipping {crash.name}", file=sys.stderr)
        return None
    lines = crash.read_text(errors="replace").splitlines()
    load_by_addr: dict[str, list[tuple[int, str]]] = {}
    for index, line in enumerate(lines):
        match = CRASH_LINE.match(line.strip())
        if match:
            load_by_addr.setdefault(match.group(3), []).append((index, match.group(2)))
    for load, refs in load_by_addr.items():
        result = subprocess.run(
            ["atos", "-arch", "arm64", "-o", str(binary), "-l", load, *(addr for _, addr in refs)],
            capture_output=True, text=True,
        )
        for (index, addr), symbol in zip(refs, result.stdout.splitlines()):
            lines[index] = f"{lines[index]}    // {symbol}"
    out = crash.with_suffix(".symbolicated.crash")
    out.write_text("\n".join(lines) + "\n")
    return out


def crash_headline(crash: Path) -> str:
    text = crash.read_text(errors="replace")
    exc = re.search(r"^Exception Type:\s+(.*)$", text, re.M)
    reason = re.search(r"^Termination Reason:\s+(.*)$", text, re.M)
    frames: list[str] = []
    in_crashed = False
    for line in text.splitlines():
        if re.match(r"^Thread \d+ Crashed:", line):
            in_crashed = True
            continue
        if in_crashed:
            if not line.strip():
                break
            if "OpenCode" in line and len(frames) < 6:
                frames.append(line.strip())
    parts = [exc.group(1) if exc else "?", reason.group(1) if reason else ""]
    return " · ".join(p for p in parts if p) + ("\n      " + "\n      ".join(frames) if frames else "")


def register_dsym(path: Path, build: str) -> None:
    """Keyed on the TestFlight build number, which Xcode Cloud assigns
    server-side; the dSYM's own CFBundleVersion is the committed project
    version and does not match."""
    dsyms = list(path.rglob("OpenCode.app.dSYM")) if path.suffix == ".xcarchive" else [path]
    for dsym in dsyms:
        target = STORE / "dsyms" / build / dsym.name
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists():
            shutil.rmtree(target)
        shutil.copytree(dsym, target)
        print(f"registered dSYM for build {build}: {target}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", nargs="?", choices=["list", "done", "ignore", "reopen"], default="list")
    parser.add_argument("id", nargs="?", help="submission id (for done/ignore/reopen)")
    parser.add_argument("--since", help="ISO date or relative (7d, 48h)")
    parser.add_argument("--build", help="build number")
    parser.add_argument("--all", action="store_true", help="include done/ignored submissions")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--commit", help="commit that addressed the submission (with done)")
    parser.add_argument("--note", help="triage note")
    parser.add_argument("--dsym", type=Path, help="register a .dSYM or .xcarchive for --build and exit")
    args = parser.parse_args()

    if args.action != "list":
        if not args.id:
            sys.exit(f"{args.action} requires a submission id")
        if args.action == "done" and not (args.commit or args.note):
            sys.exit("done requires --commit <sha> and/or --note")
        set_status(args.id, {"done": "done", "ignore": "ignored", "reopen": "new"}[args.action], args.commit, args.note)
        return

    if args.dsym:
        if not args.build:
            sys.exit("--dsym requires --build <TestFlight build number>")
        register_dsym(args.dsym.expanduser().resolve(), args.build)
        return

    ledger = load_ledger()
    summary = []
    hidden = 0
    for kind in ("crashes", "feedback"):
        for item in list_submissions(kind, args.since, args.build):
            folder = mirror(kind, item)
            triage = ledger.get(item["id"], {"status": "new"})
            if triage["status"] != "new" and not args.all:
                hidden += 1
                continue
            attrs = item["attributes"]
            entry = {
                "kind": kind,
                "id": item["id"],
                "status": triage["status"],
                "triage": {k: v for k, v in triage.items() if k != "status"},
                "date": attrs["createdDate"],
                "build": item.get("buildNumber"),
                "device": f"{attrs.get('deviceModel')} / iOS {attrs.get('osVersion')}",
                "tester": item.get("testerEmail") or attrs.get("email"),
                "comment": (attrs.get("comment") or "").strip(),
                "path": str(folder.relative_to(ROOT)),
                "files": sorted(p.name for p in folder.iterdir() if p.name != "meta.json"),
            }
            if kind == "crashes":
                crash = next(folder.glob("*.crash"), None)
                if crash and not crash.name.endswith(".symbolicated.crash"):
                    dsym = dsym_dir(entry["build"])
                    sym = crash.with_suffix(".symbolicated.crash")
                    if dsym and not sym.exists():
                        symbolicate(crash, dsym)
                    entry["symbolicated"] = sym.exists()
                    entry["headline"] = crash_headline(sym if sym.exists() else crash)
            summary.append(entry)

    summary.sort(key=lambda e: e["date"], reverse=True)
    if args.json:
        print(json.dumps(summary, indent=2))
        return
    if not summary:
        print("No open beta feedback." + (f" ({hidden} triaged; --all to show)" if hidden else ""))
        return
    for e in summary:
        tag = "CRASH" if e["kind"] == "crashes" else "FEEDBACK"
        status = "" if e["status"] == "new" else f"  [{e['status'].upper()} {e['triage'].get('commit', '')} {e['triage'].get('note', '')}]".rstrip()
        print(f"{e['date'][:16].replace('T', ' ')}  {tag:8} build {e['build'] or '?':<4} {e['device']:<28} {e['tester'] or '-'}{status}")
        if e["comment"]:
            print(f"      “{e['comment']}”")
        if e.get("headline"):
            print(f"      {e['headline']}" + ("" if e.get("symbolicated") else "\n      (unsymbolicated — register the build's dSYM with --dsym)"))
        print(f"      {e['path']}  [{', '.join(e['files'])}]")
        print(f"      id {e['id']}")
        print()
    if hidden:
        print(f"({hidden} triaged submission{'s' if hidden != 1 else ''} hidden; --all to show)")


if __name__ == "__main__":
    main()
