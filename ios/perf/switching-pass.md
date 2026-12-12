# Session Switching & Drawer Performance Pass (`perf/switching`, OC-239)

## Summary

Benchmark-driven optimization pass (`autoresearch`) on OpenCode iOS session switching: drawer row tap → session shown, subagent push/pop, family switches, Catch Up card transitions, cold launch into the remembered session, returning from background, and real-workload decoding/switching under the 20-minute sanitized workload recording (`workload-2026-10-13-20m.json`: 651 sessions — 50 initial roots / 57 total roots, 594 subagents, 236 projects, 16–22 active sessions, 13–121 events/s, `/message` payloads p50 `848 KB` / p90 `4.29 MB` / max `7.34 MB`).

Rebased onto `anomaly/main` (`1b29d046`). Verified conflict-free merge with sibling branch `perf/streaming` (`R-70`, `fc5efc12`) via `git merge-tree --write-tree`.

---

## 1. Baseline Sanity-Check: Why Raw `1.5 s` / `1.33 s` Numbers Were Higher Than Phone Reality, and What the Real-App Win Is

The initial `1,524.9 ms/switch` (`workload_switch_cached_ms = 15,248.8 ms` for 10 switches) and `1,334.0 ms` (`workload_drawer_row_prep_ms`) baselines did **not** use `TestStore` or exhaustivity checking, but they were inflated relative to production phone behavior by **four compounding factors** in the unit-test benchmark setup:

1. **`initial["sessions"]` in `workload-2026-10-13-20m.json` contained all 644 sessions (50 roots + 594 subagents)**:
   - In production, `GET /api/session?parentID=null&limit=50` returns **at most 50 root sessions** (`parentID == nil`), while subagent parent links live in `activeSessionParents` (`594` links).
   - `switchingCPUPerformance()` initially loaded all `644` entries from `initial["sessions"]` into `HomeFeature.State.sessions` without filtering `parentID == nil`. Because baseline `.onChange` and drawer indicator passes were `O(N^2)` in `sessions.count`, `644` sessions magnified the work by `(644 / 50)^2 ≈ 166×` compared to a 50-root session list.
2. **`Debug` (`-Onone`) compilation in `OpenCodeTests`**:
   - Unit tests run under `-Onone`, where Swift collection/dictionary/Sharing generics and `Date.FormatStyle` run ~4–6× slower than `Release` (`-O -whole-module-optimization`).
3. **Unconditional `@Shared(.fileStorage)` lock writes and CoW breaks**:
   - Baseline `makeDetail` and `markReadLocally` unconditionally called `$lastViewedSessionIDs.withLock`, `$sessionReadDates.withLock`, and `$manuallyUnreadSessionKeys.withLock` and mutated `sessions[index].viewedMilliseconds` on every tap, breaking Copy-on-Write on `sessions`.
4. **Direct `HomeFeature().reduce(into:action:)` harness overhead + `xcodebuild` `OSLog` redirection**:
   - Calling `reducer.reduce(into:action:)` directly in a loop reconstructs `HomeFeature.body` (`_ReducerBuilder` chain) on every call (`~5.7 ms/call` in `-Onone`), whereas a live TCA `Store` builds `reducer.body` once at store initialization.
   - Baseline `LabMarks.mark` unconditionally called `perfLog.info(...)` on every `sessionTapped` and `contentBatch`, which under `xcodebuild test` synchronously writes to redirected stderr (`~3 ms/call`).

### True Production-Scale Win (`50` Root Sessions)

When `HomeFeature.State.sessions` holds **50 root sessions** (`parentID == nil`, matching production `GET /api/session?parentID=null&limit=50`):

