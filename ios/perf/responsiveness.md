# Drawer and transcript responsiveness

Current navigation is drawer-only: launch restores the remembered session (or a
draft), and session switching happens in the Pinned/Recents drawer. References
to Home rows below are retained measurement history from the former list UI.

## Time to first content (2026-09-17, phase 2)

Seven cold-process runs per exact RTT with zero jitter on the iPhone 17 Pro Max
simulator. `session_first_frame` now fires only when transcript items are
present; the no-skeleton UI otherwise made an empty scroll view look like
content. The uncached scenarios disable the new disk transcript cache. The
persisted scenario seeds `ses_gauntlet_01`, kills the app, then relaunches.

### Final result

| Path | RTT 0 p50 (p95) | RTT 180 p50 (p95) | RTT 500 p50 (p95) |
| --- | ---: | ---: | ---: |
| uncached before | 330 (364) | 486 (510) | 813 (913)¹ |
| uncached after H2 + H3 | **228 (231)** | **253 (265)** | **587 (591)** |
| persisted kill → relaunch → tap | **159 (166)** | **159 (173)** | **159 (164)** |
| cold launch → Home row, before | 389 (444) | 371 (416) | — |
| cold launch → Home row, persisted cache | 391 (401) | 392 (399) | 392 (407) |

¹ The RTT-500 baseline is the seven-run phase-1 value; the post-rebase baseline
was rerun at the phase-2 target RTTs (0 and 180). Final RTT 500 is seven runs.

Before first uncached content, all 14 final RTT-0/180 timelines contain exactly
one request: `/api/session/ses_gauntlet_01/message?limit=30`. Tap-time loading
starts before navigation; the destination owns that in-flight result instead of
issuing another. Models, family discovery, pending requests, inbox, dictation
preparation, metadata/read receipt, and polling start after the first content
frame. Persisted opens render before any request reaches the fixture.

### Hypothesis decisions

| Hypothesis | Before | After | Decision |
| --- | --- | --- | --- |
| H2 tap-time transcript | 330 / 486 ms @0/180 | 266 / 469 ms with immediate navigation | keep: removes the ~220ms request-start delay; a faster 203 / 405ms variant that waited for the response before navigating was rejected as benchmark gaming |
| H3 critical lane | 266 / 469 ms @0/180 | **228 / 253 ms** | keep: one pre-frame request, no duplicate transcript, RTT-180 target met |
| H1 protected disk snapshots | 228 / 253 / 587 ms @0/180/500 uncached | **159 / 159 / 159 ms** persisted | keep: versioned, `updatedAt` invalidation, newest-three + last-opened, 16-entry/4MB cap, complete file protection |
| H5 cold Home local cost | 389ms @0 | 391ms with persisted cache | reject: `app_launch → app_store_ready` 83ms, then 219ms to Home task and 98ms to first row; the ≥300ms remainder is SwiftUI/application launch work, and changing the concurrently edited Home composition would be architectural churn |

The transcript snapshot fixture encoded to 17KB. Unit coverage round-trips text,
markdown/code and compaction items, rejects a mismatched server, and invalidates
when the session's `updatedAt` changes.

## Goal
Keep the drawer's running/attention state and the transcript in step with the server
over a phone-grade link. Symptoms on device: spinner before a transcript appears,
drawer indicators missing after returning from a chat, everything a beat behind. (The session
drawer has since replaced popping back; the same indicators drive its rows, and
an uncached transcript now leaves the scroll region empty while it loads.)

Plan history lives in git (`docs/plans/ios-responsiveness-autoresearch.md`, removed Oct 20).
Harness: `scripts/GAUNTLET.md` (`scripts/gauntlet-fixture.py` + `GauntletTests`).

## Method (2026-09-17, iPhone 17 Pro Max simulator, Xcode 27.0)

Marks, pairing and the link model are described in `scripts/GAUNTLET.md`.
"Before" = the same build with the four changes disabled by a one-line toggle
each; the numbers below are single passes of the five timing scenarios, so treat
±30ms as noise.

## First-content diagnosis (2026-09-17)

