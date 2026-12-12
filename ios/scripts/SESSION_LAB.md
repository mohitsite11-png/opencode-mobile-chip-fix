# Native session rendering lab

The actual iOS app connects to a loopback-only REST/SSE fixture. A browser control
page selects stable checkpoints: prose, Markdown/code, running/completed tools,
single and multiple read-tool images, every compaction state, queued synthetic notices, child-owned
permissions/questions, final response, failure, subagent navigation, long
rendered content, and 240-message paged history.
All conversation data is synthetic. Displayed commands never execute.

In the `images` checkpoint, post `{"holdImages":["feedback/shots/s005-atrium.png"]}` to `/lab/files` before launch to hold a slow response past its demo timer. `releaseImages` for that path (or selecting another checkpoint) releases the waiting requests.

For a cold file download on a device with cached lab files, pass a unique `revision` to `POST /lab/files` alongside the range and throttle settings. It changes the fixture ETags; reuse the same revision after checkpoint selection to test a warm revalidation.

The `session-media` checkpoint spans three months (IDs carry their time) of photos, tool screenshots, image files, three videos (`recordings/drawer-demo.mp4`, `colour-check.mp4`, `zoom-sweep.mp4`), two voice notes (`recordings/voice-note.m4a`, `standup-note.m4a`, tones), a PDF path with a pasted log and labelled links for Session Media (docs/media.md); file reads honour ranges, so video and audio stream. Its last turn (`msg_lab_media_undo`) links a page that must stay out of the list once undone: `POST /api/session/ses_approval_root/revert/stage {"messageID": "msg_lab_media_undo"}`.

Long drawer titles: `POST /lab/other-session {"action":"long-titles"}` adds
seven recent sessions whose titles overrun the row (running, unread and idle)
beside short ones, for the drawer's title fade. `{"action":"many","count":40}`
adds that many older read rows below them (1–80), for a list several screens long.

Archived sessions: `{"action":"archived","count":60}` adds that many archived roots
(1–120, a day apart), which only `GET /api/session?archived=true` lists, searched
and paged as V2 does, for the Inbox Sidebar's Archived page (launch with
`OPENCODE_LAB_EXPERIMENTS=inbox-sidebar`). `PATCH /api/session/<id> {archived}`
archives or restores any of these other sessions (the long-title and many rows
too) with V2's events, and `DELETE` removes one.

Project icon fixtures use V2 `icon.url` data URLs. Harbor carries the real iOS
Icon Composer layer with the server's nested-image wrapper; Session lab uses the
OpenCode favicon. The drawer shows both.

## Start and review

`rich-link-arrival` puts a PR, a site and a post above a stable paragraph.
`-lab-link-preview-held YES` holds fixture metadata and icons until the Darwin
notification `ai.opencode.lab-link-previews.release`. The comparison test releases
it immediately after `markSyncPoint(.now)` so both builds load on the same beat.

```sh
python3 scripts/session-lab.py serve
open http://127.0.0.1:4110
```

Use a dedicated **iPhone 17 Pro Max** simulator with the app installed. Build with
an explicit simulator destination (not a global `-sdk` override, which can affect
host macro compilation):

```sh
xcodebuild build -project OpenCode.xcodeproj -scheme OpenCode \
  -configuration Debug -destination 'platform=iOS Simulator,id=<UDID>' \
  -derivedDataPath .lab-build CODE_SIGNING_ALLOWED=NO
xcrun simctl install <UDID> .lab-build/Build/Products/Debug-iphonesimulator/OpenCode.app
python3 scripts/session-lab.py open --device <UDID>
```

The `open` command launches the app. Use **Enter a Server Manually**, enter
`http://127.0.0.1:4110` with an empty password, and select **Session rendering lab**.
Pairing links intentionally reject loopback addresses, so use manual entry for
this simulator fixture. Keep Simulator alongside the control page. Click a
checkpoint, scroll the transcript, expand tools, and type in the composer. Prompt
sends use the fixture's REST/SSE contract, including optimistic queued sends
while a run is active and a simulated streamed reply; each idle send gets its own
reply message, placed after it as the server would. Native approval replies
work and are recorded in `/lab/state` with their owner, payload, and result.

