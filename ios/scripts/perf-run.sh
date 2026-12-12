#!/bin/zsh
# The performance baseline (docs/performance.md): one optimized build, the
# gauntlet fixtures, PerformanceLabTests and PerformanceBaselineTests (and with
# --smooth, PerformanceSmoothnessTests), then one JSON of medians and p90s
# appended to the history and compared with the last run and the 7-run baseline.
#
#   scripts/perf-run.sh                    # sends itself to a worker (hivemind run), then records
#   scripts/perf-run.sh --iterations 3     # fewer repeats per scenario (default 5)
#   scripts/perf-run.sh --smooth           # also hitches, stalls and motion findings (about 20 min more)
#   scripts/perf-run.sh --smooth-iterations 5   # launches per smoothness scenario and pass (default 3)
#   scripts/perf-run.sh --only baseline    # or: lab, smooth, fault (fault phases only), parse
#   scripts/perf-run.sh --parse            # also the streaming Markdown parse cost (MarkdownStreamCostTests, a Debug unit-test build)
#   scripts/perf-run.sh --only smooth --smooth-test testReconnectMidHistory --no-record   # one scenario (or a,b,c), while iterating
#   scripts/perf-run.sh --no-record        # don't append to the history
#   scripts/perf-run.sh --worker ios-devbox  # another worker (default mini, or $PERF_WORKER); never pro
#   scripts/perf-run.sh --only cache       # targeted Debug launch/cache/scope guards (no baseline history)
#   scripts/perf-run.sh compare [RUN.json] # the table again, for the last (or a given) run
#
# Inside a lease (SIM_UDID and SIM_DD set) it runs right there. History:
# $PERF_HISTORY, default ~/code/home/loops/opencode-ios-perf/history.jsonl.
set -uo pipefail
self=${0:A}
cd "${self:h:h}"
zmodload zsh/datetime

hist_file=${PERF_HISTORY:-$HOME/code/home/loops/opencode-ios-perf/history.jsonl}
iterations=5 worker_pin=${PERF_WORKER:-mini} only="" record=1 run_id="" inner=0 sha="" branch="" smooth=0 smooth_iterations=3 smooth_test="" parse=0
usage() { sed -n '2,20p' "$self" | sed 's/^# \{0,1\}//'; exit 64; }
if [[ ${1:-} == compare ]]; then
  shift
  exec python3 scripts/perf-report.py compare --history "$hist_file" ${1:+--run "$1"}
fi
while (( $# )); do
  case $1 in
    --iterations) iterations=$2; shift ;;
    --only) only=$2; shift ;;
    --smooth) smooth=1 ;;
    --parse) parse=1 ;;
    --smooth-iterations) smooth_iterations=$2; shift ;;
    --smooth-test) smooth_test=$2; shift ;;
    --no-record) record=0 ;;
    --worker) worker_pin=$2; shift ;;
    --inner) inner=1 ;;
    --run-id) run_id=$2; shift ;;
    --sha) sha=$2; shift ;;
    --branch) branch=$2; shift ;;
    -h|--help) usage ;;
    *) print -u2 "perf-run: unknown argument $1"; usage ;;
  esac
  shift
done
[[ -z $only || $only == baseline || $only == lab || $only == smooth || $only == fault || $only == cache || $only == parse ]] || usage
if [[ $only == cache ]]; then
  if [[ -z ${SIM_UDID:-} ]]; then
    [[ $worker_pin == mini || $worker_pin == ios-devbox ]] || { print -u2 "perf-run: cache measurements require mini or ios-devbox"; exit 64; }
    exec hivemind run --worker $worker_pin --wait 1800 --fetch .lab-output/perf-cache -- scripts/perf-cache-tests.sh
  fi
  exec scripts/perf-cache-tests.sh
fi
[[ $only == smooth ]] && smooth=1
[[ $only == parse ]] && parse=1
[[ -n $run_id ]] || run_id=$(date -u +%Y%m%dT%H%M%SZ)-$(git rev-parse --short=8 HEAD)
out_rel=.lab-output/perf/$run_id
out=$PWD/$out_rel

record_run() {
  [[ -f $out/run.json ]] || { print -u2 "perf-run: no $out_rel/run.json"; return 1; }
  if (( record )); then
    python3 scripts/perf-report.py record "$out/run.json" --history "$hist_file"
  else
    python3 scripts/perf-report.py compare --history "$hist_file" --run "$out/run.json"
  fi
}

