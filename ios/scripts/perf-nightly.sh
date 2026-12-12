#!/bin/zsh
# The daily performance pass (docs/performance.md, "Tracking it daily"): the
# newest anomaly/main in its own worktree, `perf-run.sh --smooth` pinned to the
# mini (so every run lands in one history partition), recorded to the history,
# the dashboard regenerated and served, then the regressions over threshold.
# With it, the streaming Markdown parse cost per delta (`perf-run.sh --parse`).
# Not part of any release gate. Exit 0 when nothing regressed, 1 when
# something did, 2 when the run itself failed or came back incomplete.
#
#   scripts/perf-nightly.sh                  # main, --smooth, mini
#   scripts/perf-nightly.sh --ref <sha>      # another commit
#   scripts/perf-nightly.sh --no-smooth      # the load suites alone (about 27 min instead of 50)
#   PERF_WORKER=ios-devbox scripts/perf-nightly.sh   # another worker (its own partition); never pro
set -uo pipefail
self=${0:A}
repo=${self:h:h}
ref=anomaly/main smooth=(--smooth) worker=${PERF_WORKER:-mini}
while (( $# )); do
  case $1 in
    --ref) ref=$2; shift ;;
    --no-smooth) smooth=() ;;
    -h|--help) sed -n '2,14p' "$self" | sed 's/^# \{0,1\}//'; exit 64 ;;
    *) print -u2 "perf-nightly: unknown argument $1"; exit 64 ;;
  esac
  shift
done
[[ $worker == pro ]] && { print -u2 "perf-nightly: never the Pro"; exit 64; }

hist=${PERF_HISTORY:-$HOME/code/home/loops/opencode-ios-perf/history.jsonl}
dash=${PERF_DASHBOARD_DIR:-$HOME/code/home/loops/opencode-ios-perf/dashboard}
# One reusable worktree, detached at the commit under test, so the run
# measures exactly that tree and never anyone's uncommitted work.
wt=${PERF_NIGHTLY_WORKTREE:-$HOME/code/open-source/opencode-ios-perf-nightly}
git -C "$repo" fetch -q anomaly main || { print -u2 "perf-nightly: couldn't fetch anomaly"; exit 2; }
sha=$(git -C "$repo" rev-parse --verify "$ref^{commit}") || { print -u2 "perf-nightly: unknown ref $ref"; exit 2; }
if [[ -d $wt ]]; then
  git -C "$wt" checkout -q --detach "$sha" || exit 2
  git -C "$wt" clean -qfd -e .lab-output
else
  git -C "$repo" worktree add -q --detach "$wt" "$sha" || exit 2
fi
print "perf-nightly: $(git -C "$wt" log -1 --format='%h %s' "$sha") on $worker"

cd "$wt"
# Older harnesses run unpinned, and an unpinned job can land on Kit's Pro.
grep -q PERF_WORKER scripts/perf-run.sh \
  || { print -u2 "perf-nightly: $sha's perf-run.sh can't pin a worker; measure a commit with perf/tracking (OC-484) in it"; exit 2; }
# perf-run records into the history itself and prints the full table.
label=${ref#anomaly/}
[[ $label == $sha* ]] && label=detached
# The streaming Markdown parse cost, where the commit under test has it.
parse=()
grep -q -- '--parse)' scripts/perf-run.sh && parse=(--parse)
PERF_HISTORY=$hist PERF_WORKER=$worker scripts/perf-run.sh $smooth $parse --branch "$label"
run_rc=$?

"$repo/scripts/perf-report.py" html --history "$hist" --out "$dash/index.html"
url=$("$repo/scripts/perf-dashboard-serve.sh")
print "perf-nightly: dashboard $url"

"$repo/scripts/perf-report.py" regressions --history "$hist"
flag_rc=$?
newest_complete=$(python3 -c 'import json, sys; lines = open(sys.argv[1]).read().splitlines(); print(int(bool(lines) and json.loads(lines[-1]).get("complete", False)))' "$hist")
if (( run_rc != 0 )) || [[ $newest_complete != 1 ]]; then
  print -u2 "perf-nightly: the run failed or was incomplete (perf-run exit $run_rc); see $wt/.lab-output/perf/"
  exit 2
fi
exit $flag_rc
