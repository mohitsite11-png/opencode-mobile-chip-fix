# Loading and live-transcript review

> **Historical.** This is a point-in-time review of the September 20–21, 2026
> working tree. Its line numbers, event names, and "currently" statements no
> longer describe the code. Most recommendations have since landed:
>
> | Recommendation | Status (September 28, 2026) |
> | --- | --- |
> | 1 · One freshness owner | Landed: generation-keyed refresh with coalesced follow-ups in `SessionFeature` (`dc812da`, `0c663e3`, `1b330c3`). |
> | 2 · Message events | Landed: current text/step/tool/inbox events drive selected-session projection, settled by `text.ended` and REST (`dc812da`, `8a741cc`, `3a832a2`). |
> | 3 · Stable window and identity | Landed: stable browsing window and duplicate-safe row identity (`9634cde`, `c35fbd4`). |
> | 4 · Transfer | Partly: event-identified single-message reads and an opt-in gzip transfer check (`liveServerTransferDiagnostics`); no cursor-walking tail reconciliation. |
> | 5 · Fresh-frame fan-out | Landed: fan-out reduction, per-server model catalog cache, bounded prefetch/attention hot set, cached legacy-route 404 (`6ccb52f`). |
> | 6 · Optimistic admission | Landed: per-prompt admission state through queue promotion (`1b330c3`, `03f22f4`). |
> | 7 · Cache publication | Partly: bounded transcript cache and removed height cache (`7366d2d`, `2ab79e3`, `9d70c6c`). |
> | 8 · Syncing | Landed: resume syncing cue tied to the freshness attempt (`7366d2d`). |
> | 9 · Phone timeline | Landed: on-device network diagnostics (`5ff5c83`). |
>
> Check the current code before acting on anything below.

Reviewed the in-progress working tree on September 20–21, 2026. Read-only investigation; this report is the only file added. Line references describe the inspected working tree, including the immediate-first-poll change. Existing simulator measurements below are supplied evidence, not reruns. Live verification used authenticated GETs only; no credentials or transcript contents are included.

## Bottom line

**Keep the immediate poll fix, then unify freshness requests and consume the live events the server already emits.** The remaining problem is not primarily server execution time or JSON decoding. The client has several competing refresh owners, no shared ordering across their responses, and discards live text events. That combination can produce both delayed updates and genuine backward/forward transcript replacement.

An important correction to the review premise: **the running server does have message-content SSE events.** The iOS `OpenCodeServerEvent` projection is coarse; the actual wire stream is not. This changes the recommended streaming architecture substantially.

### Verified live contract and transfer behavior

Read `/openapi.json` and sampled `/api/event` at `http://127.0.0.1:4096` using the service password without exposing it.

| Capability | Evidence from the running server | Consequence |
| --- | --- | --- |
| Live content | Observed `session.text.started`, `.delta`, `.ended`, `session.reasoning.delta`, `session.step.started/streamed/ended`, and tool input/result events | The client currently discards these in `OpenCodeClient.serverEvent`, lines 1712–1743. Three-second polling is not the only option. |
| Event ownership | Observed payload keys include `sessionID`, `assistantMessageID`, `ordinal`, and `delta`; tool events include tool `id` | Can route selected-session invalidation/projection without refreshing the whole drawer. |
| Inbox events | Observed `session.inbox.enqueued` | Client listens to older `session.input.admitted/promoted` names at lines 1732–1734. Its event-driven queue path misses at least this current event. |
| Message list | GET `/api/session/{sessionID}/message`: `limit`, `order`, opaque `cursor`, optional `type`; response includes `cursor.next` and `cursor.previous` | No advertised `since`, revision, field-selection, or dedicated delta endpoint. Cursors paginate; they are not a change feed. |
| One message | GET `/api/session/{sessionID}/message/{messageID}` | Already used by `requestPermissionToolContext`, lines 1416–1428. Useful for targeted authoritative settlement. |
| Wait | POST `/api/experimental/session/{sessionID}/wait`, “Wait for a session agent loop to become idle,” returning 204 | Already used by `requestWaitForIdle`, lines 1127–1138. Not a next-token/change long poll. Inspected contract only; did not POST. |
| Conditional reads | No advertised conditional headers/304 on message routes; sampled responses had no ETag or Last-Modified | No demonstrated server conditional-request capability to switch on client-side. |
| Compression | Message sample: **326,308 → 95,274 bytes** with explicit gzip; model catalog: **341,354 → 19,817 bytes** | Loopback server compression works. Phone/proxy preservation remains unverified. |

