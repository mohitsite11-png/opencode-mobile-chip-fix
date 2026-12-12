#!/bin/bash
set -euo pipefail
export PATH="/opt/homebrew/bin:$PATH"
: "${SIM_UDID:?Run inside HiveMind}"
: "${SIM_DD:?Run inside HiveMind}"
cd "$(dirname "$0")/../.."
out="${LEASE_OUT:-$PWD/.lab-output/scrawl-start}"
mkdir -p "$out"
xcodegen generate --spec perf/scrawl-start/project.yml
xcodebuild -project perf/scrawl-start/ScrawlStart.xcodeproj -scheme ScrawlStart \
  -configuration Release -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD/scrawl-start" \
  CODE_SIGNING_ALLOWED=NO build > "$out/build.log" 2>&1
xcrun simctl install "$SIM_UDID" "$SIM_DD/scrawl-start/Build/Products/Release-iphonesimulator/ScrawlStart.app"
xcrun simctl privacy "$SIM_UDID" grant microphone dev.kitlangton.ScrawlStart
python3 perf/scrawl-start/run.py "$SIM_UDID" "$out"