Seven cold-process runs per exact RTT (zero jitter), using a saved server and an
encoded `CachedHomeSnapshot`; seven separate uncached opens of the 60-message
`ses_gauntlet_01` transcript per RTT. XCUITest storage is process-local, so the
DEBUG launch seam injects the same Codable snapshot that production restores
from Caches. Marks and request spans share the fixture clock.

| Target | RTT 0 p50 (p95) | RTT 180 p50 (p95) | RTT 500 p50 (p95) |
| --- | ---: | ---: | ---: |
| cold launch → first Home row | 473 (513) | 362 (409) | 536 (640) |
| non-prefetched tap → transcript frame | 336 (451) | 568 (749) | 813 (913) |
| transcript decode (30 messages / 6,029 bytes) | 9 (12) | 10 (12) | 7 (13) |
| `session_data` → layout done | 82 (94) | 74 (97) | 65 (84) |

Every cold Home row rendered before any request reached the fixture (0/21
launches had a pre-row read): the disk snapshot removes the network from this
critical path. The uncached session waits for the complete `limit=30` response
and decode, then draws only the newest 20 items; no permission, form, inbox,
model, family, or history-page response gates the first transcript frame.

Open starts eight independent HTTP reads (transcript; model; session metadata;
family active + children; permission + legacy question + form), plus sequential
model-default, inbox, and metadata-triggered duplicate-transcript reads. The
fixture and task metrics reported HTTP/1.1. At RTT 500 exactly six requests made
the first wave; the rest began about one RTT later, matching the default
per-host HTTP/1.1 connection cap. The critical transcript happened to occupy the
first wave, but the duplicate transcript and nonvisual follow-ups add contention.

| Target | Before p50 (p95) | After p50 (p95) |
| --- | --- | --- |
| `open` row tap → first transcript frame, all links | 159 (454) | **32** (618¹) |
| `ask` permission.asked → Needs You dot @0 / 60 / 180 | 273 / 422 / 763² | **103 / 88 / 105** |
| `start` execution.started → spinner @0 / 60 / 180 | 93 / 90 / 91 | 89 / 73 / 113 |
| `end` execution.succeeded → spinner gone, lone session @180 | 259 | 242 |
| run started mid-snapshot still shown after snapshot lands | **fails** (row erased; `end` mark missing) | passes |
| `send` tap → prompt admitted @180 | 235 | 269 |

¹ The two cold opens in the run were rows the prefetch hadn't reached yet
(oldest session tapped immediately after connect). Every prefetched row opened
in 30–36ms regardless of link.
² From the earlier pass with only hypothesis 7 disabled; the toggle for it
failed to apply in the combined baseline run, whose `ask` numbers (110/91/152)
therefore show it on.

## Experiments

