#!/usr/bin/env python3
"""Turns one `scripts/perf-run.sh` run into a JSON of medians and p90s, keeps
the history, and compares a run with the last one and a 7-run baseline.
Standard library only. See docs/performance.md.

    perf-report.py summarize --dir RUN_DIR ...   # (perf-run.sh calls this)
    perf-report.py record RUN.json --history H   # append, then compare
    perf-report.py compare --history H [--run RUN.json]
    perf-report.py regressions --history H       # the newest run's flags; exit 1 if any
    perf-report.py html --history H [--out F]    # the dashboard: one static page
    perf-report.py self-test
"""

import argparse
import json
import math
import pathlib
import re
import statistics
import subprocess
import sys
import unittest

SCHEMA = 1
# Bump when a change to the harness (build, hooks, scenarios, fixture) moves
# the numbers: runs only compare within one harness version. 1 had DEBUG on in
# the app; 2 builds with PERF alone; 3 counts a snapshot fresh only once the
# transcript reports its revision rendered; 4 serves gzip from the gauntlet
# fixture (URLSession always negotiates it, as the real server does) and paces
# fixture bandwidth out of a 20 ms token bucket instead of 1 KB sleeps, which
# used to inflate every cellular transfer by macOS timer slack.
HARNESS = 4
# Version for `PerformanceLabTests`' `lab.*` metrics (`cached_switch_*`,
# `uncached_switch_*`, `cold_launch_*`, `resume_*`, `memory_9_sessions_*`), so
# fixing `PerformanceLabTests` harness delays or cache state doesn't reset the
# `baseline`, `parse`, or `xctest.PerformanceLabTests.*` histories: 2 resets the
# transcript disk cache before `testMeasureCachedAndSubagentSwitches`, polls
# `/lab/marks` instead of `/lab/state`, counts marks before `openDrawer()` so
# speculative drawer prefetch doesn't race `/lab/state`, and records `n=8` memory.
LAB_HARNESS = 2
# The same for the smoothness suite's metrics alone, so its changes don't cut
# the load suites' history: 2 counts frame lateness against each frame's own
# deadline, rewrites history during the reconnect outage, and needs evidence
# from every phase; 3 waits for Core Animation commit in `PerfTransitionWindow`
# (`picker_*`) and includes frame-0 synchronous stalls in `_stall` and `_hitch`.
SMOOTH_HARNESS = 3
BUILD = "Release, PERF in the app (perf/Perf.xcconfig)"
BASELINE_RUNS = 7
MIN_SAMPLES = 3
REGRESSION_PCT = 10.0
REGRESSION_MS = 50.0
REGRESSION_COUNT = 5
# Hitch time ratio, ms of hitches per s: Apple calls 5 ms/s noticeable.
REGRESSION_HITCH_RATIO = 5.0
# Memory moves less than this between identical runs (and deltas sit near zero).
REGRESSION_KB = 1024.0
MAD_SCALE = 1.4826
# The smoothness suite's scenarios (`PerformanceSmoothnessTests`), as
# `<scenario>.<condition>`, and the motion audit's findings in four groups.
SMOOTH_SCENARIOS = ("fling.cellular", "stream.loopback", "stream.cellular", "switch.flapping", "chrome.loopback", "reconnect.outage",
                    "drawer.loopback", "typing.loopback", "send.loopback", "send_bottom.loopback")
# Scenarios with no motion pass (`passes: [.frames]`): the open drawer covers the
# transcript Motion Watch samples, so there are no findings to expect.
FRAMES_ONLY_SCENARIOS = ("drawer.loopback",)
MOTION_GROUPS = {"pop-in": "pop", "pop-out": "pop", "snap": "snap", "height-snap": "snap", "mask-jump": "snap",
                 "offset-jump": "jump", "reversal": "reversal"}
# What a complete run has: every scenario's headline metrics, from both suites.
EXPECTED = {
    "baseline": [f"cold.{c}.cold_first_timeline" for c in ("loopback", "cellular")]
    + [f"long.{c}.{m}" for c in ("loopback", "cellular")
       for m in ("switch_rows", "first_timeline", "switch_complete", "older_page", "history_complete")]
    + [f"switch.{c}.{m}" for c in ("loopback", "cellular") for m in ("switch_rows", "first_timeline", "switch_complete")]
    + [f"fault.{f}.{m}" for f in ("cellular", "flapping")
       for m in ("switch_complete", "stream_reconnected", "reconnect_fresh", "recovery_to_fresh")]
    + [f"fault.outage.{m}" for m in ("stream_reconnected", "reconnect_fresh", "recovery_to_fresh")],
    "lab": [f"lab.{k}_rtt{r}{m}" for r in (0, 180, 500)
            for k, m in (("cold_launch", ""), ("cached_switch", "_first_frame"), ("uncached_switch", "_first_frame"), ("resume", "_data"))]
    + ["lab.memory_9_sessions_first_frame", "lab.memory_9_sessions_footprint"]
    + [f"xctest.PerformanceLabTests.{t}.clock_monotonic_time" for t in ("testRememberedLaunch", "testSwitchSessions", "testHeavySessionOpen")],
    "smooth": [f"smooth.{s}.{m}" for s in SMOOTH_SCENARIOS for m in ("hitch_ratio", "dropped_frames", "stalls_50", "max_stall")]
    + [f"motion.{s}.motion_findings" for s in SMOOTH_SCENARIOS if s not in FRAMES_ONLY_SCENARIOS]
    + ["smooth.reconnect.outage.screen_changed_permille", "smooth.typing.loopback.keystroke",
       "smooth.stream.loopback.delta_batch"],
    "parse": ["parse.stream_parse_bytes", "parse.stream_parse_total", "parse.stream_parse_permille_of_whole_text"],
}
# Suites that run unless `--only` picks one; `smooth` only with `--smooth`.
DEFAULT_SUITES = ("lab", "baseline")
METRIC_LINE = re.compile(r"METRIC (\w+?)(?:_p50)?(?:_(ms|kb))?=(-?\d+)((?: \w+=-?\d+)*)")


# -- statistics ------------------------------------------------------------------

def percentile(values, fraction):
    """Linear interpolation between closest ranks (numpy's default)."""
    ordered = sorted(values)
    if not ordered:
        return None
    position = (len(ordered) - 1) * fraction
    low, high = math.floor(position), math.ceil(position)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def stats(values, unit="ms"):
    values = [v for v in values if v is not None]
    if not values:
        return None
    return {
        "unit": unit, "n": len(values),
        "median": round(statistics.median(values), 2),
        "p90": round(percentile(values, 0.9), 2),
        "min": round(min(values), 2), "max": round(max(values), 2),
        "values": [round(v, 2) for v in values],
    }


# -- sources -----------------------------------------------------------------------

def baseline_metrics(state):
    """`perf_*` marks, grouped by the `benchmark_phase:<scenario>:<condition>`
    in effect, plus fault end → reconnect-fresh from the fixture's timeline."""
    archive = state.get("archive", {})
    marks = sorted(archive.get("marks", []) + state.get("marks", []), key=lambda m: m["t"])
    timeline = sorted(archive.get("timeline", []) + state.get("timeline", []), key=lambda e: e["t"])
    phases = [(m["t"], m["name"].split(":", 1)[1]) for m in marks if m["name"].startswith("benchmark_phase:")]

    def phase_at(t):
        current = None
        for at, name in phases:
            if at > t:
                break
            current = name
        return current if current and current not in ("idle", "setup") else None

    def key(phase, metric):
        return phase.replace(":", ".") + "." + metric

    grouped = {}
    for mark in marks:
        name = mark["name"]
        if not name.startswith("perf_") or "ms" not in mark:
            continue
        phase = phase_at(mark["t"])
        if phase:
            grouped.setdefault(key(phase, name[len("perf_"):]), []).append(mark["ms"])

    # A fault ends when an outage lifts or a drop's time is up; recovery is
    # that moment to the next reconnect-fresh frame (before the next fault).
    fresh = [m for m in marks if m["name"] == "perf_reconnect_fresh"]
    ends = []
    for entry in timeline:
        if entry["action"] == "outage" and not entry.get("enabled"):
            ends.append(entry["t"])
        elif entry["action"] == "drop":
            ends.append(entry["t"] + int(entry.get("ms", 0)))
    starts = sorted(e["t"] for e in timeline if e["action"] == "drop" or (e["action"] == "outage" and e.get("enabled")))
    for end in sorted(ends):
        phase = phase_at(end)
        if not phase or not phase.startswith("fault:"):
            continue
        following = next((s for s in starts if s > end), math.inf)
        mark = next((m for m in fresh if end <= m["t"] < following), None)
        if mark:
            grouped.setdefault(key(phase, "recovery_to_fresh"), []).append(mark["t"] - end)
    return {name: stats(values) for name, values in grouped.items()}


