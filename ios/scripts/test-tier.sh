#!/bin/zsh
# Run a test tier (TestPlans/README.md). Inside a simulator lease or a worker,
# which sets SIM_UDID and SIM_DD:
#
#   mac-sim-lease -- scripts/test-tier.sh smoke             # unit tests (OpenCodeTests) by default; add --ui for UI Smoke
#   mac-sim-lease -- scripts/test-tier.sh smoke --random-order
#   mac-sim-lease -- scripts/test-tier.sh smoke --seed 42   # replay a seeded random-order unit run
#   mac-sim-lease -- scripts/test-tier.sh area composer     # unit tests (OpenCodeTests) by default; add --ui for area UI plan
#   mac-sim-lease -- scripts/test-tier.sh changed           # unit tests (OpenCodeTests) by default; add --ui for touched UI plans
#   hivemind run --transparent -- scripts/test-tier.sh full --ui [--shard] [--motion]
#   hivemind run --transparent -- scripts/test-tier.sh motion [motion-audit.sh flags]
#   hivemind run --transparent -- scripts/test-tier.sh tests SessionLabTests/testX [Class/testY …] [--repeat 5]
#                                                           # named UI tests with their fixtures (nightly triage)
#
#   scripts/test-tier.sh list <smoke|full|motion|AREA>      # what a tier runs (no lease)
#   scripts/test-tier.sh areas [BASE]                       # the areas a diff touches (no lease)
#
# Areas: transcript, composer, drawer, voice, media, settings.
# By default, `smoke`, `area`, and `changed` run unit tests (`OpenCodeTests`) only
# and skip `OpenCodeUITests`. Pass `--ui` (or `OPENCODE_ALLOW_UI_TESTS=1`) to run
# `OpenCodeUITests` plans, and `--shard` (or `OPENCODE_ALLOW_UI_SHARDS=1`) to allow
# multi-simulator UI test sharding on remote workers. `--unit` adds unit tests to
# `area --ui`; `--no-unit` drops them when `--ui` is set.
# `--keep-going` runs tests after a failing correctness preflight; the run still fails.
#
# Each UI plan runs with its own session lab, gauntlet and approval fixtures on
# free ports. Result bundles land in $LEASE_OUT when set, else .lab-output/tiers/.
set -uo pipefail
self=${0:A}
cd "${self:h:h}"

plans() { python3 scripts/test-plans.py "$@"; }
plan_name() { print -r -- ${(C)1}; }
usage() { sed -n '2,24p' "$self" | sed 's/^# \{0,1\}//'; exit 64; }

(( $# )) || usage
tier="" unit=default motion=0 areas="" dry_run=0 keep_going=0 repeat=1
allow_ui=${OPENCODE_ALLOW_UI_TESTS:-0}
shard_ui=${OPENCODE_ALLOW_UI_SHARDS:-0}
random_order=${OPENCODE_TEST_RANDOM_ORDER:-0}
test_seed=${OPENCODE_TEST_SEED:-}
rest=()
while (( $# )); do
  if [[ $tier == motion && $1 != --dry-run ]]; then
    rest+=("$1")
    shift
    continue
  fi
  case $1 in
    --unit) unit=1 ;;
    --no-unit) unit=0 ;;
    --ui) allow_ui=1 ;;
    --no-ui) allow_ui=0 ;;
    --shard) shard_ui=1 ;;
    --no-shard) shard_ui=0 ;;
    --random-order) random_order=1 ;;
    --no-random-order) random_order=0; test_seed="" ;;
    --seed)
      (( $# >= 2 )) || { print -u2 "test-tier: --seed requires a numeric seed"; exit 64; }
      test_seed=$2; random_order=1; shift ;;
    --seed=*)
      test_seed=${1#--seed=}; random_order=1 ;;
    --repeat)
      [[ ${2:-} == <1-> ]] || { print -u2 "test-tier: --repeat requires a count"; exit 64; }
      repeat=$2; shift ;;
    --dry-run) dry_run=1 ;;
    --keep-going) keep_going=1 ;;
    --motion) motion=1 ;;
    -h|--help) usage ;;
    *)
      if [[ -z $tier ]]; then
        tier=$1
      elif [[ $tier == area && -z $areas ]]; then
        areas=$1
      else
        rest+=("$1")
      fi ;;
  esac
  shift
