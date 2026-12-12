#!/bin/zsh
# The tap-target release gate (OC-471): builds the app and runs
# TapTargetAuditTests (every control's centre and corners, and the in-app
# hit sweep) against its own session lab. Inside a simulator lease or a
# worker, which sets SIM_UDID and SIM_DD:
#
#   hivemind run --transparent --worker mini -- scripts/tap-audit.sh
#   mac-sim-lease -- scripts/tap-audit.sh [TestMethod ...]
#
# Exits non-zero on any finding; the failing controls are printed as
# `TAP-AUDIT` lines. The result bundle lands in $LEASE_OUT when set, else
# .lab-output/tap-audit/.
set -uo pipefail
cd "${0:A:h:h}"
scripts/ensure-project.sh >/dev/null || exit $?
: "${SIM_UDID:?run inside mac-sim-lease or hivemind run}"
: "${SIM_DD:?run inside mac-sim-lease or hivemind run}"
out=${LEASE_OUT:-$PWD/.lab-output/tap-audit}
mkdir -p "$out"

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 scripts/session-lab.py --port $port serve > "$out/session-lab.log" 2>&1 &
lab=$!
trap 'kill $lab 2>/dev/null' EXIT
for _ in {1..80}; do
  [[ $(curl -s -o /dev/null -m 1 -w '%{http_code}' http://127.0.0.1:$port/lab/state) == 200 ]] && break
  sleep 0.1
done
export TEST_RUNNER_SESSION_LAB_PORT=$port

only=()
if (( $# )); then
  for t in "$@"; do only+=(-only-testing:OpenCodeUITests/TapTargetAuditTests/$t); done
else
  only=(-only-testing:OpenCodeUITests/TapTargetAuditTests)
fi
xcb=(-project OpenCode.xcodeproj -scheme OpenCodeApprovals -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD")
started=$SECONDS
xcodebuild build-for-testing "${xcb[@]}" -quiet || exit 65
bundle="$out/tap-audit-$$.xcresult"
xcodebuild test-without-building "${xcb[@]}" -parallel-testing-enabled NO -resultBundlePath "$bundle" $only 2>&1 \
  | grep --line-buffered -E "TAP-AUDIT|Test Case .*(passed|failed|skipped)|error:|Executed|\*\* TEST"
rc=${pipestatus[1]}
print "tap-audit: finished in $(( SECONDS - started )) s, exit $rc (result bundle $bundle)"
exit $rc
