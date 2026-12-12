#!/usr/bin/env python3
"""Summarize the marked Chrome traces. Durations are ms, not input-to-paint latency."""
import json
import statistics
import sys
from pathlib import Path


def summarize(folder):
    report = {}
    for mode in ("no-peer", "native"):
        events = json.loads((folder / f"{mode}.trace.json").read_text())["traceEvents"]
        marks = sorted((e for e in events if e.get("cat") == "blink.user_timing"
                        and e["name"].startswith(mode + "-")), key=lambda e: e["ts"])
        thread = (marks[0]["pid"], marks[0]["tid"])
        spans = [e for e in events if e.get("ph") == "X" and (e["pid"], e["tid"]) == thread]
        groups = {}
        for i, mark in enumerate(marks):
            label = mark["name"][len(mode) + 1:]
            round_number, name = label.split("-", 1)
            if round_number == "0":
                continue
            end = marks[i + 1]["ts"] if i + 1 < len(marks) else mark["ts"] + 4_500_000
            window = [e for e in spans if mark["ts"] <= e["ts"] < end]
            inputs = [e for e in window if e["name"] == "EventDispatch"
                      and e.get("args", {}).get("data", {}).get("type") in ("pointerdown", "pointerup", "click")]
            tasks = [e for e in window if e["name"] == "ThreadControllerImpl::RunTask"]
            input_tasks = [t for t in tasks if any(t["ts"] <= e["ts"] < t["ts"] + t.get("dur", 0) for e in inputs)]
            duration = lambda es: sum(e.get("dur", 0) for e in es) / 1000
            longest = lambda es: max((e.get("dur", 0) / 1000 for e in es), default=0)
            sample = {
                "handlersMs": duration(inputs),
                "inputTasksMs": duration(input_tasks),
                "longestInputTaskMs": longest(input_tasks),
                # A task is not a whole presented frame; do not label this frame time.
                "longestOtherTaskMs": longest([t for t in tasks if t not in input_tasks]),
                "styleMs": duration([e for e in window if e["name"] == "UpdateLayoutTree"]),
                "layoutMs": duration([e for e in window if e["name"] == "Layout"]),
            }
            groups.setdefault(name, []).append(sample)
        report[mode] = {name: {
            "n": len(samples),
            "median": {key: statistics.median(s[key] for s in samples) for key in samples[0]},
            "samples": samples,
        } for name, samples in groups.items()}
    return report


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    result = summarize(folder)
    (folder / "trace-summary.json").write_text(json.dumps(result, indent=2) + "\n")
    for mode, groups in result.items():
        for name, data in groups.items():
            print(mode, name, {k: round(v, 2) for k, v in data["median"].items()})
