# Performance baseline

## Cold-launch presentation (OC-525)

`LaunchBloomController` now skips its cover when cached rows or home are ready.
Waiting launches keep the system launch screen's plain `LaunchBackground` and cut to
content when it's ready (`launch.fade.duration`, default 0). The old 620 ms radial blur,
the wireframe wait and the synchronous `drawHierarchy` snapshot are removed.

`scripts/capture-cold-launch.py <name>` runs inside a HiveMind session-lab lease
after building/installing the app. It captures cached and 1.8 s delayed-network cold
process launches, recording command timestamps, uncropped simulator video and lab
marks. `launch_content_ready` and
`launch_bloom_done` separate content readiness from cover removal; existing
`perf_cold_first_timeline` still means the first REST-backed frame.

`scripts/render-launch-proof.py <before> <after> <output>` reads actual VFR
frame timestamps, aligns the first system-launch transition and produces normal,
4× slow and 6×2 frame-strip comparisons. Its JSON records per-frame logo bounds,
text edge energy (a sharpness signal, not an inferred blur radius) and error
against settled content. Run on a render worker with Pillow and ffmpeg.

## Transcript cache prefetch at launch (2026-11-09)

`OpenCodeApp.init` calls `TranscriptCachePersistence.prefetch()`, which reads and
decodes `transcript-snapshots.json` (up to 16 sessions, 4 MB) on a background
queue while UIKit connects the scene, about 100 ms of main-thread work on the
simulator before the store exists. The store's first `load` takes that result,
waiting if the read is still running. The cold-storage invariant holds: a write or
removal discards the prefetch first, a prefetch that read nothing (a missing or
still-protected file) is never used, and only the first `load` is served from it.
`TranscriptCachePersistenceTests` covers each case.

Measured on adams-maxi (iPhone 17 Pro Max simulator, Release + PERF), interleaved
against `112b615c`, 2 runs per side, n=5 launches per metric (7 for XCTest), medians:

| Metric | Before (2 runs) | After (2 runs) |
| --- | --- | --- |
| `app_launch` → `app_store_ready`, cached / loopback / cellular | 107, 71 / 105, 82 / 69, 71 | 37, 38 / 48, 58 / 35, 35 |
| `lab.cold_launch_rtt180` | 603, 603 | 574, 574 |
| `lab.cold_launch_rtt500` | 598, 605 | 566, 571 |
| `xctest…testRememberedLaunch.duration_applaunch` | 2,481, 2,489 | 2,467, 2,468 |
| `lab.cold_launch_rtt0` | 900, 607 | 619, 588 |
| `cold.loopback.cold_first_timeline` `sinceInitMs` | 1,581, 1,435 | 1,589, 1,698 |
| `cold.cellular.cold_first_timeline` `sinceInitMs` | 1,339, 1,350 | 1,342, 1,319 |

Cached launches gain about 30 ms. The uncached `cold.*` metrics, which decode the
cache but don't show it, stay inside run-to-run noise. On the simulator about
15 of the 24 ms that the decode took on the main thread were Swift conformance
lookups, which a phone's dyld caches make cheaper; the rest scales with the
cache's size, which on a phone in daily use is near the 4 MB cap.

Tried and dropped: sending the open read from `SessionFeature`'s `.task`
without concatenating it behind the dictation hand-off. The read started about
400 ms sooner, but its response still waited for the main thread to finish the
first frame's layout, so `refresh_end(open)` landed at the same time (loopback
716 → 690 ms after `.task`, cellular 783 → 793) and no first-timeline metric moved.

## REST sync reconciliation (2026-10-20)

Audit findings 1, 7, and 10 were reverified at `ad7ada89` before changes:
`SessionFeature+Refresh.swift:247–268,324–326`,
`SessionFeature+Stream.swift:26–49,191–195`, and
`SessionFeature+History.swift:114–137`. The unchanged-page case now returns
the existing buffer, targeted equal spans skip mutation, history overlap uses
one ID index and linked insertion pass, and content batches only move the
watchdog's inactivity deadline.

`hivemind run --worker mini --fetch -- scripts/sync-benchmark.sh --targeted`
runs the focused guards, existing session regressions, and CPU benchmarks.
The benchmark uses one warmup and seven samples, reporting median/MAD/min/max
and checksums. These are **Debug CPU milliseconds per 100 operations**, not
frame latency or end-to-end network timing. Both runs used the M4 Pro mini,
iOS 27 simulator, and identical fixtures (30 fetched rows; 30 interior gaps
among 30 overlapping anchors for paging).

| Loaded rows | Unchanged window before → after | Equal message before → after | Overlapping page before → after |
| --- | --- | --- | --- |
| 40 | 2.524 → 1.142 | 4.117 → 2.411 | 37.515 → 6.522 |
| 600 | 45.551 → 6.402 | 28.137 → 9.914 | 388.666 → 40.783 |
| 6,000 | 451.487 → 57.892 | 256.349 → 80.947 | 3,677.860 → 366.634 |

Baseline: `95376fa6`, run `20261020-005836-54804` (production code unchanged).
After: run `20261020-012224-6228`; all existing session tests passed, and its
new timer test exposed an unmocked first-frame hydration in the fixture. The
fixture now starts after first render; the corrected timer test passed in
`20261020-013125-23967`. In 60 seconds with 601 batches it recorded one cadence
generation and five sleeper starts through the first idle refresh. Before,
every batch constructed a cancelling watchdog effect. Synchronous effect
construction alone did not improve: 28.897 → 30.212 ms per 1,000 batches; that
benchmark does not execute the effects or count task cancellation.

Guards: zero `items` observation notifications and identical buffer storage
for unchanged snapshots; exactly `loaded + page` ID reads and 12,960
reverse-scan equivalence cases for history merging; injected-clock sleeper
counts and the exact inactivity deadline for the watchdog. `correct-check.py`
rejects `.cancellable` and direct sleeper creation in `contentBatch` cases.
This CPU measurement makes no redraw claim.

Verification: one smoke run (`20261020-013437-28764`) reported 2,795 passed,
17 skipped, and one failure: a carried draft with timers disabled unnecessarily
advanced the watchdog generation. The reset now checks timer policy, and the
exact failing `NewSessionDraftTests.keepsIdentityMovesAdvanceVisitAndRunTask`
passed in `20261020-014101-39665`. Smoke was not repeated. The normal unit test
isolation and network guards remained enabled throughout.

## Image retention and covered scopes (audit #8, #9)

Audit #6's deferred launch restoration was dropped after review: it allowed a
refresh to overwrite unrestored disk entries, lost opening baselines, and exposed
an empty first frame. Launch production code is restored to `ad7ada89`; no launch
speedup is claimed. A cold-storage guard checks that rows and New
baselines exist at construction, and the first accepted refresh preserves other
sessions and servers on disk.

Markdown and attachment images share `DecodedImageCache`'s **48 MiB hard retained
pixel limit**, measured as `CGImage.bytesPerRow × height`. LRU eviction happens
before insertion, and oversized originals are not cached. Keys are SHA-256 digests,
not retained data URLs; data URLs have the same 25 MiB input bound as network images.
Attachment rows cache eagerly decoded ImageIO thumbnails (≤ 1,600 px long edge, short
edge kept ≥ 800 px; a 5K screenshot is 5.8 MB instead of 59 MB, which never fit) under
`thumb:` keys; Markdown originals decode off the main actor. Original resolution remains
available to the viewer (which opens on the thumbnail and swaps in the original decoded
off the main actor) and export. `MediaDecodeTests` counts it. The budget covers
cache retention, not images still held by visible rows/viewers or transient decoding.
Application memory warnings purge every retained entry and reset byte accounting.

Run `scripts/perf-run.sh --only cache --worker mini` through launchd for the targeted
Debug component measurements and guards. Output: `.lab-output/perf-cache/tests.log`,
`PERF_IMAGES` and `PERF_SCOPE`. These component measurements do not enter the
Release baseline history. `DecodedImageCacheTests` guards the shared budget,
eviction, oversized entries, memory-warning purge, and original export dimensions.
`correct-check.py` rejects uncosted image caches (existing fixed-size icon/map
caches are explicitly excepted).

