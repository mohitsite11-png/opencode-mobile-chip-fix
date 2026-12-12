#!/bin/zsh
# Stills of each composer Bottom Spacing option (p551): builds the app and runs
# ComposerBottomSpacingStillsTests against its own session lab. Inside a
# simulator lease or a worker, which sets SIM_UDID and SIM_DD:
#
#   hivemind run --kind xcode --fetch -- scripts/composer-spacing-stills.sh
#
# Stills and measurements.tsv land in $LEASE_OUT/composer-spacing when set,
# else .lab-output/composer-spacing/; the result bundle beside them.
set -uo pipefail
cd "${0:A:h:h}"
scripts/ensure-project.sh >/dev/null || exit $?
: "${SIM_UDID:?run inside mac-sim-lease or hivemind run}"
: "${SIM_DD:?run inside mac-sim-lease or hivemind run}"
out=${LEASE_OUT:-$PWD/.lab-output}/composer-spacing
mkdir -p "$out"

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 scripts/session-lab.py --port $port serve > "$out/session-lab.log" 2>&1 &
lab=$!
trap 'kill $lab 2>/dev/null' EXIT
for _ in {1..80}; do
  [[ $(curl -s -o /dev/null -m 1 -w '%{http_code}' http://127.0.0.1:$port/lab/state) == 200 ]] && break
  sleep 0.1
done
export TEST_RUNNER_SESSION_LAB_PORT=$port TEST_RUNNER_COMPOSER_SPACING_OUT=$out TEST_RUNNER_COMPOSER_SPACING_STILLS=1

xcb=(-project OpenCode.xcodeproj -scheme OpenCodeApprovals -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD")
xcrun simctl ui "$SIM_UDID" appearance dark
xcrun simctl status_bar "$SIM_UDID" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3
xcodebuild build-for-testing "${xcb[@]}" -quiet || exit 65
bundle="$out/composer-spacing-$$.xcresult"
xcodebuild test-without-building "${xcb[@]}" -parallel-testing-enabled NO -resultBundlePath "$bundle" \
  -only-testing:OpenCodeUITests/ComposerBottomSpacingStillsTests/testEachBottomSpacingOption 2>&1 \
  | grep --line-buffered -E "COMPOSER-SPACING|^[0-9]-|^option|Test Case .*(passed|failed|skipped)|error:|Executed|\*\* TEST"
rc=${pipestatus[1]}
xcrun simctl status_bar "$SIM_UDID" clear
print "composer-spacing-stills: exit $rc (stills in $out)"
exit $rc