done

scripts/ensure-project.sh >/dev/null || exit $?

case $tier in
  list)
    (( ${#rest} )) || usage
    p=$(plan_name ${rest[1]})
    [[ $p == Unit ]] && { print "OpenCodeTests (every unit test)"; exit 0; }
    plans --list $p | sed 's#^#OpenCodeUITests/#'; exit ${pipestatus[1]} ;;
  areas) plans --changed ${rest[@]}; exit $? ;;
  motion)
    if (( dry_run )); then
      print "test-tier: dry-run tier=motion cmd='scripts/motion-audit.sh ${rest[*]}'"
      exit 0
    fi
    exec scripts/motion-audit.sh ${rest[@]} ;;
  smoke|area|changed|full|unit|tests) ;;
  *) usage ;;
esac

typeset -a ui_plans=() skipped_ui_plans=()
case $tier in
  smoke)
    if [[ $allow_ui == 1 ]]; then
      ui_plans=(Smoke)
    else
      skipped_ui_plans=(Smoke)
    fi
    [[ $unit == default ]] && unit=1 ;;
  unit) unit=1 ;;
  tests)
    # Naming the tests is the opt-in; the All plan holds every UI test.
    (( ${#rest} )) || { print -u2 "test-tier: name the UI tests (SessionLabTests/testX)"; exit 64; }
    ui_plans=(All)
    [[ $unit == default ]] && unit=0 ;;
  full)
    if [[ $allow_ui != 1 ]]; then
      print -u2 "test-tier: refusing to launch Full OpenCodeUITests sweep without --ui (or OPENCODE_ALLOW_UI_TESTS=1)"
      exit 64
    fi
    ui_plans=(Full)
    [[ $unit == default ]] && unit=1 ;;
  area)
    [[ -n $areas ]] || { print -u2 "test-tier: name an area (transcript, composer, drawer, voice, media, settings)"; exit 64; }
    typeset -a area_plans=()
    for a in ${(s:,:)areas}; do area_plans+=($(plan_name $a)); done
    for p in $area_plans; do [[ -f TestPlans/$p.xctestplan ]] || { print -u2 "test-tier: no plan TestPlans/$p.xctestplan"; exit 64; }; done
    if [[ $allow_ui == 1 ]]; then
      ui_plans=("${area_plans[@]}")
      [[ $unit == 1 ]] || unit=0
    else
      skipped_ui_plans=("${area_plans[@]}")
      [[ $unit == default ]] && unit=1
    fi ;;
  changed)
    touched=(${(f)"$(plans --changed ${rest[@]})"})
    print "test-tier: this change touches: ${touched:-nothing mapped}"
    typeset -a changed_plans=(Smoke)
    if (( ${touched[(Ie)full]} )); then
      print "test-tier: shared plumbing changed; keeping changed tier bounded (run 'scripts/test-tier.sh full --ui' explicitly if a full UI sweep is needed)"
    fi
    for a in $touched; do [[ $a == (motion|full) ]] || changed_plans+=($(plan_name $a)); done
    (( ${touched[(Ie)motion]} )) && print "test-tier: motion paths changed; at ship time run: scripts/test-tier.sh motion"
    if [[ $allow_ui == 1 ]]; then
      ui_plans=("${changed_plans[@]}")
    else
      skipped_ui_plans=("${changed_plans[@]}")
    fi
    [[ $unit == default ]] && unit=1 ;;
esac
for p in $ui_plans $skipped_ui_plans; do [[ -f TestPlans/$p.xctestplan ]] || { print -u2 "test-tier: no plan TestPlans/$p.xctestplan"; exit 64; }; done

