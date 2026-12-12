#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

appearance=light
sim="iPhone 17 Pro Max"
out=""
build=1
port=4121

while [[ $# -gt 0 ]]; do
  case "$1" in
    --appearance) appearance="$2"; shift 2 ;;
    --sim) sim="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --no-build) build=0; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ "$appearance" == light || "$appearance" == dark ]] || { echo "Appearance must be light or dark" >&2; exit 2; }
mkdir -p .lab-build .lab-output
[[ -n "$out" ]] || out="$ROOT/.lab-output/tour-$appearance.mp4"
mkdir -p "$(dirname "$out")"

# Starts a command in its own session, so it outlives this script and any tool
# timeout around it, appending output to a log. Prints the child's PID.
detach() {
  local log="$1"; shift
  python3 - "$log" "$@" <<'PY'
import subprocess, sys
log, *command = sys.argv[1:]
with open(log, "ab") as output:
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
print(child.pid)
PY
}

udid="$(python3 - "$sim" <<'PY'
import json, subprocess, sys
needle = sys.argv[1]
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "--json"]))
devices = [d for group in data["devices"].values() for d in group if d.get("isAvailable", True)]
match = next((d for d in devices if d["udid"] == needle), None) or next((d for d in devices if d["name"] == needle), None)
if not match:
    raise SystemExit(f"Simulator not found: {needle}")
print(match["udid"])
PY
)"

if ! curl -fsS "http://127.0.0.1:$port/lab/state" | python3 -c 'import json,sys; assert json.load(sys.stdin)["lab"] == "responsiveness-gauntlet-v1"' 2>/dev/null; then
  fixture_log="$ROOT/.lab-output/feature-tour-fixture.log"
  : > "$fixture_log"
  detach "$fixture_log" python3 scripts/gauntlet-fixture.py --port "$port" serve >/dev/null
  for _ in {1..50}; do
    curl -fsS "http://127.0.0.1:$port/lab/state" >/dev/null 2>&1 && break
    sleep 0.1
  done
  curl -fsS "http://127.0.0.1:$port/lab/state" >/dev/null
fi

xcrun simctl boot "$udid" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$udid" -b
scripts/ensure-project.sh >/dev/null
if ! xcrun simctl ui "$udid" appearance "$appearance"; then
  sleep 2
  xcrun simctl boot "$udid" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$udid" -b
  xcrun simctl ui "$udid" appearance "$appearance"
fi

common=(
  -project OpenCode.xcodeproj -scheme OpenCodeApprovals
  -destination "platform=iOS Simulator,id=$udid"
  -derivedDataPath .lab-build -parallel-testing-enabled NO
  CODE_SIGNING_ALLOWED=NO
)

run_xcodebuild_detached() {
  local label="$1"; shift
  local log="$ROOT/.lab-output/feature-tour-$label.log"
  local status="$ROOT/.lab-output/feature-tour-$label.status"
  local runner="$ROOT/.lab-output/feature-tour-$label-runner.sh"
  rm -f "$status"
  cat > "$runner" <<'RUNNER'
#!/usr/bin/env bash
set +e
xcodebuild "$@"
code=$?
printf '%s\n' "$code" > "$FEATURE_TOUR_STATUS"
exit "$code"
RUNNER
  chmod +x "$runner"
  : > "$log"
  local pid
  pid="$(detach "$log" env FEATURE_TOUR_STATUS="$status" "$runner" "$@")"
  # The runner records xcodebuild's exit status last; stop waiting if it dies first.
  while [[ ! -s "$status" ]] && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    tail -n 2 "$log" || true
  done
  [[ -s "$status" ]] || { tail -n 80 "$log"; echo "xcodebuild runner exited without a status" >&2; return 1; }
  local code
  code="$(cat "$status")"
  [[ "$code" == 0 ]] || { tail -n 80 "$log"; return "$code"; }
}

if [[ "$build" == 1 ]]; then
  run_xcodebuild_detached build build-for-testing "${common[@]}"
fi

