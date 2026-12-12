#!/usr/bin/env python3
"""Build optimized app/tests and run the deterministic transcript CPU benchmark."""
import argparse
import pathlib
import plistlib
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="iPhone 17 Pro Max simulator UDID")
    parser.add_argument("--label", required=True, help="Unique result name")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--build-root", type=pathlib.Path, default=ROOT, help="Optional isolated source snapshot")
    args = parser.parse_args()
    output = ROOT / ".lab-output" / "transcript-cpu" / args.label
    output.mkdir(parents=True, exist_ok=False)
    build_root = args.build_root.resolve()
    derived = build_root / ".lab-build"
    destination = f"platform=iOS Simulator,id={args.device}"
    if not args.skip_build:
        ensure = build_root / "scripts" / "ensure-project.sh"
        if ensure.is_file():
            subprocess.run([str(ensure)], cwd=build_root, stdout=subprocess.DEVNULL, check=True)
        with (output / "build.log").open("w") as log:
            subprocess.run([
                "xcodebuild", "build-for-testing", "-project", "OpenCode.xcodeproj",
                "-scheme", "OpenCode", "-configuration", "Release",
                "-destination", destination, "-derivedDataPath", str(derived),
                "CODE_SIGNING_ALLOWED=NO", "ENABLE_TESTABILITY=YES", "ONLY_ACTIVE_ARCH=YES",
            ], cwd=build_root, stdout=log, stderr=subprocess.STDOUT, check=True)
    products = derived / "Build/Products"
    plans = list(products.glob("OpenCode_*.xctestrun"))
    source = max(plans, key=lambda path: path.stat().st_mtime)
    plan = plistlib.loads(source.read_bytes())
    target = plan["OpenCodeTests"]
    if "Release-iphonesimulator" not in target["TestHostPath"]:
        raise RuntimeError("Expected an optimized Release test bundle")
    target.setdefault("EnvironmentVariables", {})["TRANSCRIPT_CPU_BENCH"] = "1"
    selected = products / f"transcript-cpu-{args.label}.xctestrun"
    selected.write_bytes(plistlib.dumps(plan))
    with (output / "test.log").open("w") as log:
        subprocess.run([
            "xcodebuild", "test-without-building", "-xctestrun", str(selected),
            "-destination", destination, "-parallel-testing-enabled", "NO",
            "-only-testing:OpenCodeTests/TranscriptCPUBenchmarkTests",
            "-resultBundlePath", str(output / "tests.xcresult"),
        ], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
    metrics = [line for line in (output / "test.log").read_text().splitlines() if line.startswith("METRIC ")]
    if len(metrics) < 18:
        raise RuntimeError(f"Expected at least eighteen benchmark metrics; inspect {output / 'test.log'}")
    for line in metrics:
        print(line)
    print(f"Evidence: {output.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
