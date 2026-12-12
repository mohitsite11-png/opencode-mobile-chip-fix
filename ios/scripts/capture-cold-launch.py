#!/usr/bin/env python3
"""Cold-process capture inside a HiveMind session-lab lease (never on the desk).

Records launch-command wall time, uncropped video and app timing marks. Cached
and delayed-network scenarios share one installed build and simulator.
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import urllib.request

udid = os.environ["SIM_UDID"]
out = Path(os.environ["LEASE_OUT"]) / sys.argv[1]
out.mkdir(parents=True, exist_ok=True)
base = "http://127.0.0.1:" + os.environ["TEST_RUNNER_SESSION_LAB_PORT"]
bundle = "ai.opencode.mobilecode"

def sim(*args, **kwargs):
    return subprocess.run(["xcrun", "simctl", *args], check=True, **kwargs)

def request(path, body=None):
    req = urllib.request.Request(base + path, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as response:
        return json.load(response)

sim("ui", udid, "appearance", "dark")
sim("status_bar", udid, "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100")
snapshot = {"serverID": "replaced-by-app", "snapshot": {"projects": [], "activeSessionIDs": [], "sessions": [
    {"id": "ses_approval_root", "title": "Session rendering lab", "projectID": "prj_approval",
     "directory": "/fixture/approval-playground", "updatedAt": time.time() - 978307200 + 60}
]}}
env = dict(os.environ)
for key, value in {
    "OPENCODE_LAB_SERVER_URL": base, "OPENCODE_LAB_SERVER_NAME": "My Mac",
    "OPENCODE_LAB_MARKS_URL": base + "/lab/mark", "OPENCODE_PERF_SIGNPOSTS": "1",
    "OPENCODE_LAB_LAST_SESSION_ID": "ses_approval_root",
    "OPENCODE_LAB_CACHED_HOME_SNAPSHOT": json.dumps(snapshot),
}.items():
    env["SIMCTL_CHILD_" + key] = value

def launch():
    sim("launch", "--terminate-running-process", udid, bundle,
        "-lab-interface-style", "dark", "-lab-mark-handoff-trace", env=env)

# Warm the disk tail and let its debounced persistence finish before terminating.
request("/lab/select", {"checkpoint": "intro"})
launch()
time.sleep(5)
for scenario in ["cached", "delayed"]:
    subprocess.run(["xcrun", "simctl", "terminate", udid, bundle], check=False)
    if scenario == "delayed":
        env["SIMCTL_CHILD_OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = "1"
        request("/lab/queue-tail", {"count": 0, "pageDelayMs": 1800})
    count = len(request("/lab/state").get("windowMarks", []))
    log = open(out / (scenario + "-recorder.log"), "w")
    recorder = subprocess.Popen(["xcrun", "simctl", "io", udid, "recordVideo", "--codec=h264", str(out / (scenario + ".mp4"))], stderr=log)
    try:
        time.sleep(0.8)  # Record the system launch screen too, not just SwiftUI.
        started = time.time()
        launch()
        returned = time.time()
        time.sleep(7)  # Bounded recording window, not readiness polling.
        marks = request("/lab/state").get("windowMarks", [])[count:]
        (out / (scenario + ".json")).write_text(json.dumps({"launchCommandMs": started * 1000,
            "launchReturnMs": returned * 1000, "marks": marks}, indent=2))
        sim("io", udid, "screenshot", str(out / (scenario + ".png")))
    finally:
        recorder.send_signal(signal.SIGINT)
        recorder.wait(timeout=30)
        log.close()
subprocess.run(["xcrun", "simctl", "terminate", udid, bundle], check=False)
