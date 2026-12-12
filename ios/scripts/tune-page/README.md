# Mac tuning page dependency

The deployed page uses the knobs commit in `knobs-revision.txt`, published on
`kitlangton/knobs` as `oc341-preset-perf`. It includes `onSetBatch` and preset
rendering fixes. Later knobs UI work is not part of this deployment.

`package.json` keeps the existing sibling-checkout development dependency. Before
building the page, build that exact knobs revision in a separate worktree and
point `scripts/tune-page/node_modules/knobs` at it. Do not move a shared or dirty
knobs checkout. `bun install` can replace the link: verify it afterward. Calling
`ln -s` over an existing directory creates a link *inside* it; move the installed
directory aside first.

For deployment, copy that build's `package.json` and `dist/` to an immutable,
revision-named dependency directory, link the page to it, and restart its
lightweight server. No knobs build is needed on the Pro. Keep
`~/.cache/opencode-tune/` and the server's captures directory intact.

Measure with `scripts/bench-tune-run.sh` and summarize the Chrome input tasks with
`python3 scripts/bench-tune-analyze.py <result-directory>`. A whole observation
window's task total includes the animations; it is not a single-frame latency.
