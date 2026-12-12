"""10 fresh-process starts and 10 warm starts, blocking on each fixture process exit."""
import json
import os
from pathlib import Path
import subprocess
import sys

sim, output = sys.argv[1:]
bundle = "dev.kitlangton.ScrawlStart"
out = Path(output)

def launch(count, label):
    env = dict(os.environ, SIMCTL_CHILD_SCRAWL_BENCH_COUNT=str(count))
    if os.environ.get("SCRAWL_BENCH_PREWARM") == "1":
        env["SIMCTL_CHILD_SCRAWL_BENCH_PREWARM"] = "1"
    with (out / f"{label}.log").open("w") as log:
        subprocess.run(["xcrun", "simctl", "launch", "--console", "--terminate-running-process", sim, bundle],
                       env=env, check=True, timeout=240, stdout=log, stderr=log)
    container = subprocess.check_output(["xcrun", "simctl", "get_app_container", sim, bundle, "data"], text=True).strip()
    return json.loads((Path(container) / "Documents/startup.json").read_text())

cold = []
for i in range(10):
    cold += launch(1, f"cold-{i + 1}")
    print(f"cold {i + 1}/10", flush=True)
warm = launch(11, "warm")[1:]  # the first press is cold; the remaining ten share that process
result = {"cold": cold, "warm": warm}
(out / "startup.json").write_text(json.dumps(result, indent=2))
for kind, runs in result.items():
    for run in runs:
        stages = {event["stage"] for event in run}
        if not {"firstDraw", "firstCapture", "microphoneReady", "ready"} <= stages:
            raise RuntimeError(f"{kind}: missing stages: {stages}")
print("20 complete startup waterfalls", flush=True)