if [[ -z ${SIM_UDID:-} && $inner == 0 ]]; then
  # Always pinned (default the mini): one worker keeps the tracked series in
  # one partition, and an unpinned job can land on Kit's Pro, which hivemind
  # doesn't rule out.
  [[ $worker_pin == pro ]] && { print -u2 "perf-run: never the Pro"; exit 64; }
  # The worker's copy may have no git metadata.
  args=(--inner --run-id $run_id --iterations $iterations
    --sha "$(git rev-parse HEAD)" --branch "${branch:-$(git rev-parse --abbrev-ref HEAD)}")
  [[ -n $only ]] && args+=(--only $only)
  (( smooth )) && args+=(--smooth --smooth-iterations $smooth_iterations)
  (( parse )) && args+=(--parse)
  [[ -n $smooth_test ]] && args+=(--smooth-test $smooth_test)
  MAC_REMOTE_SHARD_UITESTS=0 hivemind run --transparent --worker $worker_pin --wait 7200 \
    --fetch $out_rel -- scripts/perf-run.sh $args
  rc=$?
  record_run || exit $(( rc ? rc : 1 ))
  exit $rc
fi

: "${SIM_UDID:?run inside mac-sim-lease or hivemind run}"
: "${SIM_DD:?run inside mac-sim-lease or hivemind run}"
scripts/ensure-project.sh >/dev/null || exit $?
mkdir -p "$out"
export MAC_REMOTE_SHARD_UITESTS=0
started=$SECONDS
# The worker's 1-minute load average before and after: other jobs on a busy
# worker slow the app too, so the dashboard shows it beside the numbers.
load_avg() { sysctl -n vm.loadavg | awk '{print $2}'; }
load_start=$(load_avg)
# Release, as shipped, plus PERF in the app target alone for the few lab hooks
# the suites drive (perf/Perf.xcconfig). Its own DerivedData keeps the usual Debug build warm.
dd=${SIM_DD%/}-perf.noindex
xcb=(-project OpenCode.xcodeproj -scheme OpenCodeApprovals -configuration Release -xcconfig perf/Perf.xcconfig
  -destination "id=$SIM_UDID" -derivedDataPath "$dd")

build_s=0
# The parse suite alone needs no optimized app.
if [[ $only != parse ]]; then
  print "perf-run: building (Release + PERF) for $SIM_UDID"
  t=$SECONDS
  xcodebuild build-for-testing "${xcb[@]}" CODE_SIGNING_ALLOWED=NO -quiet > "$out/build.log" 2>&1 \
    || { tail -40 "$out/build.log"; print -u2 "perf-run: build failed"; exit 65; }
  build_s=$(( SECONDS - t ))
  app_binary=$dd/Build/Products/Release-iphonesimulator/OpenCode.app/OpenCode
  grep -q OPENCODE_LAB_MARKS_URL "$app_binary" \
    || { print -u2 "perf-run: the app was built without its PERF lab hooks (perf/Perf.xcconfig)"; exit 65; }
  # A DEBUG-only lab argument in the binary means DEBUG's per-frame hooks are in.
  ! grep -q -- -lab-scroll-trace "$app_binary" \
    || { print -u2 "perf-run: the app was built with DEBUG; perf builds use PERF alone"; exit 65; }
fi

free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
wait_http() { for _ in {1..100}; do [[ $(curl -s -o /dev/null -m 1 -w '%{http_code}' "$1" 2>/dev/null) != 000 ]] && return 0; sleep 0.1; done; print -u2 "perf-run: fixture $1 didn't start"; return 1; }
fixtures=()
trap 'kill ${fixtures[@]} 2>/dev/null' EXIT
heartbeat() { local since=$EPOCHSECONDS; while sleep 240; do print "perf-run: still running $1 ($(( EPOCHSECONDS - since )) s)"; done }