def smooth_metrics(state):
    """The smoothness suite's per-iteration numbers: each occurrence of a
    `benchmark_phase:smooth.<scenario>:<condition>` (frames pass) or
    `motion.…` (motion pass) phase is one sample. Frame windows count for the
    phase holding their midpoint, stalls and findings for the phase they
    began in. Also the worst stalls and findings with what the test was
    doing (`benchmark_step:`). Every occurrence needs its own evidence: frame
    windows covering at least half of it, or Motion Watch ticks that sampled
    the transcript during it (still ticks are the resting observation). One
    without makes its scenario's frame or motion metrics incomplete for the
    whole run: they're left out, so the run lends them no baseline."""
    archive = state.get("archive", {})
    marks = sorted(archive.get("marks", []) + state.get("marks", []), key=lambda m: m["t"])
    boundaries = [(m["t"], m["name"].split(":", 1)[1]) for m in marks if m["name"].startswith("benchmark_phase:")]
    occurrences = []
    for index, (start, name) in enumerate(boundaries):
        if name.split(".", 1)[0] in ("smooth", "motion") and ":" in name:
            end = boundaries[index + 1][0] if index + 1 < len(boundaries) else math.inf
            occurrences.append({"name": name, "start": start, "end": end})
    steps = [(m["t"], m["name"].split(":", 1)[1]) for m in marks if m["name"].startswith("benchmark_step:")]

    def occurrence_at(t):
        return next((o for o in occurrences if o["start"] <= t < o["end"]), None)

    def step_at(t, occurrence):
        current = None
        for at, step in steps:
            if at > t:
                break
            if at >= occurrence["start"]:
                current = step
        return current

    fields = ("frames", "spanMs", "hitchMs", "dropped", "long", "stall50", "stall100", "stall250")
    totals = [{**{field: 0 for field in fields}, "maxMs": 0, "findings": {}, "values": {}, "latencies": {}, "motionFrames": 0, "observed": 0}
              for _ in occurrences]
    stalls, findings = [], []
    for mark in marks:
        name = mark["name"]
        if name == "frames_window":
            occurrence = occurrence_at((mark.get("since", mark["t"]) + mark["t"]) / 2)
            if occurrence:
                total = totals[occurrences.index(occurrence)]
                for field in fields:
                    total[field] += int(mark.get(field, 0))
                total["maxMs"] = max(total["maxMs"], int(mark.get("maxMs", 0)))
        elif name == "frame_stall":
            began = mark.get("since", mark["t"])
            occurrence = occurrence_at(began)
            if occurrence and occurrence["name"].startswith("smooth."):
                stalls.append({"phase": occurrence["name"], "stallMs": int(mark.get("stallMs", 0)),
                               "atMs": began - occurrence["start"], "step": step_at(began, occurrence)})
        elif name == "motion_finding":
            occurrence = occurrence_at(mark["t"])
            if occurrence:
                kind = mark.get("kind", "?")
                counts = totals[occurrences.index(occurrence)]["findings"]
                counts[kind] = counts.get(kind, 0) + 1
                findings.append({"phase": occurrence["name"], "kind": kind, "rowKinds": mark.get("rowKinds", ""),
                                 "motions": mark.get("motions", ""), "magnitudePt": mark.get("magnitude10", 0) / 10,
                                 "atMs": mark["t"] - occurrence["start"], "step": step_at(mark["t"], occurrence)})
        elif name == "motion_frames":
            # Ticks from `first` to `last`. Only a tick's own timestamp proves
            # a phase was watched: a tally vouches for the phases its first
            # or last tick fell in, never one it merely spans.
            seen = {mark.get("first", mark["t"]), mark.get("last", mark["t"])}
            for occurrence, total in zip(occurrences, totals):
                if occurrence["name"].startswith("motion.") and any(occurrence["start"] <= t < occurrence["end"] for t in seen):
                    total["observed"] += int(mark.get("observed", 0))
                    total["motionFrames"] += int(mark.get("frames", 0))
        elif name.startswith("perf_") and isinstance(mark.get("ms"), (int, float)):
            # The app's own latencies during a frames phase (`PerfFrameLatency`):
            # every sample counts, pooled over the scenario's iterations.
            occurrence = occurrence_at(mark["t"])
            if occurrence and occurrence["name"].startswith("smooth."):
                totals[occurrences.index(occurrence)]["latencies"].setdefault(name[len("perf_"):], []).append(mark["ms"])
        elif name == "benchmark_value":
            occurrence = occurrence_at(mark["t"])
            if occurrence and isinstance(mark.get("metric"), str):
                totals[occurrences.index(occurrence)]["values"][mark["metric"]] = mark.get("value")

    grouped, units, incomplete = {}, {}, {}

    def add(key, value, unit):
        grouped.setdefault(key, []).append(value)
        units[key] = unit

    seen = {}
    for occurrence, total in zip(occurrences, totals):
        prefix = occurrence["name"].replace(":", ".")
        seen[prefix] = iteration = seen.get(prefix, 0) + 1
        if occurrence["name"].startswith("smooth."):
            span = occurrence["end"] - occurrence["start"]
            if not total["frames"]:
                incomplete.setdefault(prefix, []).append(f"iteration {iteration}: no frame windows")
            elif math.isfinite(span) and total["spanMs"] < span / 2:
                incomplete.setdefault(prefix, []).append(
                    f"iteration {iteration}: frame windows cover {total['spanMs']} of {span} ms")
            add(f"{prefix}.hitch_ratio", total["hitchMs"] / max(total["spanMs"], 1) * 1000, "ms/s")
            add(f"{prefix}.hitch_time", total["hitchMs"], "ms")
            add(f"{prefix}.dropped_frames", total["dropped"], "count")
            add(f"{prefix}.long_frames", total["long"], "count")
            for threshold in (50, 100, 250):
                add(f"{prefix}.stalls_{threshold}", total[f"stall{threshold}"], "count")
            add(f"{prefix}.max_stall", total["maxMs"], "ms")
        else:
            if not total["observed"]:
                incomplete.setdefault(prefix, []).append(f"iteration {iteration}: Motion Watch observed nothing")
            groups = dict.fromkeys(("pop", "snap", "jump", "reversal", "other"), 0)
            for kind, count in total["findings"].items():
                groups[MOTION_GROUPS.get(kind, "other")] += count
            for group, count in groups.items():
                add(f"{prefix}.motion_{group}", count, "count")
            add(f"{prefix}.motion_findings", sum(total["findings"].values()), "count")
        for metric, values in total["latencies"].items():
            for value in values:
                add(f"{prefix}.{metric}", value, "ms")
        for metric, value in total["values"].items():
            if isinstance(value, (int, float)):
                unit = next((u for suffix, u in (("_permille", "permille"), ("_ms", "ms"), ("_kb", "kB")) if metric.endswith(suffix)), "count")
                add(f"{prefix}.{metric}", value, unit)
    motion = [total["motionFrames"] for occurrence, total in zip(occurrences, totals) if occurrence["name"].startswith("motion.")]
    # The test's own numbers (`benchmark_value`) don't depend on the app's evidence.
    measured = {f"{o['name'].replace(':', '.')}.{metric}" for o, t in zip(occurrences, totals) for metric in t["values"]}
    metrics = {key: stats(values, units[key]) for key, values in grouped.items()
               if key in measured or not any(key.startswith(prefix + ".") for prefix in incomplete)}
    kinds = {}
    for finding in findings:
        key = f"{finding['phase']} {finding['kind']} ({finding['rowKinds'] or '—'})"
        kinds[key] = kinds.get(key, 0) + 1
    worst = {
        "stalls": sorted(stalls, key=lambda s: -s["stallMs"])[:10],
        "findings": sorted(findings, key=lambda f: -abs(f["magnitudePt"]))[:10],
        "findingKinds": dict(sorted(kinds.items(), key=lambda item: -item[1])),
        "motionFrames": sum(motion),
    }
    return metrics, worst, incomplete


def lab_log_metrics(text, prefix="lab."):
    """PerformanceLabTests' `METRIC name_p50_ms=… p95=… max=… n=…` lines
    (and the parse suite's, under `parse.`)."""
    out = {}
    for match in METRIC_LINE.finditer(text):
        name, unit, value, rest = match.group(1), match.group(2) or "count", int(match.group(3)), match.group(4)
        extras = dict(pair.split("=") for pair in rest.split())
        if "max_kb" in extras:
            unit = "kB"
        unit = {"ms": "ms", "kb": "kB"}.get(unit, unit)
        entry = {"unit": unit, "n": int(extras.get("n", 1)), "median": value}
        if "p95" in extras:
            entry["p95"] = int(extras["p95"])
        if "max" in extras:
            entry["max"] = int(extras["max"])
        out[prefix + name] = entry
    return out


