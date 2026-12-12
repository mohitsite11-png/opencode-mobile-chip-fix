#!/bin/zsh
# Synchronized before/after video: one UI test, run unchanged on two builds.
#
#   scripts/lab-compare.sh [<before>] [<after>] [--test Class/method | --scenario showcase|shell-glyph]
#       [--tests <ref-or-worktree>] [--appearance dark|light] [--name NAME] [--out DIR]
#       [--pre S] [--tail S] [--slow N] [--caption TEXT] [--env KEY=VALUE]... [--no-sheet] [--stack-only]
#       [--single-lease [--stage-only]]
#   LAB_COMPARE_SIGN=1 (or --env LAB_COMPARE_SIGN=1) keeps simulator signing, for app extensions.
#
# <before> defaults to anomaly/main, <after> to this checkout as it stands.
# Each is a git ref (built in a detached worktree under the output folder,
# cached by commit) or a worktree path (built as it stands, uncommitted
# changes included), into its own DerivedData. The UI tests and the session
# lab come from --tests (default: this checkout), so both builds run the
# identical compiled test against the same fixture. Inside one simulator
# lease (~/bin/mac-sim-lease), for each side: the test runner is pointed at
# that side's app, the simulator records while the test runs, in the same
# appearance (dark by default) with a 9:41 status bar.
#
# By default on Kit's MacBook Pro, lab-compare offloads compilation, simulator
# recording, and ffmpeg encoding to `studio` (Mac Studio M5 Max) over SSH and
# copies all outputs and test logs back to <out>. Set LAB_COMPARE_LOCAL=1 to
# force running locally, or it falls back automatically when studio is offline.
#
# The test marks each action to align on (`markSyncPoint()` in
# OpenCodeUITests/LabCompare.swift): the injected marker
# (scripts/lab-sync-marker.m) flashes on the next touch the app receives, or
# at once. The recordings are cut into one segment per mark, from --pre
# seconds before the first (default 1) to the test's `markSyncEnd()` plus
# --tail (default 0.6); in each segment the faster side holds its last
# (resting) frame, so every action starts on the same frame on both sides:
#
#   <out>/<name>.mp4             Before | After, labelled (--caption adds a line below)
#   <out>/<name>-before.mp4      each side alone
#   <out>/<name>-after.mp4
#   <out>/<name>-slow<N>x.mp4    with --slow N
#   <out>/<name>-sync.png        frames around the first mark, both sides
#   <out>/<name>-sync.json       where each mark landed, and when each build responded
#   <out>/<name>-sheet.png       both sides every 2 s
#
# Without --test it runs LabCompareTests/testScenario with the lab's scripted
# --scenario (showcase, or shell-glyph with the Used N group open). <out> defaults to
# the lab-compare temp folder. --stack-only redoes the cut from the last recordings of <name>.
setopt err_exit pipe_fail extended_glob null_glob
zmodload zsh/datetime zsh/mathfunc
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/bin"

SELF=${0:A}
ROOT=${SELF:h:h}
BUNDLE=ai.opencode.mobilecode
FPS=60
TASK_BASE=
TASK_WT_NAME=
TASK_RUN_ID=
TASK_SLOT_NAME=
# Where lab-compare looks for the marker inside the rectangle
# lab-sync-marker.m flashes (x 0.26-0.33, y 0.016-0.032), and what it paints
# out, between the clock and the Dynamic Island, as fractions of the screen:
# x, y, width, height.
MARKER_PROBE=(0.28 0.020 0.03 0.008)
MARKER_COVER=(0.25 0.010 0.095 0.030)

usage() { sed -n '2,42p' $SELF | sed 's/^# \{0,1\}//'; exit 64 }

check_worker_host() {
  local host_s=$(/bin/hostname -s 2>/dev/null || true)
  if [[ -z $host_s || $host_s == kits-Mac-Studio || $host_s == Kits-Shiny-Computer ]]; then
    echo "lab-compare: refuses to run xcodebuild/simctl on ${host_s:-unknown}" >&2
    exit 78
  fi
}

