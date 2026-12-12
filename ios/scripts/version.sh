#!/bin/sh
# Prints the app version for a commit (default HEAD), derived from git history
# so every commit on main has its own version without a committed version file.
#
# From the baseline (BASE_COMMIT is BASE_VERSION), each first-parent commit:
#   - bumps major when its message marks a breaking change ("type!:" or
#     "BREAKING CHANGE"),
#   - bumps minor when it changes MINOR_LINES or more lines (generated and
#     lock files don't count),
#   - bumps patch otherwise.
# Commits before the baseline keep BASE_VERSION.
set -eu

BASE_COMMIT=6b2a21d
BASE_VERSION=0.528.0
MINOR_LINES=400

target=${1:-HEAD}
cd "$(dirname "$0")/.."

if ! git merge-base --is-ancestor "$BASE_COMMIT" "$target" 2>/dev/null; then
  echo "$BASE_VERSION"
  exit 0
fi

# One git pass instead of a git log and a git diff per commit (about 1 s instead of
# about 60 s). Each commit prints its message between markers that carry its own
# hash (a message can't contain its own commit's hash, so it can't fake a marker),
# then its numstat against the first parent, with the excluded files filtered by git
# before rename detection, as the per-commit `git diff` did. --full-history --sparse
# keeps commits whose whole diff is excluded; log.showRoot=false counts a parentless
# commit as zero lines. Capturing the output first makes a git failure fail the
# script instead of printing a baseline version.
history=$(git -c log.showRoot=false log --reverse --first-parent --full-history \
    --diff-merges=first-parent --numstat --format='@@C@@ %H%n%B%n@@E@@ %H' \
    "$BASE_COMMIT..$target" -- . \
    ':(exclude)*.pbxproj' ':(exclude)*.resolved' ':(exclude)*.lock' ':(exclude)*.lockb' ':(exclude)**/bun.lock')

printf '%s\n' "$history" | awk -v base="$BASE_VERSION" -v minor_lines="$MINOR_LINES" '
BEGIN { split(base, v, "."); major = v[1]; minor = v[2]; patch = v[3] }
function bump() {
  if (!started) return
  if (breaking) { major++; minor = 0; patch = 0 }
  else if (lines >= minor_lines) { minor++; patch = 0 }
  else { patch++ }
}
!in_message && /^@@C@@ [0-9a-f]+$/ {
  bump(); started = 1; in_message = 1; first = 1; breaking = 0; lines = 0
  end_marker = "@@E@@ " substr($0, 7)
  next
}
in_message && $0 == end_marker { in_message = 0; next }
in_message {
  if (first && $0 ~ /^[a-z]+(\([^)]*\))?!:/) breaking = 1
  if ($0 ~ /BREAKING CHANGE/) breaking = 1
  first = 0
  next
}
$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { lines += $1 + $2 }
END { bump(); print major "." minor "." patch }'