Checkpoint selection clears approval receipts and restores its pending requests.
Most checkpoints share an initial message ID so transcript merging can rewind.
The `history` checkpoint is a separate 240-message dataset: reopen the app/session
when switching to it to avoid retaining rows from the previous scenario. Catalog
reproduction does this automatically. Switching checkpoints otherwise does not reset native scroll,
keyboard, or sheet presentation; dismiss a request sheet to inspect the chat.
The app consumes SSE with REST reconciliation and a slow watchdog. The
`tool-running` checkpoint is a held partial-output snapshot; `/lab/live-tool`
emits an SSE-only tool until its durable settlement (use `withImage: true` to
settle a read-image result into the open session), `/lab/table-stream`
(`intervalMs`, optional `wide`) streams a Markdown table whose trailing line lands
with run completion, `/lab/tool-burst` (`count`, `intervalMs`) grows one
"Used N Shell" group in place, `/lab/arrivals` (`intervalMs`) delivers a user message
from elsewhere, Working, a growing "Used N Shell" group, and a streamed reply to a
following reader, `/lab/turn` (`intervalMs`) adds a streamed paragraph, a read image's
collage, a shell notice folding into Updates, a second paragraph, and the reply's end, `/lab/showcase` (`{}`,
`showcase` checkpoint) plays the fixed, frame-comparable turn below, `/lab/stream-text` (`{cadence?: "steady"|"bursty"|"slow", scale?: 0.05..2.0, paragraphs?: 1|2}`, `stream-text` checkpoint) streams a deterministic assistant reply on the lab-scaled clock (`POST /lab/time-scale {scale}`) for `scripts/record-moment.sh`, `/lab/tall-arrival`
adds one reply taller than the screen in a single update, `/lab/catch-up` (`count`, long only) appends rows of mixed sizes with no
events, as if they arrived while the app was away (background and reopen it to refresh), `/lab/delegations` (`count`, `intervalMs`) steers voice delegations in from
elsewhere in quick succession, each answered with code, a table, an image, or tool groups,
`/lab/reply-delay` (`ms`) postpones streamed
replies until the next checkpoint selection, while `/lab/window-stream`
grows text over time. Read-tool image checkpoints return real `file` content
blocks with `data:image/png;base64,...` URIs, exercising the inline collage and
native swipe/zoom gallery without external image assets.
The `background-work` checkpoint leaves the session idle with a running subagent and two
background shells (served by `GET /api/shell`, with status and output pages), so the
capsule above the composer reads “1 subagent · 2 shells”. `/lab/background-work` ends that work (`{end: "now"}`, or `{end: "onMark", mark}`) and,
once ended, `{restartAfterMs}` starts the subagent again after a delay, so its capsule can
arrive while a test holds the list. `{counts: [subagents, shells]}` runs exactly that
many (0–6 subagents, 0–4 shells), announcing each start and end as the server does, so
the capsule's counts can step up and down (`LabCompareTests/testBackgroundWorkCounts`).
Launch with `-lab-glass-trace` to publish the background-work glass's on-screen frames
during each open and close, and add `-lab-count-trace` to follow the capsule resizing at
each change of counts (`count-<n>`, with `-coverage` and `-ink`: how far its words reach
past the glass).
The `background-jobs` checkpoint serves the experimental job API: `GET /api/experimental/job`
(`sessionID`, `descendants`, `kind`, `status`), `experimental.job.updated` (`{info: Job.Info}`)
as each job starts or settles, and `POST /api/experimental/job/<id>/cancel` (204; a running job
settles `cancelled`). Its transcript has the completed `execute` call that moved the script
`cm_lab_build` to the background (`metadata.jobID`; its code's first line names the row) and a
subagent card. `/lab/jobs` (`{scenario}`) runs `script` (that script), `subagent-shell` (the
subagent finished, but a shell it started runs on: a shell job owned by the child, listed by
`GET /api/shell` too), `all` (a running subagent with its subagent job, the script and a shell of
the session's own) or `none`, announcing each start and settle as the server does. Stop on the
subagent (`POST /api/session/<child>/interrupt`) ends it and its job. `/lab/state` lists `jobs`
and `jobCancels`. `/lab/jobs {settleSilently: id}` ends a running job without its event, as one
missed while the stream was down: only a re-read sees it, so a row stays until `/lab/reconnect`
drops the stream and the app's reconnect lists the jobs again.
The `shell-glyph` checkpoint leaves the session running a shell tool (`bun test --watch`) with a
background dev server beside it, so the capsule reads “1 shell”; `/lab/shell-glyph` (`{}`, about 29 s)
grows both captures bursty, then steady (800 B/s), then not at all, reporting its clock as `showcase`.
`scripts/lab-compare.sh <before> <after> --scenario shell-glyph` records it with the Used N group open.
The `spacing`, `spacing-pending`, `spacing-markdown`, and `spacing-cards` checkpoints
each fit one screen with every transcript row adjacency (prose between replies, Used N,
Working, steering, notices, Markdown blocks, cards, compaction, and the reply's copy
button), for measuring rendered gaps between screenshots.

The `subagent-notice` checkpoint leaves a subagent's completion in the inbox, in the shape a live server sends, after a reply; `/lab/deliver-notices` (`{}`) delivers it into history under the same ID and continues the run.

For refresh flicker, `/lab/live-tool` accepts `settleSibling: true`: text settles
while its sibling tool is still SSE-only, then the fixture replays a connection
handshake before completing the tool. DEBUG lab marks include each diffable
snapshot's stable row IDs, vanished rows, and rows restored within five seconds.

For steering promotion, `/lab/queue-tail` also accepts `pageDelayMs` (0...2000)
to let inbox and per-message reads overtake a captured history window, and
`holdPromotion` to hold delivery until a later request releases it. `admissionDelayMs` (0...10000, default 2000) sets how long a mid-run prompt's POST takes to be admitted, to act on a message while its send is in flight. `/lab/state` lists the inbox's undelivered IDs as `queuedInputs`, so a test can wait for delivery rather than sleep through it. DEBUG marks
include each user row’s prompt ID, phase, stable ID, insertion, reconfiguration,
and reload. See [transcript stability and promotion](../docs/transcript-flicker.md).
`/lab/idle-admission` (`{ms: 0...5000}`) holds an idle send in the inbox that long,
announced with `session.inbox.enqueued`, before its run's first step delivers it,
as the server does; inbox reads then list a message the transcript already shows.

The Session sheet's routes are served for the lab session: `PATCH /api/session/{id}`
(rename, announced with `session.renamed`; an empty title is Auto Rename, which
writes a title after 2 s, and a malformed body is a 400 as on the V2 server), `POST …/compact` (queued in the inbox,
then a running and completed compaction message), `POST …/fork` (a new root session
with the same history, deletable with `DELETE /api/session/ses_lab_fork`), and
`GET /api/experimental/session/{id}/export`. `/lab/context` takes
`{percent: 0…120 | null, cost?: number}`: it puts usage on the newest assistant
message against the fixture model's 400K window (`/api/model` reports `limit.context`)
and emits `session.step.ended` so an open app rereads it. `/lab/project`
(`{global: true}`) makes the session project-less. Server Voice reads
`/openapi.json` (which offers `POST /api/experimental/voice/session`) and
`GET /api/experimental/voice/models`; `/lab/voice-models` takes `{state: ready |
no-key | too-old | offline, delay?}` (no key lists unavailable models, too old 404s both,
offline answers 503; `delay`, 0–10 s, holds the models answer back like a slow server
just after launch). Checkpoint selection resets all of
them; `/lab/state` records the actions as `sheetActions`.

File attachments upload through the desktop contract: `/api/info` reports
`paths.tmp`, and `POST /api/experimental/fs/write` streams the raw body and
returns the resolved path (recorded as `uploads` in `/lab/state`). Prompts echo
their `metadata` and inline `data:` files, so sent messages render chips.
`/lab/upload` takes `mode` (`ok`, `fail` for a 500 after reading, `missing` for a
server without the route or `paths.tmp`) and `chunkDelayMs` to slow the body
read so upload progress is visible. The file UI tests pick from the simulator's
On My iPhone folder (`Q3 Launch Report.pdf`, `training-data.zip`,
`SessionView.swift`, `big-recording.mov`), which they fill themselves
(`OpenCodeUITests/OnMyiPhoneFiles.swift`), and a video added with `xcrun simctl addmedia`.

Created sessions: `POST /api/session` creates `ses_lab_report_N` sessions (listed first among roots, renamed with `PATCH`, deleted with `DELETE`, and without a model until `POST …/model` sets one), and their `/prompt` accepts bodies up to 4 MB. They outlive checkpoint selection; `/lab/state` lists them as `reportSessions` and each prompt's text, delivery, inline files, and upload attachments as `reportPrompts`.

Failed sends: **Fail Next Send** on the control page (or `/lab/send-failures`, `{count, status?}`) answers the next N session prompts with a 502 (or `status`) before the fixture sees them, as a proxy dropping the request does. The app retries a 5xx itself with backoff, so a test of the failed-send UI passes a 4xx. Like the server, the fixture admits a prompt ID once, so a retry of one that landed returns the first admission. `/lab/state` lists every prompt POST as `promptPosts` (`id`, `outcome`: `failed`, `admitted`, or `duplicate`); an admitted one also has its `delivery`, whether a run was `running`, the session's `model` as it arrived (what an idle send or a steer runs on) and, for one that waited in the inbox, `deliveredModel` (what its turn started on). `running` and `sessionModel` give the fixture's state now; `modelSwitches` lists each `POST …/model` that changed it.

A session whose folder is gone (a removed worktree): `/lab/folder-gone` (`{"directory": "/fixture/approval-playground/.worktrees/x"}`, or `null`; a checkpoint clears it) sets the root session's folder outside its project and answers its prompts with 404 `LocationNotFoundError` (`outcome: folder-gone`). `POST /api/session/{id}/move` moves it to `{directory}` after 0.6 s and emits `session.moved`, ending the 404s when moved back to the project's folder; `/lab/state` reports `goneFolder` and `moves`.

Refused credentials: `/lab/auth` (`{"reject": true}`) answers every `/api/` request with a 401 and ends live event streams, so the app's reconnect meets the 401 as with a changed password; `{"reject": false}` (or selecting a checkpoint) lets it in again.
`/lab/latency` (`{"ms": 600}`) holds every `/api/` read that long, as a slow link does (a server switch then plays out over a few seconds); `{"ms": 0}` or a checkpoint clears it. `eventMs` also holds the event stream's handshake, so a resume's read ends before the stream connects and the reconnect reads again (back-to-back reads, `TitleLoadingCompareTests`).

## Before and after

Every visible UI change ships with a synchronized before/after: one UI test,
compiled once, run unchanged against the base build and the branch, and the two
recordings cut on a marker the test itself emits, so frame N is the same moment
on both sides and the only difference is the change.

```sh
scripts/lab-compare.sh --test BackgroundWorkCompareTests/testBackgroundWorkPanel   # anomaly/main vs this checkout
scripts/lab-compare.sh anomaly/main ../opencode-ios-my-task --test MyTests/testThing --slow 4
scripts/lab-compare.sh                                                  # the lab's showcase turn
scripts/lab-compare.sh --single-lease 0503bdcf 6095cf44 --test LabCompareTests/testReturnToASessionWithANewMessage
scripts/lab-compare.sh [<before>] [<after>] [--test Class/method | --scenario showcase|shell-glyph] [--tests <ref-or-worktree>]
    [--appearance dark|light] [--name NAME] [--out DIR] [--pre S] [--tail S] [--slow N] [--caption TEXT] [--env KEY=VALUE]... [--no-sheet] [--stack-only] [--single-lease]
```

`<before>` defaults to `anomaly/main` and `<after>` to the script's own checkout.
Either may be a ref (built in a detached worktree under
`$TMPDIR/opencode/lab-compare/src`, cached by commit; remove those with
`git worktree remove`) or a worktree path (built as it stands, uncommitted changes
included); `--single-lease` stages two immutable commit bundles (`<before>`, `<after>`)
against a clean `HEAD` checkout (`--tests`, default: `$ROOT`) into a per-run stage
folder and runs build, record, and cut inside one `~/bin/mac-sim-lease` grant. Each builds into its own DerivedData. The UI tests and the session lab
come from `--tests` (default: the script's checkout), so a test written on your
branch also drives the base build. Inside one `~/bin/mac-sim-lease` (it queues,
and every build runs inside it), each side in turn: the test runner is pointed at
that side's app, `simctl io recordVideo` records while
`xcodebuild test-without-building -only-testing:OpenCodeUITests/<test>` runs, on the
same simulator, in the same appearance (dark unless `--appearance light`; the
simulator's and the app's `-lab-interface-style`), with a 9:41 status bar and a
fresh lab checkpoint. Both sides still record so raw `.mov` and `.xcresult`
diagnostics are preserved when a side fails, but any non-zero `xcodebuild` exit,
failed or skipped test, or missing `Passed` result for the requested `OpenCodeUITests/<test>`
case fails the run before any comparison video is published.

Outputs, in `$TMPDIR/opencode/lab-capture-publications.noindex/runs/<name>-<run-id>` (or `<out>/runs/<name>-<run-id>`),
atomically published into that run's own immutable folder only after every sync
point has landed on the same frame on both sides (never deleting or overwriting
earlier runs or existing files under `<out>`):

- `<name>.mp4`: Before | After side by side, labelled in small text, 1196 px wide;
  `--caption "Message sent from a voice call"` adds one small line below, saying what
  the viewer is watching.
- `<name>-before.mp4`, `<name>-after.mp4`: each side alone, the same frames.
- `<name>-slow<N>x.mp4` with `--slow N`.
- `<name>-sync.png`: the six frames around the first sync point, before above
  after, with the marker still showing: the magenta must sit in the same column.
- `<name>-sync.json`: the frames each side shows its sync points on
  (`markerOffsetFrames` must all be 0, or the script fails) and how many ms after
  each the build's screen first changed.
- `<name>-sheet.png`: both sides every 2 s (`--no-sheet` skips it).

Every video is phone-safe: constant 60 fps (simctl's movies carry broken
timestamps, which otherwise reach the output as `r_frame_rate=1000000/1` and won't
play on an iPhone), h264 High, yuv420p, even dimensions, `+faststart`, no audio. A
final `ffprobe` check refuses to publish any file that isn't.

The run fails, writing no video, when a test emits no sync point, never calls
`markSyncEnd()`, marks a different number of times on the two sides, or when any
sync point lands on different frames or a hold repeats a marker.

`--stack-only` recuts from the last recordings of `--name`.

### How the sync works

`scripts/lab-sync-marker.m` is compiled for the simulator and injected into the app
under test (`DYLD_INSERT_LIBRARIES`, added by `FixtureUITestCase.launch` only when
lab-compare runs the test), so any build, however old, shows the same marker
without app code. `markSyncPoint()` arms it over a Darwin notification and waits
for the app to confirm; the next touch-down the app receives draws a small magenta
rectangle in the status bar, between the clock and the Dynamic Island, in the same
run loop turn, for 0.1 s. `markSyncPoint(.now)` flashes at once, for a scenario
started through the lab rather than a touch; `markSyncEnd()` flashes green and
waits for it to show. lab-compare finds the first frame of every flash in each
recording and cuts one segment per sync point: each is shifted so its sync point
lands exactly on the 60 fps grid, runs to the next sync point (the first starts
`--pre` seconds early, default 1; the last runs to the green plus `--tail`, default
0.6), and takes the slower side's length, the faster side holding its last frame.
Because the test marks only with the app at rest, that hold is invisible, and every
action, not just the first, starts on the same frame on both sides. XCUITest's own
latency between a call and its touch varies by hundreds of milliseconds, so lining
up only the first action and timing the rest would drift. The markers are painted
out of the final videos. Nothing is guessed from host clocks. (simctl's movies
carry broken dts; every ffmpeg read uses `-fflags +igndts` so frames keep their
real times.)

### Writing a comparison test

Put it in `OpenCodeUITests` (`LabCompareTests` in `LabCompare.swift` holds the
examples) and keep it runnable on the base build:

```swift
func testBackgroundWorkPanel() async throws {
  try await openLabSession("background-work")         // FixtureUITestCase.launch loads the marker
  let capsule = app.buttons["background-activity"]
  XCTAssertTrue(capsule.waitForExistence(timeout: 8))
  try await waitUntilStill([capsule])                  // at rest before each mark
  try await markSyncPoint()                            // align on the next touch…
  tap(capsule)                                         // …this one
  let panel = app.descendants(matching: .any)["background-work-panel"]
  XCTAssertTrue(panel.waitForExistence(timeout: 5))
  try await waitUntilStill([panel])
  try await markSyncPoint()                            // and on the close
  app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
  try await waitUntil(timeout: 5) { !panel.exists }
  try await Task.sleep(for: .seconds(1))
  try await markSyncEnd()
}
```

- Skip outside lab-compare (`LabCompare.isRecording`; `LabCompareTests.setUp` does
  it for the whole class) so the regular suite never runs a recording.
- Launch through `start`/`connect`/`launch`: they add the marker and the
  comparison's appearance. Don't pass `-lab-interface-style` unless the comparison
  is about one appearance.
- Mark before every action, with the app at rest, immediately before it: `tap(_:)`
  scrolls first when its target isn't hittable, and that swipe would be the touch.
  Both sides must mark the same number of times.
- Assert only what the script needs to go on (`waitForExistence`), never the new
  behaviour, so the base build plays the same script instead of failing early.
- Drive the app the way a person does: plain taps, swipes and typing on
  accessibility identifiers and labels both builds have, and lab endpoints for the
  server side. If the base build lacks a hook the branch added (a new identifier,
  a `-lab-…` argument, a trace, a fixture endpoint), don't use it: find the element
  by a label or coordinate both builds share, and keep any new scenario or fixture
  in the branch's `session-lab.py`, which serves both builds because the lab always
  comes from `--tests`. When the base is too old for the branch's tests to build
  against its behaviour at all, run lab-compare from a checkout whose tests suit
  both (`--tests <ref-or-worktree>`).

`LabCompareTests/testOutsideSend` is the server-timed kind: a message sent from
outside the composer (as a voice call's agent sends one) into the idle `long`
session through `/lab/outside-send` (`{pageDelayMs?, thinkMs?}`: the server admits,
delivers and starts the run at once, the newest-page read is held `pageDelayMs`, the
reply streams after `thinkMs`). It marks `.now` as it sends and again at a fixed time
on the lab's clock as the reply settles, never when a poll happens to notice.

Without `--test`, lab-compare runs `LabCompareTests/testScenario`, which opens the
lab session at the `--scenario` checkpoint (`showcase`, or `shell-glyph` with
`-lab-expand-tools`; its table holds each scenario's launch arguments), marks `.now`
as it posts `/lab/<scenario>`, and marks the end when the lab reports it finished.

`/lab/showcase` is about 38 s: two runs with the same shape. Each has a user message
from elsewhere, Working, a Used N Shell group growing 1 → 3, prose at 40 words/s
with a heading, a list and inline code, a subagent card running then finished, a
background shell, a steering message that promotes, a permission (run 1) or a
question (run 2) that appears and resolves, a read whose two images form a collage,
the shell's exit notice folding into that group, a code block, a table, a math
block, a second paragraph with links that become cards, and the reply's end; run 2's
lead adds a numbered list and a Mermaid block. Every event has a fixed offset from
t=0 against one monotonic clock (a late event never delays the rest) and fixed
content; `/lab/state` reports `showcase` (`startedAt` in host epoch ms,
`durationMs`, `active`, `fired`, and `lateMs`, the worst lateness). Math and Mermaid
render as text until the app renders them.

## Timeline playground

Watch the real app while you trigger transcript events on demand:

```sh
scripts/timeline-playground.sh            # Ctrl-C stops the lab; the simulator stays
scripts/timeline-playground.sh --detach   # keep the lab running in the background
scripts/timeline-playground.sh --no-build # skip the Debug build and install
scripts/timeline-playground.sh --stop     # stop a detached lab
scripts/timeline-playground.sh --show-simulator  # also open the Simulator window
```

One page does everything: `/lab/panel` streams the simulator's screen on the left
(click, drag, scroll and type there to use the app) beside the event buttons. The
stream is [serve-sim](https://github.com/EvanBacon/serve-sim) (Apache-2.0;
`bun add -g serve-sim`), which the lab starts while a panel tab is open and stops
15 s after the last one closes or hides; its log is `.lab-output/live-view.log`.

It boots a dedicated **Timeline Playground** simulator (iPhone 17 Pro Max), builds
into `.lab-build`, serves the lab on the first free port in 5900–5949 at the
`playground` checkpoint, launches the app into the lab session the way the UI
tests do, and opens `/lab/panel`; `--show-simulator` also shows the device (Simulator, or
Device Hub on Xcode 27). The lab log is `.lab-output/timeline-playground.log`.

The panel posts `/lab/play` with `{action, tps, delayMs, everyMs}`: replies (short,
long, table, code, image), a tool, a burst that grows one Used N group, a subagent
card, a failing tool, a user message from elsewhere, steering and queued messages
that deliver and get answered, a voice delegation, a permission or question that
holds the run until answered, a compaction, a failed run, Working on and off, and a
continuous mode that cycles through events every N seconds. Events overlap freely
and settle into REST as the server would. Token speed applies live; the event delay
scales tool durations and pending holds. Light and Dark run
`xcrun simctl ui <device> appearance` through `/lab/appearance`; Reset Session
selects the checkpoint again. The app's Stop button interrupts the parent's playground run.
Subagent tool calls return immediately. The child stays active until it finishes (or
End Subagent releases a held glyph), then reports to the parent in a synthetic message.

Voice Message delivers a Voice message at once (Voice Steering sends it as a pending
steering message first) and Agent Message delivers a prompt another session's agent
forwarded, to show the inner glow agents' messages arrive with; Replay Reveal plays it
again on the newest one, and `-lab-reveal-slowmo N` slows it. The Status Orb buttons hold a
subagent running and post Darwin notifications that the Debug app's status orbs follow:
one state each, Realistic Turns for the prototype's three-turn showcase, Live Signals to
hand them back to real events (the Subagent button's child thinks, calls tools and
streams), 120 pt Preview, and End Subagent. UI tests post the same notifications themselves.
Launch with `-lab-expand-tools` to open Used N groups for captures.

## Agent controls and evidence

For repeatable light/dark builds, historical captures, and actual-web comparisons,
prefer the [review catalog](../tools/session-review/README.md):

```sh
python3 tools/session-review/lab.py up
python3 tools/session-review/lab.py reproduce session/history
```

The separate session-drawer demo uses a real isolated V2 server with
OpenCode Drive simulated model output; see the review guide's home-demo section.

```sh
python3 scripts/session-lab.py list
python3 scripts/session-lab.py show markdown
python3 scripts/session-lab.py next
python3 scripts/session-lab.py state
python3 scripts/session-lab.py capture --device <UDID> --output .lab-output/markdown.png
```

Commands emit JSON; failure exits with status 1. Supply `--port <port>` **before**
the command to select another lab. Control commands verify the target lab identity
before mutating it. Captures refuse overwrite and write a sibling JSON record
containing checkpoint, source revision/dirty state, simulator ID, and receipts.
Source revision is not proof of the installed build revision: keep the build log
and use matched builds for comparisons. Wait until the native app shows the
checkpoint before capturing; fixture acceptance is not UI readiness.

Use `xcrun simctl io <UDID> recordVideo <path.mp4>` for a native recording; stop it
with SIGINT to finalize. Match appearance, device, keyboard, text size, and scroll
position for before/after captures. The fixture does not automatically collect
those presentation settings or assert native UI state.

## Verify and stop

```sh
python3 -m unittest discover -s scripts -p 'test_session_lab.py' -v
```

With the fixture running, exercise the real app's navigation, checkpoint updates,
native question sheet, and rewind on the dedicated simulator:

```sh
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCodeApprovals \
  -destination 'platform=iOS Simulator,id=<UDID>' -derivedDataPath .lab-build \
  -parallel-testing-enabled NO -only-testing:OpenCodeUITests/SessionLabTests \
  -resultBundlePath .lab-output/session-lab.xcresult CODE_SIGNING_ALLOWED=NO
```

The test attaches native screenshots to the result bundle. Use a fresh result
bundle path on repeat runs. It resets the shared lab, so don't run it during a
manual review. The default approval suite still uses its separate fixture port.

These checks exercise actual HTTP and SSE, checkpoint replay, stable transcript
identity, active state, image previews, approval validation/receipts, and
rejected fixture controls.
The fixture follows the existing iOS approval fixture contract; this is not proof
of compatibility with every future OpenCode V2 server. The simulated streams
do not run an LLM; use the opt-in live-server probes for real-server behavior.

Stop the fixture with Ctrl-C. Shut down only the dedicated lab simulator when
finished. `.lab-build/` and `.lab-output/` are ignored local artifacts.

SessionLab UI tests launch the app with `OPENCODE_LAB_DICTATION=1`, a DEBUG-only
scripted dictation stream with the live client's shape, so composer overflow is
testable without a microphone.

## Workload recording and replay

`scripts/record-workload.py` captures a read-only window of Kit's local managed
`opencode2` service (`~/.local/state/opencode/service.json`) so performance and
motion passes can run against realistic session counts, subagent family trees,
message payload sizes, and concurrent SSE streaming bursts.

### Record and sanitize

```sh
# Record a 20-minute live window (checkpoints every 30 s to disk):
python3 scripts/record-workload.py --duration 1200 \
  --output ~/code/home/artifacts/workload-recordings/workload-20m.json

# Regenerate the small committed synthetic sample:
python3 scripts/record-workload.py --synthetic \
  --output perf/fixtures/workload-sample.json
```

Privacy guarantees (enforced in memory before any bytes touch disk):

- **Read-only:** only `GET` requests and `/api/event` SSE subscription; never
  sends prompts, mutates sessions, answers requests, or starts runs.
- **Bounded location-scoped reads:** queries `/api/permission/request`,
  `/api/form`, and `/api/shell` only for the bounded hot directory set
  (`HomeFeature.attentionDirectories`, at most 8 directories), never fanning out
  across historical directories.
- **Structure-preserving text sanitization:** every word run in user/assistant
  messages, streaming deltas, reasoning blocks, titles, summaries, commands, and
  tool outputs is replaced deterministically from a fixed neutral vocabulary with
  a word of the exact same character length, preserving Markdown headings,
  bullet/numbered/task lists (`- [x]`), blockquotes, code fences and syntax
  keywords, tables (`| --- |`), line counts, and emojis.
- **Consistent IDs, paths, and fictional models:** OpenCode IDs (`ses_`, `msg_`,
  `call_`, `sh_`, `prj_`) are consistently remapped while preserving their 12-hex
  timestamp prefix; filesystem paths map to `/fixture/workspace/project-NN/...`
  keeping file extensions; models and providers map to the fictional catalog
  (`cirrus-4`, `basalt-pro`, `ember-3`, `quill-coder`, `lumen-r1`); inline images
  are replaced with synthetic lab PNGs.
- **Storage:** real recordings live only under
  `~/code/home/artifacts/workload-recordings/` (never committed or published)
  alongside a sibling `.stats.json` summary of session, family, stream, delta,
  tool, and REST latency distributions.

### Replay in the session lab

`scripts/session-lab.py` serves any workload recording (or
`perf/fixtures/workload-sample.json` by default) on the `replay` checkpoint,
keeping REST state (`/api/session`, family `parentID` queries,
`/api/session/active`, `/message`, `/inbox`, `/api/shell`, `/api/project`,
`/api/model`) in lockstep with timed SSE events at any speed multiplier (`0.5`,
`1`, `2`, `4`, …) and optional continuous looping:

```sh
# Start the lab serving a recording at 2x speed, looping continuously:
python3 scripts/session-lab.py --port 4110 serve \
  --replay ~/code/home/artifacts/workload-recordings/workload-2026-10-13-20m.json \
  --speed 2.0 --loop

# Or control replay on a running session-lab server:
python3 scripts/session-lab.py --port 4110 replay \
  ~/code/home/artifacts/workload-recordings/workload-2026-10-13-20m.json \
  --speed 4.0 --loop
python3 scripts/session-lab.py --port 4110 replay --action reset --speed 0.5
python3 scripts/session-lab.py --port 4110 replay --action stop
```

From an XCUITest or script, post to `/lab/replay`:

```sh
curl -s http://127.0.0.1:4110/lab/replay \
  -H 'Content-Type: application/json' \
  -d '{"file":"/Users/kit/code/home/artifacts/workload-recordings/workload-2026-10-13-20m.json","speed":2.0,"loop":true,"action":"start"}'
```

`/lab/state` reports `replay` (`active`, `file`, `speed`, `loop`, `durationMs`,
`elapsedMs`, `firedEvents`, `totalEvents`, `loopsCompleted`, `lateMs`,
`primaryRootSessionID`, `rootSessionCount`, `totalSessionCount`,
`activeSessionCount`). Run `SessionLabTests/testWorkloadReplayDrivesDrawerAndBusySession`
(optionally with `TEST_RUNNER_WORKLOAD_REPLAY_FILE=<path>`) to drive the drawer
and busy session in the simulator.

## Motion jump tooling

Three complementary detectors catch non-smooth animations (`pop-in`, `pop-out`,
`snap`, `offset-jump`, `height-snap`, `duplicate`, `order`, `overlap`, `flash`,
and `position-step`); see [docs/motion-tooling.md](../docs/motion-tooling.md).

### 1. Live in-app Motion Watch (`MotionWatch`)

Turn on **Settings → Diagnostics → Developer Mode → Motion Watch** (or pass
`-lab-motion-watch` in Debug). When off, `TranscriptMotionTrace.isActive` is a
single relaxed atomic load with zero display link or allocations. When on,
`TranscriptMotionTrace` wakes before snapshot applies, disclosures, scrolls,
motion links, and drawer gestures/springs, samples visible rows' presentation
frames, and pauses after 1.2 s of stillness. `MotionWatch` runs
`MotionAuditDetector.Scanner` live and records each jump with row kinds, stable
IDs (never message content), and the 2 s (`[-1 s, +1 s]`) window of surrounding
frames into Diagnostics and `TraceUploadsFeature` (`motion-jumps.json` and
`motion-jumps.txt`).

### 2. Video jump analyzer (`scripts/find-jumps.py`)

Analyzes a 60 fps iPhone `ScreenRecording` or simulator capture by compensating
for vertical scrolling via windowed 2D FFT phase correlation on the transcript
region and flagging local 1–2 frame pop-ins, pop-outs, flashes, and position
steps:

```sh
python3 scripts/find-jumps.py path/to/recording.mp4 \
  --sheet ~/code/home/artifacts/2026-10-13-jumps-sheet.jpg \
  --json ~/code/home/artifacts/2026-10-13-jumps.json
```

### 3. Automated lab motion sweep (`scripts/motion-audit.sh`)

Runs `OpenCodeUITests/MotionAuditTests` across scenarios (send, steer/queue/promotion,
tool disclosures, tool images, compaction, model switch + level picker, link
previews, day stamps, New divider return matrix, Catch Up, drawer switching,
subagent push/pop, keyboard up/down, background-work capsule, and workload
replay) in light and dark with `-lab-motion-trace`, `-lab-scroll-trace`,
`-lab-glass-trace`, `-lab-count-trace`, `-lab-promotion-trace`, and
`-lab-working-trace`:

```sh
MAC_REMOTE_FORCE=1 ~/bin/mac-sim-lease -- scripts/motion-audit.sh --report-only
MAC_REMOTE_FORCE=1 ~/bin/mac-sim-lease -- scripts/motion-audit.sh --report-only \
  --only testWorkloadReplay,testSteeringPromotesAndQueuedDelivers
# One return shape's eight combinations (a trailing * selects by prefix):
MAC_REMOTE_FORCE=1 ~/bin/mac-sim-lease -- scripts/motion-audit.sh --only 'testReturnToALongReply*'
```

Every test goes to `xcodebuild` as its own `-only-testing`, so on a mac-remote
worker (a lease offloaded from the Pro, or `hivemind run --worker mini
--transparent -- scripts/motion-audit.sh` from the Studio) the suite is sharded
across up to four simulators, each with its own lab. A lease taken on the
Studio itself runs locally on one simulator. Scenarios wait on
`/lab/motion-quiet` (the lab session's page reads and the newest motion-trace
frame) instead of fixed pauses, capped at the pause each replaced.
