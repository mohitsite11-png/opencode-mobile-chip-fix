#!/usr/bin/env python3
"""Capture the native UI gallery; export stills and short clips into the review library."""
import argparse
import datetime
import fcntl
import hashlib
import json
import plistlib
from pathlib import Path
import shutil
import select
import signal
import subprocess
import time
import sys
from urllib.request import urlopen
from catalog import TITLES, checkpoint

ROOT = Path(__file__).resolve().parents[2]
OUTPUT = ROOT / ".lab-output" / "review"


def run(*args, **kwargs):
    return subprocess.run(args, check=True, cwd=ROOT, **kwargs)


def provenance():
    digest = hashlib.sha256()
    for name in ["OpenCode", "OpenCodeWidgets", "OpenCodeTests", "OpenCodeUITests", "AppIcon.icon", "Project.swift", "Package.resolved", "scripts/session-lab.py", "scripts/approval-fixture.py", "tools/session-review/catalog.py", "tools/session-review/capture.py"]:
        path = ROOT / name
        if not path.exists():
            continue
        for file in sorted(path.rglob("*")) if path.is_dir() else [path]:
            if file.is_file():
                digest.update(str(file.relative_to(ROOT)).encode())
                digest.update(file.read_bytes())
    return {"sourceRevision": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
            "sourceDirty": bool(subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT, text=True).strip()),
            "sourceFingerprint": digest.hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--appearance", choices=["light", "dark", "both"], default="both")
    parser.add_argument("--state", type=checkpoint, help="Capture only this catalog state")
    args = parser.parse_args()
    if args.appearance == "both":
        for appearance in ["light", "dark"]:
            run(sys.executable, str(Path(__file__).resolve()), "--device", args.device, "--appearance", appearance, *(["--state", args.state] if args.state else []))
        return
    if not shutil.which("ffmpeg"):
        parser.error("ffmpeg is required to export browser-playable clips")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    lock = (OUTPUT / ".capture.lock").open("w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        parser.error("Another native capture owns the Simulator; wait for it to finish")
    with urlopen("http://127.0.0.1:4110/lab/state", timeout=5) as response:
        if json.load(response).get("lab") != "session-rendering-v1":
            parser.error("Port 4110 is not the native session lab")
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"]))
    device = next((d for group in devices["devices"].values() for d in group if d["udid"] == args.device), None)
    if not device or device["state"] != "Booted" or device["name"] != "OpenCode Session Lab":
        parser.error("Boot the dedicated OpenCode Session Lab simulator and pass its exact UDID")
    run("xcrun", "simctl", "ui", args.device, "appearance", args.appearance)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ") + "-" + args.appearance
    directory = OUTPUT / stamp
    directory.mkdir(parents=True, exist_ok=False)
    source = {**provenance(), "appearance": args.appearance}
    (directory / "source.json").write_text(json.dumps(source, indent=2) + "\n")
    (directory / "recipe.json").write_text(json.dumps({
        "schema": "opencode-ios-capture-v1",
        "states": [f"session/{key}" for key in TITLES if not args.state or key == args.state],
        "appearance": args.appearance, "device": args.device,
        "test": "OpenCodeUITests/SessionLabTests/testCaptureReviewGallery()",
        "source": source,
    }, indent=2) + "\n")
    common = ["-project", "OpenCode.xcodeproj", "-scheme", "OpenCodeApprovals", "-destination", f"platform=iOS Simulator,id={args.device}", "-derivedDataPath", ".lab-build", "-parallel-testing-enabled", "NO", "CODE_SIGNING_ALLOWED=NO"]
    print(f"Capture target: {device['name']} ({args.device}) → {directory}", flush=True)
    with (directory / "build.log").open("w") as log:
        run("./scripts/ensure-project.sh", stdout=log, stderr=subprocess.STDOUT)
        log.flush()
        run("xcodebuild", "build-for-testing", *common, stdout=log, stderr=subprocess.STDOUT)
    # Keep the copied plan beside its source: __TESTROOT__ paths stay valid.
    plans = list((ROOT / ".lab-build/Build/Products").glob("OpenCodeApprovals_*.xctestrun"))
    plan = max(plans, key=lambda path: path.stat().st_mtime)
    settings = plistlib.loads(plan.read_bytes())
    settings["OpenCodeUITests"].setdefault("EnvironmentVariables", {})["OPENCODE_LAB_CHECKPOINT"] = args.state or ""
    selected_plan = plan.with_name(f"session-catalog-{stamp}.xctestrun")
    selected_plan.write_bytes(plistlib.dumps(settings))
    recording = directory / "journey.mov"
    video_log = (directory / "recording.log").open("w")
    recorder = subprocess.Popen(["xcrun", "simctl", "io", args.device, "recordVideo", "--codec=h264", str(recording)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        deadline = time.monotonic() + 15
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([recorder.stdout], [], [], remaining)[0]:
                raise RuntimeError("Recorder did not become ready; inspect recording.log")
            line = recorder.stdout.readline()
            video_log.write(line); video_log.flush()
            if not line or "Error" in line:
                raise RuntimeError("Recorder failed before UI playback; inspect recording.log. A simulator shutdown/boot clears an orphaned recorder after a host restart.")
            if "Recording started" in line:
                break
        started = time.time()
        with (directory / "test.log").open("w") as log:
            run("xcodebuild", "test-without-building", "-xctestrun", str(selected_plan), "-destination", f"platform=iOS Simulator,id={args.device}", "-parallel-testing-enabled", "NO", "-only-testing:OpenCodeUITests/SessionLabTests/testCaptureReviewGallery()", "-resultBundlePath", str(directory / "native.xcresult"), stdout=log, stderr=subprocess.STDOUT)
    finally:
        if recorder.poll() is None:
            recorder.send_signal(signal.SIGINT)
        try:
            tail, _ = recorder.communicate(timeout=20)
            video_log.write(tail)
        except subprocess.TimeoutExpired:
            recorder.kill(); recorder.wait()
        video_log.close()
        selected_plan.unlink(missing_ok=True)
    if recorder.returncode != 0 or not recording.exists():
        raise RuntimeError("Native recording failed; inspect recording.log")
    attachments = directory / "attachments"
    run("xcrun", "xcresulttool", "export", "attachments", "--path", str(directory / "native.xcresult"), "--output-path", str(attachments), stdout=subprocess.DEVNULL)
    manifest = json.loads((attachments / "manifest.json").read_text())
    entries = [entry for test in manifest for entry in test["attachments"] if entry.get("suggestedHumanReadableName", "").startswith("review-")]
    after = provenance()
    source["sourceChangedDuringCapture"] = source["sourceFingerprint"] != after["sourceFingerprint"] or source["sourceRevision"] != after["sourceRevision"]
    media = []
    for key, title in TITLES.items():
        if args.state and key != args.state:
            continue
        def marker(phase):
            matches = [entry for entry in entries if entry["suggestedHumanReadableName"].startswith(f"review-{key}-{phase}_")]
            if len(matches) != 1:
                raise RuntimeError(f"Expected one capture for session/{key}/{phase}, got {len(matches)}; inspect test.log")
            return matches[0]
        first, last = marker("start"), marker("end")
        base = {"stateID": f"session/{key}", "checkpoint": key, "title": title, "run": stamp, "capturedAt": datetime.datetime.fromtimestamp(first["timestamp"], datetime.timezone.utc).isoformat(), **source, "device": "iPhone 17 Pro Max"}
        for phase, entry in [("start", first), ("end", last)]:
            filename = f"{key}-{phase}.png"
            shutil.copyfile(attachments / entry["exportedFileName"], directory / filename)
            media.append({**base, "capturedAt": datetime.datetime.fromtimestamp(entry["timestamp"], datetime.timezone.utc).isoformat(), "id": f"{stamp}-{key}-{phase}", "title": title + (" · initial" if phase == "start" else " · detail"), "kind": "image", "file": f"{stamp}/{filename}"})
        # XCTest attachment timestamps bracket actual UI actions. Include margins
        # for the recorder's startup latency; clips are review evidence, not timing benchmarks.
        start = max(0, first["timestamp"] - started - 1)
        duration = max(3, last["timestamp"] - first["timestamp"] + 2)
        run("ffmpeg", "-hide_banner", "-loglevel", "error", "-ss", str(start), "-i", str(recording), "-t", str(duration), "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(directory / f"{key}.mp4"))
        media.append({**base, "id": f"{stamp}-{key}-video", "kind": "video", "file": f"{stamp}/{key}.mp4"})
    catalog_path = OUTPUT / "catalog.json"
    previous = json.loads(catalog_path.read_text())["media"] if catalog_path.exists() else []
    temporary = OUTPUT / "catalog.json.tmp"
    temporary.write_text(json.dumps({"media": media + previous}, indent=2) + "\n")
    temporary.replace(catalog_path)
    print(f"Verified native run exported: {len(media)} assets. Open http://127.0.0.1:4111", flush=True)


if __name__ == "__main__":
    main()