| Operation (`50` roots, `-Onone` on `studio`) | Synthetic 50-Root Baseline (`anomaly/main`) | After (`perf/switching`: synthetic 50 roots / workload 50 roots + 594 subagents) | Real-App Impact |
| --- | ---: | ---: | --- |
| **1 full drawer row prep pass** (`home_drawer_row_prep_50_ms` / `workload_50roots_drawer_row_prep_ms`: `StatusSnapshot` + `pinnedSessions` + `recentSessions` + per-row `indicator`/`isMuted`/`isUnread`/`DrawerTimestamp`) | **`78.30 ms`** | **`1.86 ms` / `1.56 ms`** (**`42.1×` faster** on synthetic 50 roots) | Eliminates repeated `@Shared` lock reads, `busySessionIDs` ancestor walks, and uncached `Date.FormatStyle` formatting across drawer rows |
| **1 drawer indicator pass** (`home_indicators_50_ms`) | **`25.72 ms`** | **`0.87 ms`** (**`29.5×` faster**) | `StatusSnapshot` snapshots `@Shared` sets/dicts and `busySessionIDs` once per pass instead of per row |
| **1 drawer section sort/filter pass** (`home_drawer_50_ms`) | **`13.20 ms`** | **`0.64 ms`** (**`20.5×` faster**) | Snapshots `pinnedSessionKeys` once per pass |
| **20 live `contentBatch` flushes** (`home_content_batch_50_ms` / `workload_50roots_content_batch_ms`) | **`2,363.45 ms`** (`118.2 ms/flush`) | **`121.90 ms` / `113.57 ms`** (`5.7–6.1 ms/flush`, of which `~5.7 ms` is `-Onone` `HomeFeature.body` rebuild) | `InAppNoticeInput`, `AppBadgePublication`, and `ShareTargetsPublication` compare unchanged collections by CoW buffer identity (with `knownParents` traversing at most `sessionSnapshotLimit = 8` remembered families) instead of scanning all sessions on every 75 ms flush |
| **10 cached session switches** (`home_switch_cached_50_ms` / `workload_50roots_switch_cached_ms`) | **`1,405.59 ms`** (`140.6 ms/switch`) | **`151.00 ms` / `139.00 ms`** (`13.9–15.1 ms/switch`, of which `~5.7 ms` is `-Onone` `HomeFeature.body` rebuild) | Net reducer + `.onChange` cost per switch in `-Onone` drops **`9.31×`** |
| **10× 40-message settled transcript JSON decodes** (`workload_decode_settled40_top10_ms`) | **`54.81 ms`** (`5.48 ms/page`) | **`25.87 ms`** (`2.59 ms/page`, **`-52.8%`, `2.12×` faster**) | Halves JSON decode CPU on large settled sessions |
| **10× 30-message initial transcript JSON decodes** (`workload_decode_30_top10_ms`) | **`24.70 ms`** (`2.47 ms/page`) | **`18.52 ms`** (`1.85 ms/page`, **`-25.0%`, `1.33×` faster**) | Faster initial page decode |

---

## 2. End-to-End UI Switching (`PerformanceLabTests` on `studio`: `anomaly/main` vs `perf/switching`)

*(Note: `scripts/gauntlet-fixture.py` seeds 10 sessions (`ses_gauntlet_01..10`) and 1 subagent (`ses_gauntlet_tour_child`). At `N = 10` sessions, `O(N^2)` drawer loops are small, so cached `session_tap → session_first_frame` is already ~30 ms (1–2 frames) on both branches; the end-to-end improvements show up in `testSwitchSessions` wall time, drawer-close dropped frames, and eliminating the repeated `localspeechrecognition` XPC spawn and TCA `forEach` pop warning.)*