For this review session, limits 12, 30, and 60 each returned the same eight projected messages, 326,308 uncompressed bytes, and a non-null next cursor. These are sample observations, not a claim that limits never help: **a message-count limit is not a byte budget**, and short pages do not prove history exhaustion. The sample differs from the supplied 60-message measurement. Calls took 5–23 ms for messages and 16 ms for the compressed model catalog. Python's HTTP/1.1 transport does not establish the phone's negotiated protocol.

OpenAPI encodes `V2EventEncoded` as a JSON-containing string rather than enumerating its variants, so OpenAPI alone cannot establish absence of content events. Live sampling establishes their presence. As corroborating implementation evidence, the local **v2** checkout's `packages/schema/src/session-event.ts:384–418` defines ephemeral text deltas and durable full-value text-ended events; `packages/core/src/session/message-updater.ts:287–298` projects empty text at start and full text at end. Therefore faster REST polling alone may still miss intermediate typing. Local source behavior should be confirmed against the deployed revision before implementing projection rules.

## Current critical paths

```ts
AppFeature.State.init                         // synchronous saved-server/Home restoration
└─ HomeFeature.restoreInitialSession          // remembered session + persisted rows
   └─ SessionFeature.State                   // cached rows, initialTranscriptIsFresh = false

HomeFeature.sessionTapped
├─ uncached: selectedTranscript(limit: 12)    // starts alongside navigation
└─ cached: construct SessionFeature.State    // navigation without immediate read here
   └─ firstContentFrameRendered              // callback dispatched after UIKit layout
      ├─ observeViewedSession                // visibility-gated; metadata → transcript
      ├─ pollTranscript                      // running; now immediately reads if needed
      ├─ refreshFamily → pollPendingWork      // competing post-frame requests
      └─ loadModelsIfNeeded                  // catalog per newly opened feature

foreground
├─ visibilityChanged → observeViewedSession // independent refresh owner
└─ Home.retryConnectionTapped → SSE restart // independent refresh owner
   └─ refreshSnapshot (250 ms debounce)
      ├─ sessionSnapshotUpdated → observe   // cancels/restarts CancelID.view
      └─ externalRunStateChanged → fetch    // independent CancelID.transcriptFetch

transcriptResponse / viewSnapshot
└─ mergeTranscript                           // flattened row-window replacement
   └─ visibleItems.suffix(visibleLimit)      // moving head of visible window
      └─ TranscriptEntry.listEntries
         └─ configuration equality gate
            └─ applySnapshot + layout       // changed rows reconfigured; mostly no animation
```

The cold-launch path is strong: supplied `app_launch → session_first_frame` is approximately 180 ms from persisted content. The cached-running open fix improves fresh data from 3.84 s to 0.74 s. Preserve those gains, but distinguish **first cached frame**, **first authoritative refresh**, and **first visibly updated frame** in all future results.

## Prioritized recommendations

### P0 · 1. Give open/resume freshness one owner and order its responses

**Problem/evidence.** The immediate-first-poll change correctly fixes the visibility race, but there are still independent `transcriptFetch`, `transcriptPoll`, and `view` effects. `transcriptResponse` checks only session ID (`SessionFeature.swift:1390–1411`), while `viewSnapshot` checks visibility/generation but no shared transcript request order (485–506). A late older window can overwrite a newer one: merging `[A, old-B]` after `[A, new-B, C]` yields `[A, old-B]` when A is the window start (399–407). Equality guarding does not prevent this.

Duplicate observe marks approximately 450 ms apart have an explicit code path: resume observes; Home's subsequent snapshot sends both `sessionSnapshotUpdated` and `externalRunStateChanged` (`HomeFeature.swift:615–624`). The first starts another metadata→transcript chain (`SessionFeature.swift:940–947`); the second always fetches, even if running state did not change (581–596). A read-receipt-induced `session.viewed` event also refreshes Home (439–440), which can repeat these reads. `CancelID.view` is shared by snapshot observation and receipt delivery (506, 1718), so their lifetimes interfere.

`initialTranscriptIsFresh` is an initial-load fact, not foreground freshness: visibility loss does not reset it (460–473). Resume can consequently execute `observeViewedSession(... refreshTranscript: false)` and reapply captured `existingItems` (1690, 1712–1716), finishing Syncing without a new message read. Home may eventually recover this; it should not be the correctness dependency.