# One fixture per suite: PerformanceLabTests clears the evidence it keeps.
run_suite() {  # name, test ids (comma-separated), extra env assignments...
  local name=$1 test_id=$2; shift 2
  local only_testing=(${${(s:,:)test_id}/#/-only-testing:OpenCodeUITests/})
  local port=$(free_port)
  python3 scripts/gauntlet-fixture.py --port $port serve > "$out/$name-fixture.log" 2>&1 & fixtures+=($!)
  wait_http http://127.0.0.1:$port/api/info || return 70
  print "perf-run: $name ($test_id) on fixture port $port"
  heartbeat $name & local beat=$!
  env TEST_RUNNER_PERF_PORT=$port TEST_RUNNER_GAUNTLET_PORT=$port "$@" \
    xcodebuild test-without-building "${xcb[@]}" -parallel-testing-enabled NO \
      -resultBundlePath "$out/$name.xcresult" $only_testing > "$out/$name.log" 2>&1
  local rc=$?
  pkill -P $beat 2>/dev/null; kill $beat 2>/dev/null
  curl -sf -m 120 http://127.0.0.1:$port/lab/perf > "$out/$name-perf.json"
  grep -E "Test Case .*(passed|failed|skipped)|error:" "$out/$name.log" | tail -20
  return $rc
}

typeset -A suite_rc
if [[ -z $only || $only == lab ]]; then
  t=$SECONDS
  run_suite lab PerformanceLabTests TEST_RUNNER_NATIVE_PERF=1 TEST_RUNNER_SWITCH_PERF=1; suite_rc[lab]=$?
  lab_s=$(( SECONDS - t ))
fi
if [[ -z $only || $only == baseline || $only == fault ]]; then
  t=$SECONDS
  baseline_test=PerformanceBaselineTests
  [[ $only == fault ]] && baseline_test+=/testFaultPhases
  run_suite baseline $baseline_test TEST_RUNNER_PERF_BASELINE=1 TEST_RUNNER_PERF_ITERATIONS=$iterations; suite_rc[baseline]=$?
  baseline_s=$(( SECONDS - t ))
fi
if (( smooth )); then
  t=$SECONDS
  smooth_ids=PerformanceSmoothnessTests
  [[ -n $smooth_test ]] && smooth_ids=${${(j:,:)${(s:,:)smooth_test}/#/PerformanceSmoothnessTests/}}
  run_suite smooth $smooth_ids TEST_RUNNER_PERF_SMOOTH=1 TEST_RUNNER_PERF_SMOOTH_ITERATIONS=$smooth_iterations; suite_rc[smooth]=$?
  smooth_s=$(( SECONDS - t ))
fi

if (( parse )); then
  # Deterministic bytes parsed per streamed delta (docs/transcript.md,
  # "Streaming Markdown"), so a Debug build in the lease's usual DerivedData.
  t=$SECONDS
  print "perf-run: parse (MarkdownStreamCostTests)"
  env TEST_RUNNER_MARKDOWN_STREAM_COST=1 xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode -testPlan Unit \
    -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD" -parallel-testing-enabled NO \
    -only-testing:OpenCodeTests/MarkdownStreamCostTests -resultBundlePath "$out/parse.xcresult" > "$out/parse.log" 2>&1
  suite_rc[parse]=$?
  grep -E "^METRIC|error:|\*\* TEST" "$out/parse.log" | tail -8
  parse_s=$(( SECONDS - t ))
fi

device=$(xcrun simctl list devices -j | python3 -c '
import json, sys
udid = sys.argv[1]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for d in devices:
        if d["udid"] == udid:
            print(json.dumps({"name": d["name"], "model": d.get("deviceTypeIdentifier", "").rsplit(".", 1)[-1],
                              "runtime": runtime.rsplit(".", 1)[-1]}))
' "$SIM_UDID")
worker=$(python3 -c 'import json, sys; print(json.dumps({"model": sys.argv[1], "cpu": sys.argv[2], "memoryGB": int(sys.argv[3]) >> 30}))' \
  "$(sysctl -n hw.model)" "$(sysctl -n machdep.cpu.brand_string)" "$(sysctl -n hw.memsize)")
python3 scripts/perf-report.py summarize --dir "$out" --run-id "$run_id" --worker "$worker" \
  --sha "${sha:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}" \
  --branch "${branch:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)}" \
  --device "${device:-{\}}" --host "$(hostname -s)" --iterations $iterations \
  --timing "{\"build_s\": $build_s, \"lab_s\": ${lab_s:-0}, \"baseline_s\": ${baseline_s:-0}, \"smooth_s\": ${smooth_s:-0}, \"parse_s\": ${parse_s:-0}, \"total_s\": $(( SECONDS - started ))}" \
  --load "{\"start\": $load_start, \"end\": $(load_avg), \"cpus\": $(sysctl -n hw.ncpu)}" \
  --suites "{$(for k v in ${(kv)suite_rc}; do print -n "\"$k\": $v,"; done | sed 's/,$//')}" || exit 1

rc_all=0
for k v in ${(kv)suite_rc}; do (( v )) && rc_all=$v; done
if (( inner )); then
  print "perf-run: wrote $out_rel/run.json (exit $rc_all)"
else
  record_run || rc_all=1
fi
exit $rc_all
