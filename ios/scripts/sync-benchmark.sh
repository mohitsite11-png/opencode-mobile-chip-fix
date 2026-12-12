#!/bin/zsh
# Run inside a simulator lease: hivemind run --worker mini -- scripts/sync-benchmark.sh
set -euo pipefail
cd "${0:A:h:h}"
: "${SIM_UDID:?run inside hivemind or mac-sim-lease}"
: "${SIM_DD:?run inside hivemind or mac-sim-lease}"
out=${LEASE_OUT:-$PWD/.lab-output/sync}
mkdir -p "$out"
export TEST_RUNNER_SYNC_BENCH=1
tests=(-only-testing:OpenCodeTests/SyncReconciliationBenchmarkTests)
if [[ ${1:-} == --targeted ]]; then
  tests+=(-only-testing:OpenCodeTests/SyncReconciliationTests -only-testing:OpenCodeTests/SessionFeatureTests)
elif [[ ${1:-} == --guards ]]; then
  tests+=(-only-testing:OpenCodeTests/SyncReconciliationTests '-only-testing:OpenCodeTests/SessionFeatureTests/workingDescendantsRemainVisibleAfterParentSettles()')
elif [[ ${1:-} == --watchdog ]]; then
  tests=('-only-testing:OpenCodeTests/SyncReconciliationTests/contentBatchesKeepOneSleeperAndExactInactivityDeadline()')
elif [[ ${1:-} == --lifecycle ]]; then
  tests=('-only-testing:OpenCodeTests/NewSessionDraftTests/keepsIdentityMovesAdvanceVisitAndRunTask()')
fi
scripts/ensure-project.sh >/dev/null || exit $?
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode -testPlan Unit \
  -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD" -parallel-testing-enabled NO \
  -resultBundlePath "$out/sync-$(date +%s).xcresult" "${tests[@]}" \
  2>&1 | tee "$out/sync.log" | grep --line-buffered -E 'METRIC |error:|failed|passed|Test run with|\*\* TEST'
grep -qE 'Test run with [1-9][0-9]* tests? ' "$out/sync.log" || {
  print -u2 'sync-benchmark: no Swift Testing tests ran; check the selector'
  exit 1
}