| End-to-End UI Metric (`PerformanceLabTests` on `studio`) | `anomaly/main` (`1b29d046`) | `perf/switching` (`b1beeb7f`) | Delta / Notes |
| --- | ---: | ---: | --- |
| `testSwitchSessions` Clock Monotonic Time (`iterationCount = 7`) | `3.163 s` (RSD `1.45%`) | **`3.008 s` (RSD `0.79%`)** | **`-155 ms` (`-4.9%`)** |
| `testSwitchSessions` Peak Physical Memory | `64,595.3 kB` (`63.08 MiB`) | **`64,559.1 kB` (`63.05 MiB`)** | **`-36.2 kB`** (flat) |
| `cached_switch_rtt0_first_frame` (p50 / p95) | `32 ms` / `36 ms` | **`30 ms` / `32 ms`** | 0 pre-frame requests |
| `cached_switch_rtt0_drawer_close_dropped` (p50 / max) | `3` / `4` frames | **`2` / `2` frames** | Fewer dropped frames during drawer close |
| `cached_switch_rtt180_first_frame` (p50 / p95) | `31 ms` / `37 ms` | **`28 ms` / `34 ms`** | 0 pre-frame requests |
| `cached_switch_rtt180_drawer_close_dropped` (p50 / max) | `1` / `2` frames | **`1` / `2` frames** | Identical |
| `cached_switch_rtt500_first_frame` (p50 / p95) | `28 ms` / `80 ms` | **`31 ms` / `79 ms`** | 0 pre-frame requests |
| `cached_switch_rtt500_drawer_close_dropped` (p50 / max) | `2` / `12` frames | **`1` / `12` frames** | `-1` dropped frame p50 |
| `memory_9_sessions_first_frame` (p50 / p95, 8 switches) | `31 ms` / `118 ms` | **`34 ms` / `109 ms`** | **`-9 ms` p95** |
| `memory_9_sessions_drawer_close_dropped` (p50 / max) | `3` / `14` frames | **`3` / `13` frames** | `-1` max dropped frame |
| `uncached_switch_rtt0_first_frame` (p50 / p95) | `52 ms` / `54 ms` | **`53 ms` / `62 ms`** |Within 1 frame |
| `uncached_switch_rtt0_drawer_close_dropped` (p50 / max) | `4` / `6` frames (`61 ms` step p95) | **`3` / `5` frames (`49 ms` step p95)** | **`-1` dropped frame p50/max, `-12 ms` max step** |
| `uncached_switch_rtt180_first_frame` (p50 / p95) | `277 ms` / `287 ms` | **`276 ms` / `288 ms`** | 1st frame after `?limit=12` fetch |
| `uncached_switch_rtt500_first_frame` (p50 / p95) | `587 ms` / `594 ms` | **`592 ms` / `604 ms`** | 1st frame after `?limit=12` fetch |
| `uncached_switch_rtt500_drawer_close_dropped` (p50 / max) | `0` / `3` frames (`72 ms` step p95) | **`0` / `0` frames (`18 ms` step p95)** | **0 dropped frames (`-54 ms` max step)** |
| `cold_launch_rtt180` (p50 / p95) | `388 ms` / `486 ms` | **`476 ms` / `479 ms`** | Renders persisted snapshot before network |
| `resume_rtt0_data` / `resume_rtt180_data` (p50) | `39 ms` / `271 ms` | **`21 ms` / `276 ms`** | Causal `getSession` → `transcript` refresh |

---

## 3. Synthetic & Workload CPU Benchmark Tables (`HomeFeatureTests` on `studio`)

### Synthetic Reducer & Drawer CPU (50 / 500 / 2,000 Sessions)