verify_lease_provenance() {
  if [[ ${MAC_REMOTE:-} != 1 || -z ${SIM_UDID:-} || -z ${SIM_DD:-} || ! -d ${SIM_DD:-} || -z ${LEASE_OUT:-} || ! -d ${LEASE_OUT:-} || -z ${MAC_REMOTE_CAS:-} ]]; then
    echo "lab-compare: --single-lease requires MAC_REMOTE=1, SIM_UDID, SIM_DD, LEASE_OUT, and MAC_REMOTE_CAS inside mac-sim-lease" >&2
    exit 64
  fi
  local lease_out_real=${LEASE_OUT:A}
  local task_base=${lease_out_real%/out/*/*}
  local out_rest=${lease_out_real#$task_base/out/}
  local wt_name=${out_rest%%/*}
  local run_id=${out_rest#*/}
  if [[ -z $task_base || $task_base == $lease_out_real || -z $wt_name || -z $run_id || $run_id == */* ]]; then
    echo "lab-compare: --single-lease invalid LEASE_OUT path structure: $LEASE_OUT" >&2
    exit 64
  fi
  local base_real=${task_base:A}
  local cas_norm="${MAC_REMOTE_CAS:h:A}/${MAC_REMOTE_CAS:t}"
  if [[ $cas_norm != "$base_real/cas" ]]; then
    echo "lab-compare: --single-lease MAC_REMOTE_CAS ($MAC_REMOTE_CAS) does not match $base_real/cas" >&2
    exit 64
  fi
  typeset -A ancestor_pids=()
  local cur_pid=$$ step=0
  while [[ -n $cur_pid && $cur_pid == <-> ]] && (( cur_pid > 1 && step < 64 )); do
    ancestor_pids[$cur_pid]=1
    cur_pid=$(ps -o ppid= -p $cur_pid 2>/dev/null | tr -d '[:space:]' || true)
    (( step += 1 ))
  done
  local wt_lock="$base_real/locks/wt-$wt_name"
  local wt_pid=$(cat "$wt_lock/pid" 2>/dev/null | tr -d '[:space:]' || true)
  if [[ -z $wt_pid || -z ${ancestor_pids[$wt_pid]:-} ]] || ! kill -0 "$wt_pid" 2>/dev/null; then
    # Slot-workspace jobs hold no wt-<name> lock: mac-remote's slot lock is the grant, and
    # the slot-ws .owner check below ties it to this worktree.
    wt_pid=
    local sl= slp=
    for sl in "$base_real"/locks/slot*(N/); do
      slp=$(cat "$sl/pid" 2>/dev/null | tr -d '[:space:]' || true)
      if [[ -n $slp && -n ${ancestor_pids[$slp]:-} && ! -f $sl/lane ]] && kill -0 "$slp" 2>/dev/null; then
        wt_pid=$slp
        break
      fi
    done
  fi
  if [[ -z $wt_pid ]]; then
    echo "lab-compare: --single-lease worktree lock $wt_lock is not held by a live ancestor PID" >&2
    exit 64
  fi
  typeset -a matched_slots=()
  local d= sp=
  for d in "$base_real"/locks/slot*(N/); do
    sp=$(cat "$d/pid" 2>/dev/null | tr -d '[:space:]' || true)
    [[ $sp == $wt_pid ]] && matched_slots+=("$d")
  done
  if (( ${#matched_slots} != 1 )); then
    echo "lab-compare: --single-lease expected exactly 1 slot lock for ancestor PID $wt_pid, found ${#matched_slots}" >&2
    exit 64
  fi
  local slot_dir=${matched_slots[1]}
  local slot_name=${slot_dir:t}
  if [[ -f "$slot_dir/lane" ]]; then
    if [[ -L "$base_real/src/$wt_name" || ! -d "$base_real/src/$wt_name" || ${ROOT:A} != "$base_real/src/$wt_name" ]]; then
      echo "lab-compare: --single-lease devbox ROOT (${ROOT:A}) does not match $base_real/src/$wt_name" >&2
      exit 64
    fi
    local sim_dd_norm="${SIM_DD:h:A}/${SIM_DD:t}"
    if [[ -L "$base_real/dd/$wt_name" || -L $SIM_DD || $sim_dd_norm != "$base_real/dd/$wt_name" || ${SIM_DD:A} != "$base_real/dd/$wt_name" ]]; then
      echo "lab-compare: --single-lease devbox SIM_DD ($SIM_DD) does not match $base_real/dd/$wt_name" >&2
      exit 64
    fi
    local lane_n=$(cat "$slot_dir/lane" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ $lane_n != <-> ]] || (( lane_n < 7 || lane_n > 12 )) || [[ ${SIM_NAME:-} != "lane-$lane_n" ]]; then
      echo "lab-compare: --single-lease invalid devbox lane grant ($lane_n, SIM_NAME=${SIM_NAME:-})" >&2
      exit 64
    fi
    typeset -a matched_bslots=()
    local bf= bp=
    for bf in "$HOME"/lanes/.slots/*/pid(N); do
      bp=$(cat "$bf" 2>/dev/null | tr -d '[:space:]' || true)
      [[ $bp == $wt_pid ]] && matched_bslots+=("${bf:h}")
    done
    if (( ${#matched_bslots} != 1 )); then
      echo "lab-compare: --single-lease expected 1 devbox build slot for PID $wt_pid, found ${#matched_bslots}" >&2
      exit 64
    fi
    local wt_basename=${wt_name%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]}
    if [[ -z $wt_basename || $wt_basename == "$wt_name" ]]; then
      echo "lab-compare: --single-lease worktree name ($wt_name) is missing mac-remote path hash suffix" >&2
      exit 64
    fi
    local bslot_who_line=$(cat "${matched_bslots[1]}/who" 2>/dev/null || true)
    local expected_prefix="lane $lane_n ("
    if [[ $bslot_who_line != ${expected_prefix}*") since "* ]]; then
      echo "lab-compare: --single-lease build slot who ($bslot_who_line) does not match lane $lane_n" >&2
      exit 64
    fi
    local expected_who=${${bslot_who_line#$expected_prefix}%\) since *}
    if [[ $expected_who != kit@*":$wt_basename" ]]; then
      echo "lab-compare: --single-lease build slot holder ($expected_who) does not match kit@*:$wt_basename" >&2
      exit 64
    fi
    local lease_file="$HOME/lanes/$lane_n/lease"
    if [[ ! -f $lease_file ]]; then
      echo "lab-compare: --single-lease missing lane lease file $lease_file" >&2
      exit 64
    fi
    local l_who= l_exp=0 key= value=
    while IFS='=' read -r key value; do
      case $key in
        who) l_who=$value ;;
        expires) l_exp=$value ;;
      esac
    done < "$lease_file"
    if [[ $l_exp != <-> ]] || (( l_exp <= EPOCHSECONDS )) || [[ -z $l_who || $l_who != "$expected_who" ]]; then
      echo "lab-compare: --single-lease lane $lane_n lease invalid or holder mismatch (who=$l_who expected=$expected_who expires=$l_exp)" >&2
      exit 64
    fi
    local lane_u=$(lane udid "$lane_n" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -z $lane_u || $lane_u != $SIM_UDID ]]; then
      echo "lab-compare: --single-lease lane $lane_n UDID ($lane_u) does not match SIM_UDID ($SIM_UDID)" >&2
      exit 64
    fi
  else
    local slot_k= sim_file=
    if [[ $slot_name == slot ]]; then
      slot_k=1
      sim_file="$base_real/sim-udid"
    elif [[ $slot_name == slot-<-> ]]; then
      slot_k=${slot_name#slot-}
      sim_file="$base_real/sim-udid-$slot_k"
    else
      echo "lab-compare: --single-lease unrecognized slot directory $slot_name" >&2
      exit 64
    fi
    local ws_dir="$base_real/slot-ws/slot-$slot_k"
    local ws_owner=$(cat "$ws_dir/.owner" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ ! -d $ws_dir || -L $ws_dir || $ws_owner != "$wt_name" ]]; then
      echo "lab-compare: --single-lease slot workspace $ws_dir .owner ($ws_owner) does not match $wt_name" >&2
      exit 64
    fi
    local src_link="$base_real/src/$wt_name"
    local dd_link="$base_real/dd/$wt_name"
    if [[ ( ! -L $src_link && ! -d $src_link ) || ( -L $src_link && ${src_link:A} != "$ws_dir/src" ) || ${ROOT:A} != "$ws_dir/src" ]]; then
      echo "lab-compare: --single-lease ROOT (${ROOT:A}) and $src_link do not resolve to $ws_dir/src" >&2
      exit 64
    fi
    local sim_dd_norm="${SIM_DD:h:A}/${SIM_DD:t}"
    local dd_slot_k=$(cat "$ws_dir/dd/.slot_k" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ ! -L $dd_link || ${dd_link:A} != "$ws_dir/dd" || $sim_dd_norm != "$ws_dir/dd" || ${SIM_DD:A} != "$ws_dir/dd" || $dd_slot_k != "$slot_k" ]]; then
      echo "lab-compare: --single-lease SIM_DD ($SIM_DD) and $dd_link do not resolve to $ws_dir/dd (slot_k=$dd_slot_k)" >&2
      exit 64
    fi
    local slot_u=$(cat "$sim_file" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -z $slot_u || $slot_u != $SIM_UDID ]]; then
      echo "lab-compare: --single-lease slot $slot_name UDID ($slot_u) does not match SIM_UDID ($SIM_UDID)" >&2
      exit 64
    fi
  fi
  TASK_BASE=$base_real
  TASK_WT_NAME=$wt_name
  TASK_RUN_ID=$run_id
  TASK_SLOT_NAME=$slot_name
}

# Fail closed unless running inside an active mac-sim-lease / mac-remote simulator grant.
verify_active_lease() {
  check_worker_host
  verify_lease_provenance
}

verify_xcresult() {
  local rb_path=$1 expected_test=$2 raw_code=$3 out_json=$4
  /usr/bin/python3 - "$rb_path" "$expected_test" "$raw_code" "$out_json" <<'PY'
import json, os, subprocess, sys

rb_path, expected_test, raw_code_s, out_json = sys.argv[1:5]
raw_code = int(raw_code_s)
expected_norm = expected_test.removeprefix("OpenCodeUITests/").rstrip("()")
expected_full = f"OpenCodeUITests/{expected_norm}"

def run_xcresult(*args):
    try:
        r = subprocess.run(["xcrun", "xcresulttool", *args], capture_output=True, text=True, timeout=120)
        if r.returncode != 0 or not r.stdout.strip():
            return None
        return json.loads(r.stdout)
    except Exception:
        return None

report = {
    "ok": False,
    "xcodebuild_exit": raw_code,
    "expected_test": expected_full,
    "bundle": rb_path,
    "reason": None,
}

if not os.path.isdir(rb_path):
    report["reason"] = "missing_xcresult_bundle"
    json.dump(report, open(out_json, "w"), indent=2)
    sys.exit(1)

summary = run_xcresult("get", "test-results", "summary", "--path", rb_path, "--compact")
tests_doc = run_xcresult("get", "test-results", "tests", "--path", rb_path, "--compact")
if not isinstance(summary, dict) or not isinstance(tests_doc, dict):
    report["reason"] = "xcresulttool_parse_failed"
    json.dump(report, open(out_json, "w"), indent=2)
    sys.exit(1)

passed = int(summary.get("passedTests", 0) or 0)
failed = int(summary.get("failedTests", 0) or 0)
skipped = int(summary.get("skippedTests", 0) or 0)
sum_result = summary.get("result")

cases = []
def walk(node, path_parts):
    ntype = node.get("nodeType")
    name = (node.get("name") or "").rstrip("()")
    next_parts = path_parts
    if ntype in ("Unit test bundle", "UI test bundle", "Test Suite") and name:
        next_parts = path_parts + [name]
    if ntype == "Test Case":
        url = node.get("nodeIdentifierURL") or ""
        ident = (node.get("nodeIdentifier") or "").rstrip("()")
        if "://" in url:
            uparts = [p.rstrip("()") for p in url.split("://", 1)[-1].split("/") if p]
            cid = "/".join(uparts[-3:]) if len(uparts) >= 3 else "/".join(uparts)
        elif ident.count("/") >= 2:
            cid = ident
        elif ident.count("/") == 1 and next_parts:
            cid = f"{next_parts[0]}/{ident}"
        elif next_parts and name:
            cid = "/".join(next_parts + [name])
        else:
            cid = ident or name
        cases.append({"id": cid, "result": node.get("result"), "name": name})
        return
    for child in node.get("children") or []:
        walk(child, next_parts)

for root_node in tests_doc.get("testNodes") or []:
    walk(root_node, [])

matched_passed = [
    c for c in cases
    if c.get("result") == "Passed" and (
        c["id"] == expected_full or c["id"].endswith("/" + expected_norm)
    )
]
any_non_passed = [c for c in cases if c.get("result") != "Passed"]

report.update({
    "summary_result": sum_result,
    "passed_tests": passed,
    "failed_tests": failed,
    "skipped_tests": skipped,
    "cases": cases,
    "matched_passed": matched_passed,
})

if raw_code != 0:
    report["reason"] = f"xcodebuild_exit_{raw_code}"
elif sum_result != "Passed":
    report["reason"] = f"summary_result_{sum_result}"
elif failed != 0:
    report["reason"] = f"failed_tests_{failed}"
elif skipped != 0:
    report["reason"] = f"skipped_tests_{skipped}"
elif passed < 1:
    report["reason"] = "zero_passed_tests"
elif not matched_passed:
    report["reason"] = f"expected_case_not_passed:{expected_full}"
elif any_non_passed:
    report["reason"] = "non_passed_case_present"
else:
    report["ok"] = True

json.dump(report, open(out_json, "w"), indent=2)
sys.exit(0 if report["ok"] else 1)
PY
}

# Inside the lease: record the test on both already-built apps.
if [[ ${1:-} == --record ]]; then
  work=${2:?}
  [[ -f $work/params.zsh ]] || { echo "lab-compare: missing $work/params.zsh" >&2; exit 64 }
  source $work/params.zsh
  if (( ${single_lease:-0} )); then
    verify_active_lease
  else
    check_worker_host
  fi
  udid=${SIM_UDID:?}
  # Fallback build if invoked by an older parent process that didn't pre-build outside the lease.
  xct_cands=($OUT_CACHE/dd/$tests_key/Build/Products/OpenCodeApprovals_*.xctestrun(N))
  if (( ! ${#xct_cands} )); then
    if (( ${single_lease:-0} )); then
      echo "lab-compare: --single-lease missing pre-built test products in $OUT_CACHE/dd/$tests_key" >&2
      exit 1
    fi
    fb_build() {
      local dir=$1 key=$2 scheme=$3 action=build dd=$OUT_CACHE/dd/$2
      [[ $scheme == OpenCodeApprovals ]] && action=build-for-testing
      if [[ $key != path-* ]]; then
        [[ $action == build && -d $dd/Build/Products/Debug-iphonesimulator/OpenCode.app ]] && return
        local fb_xct=($dd/Build/Products/OpenCodeApprovals_*.xctestrun(N))
        [[ $action == build-for-testing ]] && (( ${#fb_xct} )) && return
      fi
      echo "lab-compare: $action $dir (log: $OUT_CACHE/build-$key.log)" >&2
      [[ -x $dir/scripts/ensure-project.sh ]] && (cd $dir && ./scripts/ensure-project.sh >/dev/null)
      xcodebuild $action -project $dir/OpenCode.xcodeproj -scheme $scheme -configuration Debug \
        -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
        -derivedDataPath $dd -clonedSourcePackagesDirPath $OUT_CACHE/spm \
        -skipMacroValidation -skipPackagePluginValidation ${=${${lab_signed:-0}:#1}:+CODE_SIGNING_ALLOWED=NO} >$OUT_CACHE/build-$key.log 2>&1 \
        || { tail -30 $OUT_CACHE/build-$key.log >&2; echo "lab-compare: build failed: $dir" >&2; exit 1 }
    }
    fb_build $tests_dir $tests_key OpenCodeApprovals
    [[ $before_key == $tests_key ]] || fb_build $before_dir $before_key OpenCode
    [[ $after_key == $tests_key ]] || fb_build $after_dir $after_key OpenCode
    xct_cands=($OUT_CACHE/dd/$tests_key/Build/Products/OpenCodeApprovals_*.xctestrun(N))
  fi
  xctestrun=${xct_cands[1]:?}
  if (( ! ${single_lease:-0} )) && [[ -x $HOME/bin/hivemind ]]; then
    $HOME/bin/hivemind quiet-sims >/dev/null 2>&1 || true
  fi

  appearance_was=$(xcrun simctl ui $udid appearance 2>/dev/null || print light)

  # However this ends (a failed step, ^C): stop recording, and leave the
  # simulator's appearance and status bar as they were.
  restore() {
    for rfile in $work/before.recorder.pid $work/after.recorder.pid; do
      if [[ -f $rfile ]]; then
        rpid=$(<$rfile)
        if [[ -n $rpid ]]; then
          kill -INT $rpid 2>/dev/null || true
          wait $rpid 2>/dev/null || true
        fi
        rm -f $rfile
      fi
    done
    xcrun simctl status_bar $udid clear >/dev/null 2>&1 || true
    xcrun simctl ui $udid appearance $appearance_was >/dev/null 2>&1 || true
    xcrun simctl terminate $udid $BUNDLE >/dev/null 2>&1 || true
  }
  trap restore EXIT
  trap 'exit 130' INT TERM
  xcrun simctl ui $udid appearance $appearance >/dev/null 2>&1 || true
  xcrun simctl status_bar $udid override --time 9:41 --dataNetwork wifi --wifiBars 3 --cellularBars 4 \
    --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true

  record_side() {
    local side=$1 sim_u=$2 side_port=$3
    if [[ $side == before && ${record_before:-1} == 0 && -s ${before_cache:-}.mov && -s ${before_cache:-}.xcresult.json ]]; then
      if /usr/bin/python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("ok") is True and d.get("expected_test") == "OpenCodeUITests/" + sys.argv[2] else 1)' "${before_cache}.xcresult.json" "$test" 2>/dev/null; then
        echo "lab-compare: reusing cached before recording (${before_cache:t}.mov)" >&2
        cp -f ${before_cache}.mov $work/before.mov
        cp -f ${before_cache}.xcresult.json $work/before.xcresult.json
        [[ -f ${before_cache}.lab-state.json ]] && cp -f ${before_cache}.lab-state.json $work/before.lab-state.json 2>/dev/null || true
        [[ -f ${before_cache}.test.log ]] && cp -f ${before_cache}.test.log $work/before-test.log 2>/dev/null || true
        print 0 > $work/before.exit
        return 0
      fi
    fi
    local key=${(P)${:-${side}_key}}
    local app=$OUT_CACHE/dd/$key/Build/Products/Debug-iphonesimulator/OpenCode.app
    # The tests' runner drives either app: only the target it installs changes.
    # Beside the original, whose paths are relative to its folder.
    local run=${xctestrun:h}/lab-compare-${work:t:r}-$$-$side.xctestrun
    python3 - $xctestrun $app $run <<'PY'
import plistlib, sys
source, app, out = sys.argv[1:]
with open(source, "rb") as f:
    plist = plistlib.load(f)
def retarget(target):
    if "UITargetAppPath" not in target:
        return
    target["UITargetAppPath"] = app
    target["DependentProductPaths"] = [app if p.endswith("/OpenCode.app") else p for p in target.get("DependentProductPaths", [])]
for config in plist.get("TestConfigurations", []):
    for target in config.get("TestTargets", []):
        retarget(target)
for target in plist.values():
    if isinstance(target, dict):
        retarget(target)
with open(out, "wb") as f:
    plistlib.dump(plist, f)
PY
    echo "lab-compare: recording $side on $sim_u ($test)" >&2
    xcrun simctl terminate $sim_u $BUNDLE >/dev/null 2>&1 || true
    pkill -INT -f "simctl.*$sim_u.*recordVideo" 2>/dev/null && sleep 0.3 || true
    rm -f $work/$side.mov $work/$side.xcresult.json
    local rb_path=$work/$side.xcresult
    [[ ${single_lease:-0} == 1 && -n ${LEASE_OUT:-} && -d ${LEASE_OUT:-} ]] && rb_path=$LEASE_OUT/$side.xcresult
    rm -rf "$rb_path" 2>/dev/null || true
    xcrun simctl io $sim_u recordVideo --codec=h264 --force $work/$side.mov 2>$work/$side-record.log &
    local rec_pid=$!
    print $rec_pid > $work/$side.recorder.pid
    for _ in {1..300}; do
      grep -q "Recording started" $work/$side-record.log 2>/dev/null && break
      grep -q "Host recording is already in progress" $work/$side-record.log 2>/dev/null && break
      sleep 0.01
    done
    if grep -q "Host recording is already in progress" $work/$side-record.log 2>/dev/null; then
      echo "lab-compare: clearing stuck host recorder on $sim_u" >&2
      kill -INT $rec_pid 2>/dev/null || true
      wait $rec_pid 2>/dev/null || true
      xcrun simctl shutdown $sim_u >/dev/null 2>&1 || true
      perl -e 'alarm 180; exec @ARGV' xcrun simctl bootstatus $sim_u -b >/dev/null 2>&1 || true
      xcrun simctl ui $sim_u appearance $appearance >/dev/null 2>&1 || true
      xcrun simctl status_bar $sim_u override --time 9:41 --dataNetwork wifi --wifiBars 3 --cellularBars 4 \
        --batteryState charged --batteryLevel 100 >/dev/null 2>&1 || true
      rm -f $work/$side.mov $work/$side-record.log
      xcrun simctl io $sim_u recordVideo --codec=h264 --force $work/$side.mov 2>$work/$side-record.log &
      rec_pid=$!
      print $rec_pid > $work/$side.recorder.pid
      for _ in {1..300}; do grep -q "Recording started" $work/$side-record.log 2>/dev/null && break; sleep 0.01; done
    fi
    local code=0
    # A Motion X-ray the app records during the run (`--env OPENCODE_LAB_XRAY=…`) is
    # copied out as <side>.xray.jsonl for `bun scripts/xray.ts import`.
    local app_data=$(xcrun simctl get_app_container $sim_u $BUNDLE data 2>/dev/null || true)
    [[ -n $app_data ]] && rm -f "$app_data/tmp/motion-xray-latest.jsonl"
    rm -f $work/$side.xray.jsonl
    local photo_profile_pid=
    if [[ -n ${extra_env[(r)OPENCODE_LAB_PHOTO_PROFILE=1]} ]]; then
      touch $work/$side-test.log
      python3 $ROOT/scripts/sample-photo-add.py "$work/$side-test.log" "$sim_u" "$work/$side-add.sample.txt" &
      photo_profile_pid=$!
    fi
    env TEST_RUNNER_SESSION_LAB_PORT=$side_port TEST_RUNNER_LAB_COMPARE_MARKER=$marker TEST_RUNNER_LAB_COMPARE_SIDE=$side \
      TEST_RUNNER_LAB_COMPARE_APPEARANCE=$appearance TEST_RUNNER_LAB_COMPARE_SCENARIO=$scenario \
      ${extra_env/#/TEST_RUNNER_} \
      xcodebuild test-without-building -xctestrun $run -destination "id=$sim_u" \
        -parallel-testing-enabled NO -only-testing:OpenCodeUITests/$test \
        -resultBundlePath "$rb_path" >$work/$side-test.log 2>&1 || code=$?
    curl -sf http://127.0.0.1:$side_port/lab/state > $work/$side-state.json 2>/dev/null || true
    [[ -z $photo_profile_pid ]] || wait $photo_profile_pid || true
    app_data=$(xcrun simctl get_app_container $sim_u $BUNDLE data 2>/dev/null || true)
    [[ -n $app_data && -f $app_data/tmp/motion-xray-latest.jsonl ]] && cp -f "$app_data/tmp/motion-xray-latest.jsonl" $work/$side.xray.jsonl
    [[ -n $app_data && -f $app_data/tmp/photo-return.json ]] && cp -f "$app_data/tmp/photo-return.json" $work/$side.photo-return.json
    if [[ -n $app_data ]]; then
      for capture in "$app_data"/tmp/motion-xray-plus-*.jsonl(N); do
        cp -f "$capture" "$work/$side.${capture:t}"
      done
    fi
    sleep 0.3
    kill -INT $rec_pid 2>/dev/null || true
    wait $rec_pid 2>/dev/null || true
    ffprobe -v error -select_streams v:0 -show_entries frame=pts_time,duration_time -of json $work/$side.mov > $work/$side-frame-times.json
    curl -sf http://127.0.0.1:$side_port/lab/state > $work/$side.lab-state.json 2>/dev/null || true
    rm -f $work/$side.recorder.pid $run
    if ! verify_xcresult "$rb_path" "$test" "$code" "$work/$side.xcresult.json"; then
      (( code == 0 )) && code=1
    fi
    print $code > $work/$side.exit
    if (( code == 0 )) && [[ $side == before && -n ${before_cache:-} ]]; then
      mkdir -p ${before_cache:h} 2>/dev/null || true
      cp -f $work/before.mov ${before_cache}.mov.tmp.$$ && mv -f ${before_cache}.mov.tmp.$$ ${before_cache}.mov
      cp -f $work/before.xcresult.json ${before_cache}.xcresult.json.tmp.$$ && mv -f ${before_cache}.xcresult.json.tmp.$$ ${before_cache}.xcresult.json
      [[ -f $work/before.lab-state.json ]] && cp -f $work/before.lab-state.json ${before_cache}.lab-state.json 2>/dev/null || true
      [[ -f $work/before-test.log ]] && cp -f $work/before-test.log ${before_cache}.test.log 2>/dev/null || true
    fi
    (( code == 0 )) || echo "lab-compare: the test failed on $side (exit $code, ${display_work:-$work}/$side-test.log); recording kept" >&2
  }

  if (( ${single_side:-0} )); then
    record_side after $udid $port
    cp -f $work/after.mov $work/before.mov 2>/dev/null || true
    cp -f $work/after.exit $work/before.exit 2>/dev/null || true
    cp -f $work/after.xcresult.json $work/before.xcresult.json
    cp -f $work/after-state.json $work/before-state.json 2>/dev/null || true
  else
    record_side before $udid $port
    record_side after $udid $port
  fi
  if [[ $(cat $work/before.exit 2>/dev/null) != 0 || $(cat $work/after.exit 2>/dev/null) != 0 ]]; then
    exit 1
  fi
  exit 0
fi

atomic_rename_excl() {
  local src_path=$1 dst_path=$2
  /usr/bin/python3 - "$src_path" "$dst_path" <<'PY'
import ctypes, os, sys
RENAME_EXCL = 0x00000004  # <sys/stdio.h>: #define RENAME_EXCL 0x00000004
libc = ctypes.CDLL(None, use_errno=True)
try:
    renamex_np = libc.renamex_np
except AttributeError:
    sys.stderr.write("lab-compare: macOS renamex_np unavailable in libSystem\n")
    sys.exit(78)
renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
renamex_np.restype = ctypes.c_int
rc = renamex_np(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), RENAME_EXCL)
if rc != 0:
    err = ctypes.get_errno()
    sys.stderr.write(f"lab-compare: renamex_np(RENAME_EXCL) failed for {sys.argv[2]}: errno={err} ({os.strerror(err)})\n")
    sys.exit(17 if err == 17 else 1)
PY
}

update_reservation_status() {
  local t_res=$1 g_res=$2 st=$3 reason=${4:-} diag=${5:-} r_dir=${6:-}
  /usr/bin/python3 - "$t_res" "$g_res" "$st" "$reason" "$diag" "$r_dir" <<'PY'
import json, os, sys
t_res, g_res, st, reason, diag, r_dir = sys.argv[1:7]
for d in (t_res, g_res):
    if not d:
        continue
    p = os.path.join(d, "reservation.json")
    if not os.path.isfile(p):
        continue
    try:
        data = json.load(open(p, "r", encoding="utf-8"))
    except Exception:
        data = {}
    data["status"] = st
    if reason:
        data["reason"] = reason
    if diag:
        data["diagnostics_dir"] = diag
    if r_dir:
        data["run_dir"] = r_dir
    tmp = f"{p}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, sort_keys=True)
    os.replace(tmp, p)
PY
}

stage_single_lease_bundles() {
  local root_dir=$1 stage_out=$2 r_id=$3 b_spec=$4 a_spec=$5 t_spec=$6 out_base_arg=$7 name_arg=$8 slug_arg=$9 app_arg=${10} signed_arg=${11} explicit_id=${12} inv_tok=${13}
  /usr/bin/python3 - "$root_dir" "$stage_out" "$r_id" "$b_spec" "$a_spec" "$t_spec" "$out_base_arg" "$name_arg" "$slug_arg" "$app_arg" "$signed_arg" "$explicit_id" "$inv_tok" <<'PY'
import hashlib, io, json, os, shutil, stat, subprocess, sys, tarfile

(
    root_dir, stage_out, run_id, b_spec, a_spec, t_spec,
    out_base_arg, name_arg, slug_arg, app_arg, signed_arg, explicit_id, inv_tok
) = sys.argv[1:14]
root_dir = os.path.realpath(root_dir)
stage_out = os.path.abspath(stage_out)
out_base = os.path.realpath(out_base_arg)
MAX_TAR_BYTES = 15_000_000
STRICT_DIRS = (
    "OpenCode", "OpenCodeShare", "OpenCodeWidgets", "OpenCodeNotifications",
    "OpenCodeTests", "OpenCodeUITests", "OpenCode.xcodeproj",
    "Vendor", "AppIcon.icon", "TestPlans", "scripts"
)
ALLOWED_ROOT_META = {".git", ".DS_Store", ".metadata_never_index", ".hivemind-used", ".hivemind-changed-files", ".lab-compare-meta.json", ".board.local.json"}

created_target_res = ""
created_global_res = ""
created_stage_dir = False

def write_res(res_dir, payload):
    if not res_dir or not os.path.isdir(res_dir):
        return
    p = os.path.join(res_dir, "reservation.json")
    tmp = f"{p}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, sort_keys=True)
    os.replace(tmp, p)

def fail(msg, code=64):
    if created_stage_dir and os.path.isdir(stage_out):
        shutil.rmtree(stage_out, ignore_errors=True)
    for d in (created_target_res, created_global_res):
        if d and os.path.isdir(d):
            try:
                p = os.path.join(d, "reservation.json")
                data = json.load(open(p, "r", encoding="utf-8")) if os.path.isfile(p) else {}
                data["status"] = "failed"
                data["reason"] = msg
                write_res(d, data)
            except Exception:
                pass
    sys.stderr.write(f"lab-compare: {msg}\n")
    sys.exit(code)

def git(*args, text=True):
    r = subprocess.run(["git", "-C", root_dir, *args], capture_output=True, text=text)
    if r.returncode != 0:
        return None
    return r.stdout

def check_rel_path(raw):
    if not raw or "\x00" in raw or raw.startswith(("/", "\\")) or ":" in raw.split("/")[0]:
        fail(f"invalid relative path in tree: {raw!r}", 1)
    parts = raw.split("/")
    for p in parts:
        if p in ("", ".", "..", ".git"):
            fail(f"disallowed path component in {raw!r}", 1)
    return "/".join(parts)

status_out = git("status", "--porcelain", "--untracked-files=normal")
if status_out is None:
    fail(f"ROOT is not a git worktree: {root_dir}")
if status_out.strip():
    fail(f"--single-lease requires a clean git worktree at ROOT ({root_dir}); commit or stash changes first")

head_sha = (git("rev-parse", "--verify", "HEAD") or "").strip()
if not head_sha:
    fail("unable to resolve HEAD at ROOT")

def resolve_commit(spec, role):
    if spec == root_dir or os.path.realpath(spec) == root_dir if os.path.exists(spec) else False:
        return head_sha, f"{os.path.basename(root_dir)} {head_sha[:8]}"
    if os.path.exists(spec):
        fail(f"--single-lease requires commit refs in ROOT for {role} (got path {spec})")
    sha = (git("rev-parse", "--verify", "--quiet", f"{spec}^{{commit}}") or "").strip()
    if not sha:
        fail(f"{spec} is not a valid commit in {root_dir}")
    label = sha[:8] if sha.startswith(spec) else f"{spec} {sha[:8]}"
    return sha, label

tests_sha, tests_label = resolve_commit(t_spec, "tests")
if tests_sha != head_sha:
    fail(f"--single-lease requires --tests to match ROOT HEAD ({head_sha[:12]})")
before_sha, before_label = resolve_commit(b_spec, "before")
after_sha, after_label = resolve_commit(a_spec, "after")

before_key = before_sha[:12] + ("-signed" if signed_arg == "1" else "")
after_key = after_sha[:12] + ("-signed" if signed_arg == "1" else "")
resolved_name = name_arg if name_arg else f"{before_key}-vs-{after_key}-{slug_arg}-{app_arg}"
if not resolved_name or "/" in resolved_name or "\x00" in resolved_name or resolved_name in (".", ".."):
    fail(f"invalid comparison name: {resolved_name!r}", 64)
run_out = os.path.join(out_base, "runs", f"{resolved_name}-{run_id}")

# Exclusive run identity reservation BEFORE reading commit blobs or creating stage_out.
if os.path.lexists(run_out):
    fail(f"run output directory already exists: {run_out}", 64)
if os.path.lexists(stage_out):
    fail(f"stage directory already exists: {stage_out}", 64)

tmp_base = os.path.realpath(os.environ.get("TMPDIR", "/tmp"))
res_root = os.path.join(tmp_base, "opencode", "lab-compare-reservations.noindex")
out_ns = hashlib.sha256(out_base.encode("utf-8")).hexdigest()[:16]
target_res_dir = os.path.join(res_root, "by-target", out_ns, f"{resolved_name}--{run_id}")
global_res_dir = os.path.join(res_root, "by-run-id", run_id) if explicit_id == "1" else ""
res_token = hashlib.sha256(f"{out_base}\0{resolved_name}\0{run_id}\0{inv_tok}\0{os.getpid()}".encode("utf-8")).hexdigest()[:32]
res_payload = {
    "run_id": run_id,
    "name": resolved_name,
    "out_base": out_base,
    "out_ns": out_ns,
    "run_out": run_out,
    "reservation_token": res_token,
    "pid": os.getpid(),
    "status": "reserved",
}

if global_res_dir:
    os.makedirs(os.path.dirname(global_res_dir), exist_ok=True)
    try:
        os.mkdir(global_res_dir, 0o700)
    except OSError:
        fail(f"explicit --run-id {run_id!r} is already reserved or in use", 64)
    created_global_res = global_res_dir
    write_res(global_res_dir, res_payload)

os.makedirs(os.path.dirname(target_res_dir), exist_ok=True)
try:
    os.mkdir(target_res_dir, 0o700)
except OSError:
    fail(f"run target ({out_base}, {resolved_name}, {run_id}) is already reserved", 64)
created_target_res = target_res_dir
write_res(target_res_dir, res_payload)

if os.path.lexists(run_out):
    fail(f"run output directory already exists: {run_out}", 64)

def read_commit_tree(sha):
    raw = git("ls-tree", "-r", "-z", sha, text=False)
    if raw is None:
        fail(f"failed to read git ls-tree for {sha}", 1)
    entries = []
    symlinks = set()
    for item in raw.split(b"\x00"):
        if not item:
            continue
        meta, path_b = item.split(b"\t", 1)
        mode_s, typ_s, obj_sha = meta.decode("ascii").split(" ")
        rel = check_rel_path(path_b.decode("utf-8"))
        if mode_s not in ("100644", "100755", "120000") or typ_s != "blob":
            fail(f"unsupported git tree entry {mode_s} {typ_s} at {rel} in {sha[:12]}", 1)
        if mode_s == "120000":
            symlinks.add(rel)
        entries.append((rel, mode_s, obj_sha))
    for rel, _, _ in entries:
        parts = rel.split("/")
        for i in range(1, len(parts)):
            if "/".join(parts[:i]) in symlinks:
                fail(f"commit {sha[:12]} contains symlink parent prefix along {rel}", 1)
    proc = subprocess.Popen(
        ["git", "-C", root_dir, "cat-file", "--batch"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE
    )
    req = "".join(f"{obj_sha}\n" for _, _, obj_sha in entries).encode("ascii")
    out_data, _ = proc.communicate(req)
    if proc.returncode != 0:
        fail(f"git cat-file --batch failed for {sha[:12]}", 1)
    buf = io.BytesIO(out_data)
    files = {}
    blobs = {}
    for rel, mode_s, obj_sha in sorted(entries, key=lambda x: x[0]):
        hdr = buf.readline().decode("ascii").strip().split(" ")
        if len(hdr) < 3 or hdr[0] != obj_sha:
            fail(f"unexpected cat-file header for {rel}", 1)
        sz = int(hdr[2])
        data = buf.read(sz)
        buf.read(1)
        if len(data) != sz:
            fail(f"short read from git cat-file for {rel}", 1)
        blobs[rel] = data
        if mode_s == "120000":
            target = data.decode("utf-8")
            if not target or target.startswith("/") or "\x00" in target:
                fail(f"invalid symlink target {target!r} at {rel}", 1)
            norm_t = os.path.normpath(os.path.join(os.path.dirname(rel), target))
            if norm_t == ".." or norm_t.startswith("../") or norm_t.startswith("/"):
                fail(f"escaping symlink target {target!r} at {rel}", 1)
            files[rel] = {
                "kind": "L",
                "mode": 0o120000,
                "size": sz,
                "sha256": hashlib.sha256(data).hexdigest(),
                "target": target,
            }
        else:
            fmode = 0o755 if mode_s == "100755" else 0o644
            files[rel] = {
                "kind": "F",
                "mode": fmode,
                "size": sz,
                "sha256": hashlib.sha256(data).hexdigest(),
            }
    return files, blobs

def compute_digests(files):
    tree_h = hashlib.sha256()
    for rel in sorted(files):
        info = files[rel]
        line = f"{rel}\t{info['kind']}\t{info['mode']}\t{info['sha256']}\n".encode("utf-8")
        tree_h.update(line)
    tree_sha = tree_h.hexdigest()
    return {
        "tree_sha256": tree_sha,
        "hash_OpenCode": hashlib.sha256(f"scheme=OpenCode\ntree={tree_sha}\n".encode("utf-8")).hexdigest()[:40],
        "hash_OpenCodeApprovals": hashlib.sha256(f"scheme=OpenCodeApprovals\ntree={tree_sha}\n".encode("utf-8")).hexdigest()[:40],
        "uitests_hash": tree_sha[:40],
    }

def verify_disk_tree(base_dir, files, expected_tree_sha256):
    if not os.path.isdir(base_dir) or os.path.islink(base_dir):
        fail(f"source root is not a real directory: {base_dir}", 1)
    check_h = hashlib.sha256()
    for rel in sorted(files):
        info = files[rel]
        parts = rel.split("/")
        cur = base_dir
        for p in parts[:-1]:
            cur = os.path.join(cur, p)
            try:
                pst = os.lstat(cur)
            except OSError:
                fail(f"missing parent directory {cur} in {base_dir}", 1)
            if stat.S_ISLNK(pst.st_mode) or not stat.S_ISDIR(pst.st_mode):
                fail(f"non-directory or symlink parent {cur} in {base_dir}", 1)
        full = os.path.join(base_dir, rel)
        try:
            st = os.lstat(full)
        except OSError:
            fail(f"missing tracked file {rel} in {base_dir}", 1)
        if info["kind"] == "L":
            if not stat.S_ISLNK(st.st_mode):
                fail(f"expected symlink at {rel} in {base_dir}", 1)
            target = os.readlink(full)
            raw = target.encode("utf-8")
            if hashlib.sha256(raw).hexdigest() != info["sha256"] or target != info.get("target"):
                fail(f"symlink mismatch at {rel} in {base_dir}", 1)
        else:
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                fail(f"expected regular file at {rel} in {base_dir}", 1)
            if bool(st.st_mode & 0o111) != bool(info["mode"] & 0o111):
                fail(f"executable mode mismatch at {rel} in {base_dir}", 1)
            data = open(full, "rb").read()
            if len(data) != info["size"] or hashlib.sha256(data).hexdigest() != info["sha256"]:
                fail(f"content hash mismatch at {rel} in {base_dir}", 1)
        check_h.update(f"{rel}\t{info['kind']}\t{info['mode']}\t{info['sha256']}\n".encode("utf-8"))
    if check_h.hexdigest() != expected_tree_sha256:
        fail(f"tree_sha256 mismatch for {base_dir}", 1)
    for fn in os.listdir(base_dir):
        if fn in ALLOWED_ROOT_META:
            continue
        fp = os.path.join(base_dir, fn)
        if os.path.islink(fp) or os.path.isfile(fp):
            if fn not in files:
                fail(f"unexpected root file {fn} in {base_dir}", 1)
    has_tracked_xcodeproj = any(k.startswith("OpenCode.xcodeproj/") for k in files)
    for sdir in STRICT_DIRS:
        if sdir == "OpenCode.xcodeproj" and not has_tracked_xcodeproj:
            continue
        top = os.path.join(base_dir, sdir)
        if not os.path.exists(top):
            continue
        for r, dirs, fnames in os.walk(top, followlinks=False):
            for d in list(dirs):
                dp = os.path.join(r, d)
                if os.path.islink(dp):
                    rel_d = os.path.relpath(dp, base_dir)
                    if rel_d not in files:
                        fail(f"unexpected symlink {rel_d} in {base_dir}", 1)
            for fn in fnames:
                if fn == ".DS_Store":
                    continue
                fp = os.path.join(r, fn)
                rel_f = os.path.relpath(fp, base_dir)
                if rel_f not in files:
                    fail(f"unexpected untracked file {rel_f} in {base_dir}", 1)

tree_cache = {}
for sha in {tests_sha, before_sha, after_sha}:
    fmap, bmap = read_commit_tree(sha)
    dig = compute_digests(fmap)
    tree_cache[sha] = (fmap, bmap, dig)

tests_files, _, tests_dig = tree_cache[tests_sha]
verify_disk_tree(root_dir, tests_files, tests_dig["tree_sha256"])

os.makedirs(os.path.dirname(stage_out), exist_ok=True)
try:
    os.mkdir(stage_out, 0o700)
except OSError:
    fail(f"stage directory already exists: {stage_out}", 64)
created_stage_dir = True
manifest = {
    "version": 2,
    "run_id": run_id,
    "name": resolved_name,
    "out_base": out_base,
    "reservation_token": res_token,
    "stage_dir": os.path.realpath(stage_out),
    "before_key": before_sha[:12],
    "after_key": after_sha[:12],
    "tests_key": tests_sha[:12],
    "roles": {
        "tests": {
            "key": tests_sha[:12],
            "sha": tests_sha,
            "label": tests_label,
            **tests_dig,
            "files": tests_files,
        }
    },
}

written_tars = {}
for role, sha, label in (("before", before_sha, before_label), ("after", after_sha, after_label)):
    key = sha[:12]
    r_files, r_blobs, r_dig = tree_cache[sha]
    deleted = sorted(rel for rel in tests_files if rel not in r_files or tests_files[rel]["kind"] != r_files[rel]["kind"])
    changed = sorted(rel for rel, info in r_files.items() if tests_files.get(rel) != info)
    tar_name = f"{key}.tar.gz"
    tar_path = os.path.join(stage_out, tar_name)
    if key not in written_tars:
        with tarfile.open(tar_path, "w:gz", format=tarfile.PAX_FORMAT) as tf:
            for rel in changed:
                info = r_files[rel]
                ti = tarfile.TarInfo(name=rel)
                ti.uid = 0
                ti.gid = 0
                ti.uname = ""
                ti.gname = ""
                ti.mtime = 0
                if info["kind"] == "L":
                    ti.type = tarfile.SYMTYPE
                    ti.mode = 0o777
                    ti.size = 0
                    ti.linkname = info["target"]
                    tf.addfile(ti)
                else:
                    raw = r_blobs[rel]
                    ti.type = tarfile.REGTYPE
                    ti.mode = info["mode"]
                    ti.size = len(raw)
                    tf.addfile(ti, io.BytesIO(raw))
        tar_size = os.path.getsize(tar_path)
        if tar_size <= 0 or tar_size >= MAX_TAR_BYTES:
            fail(f"staged archive {tar_name} size {tar_size} bytes outside valid (0, {MAX_TAR_BYTES}) bound", 1)
        tar_sha = hashlib.sha256(open(tar_path, "rb").read()).hexdigest()
        written_tars[key] = (tar_size, tar_sha)
    tar_size, tar_sha = written_tars[key]
    manifest["roles"][role] = {
        "key": key,
        "sha": sha,
        "label": label,
        **r_dig,
        "tar_file": tar_name,
        "tar_size": tar_size,
        "tar_sha256": tar_sha,
        "deleted": deleted,
        "changed": changed,
        "files": r_files,
    }

tmp_manifest = os.path.join(stage_out, f"manifest.json.tmp.{os.getpid()}")
with open(tmp_manifest, "w", encoding="utf-8") as f:
    json.dump(manifest, f, sort_keys=True)
os.replace(tmp_manifest, os.path.join(stage_out, "manifest.json"))
print(f"{before_label}\t{before_sha[:12]}")
print(f"{after_label}\t{after_sha[:12]}")
print(f"{tests_label}\t{tests_sha[:12]}")
print(f"{resolved_name}\t{out_base}\t{res_token}\t{target_res_dir}\t{global_res_dir}")
PY
}

materialize_staged_role() {
  local s_dir=$1 r_id=$2 role=$3 root_dir=$4 src_cache=$5 expected_tok=${6:-}
  /usr/bin/python3 - "$s_dir" "$r_id" "$role" "$root_dir" "$src_cache" "$expected_tok" <<'PY'
import hashlib, json, os, shutil, stat, sys, tarfile

staged_dir, expected_run_id, role, root_dir, src_cache, expected_tok = sys.argv[1:7]
root_dir = os.path.realpath(root_dir)
MAX_TAR_BYTES = 15_000_000
STRICT_DIRS = (
    "OpenCode", "OpenCodeShare", "OpenCodeWidgets", "OpenCodeNotifications",
    "OpenCodeTests", "OpenCodeUITests", "OpenCode.xcodeproj",
    "Vendor", "AppIcon.icon", "TestPlans", "scripts"
)
ALLOWED_ROOT_META = {".git", ".DS_Store", ".metadata_never_index", ".hivemind-used", ".hivemind-changed-files", ".lab-compare-meta.json", ".board.local.json"}

def fail(msg):
    sys.stderr.write(f"lab-compare: {msg}\n")
    sys.exit(1)

def check_rel_path(raw):
    if not isinstance(raw, str) or not raw or "\x00" in raw or raw.startswith(("/", "\\")) or ":" in raw.split("/")[0]:
        fail(f"invalid relative path {raw!r}")
    parts = raw.split("/")
    for p in parts:
        if p in ("", ".", "..", ".git"):
            fail(f"disallowed path component in {raw!r}")
    return "/".join(parts)

def check_symlink_target(rel, target):
    if not isinstance(target, str) or not target or "\x00" in target or target.startswith(("/", "\\")):
        fail(f"invalid symlink target {target!r} at {rel}")
    norm_t = os.path.normpath(os.path.join(os.path.dirname(rel), target))
    if norm_t == ".." or norm_t.startswith("../") or norm_t.startswith("/"):
        fail(f"escaping symlink target {target!r} at {rel}")

manifest_path = os.path.join(staged_dir, "manifest.json")
if not os.path.isfile(manifest_path) or os.path.islink(manifest_path):
    fail(f"missing staged manifest.json in {staged_dir}")
try:
    manifest = json.load(open(manifest_path, "r", encoding="utf-8"))
except Exception as exc:
    fail(f"corrupt staged manifest.json: {exc}")

if manifest.get("version") != 2 or not manifest.get("run_id"):
    fail("invalid manifest version or missing run_id")
if expected_run_id and manifest.get("run_id") != expected_run_id:
    fail(f"manifest run_id {manifest.get('run_id')!r} does not match expected {expected_run_id!r}")
if not isinstance(manifest.get("reservation_token"), str) or len(manifest["reservation_token"]) < 16:
    fail("manifest missing valid reservation_token")
if not isinstance(manifest.get("name"), str) or not manifest["name"] or not isinstance(manifest.get("out_base"), str) or not manifest["out_base"]:
    fail("manifest missing bound name or out_base")
if expected_tok and manifest.get("reservation_token") != expected_tok:
    fail(f"manifest reservation_token does not match expected reservation")

roles = manifest.get("roles")
if not isinstance(roles, dict) or role not in roles or "tests" not in roles:
    fail(f"manifest missing role {role!r}")

def validate_role_schema(rname, rinfo):
    if not isinstance(rinfo, dict):
        fail(f"role {rname} is not an object")
    for req in ("key", "sha", "label", "tree_sha256", "hash_OpenCode", "hash_OpenCodeApprovals", "uitests_hash", "files"):
        if not rinfo.get(req):
            fail(f"role {rname} missing required field {req}")
    files = rinfo["files"]
    if not isinstance(files, dict) or not files:
        fail(f"role {rname} has empty files manifest")
    symlinks = set()
    tree_h = hashlib.sha256()
    for rel in sorted(files):
        crel = check_rel_path(rel)
        if crel != rel:
            fail(f"non-canonical path {rel!r} in role {rname}")
        info = files[rel]
        if not isinstance(info, dict) or info.get("kind") not in ("F", "L"):
            fail(f"invalid file entry for {rel} in role {rname}")
        if info["kind"] == "L":
            check_symlink_target(rel, info.get("target", ""))
            symlinks.add(rel)
        tree_h.update(f"{rel}\t{info['kind']}\t{info['mode']}\t{info['sha256']}\n".encode("utf-8"))
    for rel in files:
        parts = rel.split("/")
        for i in range(1, len(parts)):
            if "/".join(parts[:i]) in symlinks:
                fail(f"manifest for {rname} has symlink parent prefix on {rel}")
    if tree_h.hexdigest() != rinfo["tree_sha256"]:
        fail(f"manifest tree_sha256 mismatch for role {rname}")

validate_role_schema("tests", roles["tests"])
validate_role_schema(role, roles[role])

def verify_disk_tree(base_dir, rinfo):
    if not os.path.isdir(base_dir) or os.path.islink(base_dir):
        fail(f"tree root is not a real directory: {base_dir}")
    files = rinfo["files"]
    check_h = hashlib.sha256()
    for rel in sorted(files):
        info = files[rel]
        parts = rel.split("/")
        cur = base_dir
        for p in parts[:-1]:
            cur = os.path.join(cur, p)
            try:
                pst = os.lstat(cur)
            except OSError:
                fail(f"missing parent directory {cur} in {base_dir}")
            if stat.S_ISLNK(pst.st_mode) or not stat.S_ISDIR(pst.st_mode):
                fail(f"symlink or non-directory parent {cur} in {base_dir}")
        full = os.path.join(base_dir, rel)
        try:
            st = os.lstat(full)
        except OSError:
            fail(f"missing tracked file {rel} in {base_dir}")
        if info["kind"] == "L":
            if not stat.S_ISLNK(st.st_mode):
                fail(f"expected symlink at {rel} in {base_dir}")
            target = os.readlink(full)
            check_symlink_target(rel, target)
            if hashlib.sha256(target.encode("utf-8")).hexdigest() != info["sha256"] or target != info.get("target"):
                fail(f"symlink target hash mismatch at {rel} in {base_dir}")
        else:
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                fail(f"expected regular file at {rel} in {base_dir}")
            if bool(st.st_mode & 0o111) != bool(info["mode"] & 0o111):
                fail(f"executable bit mismatch at {rel} in {base_dir}")
            data = open(full, "rb").read()
            if len(data) != info["size"] or hashlib.sha256(data).hexdigest() != info["sha256"]:
                fail(f"file content hash mismatch at {rel} in {base_dir}")
        check_h.update(f"{rel}\t{info['kind']}\t{info['mode']}\t{info['sha256']}\n".encode("utf-8"))
    if check_h.hexdigest() != rinfo["tree_sha256"]:
        fail(f"computed tree_sha256 mismatch in {base_dir}")
    for fn in os.listdir(base_dir):
        if fn in ALLOWED_ROOT_META:
            continue
        fp = os.path.join(base_dir, fn)
        if os.path.islink(fp) or os.path.isfile(fp):
            if fn not in files:
                fail(f"unexpected root file {fn} in {base_dir}")
    has_tracked_xcodeproj = any(k.startswith("OpenCode.xcodeproj/") for k in files)
    for sdir in STRICT_DIRS:
        if sdir == "OpenCode.xcodeproj" and not has_tracked_xcodeproj:
            continue
        top = os.path.join(base_dir, sdir)
        if not os.path.exists(top):
            continue
        for r, dirs, fnames in os.walk(top, followlinks=False):
            for d in list(dirs):
                dp = os.path.join(r, d)
                if os.path.islink(dp):
                    rel_d = os.path.relpath(dp, base_dir)
                    if rel_d not in files:
                        fail(f"unexpected symlink {rel_d} in {base_dir}")
            for fn in fnames:
                if fn == ".DS_Store":
                    continue
                fp = os.path.join(r, fn)
                rel_f = os.path.relpath(fp, base_dir)
                if "__pycache__" in rel_f.split(os.sep):
                    continue
                # Gitignored registries the build's Register items phase writes.
                if fn.endswith(".generated.swift"):
                    continue
                if rel_f not in files:
                    fail(f"unexpected file {rel_f} in {base_dir}")

tests_info = roles["tests"]
verify_disk_tree(root_dir, tests_info)

rinfo = roles[role]
key = rinfo["key"]
label = rinfo["label"]
if role == "tests":
    print(f"{label}\t{root_dir}\t{key}")
    sys.exit(0)

os.makedirs(src_cache, exist_ok=True)
dst = os.path.join(src_cache, key)
if os.path.exists(dst) or os.path.islink(dst):
    meta_file = os.path.join(dst, ".lab-compare-meta.json")
    if os.path.islink(dst) or not os.path.isfile(meta_file) or os.path.islink(meta_file):
        fail(f"existing cached source tree {dst} is missing valid metadata")
    try:
        cached_meta = json.load(open(meta_file, "r", encoding="utf-8"))
    except Exception:
        fail(f"existing cached source tree {dst} has corrupt metadata")
    if cached_meta.get("tree_sha256") != rinfo["tree_sha256"]:
        fail(f"existing cached source tree {dst} tree_sha256 mismatch")
    verify_disk_tree(dst, rinfo)
    print(f"{label}\t{dst}\t{key}")
    sys.exit(0)

tar_name = rinfo.get("tar_file")
tar_size = rinfo.get("tar_size")
tar_sha = rinfo.get("tar_sha256")
if not isinstance(tar_name, str) or "/" in tar_name or "\\" in tar_name:
    fail(f"invalid tar_file in manifest for {role}")
if not isinstance(tar_size, int) or tar_size <= 0 or tar_size >= MAX_TAR_BYTES:
    fail(f"invalid tar_size {tar_size} in manifest for {role}")
tar_path = os.path.join(staged_dir, tar_name)
if not os.path.isfile(tar_path) or os.path.islink(tar_path):
    fail(f"missing staged tar archive {tar_path}")
actual_size = os.path.getsize(tar_path)
if actual_size != tar_size or actual_size >= MAX_TAR_BYTES:
    fail(f"tar archive size mismatch for {tar_path} (got {actual_size}, expected {tar_size})")
actual_sha = hashlib.sha256(open(tar_path, "rb").read()).hexdigest()
if actual_sha != tar_sha:
    fail(f"tar archive sha256 mismatch for {tar_path}")

deleted_list = [check_rel_path(x) for x in (rinfo.get("deleted") or [])]
changed_list = [check_rel_path(x) for x in (rinfo.get("changed") or [])]
deleted_set = set(deleted_list)
changed_set = set(changed_list)

with tarfile.open(tar_path, "r:gz") as tf:
    members = tf.getmembers()
    seen_members = set()
    tar_symlinks = set()
    tar_regfiles = set()
    for m in members:
        rel = check_rel_path(m.name)
        if rel in seen_members:
            fail(f"duplicate tar member {rel}")
        seen_members.add(rel)
        if m.isdir() or m.islnk() or m.ischr() or m.isblk() or m.isfifo() or m.isdev():
            fail(f"disallowed tar member type for {rel}")
        if m.issym():
            check_symlink_target(rel, m.linkname)
            tar_symlinks.add(rel)
        elif m.isreg():
            if m.size < 0 or m.size >= MAX_TAR_BYTES:
                fail(f"invalid tar member size for {rel}")
            tar_regfiles.add(rel)
        else:
            fail(f"unsupported tar member type for {rel}")
    if seen_members != changed_set:
        fail(f"tar members in {tar_name} do not match manifest changed list")

    all_non_dirs = set(tar_symlinks) | set(tar_regfiles)
    for rel, info in tests_info["files"].items():
        if rel not in deleted_set and rel not in seen_members and info["kind"] == "L":
            all_non_dirs.add(rel)

    for rel in list(deleted_set) + list(seen_members) + list(rinfo["files"].keys()):
        parts = rel.split("/")
        for i in range(1, len(parts)):
            pref = "/".join(parts[:i])
            if pref in all_non_dirs:
                fail(f"path {rel} traverses symlink or file parent {pref}")
            disk_pref = os.path.join(root_dir, pref)
            if os.path.islink(disk_pref) and pref not in deleted_set:
                fail(f"path {rel} traverses existing symlink parent {pref}")

    tmp_dst = f"{dst}.tmp.{os.getpid()}"
    if os.path.exists(tmp_dst) or os.path.islink(tmp_dst):
        shutil.rmtree(tmp_dst)
    os.makedirs(tmp_dst, mode=0o755)

    def ensure_real_parent_dirs(base, rel):
        parts = rel.split("/")[:-1]
        cur = base
        for p in parts:
            cur = os.path.join(cur, p)
            if os.path.exists(cur) or os.path.islink(cur):
                st = os.lstat(cur)
                if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
                    fail(f"refusing to traverse non-directory parent {cur}")
            else:
                os.mkdir(cur, 0o755)

    try:
        for rel in sorted(tests_info["files"]):
            if rel in deleted_set or rel in seen_members:
                continue
            ensure_real_parent_dirs(tmp_dst, rel)
            src_p = os.path.join(root_dir, rel)
            dst_p = os.path.join(tmp_dst, rel)
            t_info = tests_info["files"][rel]
            if t_info["kind"] == "L":
                os.symlink(os.readlink(src_p), dst_p)
            else:
                data = open(src_p, "rb").read()
                fd = os.open(dst_p, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, t_info["mode"])
                with os.fdopen(fd, "wb") as out_f:
                    out_f.write(data)

        for m in members:
            rel = check_rel_path(m.name)
            ensure_real_parent_dirs(tmp_dst, rel)
            dst_p = os.path.join(tmp_dst, rel)
            if os.path.exists(dst_p) or os.path.islink(dst_p):
                fail(f"unexpected pre-existing destination path {dst_p}")
            if m.issym():
                os.symlink(m.linkname, dst_p)
            else:
                f_obj = tf.extractfile(m)
                if f_obj is None:
                    fail(f"unable to read tar member {rel}")
                data = f_obj.read()
                mode = 0o755 if (m.mode & 0o111) else 0o644
                fd = os.open(dst_p, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
                with os.fdopen(fd, "wb") as out_f:
                    out_f.write(data)

        verify_disk_tree(tmp_dst, rinfo)
        meta_payload = {
            "label": label,
            "key": key,
            "sha": rinfo["sha"],
            "tree_sha256": rinfo["tree_sha256"],
            "hash_OpenCode": rinfo["hash_OpenCode"],
            "hash_OpenCodeApprovals": rinfo["hash_OpenCodeApprovals"],
            "uitests_hash": rinfo["uitests_hash"],
        }
        with open(os.path.join(tmp_dst, ".lab-compare-meta.json"), "w", encoding="utf-8") as mf:
            json.dump(meta_payload, mf, sort_keys=True)
        os.replace(tmp_dst, dst)
    except BaseException:
        if os.path.exists(tmp_dst) or os.path.islink(tmp_dst):
            shutil.rmtree(tmp_dst, ignore_errors=True)
        raise

print(f"{label}\t{dst}\t{key}")
PY
}

before= after= test= scenario=showcase tests= appearance=dark name= out= sheet=1 record=1 fresh_before=0 single_side=0
single_lease=${LAB_COMPARE_SINGLE_LEASE:-0} stage_only=0 inner=0 staged_dir= display_out_arg= run_id_arg= res_token_arg=
pre=1 tail=0.6 slow= caption= extra_env=()
while (( $# )); do
  case $1 in
    --test) test=$2; shift 2 ;;
    --scenario) scenario=$2; shift 2 ;;
    --tests) tests=$2; shift 2 ;;
    --appearance) appearance=$2; shift 2 ;;
    --name) name=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --pre) pre=$2; shift 2 ;;
    --tail) tail=$2; shift 2 ;;
    --slow) slow=$2; shift 2 ;;
    --caption) caption=$2; shift 2 ;;
    --env) extra_env+=($2); shift 2 ;;
    --no-sheet) sheet=0; shift ;;
    --stack-only) record=0; shift ;;
    --fresh-before) fresh_before=1; shift ;;
    --single-side) single_side=1; shift ;;
    --single-lease) single_lease=1; shift ;;
    --stage-only) single_lease=1; stage_only=1; shift ;;
    --inner) single_lease=1; inner=1; shift ;;
    --staged) staged_dir=$2; shift 2 ;;
    --display-out) display_out_arg=$2; shift 2 ;;
    --run-id) run_id_arg=$2; shift 2 ;;
    --res-token) res_token_arg=$2; shift 2 ;;
    -h|--help) usage ;;
    -*) usage ;;
    *) if [[ -z $before ]]; then before=$1; elif [[ -z $after ]]; then after=$1; else usage; fi; shift ;;
  esac