| Hypothesis | Change | Decision |
| --- | --- | --- |
| 1. First open is fetch-bound | After each snapshot, prefetch the newest 30 messages for the three most likely rows (Needs You / running first, then recency), staggered 50ms, never regressing a longer cache entry. Successive Home visits keep filling the cache. | keep: open 159 → 32ms |
| 2. A snapshot in flight erases a run that started after its `active` read | Record execution events from the moment a refresh is triggered and re-apply them over the snapshot (`activeUpdatesDuringRefresh`). | keep: race test flips fail → pass |
| 6. Stream death on background blanks Home | A live stream dropping → `.reconnecting` (retry is 1s away) and indicators stay visible while reconnecting *if this process has had a live stream*; a second failure is `.disconnected`. Foregrounding restarts the stream unconditionally instead of trusting the 90s URLSession timeout (a cheap handshake whose refresh coalesces with the retry's). Cached cold launch and a failed refresh still hide indicators. | keep (unit-tested; not a gauntlet target yet) |
| 7. Needs You waits on a 3-request fan-out | Light the dot from `permission.asked`/`form.created` when the owner is a listed root; the debounced refetch still settles removals and child-owned requests. | keep: ask 763 → 105ms @180 |

## Server-side cost of Home attention (found 2026-09-17)

Every location-scoped read (`/api/permission/request`, `/api/form`,
`/api/question/request` with `location[directory]`) makes V2 boot that
directory's full service graph — MCP servers, watchers, plugins — and cache it
for an hour. `requestHomeAttention` asked about *every* distinct directory in
the session list on each refresh: 152 historical directories booted 152 graphs
and ~900 child processes (~38 GiB) on the dev Mac. There is no cross-location
aggregate route; the session-scoped `permission`/`form` routes resolve and boot
the session's location too.

Fix: the reducer computes a hot set — running roots, roots already flagged,
and the open session, by recency, capped at `attentionDirectoryLimit` (8) — and
the client only queries those. A request can only pend inside a booted graph
and a session blocked on one is still running, so idle history cannot hold
one; `permission.asked`/`form.created` events flag a root first, which pulls
its directory into the next refresh. Trade-off: a form created for an idle
session in an already-booted location is not discovered on a cold launch until
its event arrives. `attentionRefreshQueriesOnlyHotDirectoriesWithinAStrictBound`
guards the bound.

## Not changed, and why

- `resolve` → dot cleared still costs ~RTT×3 (246/412/753). Removing on `*.replied`
  needs a per-request store to avoid clearing a row that has another pending
  request; a brief flicker is worse than a lingering dot. Follow-up: mirror the
  web client's `permission`/`form` lists in Home.
- `send` is bounded by one POST round trip; the bubble itself is drawn at tap
  time. Client-minted-ID acknowledgement (hypothesis 4) would only change the
  retirement path, not this number.
- SSE batching (5) and retiring the 2s/3s polls when the stream is healthy (8)
  are unmeasured; the fixture emits a few events per second at most, so a
  token-stream scenario is needed first.
- The transcript cache is still in-memory; a cold launch pays one fetch for the
  first open. Persisting it next to `CachedHomeSnapshot` is the obvious next
  step for `open`.

## Dead ends

- Signalling "snapshot requested" as its own action so the recording window
  started exactly at the fetch: `@Shared` state makes the intermediate step
  untestable in `TestStore`, and events during the 250ms debounce predate the
  read anyway, so re-applying them is idempotent. Recording from the trigger
  is simpler and equivalent.
- Measuring with XCUITest polls alone: 100ms resolution swamps everything but
  the fan-out cases. The shared-clock marks are the number; XCUITest is the gate.

## Heavy sessions (2026-09-19)

### Method

`perf/fixtures/heavy-session-messages.json` is the captured 200-message,
3,195,550-byte response from the largest known session, with home paths
redacted. The gauntlet exposes it as `ses_gauntlet_heavy` with the production
descending `limit`/`cursor` contract. It delays each request by the configured
RTT and throttles response writes to the profile bandwidth. Identity and gzip
transfer are explicit fixture modes so the current phone proxy and a
compression-preserving proxy can be compared without changing the payload.

`GauntletTests.testMeasureHeavySessionOpen` searches for the old heavy row so it
is outside the newest-three prefetch set, taps it, and records
`session_first_frame`, `session_layout_done`, compressed/raw bytes completed
before the frame, and the largest `transcript_decode_start` → `_end` span. Each
cell is five process-cold runs on the iPhone 17 Pro Max iOS 26.5 simulator.
Uncached runs disable transcript disk storage. Cached runs seed the production
snapshot once, terminate the app, and reopen it five times. Fixture profiles:
`wifi-tailnet` = 40ms / 20Mbps; `cellular` = 180ms / 3Mbps, both with zero jitter.

### Baseline: identity transfer, initial limit 30

| Profile | Cache | First frame p50 (p95) | Layout done p50 (p95) | Wire bytes p50 | Peak decode |
| --- | --- | ---: | ---: | ---: | ---: |
| wifi-tailnet | uncached | 422ms (456) | 423ms (456) | 464,187 | 7ms |
| cellular | uncached | 2,077ms (2,119) | 2,077ms (2,119) | 928,374¹ | 13ms |
| wifi-tailnet | seeded disk cache | 60ms (480) | 60ms (480) | 0 | 9ms |
| cellular | seeded disk cache | 61ms (2,110) | 61ms (2,110) | 0 | 21ms |

¹ Two identical 464,187-byte transcript reads completed before the cellular
first frame. The benchmark records the observed wire cost rather than hiding the
duplicate; subsequent experiments must preserve or improve it.

Evidence: `.lab-output/heavy-baseline.xcresult` and
`.lab-output/heavy-baseline-report.json` (local, uncommitted run artifacts).

### Experiments

| Hypothesis | Before | After | Decision |
| --- | --- | --- | --- |
| H1 preserve upstream gzip through the Tailscale proxy | identity: 422 / 2,077ms p50 and 464,187 / 928,374 bytes @ Wi‑Fi/cellular | gzip: **340 / 1,548ms** p50 and **320,933 / 641,866 bytes** | keep: 19% / 25% faster and 31% fewer bytes; Bun 1.4.2 `decompress: false` preserves the gzip body |
| H2 fetch 12 messages, then fill to 30 after first frame | gzip-30: 340 / 1,548ms @ Wi‑Fi/cellular | **126 / 325ms**, 14,911 bytes before frame | reject: both retries of `testPagedHistoryReachesOldestMessageAndReturnsToLatest` failed at message 001; reverting to 30 did not make this simulator-only test pass, but no paging-risking window change is retained |
| H3 lazy/capped tool payloads | peak complete decode 9 / 12ms @ Wi‑Fi/cellular | no code change | reject: below the measured noise floor; unknown image `uri` fields are already skipped and retained JSON/text strings are already capped at 20,000 characters |
| H4 lazy syntax highlighting | included in the same 9 / 12ms complete decode span | no code change | reject: even eliminating all decode and markdown work cannot clearly move a 340 / 1,548ms transfer-bound p50 |
| H5 chunk/off-main decode | request/decode is already an `@concurrent` client function; peak 12ms | no code change | reject: no main-actor decode gap remains to test, and chunking would add ordering/state complexity below the noise floor |

The captured payload compresses less than the projected 5–10×: 464,187 →
320,933 bytes for the first 30 messages (1.45×). The running server still shows
the expected strong win on ordinary repetitive JSON: its 50-session list is
27,650 → 7,238 bytes (3.82×) through a throwaway proxy. In both cases curl
received `Content-Encoding: gzip`; the running server's `Content-Length: 7238`
also survived. The live launchd proxy was not restarted.

H1 evidence: `.lab-output/heavy-gzip.xcresult`,
`.lab-output/heavy-gzip-report.json`, and throwaway proxy ports 4123/4124.

H2 evidence: `.lab-output/heavy-h2.xcresult` and
`.lab-output/heavy-h2-report.json`. The experiment was fully reverted. The
required paging test also failed after the revert, including after a simulator
uninstall, so its failure is recorded as an environmental/baseline issue rather
than attributed to the retained proxy-only change.

### Final retained result

| Profile | Cache | Baseline identity p50 (p95) | Final gzip p50 (p95) | Wire bytes before → after | Peak decode |
| --- | --- | ---: | ---: | ---: | ---: |
| wifi-tailnet | uncached | 422ms (456) | **340ms (408)** | 464,187 → **320,933** | 9ms |
| cellular | uncached | 2,077ms (2,119) | **1,548ms (1,563)** | 928,374 → **641,866** | 12ms |
| wifi-tailnet | seeded disk cache | 60ms (480) | **58ms (367)** | 0 → 0 p50 | 12ms |
| cellular | seeded disk cache | 61ms (2,110) | **57ms (1,560)** | 0 → 0 p50 | 11ms |

Cached medians render before network in both builds. Their p95 remains bimodal:
some process-cold runs miss restoration and pay the network path. H1 improves
those misses but does not change cache policy.

## Foreground resume of a running session (2026-09-20)

Five app-background/foreground cycles per exact RTT (zero jitter), using a
persisted `ses_gauntlet_01` transcript on the iPhone 17 Pro Max iOS 26.5
simulator. The fixture starts the remembered session while the app is in the
background. `session_resume` is emitted by `visibilityChanged(true)`;
`resume_visible` is the first observed Working state and `resume_data` is the
next `session_data` mark. The benchmark is
`testMeasureForegroundResumeRunningSessionAtPhoneRTTs`.

| Target | RTT 0 p50 (p95) | RTT 180 p50 (p95) | RTT 500 p50 (p95) |
| --- | ---: | ---: | ---: |
| Working visible | 0ms (0) | 0ms (0) | 0ms (0) |
| fresh `session_data`, baseline | 18ms (3,507¹) | 219ms (229) | 548ms (568) |
| concurrent metadata/transcript + coalesced SSE fetch | 30ms (3,461¹) | 221ms (229) | 549ms (554) |
| retained build (cue only) | 22ms (589) | 224ms (228) | 553ms (566) |

¹ One loopback cycle in the baseline and rejected candidate resumed before the
fixture's stream state settled and fell back to the 3-second transcript poll.
The retained build was measured after a clean fixture restart; its slowest
loopback cycle was 589ms. All phone-RTT medians took the reconnect path.

### Diagnosis and decisions

- **Foreground:** `getSession` then `transcript` is sequential in
  `observeViewedSession`, but it is not the running-resume critical path. The
  restarted event stream/Home active snapshot sets the selected session to
  running and immediately fetches its transcript; Working was already visible
  when `visibilityChanged(true)` arrived in all 15 measured cycles.
- **Drawer open:** the first transcript frame owns the critical lane. Family,
  model, `/permission`, `/form`, inbox, and their 60-second location boot
  timeout start after that frame. They can delay request controls, not the
  transcript or Working state.
- **SSE reconnect:** does not wait for a subsequent execution event. Foreground
  restarts the stream and the active snapshot immediately projects Running and
  starts a transcript fetch.
- **Polling:** transcript polling remains a 3-second loss-recovery fallback
  while running; pending requests/inbox poll every 2 seconds. One loopback
  outlier demonstrated that fallback, but no phone-RTT cycle used it.
- **Rejected:** concurrently fetching metadata/transcript and suppressing the
  event-triggered duplicate did not improve p50 at any RTT (219→221ms cellular,
  548→549ms at RTT 500), so both changes were reverted.
- **Retained:** a title shimmer now makes the already-fast refresh legible. It
  remains for at least 300ms, ends on the first snapshot/transcript response,
  becomes a static secondary title under Reduce Motion, and exposes the
  accessibility value `Syncing`. The cue-only build remains within 5ms of the
  baseline p50 at the phone RTTs (224 vs 219ms; 553 vs 548ms).

Evidence (local, uncommitted artifacts):
`.lab-output/resume-{baseline,candidate,final-clean}.xcresult` and
`.lab-output/resume-{baseline,candidate,final-clean}-report.json`.

## Event-driven transcript freshness (2026-09-21)

The iOS event model now mirrors the official V2 clients at server revision
`ab60f08c69` rather than defining an independent projection:

- `packages/client/src/solid/data.ts:631-1060`: session lifecycle, inbox
  movement, assistant step creation/settlement, full-value `text.ended` and
  `reasoning.ended` replacement, and the tool input/running/terminal state
  transitions.
- `packages/session-ui/src/timeline/projection.ts:38-73,90-120,158-280`:
  semantic message/part identity and row reuse; row structure changes only at
  empty/non-empty boundaries while live text itself remains mutable.
- `packages/tui/src/routes/session/rows.ts:142-274,279-333`: stable
  `messageID + text/reasoning ordinal` and tool-ID row keys, plus footer
  settlement.
- `packages/client/src/shared-events.ts:24-57,60-147` and
  `packages/client/src/solid/connection.ts:65-181`: bounded shared stream,
  activity-aware connection lifecycle, event batching, and reconnect.
- `packages/tui/src/mini/stream-v2.transport.ts:901-1004,1166-1337,1478-1544`:
  REST hydration on every connection, buffering events that race hydration,
  appending deltas once, replacing on `ended`, and re-resolving the server
  address after disconnect.
- `packages/schema/src/session-event.ts:196-230,321-573`: exact inbox,
  step, text, reasoning, tool, and retry payload ownership.

Swift maps those rules into `OpenCodeLiveContentEvent` and a bounded 75 ms
`EventBatcher` outside TCA. `SessionFeature` keeps one authoritative refresh in
flight, records a dirty content invalidation for at most one follow-up, rejects
responses from obsolete navigation/connection generations, and replays events
that raced REST hydration. REST remains authoritative after settlement.

The old three-second transcript loop is now a watchdog: 20 seconds after the
stream has demonstrated content support, three seconds only for an active
session without projection support, and 30 seconds while idle. Terminal
execution events force reconciliation. SSE 401 stops reconnecting and exposes
“The server rejected these credentials”; transport retries use capped jittered
backoff. Alternate-address failover is propagated into the selected child
feature before its reconnect hydration.

### Live simulator probe

The authenticated live probe targeted a scratch session on the running server
and generated one long response through the CLI; no existing user session was
written. Evidence:

- `/private/var/folders/dd/5fz89drs5p9_r0fk7rwqqnbr0000gn/T/opencode/sse-live-postfix-probe.log`
- `/private/var/folders/dd/5fz89drs5p9_r0fk7rwqqnbr0000gn/T/opencode/sse-live-postfix-perf.log`

| Signal | Before | Event-driven build |
| --- | ---: | ---: |
| Selected-session transcript requests during the probe | ~20/min while active (3 s loop) | **5 total in 73 s**: open, two pre-stream inbox/projection invalidations, durable settlement, resume |
| Open/restored content → authoritative request | supplied cached-running result: ~740 ms | **641 ms** (`refresh_start(open)` 01:24:49.078 → `transcript_request` 01:24:49.719) |
| Live delta batches | none; completed REST chunks only | **74 batches over 10.2 s**, 118 ms median / 259 ms p95 observed cadence |
| Resume authoritative reads | duplicate paths were previously possible | **1** (`refresh_start(resume)` → one request → `refresh_end(resume)`) |

`stream_settled` was followed by one authoritative message-window read. No
watchdog read fired during the active 10.2-second response. The remaining two
pre-stream reads were current inbox enqueue/delivery invalidations; enqueue is
now queue-only so the final code removes one of those transcript reads.

The simulator proves scheduling, projection, and request-count behavior, not
the original phone-only latency complaint. Physical-phone light/dark,
accessibility, compression, and radio-path p95 still require phone evidence.

## Bounded transcript cache and resume freshness (2026-09-21)

Cache publication now follows the single freshness owner rather than one
network action. `SessionFeature` emits `acceptedTranscriptUpdated` only after a
response has passed its session, navigation-generation and request-ID checks;
authoritative refreshes, tap-owned first loads, view snapshots and history
pages all converge on that signal. Home stores only the newest 30 projected
rows, so a view-only refresh is the source for the next persisted first frame.

Encoding and the protected atomic file write moved behind the injected
`TranscriptCachePersistence` dependency. Saves coalesce for 500ms and flush on
backgrounding. The version-1 JSON envelope, Application Support location and
complete file protection remain unchanged. Compaction now measures each entry
once against the exact empty-envelope size and performs one final snapshot
encode instead of repeatedly encoding progressively shorter snapshots.

Long-lived caches now have explicit bounds:

| Cache | Bound | Basis |
| --- | ---: | --- |
| Home transcript windows | 16 sessions × newest 30 rows | matches the existing disk entry cap |
| Session family transcript windows | 8 sessions × newest 30 rows | covers the largest lab family plus its root |
| UIKit measured heights | 2,048 keys | the 240-message lab produces about 300 row keys; this leaves several sessions, widths and Dynamic Type sizes |

Cold restore decoding intentionally remains synchronous: moving it off the
launch path would discard the persisted first frame before showing a benefit.
Seven process-cold persisted restores per exact RTT, on the same iPhone 17 Pro
Max iOS 26.5 simulator and fixture, measured `app_launch → session_first_frame`:

| RTT | Before p50 (p95) | Bounded/coalesced cache p50 (p95) |
| --- | ---: | ---: |
| 0ms | 433ms (451) | **394ms (401)** |
| 180ms | 473ms (522) | **397ms (402)** |
| 500ms | 408ms (490) | **390ms (404)** |

The first frame remains network-independent and its p95 did not regress.
Evidence: `.lab-output/cache-baseline-persisted.{xcresult,log}`,
`.lab-output/cache-baseline-persisted-report.json`,
`.lab-output/cache-final-cold.{xcresult,log}`, and
`.lab-output/cache-final-cold-report.json`.

`Syncing` is now owned by the open/resume/reconnect refresh request ID. A 150ms
display delay prevents loopback refreshes from flashing; once visible, the cue
has a 300ms minimum lifetime. Success, failure, cancellation and navigation all
settle it explicitly. Failure keeps cached rows and changes the title to a quiet
`Last known` accessibility state. Duplicate `visibilityChanged(true)` values no
longer advance a generation or restart freshness. Reduce Motion still uses the
static secondary title.

The native fast-resume test showed no cue in light or dark on the loopback lab;
a 1,500ms RTT showed and settled `Syncing` in both appearances. Recordings:
`.lab-output/resume-{fast,slow}-light-dark.mp4`. The full SessionLab suite
(excluding the three review/prototype galleries) passed 22/22, the selected
Gauntlet cache/resume/send/return/keyboard gates passed 8/8, and the full unit
suite passed five consecutive runs (`.lab-output/unit-final-{1...5}.xcresult`).

## Targeted settlement and post-frame fan-out (2026-09-21)

Durable stream boundaries now settle through
`GET /api/session/{sessionID}/message/{messageID}`. Boundaries for the same
projected message coalesce for 200 ms; the response replaces that message's
complete row set inside the single freshness generation. A message not known
to the current window deliberately falls back to the newest transcript page.

The authenticated `Stream probe two` simulator run generated a fresh response
after resume and recorded decoded payload sizes in the `opencode.perf` stream:

| Signal | Before | Targeted build |
| --- | ---: | ---: |
| Live delta batches | 141 | 64 |
| Durable settlements | 9 | 32 |
| Full transcript requests | 15 / 110 s | **7 total; 0 caused by the 32 settlement boundaries** |
| Single-message requests | 0 | **13** (coalesced from 32 boundaries) |
| Settlement decoded bytes | about 9 × 330 KB | **77,748 bytes** |
| Total measured transcript + settlement decoded bytes | about 4.95 MB (15 × 330 KB) | **1,443,966 bytes** (1,366,218 page + 77,748 message) |

Evidence:

- `/private/var/folders/dd/5fz89drs5p9_r0fk7rwqqnbr0000gn/T/opencode/fanout-live-perf-debug3.log`
- `.lab-output/live-probe-debug3.log`

The model catalog cache is process-wide and keyed by server plus directory,
matching the route's directory-sensitive query. The post-change live open
request list contained one `model_catalog_request`; the selected-session open
and resume did not issue another catalog transfer. Speculative transcript
prefetch now waits for the selected freshness owner and its in-memory cache is
bounded to eight hot sessions. Inbox polling runs independently of the
location-scoped permission/form reads, and a healthy event stream changes both
poll watchdogs from 2 seconds to 12 seconds. A confirmed legacy-question 404
is remembered until the next reconnect capability epoch.

Optimistic sends now retain per-client-message admission and echo state.
Transcript promotion creates a short tombstone so a stale inbox response cannot
resurrect the queued row; queued-to-transcript replacement remains one reducer
update. An ambiguous POST failure reconciles the original client message ID in
message history and inbox before restoring the draft or offering a retry.

## On-device network diagnostics (2026-09-21)

Settings → Diagnostics records navigation marks and per-request transfer
metadata (wire and decoded bytes, content encoding, HTTP protocol, connection
reuse, and DNS/connect/TLS/first-byte/download timings) with query values
redacted. `GauntletTests.testDiagnosticsShowsFreshnessAndRequestTransferMetadata`
covers the screen against the gauntlet; `LiveServerProbeTests.testCaptureLiveDiagnostics`
captures it against a real server.

- [Compression and protocol findings](diagnostics-network-findings.md):
  URLSession already negotiates gzip over loopback and Tailscale Serve, so no
  client transport setting changed.
- [Exported sample](diagnostics-sample.txt): the shareable text log for one
  transcript open.
- Live-server captures: [light](evidence/diagnostics-light.png) and
  [dark](evidence/diagnostics-dark.png).
