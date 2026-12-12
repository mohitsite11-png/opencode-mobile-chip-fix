#!/bin/zsh
# The optical-inset release gate (OC-477): builds the app and runs
# OpticalInsetLabTests against its own session lab. For each glyph (the
# composer's + and trailing Send, the background-work capsule's glyph and count, the
# queued pill, the drawer's New Session, the call's Call failed pill) in dark, light and Accessibility M it
# blurs the ink (σ = 20% of its height) and fails when the blurred mass's
# centroid sits more than 0.5 pt from its capsule end's centre (a circle's
# centre), or when ink comes more than 2 pt nearer the curve than the glyph
# sits to the top edge. Inside a simulator lease or a worker, which sets
# SIM_UDID and SIM_DD:
#
#   hivemind run --transparent --worker mini -- scripts/inset-audit.sh
#   mac-sim-lease -- scripts/inset-audit.sh [TestMethod ...]
#   mac-sim-lease -- scripts/inset-audit.sh testSurveyAppGlyphInsets   # the whole app, not asserted
#
# Exits non-zero on any finding; each is printed as an `OPTICAL FAIL` line.
# Annotated crops (centroid dot, end-cap crosshair, the ink nearest the
# curve) and insets.tsv land in $LEASE_OUT/optical-insets when set, else
# .lab-output/optical-insets/; the result bundle beside them.
set -uo pipefail
cd "${0:A:h:h}"
scripts/ensure-project.sh >/dev/null || exit $?
: "${SIM_UDID:?run inside mac-sim-lease or hivemind run}"
: "${SIM_DD:?run inside mac-sim-lease or hivemind run}"
out=${LEASE_OUT:-$PWD/.lab-output}/optical-insets
mkdir -p "$out"

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 scripts/session-lab.py --port $port serve > "$out/session-lab.log" 2>&1 &
lab=$!
trap 'kill $lab 2>/dev/null' EXIT
for _ in {1..80}; do
  [[ $(curl -s -o /dev/null -m 1 -w '%{http_code}' http://127.0.0.1:$port/lab/state) == 200 ]] && break
  sleep 0.1
done
export TEST_RUNNER_SESSION_LAB_PORT=$port TEST_RUNNER_OPTICAL_INSETS_OUT=$out

only=()
if (( $# )); then
  for t in "$@"; do only+=(-only-testing:OpenCodeUITests/OpticalInsetLabTests/$t); done
else
  only=(
    -only-testing:OpenCodeUITests/OpticalInsetLabTests/testComposerAndCapsuleGlyphsSitEquallyInsetAtRest
    -only-testing:OpenCodeUITests/OpticalInsetLabTests/testPillGlyphsSitEquallyInsetAtRest
    -only-testing:OpenCodeUITests/OpticalInsetLabTests/testCallStatusPillGlyphSitsInItsEndCap
  )
fi
xcb=(-project OpenCode.xcodeproj -scheme OpenCodeApprovals -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD")
started=$SECONDS
xcodebuild build-for-testing "${xcb[@]}" -quiet || exit 65
bundle="$out/inset-audit-$$.xcresult"
xcodebuild test-without-building "${xcb[@]}" -parallel-testing-enabled NO -resultBundlePath "$bundle" $only 2>&1 \
  | grep --line-buffered -E "OPTICAL|Test Case .*(passed|failed|skipped)|error:|Executed|\*\* TEST"
rc=${pipestatus[1]}
print "inset-audit: finished in $(( SECONDS - started )) s, exit $rc (crops and insets.tsv in $out)"
exit $rc
