#!/bin/zsh
# Run xcodebuild tests for the current checkout on the shared macOS devbox.
#
#   scripts/devbox-test.sh                         # unit tests (scheme OpenCode, OpenCodeTests)
#   scripts/devbox-test.sh --lab -- -scheme OpenCodeApprovals -only-testing:OpenCodeUITests/VoiceCallTests
#   scripts/devbox-test.sh --name choppy -- -scheme OpenCode -only-testing:OpenCodeTests/VoiceAudioTests
#   scripts/devbox-test.sh --keep …                # leave the task's DerivedData on the devbox
#   scripts/devbox-test.sh --lab --fixture 'bun scripts/live-lab.ts --port $FIXTURE_PORT' \
#     --env 'TEST_RUNNER_LIVE_URL=ws://127.0.0.1:$FIXTURE_PORT' -- -scheme OpenCodeApprovals …
#
# Ships HEAD plus uncommitted changes to tracked files (untracked files are not
# sent) into a fresh task directory, then holds a devbox-slot build lease and a
# pooled simulator lease while testing. --lab starts scripts/session-lab.py on
# the devbox for UI tests. --fixture runs a command from the checkout on the
# devbox for the duration of the test, and --env exports NAME=VALUE to xcodebuild
# (TEST_RUNNER_* reaches the tests); both may use $FIXTURE_PORT, a port unique
# to the leased simulator. The log and result bundle are copied back to
# $TMPDIR/opencode/devbox/<task>/.
#
# Each task's DerivedData (dd, several GB) is deleted after the run, once its
# results are copied back; --keep leaves it. The task folder stays (sources, logs and
# result bundle, a few MB) so a failed copy can be fetched again. The devbox is
# Ryan's: this script touches nothing on it beyond its own task folder.
#
# The devbox runs Xcode 26.6 (Swift 6.3, iOS 26.5 SDK): the remote copy drops
# the ComposableArchitecture2Deprecations trait, which crashes that Xcode during
# package planning. Code that needs the iOS 27 SDK stays behind
# `#if compiler(>=6.4)`. Set OPENCODE_DEVBOX to an ssh destination (default:
# the `ios-devbox` alias from ~/.ssh/config).
set -euo pipefail

HOST=${OPENCODE_DEVBOX:-ios-devbox}
ROOT=${0:A:h:h}
lab=0 keep=0 name=${USER} fixture= envs=()
while [[ $# -gt 0 && $1 != -- ]]; do
  case $1 in
    --lab) lab=1; shift ;;
    --keep) keep=1; shift ;;
    --name) name=$2; shift 2 ;;
    --fixture) fixture=$2; shift 2 ;;
    --env) envs+=("$2"); shift 2 ;;
    *) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
  esac