**Change.** In `SessionFeature`, route open, resume, reconnect, run-state invalidation, and poll ticks into one small refresh state machine: one in-flight authoritative transcript read plus a dirty/follow-up flag, keyed by navigation/session and refresh generation. Use an injected clock. Duplicate invalidations should coalesce rather than repeatedly cancel useful downloads. Cancel on leaving the selected session; reject obsolete responses. Separate `CancelID.viewReceipt` from content refresh, and never re-merge a captured transcript for metadata-only observation.

Start freshness immediately on resume regardless of first-frame history. For cached opens, begin a coalesced read at selection/navigation activation without waiting for `isVisible`; preserve immediate cached painting. For uncached opens, retain the tap-owned 12-message request. Gate receipts by actual visibility, not data fetching. Preserve the receipt invariant: acknowledge an idle watermark only with a transcript fetched after that watermark was observed; do not parallelize metadata and messages and blindly reuse the result for acknowledgment.

**Gain.** Removes the three-second hole deterministically, avoids extra RTTs and duplicate payloads, and prevents a credible source of “back and forth.” Expected request count: one content refresh in the ordinary open/resume case, with a second only for invalidation arriving during that read.

**Risk/verification.** Medium: receipt semantics and cancellation matter. Extend `openingRunningSessionFromCacheReadsTranscriptImmediately` to both visibility/first-frame orders, repeated `true` visibility, a fresh previous visit followed by resume, Home snapshot arriving during a slow read, inverted completion order, A→B→A navigation, and receipt cancellation. Use `TestClock`, not wall sleeps; the current test proves only the first read. Measure request starts, cancellations, `view_observe_*`, and fresh-layout latency with the live probe. Existing synthetic concurrent-fetch experiments did not improve p50 (`perf/responsiveness.md:281–283`); this recommendation addresses duplicated ownership and correctness, not an assumed parallelization speedup.

### P0 · 2. Use actual message events for selected-session streaming

**Problem/evidence.** `pollTranscript` downloads and decodes the full working page, then sleeps three seconds (`SessionFeature.swift:1592–1609`); cycle length is request time plus three seconds. The supplied 330 KB/page implies roughly 6.6 MB/minute uncompressed at 20 reads/minute before duplicate reads. The running server emits text deltas, but `serverEvent` returns nil for them. REST can expose only the completed text boundary, so polling faster is insufficient for token-level freshness.

**Change.** Extend `OpenCodeClient.subscribeEvents`/`serverEvent` and Home's routing in two bounded stages:

1. Decode current text/step/tool/inbox event ownership. Coalesce durable content changes into targeted single-message reads or a small tail refresh, with a maximum wait so sustained events cannot debounce updates forever. Add current inbox names alongside compatibility aliases. Preserve selected-session REST snapshots as the authority.
2. Add a client-side selected-message projection for live text deltas, keyed by `sessionID`, `assistantMessageID`, and ordinal; buffer outside reducers and emit bounded batches, initially around 50–100 ms. Settle projected text with full-value ended events and authoritative message reads. Reconnect/gap recovery must reseed from REST and start a new projection epoch; do not append deltas already represented in the snapshot, concatenate across connections, or replay missing fragments by assumption. Intermediate projection must not itself earn read receipts.

Keep a fallback reconciliation poll; adapt to stream health, visible activity, unchanged responses, and errors. Example tuning candidates: immediate open/resume; short active fallback only when projection is unavailable; a much slower periodic watchdog with healthy projection; longer idle/error intervals with capped jittered backoff. Terminal execution events force a final reconciliation. Do not remove polling merely because the SSE socket is connected: event support, drops, and projection readiness also matter.

**Gain.** Moves visible typing from multi-second completed chunks toward event-delivery plus one UI batch; sharply reduces repeated full-page transfer. Exact phone p95 remains to be measured.

**Risk/verification.** Medium/high for projection, lower for durable invalidation. Add sanitized live-event contract fixtures, split text/tool blocks, missing starts, dropped/reconnected streams, duplicate boundaries, server content replacement, and rapid session switching. Verify live REST visibility during an unfinished text block before relying on targeted reads alone. Keep byte parsing outside TCA; don't introduce one reducer action or list snapshot per token. `/wait` remains terminal completion only.

