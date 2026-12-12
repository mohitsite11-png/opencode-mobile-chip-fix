#!/bin/zsh
# Watch and drive the real app from one page: /lab/panel streams the simulator's
# screen (clicks and drags reach the app) beside buttons that trigger live events.
#
#   scripts/timeline-playground.sh            # build, install, serve; Ctrl-C stops the lab
#   scripts/timeline-playground.sh --detach   # leave the lab running in the background
#   scripts/timeline-playground.sh --no-build # reuse the installed app
#   scripts/timeline-playground.sh --stop     # stop a detached lab
#   scripts/timeline-playground.sh --show-simulator  # also open the Simulator window
set -euo pipefail

ROOT=${0:A:h:h}
NAME="Timeline Playground"
BUNDLE=ai.opencode.mobilecode
OUTPUT=$ROOT/.lab-output
PIDFILE=$OUTPUT/timeline-playground.pid
build=1 detach=0 simulator=0
stop_lab() {
  [[ -f $PIDFILE ]] || return 0
  local pid=$(<$PIDFILE)
  ps -p "$pid" -o command= 2>/dev/null | grep -q session-lab.py && kill "$pid" && echo "Lab stopped"
  rm -f "$PIDFILE"
}
# Xcode 27 replaced Simulator.app with Device Hub, which opens a device by URL.
show_device() {
  if open -Ra Simulator 2>/dev/null; then
    open -a Simulator --args -CurrentDeviceUDID "$udid"
  else
    open "devices://device/open?deviceIdentifiers=$udid" || true
  fi
}
for arg in "$@"; do
  case $arg in
    --no-build) build=0 ;;
    --detach) detach=1 ;;
    --show-simulator) simulator=1 ;;
    --stop) stop_lab; exit 0 ;;
    *) echo "Usage: $0 [--no-build] [--detach] [--stop] [--show-simulator]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUTPUT"

# One lab at a time: a relaunch replaces the previous detached lab.
stop_lab

udid=$(xcrun simctl list devices -j | python3 -c '
import json, sys
devices = [d for runtime in json.load(sys.stdin)["devices"].values() for d in runtime if d["isAvailable"]]
print(next((d["udid"] for d in devices if d["name"] == sys.argv[1]), ""))' "$NAME")
if [[ -z $udid ]]; then
  udid=$(xcrun simctl create "$NAME" "iPhone 17 Pro Max")
fi
xcrun simctl bootstatus "$udid" -b >/dev/null
(( simulator )) && show_device
command -v serve-sim >/dev/null || [[ -x ~/.bun/bin/serve-sim ]] \
  || echo "The panel's live view needs serve-sim: bun add -g serve-sim"

if (( build )); then
  echo "Building… (log: .lab-output/timeline-playground-build.log)"
  "$ROOT/scripts/ensure-project.sh" >/dev/null
  xcodebuild build -project "$ROOT/OpenCode.xcodeproj" -scheme OpenCode -configuration Debug \
    -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$ROOT/.lab-build" \
    CODE_SIGNING_ALLOWED=NO >"$OUTPUT/timeline-playground-build.log" 2>&1 \
    || { tail -30 "$OUTPUT/timeline-playground-build.log"; exit 1; }
  xcrun simctl install "$udid" "$ROOT/.lab-build/Build/Products/Debug-iphonesimulator/OpenCode.app"
fi

port=$(python3 -c '
import socket
for port in range(5900, 5950):
    with socket.socket() as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("127.0.0.1", port))
        except OSError:
            continue
        print(port)
        break')
[[ -n $port ]] || { echo "No free port in 5900-5949" >&2; exit 1; }
url=http://127.0.0.1:$port

if (( detach )); then
  nohup python3 "$ROOT/scripts/session-lab.py" --port "$port" serve --device "$udid" --checkpoint playground \
    >"$OUTPUT/timeline-playground.log" 2>&1 </dev/null &!
else
  python3 "$ROOT/scripts/session-lab.py" --port "$port" serve --device "$udid" --checkpoint playground \
    >"$OUTPUT/timeline-playground.log" 2>&1 &
fi
lab=$!
echo $lab >"$PIDFILE"
for _ in {1..50}; do
  curl -sf "$url/lab/state" >/dev/null && break
  sleep 0.1
done
curl -sf "$url/lab/state" >/dev/null || { cat "$OUTPUT/timeline-playground.log"; exit 1; }

# The UI tests' launch: the DEBUG build saves the lab as its server. A cached
# home snapshot holding the lab session lets it reopen that session instead of
# a draft; the transcript disk cache would replay old rows.
snapshot='{"serverID":"replaced-by-app","snapshot":{"projects":[],"activeSessionIDs":[],"sessions":[{"id":"ses_approval_root","title":"Session rendering lab","projectID":"prj_approval","directory":"/fixture/approval-playground","updatedAt":0}]}}'
xcrun simctl terminate "$udid" "$BUNDLE" 2>/dev/null || true
SIMCTL_CHILD_OPENCODE_LAB_SERVER_URL=$url \
SIMCTL_CHILD_OPENCODE_PASSWORD= \
SIMCTL_CHILD_OPENCODE_LAB_CACHED_HOME_SNAPSHOT=$snapshot \
SIMCTL_CHILD_OPENCODE_LAB_LAST_SESSION_ID=ses_approval_root \
SIMCTL_CHILD_OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE=1 \
  xcrun simctl launch "$udid" "$BUNDLE" -AppleLanguages "(en)" -AppleLocale en_US >/dev/null
(( simulator )) && show_device
open "$url/lab/panel"

echo "Simulator: $NAME ($udid)"
echo "Open:      $url/lab/panel"
if (( detach )); then
  echo "Lab running in the background (pid $lab). Stop it with: scripts/timeline-playground.sh --stop"
  exit 0
fi
echo "Ctrl-C stops the lab; the simulator stays."
trap 'kill $lab 2>/dev/null; rm -f "$PIDFILE"; echo; echo "Lab stopped"; exit 0' INT TERM
wait $lab
