#!/bin/zsh
# The transcript motion audit (OpenCodeUITests/MotionAuditTests) against its
# own session lab. Run it inside a simulator lease, which sets SIM_UDID and
# SIM_DD:
#
#   mac-sim-lease -- scripts/motion-audit.sh [--report-only] [--appearances dark] [--only testA,testB,testReturnToALongReply*]
#
# Every test is passed as its own -only-testing flag, so a mac-remote worker
# (hivemind run --worker mini|studio …, or a lease offloaded from the Pro)
# shards the suite across up to four simulators, each with its own lab.
# A name ending in * selects every test it prefixes. It runs the Motion test
# plan (TestPlans/README.md): opt-in, never part of Smoke, an area or Full.
#
# Reports land in .lab-output/motion-audit/ (one per scenario and appearance,
# plus summary.jsonl) and are printed at the end.
set -uo pipefail
cd "$(dirname "$0")/.."
scripts/ensure-project.sh >/dev/null || exit $?

report_only=0
appearances="light,dark"
only=""
replay=""
while (( $# )); do
  case $1 in
    --report-only) report_only=1 ;;
    --appearances) appearances=$2; shift ;;
    --only) only=$2; shift ;;
    --replay) replay=$2; shift ;;
    *) print -u2 "unknown argument $1"; exit 64 ;;
  esac
  shift
done

: "${SIM_UDID:?run inside mac-sim-lease}"
: "${SIM_DD:?run inside mac-sim-lease}"
mkdir -p .lab-output/motion-audit
[[ -z $only ]] && rm -f .lab-output/motion-audit/*.txt .lab-output/motion-audit/*.json .lab-output/motion-audit/summary.jsonl
# A free port, so two audits on one Mac don't share a lab.
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 scripts/session-lab.py --port $port serve > .lab-output/motion-audit/lab.log 2>&1 &
lab=$!
trap 'kill $lab 2>/dev/null' EXIT
for _ in {1..50}; do curl -fs "http://127.0.0.1:$port/lab/state" > /dev/null && break; sleep 0.2; done

xcodebuild build-for-testing -project OpenCode.xcodeproj -scheme OpenCodeApprovals -testPlan Motion \
  -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD" CODE_SIGNING_ALLOWED=NO -quiet || exit $?

all=(${(f)"$(sed -nE 's/^  func (test[A-Za-z0-9_]+)\(\).*/\1/p' OpenCodeUITests/MotionAuditTests.swift)"})
selected=()
if [[ -n $only ]]; then
  for name in ${(s:,:)only}; do
    if [[ $name == *\* ]]; then
      selected+=(${(M)all:#${name%\*}*})
    else
      selected+=($name)
    fi
  done
else
  selected=($all)
fi
(( ${#selected} )) || { print -u2 "no MotionAuditTests match $only"; exit 64; }
targets=()
for name in $selected; do targets+=(-only-testing:OpenCodeUITests/MotionAuditTests/$name); done
print "motion-audit: ${#selected} tests"
# An --only run keeps the other scenarios' reports; only this run's are printed.
started=.lab-output/motion-audit/.started
touch $started

TEST_RUNNER_SESSION_LAB_PORT=$port \
TEST_RUNNER_MOTION_AUDIT_APPEARANCES=$appearances \
TEST_RUNNER_MOTION_AUDIT_BASELINE=$report_only \
TEST_RUNNER_MOTION_AUDIT_REPLAY=$replay \
TEST_RUNNER_MOTION_AUDIT_OUT_DIR="$PWD/.lab-output/motion-audit" \
xcodebuild test-without-building -project OpenCode.xcodeproj -scheme OpenCodeApprovals -testPlan Motion \
  -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD" -parallel-testing-enabled NO \
  $targets 2>&1 | grep -E "Test Case|error:|failed|passed|Executed|mac-remote: (shard|sharding)" | grep -v "^$"
result=${pipestatus[1]}

for report in .lab-output/motion-audit/*.txt(N); do
  [[ $report -nt $started ]] || continue
  print; cat $report
done
exit $result