| Metric | Baseline Median (±MAD) | After Median (±MAD) | Delta | Speedup | Checksum |
| --- | ---: | ---: | ---: | ---: | ---: |
| `home_indicators_50_ms` (1 pass × 50 sessions) | `25.719 ms` (±0.471) | `0.872 ms` (±0.077) | **`-96.6%`** | **`29.5×`** | `128` |
| `home_indicators_500_ms` (1 pass × 500 sessions) | `366.680 ms` (±8.745) | `1.010 ms` (±0.041) | **`-99.7%`** | **`363.0×`** | `128` |
| `home_indicators_2000_ms` (1 pass × 2,000 sessions) | `1,485.164 ms` (±8.727) | `1.681 ms` (±0.046) | **`-99.9%`** | **`883.6×`** | `128` |
| `home_drawer_50_ms` (1 pass × 50 sessions) | `13.198 ms` (±0.155) | `0.643 ms` (±0.036) | **`-95.1%`** | **`20.5×`** | `400` |
| `home_drawer_500_ms` (1 pass × 500 sessions) | `124.540 ms` (±1.756) | `1.439 ms` (±0.014) | **`-98.8%`** | **`86.5×`** | `4000` |
| `home_drawer_2000_ms` (1 pass × 2,000 sessions) | `505.092 ms` (±4.161) | `3.881 ms` (±0.064) | **`-99.2%`** | **`130.1×`** | `16000` |
| `home_drawer_row_prep_50_ms` (1 pass × 50 sessions) | `78.296 ms` (±2.337) | `1.858 ms` (±0.024) | **`-97.6%`** | **`42.1×`** | `4576` |
| `home_drawer_row_prep_500_ms` (1 pass × 500 sessions) | `749.183 ms` (±9.946) | `7.753 ms` (±0.065) | **`-99.0%`** | **`96.6×`** | `40560` |
| `home_switch_cached_50_ms` (10 cached switches) | `1,405.588 ms` (±20.892) | `151.004 ms` (±2.737) | **`-89.3%`** | **`9.31×`** | `160` |
| `home_switch_cached_500_ms` (10 cached switches) | `13,992.835 ms` (±249.452) | `183.257 ms` (±0.500) | **`-98.7%`** | **`76.4×`** | `160` |
| `home_content_batch_50_ms` (20 live batches) | `2,363.446 ms` (±41.007) | `121.895 ms` (±1.897) | **`-94.8%`** | **`19.4×`** | `168` |
| `home_content_batch_500_ms` (20 live batches) | `26,785.720 ms` (±486.655) | `119.815 ms` (±1.449) | **`-99.6%`** | **`223.6×`** | `168` |
| `home_subagent_push_pop_50_ms` (10 push+pop cycles) | `2,366.504 ms` (±65.374) | `141.375 ms` (±0.305) | **`-94.0%`** | **`16.7×`** | `160` |
| `home_subagent_push_pop_500_ms` (10 push+pop cycles) | `26,236.829 ms` (±500.068) | `140.870 ms` (±1.432) | **`-99.5%`** | **`186.2×`** | `160` |
| `home_catch_up_cycle_50_ms` (Catch Up entry + 6 dismissals + undo + exit) | `781.418 ms` (±11.552) | `41.349 ms` (±0.281) | **`-94.7%`** | **`18.9×`** | `160` |
| `home_catch_up_cycle_500_ms` (Catch Up entry + 6 dismissals + undo + exit) | `8,191.759 ms` (±103.524) | `51.584 ms` (±0.489) | **`-99.4%`** | **`158.8×`** | `160` |

### Real 20-Minute Workload (`workload-2026-10-13-20m.json`)

| Workload Metric | Baseline Median (±MAD) | After Median (±MAD) | Delta | Speedup |
| --- | ---: | ---: | ---: | ---: |
| `workload_50roots_switch_cached_ms` (10 switches, 50 roots + 594 subagents) | — *(added after `parentID == nil` filter)* | `139.002 ms` (±0.493) | — | `13.9 ms/switch` |
| `workload_50roots_content_batch_ms` (20 batches, 50 roots + 594 subagents) | — *(added after `parentID == nil` filter)* | `113.569 ms` (±0.734) | — | `5.68 ms/batch` |
| `workload_50roots_drawer_row_prep_ms` (1 pass, 50 roots + 594 subagents) | — *(added after `parentID == nil` filter)* | `1.558 ms` (±0.004) | — | `1.56 ms/pass` |
| `workload_switch_cached_ms` (10 switches, all 644 sessions in `sessions`) | `15,248.826 ms` (±250.369) | `170.406 ms` (±2.440) | **`-98.9%`** | **`89.5×`** |
| `workload_content_batch_ms` (20 batches, all 644 sessions in `sessions`) | `27,034.800 ms` (±516.716) | `119.269 ms` (±0.875) | **`-99.6%`** | **`226.7×`** |
| `workload_drawer_row_prep_ms` (1 pass, all 644 sessions in `sessions`) | `1,333.966 ms` (±13.210) | `6.311 ms` (±0.061) | **`-99.5%`** | **`211.4×`** |
| `workload_decode_settled40_top10_ms` (decode 10 × 40-message settled pages) | `54.810 ms` | `25.871 ms` (±0.161) | **`-52.8%`** | **`2.12×`** |
| `workload_decode_30_top10_ms` (decode 10 × 30-message initial pages) | `24.702 ms` (±0.641) | `18.524 ms` (±0.211) | **`-25.0%`** | **`1.33×`** |
| `workload_decode_12_top10_ms` (decode 10 × 12-message first-frame pages) | `11.358 ms` (±0.447) | `9.283 ms` (±0.033) | **`-18.3%`** | **`1.22×`** |
| `workload_cold_disk_decode_ms` (10 cached entries) | `17.406 ms` (±0.849, `1.43 MB` tie-broken set) | `10.635 ms` (±0.098, `1.96 MB` deterministic set) | **`-38.9%` raw** | **`1.64×` raw** |

