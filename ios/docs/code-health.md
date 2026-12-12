# Code health

Which Swift files a simplify or review pass has covered, and how much each has changed since.
Each pass leaves one JSON record on the `code-health` branch of `anomalyco/opencode-ios`. That branch
holds only records and is never deployed, so recording a pass never goes through main, the release
train or TestFlight. Its README is the latest rendered report.

## Running a pass

```sh
bun scripts/code-health.ts pass start <area>     # e.g. voice, or tuning,diagnostics
# simplify or review, run the printed test command, commit
bun scripts/code-health.ts pass finish [--unchecked <path>…] [--finding "<text>"]… [--resolved "<text>"]… [--notes "<text>"]
```

- **Agents never write a record by hand.** `pass start` and `pass finish` produce it, and `finish` refuses
  to publish one the validator rejects.
- `pass start` takes the scope from [`scripts/code-health-areas.json`](../scripts/code-health-areas.json).
  It marks as skipped every file that open branches are editing: unshipped commits on the remote's
  branches and on this clone's other worktrees, plus their uncommitted edits, active in the last 2 days
  (`--days`). Don't edit skipped files. It records `$OPENCODE_SESSION_ID` as the owner and prints the
  test command: `test-tier.sh area <area>` when `TestPlans/tiers.json` has an area of that name, otherwise
  `changed`, never the nearest-sounding area. `--kind review` records a review, and `--model` names the model.
- `pass finish` needs your edits committed. It marks files changed from `git diff <base> HEAD`. Everything else
  in scope counts as clean, because a pass reads its whole scope; name any file you didn't read with
  `--unchecked`. It then pushes the record to the `code-health` branch, retrying if it loses a race.
- **One owner per pass.** The owner is `$OPENCODE_SESSION_ID` (outside OpenCode, set `CODE_HEALTH_OWNER` to a
  name unique to you); without either, both commands refuse. A second `pass start` in the same worktree refuses,
  and other worktrees' open passes count as open work. `pass finish` refuses unless you are the owner. Use
  `--take-over` only when the owner is gone; the record notes it. `pass start <area> --take-over` replaces an
  abandoned pass.

## Importing hand-written records

Records used to be committed by hand under `docs/code-health/passes/` on main. `correct-check` now rejects
that folder, so a branch still carrying one gets parked. Move its records over, then delete the folder there:

```sh
git fetch anomaly
bun scripts/code-health.ts import <branch or ref or file>…   # --dry-run lists what it would add
```

From main's tip `import` takes every record; from a branch only the ones it adds or edits, since the rest it
inherited from main; from an older commit already on main nothing. It normalizes each record to the schema below
(object findings become text, extra keys and misfiled skip reasons fold into `notes`, directory scopes get a
trailing `/`), validates it, and publishes it. A record already on the branch is skipped, matched on date, kind,
area, files, findings and resolved, so it's safe to run more than once and in either order. A recorded head that
isn't on the source is kept with its `headPatch` if this clone has it, so the report finds the train's copy.

## The record

```json
{"date":"2026-10-23","kind":"simplify","area":"voice","model":"gemini-4-argon","owner":"ses_…",
 "base":"<sha>","head":"<sha>","headPatch":"<patch id>","scope":["OpenCode/Voice/"],
 "files":{"OpenCode/Voice/Foo.swift":"changed","OpenCode/Voice/Bar.swift":"clean","OpenCode/Voice/Baz.swift":"skipped"},
 "skipped":[{"path":"OpenCode/Voice/Baz.swift","reason":"open branch fix/x"}],
 "findings":["short follow-ups worth doing later"],"resolved":[],"notes":""}
```

`findings` stay open until a later pass lists the same text under `resolved`. The release train
cherry-picks, so a pass's `head` usually lands on main under another sha. The report anchors a pass
on `head` if it's on main, then on the main commit with the same `headPatch`, then on `base`.

## Reading it

```sh
bun scripts/code-health.ts report [--json]   # per-area rollup, never-covered and stalest files, open findings
bun scripts/code-health.ts check             # validate every record
bun scripts/code-health.ts render            # publish the report as the branch's README
```

Run these on main. They fetch the branch first. A record that fails validation is listed and skipped, and
never stops the report. A file is **covered** by the last pass that marked it `changed` or `clean`. It's
**stale** once more than 30% of its lines, or 200 or more lines, have changed since that pass's anchor,
**fresh** otherwise, and **never covered** if no pass has read it.
