#!/usr/bin/env python3
"""Profile a bounded stream in the native session lab, on a caller-owned simulator."""
import argparse
import concurrent.futures
import json
import os
import pathlib
import subprocess
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--label", required=True)
    parser.add_argument("--port", type=int, default=4401)
    parser.add_argument("--template", default="Time Profiler")
    parser.add_argument("--seconds", type=int, default=30)
    parser.add_argument("--app", default=".lab-build-ui/Build/Products/Debug-iphonesimulator/OpenCode.app")
    args = parser.parse_args()
    output = ROOT / ".lab-output" / "native-pass" / args.label
    output.mkdir(parents=True, exist_ok=False)
    subprocess.run(["xcrun", "simctl", "install", args.device, str(ROOT / args.app)], check=True)
    (output / "binary.txt").write_text(subprocess.check_output([
        "dwarfdump", "--uuid", str(ROOT / args.app / "OpenCode"),
    ], text=True))
    base = f"http://127.0.0.1:{args.port}"

    def request(path, body=None):
        req = urllib.request.Request(base + path, data=None if body is None else json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=10) as response:
            return json.load(response)

    request("/lab/select", {"checkpoint": "long"})
    raw = request("/api/session?parentID=null&order=desc&limit=50")["data"]
    root = next(session for session in raw if session["id"] == "ses_approval_root")
    snapshot = {
        "serverID": "replaced-by-app", "snapshot": {
            "projects": [], "activeSessionIDs": [], "sessions": [{
                "id": root["id"], "title": root["title"], "projectID": root["projectID"],
                "directory": root["location"]["directory"], "updatedAt": 0,
            }],
        },
    }
    environment = os.environ | {"SIMCTL_CHILD_" + key: value for key, value in {
        "OPENCODE_PASSWORD": "", "OPENCODE_LAB_SERVER_URL": base,
        "OPENCODE_LAB_CACHED_HOME_SNAPSHOT": json.dumps(snapshot),
        "OPENCODE_LAB_LAST_SESSION_ID": root["id"],
        "OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE": "1",
        # Deliberately omit lab HTTP marks: they project every drawer indicator
        # on each reducer action, which is not production streaming work.
    }.items()}
    launched = subprocess.check_output([
        "xcrun", "simctl", "launch", "--terminate-running-process", args.device, "ai.opencode.mobilecode",
    ], env=environment, text=True)
    pid = int(launched.strip().rsplit(":", 1)[1])
    time.sleep(5)
    command = ["xcrun", "xctrace", "record", "--template", args.template,
               "--device", args.device, "--attach", str(pid),
               "--time-limit", f"{args.seconds}s", "--output", str(output / "profile.trace")]
    with (output / "trace.log").open("w") as log:
        trace = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
        time.sleep(3)
        if trace.poll() is not None:
            raise RuntimeError(f"Trace failed before the workload; inspect {output / 'trace.log'}")
        def sample_memory():
            samples = []
            for second in range(args.seconds):
                rss = subprocess.run(["ps", "-p", str(pid), "-o", "rss="], text=True, capture_output=True)
                if rss.returncode == 0 and rss.stdout.strip():
                    samples.append({"seconds": second, "residentKiB": int(rss.stdout.strip())})
                time.sleep(1)
            return samples

        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
            memory = pool.submit(sample_memory)
            request("/lab/window-stream", {"durationMs": min(30000, (args.seconds - 6) * 1000), "intervalMs": 100})
            result = trace.wait()
            (output / "memory.json").write_text(json.dumps(memory.result(), indent=2))
    (output / "fixture.json").write_text(json.dumps(request("/lab/state"), indent=2))
    subprocess.run(["xcrun", "simctl", "io", args.device, "screenshot", str(output / "final.png")], check=True)
    print(json.dumps({"result": result, "pid": pid, "evidence": str(output)}))
    raise SystemExit(result)


if __name__ == "__main__":
    main()