### P1 · 3. Fix visible-window and identity movement before increasing update frequency

**Problem/evidence.** UIKit already avoids identical configurations (`TranscriptListViewController.swift:239–247`) and reconfigures only changed message rows (479–483); an identical poll does **not** automatically mean a diffable snapshot. Changed content, loading/history flags, queue state, or running state do cause one. Applications rebuild identity maps, apply the snapshot, and synchronously lay out (418–544).

The main structural risk is `visibleItems = items.suffix(visibleLimit)` (`SessionFeature.swift:262–273`). While browsing, new tail rows can evict the very head rows the user is reading. Offset compensation cannot preserve an anchor that disappeared. Compensation also only handles positive initial height deltas (controller 507–517; scroll behavior 86–100), so shrinkage/replacement above a browsing anchor is not covered symmetrically.

Group identity has boundaries: tools use the first member's ID (`TranscriptEntry.swift:52–55`); adding older tools changes that group ID. User chunks are built from the trailing edge (`TranscriptCell.swift:65–77`), which stabilizes prepends but can repartition on append. `replacementEntryID` currently only checks exact entry identity (`TranscriptEntry.swift:93–100`).

**Change.** Make visible history a stable leading boundary while browsing, or grow the visible count by appended rows until the user explicitly returns to the latest window. Preserve the first visible raw-item/stable-row ID and relative offset through signed geometry changes. Extend identity mapping to retained member overlap where grouping changes, resolving splits/merges deterministically; consider prompt-level user groups to avoid grouping unrelated prompt IDs together. Keep system follow-bottom and send-anchor state machines; avoid timed scroll fixes. Audit the next-main-turn bottom snap at controller 671–676 against the explicit-jump animation before modifying it.

**Gain.** Directly reduces visual backtracking, especially once updates become more frequent. Existing `.following`/`.browsing`/`.anchoredToSent` separation and nonanimated normal updates are good foundations.

**Risk/verification.** Medium. Test growing live content while reading near the visible head, tool group growth and shrinkage, paging during updates, keyboard open/close, queue promotion, image self-sizing, Dynamic Type and Reduce Motion. Run `testTranscriptGrowthStaysPinnedToLatest`, `testPagedHistoryReachesOldestMessageAndReturnsToLatest`, `testJumpToLatestWithKeyboardAfterLoadingHistory`, and `testQueuedSendPromotesIntoTranscriptWithoutFlashing`. Use the existing scroll trace plus an assertion that the anchor survives; “expected” offset changes can still be visibly wrong. Verify on Kit's phone in light/dark, with uncropped captures.

### P1 · 4. Reduce transfer using gzip and message-aware tail reconciliation

**Problem/evidence.** `requestTranscript` already runs `@concurrent`, including decoding, markdown construction, and projection (895–935); off-main decoding is implemented. The heavy-session measurements show approximately 9–12 ms decode versus hundreds/thousands of milliseconds transfer (`perf/responsiveness.md:205–211`). Do not start with a custom JSON parser.

`perform` does not explicitly set `Accept-Encoding` (1588–1600), but URLSession normally negotiates and transparently decompresses supported encodings; lack of a source-code header does not prove identity transfer. The server gzip experiment above is positive, while prior proxy measurements show decompression forwarding can erase that benefit (`perf/responsiveness.md:205–218`).

**Change.** First record actual phone wire/decoded byte counts and Content-Encoding, and ensure the proxy preserves negotiated compression and matching headers. Then retain message IDs, per-message rows, and cursors in a small client result type instead of returning only flattened items. Once the working head is known, refresh a smaller tail or event-identified message and upsert that message's entire row set. If there is no known overlap, walk cursors to a known boundary or perform a deliberate full reconciliation; do not silently stitch an unknown gap. Fetch mutable older tool messages by ID when events identify them.

Do not simply lower `initialFetchLimit` and feed the result into the existing row-window replacement algorithm. Message IDs are mutable-content identities, not revision hashes; ID equality cannot justify skipping decode. If profiling later warrants it, cache expensive markdown/image projection by message content fingerprint or server revision. Hashing the downloaded body can avoid subsequent decode for identical bytes, but cannot save bandwidth and may lose to a cheap decoder.

The live contract offers no field selection. A server-side display projection omitting provider state/oversized tool payloads is a separate API proposal, not a client flag. Client truncation and ignored Codable fields reduce retained/display data, not wire bytes. Conditional GET requires a real server validator and a transport result that retains headers/handles 304; current `perform` returns Data and rejects non-2xx (1614–1617).

