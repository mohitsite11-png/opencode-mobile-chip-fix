#!/bin/zsh
# Run the non-visual cache/scope measurements inside a simulator lease.
set -euo pipefail
: "${SIM_UDID:?Run through hivemind on mini or ios-devbox}"
: "${SIM_DD:?Run through hivemind on mini or ios-devbox}"
mkdir -p .lab-output/perf-cache
tests=(-only-testing:OpenCodeTests/TranscriptCachePersistenceTests
  -only-testing:OpenCodeTests/DotScopeSimulationTests
  -only-testing:OpenCodeTests/DecodedImageCacheTests)
(( $# )) && tests=("$@")
scripts/ensure-project.sh >/dev/null || exit $?
set +e
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode \
  -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
  "${tests[@]}" > .lab-output/perf-cache/tests.log 2>&1
result=$?
set -e
grep -E 'PERF_|Test (Case|Suite)|error:|failed|passed' .lab-output/perf-cache/tests.log | tail -80
(( result == 0 )) || exit $result
# Swift Testing method selectors include (). A typo must not produce a green
# zero-test run (the smoke tier independently exercises these same guards).
grep -Eq 'Test run with [1-9][0-9]* tests' .lab-output/perf-cache/tests.log \
  || { print -u2 'perf-cache: no Swift tests executed'; exit 66; }
