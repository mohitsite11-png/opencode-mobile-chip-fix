"""Print cumulative p50 / p90 startup milliseconds from complete raw samples."""
import json
import math
from pathlib import Path
import statistics
import sys

stages = ["overlayCreated", "permissionEnd", "audioSessionEnd", "engineEnd",
          "writerEnd", "firstCapture", "stripLayout", "firstDraw", "ready"]
runs = [(Path(p).stem, json.loads(Path(p).read_text())) for p in sys.argv[1:]]

for kind in ("cold", "warm"):
    print(f"\n## {kind.title()} (cumulative ms, p50 / p90)\n")
    print("| Stage | " + " | ".join(name for name, _ in runs) + " |")
    print("| --- | " + " | ".join("---:" for _ in runs) + " |")
    for stage in stages:
        cells = []
        for name, data in runs:
            values = [event["milliseconds"] for sample in data[kind] for event in sample if event["stage"] == stage]
            if not values:
                cells.append("— (not observed)")
                continue
            if len(values) != 10:
                raise ValueError(f"{name}/{kind}/{stage}: expected 10 samples, got {len(values)}")
            values.sort()
            cells.append(f"{statistics.median(values):.1f} / {values[math.ceil(len(values) * .9) - 1]:.1f}")
        print(f"| {stage} | " + " | ".join(cells) + " |")
    for name, data in runs:
        audio = sum(any(event["stage"] == "microphoneReady" for event in sample) for sample in data[kind])
        print(f"\n{name}: microphone ready in {audio}/10 runs.")
