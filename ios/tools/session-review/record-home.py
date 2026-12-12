#!/usr/bin/env python3
"""Record the native Pinned / Recent drawer journey against Drive."""
import argparse
import datetime
import json
import plistlib
from pathlib import Path
import select
import signal
import subprocess
import time

from catalog import DEVICE
from capture import provenance

ROOT = Path(__file__).resolve().parents[2]
TEST = "OpenCodeUITests/HomeInboxDemoTests/testPinnedRecentJourney()"
# The screenshots `testPinnedRecentJourney` captures, in journey order.
CHECKPOINTS = (
    "drawer-01-recents",
    "drawer-02-pinned",
    "drawer-03-pinned-attention",
    "home-04-answer",
    "drawer-05-returned-to-pinned",
    "drawer-06-unpinned",
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--appearance", choices=["light", "dark"], default="light")
    args = parser.parse_args()
    output = ROOT / ".lab-output" / ("home-demo-" + datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + args.appearance)
    output.mkdir(parents=True)
    source_state = provenance()

    def run(*command, **kwargs):
        return subprocess.run(command, cwd=ROOT, check=True, **kwargs)

    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"]))
    device = next(d for group in devices["devices"].values() for d in group if d["udid"] == DEVICE)
    if device["name"] != "OpenCode Session Lab" or device["state"] != "Booted":
        parser.error("Boot the dedicated OpenCode Session Lab simulator first")
    run("xcrun", "simctl", "ui", DEVICE, "appearance", args.appearance)
    common = ["-project", "OpenCode.xcodeproj", "-scheme", "OpenCodeApprovals", "-destination", f"platform=iOS Simulator,id={DEVICE}", "-derivedDataPath", ".lab-build", "-parallel-testing-enabled", "NO", "CODE_SIGNING_ALLOWED=NO"]
    with (output / "build.log").open("w") as log:
        run("./scripts/ensure-project.sh", stdout=log, stderr=subprocess.STDOUT)
        log.flush()
        run("xcodebuild", "build-for-testing", *common, stdout=log, stderr=subprocess.STDOUT)
    source = max((ROOT / ".lab-build/Build/Products").glob("OpenCodeApprovals_*.xctestrun"), key=lambda p: p.stat().st_mtime)
    plan = plistlib.loads(source.read_bytes())
    plan["OpenCodeUITests"].setdefault("EnvironmentVariables", {})["OPENCODE_HOME_DEMO"] = "1"
    selected = source.with_name("home-demo.xctestrun")
    selected.write_bytes(plistlib.dumps(plan))
    recorder = subprocess.Popen(["xcrun", "simctl", "io", DEVICE, "recordVideo", "--codec=h264", str(output / "journey.mov")], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        deadline = time.monotonic() + 15
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([recorder.stdout], [], [], remaining)[0]:
                raise RuntimeError("Simulator recorder did not become ready")
            line = recorder.stdout.readline()
            if not line or "Error" in line:
                raise RuntimeError("Simulator recorder failed: " + line)
            if "Recording started" in line:
                started = time.time()
                break
        with (output / "test.log").open("w") as log:
            run("xcodebuild", "test-without-building", "-xctestrun", str(selected), "-destination", f"platform=iOS Simulator,id={DEVICE}", "-parallel-testing-enabled", "NO", "-only-testing:" + TEST, "-resultBundlePath", str(output / "native.xcresult"), stdout=log, stderr=subprocess.STDOUT)
    finally:
        recorder.send_signal(signal.SIGINT)
        recorder.wait(timeout=30)
    log = (output / "test.log").read_text()
    if "Executed 1 test, with 0 failures" not in log:
        raise RuntimeError("Expected one executed native demo test")
    run("xcrun", "xcresulttool", "export", "attachments", "--path", str(output / "native.xcresult"), "--output-path", str(output / "attachments"))
    manifest = json.loads((output / "attachments/manifest.json").read_text())
    checkpoints = sorted(
        [a for test in manifest for a in test["attachments"] if a.get("suggestedHumanReadableName", "").startswith(CHECKPOINTS)],
        key=lambda a: a["timestamp"],
    )
    captured = [next(name for name in CHECKPOINTS if a["suggestedHumanReadableName"].startswith(name)) for a in checkpoints]
    if captured != list(CHECKPOINTS):
        raise RuntimeError(f"Expected demo checkpoints {list(CHECKPOINTS)}, captured {captured}")
    start = max(0, checkpoints[0]["timestamp"] - started - 0.5)
    duration = checkpoints[-1]["timestamp"] - started + 1.5 - start
    run("ffmpeg", "-hide_banner", "-loglevel", "error", "-ss", str(start), "-i", str(output / "journey.mov"), "-t", str(duration), "-c:v", "libx264", "-crf", "20", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(output / "home-demo.mp4"))
    (output / "source.json").write_text(json.dumps({
        **source_state,
        "sourceChangedDuringCapture": source_state != provenance(),
        "appearance": args.appearance, "device": DEVICE,
        "backend": "Isolated real OpenCode V2 server; OpenCode Drive simulated model output",
    }, indent=2) + "\n")
    print(output / "home-demo.mp4", flush=True)


if __name__ == "__main__":
    main()
