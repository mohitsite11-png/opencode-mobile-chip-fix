# Where the time goes (2026-10-19)

Ranked by how much a person feels it. Numbers come from two full
`perf-run.sh --smooth` runs on 2026-10-19: **run 1** on main `5b28613f`, and
**run 2** on `perf/tracking`. Run 2 is main plus PERF-only hooks and the new
drawer, typing and send scenarios, so its app code otherwise matches run 1.
Both ran on the mini's iPhone 17 Pro Max simulator, iOS 27.0, Release + PERF,
harness 3, smooth harness 2, and both are in
`~/code/home/loops/opencode-ios-perf/history.jsonl`.

The trend compares with the Oct 16 runs in the same partition: `7763a2f7` for
load times and `a2a58da0` for smoothness. Values are medians unless noted. Ranges
mean run 1–run 2. The dashboard has every metric:
https://studio.taila8e7c7.ts.net:4369/.

**Read the trends with care.** Both runs shared the mini with up to five other
build jobs. Run 2 recorded a load average of 105 → 86 on 14 cores, and its
smoothness medians moved by up to 3× against run 1 (`stream.loopback.max_stall`
was 245 in run 1 and 82 in run 2). We don't know the load during the Oct 16
runs. A trend counts as real here only when both runs agree. The nightly
pass builds the 7-run baseline that the regression flags need.

| # | What | Today | Trend vs Oct 16 | Points at |
| --- | --- | --- | --- | --- |
| 1 | **Switching sessions on a flaky link** (`smooth.switch.flapping`, 10 switches while every connection drops 3 s in 10) | 211–272 ms/s of hitches; max stall 199–494 ms; 60 stalls over 50 ms per iteration; in run 1 one switch to the long session stalled 680–1,646 ms seven times | worse in both runs (119 ms/s, max 146 ms) | each reconnect's snapshot is reconciled and applied to the open transcript again: `SessionFeature+Refresh.swift` `acceptWindow` → `TranscriptListViewController.applySnapshot`/`apply`; the long session (597 messages) costs most |
| 2 | **Drawer scroll at a heavy user's scale** (`smooth.drawer.loopback`, new: about 60 sessions over 8 projects, 4 streaming, 12 flings) | 288 ms/s; 35 stalls over 50 ms per iteration; max 145 ms | new, no history | row bodies and the header backdrop re-evaluate during the scroll and on every stream event: `HomeView+Drawer.swift` `sessionDrawer` rows, `DrawerBackdrops.swift`, `DrawerPeek.swift` timestamps. OC-480 is fixing this |
| 3 | **Chrome while a reply streams** (`smooth.chrome.loopback`) | 155–189 ms/s; composer expand stalls 388–555 ms, model picker open 275–309 ms, drawer open up to 643 ms (run 1) | flat to better (178 ms/s; max 378 ms) | expanding the composer over the streaming long session: `SessionView+Composer.swift` `composerPresentation`/`ComposerLayout`, `ComposerMorph.swift`; the new picker sheet in `Composer/ModelPicker/` (OC-469); the drawer opening in `HomeView+Drawer.swift` |
| 4 | **Cold launch to the first timeline** (`cold.*.cold_first_timeline`, process start → REST-backed rows) | 4,125–4,328 ms on loopback, 4,457–4,498 ms on cellular; about 2.6 s before `OpenCodeApp.init`, 1.5–1.8 s after; `lab.cold_launch_rtt0` 732–761 ms; XCTest app launch 3,517–4,147 ms | worse in both runs: loopback +10–16% (3,733), lab launch +24–29% (592), flagged | the time after init grew from 1.4 s: `OpenCodeApp.store` → `AppFeature` launch path. The 2.6 s before init is dyld and static initialisation of the binary and its packages |
| 5 | **Composer typing** (`smooth.typing.loopback`, new: 240 characters over the long session) | keystroke → frame 16 ms median, 54 ms p90 (n 53); 236 ms/s of hitches; max stall 180 ms | new | `ComposerTextInput.swift` `textViewDidChange` → `parent.text` binding → a `SessionView` re-render per keystroke, plus `autocompleteBridge.sync`. XCUITest's `typeText` adds its own accessibility work in the app, so the hitch ratio overstates it; keystroke latency is the cleaner number |
| 6 | **History paging in a long session** (`long.*`) | older page 75–90 ms on loopback, 3,076–3,240 ms on cellular; all 597 messages in 109 s of scrolling | page apply worse in both runs (56 ms), +29% to the oldest (85 s); cellular flat | `SessionFeature+History.swift` (older page applied) → the transcript prepending rows in `TranscriptListViewController.applySnapshot` |
| 7 | **Session switch** (`switch.loopback`) | rows on screen 37–38 ms, fresh 215–228 ms, complete 473–481 ms | fresh worse in both runs (157 ms, +37–45%, flagged); rows +10 ms; complete +6% | the REST window reconciling: `SessionFeature+Refresh.swift` `acceptWindow` → transcript `apply`. About 250 ms of "complete" is the card's spring |
| 8 | **Send while browsing** (`smooth.send.loopback`, new: Send as a steer from 3 screens up while streaming) | 74 ms/s; max stall 175 ms (284 ms at the tap); 1 motion finding (a snap) per launch | new | the glide to the end and the reply landing: `TranscriptScrollBehavior.swift`, `TranscriptListViewController`. OC-481 owns the blackout fix |
| 9 | Reconnect mid-history (`smooth.reconnect.outage`) | 28 ms/s; max 71 ms; nothing on screen moved | worse in both runs (10.7 ms/s) | the fresh snapshot apply after the outage: `SessionFeature+Refresh.swift` |
| 10 | **Streaming** (`smooth.stream.*`, about 33 deltas/s) | 35–49 ms/s on loopback, 32–33 on cellular; max stall 82–245 ms; delta batch → frame 9 ms median, 19 ms p90 (n 123) | flat on run 2 (34 ms/s); run 1's 245 ms stall didn't repeat | it keeps up with the stream. The cost is tail Markdown re-layout: `TranscriptListViewController.applyInPlaceTailAssistantMarkdown`, `MarkdownBlockView.swift` |
| 11 | Transcript fling while pages load (`smooth.fling.cellular`) | 24–26 ms/s; max 86–91 ms | flat (24 ms/s) | older pages landing mid-fling |
| 12 | Memory | 68 MB footprint with 9 sessions; 69 MB peak while switching | +6% (64 MB) | not a bottleneck |

Improved since Oct 16: outage recovery to fresh is 1,007–1,385 ms (was
4,577 ms), and cellular recovery is 2,692–2,950 ms (was 4,630 ms). The OC-369
stream retry cap did that.

## What to do with it

- Rows 1, 6, 7 and 9 share one path: reconciling and applying a REST window to
  the open transcript. Profile that apply on the long session before anything
  else (`TranscriptBenchmarkTests` already reaches it).
- Row 2 is OC-480. Row 3's composer expansion has been the worst single stall
  since Oct 16.
- Row 4: cold launch grew in both runs. Bisect `AppFeature`'s launch path
  between `7763a2f7` and `5b28613f` once a quiet nightly run confirms it.

## Coverage

Every row above is a scenario in `scripts/perf-run.sh --smooth`, which runs
daily through `scripts/perf-nightly.sh` (docs/performance.md, "Tracking it
daily"). The drawer, typing and send scenarios, plus the `keystroke` and
`delta_batch` latencies, started on 2026-10-19. They can't flag regressions
until they have 7 runs.
