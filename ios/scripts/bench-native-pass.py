#!/usr/bin/env python3
"""Run opt-in native metrics on a caller-owned simulator (build first)."""
import argparse
import json
import pathlib
import plistlib
import statistics
import subprocess
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--label", required=True)
    parser.add_argument("--port", type=int, default=4400)
    parser.add_argument("--derived", default=".lab-build-ui")
    parser.add_argument("--only", action="append", default=[])
    args = parser.parse_args()
    output = ROOT / ".lab-output" / "native-pass" / args.label
    output.mkdir(parents=True, exist_ok=False)
    voice_script = output / "quiet-voice.json"
    voice_script.write_text('{"clips":[]}')
    products = ROOT / args.derived / "Build/Products"
    source = max(products.glob("OpenCodeApprovals_*.xctestrun"), key=lambda path: path.stat().st_mtime)
    plan = plistlib.loads(source.read_bytes())
    plan["OpenCodeUITests"].setdefault("EnvironmentVariables", {}).update({
        "NATIVE_PERF": "1", "PERF_PORT": str(args.port),
        "GAUNTLET_PORT": str(args.port), "SESSION_LAB_PORT": str(args.port + 1),
        "PERF_VOICE_SCRIPT": str(voice_script),
    })
    selected = products / f"native-pass-{args.label}.xctestrun"
    selected.write_bytes(plistlib.dumps(plan))
    # A reused simulator can launch the previous runner after an incremental
    # build. Reinstall that bundle explicitly; retain the app's measured state.
    target = plan["OpenCodeUITests"]
    subprocess.run(["xcrun", "simctl", "uninstall", args.device, target["TestHostBundleIdentifier"]], check=True)
    runner = target["TestHostPath"].replace("__TESTROOT__", str(products))
    subprocess.run(["xcrun", "simctl", "install", args.device, runner], check=True)
    app = target["UITargetAppPath"].replace("__TESTROOT__", str(products))
    subprocess.run(["xcrun", "simctl", "install", args.device, app], check=True)
    with (output / "test.log").open("w") as log:
        result = subprocess.run([
            "xcodebuild", "test-without-building", "-xctestrun", str(selected),
            "-destination", f"platform=iOS Simulator,id={args.device}",
            "-parallel-testing-enabled", "NO", "-resultBundlePath", str(output / "tests.xcresult"),
            *[f"-only-testing:OpenCodeUITests/{test}" for test in (args.only or ["PerformanceLabTests"])],
        ], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
    with urllib.request.urlopen(f"http://127.0.0.1:{args.port}/lab/state") as response:
        (output / "fixture.json").write_bytes(response.read())
    if any(test.startswith("PerformanceVoiceLabTests") for test in args.only):
        with urllib.request.urlopen(f"http://127.0.0.1:{args.port + 1}/lab/state") as response:
            (output / "voice-fixture.json").write_bytes(response.read())
    with (output / "report.json").open("w") as report:
        subprocess.run(["python3", "scripts/gauntlet-fixture.py", "--port", str(args.port), "report"],
                       cwd=ROOT, stdout=report, check=True)
    metrics = subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "metrics", "--path", str(output / "tests.xcresult"),
    ], text=True)
    (output / "metrics.json").write_text(metrics)
    summary = []
    for test in json.loads(metrics):
        for run in test["testRuns"]:
            for metric in run["metrics"]:
                samples = metric["measurements"]
                if not samples:
                    continue
                median = statistics.median(samples)
                summary.append({"test": test["testIdentifier"], "metric": metric["displayName"],
                                "unit": metric["unitOfMeasurement"], "median": median,
                                "mad": statistics.median(abs(value - median) for value in samples),
                                "samples": samples})
    (output / "summary.json").write_text(json.dumps(summary, indent=2))
    suites = {
        "PerformanceLabTests": ["testRememberedLaunch", "testSwitchSessions", "testHeavySessionOpen"],
        "PerformanceVoiceLabTests": ["testIdleTranscript", "testQuietVoiceCall", "testBackgroundVoiceCall", "testCoveredVoiceCall"],
    }
    expected = set()
    for selection in args.only or ["PerformanceLabTests"]:
        suite, _, method = selection.partition("/")
        if suite in suites:
            expected.update(f"{suite}/{name}()" for name in ([method] if method else suites[suite]))
    missing = expected - {row["test"] for row in summary}
    if result.returncode == 0 and missing:
        raise RuntimeError(f"Missing measurement tests: {sorted(missing)}")
    print(json.dumps({"result": result.returncode, "evidence": str(output)}))
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