UNIT_SCALE = {"s": ("ms", 1000.0), "kB": ("kB", 1.0), "ms": ("ms", 1.0)}


def xcresult_metrics(bundle):
    """XCTest `measure` blocks (clock, launch, memory) from a result bundle,
    and what went wrong reading it, if anything."""
    if not pathlib.Path(bundle).exists():
        return {}, f"no {pathlib.Path(bundle).name}"
    result = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "metrics", "--path", str(bundle), "--compact"],
                            capture_output=True, text=True)
    if result.returncode != 0:
        return {}, f"{pathlib.Path(bundle).name}: {result.stderr.strip()[:200]}"
    try:
        return parse_xcresult_metrics(json.loads(result.stdout)), None
    except (ValueError, KeyError, TypeError) as error:
        return {}, f"{pathlib.Path(bundle).name}: {error}"


def parse_xcresult_metrics(tests):
    out = {}
    for test in tests:
        identifier = test["testIdentifier"].replace("()", "").replace("/", ".")
        for run in test.get("testRuns", []):
            for metric in run.get("metrics", []):
                measurements = metric.get("measurements") or []
                unit, scale = UNIT_SCALE.get(metric.get("unitOfMeasurement", ""), (metric.get("unitOfMeasurement", ""), 1.0))
                label = re.sub(r"[^A-Za-z0-9]+", "_", metric["displayName"]).strip("_").lower()
                value = stats([m * scale for m in measurements], unit)
                if value:
                    out[f"xctest.{identifier}.{label}"] = value
    return out


# -- commands ----------------------------------------------------------------------

def extract(directory, suites):
    """Every metric from a run's directory, the worst smoothness moments,
    and each suite's problems: it failed or didn't run, its evidence
    couldn't be read, or an expected metric is missing. A run is complete
    only with no problems at all; a suite with none still makes a baseline
    for its own metrics. Smoothness metrics a phase had no evidence for
    (`incompleteMetrics`) are left out without failing their suite."""
    metrics, problems, extras = {}, {}, {}
    incomplete = {}
    for name in DEFAULT_SUITES + tuple(s for s in suites if s not in DEFAULT_SUITES):
        mine = problems.setdefault(name, [])
        if name not in suites:
            mine.append(f"{name}: didn't run")
            continue
        if suites[name]:
            mine.append(f"{name}: exit {suites[name]}")
        if name == "smooth":
            path = directory / "smooth-perf.json"
            try:
                found, extras["smoothWorst"], incomplete = smooth_metrics(json.loads(path.read_text()))
                metrics.update(found)
                if incomplete:
                    extras["incompleteMetrics"] = incomplete
            except (OSError, ValueError, KeyError, TypeError) as error:
                mine.append(f"{path.name}: {error}")
        elif name == "parse":
            path = directory / "parse.log"
            found = lab_log_metrics(path.read_text(errors="replace"), "parse.") if path.exists() else {}
            if not found:
                mine.append("parse.log: no METRIC lines")
            metrics.update(found)
        elif name == "baseline":
            path = directory / "baseline-perf.json"
            try:
                metrics.update(baseline_metrics(json.loads(path.read_text())))
            except (OSError, ValueError, KeyError, TypeError) as error:
                mine.append(f"{path.name}: {error}")
        else:
            log = directory / "lab.log"
            found = lab_log_metrics(log.read_text(errors="replace")) if log.exists() else {}
            if not found:
                mine.append("lab.log: no METRIC lines")
            metrics.update(found)
        found, error = xcresult_metrics(directory / f"{name}.xcresult")
        if error:
            mine.append(error)
        metrics.update(found)
        mine += [f"missing {metric}" for metric in EXPECTED.get(name, [])
                 if not metrics.get(metric) and not any(metric.startswith(prefix + ".") for prefix in incomplete)]
    return metrics, problems, extras


def suite_of(name):
    """The suite a metric comes from, by its key."""
    if name.startswith(("smooth.", "motion.", "xctest.PerformanceSmoothnessTests.")):
        return "smooth"
    if name.startswith(("lab.", "xctest.")):
        return "lab"
    if name.startswith("parse."):
        return "parse"
    return "baseline"


def complete_suites(run):
    """The suites whose metrics a run lends a baseline. Runs from before
    per-suite completeness lend theirs only when wholly complete."""
    if "completeSuites" in run:
        return set(run["completeSuites"])
    return set(DEFAULT_SUITES) if run.get("complete") else set()


def summarize(args):
    directory = pathlib.Path(args.dir)
    suites = json.loads(args.suites or "{}")
    metrics, by_suite, extras = extract(directory, suites)
    problems = [problem for found in by_suite.values() for problem in found]
    problems += [f"incomplete {prefix}: {'; '.join(reasons)}" for prefix, reasons in extras.get("incompleteMetrics", {}).items()]
    run = {
        "schema": SCHEMA, "harness": HARNESS, "labHarness": LAB_HARNESS, "smoothHarness": SMOOTH_HARNESS, "id": args.run_id, "sha": args.sha, "branch": args.branch,
        "date": args.run_id.split("-", 1)[0], "host": args.host,
        "worker": json.loads(args.worker or "{}"),
        "device": json.loads(args.device or "{}"),
        "build": BUILD,
        "iterations": args.iterations, "suites": suites,
        # Only complete runs make a baseline.
        "complete": not problems,
        "completeSuites": sorted(name for name, found in by_suite.items() if not found),
        "problems": problems,
        "timing": json.loads(args.timing or "{}"),
        # The worker's 1-minute load average before and after, and its cores.
        "load": json.loads(args.load or "{}"),
        "metrics": dict(sorted((k, v) for k, v in metrics.items() if v)),
        **extras,
    }
    (directory / "run.json").write_text(json.dumps(run, indent=2) + "\n")
    print(f"perf-report: {len(run['metrics'])} metrics → {directory / 'run.json'}")
    for problem in problems[:20]:
        print(f"perf-report: incomplete: {problem}", file=sys.stderr)


def load_history(path):
    path = pathlib.Path(path).expanduser()
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def partition(run):
    """What a number depends on besides the code: the simulator, the worker's
    hardware, the build and the harness. Runs compare only within one."""
    device, worker = run.get("device", {}), run.get("worker", {})
    return (device.get("model"), device.get("runtime"), worker.get("model"), worker.get("cpu"),
            worker.get("memoryGB"), run.get("build"), run.get("harness", 1))


def comparable(run, other):
    return partition(run) == partition(other)


def metric_comparable(run, other, name):
    """Per-suite/family sub-harness check so fixing `PerformanceSmoothnessTests`
    or `PerformanceLabTests`' `lab.*` harness doesn't discard unaffected
    `baseline`, `parse`, or `xctest.PerformanceLabTests.*` baselines."""
    if suite_of(name) == "smooth":
        return other.get("smoothHarness", 1) == run.get("smoothHarness", 1)
    if name.startswith("lab."):
        return other.get("labHarness", 1) == run.get("labHarness", 1)
    return True


def slow_link(name):
    """Metrics that wander far more than loopback times: cellular and fault
    conditions, and every frame metric (two identical smoothness runs moved
    their medians by 23%, maxima by up to a third)."""
    parts = name.split(".")
    return parts[0] in ("fault", "smooth") or bool({"cellular", "flapping", "outage"} & set(parts)) \
        or bool(re.search(r"_rtt(180|500)(_|$)", name))


def regression(name, metric, window):
    """Slower than the medians of earlier comparable runs (`window`)? The
    last run alone never flags: one run's noise is too wide for that."""
    current, n = metric.get("median"), metric.get("n") or 0
    if current is None or n < MIN_SAMPLES or not window:
        return False
    unit = metric.get("unit")
    reference = statistics.median(window)
    delta = current - reference
    if delta <= 0:
        return False
    pct = 100.0 * delta / abs(reference) if reference else math.inf
    counted = unit in ("count", "permille")
    floor = REGRESSION_COUNT if counted else {"ms": REGRESSION_MS, "ms/s": REGRESSION_HITCH_RATIO, "kB": REGRESSION_KB}.get(unit, 0.0)
    if slow_link(name):
        if len(window) < BASELINE_RUNS:
            return False
        mad = statistics.median(abs(v - reference) for v in window)
        spread = max(REGRESSION_PCT / 100.0 * reference, 3 * MAD_SCALE * mad)
        if counted:
            return delta >= max(floor, spread) and pct > REGRESSION_PCT
        return delta > max(floor, spread)
    if counted:
        return delta >= floor and pct > REGRESSION_PCT
    return pct > REGRESSION_PCT and delta > floor