plan="$(ls -t .lab-build/Build/Products/OpenCodeApprovals_*.xctestrun 2>/dev/null | head -1 || true)"
[[ -n "$plan" ]] || { echo "No xctestrun plan found; run without --no-build first" >&2; exit 1; }
stamp="$(date -u +%Y%m%dT%H%M%SZ)-$appearance"
tour_plan=".lab-build/Build/Products/feature-tour-$stamp.xctestrun"
python3 - "$plan" "$tour_plan" "$appearance" "$port" <<'PY'
import plistlib, sys
source, target, appearance, port = sys.argv[1:]
with open(source, "rb") as f:
    plan = plistlib.load(f)
env = plan["OpenCodeUITests"].setdefault("EnvironmentVariables", {})
env.update({"TOUR": "1", "TOUR_PORT": port, "TOUR_DARK": "1" if appearance == "dark" else "0"})
with open(target, "wb") as f:
    plistlib.dump(plan, f)
PY

xcrun simctl uninstall "$udid" ai.opencode.mobilecode >/dev/null 2>&1 || true
raw="$ROOT/.lab-output/feature-tour-$stamp-raw.mp4"
record_log="$ROOT/.lab-output/feature-tour-$stamp-recording.log"
rm -f "$raw"

start_recording() {
  : > "$record_log"
  xcrun simctl io "$udid" recordVideo --codec h264 --force "$raw" >"$record_log" 2>&1 &
  recorder_pid=$!
  for _ in {1..80}; do
    grep -q "Recording started" "$record_log" && return 0
    if ! kill -0 "$recorder_pid" 2>/dev/null; then return 1; fi
    sleep 0.1
  done
  return 1
}

if ! start_recording; then
  if grep -q "Host recording is already in progress" "$record_log"; then
    pkill -f recordVideo || true
    sleep 1
    start_recording
  else
    cat "$record_log" >&2
    exit 1
  fi
fi

record_start_ms="$(python3 -c 'import time; print(round(time.time()*1000))')"
result="$ROOT/.lab-output/feature-tour-$stamp.xcresult"
test_status=0
run_xcodebuild_detached test test-without-building \
  -xctestrun "$tour_plan" -destination "platform=iOS Simulator,id=$udid" \
  -parallel-testing-enabled NO \
  -collect-test-diagnostics never \
  -only-testing:OpenCodeUITests/TourTests/testFeatureTour \
  -resultBundlePath "$result" || test_status=$?
test_end_ms="$(python3 -c 'import time; print(round(time.time()*1000))')"

kill -INT "$recorder_pid" 2>/dev/null || true
wait "$recorder_pid" || true
rm -f "$tour_plan"

if [[ "$test_status" != 0 ]]; then
  echo "Feature tour test failed; raw recording: $raw" >&2
  exit "$test_status"
fi

app_launch_ms="$(curl -fsS "http://127.0.0.1:$port/lab/state" | python3 -c '
import json,sys
s=json.load(sys.stdin)
marks=s.get("marks", [])
launch=[m["t"] for m in marks if m.get("name")=="app_launch"]
print(launch[-1] if launch else 0)
')"
read -r trim_start trim_duration < <(python3 - "$record_start_ms" "$app_launch_ms" "$test_end_ms" <<'PY'
import sys
record, launch, end = map(int, sys.argv[1:])
start = max(0, ((launch or record) - record) / 1000 - 0.35)
duration = max(1, (end - (launch or record)) / 1000 - 0.40)
print(f"{start:.3f} {duration:.3f}")
PY
)
setpts="$(python3 - "$trim_duration" <<'PY'
import sys
duration = float(sys.argv[1])
print(f"{min(1.0, 59.0 / duration):.6f}")
PY
)"
ffmpeg -y -hide_banner -loglevel error -ss "$trim_start" -i "$raw" -t "$trim_duration" \
  -vf "setpts=$setpts*PTS" -an -c:v libx264 -pix_fmt yuv420p -movflags +faststart "$out"
rm -f "$raw"
echo "$out"