On the mini (iOS 27 simulator), a production scope behind a hidden ancestor drew
61 times in the visible second, 7 in the first covered second and **54 in the next
covered second**, with `isPaused=false`. `SessionView` now supplies `isCovered`
through the `dotScopeCovered` environment to `DotScopeMetalView`. The Metal view
also observes ancestor layers' hidden/opacity properties, so browser pages and
Catch Up pause it without an explicit SwiftUI update. Settings and What’s New
cover Home without UIKit hiding it; `DotScopeMTKView` reads `ScreenCoveredTrait`
(registered for its changes), so Catch Up's drift field and any scope beneath stop
drawing at rest under Settings and resume as it leaves
(`DrawerPerfGateTests.metalFieldsStopBeneathSettings`). Unhiding requests a still
frame under Reduce Motion. Removal pauses it; a draw guard precedes simulation
and semaphore work. Integration tests use the production page stack and Catch Up
container, without manually setting scope coverage. Call audio is untouched.

Measured before/after on the mini, Debug, iOS 27 (Oct 20): covered/settled
scope callbacks **7/54 → 0/0** per one-second window (visible **61** in both).
Eight 2048-square image inputs total **128 MiB** of decoded pixels; retained cache
cost plateaus at **48 MiB**. These are component timings/costs, not app RSS or
whole-launch latency. HiveMind runs: baseline `20261020-005928-56682`, settled
scope baseline `20261020-010534-68173`, after `20261020-011230-82446`, and smoke
`20261020-012001-344` (result `unit-88050.xcresult`).

A renderer whose frame holds until its state changes reports `isSettled`
(`DotScopeMetalRenderer`): the scope then pauses like a still one and a state
change draws on demand, waking the display link only if that frame moves. The
onboarding's full-screen `SignalFieldRenderer` settles within a second of each
phase (not while scan rings travel); `SignalFieldTests` counts zero draws at rest.

Review-fix verification at `373bdba3`, on mini under one-shot launchd jobs:

- Targeted run `20261020-015021-53094`: **33 tests passed**, including the cold-storage
  first-refresh/baseline guard, memory-warning purge, and both moving/still browser
  and Catch Up cases. The ancestor-only measurement reports visible **61**, covered
  **0**, settled **0** callbacks per second, with the display link paused while hidden.
- Smoke `20261020-015445-59752`, `unit-97012.xcresult`: passed; Swift Testing reports
  **2,817 tests, eight known issues**. The result receipt reports **2,796 passed,
  zero failed, 16 skipped**. `correct-check.py`, structure lint, shell syntax, and
  `git diff --check` also passed. Both launchd registrations were removed.
- The targeted runner rejects zero-test runs. Full logs are retained at
  `~/code/home/artifacts/perf-review-{check,smoke}.{log,err}`.

## New Messages Divider while streaming away (OC-486)

A live `.contentBatch` no longer scans for an own prompt (live events never add
one; the refresh path still checks), and while away it rebuilds the current
turn's entries only when a delta adds a row: an unchanged mark and a span already
folded into a group (`SessionFeature.State.newMessagesFolded`) skip the
rebuild. The fold holds only across text and tool-input deltas
(`NewMessagesFold.keepsShapes`); a tool's name or status change (a question
answered joins the transcript) or a read rebuilds once. `NewMessagesTests.streamingWhileAwayReadsNoTurnPerDelta` counts the
items read (DEBUG `NewMessagesMark.Tally`): one read when the mark lands, none
per delta after.

Measured on the mini (Debug, iOS 27 simulator, Oct 25), 1,000 away batches
(200 new tools, four deltas each) on 400 earlier turns plus a 300-tool turn:
**1,504 → 828 ms** with a trailing reply and **1,438 → 897 ms** folded, the
whole `SessionFeature` reduce. A settled Live Activity run with its preview
shown also skips its sync on every fast stream action.

## A streamed batch costs the window, not the session (perf round 4)

TCA copies the state for every action, so a streamed batch's write into
`items` always copies the array's buffer; what mustn't follow is comparing
every row. `SessionFeature.State.itemsRevision` names the rows above the last:
`items`'s `didSet` mints a new one on any change, and `replaceItem(at:with:)`
(every live text and tool update) keeps it when it only rewrites the last row.
`SessionTranscriptView.ProjectionCache` keys on it, so a batch compares no row
above the tail; without a revision (tests) it compares the rows. Time stamps
read only IDs and rebuild when one changes or the minute turns (the second
while the last prompt has no time), not per batch or per second. The window's
edge (`retainRenderedWindowStart`, `browsingStartIndex`) is looked for outward
from where the window's size puts it (`index(ofItemID:near:)`), not from row 0.

Writes that change nothing are skipped, since TCA's `_modify` tells readers a
property changed whether or not it did: a reasoning batch (`workingRun`,
`refresh`), an empty request or inbox poll (the `requestDock` setters and
`pruneChangesNothing`; an empty inbox with nothing queued returns before
reading a row), a repeated view receipt, and a settlement's re-read of an
unchanged session (`familySessions`). `TranscriptStreamWorkTests` counts it on
6,000 rows: at most two rows read per batch (before, about 12,000 per reply
batch), no window or stamp rebuild across 80 batches, stamps once a minute, and
no redraw for reasoning, empty polls or unchanged reads. A new row still
rebuilds the stamps over every loaded row, once per row.

## Scrawl startup (OC-492)

Scrawl shows its recording strip during startup rather than waiting for microphone
permission, audio-session activation and encoder setup. Send and Discard are buffered
until capture starts; drawing and touch timestamps are retained on the movie clock.
Writer creation and pixel-pool allocation run off main in parallel with audio startup.
UIKit frame capture remains on main. Audio-session start/restore operations share a
serial queue, so a cancelled recorder cannot restore over its replacement.

Scrawl microphone restarts remove the previous tap before reading the input format,
reject zero-rate/channel input, and let AVFAudio choose the current hardware format
when installing the replacement. `MicrophoneEngine` converts Objective-C AVFAudio
exceptions to failures and removes partial taps; Swift `catch` alone cannot do this.
Cancelled captures and active interruptions cannot restart, and media resets during
an interruption defer engine replacement until it ends. Stale configuration-change
callbacks from replaced engines are ignored. The host logs only operation names and
numeric failure codes through `AppLog.app` via `microphoneFailureObserver`.
`ScrawlMicrophoneTests` injects hardware failures without accessing a microphone.

A potential three-finger trigger prepares a transparent, noninteractive hosting view.
Mounting the strip during the hold prepares its SwiftUI/glass layout before recognition.
It starts no audio,
capture or permission request, runs no launch warm-up, and expires after two seconds
if the hold is abandoned. The existing 500 ms recognition threshold is unchanged.

With `OPENCODE_PERF_SIGNPOSTS=1` (or lab marks enabled), `Scrawl.startupObserver`
forwards fixed stage names, elapsed milliseconds and thread attribution to
`AppLog.perf`. The SDK emits corresponding `ScrawlStartup` OSSignposter events.
Stages include recognition, scene/window, permission, audio session/engine,
writer/pixel pool, first captured frame, strip layout, the next display tick and
recording ready. The strip’s display-tick mark bounds a presentation opportunity;
it does not claim render-server pixel evidence. Instrumentation is opt-in.

The isolated simulator benchmark and hosted ordering/cancellation tests live in
[`perf/scrawl-start`](../perf/scrawl-start/README.md). It runs ten first-press-since-launch
and ten warm samples, with microphone permission already granted. Its synthetic
screen and direct recognized-handler entry exclude full-app work and gesture
arbitration, which still need a phone check.

The [OC-492 waterfall and raw samples](../perf/scrawl-start/results/README.md)
record first-presentation medians of 257.1 → 14.6 ms cold and 63.8 → 12.1 ms warm.
The worker has no microphone input, so the microphone-ready target remains unverified.

## Passive network diagnostics