done
before_spec=${before:-anomaly/main} after_spec=${after:-$ROOT} tests_spec=${tests:-$ROOT}
before=$before_spec after=$after_spec tests=$tests_spec
[[ -n $test ]] || test=LabCompareTests/testScenario
test=${test#OpenCodeUITests/}
[[ $test == [A-Za-z0-9_]##/[A-Za-z0-9_]## ]] || { echo "lab-compare: --test is Class/method" >&2; exit 64 }
[[ $appearance == (dark|light) ]] || usage
[[ $scenario == (showcase|shell-glyph|stream-text) ]] || { echo "lab-compare: --scenario is showcase, shell-glyph, or stream-text (LabCompareTests.testScenario)" >&2; exit 64 }
[[ -z $slow || $slow == <2-16> ]] || { echo "lab-compare: --slow is 2…16" >&2; exit 64 }
for value in $extra_env; do [[ $value == [A-Z_][A-Z0-9_]#=* ]] || { echo "lab-compare: --env is KEY=VALUE" >&2; exit 64 }; done
for tool in ffmpeg ffprobe python3 xcrun curl; do
  command -v $tool >/dev/null || { echo "lab-compare: needs $tool" >&2; exit 69 }
done
if (( ! stage_only )) && [[ $inner == 0 && ( $single_lease == 0 || -z ${SIM_UDID:-} ) ]]; then
  [[ -x ~/bin/mac-sim-lease ]] || { echo "lab-compare: needs ~/bin/mac-sim-lease" >&2; exit 69 }
fi

# Single-lease outer mode: reserve run identity exclusively, stage 2 immutable commit bundles
# against clean ROOT HEAD in a reservation-bound stage directory, and dispatch once through ~/bin/mac-sim-lease.
if (( single_lease && record )) && [[ $inner == 0 && -z ${SIM_UDID:-} && -z ${SIM_DD:-} && -z ${LEASE_OUT:-} && -z ${MAC_REMOTE:-} ]]; then
  inv_tok="${EPOCHREALTIME:-$(date +%s)}-${RANDOM}-$$"
  inv_tok=${inv_tok//[^A-Za-z0-9_-]/-}
  explicit_run_id=0
  if [[ -n $run_id_arg ]]; then
    [[ $run_id_arg == [A-Za-z0-9._-]## ]] || { echo "lab-compare: invalid --run-id" >&2; exit 64 }
    run_tag=$run_id_arg
    explicit_run_id=1
  else
    run_tag=$inv_tok
  fi
  lab_signed=0
  [[ ${LAB_COMPARE_SIGN:-} == 1 || -n ${extra_env[(r)LAB_COMPARE_SIGN=1]} ]] && lab_signed=1
  slug=${${test#*/}#test}
  [[ $test == LabCompareTests/testScenario ]] && slug=$scenario
  oc_tmp_dir="${${TMPDIR:-/tmp}%/}/opencode"
  default_out="$oc_tmp_dir/lab-capture-publications.noindex"
  out_base=${${out:-$default_out}:A}
  stage_dir=${staged_dir:-"$oc_tmp_dir/lab-compare-stage-${run_tag}-${inv_tok}"}
  remote_out_dir="$oc_tmp_dir/lab-compare-out-${run_tag}-${inv_tok}"
  stage_out_txt=$(stage_single_lease_bundles "$ROOT" "$stage_dir" "$run_tag" "$before_spec" "$after_spec" "$tests_spec" "$out_base" "$name" "$slug" "$appearance" "$lab_signed" "$explicit_run_id" "$inv_tok")
  if (( stage_only )); then
    print -r -- "$stage_dir"
    exit 0
  fi
  IFS=$'\t' read -r before_label before_raw_key <<<"${${(f)stage_out_txt}[1]}"
  IFS=$'\t' read -r after_label after_raw_key <<<"${${(f)stage_out_txt}[2]}"
  IFS=$'\t' read -r tests_label tests_raw_key <<<"${${(f)stage_out_txt}[3]}"
  IFS=$'\t' read -r name out_base res_token target_res_dir global_res_dir <<<"${${(f)stage_out_txt}[4]}"
  run_out="$out_base/runs/$name-$run_tag"
  reservation_finalized=0
  cleanup_outer_reservation() {
    if (( ! reservation_finalized )); then
      update_reservation_status "$target_res_dir" "$global_res_dir" "failed" "aborted" "" "" 2>/dev/null || true
      rm -rf "$stage_dir" "$remote_out_dir" 2>/dev/null || true
    fi
  }
  trap cleanup_outer_reservation EXIT
  mkdir -p "$out_base/runs" "${remote_out_dir:h}"
  if ! mkdir "$remote_out_dir" 2>/dev/null; then
    update_reservation_status "$target_res_dir" "$global_res_dir" "failed" "remote_out_exists" "" ""
    reservation_finalized=1
    rm -rf "$stage_dir" 2>/dev/null || true
    echo "lab-compare: remote output directory already exists: $remote_out_dir" >&2
    exit 64
  fi

  sl_args=(--single-lease --inner --run-id "$run_tag" --res-token "$res_token" --staged "$stage_dir" --out "$remote_out_dir"
    "$before_raw_key" "$after_raw_key" --tests "$tests_raw_key"
    --test "$test" --scenario "$scenario" --appearance "$appearance" --name "$name" --pre "$pre" --tail "$tail")
  [[ -n $slow ]] && sl_args+=(--slow "$slow")
  [[ -n $caption ]] && sl_args+=(--caption "$caption")
  for e in $extra_env; do sl_args+=(--env "$e"); done
  (( ! sheet )) && sl_args+=(--no-sheet)
  (( fresh_before )) && sl_args+=(--fresh-before)
  (( single_side )) && sl_args+=(--single-side)

  rc=0
  MAC_SIM_WHO=lab-compare-$name ~/bin/mac-sim-lease --wait 3600 -- "$SELF" "${sl_args[@]}" || rc=$?
  pub_tmp="$out_base/runs/.tmp-${name}-${run_tag}-${inv_tok}"
  if ! mkdir "$pub_tmp" 2>/dev/null; then
    update_reservation_status "$target_res_dir" "$global_res_dir" "failed" "pub_tmp_exists" "$remote_out_dir/$name.work" ""
    reservation_finalized=1
    rm -rf "$stage_dir" 2>/dev/null || true
    echo "lab-compare: temporary publication directory already exists: $pub_tmp" >&2
    exit 1
  fi
  if [[ -d $remote_out_dir/$name.work ]]; then
    cp -cR "$remote_out_dir/$name.work" "$pub_tmp/$name.work" 2>/dev/null || cp -R "$remote_out_dir/$name.work" "$pub_tmp/$name.work" 2>/dev/null || true
  fi
  run_receipt_ok=0
  if (( rc == 0 )) && [[ -f $remote_out_dir/$name-run.json && -f $remote_out_dir/$name.mp4 ]]; then
    if /usr/bin/python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("run_id") == sys.argv[2] and d.get("name") == sys.argv[3] and d.get("status") == "passed" else 1)' "$remote_out_dir/$name-run.json" "$run_tag" "$name" 2>/dev/null; then
      run_receipt_ok=1
    fi
  fi
  if (( run_receipt_ok )); then
    for item in $remote_out_dir/$name.mp4(N) $remote_out_dir/$name-before.mp4(N) $remote_out_dir/$name-after.mp4(N) \
      $remote_out_dir/$name-slow*x.mp4(N) $remote_out_dir/$name-sync.png(N) $remote_out_dir/$name-sync.json(N) \
      $remote_out_dir/$name-sheet.png(N) $remote_out_dir/$name-run.json(N); do
      cp -c "$item" "$pub_tmp/${item:t}" 2>/dev/null || cp -f "$item" "$pub_tmp/${item:t}"
    done
    if ! atomic_rename_excl "$pub_tmp" "$run_out" || [[ ! -d $run_out || ! -f $run_out/$name.mp4 || ! -f $run_out/$name-run.json ]]; then
      update_reservation_status "$target_res_dir" "$global_res_dir" "failed" "publish_collision" "$pub_tmp/$name.work" ""
      reservation_finalized=1
      rm -rf "$stage_dir" "$remote_out_dir" 2>/dev/null || true
      echo "lab-compare: refusing to overwrite existing run directory $run_out; diagnostics preserved in $pub_tmp/$name.work" >&2
      exit 1
    fi
    update_reservation_status "$target_res_dir" "$global_res_dir" "passed" "" "$run_out/$name.work" "$run_out"
    reservation_finalized=1
    rm -rf "$stage_dir" "$remote_out_dir" 2>/dev/null || true
    echo "lab-compare: run_dir=$run_out"
  else
    (( rc == 0 )) && rc=1
    diag_dir="$pub_tmp/$name.work"
    if atomic_rename_excl "$pub_tmp" "$run_out" 2>/dev/null && [[ -d $run_out ]]; then
      diag_dir="$run_out/$name.work"
    fi
    update_reservation_status "$target_res_dir" "$global_res_dir" "failed" "run_failed" "$diag_dir" ""
    reservation_finalized=1
    rm -rf "$stage_dir" 2>/dev/null || true
    [[ -d $diag_dir ]] && rm -rf "$remote_out_dir" 2>/dev/null || true
    echo "lab-compare: single-lease run failed (exit $rc); diagnostics in $diag_dir" >&2
  fi
  exit $rc
fi

# Verify active lease BEFORE any worker filesystem directory creation or mutation.
if (( single_lease && ! stage_only )); then
  verify_active_lease
  if [[ $inner != 1 || -z $run_id_arg || -z $staged_dir || ! -f $staged_dir/manifest.json || -z $out ]]; then
    echo "lab-compare: --single-lease inner execution requires --inner, --run-id, --staged <dir>, and --out <dir>" >&2
    exit 64
  fi
  run_tag=$run_id_arg
  OUT_CACHE="$LEASE_OUT/lab-compare-cache.noindex"
  default_out=$out
elif (( record )); then
  check_worker_host
  oc_tmp_dir="${${TMPDIR:-/tmp}%/}/opencode"
  OUT_CACHE="$oc_tmp_dir/lab-capture-cache.noindex"
  default_out="$oc_tmp_dir/lab-capture-publications.noindex"
else
  oc_tmp_dir="${${TMPDIR:-/tmp}%/}/opencode"
  OUT_CACHE="$oc_tmp_dir/lab-capture-cache.noindex"
  default_out="$oc_tmp_dir/lab-capture-publications.noindex"
fi
if [[ -z ${run_tag:-} ]]; then
  if [[ -n $run_id_arg ]]; then
    [[ $run_id_arg == [A-Za-z0-9._-]## ]] || { echo "lab-compare: invalid --run-id" >&2; exit 64 }
    run_tag=$run_id_arg
  else
    run_tag="${EPOCHREALTIME:-$(date +%s)}-${RANDOM}-$$"
    run_tag=${run_tag//[^A-Za-z0-9_-]/-}
  fi
fi
out_base=${${out:-$default_out}:A}
if (( inner )); then
  out=$out_base
else
  out=$out_base
fi
display_out=${display_out_arg:-${LAB_COMPARE_DISPLAY_OUT:-$out}}
mkdir -p $OUT_CACHE/src $OUT_CACHE/dd $OUT_CACHE/spm $OUT_CACHE/locks $out
touch $OUT_CACHE/.metadata_never_index $OUT_CACHE/.hivemind-used 2>/dev/null || true

# A side: "<label>\t<source dir>\t<cache key>".
resolve() {
  local spec=$1 role=${2:-}
  if (( single_lease )); then
    materialize_staged_role "$staged_dir" "$run_tag" "$role" "$ROOT" "$OUT_CACHE/src" "${res_token_arg:-}"
    return
  fi
  if [[ -d $spec && ( -f $spec/Project.swift || -f $spec/project.yml ) ]]; then
    local dir=${spec:A}
    local head dirty=
    head=$(git -C $dir rev-parse --short=8 HEAD 2>/dev/null || print unknown)
    [[ -n $(git -C $dir status --porcelain --untracked-files=no 2>/dev/null) ]] && dirty=+
    print -r -- "${dir:t} $head$dirty"$'\t'"$dir"$'\t'"path-$(print -rn -- $dir | shasum | cut -c1-12)"
    return
  fi
  local sha=
  if git -C $ROOT rev-parse --git-dir >/dev/null 2>&1; then
    sha=$(git -C $ROOT rev-parse --verify --quiet "$spec^{commit}" || true)
  fi
  if [[ -n $sha ]]; then
    local dir=$OUT_CACHE/src/${sha:0:12}
    if [[ ! -d $dir ]]; then
      git -C $ROOT worktree add --detach --quiet $dir $sha
    fi
    local label="$spec ${sha:0:8}"
    [[ $sha == $spec* ]] && label=${sha:0:8}
    print -r -- "$label"$'\t'"$dir"$'\t'"${sha:0:12}"
    return
  fi
  echo "lab-compare: $spec is neither a worktree nor a commit" >&2
  exit 64
}

uitests_hash_of() {
  local dir=$1
  if [[ -f $dir/.lab-compare-meta.json ]]; then
    /usr/bin/python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["uitests_hash"])' "$dir/.lab-compare-meta.json"
    return
  fi
  if [[ -n $staged_dir && -f $staged_dir/manifest.json && ${dir:A} == ${ROOT:A} ]]; then
    /usr/bin/python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["roles"]["tests"]["uitests_hash"])' "$staged_dir/manifest.json"
    return
  fi
  (
    cd $dir 2>/dev/null || exit 1
    if git rev-parse --git-dir >/dev/null 2>&1; then
      {
        git rev-parse HEAD 2>/dev/null
        git diff --binary HEAD -- OpenCode OpenCodeShare OpenCodeWidgets OpenCodeNotifications OpenCodeTests OpenCodeUITests Vendor AppIcon.icon TestPlans scripts Project.swift Package.resolved project.yml project.hotreload.yml OpenCode.xcodeproj 2>/dev/null
        for uf in ${(0)"$(git ls-files -z --others --exclude-standard -- OpenCode OpenCodeShare OpenCodeWidgets OpenCodeNotifications OpenCodeTests OpenCodeUITests Vendor AppIcon.icon TestPlans scripts Project.swift Package.resolved project.yml project.hotreload.yml OpenCode.xcodeproj 2>/dev/null)"}; do
          print -r -- "untracked:$uf"
          shasum "$uf" 2>/dev/null
        done
      } | shasum | awk '{print $1}'
    else
      find OpenCode OpenCodeShare OpenCodeWidgets OpenCodeNotifications OpenCodeTests OpenCodeUITests Vendor AppIcon.icon TestPlans scripts Project.swift Package.resolved project.yml project.hotreload.yml OpenCode.xcodeproj -type f -print0 2>/dev/null | sort -z | xargs -0 shasum 2>/dev/null | shasum | awk '{print $1}'
    fi
  )
}

IFS=$'\t' read -r before_label before_dir before_key <<<"$(resolve "$before" before)"
IFS=$'\t' read -r after_label after_dir after_key <<<"$(resolve "$after" after)"
IFS=$'\t' read -r tests_label tests_dir tests_key <<<"$(resolve "$tests" tests)"
[[ -n $before_key && -n $after_key && -n $tests_key ]] || exit 64
before_raw_key=$before_key after_raw_key=$after_key tests_raw_key=$tests_key
# LAB_COMPARE_SIGN=1 (or --env LAB_COMPARE_SIGN=1): keep Xcode's local
# simulator signing, which app extensions (the share sheet) need to launch.
# Signed builds cache apart from unsigned ones.
lab_signed=0
[[ ${LAB_COMPARE_SIGN:-} == 1 || -n ${extra_env[(r)LAB_COMPARE_SIGN=1]} ]] && lab_signed=1
if (( lab_signed )); then
  [[ $before_key == *-signed ]] || before_key+=-signed
  [[ $after_key == *-signed ]] || after_key+=-signed
  [[ $tests_key == *-signed ]] || tests_key+=-signed
fi
slug=${${test#*/}#test}
[[ $test == LabCompareTests/testScenario ]] && slug=$scenario
[[ -n $name ]] || name="${before_key}-vs-${after_key}-$slug-$appearance"
if (( ! inner )); then
  src_work=$out_base/$name.work
  out="$out_base/runs/$name-$run_tag"
  mkdir -p "$out_base/runs"
  if ! mkdir "$out" 2>/dev/null; then
    echo "lab-compare: run output directory already exists: $out" >&2
    exit 64
  fi
  [[ -z $display_out_arg && -z ${LAB_COMPARE_DISPLAY_OUT:-} ]] && display_out=$out
  if (( ! record )) && [[ -d $src_work ]]; then
    cp -cR "$src_work" "$out/$name.work" 2>/dev/null || cp -R "$src_work" "$out/$name.work"
  fi
fi
work=$out/$name.work
display_work=$display_out/$name.work

if (( record )); then
  (( single_lease )) && verify_active_lease || check_worker_host
  mkdir -p $work
  # The marker, built for the simulator; cached by its source.
  marker=$OUT_CACHE/lab-sync-marker-$(shasum $ROOT/scripts/lab-sync-marker.m | cut -c1-12).dylib
  if [[ ! -f $marker ]]; then
    xcrun -sdk iphonesimulator clang -target arm64-apple-ios26.0-simulator -dynamiclib -fobjc-arc \
      -framework UIKit -framework QuartzCore $ROOT/scripts/lab-sync-marker.m -o $marker.tmp.$$
    mv -f $marker.tmp.$$ $marker
  fi

  lab_pid=
  typeset -a run_temp_dds=()
  cleanup_record() {
    [[ -n $lab_pid ]] && kill $lab_pid 2>/dev/null || true
    for tdd in "${run_temp_dds[@]}"; do
      [[ -n $tdd && -d $tdd ]] && rm -rf "$tdd" 2>/dev/null || true
    done
    if (( single_lease )) && [[ -n ${OUT_CACHE:-} && $OUT_CACHE == ${LEASE_OUT:-}/* ]]; then
      rm -rf "$OUT_CACHE/build-ws" "$OUT_CACHE/dd" "$OUT_CACHE/src" "$OUT_CACHE/locks" 2>/dev/null || true
    fi
  }
  trap cleanup_record EXIT

  # Seed a build-slot DerivedData folder via APFS clonefile (cp -cpR) from the task's warm slot,
  # with its own self-contained SourcePackages so builds never mutate shared folders.
  seed_lab_slot_dd() {
    local slot_dd=$1
    local seed_base=${TASK_BASE:-$HOME/mac-remote.noindex}
    if [[ ! -d $slot_dd/Build/Intermediates.noindex ]]; then
      local seed_cand=
      for sc in $OUT_CACHE/build-ws/slot-*/dd(N) "$seed_base"/dd-seed/OpenCode/slot-*(N) ${SIM_DD:-}; do
        [[ -z $sc || -L $sc ]] && continue
        if [[ $sc == $OUT_CACHE/build-ws/slot-*/dd ]]; then
          local sc_slot=${${sc:h:t}#slot-}
          [[ -d $OUT_CACHE/locks/build-slot-$sc_slot ]] && continue
        fi
        if [[ -d $sc/Build/Intermediates.noindex ]]; then
          seed_cand=$sc
          break
        fi
      done
      if [[ -n $seed_cand && -d $seed_cand ]]; then
        rm -rf "${slot_dd}.tmp.$$" 2>/dev/null || true
        if cp -cpR "$seed_cand" "${slot_dd}.tmp.$$" 2>/dev/null; then
          rm -f "${slot_dd}.tmp.$$/Build/Products"/.lab-build-hash-* "${slot_dd}.tmp.$$/Build/Products"/.build-hash-* "${slot_dd}.tmp.$$/Build/Products"/.xctestrun-hash-* "${slot_dd}.tmp.$$/Build/Products"/*.xctestrun 2>/dev/null || true
          rm -rf "${slot_dd}.tmp.$$/Build/Intermediates.noindex/XCBuildData" "${slot_dd}.tmp.$$/Build/Intermediates.noindex/OpenCode.build" "${slot_dd}.tmp.$$/Build/Products/Debug-iphonesimulator/OpenCode.app" "${slot_dd}.tmp.$$/Build/Products/Debug-iphonesimulator/OpenCodeUITests-Runner.app" 2>/dev/null || true
          rm -rf "$slot_dd" 2>/dev/null || true
          mv -f "${slot_dd}.tmp.$$" "$slot_dd" 2>/dev/null || rm -rf "${slot_dd}.tmp.$$" 2>/dev/null
        fi
      fi
    fi
    mkdir -p "$slot_dd" && touch "$slot_dd/.metadata_never_index" "$slot_dd/.hivemind-used" 2>/dev/null || true
    if [[ ! -d $slot_dd/SourcePackages ]]; then
      local spm_src=
      for sp in ${SIM_DD:+"${SIM_DD:A}/SourcePackages"} "$seed_base/spm-seed/SourcePackages" "$OUT_CACHE/spm"; do
        if [[ -n $sp && -d $sp/checkouts ]]; then
          spm_src=$sp
          break
        fi
      done
      if [[ -n $spm_src ]]; then
        cp -cpR "$spm_src" "$slot_dd/SourcePackages" 2>/dev/null || true
      fi
    fi
    if [[ -d $slot_dd/SourcePackages ]]; then
      /usr/bin/python3 - "$slot_dd/SourcePackages" <<'PY' 2>/dev/null || true
import glob, os, re, sys
spm = sys.argv[1]
pat = re.compile(r"(?:/Users/[^/\s\"]+/(?:mac|kit)-remote\.noindex/(?:dd/[^/\s\"]+|slot-ws/[^/\s\"]+/dd|dd-seed/[^/\s\"]+/[^/\s\"]+|spm-seed)/SourcePackages|/[^\s\"]+/lab-compare(?:-cache)?(?:\.noindex)?/(?:build-ws/[^/\s\"]+/dd/SourcePackages|dd/[^/\s\"]+/SourcePackages|spm))")
for f in [os.path.join(spm, "workspace-state.json")] + glob.glob(os.path.join(spm, "checkouts/*/.git/objects/info/alternates")) + glob.glob(os.path.join(spm, "checkouts/*/.git/config")):
    if not os.path.isfile(f): continue
    try:
        txt = open(f, "r", encoding="utf-8", errors="replace").read()
        new_txt = pat.sub(spm, txt)
        if new_txt != txt:
            os.chmod(f, 0o644)
            open(f, "w", encoding="utf-8").write(new_txt)
    except OSError: pass
PY
    fi
  }

  # Uses a task-local canonical build arena ($OUT_CACHE/build-ws/slot-$b/{src,dd}) with .seed-files.json
  # mtime sync so llbuild reuses the build graph across before/after commits,
  # then APFS-clones Build/Products into an isolated per-key folder.
  build() {  # dir key scheme(OpenCode|OpenCodeApprovals) -> prints nothing
    local dir=$1 key=$2 scheme=$3 action=build
    [[ $scheme == OpenCodeApprovals ]] && action=build-for-testing
    local dd=$OUT_CACHE/dd/$key
    local k_lock=$OUT_CACHE/locks/dd-$key
    if [[ $key == path-* ]]; then
      dd=$OUT_CACHE/dd/${key}-run-$$
      run_temp_dds+=("$dd")
      k_lock=$OUT_CACHE/locks/dd-${key}-run-$$
    fi
    while ! mkdir $k_lock 2>/dev/null; do
      local bp=$(cat $k_lock/pid 2>/dev/null || true)
      [[ -n $bp ]] && ! kill -0 $bp 2>/dev/null && rm -rf $k_lock && continue
      sleep 1
    done
    print $$ > $k_lock/pid
    {
      local slot_b= b_lock=
      while [[ -z $slot_b ]]; do
        for cand_b in 1 2 3 4; do
          local cl=$OUT_CACHE/locks/build-slot-$cand_b
          if mkdir $cl 2>/dev/null; then
            print $$ > $cl/pid
            slot_b=$cand_b
            b_lock=$cl
            break
          fi
          local bp=$(cat $cl/pid 2>/dev/null || true)
          if [[ -n $bp ]] && ! kill -0 $bp 2>/dev/null; then
            rm -rf $cl
            if mkdir $cl 2>/dev/null; then
              print $$ > $cl/pid
              slot_b=$cand_b
              b_lock=$cl
              break
            fi
          fi
        done
        [[ -z $slot_b ]] && sleep 1
      done
      {
        local slot_ws=$OUT_CACHE/build-ws/slot-$slot_b
        local slot_src=$slot_ws/src
        local slot_dd=$slot_ws/dd
        mkdir -p $slot_ws && touch $slot_ws/.metadata_never_index 2>/dev/null || true
        seed_lab_slot_dd "$slot_dd"
        rm -rf "${slot_src}.tmp.$$" 2>/dev/null || true
        cp -cpR "$dir" "${slot_src}.tmp.$$"
        [[ -x "${slot_src}.tmp.$$/scripts/ensure-project.sh" ]] && (cd "${slot_src}.tmp.$$" && ./scripts/ensure-project.sh >/dev/null)
        if [[ -f $slot_dd/.seed-files.json ]]; then
          /usr/bin/python3 - "${slot_src}.tmp.$$" "$slot_dd/.seed-files.json" <<'PY' 2>/dev/null || true
import hashlib, json, os, sys, time
src, meta_path = sys.argv[1], sys.argv[2]
seed = json.load(open(meta_path))
max_seed_ns = max((v[1] for v in seed.values() if isinstance(v, list) and len(v) >= 2 and isinstance(v[1], int)), default=0)
now_ns = max(time.time_ns(), max_seed_ns + 1_000_000_000)
seed_dirs = {k[:-1]: v[1] for k, v in seed.items() if k.endswith("/") and isinstance(v, list) and len(v) >= 2 and v[0] == "dir"}
dir_list = []
dirty_dirs = set()
seen_files = set()
def mark_dirty(rel_path):
    d = os.path.dirname(rel_path)
    while d and d != ".":
        if d in dirty_dirs:
            break
        dirty_dirs.add(d)
        d = os.path.dirname(d)
for root, dirs, files in os.walk(src):
    dirs[:] = [d for d in dirs if d not in (".git", ".lab-output", ".lab-build", "DerivedData", "node_modules", "target")]
    rel_root = os.path.relpath(root, src)
    if rel_root != ".":
        dir_list.append((root, rel_root))
    for f in files:
        p = os.path.join(root, f)
        if os.path.islink(p) or not os.path.isfile(p): continue
        rel = os.path.relpath(p, src)
        seen_files.add(rel)
        try: h = hashlib.sha1(open(p, "rb").read()).hexdigest()
        except OSError: continue
        ent = seed.get(rel)
        if ent and ent[0] == h:
            target_ns = ent[1]
        else:
            target_ns = now_ns
            mark_dirty(rel)
        try: os.utime(p, ns=(target_ns, target_ns))
        except OSError: pass
for k in seed:
    if not k.endswith("/") and k not in seen_files:
        mark_dirty(k)
for root, rel_d in reversed(dir_list):
    try:
        if rel_d not in dirty_dirs and rel_d in seed_dirs:
            dns = seed_dirs[rel_d]
            os.utime(root, ns=(dns, dns))
        elif rel_d in dirty_dirs:
            os.utime(root, ns=(now_ns, now_ns))
    except OSError:
        pass
PY
        fi
        rm -rf "$slot_src" 2>/dev/null || true
        mv -f "${slot_src}.tmp.$$" "$slot_src"
        rm -f "$slot_dd/Build/Products"/.lab-build-hash-* "$slot_dd/Build/Products"/.build-hash-* "$slot_dd/Build/Products"/.xctestrun-hash-* 2>/dev/null || true
        [[ $action == build ]] && rm -f "$slot_dd/Build/Products"/*.xctestrun 2>/dev/null || rm -f "$slot_dd/Build/Products"/${scheme}_*.xctestrun 2>/dev/null || true
        local cas=${MAC_REMOTE_CAS:-${MAC_SIM_CAS_DIR:-$OUT_CACHE/cas.noindex}}
        mkdir -p $cas 2>/dev/null || true
        echo "lab-compare: $action $dir on build-slot-$slot_b (log: $OUT_CACHE/build-$key.log)" >&2
        env MAC_REMOTE_DD_SNAPSHOTS=0 \
          /usr/sbin/taskpolicy -c utility -d utility /usr/bin/nice -n 10 \
          xcodebuild $action -project $slot_src/OpenCode.xcodeproj -scheme $scheme -configuration Debug \
          -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
          -derivedDataPath $slot_dd -clonedSourcePackagesDirPath $slot_dd/SourcePackages \
          COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
          COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES \
          COMPILATION_CACHE_CAS_PATH=$cas COMPILATION_CACHE_LIMIT_SIZE=10G \
          SWIFT_ENABLE_PREFIX_MAPPING=YES SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
          CLANG_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
          "SWIFT_OTHER_PREFIX_MAPPINGS=$slot_dd=/^dd $slot_src=/^wt" "CLANG_OTHER_PREFIX_MAPPINGS=$slot_dd=/^dd $slot_src=/^wt" \
          -skipMacroValidation -skipPackagePluginValidation ${=${${lab_signed:-0}:#1}:+CODE_SIGNING_ALLOWED=NO} >$OUT_CACHE/build-$key.log 2>&1 \
          || { rm -f "$slot_dd/Build/Products"/${scheme}_*.xctestrun 2>/dev/null || true; tail -30 $OUT_CACHE/build-$key.log >&2; echo "lab-compare: build failed: $dir" >&2; exit 1 }
        /usr/bin/python3 - "$slot_src" "$slot_dd/.seed-files.json" "$slot_dd" <<'PY' 2>/dev/null || true
import hashlib, json, os, sqlite3, struct, sys
src, out, dd = sys.argv[1], sys.argv[2], sys.argv[3]
old_seed = {}
if os.path.isfile(out):
    try: old_seed = json.load(open(out))
    except Exception: old_seed = {}
db_mtimes = {}
db_path = os.path.join(dd, "Build/Intermediates.noindex/XCBuildData/build.db")
if os.path.isfile(db_path):
    try:
        con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=10.0)
        con.text_factory = bytes
        src_b = os.path.realpath(src).encode("utf-8") + b"/"
        for k, val in con.execute("""
            SELECT k.key, r.value FROM key_names k JOIN rule_results r ON r.key_id = k.id
            WHERE k.key LIKE X'4e2f25' AND length(r.value) >= 85
        """):
            p_b = k[1:]
            if p_b.startswith(src_b):
                rel = p_b[len(src_b):].rstrip(b"/").decode("utf-8", "surrogateescape")
                ints = struct.unpack("<10Q", val[5:85])
                db_mtimes[rel] = ints[4] * 1_000_000_000 + ints[5]
        con.close()
    except Exception: pass
meta = {}
for root, dirs, files in os.walk(src):
    dirs[:] = [d for d in dirs if d not in (".git", ".lab-output", ".lab-build", "DerivedData", "node_modules", "target")]
    rel_d = os.path.relpath(root, src)
    if rel_d != ".":
        try:
            dir_ns = os.lstat(root).st_mtime_ns
            db_dir_ns = db_mtimes.get(rel_d)
            if db_dir_ns is None or db_dir_ns == dir_ns:
                meta[rel_d + "/"] = ["dir", dir_ns]
            else:
                prev_d = old_seed.get(rel_d + "/")
                if isinstance(prev_d, list) and len(prev_d) >= 2 and prev_d[1] == db_dir_ns:
                    meta[rel_d + "/"] = prev_d
        except OSError: pass
    for f in files:
        p = os.path.join(root, f)
        if os.path.islink(p) or not os.path.isfile(p): continue
        rel = os.path.relpath(p, src)
        try:
            st = os.stat(p)
            h = hashlib.sha1(open(p, "rb").read()).hexdigest()
            db_ns = db_mtimes.get(rel)
            if db_ns is not None and db_ns != st.st_mtime_ns:
                prev = old_seed.get(rel)
                if isinstance(prev, list) and len(prev) >= 2 and prev[1] == db_ns:
                    meta[rel] = prev
            else:
                meta[rel] = [h, st.st_mtime_ns]
        except OSError: pass
json.dump(meta, open(out, "w"))
PY
        mkdir -p "$dd/Build" && touch "$dd/.metadata_never_index" "$dd/.hivemind-used" 2>/dev/null || true
        rm -rf "$dd/Build/.tmp-products-$$" 2>/dev/null || true
        cp -cpR "$slot_dd/Build/Products" "$dd/Build/.tmp-products-$$"
        rm -rf "$dd/Build/Products" 2>/dev/null || true
        mv -f "$dd/Build/.tmp-products-$$" "$dd/Build/Products"
        if [[ $key == path-* ]]; then
          rm -rf $OUT_CACHE/dd/$key && ln -s ${dd:t} $OUT_CACHE/dd/$key
        fi
      } always {
        [[ -n $b_lock && $(cat $b_lock/pid 2>/dev/null || true) == $$ ]] && rm -rf $b_lock || true
      }
    } always {
      [[ $(cat $k_lock/pid 2>/dev/null || true) == $$ ]] && rm -rf $k_lock || true
    }
  }
  build $tests_dir $tests_key OpenCodeApprovals
  tests_uitests_hash=$(uitests_hash_of $tests_dir)
  env_filtered=(${extra_env:#*_PORT=*})
  before_sig=$(print -r -- "before=$before_key test=$test scenario=$scenario appearance=$appearance uitests=$tests_uitests_hash env=${(j:,:)env_filtered}" | shasum | cut -c1-16)
  before_cache=$OUT_CACHE/before-cache/${before_key}-${slug}-${appearance}-${before_sig}
  record_before=1
  if (( single_side )); then
    record_before=0
  elif (( ! fresh_before )) && [[ $before_key != path-* && -s ${before_cache}.mov && -s ${before_cache}.lab-state.json && -s ${before_cache}.xcresult.json ]]; then
    if /usr/bin/python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("ok") is True and d.get("expected_test") == "OpenCodeUITests/" + sys.argv[2] else 1)' "${before_cache}.xcresult.json" "$test" 2>/dev/null; then
      record_before=0
    fi
  fi
  (( record_before )) && [[ $before_key != $tests_key ]] && build $before_dir $before_key OpenCode
  [[ $after_key == $tests_key ]] || build $after_dir $after_key OpenCode

  port=$(python3 -c 'import socket
for port in range(5950, 6000):
    with socket.socket() as s:
        try:
            s.bind(("127.0.0.1", port))
        except OSError:
            continue
        print(port)
        break')
  [[ -n $port ]] || { echo "lab-compare: no free port in 5950-5999" >&2; exit 1 }
  python3 $tests_dir/scripts/session-lab.py --port $port serve > $work/lab.log 2>&1 &
  lab_pid=$!
  for _ in {1..50}; do curl -sf http://127.0.0.1:$port/lab/state >/dev/null && break; sleep 0.1; done
  curl -sf http://127.0.0.1:$port/lab/state >/dev/null || { cat $work/lab.log >&2; exit 1 }

  port_2=
  typeset -p OUT_CACHE before_dir before_key after_dir after_key tests_dir tests_key \
    test scenario appearance port port_2 marker extra_env before_cache record_before single_side display_work lab_signed single_lease > $work/params.zsh
  rec_rc=0
  if (( single_lease )); then
    "$SELF" --record "$work" || rec_rc=$?
  else
    MAC_SIM_WHO=lab-compare-$name ~/bin/mac-sim-lease --wait 3600 -- "$SELF" --record "$work" || rec_rc=$?
  fi
  cleanup_record
  trap - EXIT
  if (( rec_rc != 0 )); then
    echo "lab-compare: test recording failed (exit $rec_rc); refusing to publish comparison videos" >&2
    exit $rec_rc
  fi
fi
cleanup_mirror_transients() {
  if (( single_lease )) && [[ -n ${MAC_REMOTE_TMP_MIRROR:-} && -n ${LEASE_OUT:-} && -d ${LEASE_OUT:-} ]]; then
    rm -f $work/*-segment-*.mp4(N) $work/*-aligned.mp4(N) $work/final*.mp4(N)
    mv -f $work/before.mov $work/after.mov "$LEASE_OUT/" 2>/dev/null || true
  fi
}
trap cleanup_mirror_transients EXIT
[[ -f $work/before.mov && -f $work/after.mov ]] || { echo "lab-compare: no recordings in $display_work" >&2; exit 1 }
# Each run publishes into its own immutable per-run directory ($out_base/runs/$name-$run_tag).
if [[ -e $out/$name.mp4 || -e $out/$name-run.json ]]; then
  echo "lab-compare: refusing to overwrite existing artifacts in $display_out" >&2
  exit 1
fi

for side in before after; do
  if [[ -f $work/$side.exit && $(<$work/$side.exit) != 0 ]]; then
    echo "lab-compare: $side test exited $(<$work/$side.exit) ($display_work/$side-test.log); refusing to publish" >&2
    exit 1
  fi
  if (( record )) || [[ -f $work/$side.xcresult.json ]]; then
    if [[ ! -f $work/$side.xcresult.json ]] || ! /usr/bin/python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("ok") is True and d.get("expected_test") == "OpenCodeUITests/" + sys.argv[2] else 1)' "$work/$side.xcresult.json" "$test" 2>/dev/null; then
      echo "lab-compare: $side xcresult verification failed for OpenCodeUITests/$test ($display_work/$side.xcresult.json); refusing to publish" >&2
      exit 1
    fi
  fi
done

# Per-frame colour statistics of a region, by pts. `-fflags +igndts`:
# simctl's movies carry broken dts, and ffmpeg's best-effort timestamps
# follow them (frames seem to go back in time) unless told to ignore them.
cat > $work/frames.py <<'PY'
import json, re, subprocess

def size(path):
    info = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "stream=width,height", "-of", "json", path]))["streams"][0]
    return info["width"], info["height"]

def stats(path, chain):
    """[(pts seconds, {"YAVG": …, "UAVG": …, "VAVG": …})] for each frame after `chain`."""
    output = subprocess.run(["ffmpeg", "-hide_banner", "-nostats", "-fflags", "+igndts", "-i", path,
        "-vf", f"{chain},signalstats,metadata=mode=print:file=-", "-fps_mode", "passthrough", "-f", "null", "-"],
        capture_output=True, text=True, check=True).stdout
    frames = []
    for line in output.splitlines():
        if m := re.search(r"pts_time:(-?[0-9.]+)", line):
            frames.append((float(m.group(1)), {}))
        elif frames and (m := re.search(r"lavfi\.signalstats\.(\w+)=(-?[0-9.]+)", line)):
            frames[-1][1][m.group(1)] = float(m.group(2))
    return frames

def crop(path, fx, fy, fw, fh):
    w, h = size(path)
    return f"crop={max(2, int(w * fw))}:{max(2, int(h * fh))}:{int(w * fx)}:{int(h * fy)}"

def colour(s):
    """m: the sync point's magenta; g: the end's green."""
    u, v = s["UAVG"], s["VAVG"]
    return "m" if u > 170 and v > 170 else "g" if u < 90 and v < 90 else ""
PY

# The marks of each recording, in seconds from its first frame: every sync
# point (the first frame of each magenta flash), the end (green), its length.
python3 - $work ${MARKER_PROBE[@]} <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
from frames import stats, crop, colour
work, probe = sys.argv[1], [float(x) for x in sys.argv[2:]]
for side in ("before", "after"):
    path = f"{work}/{side}.mov"
    frames = [(t, colour(s)) for t, s in stats(path, crop(path, *probe))]
    first = frames[0][0]
    syncs = [t - first for (t, c), (_, p) in zip(frames, [(None, "")] + frames) if c == "m" and p != "m"]
    end = next((t - first for t, c in frames if c == "g" and syncs and t - first > syncs[-1]), None)
    json.dump({"syncs": syncs, "end": end, "length": frames[-1][0] - first}, open(f"{work}/{side}-marks.json", "w"))
PY
for side in before after; do
  python3 -c "import json, sys; sys.exit(0 if json.load(open('$work/$side-marks.json'))['syncs'] else 1)" && continue
  echo "lab-compare: no sync marker in the $side recording ($display_work/$side.mov). Did the test call markSyncPoint(), and did the app launch through FixtureUITestCase.launch? See $display_work/$side-test.log" >&2
  exit 1
done

# The cut: one segment per sync point, from it to the next (the first starts
# --pre early, the last runs to the end mark plus --tail). Each segment is as
# long as the slower side's, in whole frames; the faster side holds its last
# frame, which is at rest because the test marks only with the app at rest.
# So every sync point, not just the first, lands on the same frame on both.
python3 - $work $pre $tail $FPS > $work/cut.txt <<'PY'
import json, math, sys
work, pre, tail, fps = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4])
marks = {side: json.load(open(f"{work}/{side}-marks.json")) for side in ("before", "after")}
counts = {side: len(m["syncs"]) for side, m in marks.items()}
if len(set(counts.values())) != 1:
    sys.exit(f"lab-compare: the sides marked different numbers of sync points ({counts}); see the test logs")
pre = math.floor(min(pre, *(m["syncs"][0] for m in marks.values())) * fps) / fps
missing = [side for side, m in marks.items() if m["end"] is None]
if missing:
    sys.exit(f"lab-compare: no markSyncEnd() in the {' and '.join(missing)} recording; the end can't be aligned")
for j in range(counts["before"]):
    spans = {}
    for side, m in marks.items():
        # A frame short of the next sync point: on the 60 fps grid its flash
        # could round into this segment, and the hold would repeat it.
        stop = m["syncs"][j + 1] - 1 / fps if j + 1 < len(m["syncs"]) else m["end"] + tail
        spans[side] = stop - m["syncs"][j] + (pre if j == 0 else 0)
    length = math.ceil(max(spans.values()) * fps) / fps
    for side, m in marks.items():
        print(side, j, f"{m['syncs'][j]:.6f}", f"{pre if j == 0 else 0:.6f}", f"{spans[side]:.6f}", f"{length:.6f}")
PY

# Aligned, full size, markers still showing. Each segment shifts the recording
# so its sync point lands exactly on a frame of the 60 fps grid (simctl records
# only frames that change; the grid repeats the frame held at each tick).
align_side() {
  local side=$1
  local fg=$(python3 - $work/cut.txt $side $FPS <<'PY'
import sys
cut_file, side, fps = sys.argv[1], sys.argv[2], int(sys.argv[3])
rows = [l.split() for l in open(cut_file) if l.split()[0] == side]
n = len(rows)
parts = []
if n > 1:
    parts.append("[0:v]split=%d%s" % (n, "".join(f"[s{j}]" for j in range(n))))
for row in rows:
    _, j_s, at_s, lead_s, keep_s, len_s = row
    j, at, lead, keep, length = int(j_s), float(at_s), float(lead_s), float(keep_s), float(len_s)
    src = f"[s{j}]" if n > 1 else "[0:v]"
    dst = f"[v{j}]" if n > 1 else "[vout]"
    parts.append(
        f"{src}setpts=PTS-STARTPTS+(600-{at})/TB,trim=end={600 - lead + keep + 0.1:.6f},"
        f"fps={fps},trim=start={600 - lead:.6f}:duration={keep:.6f},setpts=PTS-STARTPTS,"
        f"tpad=stop_mode=clone:stop_duration={length:.6f},trim=duration={length:.6f},setpts=PTS-STARTPTS{dst}"
    )
if n > 1:
    parts.append("".join(f"[v{j}]" for j in range(n)) + f"concat=n={n}:v=1:a=0[vout]")
print(";".join(parts))
PY
)
  if [[ ${LAB_COMPARE_X264:-0} != 1 ]] && ffmpeg -nostdin -hide_banner -loglevel error -y -fflags +igndts -i $work/$side.mov \
    -filter_complex "$fg" -map '[vout]' -an \
    -c:v h264_videotoolbox -profile:v high -q:v 75 -allow_sw 1 -pix_fmt yuv420p -r $FPS -fps_mode cfr -movflags +faststart \
    $work/$side-aligned.mp4 2>/dev/null; then
    return 0
  fi
  : > $work/$side-segments.txt
  while read s j at lead keep length; do
    [[ $s == $side ]] || continue
    ffmpeg -nostdin -hide_banner -loglevel error -y -fflags +igndts -i $work/$side.mov -an -vf "\
setpts=PTS-STARTPTS+(600-$at)/TB,trim=end=$(( 600 - lead + keep + 0.1 )),fps=$FPS,trim=start=$(( 600 - lead )):duration=$keep,setpts=PTS-STARTPTS,\
tpad=stop_mode=clone:stop_duration=$length,trim=duration=$length" \
      -c:v h264_videotoolbox -profile:v high -q:v 75 -allow_sw 1 -pix_fmt yuv420p -r $FPS $work/$side-segment-$j.mp4
    print -r -- "file '$work/$side-segment-$j.mp4'" >> $work/$side-segments.txt
  done < $work/cut.txt
  ffmpeg -hide_banner -loglevel error -y -f concat -safe 0 -i $work/$side-segments.txt -c copy $work/$side-aligned.mp4
}
align_side before &
pid_align_b=$!
align_side after &
pid_align_a=$!
wait $pid_align_b
wait $pid_align_a
length=$(python3 -c "import sys; rows=[l.split() for l in open('$work/cut.txt')]; print(sum(float(r[5]) for r in rows if r[0] == 'before'))")

# Evidence: the frame each aligned side shows every marker on (they must be
# the same), and how many ms after each the screen below the status bar first
# changes.
python3 - $work ${MARKER_PROBE[@]} $FPS > $work/sync.json <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
from frames import stats, crop, colour, size
work, probe, fps = sys.argv[1], [float(x) for x in sys.argv[2:6]], int(sys.argv[6])
report = {"fps": fps}
cut = [line.split() for line in open(f"{work}/cut.txt")]
for side in ("before", "after"):
    # The frames each segment's hold repeats: [where its own frames end, where the segment ends).
    holds, offset = [], 0.0
    for row in (r for r in cut if r[0] == side):
        keep, length = float(row[4]), float(row[5])
        holds.append((round((offset + keep) * fps), round((offset + length) * fps)))
        offset += length
    path = f"{work}/{side}-aligned.mp4"
    w, h = size(path)
    frames = [(round(t * fps), colour(s)) for t, s in stats(path, crop(path, *probe))]
    syncs = [n for (n, c), (_, p) in zip(frames, [(None, "")] + frames) if c == "m" and p != "m"]
    body = [(round(t * fps), s["YAVG"]) for t, s in stats(path, f"crop={w}:{int(h * 0.9)}:0:{int(h * 0.06)},tblend=all_mode=difference")]
    changes = [next((n for n, y in body if n > marker and y > 0.02), None) for marker in syncs]
    flashes = [n for (n, c), (_, p) in zip(frames, [(None, "")] + frames) if c and c != p]
    held = [n for n, c in frames if c and any(a <= n < b for a, b in holds)]
    report[side] = {"markerFrames": syncs,
                    # Must stay empty: a hold that repeats a flash.
                    "markersInHolds": held,
                    "firstChangeAfterMarkerMs": [None if c is None else round((c - m) * 1000 / fps) for m, c in zip(syncs, changes)],
                    # Where lab-compare paints the flashes out (0.1 s each, with margin).
                    "coverFrames": [[n - 1, n + round(fps * 0.2)] for n in flashes]}
b, a = report["before"]["markerFrames"], report["after"]["markerFrames"]
report["markerOffsetFrames"] = [y - x for x, y in zip(b, a)] if len(a) == len(b) else None
json.dump(report, sys.stdout, indent=2)
PY
aligned=$(python3 -c "import json; r=json.load(open('$work/sync.json')); o=r['markerOffsetFrames']; print(int(o is not None and all(x == 0 for x in o) and not r['before']['markersInHolds'] and not r['after']['markersInHolds']))")
marker_frame=$(python3 -c "import json; print(json.load(open('$work/sync.json'))['before']['markerFrames'][0])")

# The evidence, then the verdict, before any video exists: a comparison
# whose sync points don't line up is never written.
python3 - $work/sync.json $work/before.exit $work/after.exit <<'PY'
import json, os, sys
r = json.load(open(sys.argv[1]))
exits = [open(p).read().strip() if os.path.exists(p) else "?" for p in sys.argv[2:]]
for side, code in zip(("before", "after"), exits):
    s = r[side]
    ms = ", ".join("-" if x is None else f"{x} ms" for x in s["firstChangeAfterMarkerMs"])
    print(f"lab-compare: {side}: sync points on frames {s['markerFrames']}, first change after each {ms} (test exit {code})")
print(f"lab-compare: marker offsets {r['markerOffsetFrames']} frames; markers in holds: before {r['before']['markersInHolds']}, after {r['after']['markersInHolds']}")
PY
cp $work/sync.json $out/$name-sync.json
echo "lab-compare: $display_out/$name-sync.json"
if (( ! aligned )); then
  echo "lab-compare: the sync points don't land on the same frames, or a hold repeats a marker; no video written" >&2
  exit 1
fi

# Labels: small, light on the dark band (this ffmpeg has no drawtext).
cat > $work/label.swift <<'SWIFT'
import AppKit
// label.swift <text> <width> <height> <out.png>
let args = CommandLine.arguments
let text = args[1], width = Int(args[2])!, height = Int(args[3])!, out = args[4]
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor(white: 0.08, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: width, height: height).fill()
let string = NSAttributedString(string: text, attributes: [
  .font: NSFont.systemFont(ofSize: CGFloat(height) * 0.42, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.75)])
let size = string.size()
string.draw(at: NSPoint(x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
SWIFT
width=590 band=44 gap=16
xcrun swift $work/label.swift "Before" $width $band $work/before-label.png
xcrun swift $work/label.swift "After" $width $band $work/after-label.png
[[ -z $caption ]] || xcrun swift $work/label.swift "$caption" $(( width * 2 + gap )) 40 $work/caption.png

#Final products, built in the work folder and published only once they
# pass the check below. Phone-safe: constant 60 fps, h264 High, yuv420p,
# even dimensions, moov first, no audio. The marker is painted out.
read cw ch <<<"$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 $work/before-aligned.mp4 | tr , ' ')"
box="x=$(( int(cw * MARKER_COVER[1]) )):y=$(( int(ch * MARKER_COVER[2]) )):w=$(( int(cw * MARKER_COVER[3]) )):h=$(( int(ch * MARKER_COVER[4]) ))"
enc=(-c:v h264_videotoolbox -profile:v high -q:v 75 -allow_sw 1 -pix_fmt yuv420p -r $FPS -fps_mode cfr -movflags +faststart -an)
before_frames=$(python3 -c "import json; print('+'.join(f'between(n,{a},{b})' for a, b in json.load(open('$work/sync.json'))['before']['coverFrames']))")
after_frames=$(python3 -c "import json; print('+'.join(f'between(n,{a},{b})' for a, b in json.load(open('$work/sync.json'))['after']['coverFrames']))")
graph="[0:v]fps=$FPS,delogo=${box}:enable='$before_frames',scale=$width:-2:flags=lanczos,setsar=1,split=2[b_out][b_st];\
[1:v]fps=$FPS,delogo=${box}:enable='$after_frames',scale=$width:-2:flags=lanczos,setsar=1,split=2[a_out][a_st];\
[2:v]format=yuv420p[l0];[3:v]format=yuv420p[l1];[l0][b_st]vstack[a];[l1][a_st]vstack[b];\
[a]pad=iw+$gap:ih:0:0:color=0x141414[ap];[ap][b]hstack"
inputs=(-fflags +igndts -i $work/before-aligned.mp4 -fflags +igndts -i $work/after-aligned.mp4 -i $work/before-label.png -i $work/after-label.png)
if [[ -n $caption ]]; then
  graph="${graph}[s];[4:v]format=yuv420p[c];[s][c]vstack"
  inputs+=(-i $work/caption.png)
fi
if [[ -n $slow ]]; then
  graph="${graph},fps=$FPS,setsar=1,split=2[out][slow_in];[slow_in]setpts=$slow*PTS,fps=${FPS}[slow_out]"
else
  graph="${graph},fps=$FPS,setsar=1[out]"
fi
outputs=(-map '[b_out]' $enc $work/final-before.mp4 -map '[a_out]' $enc $work/final-after.mp4 -map '[out]' $enc $work/final.mp4)
products=(final.mp4:$name.mp4 final-before.mp4:$name-before.mp4 final-after.mp4:$name-after.mp4)
if [[ -n $slow ]]; then
  outputs+=(-map '[slow_out]' $enc $work/final-slow.mp4)
  products+=(final-slow.mp4:$name-slow${slow}x.mp4)
fi
ffmpeg -hide_banner -loglevel error -y $inputs -filter_complex "$graph" $outputs

# Every video must be what a phone plays: refuse to publish otherwise.
python3 - $FPS ${products%%:*} <<PY
import json, subprocess, sys
fps, names = sys.argv[1], sys.argv[2:]
bad = []
for name in names:
    path = "$work/" + name
    info = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-of", "json", path]))
    video = [s for s in info["streams"] if s["codec_type"] == "video"]
    audio = [s for s in info["streams"] if s["codec_type"] == "audio"]
    v = video[0] if video else {}
    head = open(path, "rb").read(1 << 20)
    problems = [what for what, ok in [
        ("one video stream", len(video) == 1), ("no audio", not audio),
        ("h264 High", v.get("codec_name") == "h264" and v.get("profile") == "High"),
        ("yuv420p", v.get("pix_fmt") == "yuv420p"),
        ("even dimensions", v.get("width", 1) % 2 == 0 and v.get("height", 1) % 2 == 0),
        (f"constant {fps} fps", v.get("r_frame_rate") == f"{fps}/1" and v.get("avg_frame_rate") == f"{fps}/1"),
        ("faststart", b"moov" in head and (b"mdat" not in head or head.index(b"moov") < head.index(b"mdat"))),
    ] if not ok]
    if problems:
        bad.append(f"{name}: not {', '.join(problems)} (r_frame_rate {v.get('r_frame_rate')}, avg {v.get('avg_frame_rate')}, profile {v.get('profile')})")
if bad:
    sys.exit("lab-compare: refusing to publish:\n  " + "\n  ".join(bad))
PY
for product in $products; do
  mv $work/${product%%:*} $out/${product#*:}
  echo "lab-compare: $display_out/${product#*:}"
done
mp4=$out/$name.mp4

# The frames around the first sync point, before above after, unpainted: the
# magenta column must be the same on both rows.
first=$(( marker_frame - 2 ))
ffmpeg -hide_banner -loglevel error -y -i $work/before-aligned.mp4 -i $work/after-aligned.mp4 -filter_complex "\
[0:v]select='between(n,$first,$(( first + 5 )))',scale=220:-2,tile=6x1:padding=6:color=0x141414[a];\
[1:v]select='between(n,$first,$(( first + 5 )))',scale=220:-2,tile=6x1:padding=6:color=0x141414[b];\
[a][b]vstack=inputs=2" -frames:v 1 $out/$name-sync.png
echo "lab-compare: $display_out/$name-sync.png"
if (( sheet )); then
  png=$out/$name-sheet.png
  frames=$(( int(length / 2) ))
  columns=5
  ffmpeg -hide_banner -loglevel error -y -i $mp4 \
    -vf "fps=1/2:round=down,scale=440:-2,tile=${columns}x$(( (frames + columns - 1) / columns )):padding=8:color=white" \
    -frames:v 1 $png
  echo "lab-compare: $display_out/$name-sheet.png"
fi
/usr/bin/python3 - "$out/$name-run.json" "${run_tag:-local}" "$name" <<'PY'
import json, sys
out_path, r_id, name = sys.argv[1:4]
json.dump({"run_id": r_id, "name": name, "status": "passed"}, open(out_path, "w"), sort_keys=True)
PY