**Gain.** Verified loopback gzip saves 71% for the sampled transcript and 94% for the catalog. Tail gains depend on message size; all three sampled limits returned equal bytes. Use measured byte distributions, not proportional limit assumptions.

**Risk/verification.** Medium for message-aware merging, low for compression verification. Replay heavy content with gzip/identity, images and mutable old tools; verify overlap recovery, empty projections, deleted parts, and history exhaustion. Current limits are **12 first frame / 30 working / 40 history**, not 60. Earlier perf notes describe an H2 revert, while current code uses 12: reconcile benchmark documentation with the exact candidate build before drawing conclusions.

### P1 · 5. Protect the *fresh* frame from post-cached-frame request fan-out

**Problem/evidence.** The first-frame critical lane protects uncached opens, but a stale cached frame immediately releases models, family discovery, pending requests, and polling alongside freshness (`SessionFeature.swift:527–557`). `loadModelsIfNeeded` is once per feature instance, not server-wide (1576–1589). `prefetchTranscripts` claims not to compete, but its first target starts immediately and it can restart after Home snapshots while a session is open (`HomeFeature.swift:974–993`).

`pollPendingWork` waits for three location reads, then fetches inbox, then sleeps two seconds (1615–1628); a 60-second location boot can delay inbox even though inbox is independently readable. Legacy question 404s recur each cycle (`OpenCodeClient.swift:1333–1367`). Home attention may read the same selected directory again. Family discovery is bounded in concurrency but can still traverse many parents before initial pending controls load (1196–1251).

**Change.** Give selected-session authoritative refresh priority until its first fresh application, not merely its cached first frame. Cache/coalesce model catalogs per server and relevant configuration/directory context; show the known selection immediately. Pause speculative transcript prefetch while freshness is outstanding and use a bounded memory cache. Decouple inbox timing from location boot. Coalesce location pending reads shared by Home/detail, preserve the eight-directory hot-set bound, and retain last valid attention on failure. Cache a confirmed legacy-route 404 for the current server capability epoch; retry discovery after reconnect/version change. Once current event routing is implemented, refresh requests on their invalidations and use slower idle watchdogs.

**Gain.** Removes avoidable bytes and connection-slot competition from the 0.74-second remaining refresh leg; makes queued work visible independently of MCP boot. No measured guarantee that every post-frame request currently blocks transcript—the expected benefit is contention reduction.

**Risk/verification.** Low/medium. Compare actual request concurrency, queue delay and bytes before **fresh layout** at 60/180/500 ms RTT and constrained bandwidth. Assert pending failures never clear existing controls, no location fan-out over history, and shared reads remain server/directory scoped. Do not replace the hot set with per-session historical reads; those also boot service graphs.

### P1 · 6. Harden optimistic admission and queue promotion ordering

**Problem/evidence.** Client-minted `msg_<uuid>` IDs are the right correspondence mechanism (`SessionFeature.swift:623–647`). Avoid text matching. But `pendingInputsResponse` preserves missing local rows only while `isSubmittingPrompt` is true (568–578); `promptAdmitted` clears that flag (785–789). A pre-admission inbox read completing after admission can remove the optimistic queued row until the next poll. Independent inbox/transcript reads can also show promotion as disappearance then reappearance.

`TranscriptRowIdentityPlan` matches a group's `userMessageID`, which returns its first text ID (`TranscriptEntry.swift:32–39`). Adjacent prompts grouped together can hide a second prompt ID from promotion matching. Image-only delivery can change a group's leading ID if local/server image composition differs. The current same-ID replacement lookup does not repair all such regroupings.

**Change.** Track per-prompt admission/echo/promotion state and request epochs instead of using one global submitting flag as the retention rule. Keep an admitted local row until an authoritative inbox echo, transcript echo, explicit cancellation, or a deliberately reconciled absence resolves it. Inspect the final prompt ownership across all member IDs or use one prompt group per message. Reconcile queued and delivered presentations atomically in the view model. On an ambiguous send timeout, reconcile that same client ID before inviting a retry with a new ID.

**Gain.** Eliminates a specific vanish/reappear race and improves identity stability during steering, independent of raw network speed.