---

## 4. Proof of Zero Behavior Change for Selective Message Decoding & Refresh Ordering

### A. Exhaustive Field Audit of `MessagePayload`, `ContentPartPayload`, and `ToolContentPayload` (`OpenCode/OpenCodeClient.swift`)

`MessagePayload`, `ContentPartPayload`, and `ToolContentPayload` are `private struct`s inside `OpenCodeClient.swift`. They are **never** stored, persisted, or exposed outside `OpenCodeClient`. Their **only** consumers are `OpenCodeClient.requestMessage` (`line 2117`) and `OpenCodeClient.decodeTranscriptPage` (`line 2137`), both of which immediately pass each `MessagePayload` to `transcriptItems(for:)` (`lines 2156–2268`) to produce `[OpenCodeTranscriptItem]`.

All downstream features — `CachedTranscriptSnapshots` (disk cache, which encodes/decodes `[OpenCodeTranscriptItem]`), `HomeFeature.transcriptCache`, `LinkPreviewExtractor` (reads `.assistantMarkdown` blocks), `AgentFileReference` (reads `.assistantMarkdown` / `.tool` / `.userFiles`), `VoiceCallCoordinator` & `LiveCallCoordinator` (`assistantReply` has its own dedicated `ReplyPayload` decoder at `line 2367`), `SessionExporter` (exports from `[OpenCodeTranscriptItem]`), `DrawerSessionPreview` (reads `[OpenCodeTranscriptItem]`), and `ShareInbox` — consume `[OpenCodeTranscriptItem]` only. Context gauge (`requestContextUsage`) uses its own dedicated `decodeContextUsage` decoder at `line 2785`.

Every field read by `transcriptItems(for:)` is decoded for its `message.type`:

| `message.type` | Fields Read by `transcriptItems(for:)` (`lines 2157–2267`) | Fields Decoded by `MessagePayload.init(from:)` (`lines 4107–4166`) | Fields Skipped (Never Read for This Type) |
| --- | --- | --- | --- |
| `"user"` | `id`, `text`, `metadata`, `files` | `id`, `type`, `text`, `metadata`, `files` | `description`, `command`, `shellID`, `status`, `exit`, `output`, `name`, `content`, `error`, `summary`, `providerContext`, `tokens`, `model`, `previous`, `retry`, `outcome` |
| `"assistant"` | `id`, `content`, `error`, `retry` | `id`, `type`, `content`, `error`, `retry` | `tokens`, `model`, `previous` (context gauge uses `decodeContextUsage`), `providerContext`, `text`, `description`, `metadata`, `command`, `shellID`, `status`, `exit`, `output`, `name`, `files`, `summary`, `outcome` |
| `"shell"` | `id`, `shellID`, `status`, `exit`, `command`, `output` | `id`, `type`, `shellID`, `status`, `exit`, `command`, `output` | All non-shell fields |
| `"skill"` | `id`, `name` | `id`, `type`, `name` | All non-skill fields |
| `"compaction"` | `id`, `status`, `error`, `tokens`, `summary`, `providerContext != .null` (`compaction(_:)` at `line 3340`) | `id`, `type`, `status`, `error`, `tokens`, `summary`, `hasProviderContext` (`c.contains(.providerContext) && !c.decodeNil(forKey: .providerContext)`) | Full `providerContext` JSON tree (only non-null presence is used), all non-compaction fields |
| `"model-switched"` | `id`, `model`, `previous` | `id`, `type`, `model`, `previous` | All non-switch fields |
| `"synthetic"` | `id`, `description`, `metadata` (`syntheticNotice` at `line 3383`) | `id`, `type`, `description`, `metadata` | `text` (model-facing payload text; AGENTS.md: *"Inbox `synthetic.payload.text` is model-facing data, not a user bubble: render a compact human-facing notice from its description/metadata instead"*) |
| `"idle"` | `id`, `outcome`, and (when `outcome == "failed"`) `error` | `id`, `type`, `outcome`, and (when `outcome == "failed"`) `error` | `error` when `outcome != "failed"`, all other fields |
| `ContentPartPayload` | `"text"` → `text`; `"tool"` → `id`, `name`, `state`, `time`; `default` (`"reasoning"`) → `nil` (`lines 2186–2215`) | `"text"` → `type`, `text`; `"tool"` → `type`, `id`, `name`, `state`, `time`; `"reasoning"` → `type` only | `"reasoning"` `text` and `state` (`reasoningEncryptedContent`), which `transcriptItems(for:)` unconditionally drops (`default: return nil`) |
| `ToolContentPayload` | `"text"` → `text` (`line 2201`); `"file"` → `mime`, `uri` when `mime.lowercased().hasPrefix("image/")` (`toolImages` at `line 2283`) | `"text"` → `type`, `text`; `"file"` → `type`, `mime`, and `uri` when `mime?.lowercased().hasPrefix("image/") == true` | Non-image `"file"` `uri`s (e.g. PDF data URIs, which `toolImages` skips at `line 2283`) |

