#!/bin/zsh
# Serves the performance dashboard (docs/performance.md, "The dashboard")
# tailnet-only: a static file server on 127.0.0.1:$PERF_DASHBOARD_PORT behind
# Tailscale Serve HTTPS on the same port. Idempotent: starts only what isn't
# running, so scripts/perf-nightly.sh calls it after every run.
#
#   scripts/perf-dashboard-serve.sh          # ensure it's up, print the URL
#   scripts/perf-dashboard-serve.sh --stop   # stop the server and the Serve route
set -uo pipefail
port=${PERF_DASHBOARD_PORT:-4369}
dir=${PERF_DASHBOARD_DIR:-$HOME/code/home/loops/opencode-ios-perf/dashboard}
tailscale=/Applications/Tailscale.app/Contents/MacOS/Tailscale
log=${dir:h}/dashboard-serve.log

if [[ ${1:-} == --stop ]]; then
  $tailscale serve --https=$port off 2>/dev/null
  pkill -f "http.server $port --bind 127.0.0.1" 2>/dev/null
  print "perf-dashboard: stopped"
  exit 0
fi

mkdir -p "$dir"
[[ -f $dir/index.html ]] || print '<!doctype html><title>OpenCode iOS performance</title><p>No runs yet.</p>' > "$dir/index.html"
if ! lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1; then
  nohup python3 -m http.server $port --bind 127.0.0.1 --directory "$dir" >> "$log" 2>&1 &!
  for _ in {1..50}; do lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 && break; sleep 0.1; done
fi
if ! $tailscale serve status 2>/dev/null | grep -q ":$port "; then
  $tailscale serve --bg --https=$port http://127.0.0.1:$port >/dev/null
fi
host=$($tailscale status --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
print "https://$host:$port/"