**Risk/verification.** Medium. Extend `sendingWhileRunningQueuesOptimisticallyAndSurvivesStalePolls` with stale completion **after** admission, transcript-before-inbox and inbox-before-transcript orderings, two identical prompt texts with distinct IDs, adjacent user messages, image-only prompts, and accepted-but-response-lost sends. Keep queue-promotion native UI coverage.

### P2 · 7. Make cache publication complete, bounded, and cheap

**Problem/evidence.** Home persists `.transcriptResponse` results (528–536), but does not mirror `.viewSnapshot` or earlier-history responses. A view-only refresh can therefore leave the next open using an older cached transcript. `persistTranscriptCache` runs in the reducer; `CachedTranscriptSnapshots.replaceEntries` repeatedly JSON-encodes to enforce its 4 MB limit (`SharedKeys.swift:28–40`), and its custom save encodes and synchronously writes an atomic protected file (96–103, 124–129). The in-memory Home/family arrays are not governed by that disk entry cap.

**Change.** Emit one accepted-transcript-update signal regardless of fetch origin. Publish a bounded newest window to Home, and debounce/coalesce encoding and protected writes in an injected persistence dependency, preserving server scope, format compatibility and file protection. Measure initial cache decoding before making cold restore asynchronous—the current first frame is already fast. Bound long-lived memory/height caches too (`TranscriptCell.heightCache`, lines 15–40), based on measured use.

**Gain.** Fresher subsequent opens; avoids potential main-thread encoding/disk spikes as streaming update frequency rises. Cost is a source-derived risk, not measured as today's dominant stall.

**Risk/verification.** Low/medium. Add cache encode/write spans, test restore after view-only refresh, server switching, deletion, stale `updatedAt`, size eviction and interrupted/coalesced saves. Preserve the remembered-session first frame and compare cold-launch p95, not just the 180 ms median.

### P2 · 8. Make Syncing represent a real freshness attempt

**Problem/evidence.** `beginResync` installs state immediately and a 300 ms minimum lifetime; it does not delay showing shimmer (`SessionFeature.swift:1494–1512`, `SessionView.swift:1396–1419`). Ordinary transcript failure calls `finishResync`, but `observeViewedSession` swallows errors without settling it (1718). Repeated `visibilityChanged(true)` increments view generation and restarts observation without a visibility transition. Metadata-only observation can also clear the cue while rows remain stale.

**Change.** Tie Syncing to the single freshness request generation. Settle it explicitly on success/failure/cancellation; a failed refresh retains cached rows with a quiet last-known/offline state. Ignore duplicate visibility values. Keep immediate cached content, stable title/composer/Working state within the first 100 ms of a tap; uncached navigation should be usable immediately while the first page loads. Consider a delayed visual cue for sub-300 ms successes rather than mandatory shimmer, but measure before changing the existing cue. Continue static accessible wording under Reduce Motion and maintain contrast.

**Gain.** Avoids a falsely reassuring fresh state, indefinite shimmer, and animation that makes every quick refresh look like loading. Visual polish complements actual freshness, not substitutes for it.

**Risk/verification.** Low. Cover fast success, slow success, offline cached resume, metadata failure, duplicate visibility and cancellation. Verify `Syncing` accessibility, light/dark, Reduce Motion, Reduce Transparency and Increase Contrast in the native lab and on phone.

### P1 enabler · 9. Add a phone-readable, correlated freshness timeline

**Problem/evidence.** `LabMarks.networkTask` records only the last transaction's protocol, reuse, connect and TLS timings, and only exports in DEBUG with a fixture endpoint (`LabMarks.swift:47–70`). Normal marks use wall clock and have no request/refresh correlation (24–36). `session_first_frame` and `session_layout_done` are emitted together once, so neither proves a later refresh painted (`TranscriptListViewController.swift:817–825`).

The new `LiveServerProbeTests` opens by title, sleeps, resumes, and captures a screenshot; it has no freshness assertion (15–46). It is a useful driver, not proof of current content. `liveServerReadContract` hardcodes empty username/password and chooses the first listed session (`OpenCodeClientDecodingTests.swift:6–17`); as written it cannot directly validate this authenticated server and might select an unintended location to boot.