### B. Page Refresh Ordering (`SessionFeature.authoritativeRefresh`)

- In commit `c2eaf7e9` (originally `2857b88d`), we initially experimented with running `openCodeClient.getSession` and `openCodeClient.transcript` concurrently via `async let` inside `SessionFeature.authoritativeRefresh`.
- During the independent read-only code review, the reviewer identified a subtle causal-ordering requirement: `refreshResponse` passes `refresh.observed` (`getSession`'s `idleMilliseconds` watermark) to `acknowledgeViewed`. Running `getSession` **before** `transcript` guarantees that the transcript response is captured at or after the session state that produced `observed.idleMilliseconds`; if `getSession` and `transcript` ran concurrently and `transcript` completed just before a run finished while `getSession` completed just after, `acknowledgeViewed` could acknowledge an `idleMilliseconds` watermark whose final reply was not in `transcript`.
- Therefore, in commit `b1beeb7f` (originally `eb71712a`), we **reverted** the concurrent `getSession` + `transcript` change in `SessionFeature.authoritativeRefresh`, preserving the exact `anomaly/main` causal sequence (`async let reading = readContext()`, then `getSession`, then `transcript`).

---

## 5. Overlap / Conflict Check with `perf/streaming` (`R-70`)

Checked with `git merge-tree --write-tree HEAD perf/streaming`:
- **Result**: Clean tree `b080c676731a8f92084b32461a17c9e024e5933b` with **zero merge conflicts**.
- **File overlap analysis**:
  - `OpenCode/OpenCodeClient.swift`: `perf/streaming` modifies SSE event decoding (`EventEnvelope`, `serverEvent(from:)`, `OpenCodeLiveContentEvent.isDurableBoundary` around lines 3830–3995), whereas `perf/switching` modifies `OpenCodeJSONValue` (lines 484–565), `assistantReply` (line 2363), `decodeContextUsage` (line 2785), and `MessagePayload` / `ContentPartPayload` / `ToolContentPayload` (lines 4062–4328). The hunks are completely disjoint and compose cleanly: `perf/streaming` reduces how often full-page REST reads are triggered during SSE streaming, and `perf/switching` speeds up decoding each REST `/message` page when fetched.
  - `OpenCode/SessionFeature.swift`: `perf/streaming` modifies `upsertLiveText` / `upsertLiveTool` (`lastIndex`), while `perf/switching` only guards `.onChange(of: { $0.offersManualMoveToBackground ? $0.foregroundWork : nil })` at line 3967. Disjoint.
  - `OpenCode/SessionView.swift`: `perf/streaming` modifies `SessionTranscriptView.body` / `buildEntries`, while `perf/switching` only guards `.onDisappear { if store.isVisible { store.send(.visibilityChanged(false)) } }` at line 2046. Disjoint.

---

## 6. Verification & Correctness Test Runs (`studio`)

1. **Signed-Disabled Release Build (`generic/platform=iOS`)**:
   - `xcodebuild build -project OpenCode.xcodeproj -scheme OpenCode -configuration Release -destination "generic/platform=iOS" CODE_SIGNING_ALLOWED=NO` → **`BUILD SUCCEEDED`**.
2. **Full `OpenCodeTests` Unit Suite (`-only-testing:OpenCodeTests` on `studio`)**:
   - **`2,006 passed`, `4 failed`, `13 skipped`** across all 97 test suites.
   - The 4 failures (`DictationInputTests/audioHeardWhileTheModelPreparesReachesItFirst`, `DictationInputTests/stoppingBeforeTheModelIsReadyKeepsTheAudio`, `SessionFeatureTests/audioHeardBeforeTheModelIsReadyReachesIt`, and `ShareCredentialsTests/keychainItemRoundTripsUpdatesAndRemoves`) are pre-existing environment failures on `anomaly/main` when running unsigned (`CODE_SIGNING_ALLOWED=NO` strips keychain access-group entitlements for `ShareCredentialsTests`, and Simulator's `AVAudioConverter` traps in `DictationInput.connect`).
   - All switching, Home, decoding, badge, notice, share, What's New, and dictation lifecycle suites pass 100%:
     - `HomeFeatureTests` (including `SessionSwitchTests` [17 tests], `inMemoryTranscriptCacheRetainsTheOpenSessionAndPrioritySessions`, `homeCPUPerformance`, `switchingCPUPerformance`) — **PASSED**
     - `OpenCodeClientDecodingTests` (32 tests, including mixed-case `IMAGE/PNG` tool image attachment decoding) — **PASSED**
     - `WhatsNewTests` (14 tests) & `WhatsNewTryItTests` (8 tests) — **PASSED**
     - `AppIconBadgeTests` (21 tests), `InAppNoticeTests` (20 tests), `ShareHandoffTests`, `SubagentStackTests`, `CatchUpTests`, `SelectedTranscriptCancellationTests`, `LiveDictationTests` (11 tests) — **ALL PASSED**
3. **UI & Motion Audit Suites on `studio` (`OpenCodeUITests`)**:
   - `BackSwipeTests` (4 tests: subagent push/pop back swipe, leading-edge swipe over code block, root swipe opens drawer, Settings back swipe) — **4/4 PASSED**
   - `NewSessionLabTests` (6 tests, including `testSendingFromADraftHoldsTheHeaderAndTranscriptStill`) — **6/6 PASSED**
   - `DrawerKeyboardLabTests` (3 tests, including `testSwitchingSessionsFromTheDrawerLandsWithTheKeyboardDown`) — **3/3 PASSED**
   - `MotionAuditTests` (light + dark: `testColdLaunchIntoTheLastViewedSession`, `testReturnFromDrawerWithMessageFromWhileAway`, `testReturnFromDrawerWithMessageFromWhileAwayOnASlowLink`, `testSwitchingSessionsQuickly`) — **4/4 PASSED (8 light+dark audits, 0 findings)**
   - `DrawerEdgesTests` (2 tests) — **2/2 PASSED**
   - `GauntletTests` (`testLeavingCatchUpReturnsToTheDrawerAsItWas`, `testCatchUpRowMarksAllAsReadAndCardTitleOpensTheSession`, `testDrawerIndicatorsFollowChoreographyAcrossLinks`, `testMarkReadClearsDrawerIndicatorImmediately`, `testWorkingSubagentKeepsIdleParentBusyAndOpensFromComposer`, `testRunningRowsSurviveSessionSwitchesAndAFailedLookup`, `testDrawerReopensPromptlyWithOneHundredRows`, `testOpenSessionsColdAndWarmAcrossLinks`, `testSessionSwitchChromeTiming`, `testSessionSwitchRestoresBackgroundWorkInFirstFrame`, `testDrawerOpensWhileTranscriptStillLoading`) — **11/11 PASSED**
   - `PerformanceLabTests` (`testSwitchSessions`, `testMeasureCachedAndSubagentSwitches`, `testMeasureColdUncachedAndResumeSwitches`) — **3/3 PASSED**