if (( ${#skipped_ui_plans} )); then
  print "test-tier: skipping OpenCodeUITests (${(j:, :)skipped_ui_plans}); running OpenCodeTests only by default (pass --ui or OPENCODE_ALLOW_UI_TESTS=1 to include UI tests)"
fi
if (( ! unit && ! ${#ui_plans} && ! motion )); then
  print -u2 "test-tier: nothing to run (OpenCodeUITests are gated off by default; pass --ui or OPENCODE_ALLOW_UI_TESTS=1, or omit --no-unit)"
  exit 64
fi

if [[ -n $test_seed ]]; then
  random_order=1
fi
if [[ $random_order == 1 && -z $test_seed ]]; then
  test_seed=$(python3 -c 'import secrets; print(secrets.randbits(63))')
fi
if [[ -n $test_seed && $test_seed != <-> ]]; then
  print -u2 "test-tier: seed must be a non-negative integer (got '$test_seed')"
  exit 64
fi
if [[ -n $test_seed ]]; then
  export OPENCODE_TEST_SEED=$test_seed
  export TEST_RUNNER_OPENCODE_TEST_SEED=$test_seed
fi

# Never silently fan out multi-shard OpenCodeUITests sweeps across worker simulator slots
# unless --shard or OPENCODE_ALLOW_UI_SHARDS=1 was explicitly requested.
if [[ $shard_ui == 1 ]]; then
  export MAC_REMOTE_SHARD_UITESTS=1
else
  export MAC_REMOTE_SHARD_UITESTS=0
fi

python3 scripts/merge-driver.py install >/dev/null 2>&1 || true
python3 scripts/correct-check.py
preflight_status=$?
if (( preflight_status )); then
  (( keep_going )) || exit $preflight_status
  print -u2 "test-tier: correctness preflight failed ($preflight_status); continuing tests, final status remains failed"
fi

if (( dry_run )); then
  print "test-tier: dry-run tier=$tier unit=$unit ui_plans=(${(j: :)ui_plans}) skipped_ui_plans=(${(j: :)skipped_ui_plans}) allow_ui=$allow_ui shard_ui=$shard_ui MAC_REMOTE_SHARD_UITESTS=$MAC_REMOTE_SHARD_UITESTS random_order=$random_order seed=${test_seed:-none} motion=$motion"
  exit $preflight_status
fi

: "${SIM_UDID:?run inside mac-sim-lease or hivemind run}"
: "${SIM_DD:?run inside mac-sim-lease or hivemind run}"
out=${LEASE_OUT:-$PWD/.lab-output/tiers}
mkdir -p "$out"

typeset -A took
status_all=$preflight_status
started=$SECONDS
xcb=(-project OpenCode.xcodeproj -destination "id=$SIM_UDID" -derivedDataPath "$SIM_DD")
# Sharded runs write each shard's lines to its own log, so the job's output can
# go quiet for longer than a worker's stall limit (20 minutes): say we're alive.
heartbeat() { local since=$EPOCHSECONDS; while sleep 240; do print "test-tier: still running $1 ($(( EPOCHSECONDS - since )) s)"; done }
# Killing the heartbeat subshell alone leaves its `sleep 240` holding the output
# pipe, so the job only returns when that sleep ends: kill the child first.
stop_heartbeat() { [[ -n ${beat:-} ]] || return 0; pkill -P $beat 2>/dev/null; kill $beat 2>/dev/null; beat= }
zmodload zsh/datetime
summarize() { grep --line-buffered -E "Test Case .*(passed|failed|skipped)|error:|Executed|mac-remote: (shard|sharding)|\*\* TEST" | grep --line-buffered -v "^$" }

if [[ $unit == 1 ]]; then
  t=$SECONDS
  if [[ -n $test_seed ]]; then
    print "test-tier: unit tests (scheme OpenCode, plan Unit, -skip-testing:OpenCodeUITests, random-order seed=$test_seed; reproduce with: scripts/test-tier.sh unit --seed $test_seed)"
  else
    print "test-tier: unit tests (scheme OpenCode, plan Unit, -skip-testing:OpenCodeUITests)"
  fi
  # Serial, as remote workers' wrappers run it: in parallel the timing and
  # window tests interleave on the main actor and dozens fail.
  xcodebuild test "${xcb[@]}" -scheme OpenCode -testPlan Unit -skip-testing:OpenCodeUITests -parallel-testing-enabled NO -resultBundlePath "$out/unit-$$.xcresult" 2>&1 \
    | grep --line-buffered -E "error:|failed|Test run with|\*\* TEST" | grep --line-buffered -v "^$"
  rc=${pipestatus[1]}; (( rc )) && status_all=$rc
  print "test-tier: unit exit $rc"  # scripts/quarantine.py: unit failures always block
  took[unit]=$(( SECONDS - t ))
fi

if (( ${#ui_plans} )); then
  free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
  wait_http() { for _ in {1..80}; do [[ $(curl -s -o /dev/null -m 1 -w '%{http_code}' "$1" 2>/dev/null) != 000 ]] && return 0; sleep 0.1; done; print -u2 "test-tier: fixture $1 didn't start"; return 1; }
  fixtures=()
  trap 'stop_heartbeat; kill ${fixtures[@]} 2>/dev/null' EXIT
  lab_port=$(free_port) gauntlet_port=$(free_port) approval_port=$(free_port)
  python3 scripts/session-lab.py --port $lab_port serve > "$out/session-lab.log" 2>&1 & fixtures+=($!)
  python3 scripts/gauntlet-fixture.py --port $gauntlet_port serve > "$out/gauntlet.log" 2>&1 & fixtures+=($!)
  python3 scripts/approval-fixture.py --port $approval_port > "$out/approval.log" 2>&1 & fixtures+=($!)
  # GauntletTests/testMeasureHeavySessionOpen uses its own fixture on 4122.
  if (( ${ui_plans[(Ie)Full]} )) && ! lsof -nP -iTCP:4122 -sTCP:LISTEN > /dev/null 2>&1; then
    python3 scripts/gauntlet-fixture.py --port 4122 serve > "$out/gauntlet-4122.log" 2>&1 & fixtures+=($!)
  fi
  wait_http http://127.0.0.1:$lab_port/lab/state && wait_http http://127.0.0.1:$gauntlet_port/ \
    && wait_http http://127.0.0.1:$approval_port/fixture/state || exit 70
  export TEST_RUNNER_SESSION_LAB_PORT=$lab_port TEST_RUNNER_GAUNTLET_PORT=$gauntlet_port
  export TEST_RUNNER_APPROVAL_FIXTURE_URL=http://127.0.0.1:$approval_port
  iterations=()
  (( repeat > 1 )) && iterations=(-test-iterations $repeat)

  for plan in $ui_plans; do
    t=$SECONDS
    if [[ $tier == tests ]]; then
      tests=(${rest[@]#OpenCodeUITests/})
    else
      tests=(${(f)"$(plans --list $plan)"}) || exit 64
    fi
    print "test-tier: $plan (${#tests} entries)"
    xcodebuild build-for-testing "${xcb[@]}" -scheme OpenCodeApprovals -testPlan $plan -quiet \
      || { print "test-tier: build-for-testing failed $plan"; status_all=65; continue; }
    # The approval fixture is shared, so its tests stay together on one
    # simulator; everything else may shard (four or more -only-testing flags).
    shared=() rest_tests=()
    for t_id in $tests; do
      if [[ $t_id == ApprovalFlowTests* ]]; then shared+=(-only-testing:OpenCodeUITests/$t_id); else rest_tests+=(-only-testing:OpenCodeUITests/$t_id); fi
    done
    for group in rest_tests shared; do
      flags=(${(P)group})
      (( ${#flags} )) || continue
      heartbeat $plan & beat=$!
      xcodebuild test-without-building "${xcb[@]}" -scheme OpenCodeApprovals -testPlan $plan \
        -parallel-testing-enabled NO -resultBundlePath "$out/${plan:l}-$group-$$.xcresult" \
        ${iterations[@]} $flags 2>&1 | summarize
      rc=${pipestatus[1]}; (( rc )) && status_all=$rc
      stop_heartbeat
    done
    took[$plan]=$(( SECONDS - t ))
  done
fi

if (( motion )); then
  t=$SECONDS
  heartbeat motion & beat=$!
  scripts/motion-audit.sh; rc=$?; stop_heartbeat; (( rc )) && status_all=$rc
  took[motion]=$(( SECONDS - t ))
fi

for k in ${(k)took}; do print "test-tier: $k took ${took[$k]} s"; done
print "test-tier: $tier finished in $(( SECONDS - started )) s, exit $status_all (result bundles in $out)"
exit $status_all