**Change.** Add an opt-in on-device diagnostics ring buffer and exportable timeline available in the actual phone build. Record monotonic durations, refresh/request IDs, reason/source, cache age, navigation epoch, start/cancel/end/status, server-event type counts, projection batch counts, and accepted/rejected response reasons. Extend task metrics to queue/fetch→request start, DNS/connect/TLS, request→first byte, download, wire/decoded bytes, protocol, connection reuse and redirects across all transactions. Retain underlying URL error categories rather than flattening everything to “Could not reach.” Never record auth, bodies, prompts, tool inputs, or private model identifiers.

Add `transcript_merge`, `entry_build`, `snapshot_apply`, and **fresh content laid out** spans correlated to the accepted generation; count changed/inserted/removed rows and anchor survival. Batch diagnostic writes locally, rather than one HTTP POST per mark on a performance-critical connection.

**Gain.** Separates phone DNS/TLS/transfer/queue delay from refresh scheduling and UIKit cost without Xcode. This is the fastest way to decide whether the residual 0.74 seconds is actually network, duplicate cancellation, or layout.

**Risk/verification.** Low with bounded opt-in collection. Extend the live probe with explicit selected session ID, known safe freshness markers and bounded conditions instead of sleeps; supply auth safely to the opt-in contract test and select only an intended hot directory. Run the live contract test when implementing route changes. Compare p50/p95 cached frame, fresh frame and stream-to-visible latency on the phone. The UI probe itself can issue normal app read-receipt POSTs, so it was not run during this GET-only review.

## Network-layer verdict and secondary work

- **Connection reuse is already present.** Production REST uses `URLSession.shared`; debug metrics and SSE each use one static session (`OpenCodeClient.swift:810–812, 1602–1606, 1634–1638`). There is no per-request session construction to fix. Distinct debug/production pools mean metrics should also be checked in the shipping configuration.
- **HTTP/2 is unverified on the phone.** Tailscale direct routing and a 60 ms ping do not establish the HTTP protocol or remove proxy/TLS/request-queue overhead. Measure `networkProtocolName` on the phone-facing URL; don't raise HTTP/1.1 connection caps as the first fix.
- **Timeouts are mostly purposeful:** ordinary REST 10 s, model catalog 20 s, admission 30 s, location boot 60 s, wait 600 s, SSE inactivity 90 s. Don't shorten the location timeout to hide boot latency. Make read cancellation/visibility explicit; currently `visibilityChanged(false)` cancels view/resync but not transcript or pending-work polling (460–470). Pending-work disconnect cancellation exists (1094–1102), but background visibility is a separate concern.
- **Retry policy needs error classification.** SSE reconnect loops every second over candidate URLs (`HomeFeature.swift:945–966`), and transcript polls swallow failures. Preserve 401 distinctly, pause until credentials change, and use capped jittered reconnect/backoff for transport/server failures. Keep existing 404-only compatibility fallbacks. Handle stream failure frames explicitly and bound buffers/coalesce before token traffic reaches Home. The sampled framing matches the parser's single `data:` JSON-line assumption; the OpenAPI stream also declares a failure event that deserves explicit coverage.
- **Address failover needs propagation.** Home replaces `state.server` on `.serverConnected` (404–407), but the existing child retains its own server value. Verify alternate-address recovery updates/restarts the selected session's effects, rather than Home succeeding on one URL while transcript polling continues on another.
- **Do not attribute the unrelated 401 flood to the phone.** The supplied `/api/mcp` and `/api/skill` traffic comes from a different stale-credential client; these are not the transcript paths reviewed here. Correlate client/request identity before blaming server noise. Repairing that client is separate operational work.

## Suggested implementation order and acceptance gates

1. **Ship the immediate poll correction with race coverage; implement the single freshness owner.** One fresh request per ordinary open/resume, no late regression, correct receipts; retain fast cached navigation.
2. **Fix current event names and durable message invalidation; add phone timeline metrics.** Confirm observed live events lead to selected-session refresh and queue reconciliation.
3. **Fix moving-window/identity races, then add bounded live text projection and targeted settlement.** No disappearing browsing anchor or queued prompt; REST converges after reconnection.
4. **Verify phone gzip and reduce secondary work/tail bytes.** Report wire-byte and fresh-frame improvements against the same real transcript.
5. **Move/coalesce cache persistence and refine Syncing once freshness is reliable.** Preserve cold-launch p95 and accessibility.

Do not declare a phone-only loading complaint fixed from fixture medians or simulator success. This review performed live contract/transfer/event inspection and source analysis; it did not rerun the test suite, change implementation, restart services, or verify the phone path.