def compare_rows(run, history):
    """Each metric against earlier runs in its partition whose suite for it
    was complete and that have it: the last such run, and up to 7 for the
    baseline. A run with `--smooth` and one without both count for the
    baseline suites' metrics."""
    comparable_runs = [h for h in history if h.get("id") != run.get("id") and comparable(run, h)]
    whole = [h for h in comparable_runs if h.get("complete")]
    last = whole[-1] if whole else None
    rows = []
    for name, metric in run["metrics"].items():
        current = metric.get("median")
        previous = [h for h in comparable_runs if suite_of(name) in complete_suites(h) and name in h.get("metrics", {})
                    and metric_comparable(run, h, name)
                    and not any(name.startswith(prefix + ".") for prefix in h.get("incompleteMetrics", {}))]
        last_value = previous[-1]["metrics"][name].get("median") if previous else None
        window_values = [h["metrics"][name]["median"] for h in previous[-BASELINE_RUNS:]]
        baseline = statistics.median(window_values) if window_values else None
        rows.append({
            "metric": name, "unit": metric.get("unit", ""), "n": metric.get("n"),
            "median": current, "p90": metric.get("p90", metric.get("p95")),
            "last": last_value, "baseline": baseline, "baselineRuns": len(window_values),
            "regressed": regression(name, metric, window_values),
        })
    return rows, last


def fmt(value, unit):
    if value is None:
        return "—"
    if unit == "ms":
        return f"{value:,.0f}"
    if unit == "ms/s":
        return f"{value:,.1f}"
    if unit == "kB":
        return f"{value / 1024:,.1f} MB"
    return f"{value:,.0f}"


def delta(current, reference):
    if current is None or reference is None or reference == 0:
        return "—"
    return f"{100.0 * (current - reference) / reference:+.0f}%"


def print_table(run, rows, last):
    device = run.get("device", {})
    print(f"\nperf {run['id']}  {run['sha'][:10]}  {device.get('name', '?')} ({device.get('runtime', '?')})  "
          f"build {run.get('build', '?')}")
    problems = run.get("problems", [])
    lends = sorted(complete_suites(run))
    status = "complete" if run.get("complete") else (
        f"INCOMPLETE ({len(problems)} problems, first: {problems[0] if problems else '?'}): "
        + (f"only its {', '.join(lends)} metrics join baselines" if lends else "not used as a baseline"))
    print(f"harness {run.get('harness', 1)} (lab {run.get('labHarness', 1)}, smooth {run.get('smoothHarness', 1)})  worker {run.get('worker', {}).get('model', '?')}  {status}")
    print(f"last: {last['id'] if last else 'none'} (for reference only)   "
          f"baseline: median of up to {BASELINE_RUNS} earlier runs in the same partition whose suite for the metric was complete")
    print(f"flag vs baseline, with n >= {MIN_SAMPLES}: ms +{REGRESSION_PCT:.0f}% and +{REGRESSION_MS:.0f} ms; "
          f"counts +{REGRESSION_COUNT} and +{REGRESSION_PCT:.0f}%; hitch_ratio +{REGRESSION_HITCH_RATIO:.0f} ms/s and +{REGRESSION_PCT:.0f}%; "
          f"cellular, flapping, outage, fault and frame metrics only with {BASELINE_RUNS} runs, "
          f"over max({REGRESSION_MS:.0f} ms, {REGRESSION_PCT:.0f}%, 3 x {MAD_SCALE} x MAD)\n")
    width = max([len(r["metric"]) for r in rows] + [6])
    header = f"{'metric':<{width}}  {'n':>3}  {'median':>8}  {'p90':>8}  {'last':>8}  {'Δlast':>6}  {'base':>8}  {'Δbase':>6}"
    print(header)
    print("-" * len(header))
    flagged = 0
    for r in rows:
        flag = ""
        if r["regressed"]:
            flagged += 1
            flag = f"  ⚠ base({r['baselineRuns']})"
        print(f"{r['metric']:<{width}}  {r['n'] or 0:>3}  {fmt(r['median'], r['unit']):>8}  {fmt(r['p90'], r['unit']):>8}  "
              f"{fmt(r['last'], r['unit']):>8}  {delta(r['median'], r['last']):>6}  {fmt(r['baseline'], r['unit']):>8}  "
              f"{delta(r['median'], r['baseline']):>6}{flag}")
    print(f"\n{flagged} regression{'s' if flagged != 1 else ''} flagged; ms unless noted"
          + ("; hitch_ratio in ms of hitches per s, counts per iteration" if run.get("smoothWorst") else ""))
    print_worst(run.get("smoothWorst"))
    return flagged


def print_worst(worst):
    """The smoothness suite's longest stalls and largest motion findings,
    with what the test was doing then."""
    if not worst:
        return
    if worst.get("stalls"):
        print("\nworst main-thread stalls: ms, phase, time into it, test step")
        for stall in worst["stalls"]:
            print(f"  {stall['stallMs']:>5}  {stall['phase']:<26} +{stall['atMs'] / 1000:5.1f} s  {stall['step'] or '—'}")
    if worst.get("findings"):
        print("\nlargest motion findings: pt, kind, phase, rows, running motions, test step")
        for finding in worst["findings"]:
            print(f"  {finding['magnitudePt']:>6.1f}  {finding['kind']:<11} {finding['phase']:<26} "
                  f"{finding['rowKinds'] or '—'}  [{finding['motions'] or 'none'}]  {finding['step'] or '—'}")
    if worst.get("findingKinds"):
        print("\nmotion findings by phase, kind and rows:")
        for key, count in list(worst["findingKinds"].items())[:15]:
            print(f"  {count:>4}  {key}")


def record(args):
    run = json.loads(pathlib.Path(args.run).read_text())
    history_path = pathlib.Path(args.history).expanduser()
    history = load_history(history_path)
    rows, last = compare_rows(run, history)
    if any(h.get("id") == run["id"] for h in history):
        print(f"perf-report: {run['id']} is already in the history")
    else:
        history_path.parent.mkdir(parents=True, exist_ok=True)
        with history_path.open("a") as handle:
            handle.write(json.dumps(run, separators=(",", ":")) + "\n")
        print(f"perf-report: appended {run['id']} to {history_path}")
    print_table(run, rows, last)


def compare(args):
    history = load_history(args.history)
    if args.run:
        run = json.loads(pathlib.Path(args.run).read_text())
    elif history:
        run = history[-1]
    else:
        sys.exit("perf-report: no runs yet")
    rows, last = compare_rows(run, history)
    print_table(run, rows, last)


def improvement(name, metric, window):
    """Faster than the baseline by as much as `regression` asks of a slowdown."""
    current = metric.get("median")
    if current is None or not window:
        return False
    return regression(name, {**metric, "median": 2 * statistics.median(window) - current}, window)


def regressions(args):
    """The last run's flagged metrics, one per line; exit 1 when there are any."""
    history = load_history(args.history)
    if not history:
        sys.exit("perf-report: no runs yet")
    run = history[-1]
    rows, _ = compare_rows(run, history)
    flagged = [r for r in rows if r["regressed"]]
    status = "complete" if run.get("complete") else f"incomplete: {'; '.join(run.get('problems', [])[:3])}"
    print(f"perf {run['id']} {run.get('sha', '')[:10]} ({status}): {len(flagged)} regression{'s' if len(flagged) != 1 else ''}")
    for r in flagged:
        print(f"  ⚠ {r['metric']}: {fmt(r['median'], r['unit'])} vs baseline {fmt(r['baseline'], r['unit'])} "
              f"({delta(r['median'], r['baseline'])}, {r['baselineRuns']} runs) {r['unit']}")
    sys.exit(1 if flagged else 0)


# What each metric family measures, for the dashboard's section headings.
FAMILIES = [
    ("cold.", "Launch → first timeline"),
    ("long.", "Long session: open and history paging"),
    ("switch.", "Session switch"),
    ("fault.", "Faults and reconnects"),
    ("lab.", "Lab: switches, resume, launch, memory"),
    ("xctest.PerformanceLabTests.", "XCTest metrics"),
    ("smooth.stream.", "Streaming: main-thread hitches"),
    ("parse.", "Streaming: Markdown parse cost per delta"),
    ("smooth.fling.", "Transcript scroll (fling while paging)"),
    ("smooth.drawer.", "Drawer scroll (60 sessions, 4 streaming)"),
    ("smooth.typing.", "Composer typing"),
    ("smooth.send.", "Send while browsing"),
    ("smooth.send_bottom.", "Send from the bottom"),
    ("smooth.chrome.", "Chrome while streaming (drawer, composer, picker)"),
    ("smooth.switch.", "Switching under flapping"),
    ("smooth.reconnect.", "Reconnect mid-history"),
    ("smooth.photo-return.", "Photo return (plus menu)"),
    ("motion.", "Motion findings"),
    ("", "Other"),
]
# The metrics worth a glance; the rest sit behind "all metrics".
HEADLINE = re.compile(r"(cold_first_timeline|\.first_timeline|switch_complete|older_page|recovery_to_fresh|"
                      r"hitch_ratio|max_stall|keystroke|delta_batch|picker_open|picker_open_stall|picker_close|picker_close_stall|motion_findings|footprint|memory_peak|_rtt0|clock_monotonic|"
                      r"stream_parse_bytes)$|_rtt0_")


