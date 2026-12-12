#!/bin/bash
set -euo pipefail
export PATH="/opt/homebrew/bin:$PATH"
: "${SIM_UDID:?Run inside HiveMind}"
: "${SIM_DD:?Run inside HiveMind}"
cd "$(dirname "$0")/../.."
out="${LEASE_OUT:-$PWD/.lab-output/scrawl-start-tests}"
mkdir -p "$out"
xcodegen generate --spec perf/scrawl-start/project.yml
xcodebuild -project perf/scrawl-start/ScrawlStart.xcodeproj -scheme ScrawlStart \
  -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD/scrawl-start-tests" \
  -parallel-testing-enabled NO -resultBundlePath "$out/StartupTests.xcresult" \
  CODE_SIGNING_ALLOWED=NO test > "$out/tests.log" 2>&1
swift test --package-path Vendor/ScrawlKit > "$out/package-tests.log" 2>&1