Request spans now retain retry-operation/task identity and an active transport
count. URLSession task metrics supply DNS, TCP, TLS, TTFB, body download and
request-write timings. Body wire bytes and HTTP header bytes are separate;
only network-load transactions contribute wire counters (a cache hit is not
invented network traffic). Failed requests without a returned body have unknown
decoded bytes, not zero. `response_decode` measures JSONDecoder only, separately
from transfer and transcript projection, and records decode failures.

Failure phases follow unfinished transaction timestamps; an unfinished TLS
handshake takes precedence over its enclosing TCP-connect interval. Missing
evidence remains unknown. Socket addresses are immediately reduced to address
family and loopback/tailnet/LAN/WAN enums. Cellular and loopback can be identified
from task evidence; noncellular does **not** mean Wi-Fi. No DERP/direct guess,
endpoint, interface name, filename, or content enters these measurements.

Markdown image tasks, file uploads (including their progress delegate), and
each `/api/event` connection also produce task spans and metrics. Image routes
are constants, including external images, whose third-party requests do not
receive OpenCode correlation headers. Uploads never record local or remote file
names. Stream connections omit attempts; reconnect is a new connection,
not proof of an HTTP retry. A reconnect loop shares an operation but each
connection has a new request ID. `sse_connect_start`, `sse_connected`, and
`sse_disconnected` delimit it; final task metrics share its request ID.
`streamLineBytes` counts observed UTF-8 line content **without** stripped SSE
framing, not wire bytes. Wire bytes come only from URLSession metrics.
`lastEventAgeMilliseconds` includes heartbeat lines. A timeout records
`sse_stalled`; a received line after a gap of at least 30 seconds records the
observed gap and `sse_resumed`. There is no per-heartbeat journal write, timer,
extra probe, or claim to know when an unseen stall began.

The local `DiagnosticsExportDocument` projects these as optional numeric/enum
fields, with a run-local integer `operation` alias just like `request` and
`session`. Full UUIDs exist only in transport headers and local recorder events;
the attachment projection never exports them. New names/routes are explicitly
allowlisted, arbitrary errors/content remain excluded, and the **whole** JSON
envelope (both runs, metadata and summaries included) still fits within 700,000
bytes. No uploader, recording-default change, or extra journal is introduced.

`OpenCodeTransport` supplies the same live request, measured-request, long-poll
and 90-second-idle stream pools through a dependency. Tests supply interceptable
sessions; no production state carries a test flag. Wire tests exercise the
actual image, stream and upload requests, including first-party header isolation.
An explicit HTTP(S) image URL remains external even when it names the server;
only constructed server file reads carry correlation. Unfinished timing entries
expire with retention/count bounds and are forgotten when recording is disabled.

TestFlight builds record by default, so the recorder's cost is everyone's.
Its events sit in fixed 256-event chunks (`DiagnosticsTimeline`): at the
5,000-event cap a new event drops the oldest by moving an offset, never by
shifting the other 4,999 (about 2.7 MB on the main thread per event before),
and a snapshot copies chunk references under the lock and joins them after.
Marks made at streaming rate, `stream_delta_batch` and the in-place tail
update's `snapshot_apply`, go through `LabMarks.streamingMark`: the lab and a
`OPENCODE_PERF_SIGNPOSTS=1` run get them, the timeline and journal don't, so a
long reply no longer pushes the requests and stream events out of the
15-minute window. A full snapshot apply still records `snapshot_apply`.
Haptic trace lines (`haptic_*`, what the audio session was doing) are written
for every haptic in Developer Mode and the lab; otherwise only when the app,
call or audio state differs from the last line.

How long the app takes to show things from the server, on a good link and a
bad one, tracked over time (OC-369). One command measures it and compares the
run with earlier ones:

```sh
scripts/perf-run.sh                  # about 27 min (18 warm): build, both suites, record, compare
scripts/perf-run.sh --iterations 3   # fewer repeats per scenario (default 5)
scripts/perf-run.sh --only baseline  # or --only lab (PerformanceLabTests alone)
scripts/perf-run.sh --only fault --no-record # only testFaultPhases, for reconnect work
scripts/perf-run.sh --smooth         # also smoothness: hitches, stalls, motion findings (about 21 min more)
scripts/perf-run.sh --only smooth    # smoothness alone, about 22 min warm
scripts/perf-run.sh --parse          # also the streaming Markdown parse cost per delta (parse.*, a Debug unit test)
scripts/perf-run.sh --no-record      # compare without appending to the history
scripts/perf-run.sh --worker ios-devbox  # another worker than the mini (its own partition; never pro)
scripts/perf-run.sh compare          # the last run's table again
scripts/perf-nightly.sh              # the daily pass: main, --smooth, mini, record, dashboard, regressions
```

Run outside a lease, it sends itself to the mini with `hivemind run`
(`--worker` or `PERF_WORKER` picks another; never the Pro: an unpinned job
can land there, so it always pins), fetches `.lab-output/perf/<run>/` back, appends
`run.json` to the history and prints the table. Inside `mac-sim-lease` it runs
right there. Where time goes today, ranked: [perf/bottlenecks.md](../perf/bottlenecks.md).

## Tracking it daily

`scripts/perf-nightly.sh` is the daily pass, kept out of every release gate:
it fetches `anomaly/main`, checks it out detached in its own worktree
(`~/code/open-source/opencode-ios-perf-nightly`, reused), runs
`perf-run.sh --smooth --parse` on the mini (about 50 min plus queueing; one worker
keeps every run in one partition), records the run, regenerates the dashboard,
makes sure it's served, and prints the regressions over threshold. Exit 0:
nothing regressed; 1: something did (listed); 2: the run failed or came back
incomplete. `--ref <commit>` measures another commit, `--no-smooth` skips the
smoothness suite. It schedules nothing itself: the 9 AM perf pass calls it.

## The dashboard

`scripts/perf-report.py html --history <history.jsonl> --out <file>` writes
one static page from the history; `scripts/perf-dashboard-serve.sh` serves
`~/code/home/loops/opencode-ios-perf/dashboard/` tailnet-only at
https://studio.taila8e7c7.ts.net:4369/ (a loopback file server behind
Tailscale Serve; `--stop` takes it down). The nightly pass does both.

How to read it:

- It shows the newest run's partition only (same simulator, worker hardware,
  build and harness), because numbers from different partitions don't compare.
- One row per metric, grouped by what it measures (launch, session switch,
  paging, faults, streaming, scrolls, typing, send, motion). The checkbox
  shows all metrics; by default only the headline ones (first timeline,
  switch complete, older page, recovery, hitch ratio, max stall, keystroke,
  motion findings, memory).
- **trend**: the metric's median in each run of the partition, oldest to
  newest; gaps are runs whose suite for it was incomplete.
- **latest**, **p90**, **n**: the newest run that measured it.
- **baseline (runs)**: the median of up to 7 runs before it, and how many it had.
- **Δ** and the colour: red ("slower") is a regression by the rules under
  Output below, green ("faster") an improvement by the same margin
  mirrored. Cellular, fault and every frame metric need 7 baseline runs
  before either colour, so a new metric stays grey for a week.
- Lower is better everywhere: times in ms, hitch ratio in ms of lateness per
  second (under 5 is good, over 10 visible), counts per iteration.

To add a scenario:

1. Load-time numbers: have the app mark the moment with a `perf_*` interval
   (`PerfTimeline`, PERF and lab-mark gated), and add a phase to
   `PerformanceBaselineTests` (`perfPhase("<scenario>:<condition>")`); the
   report keys it `<scenario>.<condition>.<mark>`.
2. Smoothness: add a test to `PerformanceSmoothnessTests` that calls
   `everyPass(scenario:condition:setup:action:)`, marks `perfStep` before each
   action, and does its load in `action`. Frame windows, stalls and Motion
   Watch findings come for free. For a main-thread latency, call
   `PerfFrameLatency.begin("<name>")` (under `#if PERF`) where it starts:
   during a frames phase it becomes `smooth.<scenario>.<condition>.<name>`,
   the time to the next frame due, pooled over iterations (`keystroke` and
   `delta_batch` are the examples). Any `perf_*` mark with `ms` counts the same way.