def sparkline(values, width=120, height=26):
    points = [v for v in values if v is not None]
    if len(points) < 2:
        return f'<svg width="{width}" height="{height}"></svg>'
    low, high = min(points), max(points)
    span = (high - low) or 1
    step = width / (len(values) - 1)
    coords = [(i * step, height - 3 - (v - low) / span * (height - 6)) for i, v in enumerate(values) if v is not None]
    path = " ".join(f"{'M' if i == 0 else 'L'}{x:.1f},{y:.1f}" for i, (x, y) in enumerate(coords))
    x, y = coords[-1]
    return (f'<svg width="{width}" height="{height}" viewBox="0 0 {width} {height}"><path d="{path}" fill="none" '
            f'stroke="currentColor" stroke-width="1.5"/><circle cx="{x:.1f}" cy="{y:.1f}" r="2.5" fill="currentColor"/></svg>')


def dashboard_rows(history):
    """Per metric of the newest run's partition: its medians run by run (only
    from runs whose suite for it was complete), and the newest against the
    baseline of up to 7 runs before it."""
    if not history:
        return None, [], []
    run = history[-1]
    runs = [h for h in history if comparable(run, h)]
    names = sorted({name for h in runs for name in h.get("metrics", {})})
    out = []
    for name in names:
        series, samples = [], []
        for h in runs:
            metric = h.get("metrics", {}).get(name)
            usable = metric and suite_of(name) in complete_suites(h) \
                and metric_comparable(run, h, name) \
                and not any(name.startswith(prefix + ".") for prefix in h.get("incompleteMetrics", {}))
            series.append(metric["median"] if usable else None)
            if usable:
                samples.append((h, metric))
        if not samples:
            continue
        latest_run, latest = samples[-1]
        window = [m["median"] for _, m in samples[:-1][-BASELINE_RUNS:]]
        baseline = statistics.median(window) if window else None
        state = "regressed" if regression(name, latest, window) else "improved" if improvement(name, latest, window) else "steady"
        out.append({"metric": name, "unit": latest.get("unit", ""), "series": series, "latest": latest.get("median"),
                    "p90": latest.get("p90", latest.get("p95")), "n": latest.get("n"), "baseline": baseline,
                    "baselineRuns": len(window), "state": state, "latestRun": latest_run.get("id"),
                    "headline": bool(HEADLINE.search(name))})
    return run, runs, out


def load_text(run):
    """The worker's load average over its cores, start → end, when recorded."""
    load = run.get("load") or {}
    if "start" not in load:
        return "—"
    return f'{load["start"]:.0f} → {load["end"]:.0f} / {load.get("cpus", "?")}'


def html(args):
    import html as escape
    history = load_history(args.history)
    run, runs, rows = dashboard_rows(history)
    out = pathlib.Path(args.out).expanduser()
    out.parent.mkdir(parents=True, exist_ok=True)
    e = escape.escape
    if run is None:
        out.write_text("<!doctype html><title>OpenCode iOS performance</title><p>No runs yet.</p>\n")
        print(f"perf-report: no runs; wrote {out}")
        return
    device, worker = run.get("device", {}), run.get("worker", {})
    flagged = [r for r in rows if r["state"] == "regressed"]
    improved = [r for r in rows if r["state"] == "improved"]

    def table(family_rows):
        body = []
        for r in family_rows:
            colour = {"regressed": "bad", "improved": "good"}.get(r["state"], "")
            flag = {"regressed": "▲ slower", "improved": "▼ faster"}.get(r["state"], "")
            body.append(
                f'<tr class="{colour}{"" if r["headline"] else " minor"}"><td class="name">{e(r["metric"])}</td>'
                f'<td class="spark">{sparkline(r["series"])}</td>'
                f'<td class="num">{fmt(r["latest"], r["unit"])} <span class="unit">{e(r["unit"] if r["unit"] != "kB" else "")}</span></td>'
                f'<td class="num dim">{fmt(r["p90"], r["unit"])}</td><td class="num dim">{r["n"] or ""}</td>'
                f'<td class="num">{fmt(r["baseline"], r["unit"])}<span class="dim"> ({r["baselineRuns"]})</span></td>'
                f'<td class="num">{delta(r["latest"], r["baseline"])}</td><td class="flag">{flag}</td></tr>')
        return ('<table><thead><tr><th>metric</th><th>trend</th><th>latest</th><th>p90</th><th>n</th>'
                '<th>baseline (runs)</th><th>Δ</th><th></th></tr></thead><tbody>' + "".join(body) + "</tbody></table>")

    sections, used = [], set()
    for prefix, title in FAMILIES:
        family = [r for r in rows if r["metric"].startswith(prefix) and r["metric"] not in used]
        used.update(r["metric"] for r in family)
        if family:
            bad = sum(r["state"] == "regressed" for r in family)
            sections.append(f'<section><h2>{e(title)}{f" <span class=badge>{bad} slower</span>" if bad else ""}</h2>{table(family)}</section>')
    run_rows = "".join(
        f'<tr><td>{e(h.get("id", "?"))}</td><td>{e(h.get("branch", ""))}</td><td><code>{e(h.get("sha", "")[:10])}</code></td>'
        f'<td>{e(", ".join(sorted(complete_suites(h))) or "none")}</td><td class="num">{load_text(h)}</td>'
        f'<td class="dim">{e("; ".join(h.get("problems", [])[:2]))}</td></tr>' for h in reversed(runs[-15:]))
    summary = (f'<p class="summary"><b class="{"bad" if flagged else "good"}">{len(flagged)} slower</b> · '
               f'<b class="good">{len(improved)} faster</b> · {len(rows)} metrics · {len(runs)} runs in this partition</p>')
    if flagged:
        summary += "<ul class=flags>" + "".join(
            f'<li class=bad>{e(r["metric"])}: {fmt(r["latest"], r["unit"])} vs {fmt(r["baseline"], r["unit"])} ({delta(r["latest"], r["baseline"])})</li>'
            for r in flagged) + "</ul>"
    page = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>OpenCode iOS performance</title>
