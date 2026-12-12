#!/bin/zsh
# Runs unit tests N times each while every core spins, to prove a timing test
# deterministic (or catch it flaking) before it blocks the train.
#   mac-sim-lease -- scripts/stress-test.sh 20 'OnePickerTests/someTest()' ['Suite/other()' …]
#   mac-sim-lease -- scripts/stress-test.sh 3 all   # the whole unit suite, so neighbours vary
# STRESS_LOAD=0 runs without the CPU burners; STRESS_GREP overrides the filter.
# MAC_SIM_RUNTIME=26.5 routes to a worker with the iOS 26.5 simulator, where
# SwiftUI invalidation differs from 27 (OnePicker's per-frame panel redraw).
set -u
: "${SIM_UDID:?run inside mac-sim-lease or hivemind run}"
: "${SIM_DD:?run inside mac-sim-lease or hivemind run}"
iterations=${1:?iterations}; shift
(( $# )) || { print -u2 "stress-test: name at least one test"; exit 64; }
cd "${0:A:h}/.."
scripts/ensure-project.sh >/dev/null || exit $?
only=()
pattern='passed|failed|recorded an issue|\*\* TEST'
if [[ $1 == all ]]; then only=(-skip-testing:OpenCodeUITests); pattern='✘|Test run with|\*\* TEST'
else for t in "$@"; do only+=(-only-testing:OpenCodeTests/$t); done; fi
xcb=(-project OpenCode.xcodeproj -scheme OpenCode -testPlan Unit -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD")
xcodebuild build-for-testing "${xcb[@]}" -quiet || exit $?

burners=()
trap 'kill ${burners[@]} 2>/dev/null' EXIT
if [[ ${STRESS_LOAD:-1} != 0 ]]; then
  repeat $(sysctl -n hw.ncpu) { yes >/dev/null & burners+=($!) }
  print "stress-test: ${#burners} CPU burners"
fi
out=${LEASE_OUT:-$PWD/.lab-output/stress}
mkdir -p "$out"
repeats=()
(( iterations > 1 )) && repeats=(-test-iterations "$iterations")
xcodebuild test-without-building "${xcb[@]}" "${only[@]}" -parallel-testing-enabled NO \
  "${repeats[@]}" -resultBundlePath "$out/stress-$$.xcresult" 2>&1 \
  | grep --line-buffered -E "${STRESS_GREP:-$pattern}"
rc=${pipestatus[1]}
print "stress-test: exit $rc"
exit $rc
