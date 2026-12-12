#!/bin/bash
set -euo pipefail
label=${1:?before or after}
mkdir -p .lab-output/tune-perf/"$label"
fifo="$PWD/.lab-output/tune-perf/ready-$$"
mkfifo "$fifo"
peer= tunnel= tunnel2= tunnel3=
cleanup() {
  curl -sf http://127.0.0.1:4883/done >/dev/null || true
  [[ -z $peer ]] || wait "$peer" || true
  [[ -z $tunnel ]] || kill "$tunnel" 2>/dev/null || true
  [[ -z $tunnel2 ]] || kill "$tunnel2" 2>/dev/null || true
  [[ -z $tunnel3 ]] || kill "$tunnel3" 2>/dev/null || true
  [[ -z $tunnel ]] || wait "$tunnel" 2>/dev/null || true
  [[ -z $tunnel2 ]] || wait "$tunnel2" 2>/dev/null || true
  [[ -z $tunnel3 ]] || wait "$tunnel3" 2>/dev/null || true
  rm -f "$fifo"
}
trap cleanup EXIT
ssh -o ExitOnForwardFailure=yes -N -R 127.0.0.1:4882:127.0.0.1:4881 mini & tunnel=$!
ssh -o ExitOnForwardFailure=yes -N -R 127.0.0.1:4882:127.0.0.1:4881 ios-devbox & tunnel2=$!
ssh -o ExitOnForwardFailure=yes -N -R 127.0.0.1:4882:127.0.0.1:4881 air & tunnel3=$!
BENCH_SERVER="${BENCH_SERVER:-./tune-server}" BENCH_READY_FIFO="$fifo" BENCH_PHONE_LOG=".lab-output/tune-perf/$label/phone.ndjson" ~/bin/mac-sim-lease -- bun scripts/bench-tune-peer.ts > ".lab-output/tune-perf/$label/peer.log" 2>&1 & peer=$!
read -r ready < "$fifo"
[[ "$ready" == ready ]] || { cat ".lab-output/tune-perf/$label/peer.log"; exit 1; }
~/bin/hivemind run --kind browser --fetch ".lab-output/tune-perf/$label" -- bash -c "
  mkdir -p .lab-output/browser
  bun add --cwd .lab-output/browser playwright
  bun .lab-output/browser/node_modules/playwright/cli.js install chromium
  if [[ \$(hostname) == kits-Mac-Studio* ]]; then export BENCH_URL=http://127.0.0.1:4881; else export BENCH_URL=http://127.0.0.1:4882; fi
  BENCH_VERIFY_ECHO=${BENCH_VERIFY_ECHO:-0} BENCH_OUT=.lab-output/tune-perf/$label bun scripts/bench-tune-browser.ts
"