<style>
:root {{ color-scheme: light dark; --bad: #d1242f; --good: #1a7f37; --dim: #8b8f98; }}
body {{ font: 14px/1.4 -apple-system, system-ui, sans-serif; margin: 24px auto; max-width: 1100px; padding: 0 16px; }}
h1 {{ font-size: 22px; margin-bottom: 4px; }} h2 {{ font-size: 16px; margin: 28px 0 8px; }}
.meta, .dim {{ color: var(--dim); }} .unit {{ color: var(--dim); font-size: 11px; }}
table {{ border-collapse: collapse; width: 100%; }}
th {{ text-align: left; font-weight: 500; color: var(--dim); font-size: 12px; padding: 4px 8px; border-bottom: 1px solid #8884; }}
td {{ padding: 3px 8px; border-bottom: 1px solid #8882; vertical-align: middle; }}
td.name {{ font-family: ui-monospace, SFMono-Regular, monospace; font-size: 12px; }}
td.num {{ text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }}
td.spark {{ color: #4c7bd9; width: 130px; }}
tr.bad td.spark, .bad {{ color: var(--bad); }} tr.good td.spark, .good {{ color: var(--good); }}
tr.bad td.name, tr.bad td.flag {{ color: var(--bad); font-weight: 600; }} tr.good td.flag {{ color: var(--good); }}
body:not(.all) tr.minor {{ display: none; }}
.badge {{ background: var(--bad); color: white; border-radius: 9px; font-size: 11px; padding: 1px 7px; vertical-align: 2px; }}
.summary {{ font-size: 15px; }} ul.flags {{ margin-top: 0; }}
label {{ cursor: pointer; user-select: none; }}
</style></head>
<body>
<h1>OpenCode iOS performance</h1>
<p class="meta">Newest run <b>{e(run.get("id", "?"))}</b> on {e(run.get("branch", "?"))} <code>{e(run.get("sha", "")[:10])}</code> ·
{e(device.get("name", "?"))} ({e(device.get("runtime", "?"))}) · worker {e(worker.get("model", "?"))} ·
harness {run.get("harness", 1)}/{run.get("labHarness", 1)}/{run.get("smoothHarness", 1)} · {e("complete" if run.get("complete") else "incomplete")}</p>
{summary}
<p class="meta">Each row: the median of the newest run that measured it, its trend over this partition's runs, and the baseline: the
median of up to {BASELINE_RUNS} runs before it. Red is a regression by perf-report's rules (docs/performance.md), green an
improvement by the same margin. Times in ms, hitch ratio in ms of lateness per s, counts per iteration. Lower is better.
<label><input type="checkbox" onchange="document.body.classList.toggle('all', this.checked)"> all metrics</label></p>
{"".join(sections)}
<section><h2>Runs</h2><table><thead><tr><th>run</th><th>branch</th><th>sha</th><th>complete suites</th><th>worker load</th><th>problems</th></tr></thead>
<tbody>{run_rows}</tbody></table></section>
</body></html>
"""
    out.write_text(page)
    print(f"perf-report: {len(rows)} metrics, {len(flagged)} slower, {len(improved)} faster → {out}")


# -- tests -------------------------------------------------------------------------

class ReportTests(unittest.TestCase):
    def test_phases_marks_and_recovery(self):
        state = {"archive": {"marks": [], "timeline": []}, "timeline": [
            {"action": "outage", "enabled": True, "t": 1000},
            {"action": "outage", "enabled": False, "t": 7000},
            {"action": "drop", "ms": 3000, "t": 20000},
        ], "marks": [
            {"name": "benchmark_phase:switch:loopback", "t": 0},
            {"name": "perf_switch_complete", "t": 100, "ms": 300},
            {"name": "perf_switch_complete", "t": 200, "ms": 500},
            {"name": "benchmark_phase:fault:outage", "t": 900},
            {"name": "perf_reconnect_fresh", "t": 7400, "ms": 6400},
            {"name": "perf_reconnect_fresh", "t": 23900, "ms": 3900},
            {"name": "benchmark_phase:idle", "t": 30000},
            {"name": "perf_switch_complete", "t": 30100, "ms": 999},
        ]}
        metrics = baseline_metrics(state)
        self.assertEqual(metrics["switch.loopback.switch_complete"]["median"], 400)
        self.assertEqual(metrics["switch.loopback.switch_complete"]["n"], 2)
        self.assertEqual(metrics["fault.outage.recovery_to_fresh"]["values"], [400, 900])
        self.assertNotIn("idle.switch_complete", metrics)

    def test_a_run_is_complete_only_with_all_its_evidence(self):
        import tempfile
        with tempfile.TemporaryDirectory() as raw:
            directory = pathlib.Path(raw)
            (directory / "baseline-perf.json").write_text('{"marks": [{"name": "benchmark_phase:cold:loopback", "t": 0}, ')
            (directory / "lab.log").write_text("METRIC cold_launch_rtt0_p50_ms=500 p95=600 max=700 n=3\n")
            metrics, problems, _ = extract(directory, {"lab": 0, "baseline": 0})
            self.assertEqual(metrics["lab.cold_launch_rtt0"]["median"], 500)
            self.assertTrue(any(p.startswith("baseline-perf.json:") for p in problems["baseline"]), "truncated marks")
            self.assertIn("no lab.xcresult", problems["lab"])
            self.assertIn("missing lab.cold_launch_rtt500", problems["lab"])
            self.assertIn("missing fault.outage.recovery_to_fresh", problems["baseline"])
            self.assertNotIn("smooth", problems, "the smoothness suite is optional")
            _, problems, _ = extract(directory, {"baseline": 0})
            self.assertIn("lab: didn't run", problems["lab"])
            _, problems, _ = extract(directory, {"smooth": 0})
            self.assertTrue(any(p.startswith("smooth-perf.json:") for p in problems["smooth"]))

    def test_parse_suite_reads_its_log(self):
        import tempfile
        with tempfile.TemporaryDirectory() as raw:
            directory = pathlib.Path(raw)
            (directory / "parse.log").write_text(
                "METRIC stream_parse_bytes_p50=180 p95=900 max=2100 n=1100\n"
                "METRIC stream_parse_total_kb=240 n=1\nMETRIC stream_parse_permille_of_whole_text=17 n=1\n")
            metrics, problems, _ = extract(directory, {"parse": 0})
            self.assertEqual(metrics["parse.stream_parse_bytes"], {"unit": "count", "n": 1100, "median": 180, "p95": 900, "max": 2100})
            self.assertEqual(metrics["parse.stream_parse_total"]["unit"], "kB")
            self.assertEqual(suite_of("parse.stream_parse_bytes"), "parse")
            self.assertEqual([p for p in problems["parse"] if p.startswith("missing")], [])

    def test_memory_footprint_metric_parses_sample_count_and_flags_regressions(self):
        parsed = lab_log_metrics(
            "METRIC memory_9_sessions_footprint_p50_kb=78162 max_kb=79000 first_kb=64000 last_kb=78162 n=8\n"
            "METRIC memory_9_sessions_growth_kb=14162 n=8\n"
        )
        foot = parsed["lab.memory_9_sessions_footprint"]
        growth = parsed["lab.memory_9_sessions_growth"]
        self.assertEqual(foot, {"unit": "kB", "n": 8, "median": 78162})
        self.assertEqual(growth, {"unit": "kB", "n": 8, "median": 14162})
        self.assertTrue(regression("lab.memory_9_sessions_footprint", foot, [64000, 64500, 64200]))

    def test_smooth_phases_split_by_iteration(self):
        state = {"marks": [
            {"name": "benchmark_phase:smooth.fling:cellular", "t": 1000},
            {"name": "benchmark_step:fling up 1", "t": 1100},
            {"name": "frames_window", "t": 1700, "since": 1200, "frames": 30, "spanMs": 500, "hitchMs": 50,
             "dropped": 3, "long": 2, "stall50": 1, "stall100": 0, "stall250": 0, "maxMs": 60},
            {"name": "frame_stall", "t": 1660, "since": 1600, "stallMs": 60},
            {"name": "benchmark_phase:idle", "t": 2000},
            {"name": "frames_window", "t": 2600, "since": 2100, "frames": 30, "spanMs": 500, "hitchMs": 500,
             "dropped": 30, "long": 3, "stall50": 3, "stall100": 3, "stall250": 1, "maxMs": 300},
            {"name": "benchmark_phase:smooth.fling:cellular", "t": 3000},
            {"name": "frames_window", "t": 3500, "since": 3000, "frames": 30, "spanMs": 1000, "hitchMs": 0,
             "dropped": 0, "long": 0, "stall50": 0, "stall100": 0, "stall250": 0, "maxMs": 17},
            {"name": "benchmark_value", "t": 3600, "metric": "screen_changed_permille", "value": 4},
            {"name": "benchmark_phase:motion.fling:cellular", "t": 4000},
            {"name": "motion_finding", "t": 4100, "kind": "snap", "rowKinds": "tools", "magnitude10": 125},
            {"name": "motion_finding", "t": 4200, "kind": "duplicate", "rowKinds": "user"},
            {"name": "motion_frames", "t": 4300, "first": 4050, "last": 4290, "observed": 15, "frames": 40},
            {"name": "benchmark_phase:motion.fling:cellular", "t": 5000},
            {"name": "motion_frames", "t": 5900, "first": 5100, "last": 5800, "observed": 42, "frames": 0, "rest": 1},
            {"name": "benchmark_phase:smooth.switch:flapping", "t": 6000},
            {"name": "benchmark_phase:idle", "t": 7000},
        ]}
        metrics, worst, incomplete = smooth_metrics(state)
        self.assertEqual(metrics["smooth.fling.cellular.hitch_ratio"]["values"], [100.0, 0.0])
        self.assertEqual(metrics["smooth.fling.cellular.hitch_ratio"]["unit"], "ms/s")
        self.assertEqual(metrics["smooth.fling.cellular.dropped_frames"]["values"], [3, 0], "idle windows don't count")
        self.assertEqual(metrics["smooth.fling.cellular.max_stall"]["values"], [60, 17])
        self.assertEqual(metrics["smooth.fling.cellular.screen_changed_permille"]["values"], [4])
        self.assertEqual(metrics["motion.fling.cellular.motion_snap"]["values"], [1, 0])
        self.assertEqual(metrics["motion.fling.cellular.motion_other"]["values"], [1, 0])
        self.assertEqual(metrics["motion.fling.cellular.motion_findings"]["values"], [2, 0])
        self.assertEqual(worst["stalls"], [{"phase": "smooth.fling:cellular", "stallMs": 60, "atMs": 600, "step": "fling up 1"}])
        self.assertEqual(worst["findings"][0]["magnitudePt"], 12.5)
        self.assertEqual(incomplete, {"smooth.switch.flapping": ["iteration 1: no frame windows"]})
        self.assertFalse(any(k.startswith("smooth.switch.flapping.") for k in metrics))
        self.assertEqual(worst["motionFrames"], 40)

    def test_app_latencies_pool_over_iterations(self):
        window = {"name": "frames_window", "frames": 30, "spanMs": 1000, "hitchMs": 0}
        state = {"marks": [
            {"name": "benchmark_phase:smooth.typing:loopback", "t": 0},
            {**window, "t": 900, "since": 0},
            {"name": "perf_keystroke", "t": 100, "ms": 20},
            {"name": "perf_keystroke", "t": 200, "ms": 40},
            {"name": "benchmark_phase:smooth.typing:loopback", "t": 1000},
            {**window, "t": 1900, "since": 1000},
            {"name": "perf_keystroke", "t": 1100, "ms": 30},
            {"name": "benchmark_phase:idle", "t": 2000},
            {"name": "perf_keystroke", "t": 2100, "ms": 999},
        ]}
        metrics, _, incomplete = smooth_metrics(state)
        self.assertEqual(incomplete, {})
        self.assertEqual(metrics["smooth.typing.loopback.keystroke"]["values"], [20, 40, 30])
        self.assertEqual(metrics["smooth.typing.loopback.keystroke"]["unit"], "ms")

    def test_each_phase_needs_its_own_evidence(self):
        def marks(*extra):
            return {"marks": sorted([
                {"name": "benchmark_phase:smooth.stream:loopback", "t": 0},
                {"name": "frames_window", "t": 500, "since": 0, "frames": 30, "spanMs": 500, "hitchMs": 0},
                {"name": "frames_window", "t": 1000, "since": 500, "frames": 30, "spanMs": 500, "hitchMs": 0},
                {"name": "benchmark_phase:smooth.stream:loopback", "t": 1000},
                {"name": "frames_window", "t": 1500, "since": 1000, "frames": 30, "spanMs": 500, "hitchMs": 0},
                {"name": "benchmark_phase:motion.stream:loopback", "t": 4000},
                {"name": "motion_frames", "t": 4600, "first": 4100, "last": 4600, "observed": 30, "frames": 30},
                {"name": "benchmark_phase:motion.stream:loopback", "t": 5000},
                {"name": "benchmark_value", "t": 5500, "metric": "screen_changed_permille", "value": 0},
                {"name": "benchmark_phase:idle", "t": 6000},
                *extra], key=lambda m: m["t"])}
        metrics, _, incomplete = smooth_metrics(marks())
        self.assertEqual(sorted(incomplete), ["motion.stream.loopback", "smooth.stream.loopback"])
        self.assertIn("iteration 2: frame windows cover 500 of 3000 ms", incomplete["smooth.stream.loopback"])
        self.assertEqual(incomplete["motion.stream.loopback"], ["iteration 2: Motion Watch observed nothing"],
                         "one phase's ticks don't vouch for the next")
        self.assertNotIn("motion.stream.loopback.motion_findings", metrics, "missing evidence isn't zero findings")
        self.assertNotIn("smooth.stream.loopback.hitch_ratio", metrics)
        self.assertEqual(metrics["motion.stream.loopback.screen_changed_permille"]["values"], [0], "the test's own numbers stay")
        rest = {"name": "motion_frames", "t": 5900, "first": 5050, "last": 5900, "observed": 50, "frames": 0, "rest": 1}
        windows = [{"name": "frames_window", "t": t, "since": t - 500, "frames": 30, "spanMs": 500, "hitchMs": 0}
                   for t in range(2000, 4001, 500)]
        metrics, _, incomplete = smooth_metrics(marks(rest, *windows))
        self.assertEqual(incomplete, {}, "a resting observation is evidence of a still phase")
        self.assertEqual(metrics["motion.stream.loopback.motion_findings"]["values"], [0, 0])
        self.assertEqual(metrics["smooth.stream.loopback.hitch_ratio"]["n"], 2)
        spanning = {"name": "motion_frames", "t": 6100, "first": 4900, "last": 6100, "observed": 2, "frames": 0, "rest": 1}
        _, _, incomplete = smooth_metrics(marks(spanning, *windows))
        self.assertEqual(incomplete, {"motion.stream.loopback": ["iteration 2: Motion Watch observed nothing"]},
                         "ticks before and after a phase don't vouch for it")

    def test_a_suite_complete_on_its_own_lends_its_metrics_a_baseline(self):
        device = {"model": "iPhone-17-Pro-Max", "runtime": "iOS-27-0"}
        base = {"device": device, "worker": {}, "build": BUILD, "harness": HARNESS}
        smooth = {"unit": "ms/s", "n": 3, "median": 2.0}
        history = [
            {**base, "id": "a", "complete": True, "metrics": {"switch.loopback.x": {"unit": "ms", "n": 5, "median": 100}}},
            {**base, "id": "b", "complete": False, "completeSuites": ["smooth"],
             "metrics": {"smooth.stream.loopback.hitch_ratio": smooth, "switch.loopback.x": {"unit": "ms", "n": 5, "median": 1}}},
        ]
        run = {**base, "id": "now", "metrics": {"smooth.stream.loopback.hitch_ratio": {**smooth, "median": 9.0},
                                                "switch.loopback.x": {"unit": "ms", "n": 5, "median": 101}}}
        rows = {r["metric"]: r for r in compare_rows(run, history)[0]}
        self.assertEqual(rows["switch.loopback.x"]["baseline"], 100, "the incomplete run's baseline suite is left out")
        self.assertEqual(rows["smooth.stream.loopback.hitch_ratio"]["baseline"], 2.0)
        self.assertEqual(rows["smooth.stream.loopback.hitch_ratio"]["baselineRuns"], 1)
        self.assertEqual(suite_of("xctest.PerformanceSmoothnessTests.testFlingHitchMetric.x"), "smooth")
        self.assertEqual(complete_suites({"complete": True}), {"lab", "baseline"})
        history.append({**base, "id": "c", "completeSuites": ["smooth"], "incompleteMetrics": {"smooth.stream.loopback": ["x"]},
                        "metrics": {"smooth.stream.loopback.hitch_ratio": {**smooth, "median": 50.0}}})
        rows = {r["metric"]: r for r in compare_rows(run, history)[0]}
        self.assertEqual(rows["smooth.stream.loopback.hitch_ratio"]["baselineRuns"], 1, "an incomplete metric lends no baseline")
        older = {**run, "smoothHarness": SMOOTH_HARNESS}
        rows = {r["metric"]: r for r in compare_rows(older, history)[0]}
        self.assertEqual(rows["smooth.stream.loopback.hitch_ratio"]["baselineRuns"], 0, "older smoothness runs measured differently")
        self.assertEqual(rows["switch.loopback.x"]["baseline"], 100, "the load suites' history stays")

        history[0]["metrics"].update({
            "lab.uncached_switch_rtt180_first_frame": {"unit": "ms", "n": 3, "median": 460},
            "xctest.PerformanceLabTests.testSwitchSessions.clock_monotonic_time": {"unit": "ms", "n": 7, "median": 520},
        })
        newer_lab = {
            **run,
            "labHarness": LAB_HARNESS,
            "metrics": {
                **run["metrics"],
                "lab.uncached_switch_rtt180_first_frame": {"unit": "ms", "n": 5, "median": 370},
                "xctest.PerformanceLabTests.testSwitchSessions.clock_monotonic_time": {"unit": "ms", "n": 7, "median": 525},
            },
        }
        rows = {r["metric"]: r for r in compare_rows(newer_lab, history)[0]}
        self.assertEqual(rows["lab.uncached_switch_rtt180_first_frame"]["baselineRuns"], 0, "lab.* workload changes don't mix with labHarness 1")
        self.assertEqual(rows["switch.loopback.x"]["baseline"], 100, "baseline suite history stays")
        self.assertEqual(rows["xctest.PerformanceLabTests.testSwitchSessions.clock_monotonic_time"]["baseline"], 520, "untouched XCTest measure blocks keep their baseline")

    def test_frames_only_scenarios_expect_no_motion_findings(self):
        source = (pathlib.Path(__file__).resolve().parent.parent / "OpenCodeUITests/PerformanceSmoothnessTests.swift").read_text()
        frames_only = {f"{s}.{c}" for s, c in re.findall(
            r'everyPass\(scenario: "(\w[\w-]*)", condition: "(\w+)", passes: \[\.frames\]\)', source)}
        self.assertEqual(frames_only, set(FRAMES_ONLY_SCENARIOS), "the suite's frames-only scenarios")
        self.assertIn("smooth.drawer.loopback.hitch_ratio", EXPECTED["smooth"])
        self.assertNotIn("motion.drawer.loopback.motion_findings", EXPECTED["smooth"])
        self.assertIn("motion.stream.loopback.motion_findings", EXPECTED["smooth"])

    def test_lab_metric_lines(self):
        text = "METRIC cached_switch_rtt0_first_frame_p50_ms=120 p95=180 max=200 n=4\n" \
               "METRIC memory_9_sessions_footprint_p50_kb=90000 max_kb=95000 first_kb=1 last_kb=2\n"
        metrics = lab_log_metrics(text)
        self.assertEqual(metrics["lab.cached_switch_rtt0_first_frame"], {"unit": "ms", "n": 4, "median": 120, "p95": 180, "max": 200})
        self.assertEqual(metrics["lab.memory_9_sessions_footprint"]["unit"], "kB")

    def test_xcresult_seconds_become_ms(self):
        metrics = parse_xcresult_metrics([{"testIdentifier": "PerformanceLabTests/testSwitchSessions()", "testRuns": [
            {"metrics": [{"displayName": "Clock Monotonic Time", "unitOfMeasurement": "s", "measurements": [0.5, 0.7, 0.6]}]}]}])
        self.assertEqual(metrics["xctest.PerformanceLabTests.testSwitchSessions.clock_monotonic_time"]["median"], 600)

    def test_regression_rules(self):
        ms = {"unit": "ms", "n": 5}
        self.assertFalse(regression("switch.loopback.x", {**ms, "median": 130}, [100]))   # +30%, +30 ms
        self.assertFalse(regression("switch.loopback.x", {**ms, "median": 1060}, [1000]))  # +6%, +60 ms
        self.assertTrue(regression("switch.loopback.x", {**ms, "median": 1200}, [1000]))
        self.assertFalse(regression("switch.loopback.x", {**ms, "median": 1200, "n": 2}, [1000]), "too few samples")
        self.assertFalse(regression("switch.loopback.x", {**ms, "median": 1200}, []), "the last run alone never flags")
        self.assertTrue(regression("lab.memory", {"unit": "kB", "n": 7, "median": 80_000}, [70_000]))
        self.assertFalse(regression("lab.memory", {"unit": "kB", "n": 7, "median": 8_000}, [7_000]), "under the 1 MB floor")
        self.assertFalse(regression("lab.memory_delta", {"unit": "kB", "n": 7, "median": -3_000}, [-1_000]), "lower is never a regression")
        self.assertTrue(regression("lab.memory_delta", {"unit": "kB", "n": 7, "median": 1_500}, [-1_000]))
        self.assertFalse(regression("lab.memory_delta", {"unit": "kB", "n": 7, "median": -100}, [-200]), "a delta near zero")
        count = {"unit": "count", "n": 3}
        self.assertFalse(regression("lab.drops", {**count, "median": 4}, [1]), "+3 is under the count floor")
        self.assertTrue(regression("lab.drops", {**count, "median": 9}, [3]))
        self.assertFalse(regression("lab.drops", {**count, "median": 60}, [55]), "+5 but under 10%")
        ratio = {"unit": "ms/s", "n": 3}
        self.assertFalse(regression("smooth.stream.loopback.hitch_ratio", {**ratio, "median": 8}, [2] * 6), "frame metrics need seven runs")
        self.assertFalse(regression("smooth.stream.loopback.hitch_ratio", {**ratio, "median": 6}, [2] * 7), "+4 ms/s is under the floor")
        self.assertTrue(regression("smooth.stream.loopback.hitch_ratio", {**ratio, "median": 8}, [2] * 7))
        self.assertFalse(slow_link("motion.stream.loopback.motion_findings"), "findings are counts that rest at zero")
        drops = "smooth.switch.flapping.dropped_frames"
        self.assertTrue(slow_link(drops))
        self.assertFalse(regression(drops, {**count, "median": 30}, [10] * 6), "fault counts need seven runs")
        self.assertTrue(regression(drops, {**count, "median": 30}, [10] * 7))
        self.assertFalse(regression(drops, {**count, "median": 30}, [2, 5, 10, 10, 10, 15, 18]), "within 3 x 1.4826 x MAD (5)")

    def test_slow_link_metrics_need_seven_runs_and_beat_their_spread(self):
        self.assertTrue(slow_link("fault.outage.reconnect_fresh"))
        self.assertTrue(slow_link("long.cellular.older_page"))
        self.assertTrue(slow_link("lab.uncached_switch_rtt500_first_frame"))
        self.assertTrue(slow_link("lab.cold_launch_rtt500"))
        self.assertFalse(slow_link("lab.cold_launch_rtt0"))
        self.assertFalse(slow_link("switch.loopback.switch_complete"))
        metric = {"unit": "ms", "n": 10, "median": 1200}
        self.assertFalse(regression("long.cellular.x", metric, [1000] * 6), "six runs aren't enough")
        self.assertTrue(regression("long.cellular.x", metric, [1000] * 7))
        noisy = [800, 900, 1000, 1000, 1100, 1200, 1300]   # MAD 100: 3 x 1.4826 x 100 = 445 ms
        self.assertFalse(regression("long.cellular.x", {**metric, "median": 1400}, noisy))
        self.assertTrue(regression("long.cellular.x", {**metric, "median": 1500}, noisy))

    def test_dashboard_trends_and_flags(self):
        device = {"model": "iPhone-17-Pro-Max", "runtime": "iOS-27-0"}
        base = {"device": device, "worker": {}, "build": BUILD, "harness": HARNESS, "complete": True}
        history = [{**base, "id": f"r{i}", "metrics": {"switch.loopback.switch_complete": {"unit": "ms", "n": 5, "median": 400 + i},
                                                       "cold.loopback.cold_first_timeline": {"unit": "ms", "n": 5, "median": 4000}}}
                   for i in range(4)]
        history.append({**base, "id": "now", "metrics": {"switch.loopback.switch_complete": {"unit": "ms", "n": 5, "median": 600},
                                                         "cold.loopback.cold_first_timeline": {"unit": "ms", "n": 5, "median": 3000}}})
        history.append({**base, "id": "other", "harness": 1, "metrics": {}})
        run, runs, rows = dashboard_rows(history[:-1])
        rows = {r["metric"]: r for r in rows}
        self.assertEqual(rows["switch.loopback.switch_complete"]["series"], [400, 401, 402, 403, 600])
        self.assertEqual(rows["switch.loopback.switch_complete"]["state"], "regressed")
        self.assertEqual(rows["cold.loopback.cold_first_timeline"]["state"], "improved")
        self.assertEqual(rows["switch.loopback.switch_complete"]["baselineRuns"], 4)
        self.assertIn("<path", sparkline([1, None, 3]))

    def test_compare_uses_complete_runs_in_the_same_partition(self):
        device = {"model": "iPhone-17-Pro-Max", "runtime": "iOS-27-0"}
        worker = {"model": "Mac16,11", "cpu": "Apple M4 Pro", "memoryGB": 64}
        base = {"device": device, "worker": worker, "build": BUILD, "harness": HARNESS, "complete": True}
        history = [{**base, "id": f"r{i}", "metrics": {"m": {"unit": "ms", "n": 5, "median": 1000 + i}}} for i in range(9)]
        history.append({**base, "id": "failed", "complete": False, "metrics": {"m": {"unit": "ms", "n": 5, "median": 1}}})
        history.append({**base, "id": "old", "harness": 1, "metrics": {"m": {"unit": "ms", "n": 5, "median": 1}}})
        history.append({**base, "id": "studio", "worker": {**worker, "model": "Mac15,14"}, "metrics": {"m": {"unit": "ms", "n": 5, "median": 1}}})
        legacy = {"id": "legacy", "device": device, "build": BUILD, "complete": True, "metrics": {"m": {"unit": "ms", "n": 5, "median": 1}}}
        history.append(legacy)
        run = {**base, "id": "now", "metrics": {"m": {"unit": "ms", "median": 1300, "n": 5}}}
        rows, last = compare_rows(run, history)
        self.assertEqual(last["id"], "r8")
        self.assertEqual(rows[0]["baselineRuns"], 7)
        self.assertEqual(rows[0]["baseline"], 1005)
        self.assertTrue(rows[0]["regressed"])
        self.assertEqual(partition(legacy)[-1], 1, "runs without a harness version are version 1")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    s = sub.add_parser("summarize")
    for flag in ("--dir", "--run-id", "--sha", "--branch", "--device", "--host", "--worker", "--timing", "--suites", "--load"):
        s.add_argument(flag, default="")
    s.add_argument("--iterations", type=int, default=0)
    r = sub.add_parser("record")
    r.add_argument("run")
    r.add_argument("--history", required=True)
    c = sub.add_parser("compare")
    c.add_argument("--history", required=True)
    c.add_argument("--run")
    g = sub.add_parser("regressions")
    g.add_argument("--history", required=True)
    h = sub.add_parser("html")
    h.add_argument("--history", required=True)
    h.add_argument("--out", default=".lab-output/perf/dashboard/index.html")
    sub.add_parser("self-test")
    args = parser.parse_args()
    if args.command == "self-test":
        unittest.main(argv=[__file__])
    {"summarize": summarize, "record": record, "compare": compare, "regressions": regressions, "html": html}[args.command](args)


if __name__ == "__main__":
    main()