done
[[ ${1:-} == -- ]] && shift
(( $# )) || set -- -scheme OpenCode -only-testing:OpenCodeTests

# Runs on the devbox. `drop TASK` deletes this run's own dd, unless a lease or
# process still names the task.
CLEAN=$(cat <<'CLEAN'
set -u
mode=${1:-} arg=${2:-}
root=$HOME/kit-tasks
[[ -n $HOME && -d $root ]] || exit 0
busy="$(devbox-slot status 2>/dev/null)
$(ps -axww -o command= 2>/dev/null)"
running() { [[ $busy == *"kit-tasks/$1/"* || $busy == *"kit-tasks/$1 "* || $busy == *"kit-tasks/$1" ]]; }
free_disk() { echo "devbox: $1 $(df -h / | awk 'NR == 2 { print $4 " free of " $2 }')"; }
case $mode in
  drop)
    [[ -n $arg && $arg != */* && $arg != .* ]] || exit 64
    dd="$root/$arg/dd"
    if running "$arg"; then echo "devbox: $arg is still running; leaving its dd"
    elif [[ -d $dd ]]; then rm -rf -- "$dd" && echo "devbox: deleted $arg/dd"
    fi
    free_disk "after cleanup:" ;;
  *) exit 64 ;;
esac
CLEAN
)
clean() { ssh "$HOST" /bin/zsh -s -- "$@" <<< "$CLEAN"; }

cd "$ROOT"

base=$(git rev-parse HEAD)
snapshot=$(git stash create)
snapshot=${snapshot:-$base}
task="$name-${snapshot[1,7]}-$(date +%s)"
[[ $name =~ '^[A-Za-z0-9._-]+$' ]] || { echo "devbox: --name may only use letters, digits, '.', '_' and '-'"; exit 64; }
remote="kit-tasks/$task"
local_out=${TMPDIR:-/tmp}/opencode/devbox/$task
mkdir -p "$local_out"

echo "devbox: $task (base ${base[1,7]}, snapshot ${snapshot[1,7]})"
ssh "$HOST" "mkdir -p $remote/src && printf '%s\n' 'base=$base' 'snapshot=$snapshot' > $remote/REVISION"
git archive --format=tar "$snapshot" | ssh "$HOST" "tar -x -C $remote/src"

# Arguments travel as a quoted file so they survive both shells intact.
print -r -- "${(q)@}" | ssh "$HOST" "cat > $remote/args"
ssh "$HOST" "cat > $remote/run.sh && chmod +x $remote/run.sh" <<'RUN'
#!/bin/zsh
# Runs inside the build and simulator leases; SIM_UDID comes from the sim lease.
set -u
cd ${0:A:h}
eval "args=($(<args))"
cd src
pids=()
# Fixtures may run their server as a child of the shell that started them.
trap 'for pid in $pids; do pkill -P $pid 2>/dev/null; done; kill $pids 2>/dev/null' EXIT
trap 'exit 130' INT TERM HUP
export FIXTURE_PORT=$((4130 + ${SIM_NAME#pool-}))
if [[ -f ../env ]]; then
  while IFS= read -r line; do export "${(e)line}"; done < ../env
fi
if [[ -f ../fixture ]]; then
  zsh -c "$(<../fixture)" > ../fixture.log 2>&1 &
  pids+=($!)
  sleep 2
  kill -0 $pids[-1] 2>/dev/null || { echo "fixture failed to start (see fixture.log)"; exit 1; }
fi
if [[ -f ../lab ]]; then
  port=$((4180 + ${SIM_NAME#pool-}))
  python3 scripts/session-lab.py --port $port serve > ../lab.log 2>&1 &
  pids+=($!)
  export TEST_RUNNER_SESSION_LAB_PORT=$port
  sleep 2
  kill -0 $pids[-1] 2>/dev/null || { echo "session lab failed to start (see lab.log)"; exit 1; }
fi
echo "simulator: $SIM_NAME $SIM_UDID"
dd_abs=${${0:A:h}/dd:A}
src_abs=${PWD:A}
cas_dir=$HOME/kit-remote.noindex/cas
mkdir -p "$cas_dir" 2>/dev/null || true
perl -e 'alarm 3000; exec @ARGV' xcodebuild test -project OpenCode.xcodeproj \
  -destination "id=$SIM_UDID" -derivedDataPath ../dd -parallel-testing-enabled NO \
  -skipMacroValidation -skipPackagePluginValidation -resultBundlePath ../result.xcresult \
  COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
  COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES \
  "COMPILATION_CACHE_CAS_PATH=$cas_dir" COMPILATION_CACHE_LIMIT_SIZE=10G \
  SWIFT_ENABLE_PREFIX_MAPPING=YES SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
  CLANG_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
  "SWIFT_OTHER_PREFIX_MAPPINGS=$dd_abs=/^dd $src_abs=/^wt" \
  "CLANG_OTHER_PREFIX_MAPPINGS=$dd_abs=/^dd $src_abs=/^wt" \
  "${args[@]}" > ../test.log 2>&1
RUN
(( lab )) && ssh "$HOST" "touch $remote/lab"
[[ -n $fixture ]] && print -r -- "$fixture" | ssh "$HOST" "cat > $remote/fixture"
(( $#envs )) && print -rl -- $envs | ssh "$HOST" "cat > $remote/env"

# Seed SourcePackages via APFS clonefile (cp -cpR) from ~/kit-remote.noindex/spm-seed/SourcePackages
# so cold tasks don't re-clone 2.5 GB of SwiftPM repositories.
ssh "$HOST" "cd $remote/src && ( [[ ! -x ./scripts/ensure-project.sh ]] || ./scripts/ensure-project.sh >/dev/null ) \
  && /usr/bin/perl -0pi -e 's/\n\t+traits = \(\n\t+ComposableArchitecture2Deprecations,\n\t+\);//' OpenCode.xcodeproj/project.pbxproj \
  && if [[ ! -d ../dd/SourcePackages && -d \$HOME/kit-remote.noindex/spm-seed/SourcePackages ]]; then
       mkdir -p ../dd && cp -cpR \$HOME/kit-remote.noindex/spm-seed/SourcePackages ../dd/SourcePackages &&
       /usr/bin/python3 - ../dd/SourcePackages <<'PY' 2>/dev/null || true
import glob, os, re, sys
spm = os.path.realpath(sys.argv[1])
pat = re.compile(r'/Users/[^/\s\"]+/(?:(?:mac|kit)-remote\.noindex/(?:dd/[^/\s\"]+|slot-ws/[^/\s\"]+/dd|dd-seed/[^/\s\"]+/[^/\s\"]+|spm-seed)|lanes/\d+/dd\.noindex)/SourcePackages')
for f in [os.path.join(spm, 'workspace-state.json')] + glob.glob(os.path.join(spm, 'checkouts/*/.git/objects/info/alternates')) + glob.glob(os.path.join(spm, 'checkouts/*/.git/config')):
    if not os.path.isfile(f): continue
    try:
        txt = open(f, 'r', encoding='utf-8', errors='replace').read()
        new_txt = pat.sub(spm, txt)
        if new_txt != txt:
            os.chmod(f, 0o644)
            open(f, 'w', encoding='utf-8').write(new_txt)
    except OSError: pass
PY
     fi \
  && for try in 1 2 3; do perl -e 'alarm 900; exec @ARGV' xcodebuild -resolvePackageDependencies -project OpenCode.xcodeproj -scheme OpenCode \
  -derivedDataPath ../dd -skipMacroValidation -skipPackagePluginValidation >> ../resolve.log 2>&1 && exit 0; done; exit 1" \
  && rc=0 || rc=$?

if (( rc == 0 )); then
  set +e
  ssh "$HOST" "DEVBOX_SLOT_WHO=$name devbox-slot build -- env -u DEVBOX_SLOT_INNER -u DEVBOX_SLOT_ID -u DEVBOX_SLOT_TOKEN devbox-slot sim -- $remote/run.sh"
  rc=$?
  set -e
else
  echo "devbox: package resolution failed (see resolve.log)"
fi

ssh "$HOST" "cd $remote && tar -cz \$(ls -d test.log resolve.log result.xcresult lab.log fixture.log 2>/dev/null)" | tar -xz -C "$local_out" || true
# Exit 255 is a dropped connection: the job may still be running there.
if (( keep )); then
  echo "devbox: --keep: leaving $remote/dd"
elif (( rc == 255 )); then
  echo "devbox: connection lost; leaving $remote/dd"
else
  clean drop "$task" || echo "devbox: couldn't delete $remote/dd"
fi
grep -E "error:|Test run with|Executed [0-9]+ tests|recorded an issue|TEST (SUCCEEDED|FAILED)" "$local_out/test.log" 2>/dev/null | sort -u | tail -20 || true
echo "devbox: exit $rc; log and result bundle in $local_out"
exit $rc