3. Fixture load the scenario needs goes in `scripts/gauntlet-fixture.py` as an
   `act` action with a self-test (`act crowd` is the example).
4. Add the scenario to `SMOOTH_SCENARIOS` (and any headline metric to
   `EXPECTED`) in `scripts/perf-report.py`, and a family heading in its
   `FAMILIES` if it's new. New scenarios don't move old numbers, so no harness
   bump; a change that does bumps `HARNESS` or `SMOOTH_HARNESS`.
5. Run it alone while iterating: `scripts/perf-run.sh --only smooth
   --smooth-test testA,testB --smooth-iterations 1 --no-record`.

## What it measures

The app reports these end points itself (`OpenCode/Diagnostics/PerfTimeline.swift`), as
signposted intervals in the `opencode.perf` subsystem and, when a DEBUG or
PERF build has `OPENCODE_LAB_MARKS_URL`, as `perf_*` lab marks carrying `ms`.
Measuring is off unless one of those is set or the app is launched with
`OPENCODE_PERF_SIGNPOSTS=1` (in Instruments, the target's environment, any
build); `OSSignposter.isEnabled` is true even with nothing recording, so it
isn't the switch.

| Mark | From → to |
| --- | --- |
| `perf_cold_first_timeline` | process start (the kernel's) → the first frame showing rows after a REST snapshot; `sinceInitMs` counts from `OpenCodeApp` init |
| `perf_first_timeline` | a session opened → its first REST-backed frame (a cached frame doesn't count) |
| `perf_switch_rows` | drawer tap → the target's rows on screen, cached or not |
| `perf_switch_complete` | drawer tap → the target's REST-backed rows on screen with the card at rest |
| `perf_stream_reconnected` | the live event stream ended → it connected again |
| `perf_reconnect_fresh` | the stream ended → reconnected and the snapshot of the session in front reconciled on screen (`afterConnectMs` from the reconnect) |
| `perf_older_page` | an older history page requested → applied; 80 messages since the WS-2 perf pass (40 before), with `history_page_request`/`_response`/`_bytes(n)`/`_decode_start`/`_decode_end` marks splitting wire from decode |
| `perf_history_complete` | the tap that opened a session → its oldest page loaded; paced by the test's scrolling (older pages load near the top), so it tracks paging plus scroll cost, not fetches alone |

"On screen" means rendered, on evidence rather than time.
`SessionFeature.acceptWindow` gives each REST window a revision once it's
reconciled into state (`perfSnapshotRevision`, nil unless measuring), and the
revision rides in the transcript's configuration. The transcript reports that
revision rendered only after it has applied the configuration (`apply` lays
out as it goes), has rows laid out, and has no reconfigure deferred behind a
promotion; otherwise it reports after the next layout or deferred
reconfigure. A configuration that differs only by revision skips the
snapshot rebuild and reports straight away: what it shows is unchanged. The
snapshot counts as on screen at the first display-link frame after that
report, from a transcript that's on screen (between `viewWillAppear` and
`viewDidDisappear`) with rows of the session. Without the report it stays
pending, however many frames pass: cached rows laid out earlier never count
(`PerfFreshTrackerTests`). A reconnect ends only on the session in front: the
transcript that appeared last and is still on screen, not a parent kept
behind a subagent.

The display link runs only while a snapshot waits for an on-screen
transcript. Other hooks sit on moments that happen once per action or REST
read. When not measuring, each call is one check, transcripts allocate no
token, and the revision stays nil.

`scripts/perf-report.py` also derives `recovery_to_fresh`: the fixture's
fault ending (an outage lifting, a drop's time running out) → the next
`perf_reconnect_fresh`.

## Scenarios

`OpenCodeUITests/PerformanceBaselineTests` (lab tier, `PERF_BASELINE=1`) marks
`benchmark_phase:<scenario>:<condition>` before each part; metric keys are
`<scenario>.<condition>.<mark>`:

| Scenario | What |
| --- | --- |
| `cold.loopback`, `cold.cellular` | cold launch into the remembered session, transcript disk cache off |
| `long.loopback`, `long.cellular` | from a fresh launch, open the long session from the drawer; the last iteration scrolls back through every older page |
| `switch.loopback`, `switch.cellular` | ten switches around session 2, the long session and session 3, after one warm visit each |
| `fault.cellular` | switches at 180 ms RTT and 3 Mbps, then three 2 s drops with the long session open |
| `fault.flapping` | 45 s of switching while every connection drops for 3 s every 10 s |
| `fault.outage` | three 6 s outages (503s, streams ended) with the long session open |

`PerformanceLabTests` runs on its own fixture beside them (it clears the
fixture's evidence): XCTest metrics for remembered launch, switching (clock and
memory) and the heavy session (`xctest.*`), and its `METRIC` lines for cached,
uncached, subagent and resume switches at 0/180/500 ms (`lab.*`).

The long session, `ses_gauntlet_long` in `scripts/gauntlet-fixture.py`, is
`perf/fixtures/long-session.json`: 597 messages from a real V2 server (24
prompts; 389 shell, 80 read, 78 patch, 69 grep, 34 glob calls; 208 reasoning
parts), produced by `perf/fixtures/long-session-drive.ts` with opencode-drive
and a simulated model, with paths, model and times scrubbed. Regenerate it with
the steps at the top of that file.

## The build

Release, as shipped, with `perf/Perf.xcconfig` adding a `PERF` compilation
condition to the app target alone. `PERF` turns on only the hooks the suites
drive: the seeded server, home snapshot and remembered session
(`AppFeature`), lab and network-task marks (`LabMarks`), What's New marked
seen, and no link-preview icon fetches. `DEBUG` stays off, so its per-frame
drawer accounting, transcript snapshot evidence, injection redraws and trace
hooks are compiled out. `PerformanceLabTests`' `drawer_close_dropped` lines
need that accounting, so perf runs don't report them. Packages build exactly
as in Release (Debug with `-O` crashes swift-frontend in swift-issue-reporting).
The run checks that the binary has the `PERF` hooks and none of `DEBUG`'s, and
uses its own DerivedData (`$SIM_DD-perf.noindex`).

## Output

`run.json` (schema 1): run id, SHA, branch, date, simulator name, model and
runtime, host, suite exit codes, timings, and per metric `unit`, `n`,
`median`, `p90` (`p95` for `lab.*`, as the test prints it), `min`, `max` and
the values.

History: one run per line in `~/code/home/loops/opencode-ios-perf/history.jsonl`
(override with `PERF_HISTORY`). A run is `complete` only when both suites
ran and passed, `baseline-perf.json`, `lab.log`'s `METRIC` lines and both
result bundles were read, and every expected metric (`EXPECTED` in
`perf-report.py`) is there (and, with `--smooth`, the same for that suite);
otherwise `problems` lists why. `completeSuites` lists the suites that had no
problems: a metric's baseline takes only runs whose suite for it is there, so
an `--only smooth` run lends its smoothness metrics and nothing else, and a run
without `--smooth` still counts for the others. Runs from before
`completeSuites` count only when wholly complete. A run compares only with earlier runs in its
partition: the same simulator model and runtime, worker hardware (`hw.model`,
CPU, memory), build and harness version (`HARNESS` in `perf-report.py`; bump
it whenever a harness change moves the numbers). Harness 1 had DEBUG on in
the app; 2 used PERF with fresh inferred from the latest generation and a
3-frame fallback; 3 waits for the transcript's rendered revision; 4 serves
gzip from the gauntlet fixture, as the real server does for URLSession, and
paces fixture bandwidth out of a 20 ms token bucket (below). `lab.*`
metrics from `PerformanceLabTests` also require the same `LAB_HARNESS`
(`labHarness` in `run.json`, currently 2: resets transcript cache before
`testMeasureCachedAndSubagentSwitches`, polls `/lab/marks` instead of
`/lab/state`, counts marks before `openDrawer()` so speculative prefetch doesn't
race `/lab/state`, and records `n=8` memory), keeping `baseline`, `parse`, and
`xctest.PerformanceLabTests.*` history intact. The smoothness suite's metrics
likewise require the same `SMOOTH_HARNESS` (`smoothHarness` in `run.json`), so
its changes leave the other suites' history whole. Smooth harness 1 counted a
callback gap longer than the next frame's period, and reconnected over unchanged
history; 2 counts lateness against each frame's own deadline, rewrites history
during the outage, and needs evidence from every phase (below); 3 waits for Core
Animation commit in `PerfTransitionWindow` (`picker_*` first-frame latency) and
includes frame-0 stalls in `_stall`/`_hitch`.

The table shows the last run for reference only; flags come from the
baseline, the medians of up to 7 earlier runs with that metric's suite complete:

- A metric needs at least 3 samples (`n`) in this run to be flagged.
- Times: more than 10% **and** more than 50 ms over the baseline median.
- Counts (and `permille`): at least 5 more **and** more than 10%.
- Hitch ratio (ms/s): at least 5 ms/s more **and** more than 10%.
- Cellular, fault and frame metrics (`fault.*`; `smooth.*`; any key with a
  `cellular`, `flapping` or `outage` part; `lab.*` at `rtt180` or `rtt500`) need all 7
  baseline runs, and an increase over the unit's floor (50 ms, 5 ms/s, 5),
  10% of the baseline median and `3 × 1.4826 × MAD` of those 7, whichever is
  largest; counts must also be more than 10% up.
- Memory (kB): more than 10% **and** more than 1 MB. Lower is never a regression.

## Smoothness

`PerfFrameWindowTests` checks requested ProMotion ranges, sampled elapsed-time
preservation, and deterministic 60/120 Hz and missed-frame traces. Its live
display-link probe does not impose a cadence budget on shared simulator workers:
preferred refresh rates do not guarantee callback delivery. Performance budgets
belong to the measured smoothness runs below.

The baseline times the load; `--smooth` checks the app stays smooth while it
happens. `OpenCodeUITests/PerformanceSmoothnessTests` (lab tier,
`PERF_SMOOTH=1`, `PERF_SMOOTH_ITERATIONS` launches per scenario and pass,
default 3) runs on its own fixture after the other two suites, in the same
build.

Each scenario runs in two passes that never share a launch, because the
motion trace's presentation-layer walk costs frames of its own:

- **Frames** (`smooth.<scenario>.<condition>.*`): the app launches with
  `OPENCODE_PERF_FRAMES=1` and `PerfFrameSampler` (compiled into PERF builds
  only, its call site too) keeps a display link running. Each callback names
  the frame it prepares (`targetTimestamp`); the next callback is due at that
  deadline, and only time past it counts (`PerfFrameClock`). So a refresh-rate
  change (60 to 120 Hz and back) or a steady slow cadence (30 Hz, 50 ms)
  costs nothing, and a late callback counts its lateness, not its whole gap.
  A late callback means the main thread was busy, so these are main-thread
  hitches; frames the render server drops don't show. The sampler posts a
  `frames_window` mark every 0.5 s and a `frame_stall` mark for each callback
  50 ms or more late. Per iteration: `hitch_ratio` (ms of lateness per s,
  Apple's hitch time ratio: under 5 is good, over 10 is visible),
  `hitch_time`, `long_frames` (half a period or more late), `dropped_frames`
  (refreshes a late callback missed), `stalls_50`, `stalls_100`, `stalls_250`
  (callbacks that many ms late) and `max_stall`.
- The sampler is an observer with a cost: its display link runs every
  refresh, which keeps the display at its top rate (no ProMotion slow-down
  while idle) and wakes the main thread each frame, and every half second it
  posts a mark over the network. Its numbers include that; compare them only
  with each other, never with a run without the sampler.
- **Motion** (`motion.<scenario>.<condition>.*`): the app launches with
  `OPENCODE_MOTION_WATCH=1`, which PERF builds now honour as DEBUG ones do,
  so Motion Watch (docs/motion-tooling.md) runs `MotionAuditDetector` over
  the transcript and drawer. In PERF the trace hands the detector typed
  frames, changed ones only, with no wire form, rolling buffer or captured
  windows. Each error finding is a `motion_finding` mark
  with its kind, row kinds, running motions and size, never content.
  Per iteration: `motion_pop` (pop-in, pop-out), `motion_snap` (snap,
  height-snap, mask-jump), `motion_jump` (offset-jump), `motion_reversal`,
  `motion_other` (duplicate, order, overlap, blank) and `motion_findings`,
  their sum.

Every phase occurrence needs its own evidence, so zero findings means a quiet
detector and not one that never ran. A frames occurrence needs frame windows
covering at least half of it. A motion occurrence needs ticks Motion Watch
observed during it: the trace posts `motion_frames` (ticks that sampled the
open transcript, the changed frames among them, and when the first and last
came) every half second while its display link runs, and when it pauses after
1.2 s of stillness (`rest`); those still ticks are the resting observation.
A sheet arriving or leaving (`activePicker`) wakes it too, so a still
transcript under the model picker is still watched.
An occurrence without its evidence makes that scenario's frame or motion
metrics incomplete for the run (`incompleteMetrics` in `run.json`): they're
left out, so they lend no baseline, while the suite's other metrics and the
test's own numbers (`screen_changed_permille`) stay. A tick tally that spans
two phases vouches only for those its ticks reached.

| Scenario | What |
| --- | --- |
| `fling.cellular` | the long session on cellular: 10 fast flings back into history while older pages load (about 3 s each), then 4 back down |
| `stream.loopback`, `stream.cellular` | the fixture streams a long reply into the long session, scrolled to the bottom, hands off: reasoning with a read and a grep, a short answer with a shell call, then three long Markdown answers with code (`act stream`, scripts/GAUNTLET.md, about 15 s). The frames pass also reports `delta_batch`: from the session reducer taking a batch of streamed events to the frame due to show it (`PerfFrameLatency`, at most one every 250 ms) |
| `switch.flapping` | ten switches around session 2, the long session and session 3 while every connection drops 3 s in 10 |
| `chrome.loopback` | while the reply streams: the drawer opened and closed twice, then the composer expanded and the model picker opened and closed |
| `drawer.loopback` | the drawer at a heavy user's scale (`act crowd`: 50 more sessions, 8 projects in all, about 60 rows) flung down its list 6 times and back up 6 while 4 of them stream replies; frames pass only (Motion Watch samples the transcript the drawer covers), so a complete run expects no `motion.drawer.*` metrics (`FRAMES_ONLY_SCENARIOS` in `perf-report.py`) |
| `typing.loopback` | about 240 characters typed into the composer over the long session in 9 chunks, 4 lines; the frames pass also reports `keystroke`, a keystroke's latency from the composer accepting it to the display frame due to show it (`PerfFrameLatency`, at most one every 250 ms) |
| `send.loopback` | the long session dragged back 3 screens while a reply streams, then Send (a steer): the glide to the end, the reply landing. Motion findings catch a blank list or jump on the way (OC-481) |
| `send_bottom.loopback` | the long session at its end, keyboard up, a three-line draft typed, then Send: the words fly into their bubble while the list glides up and the composer shrinks back to one line (one send per launch) |
| `reconnect.outage` | the long session dragged back until the last turn's tool row sits under the header; a 6 s outage during which the fixture rewrites history (`act rewrite`: the answer above the screen and the one running below it grow a paragraph, two answers land after the last, no events); then reconnect to fresh. The test checks the fresh snapshot changed the edited rows and inserted the new ones (`snapshot_apply`), and posts `screen_changed_permille`, the share of transcript pixels (20–75% of the height) that differ before and after, which is 0 when nothing moved (OC-375: the rows on screen moved about 110 pt in two single-scenario runs, and held in the full run) |

Each iteration is its own phase occurrence, so `n` counts launches; frame
windows count for the phase holding their midpoint, and each phase is padded
by 0.6 s of quiet on both sides. The test marks `benchmark_step:<what it is
doing>`, and `run.json`'s `smoothWorst` lists the 10 longest stalls and the 10
largest findings with their phase, time into it and step; the table prints
them under the metrics.

`scripts/perf-run.sh --only smooth --smooth-test testReconnectMidHistory
--smooth-iterations 1 --no-record` runs one scenario while iterating on it.

`testFlingHitchMetric` measures five flings on cellular with `XCTHitchMetric`
and `XCTOSSignpostMetric.scrollDecelerationMetric`. On the iOS 27.0 simulator
`XCTHitchMetric` records nothing and the signpost metric only
`duration_scroll_deceleration` (`xctest.PerformanceSmoothnessTests.*`), so
the sampler is the hitch measure here; on a device the same test records
XCTest's hitch ratios.

Simulator frame numbers are relative: compare runs in one partition, and
judge a fix on a phone.

## Reusing the pieces

`OpenCodeUITests/PerfBaselineSupport.swift` extends `GauntletUITestCase`:
`longSessionID`, `perfHomeSnapshot()`, `apply(_:)`/`clear(_:)` for
`PerfFault.cellular`, `.flapping` and `.outage`, `perfPhase(_:)`,
`perfMarks(_:)`/`perfMarks(named:)`, `waitForPerfMark(_:after:)`, `perfOpen(_:)` (drawer tap, waits
for `perf_switch_complete`) and `perfPageToOldest(_:)`. A motion suite on the
gauntlet can open the long session under a fault phase and record motion
traces the same way. The fixture side: `act flap --enabled --drop-ms 3000
--every-ms 10000`, `act outage --enabled`, `act latency --profile cellular`,
`GET /lab/marks?name=perf_*`, and `GET /lab/perf` (every mark and fixture
action, without `/lab/state`'s megabytes of row evidence).

## Baseline

### Harness 4: compressed, honestly paced cellular (2026-11-07)

Two fixture artifacts made every cellular number slower than the app: responses
went identity while the real V2 server gzips for URLSession, and the fixture
slept 1 KB at a time, so macOS timer slack (a 2.7 ms sleep costs ~12-14 ms)
sent a 3 Mbps response at a fifth of that rate. A 40-message page from the long
session is 16.5 KB gzipped and 148.5 KB identity; the 375 KB pacing self-test
now lands within 1% of its profile where the old loop ran about five times
slower.

Harness 4 fixes both (gzip by default, one write per 20 ms token-bucket
quantum; `scripts/GAUNTLET.md`) and starts a new partition, so harness 1-3
cellular numbers compare with nothing: `long.cellular.older_page` in particular
drops from seconds to the one-RTT-plus-transfer floor this always implied, and
the cellular metrics that wait on a transfer (cold first timeline, reconnect
freshness, history pages) move with their payload's gzip ratio. Loopback barely
moves; no profile caps bandwidth there, so only the client's decompression cost
changes. The 3,076-3,240 ms older-page fetches in the October audit are mostly
the old fixture's sleeper, not app time;
`perf/diagnostics-network-findings.md` has the real wire sizes.

### OC-525 streaming regression (2026-10-21)

The launch rework made `AppView` read `isColdLaunchContentReady`, which reads the
open session's `items`, on every body. Observation then re-rendered the whole root
on every streamed delta. The root now reads readiness only while a cold launch
can use it (`LaunchBloomController.needsContentReadiness`). `--only smooth
--smooth-test testStreamIntoTheLongSession`, mini, interleaved main/fix/main/fix,
n = 6 each, median ms (dropped frames): loopback 1,333 (81) → 503 (31), cellular
1,178 (72) → 446 (27). Before the rework (`68d80be9`, n = 2): 561 (34) and 551 (34).

### OC-369 outage recovery fix (2026-10-16)

Two fault-only runs before and after capping `RetryPolicy.stream` at 2 s
instead of 15 s. Each run contains three six-second outages; numbers are
median / p90 milliseconds. Base: `c1b8d8f9`; after: the same base plus the
stream cap. Release + PERF, harness 3, iOS 27.0, via unpinned HiveMind.

| Run | recovery_to_fresh | stream_reconnected |
| --- | --- | --- |
| outage-before-1 | 5,390 / 7,136 | 11,389 / 13,144 |
| outage-before-2 | 5,664 / 6,154 | 11,664 / 12,182 |
| outage-after-1 | 873 / 973 | 6,798 / 6,923 |
| outage-after-2 | 1,811 / 1,897 | 7,810 / 7,856 |

The scheduler placed before runs on the mini's iPhone 17 Pro Max and after
runs on the devbox's iPhone 17 Pro (both Mac16,11 workers). These are different
baseline partitions, so this is a directional timing comparison, not a
same-device regression claim. Fault-only runs intentionally remain incomplete
and were not recorded into baseline history. Evidence is in
`.lab-output/perf/outage-{before,after}-{1,2}/run.json`.

Cause: the fixture ends streams and answers API requests with 503 for six
seconds without changing the network path. There is no successful request to
wake the stream, and health probes run only while Settings is visible. The
old exponential backoff therefore reached its long waits; the session's REST
refresh already starts promptly when SSE reconnects. Flapping switches keep
requests in flight and provide recovery cues, explaining their faster recovery.
The stream cap applies for the first 60 s; longer outages ramp back to 4, 8,
15 s ceilings. Backgrounding cancels disconnected retries without a background
hold. There is one retry loop, equal jitter and no extra probes.
Existing recovery cues still wake it immediately; REST
reconciliation and protection of SSE-only rows are unchanged.

Harness 3 (fresh from the transcript's rendered revision) has one run so far,
`7763a2f7`, complete, on the same simulator and mini. Its fresh medians (p90),
ms: cold first timeline 3,733 (3,961) loopback and 4,292 (4,464) cellular;
switch first timeline 157 (207) and complete 448 (482) loopback, 957 (2,633)
cellular; long session first timeline 394 (404) loopback and 1,012 (1,094)
cellular; reconnect fresh 6,614 (7,698) cellular, 3,136 (3,433) flapping and
10,655 (10,975) outage; recovery to fresh 4,630 (5,709) cellular, 137 (434)
flapping and 4,577 (4,941) outage. They sit within harness 2's run-to-run
noise below; a second harness 3 run will give its own.

Harness 2: two runs of the same app code (main `da81495d` plus this
instrumentation; `092994dc`, then `296b0582`, which changed only docs and a
test comment), Release with `PERF`, iPhone 17 Pro Max, iOS 27.0 simulator, on
the mini (`Mac16,11`), 2026-10-16. Milliseconds unless noted; `lab.*` tails are
p95, as the test prints them. The 2 earlier runs (harness 1, DEBUG on in the
app) stay in the history but compare with nothing.

| Metric | n | Run 1 median / p90 | Run 2 median / p90 | Δ median |
| --- | --- | --- | --- | --- |
| cold.cellular.cold_first_timeline | 5 | 4,485 / 4,619 | 4,606 / 4,691 | +121 (+3%) |
| cold.cellular.first_timeline | 5 | 4,485 / 4,619 | 4,606 / 4,691 | +121 (+3%) |
| cold.loopback.cold_first_timeline | 5 | 4,005 / 4,090 | 4,118 / 4,159 | +113 (+3%) |
| cold.loopback.first_timeline | 5 | 4,005 / 4,090 | 4,118 / 4,159 | +113 (+3%) |
| cold.loopback.history_complete | 5 | 306 / 351 | 366 / 399 | +60 (+20%) |
| cold.loopback.older_page | 5 | 242 / 254 | 267 / 274 | +25 (+10%) |
| fault.cellular.first_timeline | 7 | 1,381 / 2,579 | 1,211 / 2,602 | -170 (-12%) |
| fault.cellular.history_complete | 2 | 395 / 441 | 432 / 482 | +36 (+9%) |
| fault.cellular.older_page | 7 | 767 / 2,934 | 753 / 2,896 | -14 (-2%) |
| fault.cellular.reconnect_fresh | 3 | 5,143 / 7,417 | 5,185 / 5,267 | +42 (+1%) |
| fault.cellular.recovery_to_fresh | 3 | 3,154 / 5,428 | 3,195 / 3,278 | +41 (+1%) |
| fault.cellular.stream_reconnected | 3 | 2,645 / 4,850 | 2,572 / 2,730 | -73 (-3%) |
| fault.cellular.switch_complete | 7 | 1,381 / 2,580 | 1,212 / 2,602 | -169 (-12%) |
| fault.cellular.switch_rows | 7 | 29 / 32 | 31 / 35 | +2 (+7%) |
| fault.flapping.first_timeline | 10 | 692 / 1,354 | 540 / 1,771 | -153 (-22%) |
| fault.flapping.history_complete | 3 | 1,167 / 1,262 | 737 / 1,516 | -430 (-37%) |
| fault.flapping.older_page | 10 | 570 / 1,308 | 440 / 1,700 | -130 (-23%) |
| fault.flapping.reconnect_fresh | 5 | 3,100 / 3,345 | 3,322 / 3,637 | +222 (+7%) |
| fault.flapping.recovery_to_fresh | 5 | 101 / 346 | 332 / 658 | +231 (+229%) |
| fault.flapping.stream_reconnected | 5 | 3,068 / 3,263 | 3,267 / 3,561 | +199 (+6%) |
| fault.flapping.switch_complete | 10 | 808 / 1,354 | 662 / 1,771 | -146 (-18%) |
| fault.flapping.switch_rows | 10 | 30 / 39 | 32 / 37 | +2 (+7%) |
| fault.outage.reconnect_fresh | 3 | 11,838 / 11,960 | 9,793 / 10,888 | -2,045 (-17%) |
| fault.outage.recovery_to_fresh | 3 | 5,812 / 5,933 | 3,740 / 4,825 | -2,072 (-36%) |
| fault.outage.stream_reconnected | 3 | 11,757 / 11,885 | 9,729 / 10,811 | -2,028 (-17%) |
| lab.cached_switch_rtt0_first_frame | 4 | 28 / 28 | 24 / 28 | -4 (-14%) |
| lab.cached_switch_rtt180_first_frame | 4 | 28 / 29 | 25 / 27 | -3 (-11%) |
| lab.cached_switch_rtt500_first_frame | 5 | 27 / 83 | 27 / 86 | +0 (+0%) |
| lab.cold_launch_rtt0 | 3 | 636 / 650 | 639 / 734 | +3 (+0%) |
| lab.cold_launch_rtt180 | 3 | 579 / 581 | 617 / 681 | +38 (+7%) |
| lab.cold_launch_rtt500 | 3 | 557 / 589 | 674 / 682 | +117 (+21%) |
| lab.memory_9_sessions_first_frame | 8 | 26 / 90 | 33 / 119 | +7 (+27%) |
| lab.memory_9_sessions_footprint (MB) | 1 | 64.2 MB / — | 64.3 MB / — | +0.1 MB (+0%) |
| lab.resume_rtt0_data | 3 | 33 / 79 | 42 / 58 | +9 (+27%) |
| lab.resume_rtt180_data | 3 | 589 / 655 | 556 / 743 | -33 (-6%) |
| lab.resume_rtt500_data | 3 | 1,340 / 1,599 | 1,553 / 1,664 | +213 (+16%) |
| lab.subagent_push_frames_count (count) | 1 | 5 / — | 5 / — | +0 (+0%) |
| lab.uncached_switch_rtt0_first_frame | 3 | 53 / 53 | 56 / 56 | +3 (+6%) |
| lab.uncached_switch_rtt180_first_frame | 3 | 359 / 462 | 430 / 495 | +71 (+20%) |
| lab.uncached_switch_rtt500_first_frame | 3 | 723 / 761 | 743 / 778 | +20 (+3%) |
| long.cellular.first_timeline | 5 | 910 / 966 | 1,027 / 1,100 | +117 (+13%) |
| long.cellular.history_complete | 1 | 85,321 / 85,321 | 93,853 / 93,853 | +8,532 (+10%) |
| long.cellular.older_page | 14 | 3,356 / 4,073 | 3,087 / 3,983 | -270 (-8%) |
| long.cellular.switch_complete | 5 | 910 / 966 | 1,027 / 1,100 | +117 (+13%) |
| long.cellular.switch_rows | 5 | 879 / 926 | 996 / 1,063 | +117 (+13%) |
| long.loopback.first_timeline | 5 | 366 / 378 | 363 / 404 | -3 (-1%) |
| long.loopback.history_complete | 1 | 92,183 / 92,183 | 92,282 / 92,282 | +99 (+0%) |
| long.loopback.older_page | 19 | 59 / 220 | 56 / 227 | -3 (-5%) |
| long.loopback.switch_complete | 5 | 576 / 597 | 576 / 604 | +0 (+0%) |
| long.loopback.switch_rows | 5 | 74 / 76 | 72 / 78 | -2 (-3%) |
| switch.cellular.first_timeline | 10 | 1,081 / 2,216 | 1,132 / 2,650 | +50 (+5%) |
| switch.cellular.history_complete | 8 | 466 / 611 | 464 / 550 | -2 (-0%) |
| switch.cellular.older_page | 11 | 442 / 2,860 | 439 / 2,826 | -3 (-1%) |
| switch.cellular.switch_complete | 10 | 1,082 / 2,217 | 1,132 / 2,651 | +50 (+5%) |
| switch.cellular.switch_rows | 10 | 28 / 30 | 29 / 33 | +1 (+4%) |
| switch.loopback.first_timeline | 10 | 152 / 230 | 166 / 284 | +14 (+9%) |
| switch.loopback.history_complete | 7 | 122 / 135 | 135 / 140 | +13 (+11%) |
| switch.loopback.older_page | 10 | 98 / 143 | 108 / 161 | +10 (+10%) |
| switch.loopback.switch_complete | 10 | 448 / 481 | 464 / 484 | +16 (+4%) |
| switch.loopback.switch_rows | 10 | 27 / 30 | 29 / 32 | +2 (+7%) |
| xctest.testHeavySessionOpen.clock | 7 | 13,964 / 14,104 | 14,191 / 14,476 | +227 (+2%) |
| xctest.testRememberedLaunch.clock | 7 | 6,801 / 6,824 | 6,783 / 6,873 | -18 (-0%) |
| xctest.testRememberedLaunch.duration_applaunch | 7 | 3,311 / 3,331 | 3,302 / 3,347 | -10 (-0%) |
| xctest.testSwitchSessions.clock | 7 | 3,158 / 3,181 | 3,137 / 3,168 | -21 (-1%) |
| xctest.testSwitchSessions.memory_peak (MB) | 7 | 65.5 MB / 65.6 MB | 69.4 MB / 69.6 MB | +3.9 MB (+6%) |

Noise: for times of 100 ms or more, loopback medians moved 1.6% between the
runs (median; at most 20%, `cold.loopback.history_complete`), cellular and
fault medians 9.6% (at most 229%, `fault.flapping.recovery_to_fresh`, 101 →
332 ms). Under the rules above, the second run flagged one metric against its
1-run baseline: `cold.loopback.history_complete` (+60 ms, +20%). Cellular and
fault metrics can't flag until 7 runs are in.

Already slow:

- **Outage recovery**: after a 6 s outage lifts, the open session is fresh
  3.7–5.8 s later (`fault.outage.recovery_to_fresh`): the stream's reconnect
  backoff waits long after the server is back.
- **Cold start**: 4.0–4.1 s from process start to the first REST-backed
  timeline on loopback, of which about 1.4 s (median `sinceInitMs`) is after
  `OpenCodeApp` init.
- **Paging a long session**: each older page costs 56–59 ms on loopback but
  3.1–3.4 s on cellular; reaching the oldest of 597 messages takes 85–94 s of
  continuous scrolling (15–19 pages).
- **Switch settle**: on loopback the rows are on screen in 27–29 ms and fresh
  in 152–166 ms, but the switch completes at 448–464 ms: the rest is the
  card's spring.

### Smoothness baseline

Smooth harness 2 (`a2a58da0`, `20261016T194143Z-a2a58da0`): one `--only
smooth` run, 3 launches per scenario and pass, Release with `PERF`, iPhone 17
Pro Max, iOS 27.0 simulator, mini (`Mac16,11`), 2026-10-16, 23 min. Median /
p90 per iteration; every phase had its evidence (Motion Watch observed
11,280 changed frames).

| Scenario | hitch_ratio | dropped_frames | stalls 50 / 100 / 250 | max_stall | motion findings per launch |
| --- | --- | --- | --- | --- | --- |
| fling.cellular | 23.9 / 25.4 | 45 / 45 | 3 / 0 / 0 | 68 / 73 | 1 1 0 (code, reply-end snap 34.6 pt in a glide) |
| stream.loopback | 34.4 / 35.8 | 36 / 38 | 3 / 0 / 0 | 60 / 63 | 0 1 0 (a 2.3 pt markdown mask-jump) |
| stream.cellular | 33.1 / 36.3 | 36 / 38 | 3 / 0 / 0 | 70 / 70 | 1 1 1 (code snap 33–35 pt in a glide) |
| switch.flapping | 119.3 / 122.2 | 250 / 252 | 10 / 6 / 0 | 146 / 147 | 0 0 0 |
| chrome.loopback | 178.2 / 178.6 | 190 / 194 | 15 / 5 / 2 | 378 / 392 | 0 0 0 |
| reconnect.outage | 10.7 / 11.6 | 10 / 11 | 0 / 0 / 0 | 48 / 51 | 1 1 1 (the answer running below the screen height-snaps 109 pt) |

Counting lateness instead of whole gaps lowered the stall counts most where
the old rule counted cadence: `switch.flapping` 28–43 stalls over 50 ms became
10, `chrome.loopback` 24–32 became 15. The worst stalls are unchanged in kind:
expanding the composer while a reply streams (365–396 ms), opening the model
picker (266–272 ms) and closing it (197–220 ms). In the reconnect scenario the
fresh snapshot changed 3 rows and inserted 4 every time, and
`screen_changed_permille` was 0 in all six launches; two single-scenario runs
earlier the same day moved the rows on screen 110 pt instead (113 and 133
permille, OC-375), so the bug is intermittent.

Smooth harness 1, for the record: two `--only smooth` runs of the same app and test code (`70c74466`, then
`cca4fe73`, which changed only docs and the report), 3 launches per scenario
and pass, Release with `PERF`, iPhone 17 Pro Max, iOS 27.0 simulator, mini
(`Mac16,11`), 2026-10-16, about 22 min each. Median / p90 per iteration;
hitch ratio in ms/s, stalls and frames are counts, `max_stall` in ms. A third
run (`70c74466`) landed on the devbox's iPhone 17 Pro, another partition.

| Metric | n | Run 1 | Run 2 | Δ median |
| --- | --- | --- | --- | --- |
| smooth.fling.cellular.hitch_ratio | 3 | 32.9 / 33.5 | 21.7 / 24.3 | -11.2 (-34%) |
| smooth.fling.cellular.dropped_frames | 3 | 61 / 62 | 42 / 44 | -19 (-31%) |
| smooth.fling.cellular.stalls_50 / _100 / _250 | 3 | 8 / 1 / 0 | 4 / 0 / 0 | |
| smooth.fling.cellular.max_stall | 3 | 102 / 110 | 89 / 91 | -13 (-13%) |
| smooth.stream.loopback.hitch_ratio | 3 | 37.2 / 37.2 | 30.3 / 42.5 | -6.9 (-18%) |
| smooth.stream.loopback.dropped_frames | 3 | 41 / 41 | 32 / 45 | -9 (-22%) |
| smooth.stream.loopback.stalls_50 / _100 / _250 | 3 | 5 / 0 / 0 | 4 / 0 / 0 | |
| smooth.stream.loopback.max_stall | 3 | 97 / 105 | 88 / 91 | -9 (-9%) |
| smooth.stream.cellular.hitch_ratio | 3 | 31.8 / 34.1 | 39.6 / 39.7 | +7.8 (+24%) |
| smooth.stream.cellular.dropped_frames | 3 | 34 / 38 | 42 / 44 | +8 (+24%) |
| smooth.stream.cellular.stalls_50 / _100 / _250 | 3 | 6 / 0 / 0 | 4 / 1 / 0 | |
| smooth.stream.cellular.max_stall | 3 | 88 / 101 | 104 / 129 | +16 (+18%) |
| smooth.switch.flapping.hitch_ratio | 3 | 151.4 / 153.7 | 210.6 / 211.7 | +59.2 (+39%) |
| smooth.switch.flapping.dropped_frames | 3 | 305 / 313 | 433 / 470 | +128 (+42%) |
| smooth.switch.flapping.stalls_50 / _100 / _250 | 3 | 28 / 10 / 0 | 43 / 16 / 0 | |
| smooth.switch.flapping.max_stall | 3 | 183 / 187 | 236 / 372 | +53 (+29%) |
| smooth.chrome.loopback.hitch_ratio | 3 | 205.7 / 207.6 | 178.2 / 184.9 | -27.5 (-13%) |
| smooth.chrome.loopback.dropped_frames | 3 | 230 / 232 | 187 / 204 | -43 (-19%) |
| smooth.chrome.loopback.stalls_50 / _100 / _250 | 3 | 32 / 11 / 2 | 24 / 7 / 2 | |
| smooth.chrome.loopback.max_stall | 3 | 324 / 332 | 427 / 450 | +103 (+32%) |
| smooth.reconnect.outage.hitch_ratio | 3 | 8.2 / 8.7 | 5.5 / 10.0 | -2.7 (-33%) |
| smooth.reconnect.outage.dropped_frames | 3 | 7 / 8 | 6 / 8 | -1 (-14%) |
| smooth.reconnect.outage.stalls_50 / _100 / _250 | 3 | 2 / 0 / 0 | 1 / 0 / 0 | |
| smooth.reconnect.outage.max_stall | 3 | 56 / 58 | 57 / 58 | +1 (+2%) |
| smooth.reconnect.outage.screen_changed_permille | 3 | 0 / 0 | 0 / 0 | 0 |
| motion findings, per launch | 3 | fling 0 0 0, stream loopback 0 0 0, stream cellular 1 1 1, switch 0 0 0, chrome 0 2 1, reconnect 0 0 0 | fling 1 0 0, stream loopback 0 0 0, stream cellular 1 1 1, switch 0 0 0, chrome 0 0 0, reconnect 0 0 0 | |

Noise: hitch ratios, dropped frames and maxima moved 23% between the runs
(median; at most 42%, `switch.flapping.dropped_frames`), so frame metrics are
judged like cellular ones: against 7 runs and their spread. Under the
loopback rule the second run would have flagged
`smooth.chrome.loopback.max_stall` (+103 ms, +32%) against its 1-run baseline.
Motion Watch saw about 11,000 changed frames a run.

What stutters (harness 1 numbers):

- **Expanding the composer while a reply streams**: the tap on Message
  stalls the main thread 225–456 ms (the keyboard coming up and the composer
  growing over the streaming long session), the longest stalls of every run;
  opening and closing the model picker cost up to 334 ms, the drawer up to
  261 ms. The chrome scenario runs at 178–206 ms/s of hitches.
- **Switching under flapping**: switches stall the main thread 100–240 ms
  each, several times per switch, the long session's a little longer
  (110–236 ms), once 406 ms (to session 3); 150–210 ms/s overall.
- **Streaming**: 30–40 ms/s of hitches and 4–6 stalls over 50 ms in 15 s, on
  loopback and cellular alike: the cost is rendering, not the link.
- **Flinging back on cellular**: 22–33 ms/s, no stall over 110 ms, as pages land.
- **Reconnect mid-history**: 6–10 ms/s, nothing over 63 ms, and not one
  transcript pixel moved when the fresh rows landed (over unchanged history;
  smooth harness 2 changes it during the outage, above).
- **Motion findings**: on cellular, once per launch, code and reply-end rows
  snap 34.6 pt in one frame during a `glide` as the streamed reply starts
  (once also on the first fling); in the chrome scenario the Working row pops
  out and the reply's end pops in (38.3 pt) as the model picker closes, when
  the stream ends while the keyboard moves.
