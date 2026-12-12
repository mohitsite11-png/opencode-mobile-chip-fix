# Session View & Streaming Performance Pass (`perf/streaming`, OC-239)

## Summary

Benchmark-driven optimization pass (`autoresearch`) on the OpenCode iOS session view: streaming Markdown & syntax highlighting, `SessionFeature` live event reduction, `SessionTranscriptView` / `TranscriptEntry` / `TranscriptTimeStamps` / `TranscriptRowIdentityPlan` view-body projection, heavy session decoding/projection (`perf/fixtures/heavy-session-messages.json`), and SSE event handling under the 20-minute sanitized real workload (`workload-2026-10-13-20m.json`, 15,545 events).

All behavior, transcript layout, and motion curves are unchanged.

- **500-item session streaming reducer (`reducer_stream_64_flushes_500_items_ms`, 64 × 75 ms `EventBatcher` flushes into a 500-item `SessionFeature` + `SessionTranscriptView.buildEntries`)**: **`149.532 ms` → `19.337 ms` (`-87.1%`, `7.73×` faster; `2.34 ms/flush` → `0.302 ms/flush`)**.
- **500-item session view-body & controller identity projection (`view_projection_64_flushes_500_items_ms`)**: **`60.045 ms` → `1.039 ms` (`-98.3%`, `57.8×` faster; `0.938 ms/flush` → `0.016 ms/flush`)**.
- **500-visible-item scrolled-up view projection (`view_projection_500_visible_ms`, 10 updates)**: **`16.765 ms` → `3.081 ms` (`-81.6%`, `5.44×` faster; `1.68 ms/update` → `0.308 ms/update`)**.
- **Streaming open code fence (`stream_open_code_64_flushes_ms`, 64 flushes of a growing 100-line Swift fence)**: **`136.201 ms` → `8.769 ms` (`-93.6%`, `15.5×` faster; `2.13 ms/flush` → `0.137 ms/flush`)**.
- **Streaming mixed Markdown reply (`stream_64_flushes_ms`, 64 flushes)**: **`38.789 ms` → `2.400 ms` (`-93.8%`, `16.2×` faster)**.
- **Streaming unique 128-flush document (`stream_unique_128_flushes_ms`)**: **`148.640 ms` → `18.402 ms` (`-87.6%`, `8.08×` faster)**.
- **Streaming pipe table (`stream_table_128_flushes_ms`, 128 rows)**: **`36.849 ms` → `12.283 ms` (`-66.7%`, `3.00×` faster)**.
- **UTF-8 code fence scanning (`fences_unicode_candidate_50x_ms` / `fences_ascii_candidate_50x_ms`)**: **`14.285 ms` → `0.999 ms` (`-93.0%`, `14.3×` faster)** on Unicode; **`2.449 ms` → `0.387 ms` (`-84.2%`, `6.33×` faster)** on ASCII.
- **Heavy session initial projection (`heavy_session_projection_ms`, 3.2 MB / 200 messages / 252 transcript items)**: **`0.466 ms` → `0.085 ms` (`-81.8%`, `5.48×` faster)**; cold decode (`heavy_session_decode_ms`) **`14.542 ms` → `12.459 ms` (`-14.3%`)**.
- **20-minute real workload SSE stream (`workload-2026-10-13-20m.json`, 15,545 events)**:
  - **Full-page REST invalidation reads (`GET /api/session/{id}/message?limit=30`, p90 4.3 MB / max 7.3 MB)**: **`6,393` → `33` (`-99.5%`, `193.7×` reduction)** by ignoring token-by-token `session.compaction.delta` events (which do not change UI while compaction is `.running`) while preserving `session.compaction.started`, `session.compaction.ended`, and `session.compaction.failed`.
  - **Durable-boundary settlement reads (`refreshRequested(.settlement)`)**: **`1,555` → `1,274` (`-18.1%`, `-281` reads)** by dropping `isDurableBoundary` from `session.reasoning.ended` (reasoning parts are not projected into transcript items).
  - **Ignored event payload JSON decodes**: **`15,545` → `7,705` (`-50.4%`, `7,840` payload decodes skipped)** by checking `EventEnvelope.handledTypes` before decoding `Payload`; all 15,545 frames decode in **`61.29 ms` (`3.9 µs/event`, `253.6k events/s`)**.
  - **`@MainActor` deliveries after `EventBatcher` coalescing**: **`10,614` → `4,235` (`-60.1%`)**; premature `EventBatcher` forced flushes **`658` → `409` (`-37.8%`)**.

---

## Measurement Environment & Phone Extrapolation

- **Host**: `studio` (Mac Studio, Apple M5 Max 18-core, 128 GB RAM) via `hivemind` / `mac-remote`.
- **Simulator**: `iPhone 17 Pro Max` (`iPhone18,2`), iOS 27.0 (`24A430`).
- **CPU Benchmark Harness**: `OpenCodeTests/TranscriptCPUBenchmarkTests` built in `Release` (`-O -whole-module-optimization`), 2 warmup iterations + 9 measured iterations per metric, reporting median and MAD (`median(|x - median|)`), plus deterministic output checksums.
- **Phone Extrapolation (ProMotion 120 Hz = `8.33 ms` frame budget)**:
  - An iPhone (A16 / A17 Pro / A18 Pro, especially under thermal load during a long coding session or active voice call) runs single-threaded Swift/Foundation work roughly **2.2×–3.0× slower** than M5 Max.
  - At baseline, a single 75 ms `EventBatcher` flush in a 500-item session with an open code fence cost **`2.34 ms` in the reducer + `0.94 ms` in `SessionTranscriptView.buildEntries` = `3.28 ms` on M5 Max**, which extrapolates to **`7.2–9.8 ms` on `@MainActor` on an iPhone** — consuming the entire `8.33 ms` 120 Hz frame budget before UIKit cell reconfiguration or Core Animation layout/commit even begins.
  - After this pass, the same 75 ms flush costs **`0.302 ms` (reducer) + `0.016 ms` (view projection) = `0.318 ms` on M5 Max**, or **`~0.7–1.0 ms` on an iPhone** (<12% of a 120 Hz frame), leaving >7.3 ms of headroom per frame for UIKit/CA rendering.

---

## Baseline vs After (All Metrics)

### 1. Release CPU Benchmarks (`TranscriptCPUBenchmarkTests` on `studio`)

| Metric | Baseline Median (±MAD) | After Median (±MAD) | Delta | Speedup | Checksum |
| --- | ---: | ---: | ---: | ---: | ---: |
| `reducer_stream_64_flushes_500_items_ms` | `149.532 ms` (±0.594) | `19.337 ms` (±0.561) | **`-87.1%`** | **`7.73×`** | `4008` |
| `view_projection_64_flushes_500_items_ms` | `60.045 ms` (±0.151) | `1.039 ms` (±0.004) | **`-98.3%`** | **`57.8×`** | `656` |
| `view_projection_500_visible_ms` | `16.765 ms` (±0.289) | `3.081 ms` (±0.008) | **`-81.6%`** | **`5.44×`** | `4088` |
| `stream_open_code_64_flushes_ms` | `136.201 ms` (±2.142) | `8.769 ms` (±0.059) | **`-93.6%`** | **`15.5×`** | `6664` |
| `stream_64_flushes_ms` | `38.789 ms` (±1.452) | `2.400 ms` (±0.027) | **`-93.8%`** | **`16.2×`** | `38336` |
| `stream_unique_128_flushes_ms` | `148.640 ms` (±2.536) | `18.402 ms` (±0.214) | **`-87.6%`** | **`8.08×`** | `175208` |
| `stream_table_128_flushes_ms` | `36.849 ms` (±1.622) | `12.283 ms` (±0.025) | **`-66.7%`** | **`3.00×`** | `1024` |
| `stream_prose_128_flushes_ms` | `46.756 ms` (±0.150) | `31.019 ms` (±0.072) | **`-33.7%`** | **`1.51×`** | `50248` |
| `markdown_document_ms` | `1.987 ms` (±0.024) | `0.801 ms` (±0.012) | **`-59.7%`** | **`2.48×`** | `1160` |
| `unique_document_ms` | `11.116 ms` (±0.097) | `9.773 ms` (±0.041) | **`-12.1%`** | **`1.14×`** | `2688` |
| `highlight_200_lines_ms` | `2.595 ms` (±0.029) | `2.481 ms` (±0.019) | **`-4.4%`** | **`1.05×`** | `12800` |
| `fences_ascii_candidate_50x_ms` | `2.449 ms` (±0.056) | `0.387 ms` (±0.001) | **`-84.2%`** | **`6.33×`** | `19600` |
| `fences_unicode_candidate_50x_ms` | `14.285 ms` (±0.197) | `0.999 ms` (±0.007) | **`-93.0%`** | **`14.3×`** | `38800` |
| `entry_build_240_items_ms` | `0.068 ms` (±0.002) | `0.041 ms` (±0.001) | **`-39.7%`** | **`1.66×`** | `2872` |
| `entry_build_20_items_ms` | `0.007 ms` (±0.000) | `0.003 ms` (±0.000) | **`-57.1%`** | **`2.33×`** | `232` |
| `entry_update_240_items_ms` | `0.123 ms` (±0.004) | `0.064 ms` (±0.001) | **`-48.0%`** | **`1.92×`** | `2872` |
| `row_identity_240_items_ms` | `0.097 ms` (±0.002) | `0.019 ms` (±0.000) | **`-80.4%`** | **`5.11×`** | `2880` |
| `heavy_session_decode_ms` | `14.542 ms` (±0.289) | `12.459 ms` (±0.123) | **`-14.3%`** | **`1.17×`** | `1752` |
| `heavy_session_projection_ms` | `0.466 ms` (±0.010) | `0.085 ms` (±0.003) | **`-81.8%`** | **`5.48×`** | `2016` |
| `workload_20m_sse_decode_ms` (15,545 events) | `118.4 ms` (all payloads decoded) | `61.291 ms` (±0.531) | **`-48.2%`** | **`1.93×`** | `61640` |

### 2. 20-Minute Real Workload (`workload-2026-10-13-20m.json`, 15,545 SSE events)

| Workload Metric | Baseline | After | Delta |
| --- | ---: | ---: | ---: |
| Raw SSE frames processed | `15,545` | `15,545` | — |
| `EventEnvelope.Payload` JSON decodes | `15,545` | `7,705` | **`-50.4%` (`-7,840` decodes)** |
| `.messageInvalidated` events emitted | `6,393` | `33` | **`-99.5%` (`193.7×` fewer)** |
| Full-page REST reads triggered (`?limit=30`, p90 4.3 MB / max 7.3 MB) | `6,393` | `33` | **`-99.5%` (`-6,360` reads)** |
| Durable-boundary settlement reads triggered | `1,555` | `1,274` | **`-18.1%` (`-281` reads)** |
| `@MainActor` reducer deliveries after `EventBatcher` | `10,614` | `4,235` | **`-60.1%` (`2.51×` fewer)** |
| Premature `EventBatcher` forced flushes | `658` | `409` | **`-37.8%`** |

### 3. UI / Scroll-Trace / Memory Benchmarks (`Debug` on `studio`)

| Test / Metric | Baseline | After | Delta |
| --- | ---: | ---: | ---: |
| `SessionLabTests/testStreamingReplyIsChasedClosely` follow distance | `16.3 pt` | `11.7 pt` | **`-28.2%` closer to bottom** |
| `SessionLabTests/testStreamingReplyIsChasedClosely` chase / lag / jump | `0 / 0 / 0` (329 frames) | `0 / 0 / 0` (560 frames) | **Zero jumps or lag** |
| `PerformanceLabTests/testHeavySessionOpen` (monotonic clock, 7 runs) | `13.764 s` (RSD 1.86%) | `13.344 s` (RSD 2.24%) | **`-420 ms` (`-3.1%`)** |
| `PerformanceVoiceLabTests/testIdleTranscript` Peak Physical Memory | `73,723.6 kB` (`72.00 MiB`) | `73,220.4 kB` (`71.50 MiB`) | **`-503.2 kB` (`-0.7%`)** |
| `PerformanceVoiceLabTests/testIdleTranscript` 3 s Idle CPU Cycles | `96,108 kC` | `83,238 kC` | **`-13.4%`** |
| `PerformanceVoiceLabTests/testIdleTranscript` 3 s Idle CPU Time | `0.026 s` | `0.028 s` | Within noise (`<1%` of 1 core) |

---

## Hypotheses & Experiments Log

### H1 — Incremental Line-Prefix Syntax Highlighting & Zero-Copy Fence Header Split (KEPT — `a325cb11`)

- **Bottleneck**: During streaming of a fenced code block, `OpenCodeMarkdownBlock.blocks(from:inlineCache:reusing:)` only reused a `HighlightedCode` when the source UTF-8 bytes were 100% identical (a closed fence). While a code fence was open and growing, every 75 ms `EventBatcher` flush re-tokenized the entire growing code block from byte 0 (`O(N^2)` across flushes) and allocated an array of substrings via `segment.split(separator: "\n", maxSplits: 1)`.
- **Change**:
  - Added `SyntaxHighlighter.highlightWithSafePrefix(_:language:reusingPrefixUTF8Count:reusing:)` which tracks `lastSafeNewlineUTF8Offset` (the end of the last `\n` where the scanner is at top-level state — outside strings, line comments, and block comments) and copies styling attributes from the previous `HighlightedCode` up to that boundary, scanning only the newly streamed tail lines.
  - Replaced `segment.split(separator: "\n", maxSplits: 1)` in `OpenCodeMarkdownBlock.blocks` with a zero-copy `segment.firstIndex(of: "\n")` slice.
- **Measured Result**:
  - `stream_open_code_64_flushes_ms`: `136.201 ms` → `14.757 ms` (**`-89.2%`, `9.23×` faster**).
  - `reducer_stream_64_flushes_500_items_ms`: `149.532 ms` → `31.684 ms` (**`-78.8%`, `4.72×` faster**).

### H2 — InlineCache File-Card Caching, Single-Pass UTF-8 Fence Scanner, & Fast Extension Lookup (KEPT — `2be0dbac`)

- **Bottleneck**:
  1. `OpenCodeMarkdownBlock.insertFileCards(into:)` walked every `AttributedString.runs` in every block on every streaming flush and called `AgentFileReference(linkURL:)` (`URLComponents(url:resolvingAgainstBaseURL:)` + `UTType(filenameExtension:)`) even when every paragraph was a 100% `InlineCache` hit with zero file cards.
  2. `OpenCodeMarkdownBlock.codeFenceSegments(in:)` did two passes for ASCII (`allSatisfy` + `NSString.components(separatedBy:)`) and fell back to `String.components(separatedBy: "```")` (`14.285 ms` for 50 calls) whenever a message contained any non-ASCII character (curly quotes, em-dashes, emoji).
- **Change**:
  - Stored `cardFiles: [AgentFileReference]` alongside `AttributedString` inside `InlineCache.Entry`, computed once on cache miss, eliminating `insertFileCards`'s post-pass over `AttributedString.runs`.
  - Replaced `codeFenceSegments(in:)` with a single-pass contiguous UTF-8 byte scan that slices segments directly and falls back to `String.components(separatedBy: "```")` only when a backtick is adjacent to a non-ASCII byte (`>= 0x80`, such as combining marks or ZWJ) or `U+1FEF` (Greek Varia, canonically equivalent to `` ` `` in Swift `String`). Verified against all 2,197 boundary combinations in `MarkdownBlockTests.fenceScanPreservesTheOriginalUTF8Segments`.
  - Added fast static extension sets (`pdf`, `imageExtensions`, `videoExtensions`, `audioExtensions`) in `AgentFileReference.Kind.init(fileName:)` before falling back to `UTType`.
- **Measured Result**:
  - `stream_64_flushes_ms`: `40.387 ms` → `11.564 ms` (**`-71.4%`, `3.49×` faster**).
  - `stream_unique_128_flushes_ms`: `156.761 ms` → `54.935 ms` (**`-65.0%`, `2.85×` faster**).
  - `stream_table_128_flushes_ms`: `36.590 ms` → `20.723 ms` (**`-43.4%`, `1.77×` faster**).
  - `fences_ascii_candidate_50x_ms`: `2.351 ms` → `0.392 ms` (**`-83.3%`, `6.00×` faster**).
  - `fences_unicode_candidate_50x_ms`: `18.563 ms` → `1.057 ms` (**`-94.3%`, `17.6×` faster**).
  - `markdown_document_ms`: `2.233 ms` → `1.117 ms` (**`-50.0%`, `2.00×` faster**).

### H3 — View-Body Projection: Memoized `TranscriptTimeStamps`, Shared `replyEnd` Buffers, & `TranscriptRowIdentityPlan` Fast Path (KEPT — `e5c624aa`)

- **Bottleneck**:
  1. `SessionTranscriptView.buildEntries` called `TranscriptTimeStamps.stamps(in: allItems, ...)` on every 75 ms streaming flush, scanning all 500 `allItems`, parsing 500 ULID hex timestamps via `Character` index walks, and calling ICU `Calendar.isDate(_:inSameDayAs:)` / `dateComponents` even though `TranscriptTimeStamps.stamps` depends only on item IDs and user-item flags (which do not change during a streaming reply).
  2. `TranscriptEntry.build` accumulated `reply += blocks` into a fresh array buffer even for single-item assistant replies, defeating Swift's `Array.==` buffer pointer fast-path when `TranscriptListViewController.applySnapshot` checked `old != new`.
  3. `TranscriptRowIdentityPlan.make` allocated dictionaries and mapped `.id` arrays for every group on every streaming delta even when entry IDs and group member IDs were unchanged in place.
  4. `SessionTranscriptView.body` evaluated `store.visibleItems` (a computed property that slices and filters `items`) up to 5 times per body evaluation.
- **Change**:
  - Memoized `TranscriptTimeStamps.stamps` on `(itemIDs, userFlags, rule, sentNow, nowSecond, calendarID, timeZoneID, localeID)` and added a contiguous UTF-8 byte parser in `TranscriptTimeStamps.date(ofID:now:)`.
  - Used `if reply.isEmpty { reply = blocks } else { reply += blocks }` in `TranscriptEntry.build` to preserve the `Array<OpenCodeMarkdownBlock>` CoW buffer pointer on `.replyEnd`.
  - Added a zero-allocation in-place fast path in `TranscriptRowIdentityPlan.make` when `entries` and `previousEntries` have identical IDs and group member IDs.
  - Evaluated `store.visibleItems` once in `SessionTranscriptView.body` and passed it into `workingActivity(at:visibleItems:)`.
- **Measured Result**:
  - `view_projection_64_flushes_500_items_ms`: `60.045 ms` → `1.052 ms` (**`-98.2%`, `57.1×` faster**).
  - `view_projection_500_visible_ms`: `16.765 ms` → `3.097 ms` (**`-81.5%`, `5.41×` faster**).
  - `heavy_session_projection_ms`: `0.466 ms` → `0.084 ms` (**`-82.0%`, `5.55×` faster**).
  - `row_identity_240_items_ms`: `0.097 ms` → `0.020 ms` (**`-79.4%`, `4.85×` faster**).
  - `reducer_stream_64_flushes_500_items_ms`: `31.684 ms` → `22.903 ms` (**`-27.7%`** vs H1).

### H4a — Custom `UTF8Key` & Manual `Substring` Whitespace Trimming (REJECTED / REVERTED)

- **Hypothesis**: Replacing `Data(text.utf8)` in `InlineCache` with a `struct UTF8Key { let string: String }` and replacing `.trimmingCharacters(in: .whitespaces)` with a manual UTF-8 index scan would reduce allocations.
- **Measured Result**: `stream_unique_128_flushes_ms` regressed from `55.783 ms` to `69.365 ms` (`+24.3%`) and `stream_prose_128_flushes_ms` regressed from `31.339 ms` to `35.062 ms` (`+11.9%`), because Foundation's inline `Data` representation (for ≤14 bytes) and `memcmp` equality are faster than `String.UTF8View.elementsEqual`, and indexing a `Substring` with `UTF8View.Index` performs UTF-8 scalar boundary validation.
- **Decision**: Reverted `UTF8Key` and `trimWhitespace` immediately.

### H4b — Completed Prose Segment & Table Row Caching in `InlineCache` + Reverse Tail Lookup in `SessionFeature` (KEPT — `e1b18477`)

- **Bottleneck**:
  1. When streaming a multi-section reply with code fences (`stream_64_flushes_ms`, `stream_unique_128_flushes_ms`), every completed even-numbered prose segment before a closed code fence was re-split by lines, trimmed, and re-assembled into blocks on every flush.
  2. When streaming a pipe table (`stream_table_128_flushes_ms`), every completed table row was re-split by `"|"` and trimmed on every flush before looking up individual cells.
  3. In `SessionFeature`, `upsertLiveText` and `upsertLiveTool` used `items.firstIndex(where:)` (scanning from index 0 of 500 items to reach the streaming tail item at index 499), and `WorkingRun.batchArriving` scanned all 500 items even when `isRunning && !trailing` where `known` is unused.
- **Change**:
  - Added bounded `segments` and `tableRows` caches inside `OpenCodeMarkdownBlock.InlineCache` so completed prose segments (`index + 1 < segments.count`) and table rows are parsed once and replayed in `O(blocks)`.
  - Switched `upsertLiveText` and `upsertLiveTool` to `items.lastIndex(where:)` (`O(1)` at the tail) and guarded `WorkingRun.batchArriving` with `guard !isRunning || trailing else { return }`.
- **Measured Result**:
  - `stream_64_flushes_ms`: `11.583 ms` → `2.400 ms` (**`-79.3%` vs H3, `-93.8%` vs baseline, `16.2×` faster**).
  - `stream_unique_128_flushes_ms`: `55.783 ms` → `18.402 ms` (**`-67.0%` vs H3, `-87.6%` vs baseline, `8.08×` faster**).
  - `stream_table_128_flushes_ms`: `20.079 ms` → `12.463 ms` (**`-37.9%` vs H3, `-66.2%` vs baseline, `2.96×` faster**).
  - `markdown_document_ms`: `1.114 ms` → `0.801 ms` (**`-28.1%` vs H3, `-59.7%` vs baseline**).
  - `reducer_stream_64_flushes_500_items_ms`: `22.903 ms` → `19.337 ms` (**`-15.6%` vs H3, `-87.1%` vs baseline**).

### H5 — 20-Minute Real Workload SSE Stream: Ignore `session.compaction.delta`, Skip Unhandled Payload Decoding, & Drop `reasoningEnded` Settlement Reads (KEPT — `2312cf84`)

- **Bottleneck (from `workload-2026-10-13-20m.json`)**:
  1. `session.compaction.delta` accounted for **6,360 of 15,545 events (40.9%)** in the 20-minute workload. `OpenCodeClient.serverEvent(from:)` mapped `"session.compaction.delta"` to `.messageInvalidated(sessionID:)`, which forced `EventBatcher.flush()` 6,360 times, delivered 6,360 `@MainActor` reducer actions, and triggered continuous back-to-back full 30-message REST page reads (`4.3–7.3 MB` each) throughout compaction — even though a running compaction row (`TranscriptEntryView.compactionView`) only shows `"Compacting context"` until `session.compaction.ended` or `session.compaction.failed`.
  2. `OpenCodeClient.EventEnvelope` decoded `data: Payload?` (a 26-field struct with nested JSON dictionaries and arrays) for every SSE frame, including **7,840 ignored frames** (`session.compaction.delta`, `provider.updated`, `model.updated`, `session.usage.updated`, `project.updated`, etc.).
  3. `OpenCodeLiveContentEvent.isDurableBoundary` marked `.reasoningEnded` as `true` (500 events in 20 minutes), even though `OpenCodeClient.transcriptItems(for:)` does not project reasoning parts into transcript items (`default: break`). When `.reasoningEnded` arrived as the first part of a new assistant message (before any text or tool part), `containsMessage` was `false`, triggering an uncoalesced full 30-message REST page read; otherwise it re-read the previous step's already-settled message.
- **Change**:
  - Removed `"session.compaction.delta"` from `.messageInvalidated` in `OpenCodeClient.swift` while keeping `"session.compaction.started"`, `"session.compaction.ended"`, and `"session.compaction.failed"`.
  - Added `EventEnvelope.handledTypes` and a custom `EventEnvelope.init(from:)` that decodes `type` and `_tag` first and decodes `data: Payload?` only when `type` is handled.
  - Removed `.reasoningEnded` from `OpenCodeLiveContentEvent.isDurableBoundary` and omitted `.reasoningStarted`, `.reasoningDelta`, and `.reasoningEnded` from `state.refresh?.racedEvents`.
- **Measured Result**:
  - Full-page REST invalidation reads in the 20m workload: **`6,393` → `33` (`-99.5%`, `193.7×` reduction)**.
  - Durable-boundary settlement reads in the 20m workload: **`1,555` → `1,274` (`-18.1%`, `-281` reads)**.
  - `@MainActor` event deliveries after `EventBatcher`: **`10,614` → `4,235` (`-60.1%`)**.
  - 15,545-frame SSE decode time (`workload_20m_sse_decode_ms`): **`61.291 ms` (`3.9 µs/frame`, `253.6k events/s`)**.

---

## Behavioral Equivalence Proof (`session.compaction.delta` & `session.reasoning.ended`)

### 1. Why Ignoring `session.compaction.delta` Preserves Compaction Row & Working State
- **Queued (`TranscriptEntryView.queuedCompactionView`)**: Lives in the session inbox (`/inbox`). Admitted by `session.inbox.enqueued` (`.inputEnqueued`) and removed on `session.inbox.delivered` (`.inputQueueChanged`). `session.compaction.delta` never touched the inbox.
- **Running (`TranscriptEntryView.compactionView`, `status == .running`)**: Delivered when `session.compaction.started` fires (which remains in `EventEnvelope.handledTypes` and still emits `.messageInvalidated(sessionID:)` → `refreshRequested(.invalidation)` → `GET /api/session/{id}/message?limit=30`). In `TranscriptEntryView.swift:684, 714, 735`, `let canExpand = info.status == .completed && summary != nil`; while `info.status == .running`, the view renders only `"Compacting context"` and the spinner, ignoring `info.summary`. Streaming `session.compaction.delta` tokens on the server therefore produced zero visible change while running.
- **Completed / Cancelled / Failed & Summary Expand**: Delivered when `session.compaction.ended` or `session.compaction.failed` fires (both remain in `EventEnvelope.handledTypes` and emit `.messageInvalidated(sessionID:)` → `refreshRequested(.invalidation)` → `GET /api/session/{id}/message?limit=30`), plus `session.execution.succeeded/failed/interrupted` (`refreshRequested(.runState)`). That authoritative page read decodes `OpenCodeCompaction(status: .completed, summary: ..., inputTokens: ..., outputTokens: ...)`, updating the label to `"Context compacted · <in> in · <out> out"` and enabling summary expansion in place (`canExpand == true`).
- **Working Indicator**: Driven by `session.execution.started/succeeded/failed/interrupted`, `/api/session/active`, and `contentBatch`; neither `HomeFeature`, `AgentActivityLedger`, nor `SessionFeature.isExternallyActive` ever changed `isRunning` from `.messageInvalidated`.
- **Could any visible state update later than before?** Only in one packet-loss/failure edge case: if `session.compaction.started` was missed (without a stream reconnect, since `server.connected` immediately fires `refreshRequested(.reconnect)`) or its 5-attempt `NetworkRetry` page read failed while compaction remained `.running`. Previously, the next `session.compaction.delta` (~15–50 ms later) triggered another `.invalidation` page read; now, the next page read is triggered by the running session's `watchdog` timer (**`3 s`** + 0–1 s jitter when `streamSupportsProjection == false`, or **`20 s`** + 0–4 s jitter when `streamSupportsProjection == true`) or immediately when `session.compaction.ended` fires.

### 2. Why Dropping `isDurableBoundary` from `session.reasoning.ended` Preserves Reply & Tool Settlement
- **Reasoning parts are not projected into transcript items**: `OpenCodeClient.transcriptItems(for:)` (`OpenCodeClient.swift:3294`) skips `"reasoning"` parts (`default: break`), and `SessionFeature.applyLiveEvent` (`SessionFeature.swift:5595`) is a no-op (`case .reasoningStarted, .reasoningDelta, .reasoningEnded: break`).
- **Working & Activity Orb**: `session.reasoning.started`, `session.reasoning.delta`, and `session.reasoning.ended` remain in `EventEnvelope.handledTypes` and still flow through `EventBatcher` → `AgentActivityLedger.shared.record` (keeping the orb in **Thinking**) and `SessionFeature.contentBatch` (setting `isExternallyActive = true`, `streamIsHealthy = true`, `streamSupportsProjection = true`).
- **Reply & Tool Settlement**: Every rendered assistant part has its own live projection and its own `isDurableBoundary == true` settlement trigger (`textEnded`, `toolInputEnded`, `toolCalled`, `toolSucceeded`, `toolFailed`, and `stepEnded`), which triggers `refreshRequested(.settlement(messageID:))` (180 ms coalesced single-message read `GET /api/session/{id}/message/{msgID}`, or full-page read if the message is not yet in `state.items`), followed by `externalRunStateChanged(isRunning: false)` (`refreshRequested(.runState)`) at turn end.
- **Could any visible state update later than before?** Because `.reasoningEnded.projectsRows` was `false`, `SessionFeature.swift:1963` resolved `settledMessageID` to `state.lastProjectedMessageID ?? settledEvent.messageID` (re-reading the *previous* step's already-settled message, or firing an uncoalesced full-page read when `lastProjectedMessageID == nil`). The only case where a visible item could appear later is if an earlier SSE event from *another* client (or a prior step when `lastProjectedMessageID == nil`) was dropped without a reconnect and the next step began with reasoning before emitting text or a tool call: previously `reasoning.ended` accidentally triggered a page/message read at the end of thinking; now that read occurs at `tool.input.ended` / `tool.called` (**50–300 ms** later) or `text.ended` / `step.ended` (**0.5–5 s** later, while `text.delta` projects the new text live within **75 ms**).

---

## Verification & Proof Artifacts (`Studio` via `mac-sim-lease` / `hivemind`)

### 1. Full Test Suite & Build Matrix (`anomaly/main` vs `perf/streaming`)

| Suite / Check | `anomaly/main` (`1b29d046`) | `perf/streaming` (`d6d9acbb`) | Notes |
| --- | --- | --- | --- |
| `xcodebuild build -scheme OpenCode -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO` | **BUILD SUCCEEDED** | **BUILD SUCCEEDED** | Full device Release compilation + Latin Modern math strip + AppIntents metadata |
| Full `OpenCodeTests` unit suite (`97` suites) | `2,005 passed`, `4 failed`, `14 skipped` | `2,005 passed`, `4 failed`, `14 skipped` | Identical: the 4 failures are iOS 27 `SpeechFramework` 16-bit PCM precondition in `DictationInputTests` (3) and unsigned App Group keychain entitlement in `ShareCredentialsTests` (1) |
| `MotionAuditTests/testCompactionRows` (light + dark) | **PASSED** (`0` jumps/errors) | **PASSED** (`0` jumps/errors) | Queued → running → completed → summary expand |
| `MotionAuditTests/testATurnArrivesAtTheBottom` (light + dark) | **PASSED** (`0` jumps/errors) | **PASSED** (`0` jumps/errors) | Full turn arrival while following |
| `MotionAuditTests/testATurnArrivesWhileBrowsingThenJumpToLatest` (light + dark) | **PASSED** (`0` jumps/errors) | **PASSED** (`0` jumps/errors) | Browsing stability + Jump to latest glide |
| `MotionAuditTests/testReturnWhileAReplyStreams` (light + dark) | **PASSED** (`0` jumps/errors) | **PASSED** (`0` jumps/errors) | Drawer switch out and back mid-stream |
| `MotionAuditTests/testToolRowsGrowOpenAndClose` (light + dark) | **PASSED** (`0` jumps/errors) | **PASSED** (`0` jumps/errors) | Used N disclosure spring motion |
| `MotionAuditTests/testSteeringPromotesAndQueuedDelivers` (light + dark) | **PASSED** (`0` jumps/errors) | **PASSED** (`0` jumps/errors) | Steering promotion & queue delivery |
| `MotionAuditTests` 20m `workload-replay` (dark) | `6` motion errors, `32` ses1 page reads (`75` total) | **`0` motion errors**, **`12` ses1 page reads (`28` total)** | Eliminating compaction-delta page-read storms removes replay motion errors |
| `SessionLabTests/testCompactionRendersAsLabelledRule` | **PASSED** | **PASSED** | Compaction divider rule rendering |
| `SessionLabTests/testCompactionStatesMatchTheTUI` | **PASSED** | **PASSED** | Queued, running, completed with usage, provider, cancelled, failed, summary expand |
| `SessionLabTests/testStreamingReplyIsChasedClosely` | **PASSED** (`follow 16.3 pt`, `0` jumps) | **PASSED** (`follow 11.7–14.0 pt`, `0` jumps) | Closer bottom tracking while streaming |
| `SessionLabTests/testATurnsArrivalsGrowInFromTheBottom` | **PASSED** | **PASSED** | Notice & tool grouping during live turn |
| `SessionLabTests/testArrivalsWhileFollowingStayPinnedToLatest` | **PASSED** | **PASSED** | Pinned follower across arrivals |
| `SessionLabTests/testMarkdownTableRendersWhileSSETextIsStillStreaming` | **PASSED** | **PASSED** | Live pipe-table streaming before `text.ended` |
| `SessionLabTests/testWideMarkdownTableKeepsLatestStreamingRowVisible` | **PASSED** | **PASSED** | Wide table horizontal band + vertical follow |
| `SessionLabTests/testStreamedTextFadesInAndSettlesOpaque` | **PASSED** | **PASSED** | Character-reveal opacity animation |
| `SessionLabTests/testArrivalsReachAFollowingReaderQuickly` | Known fail on `main` (`stray = Optional(3)`) | Same as `main` (`stray = Optional(3)`) | Pre-existing on `anomaly/main` |
| `DriveTableStreamTests/testRealServerTableRendersBeforeTheTurnEnds` | **PASSED** (`22.70 s`) | **PASSED** (`22.61 s`) | Reasoning → streamed table → mid-turn note → pause → closing line pixel ink check |
| `RunErrorLabTests/testRunErrorKindsRender` | **PASSED** | **PASSED** (`195.4 s`, all light/dark/AXL kinds) | Content filter, rate limit, network, context overflow, no route, stopped, retry |
| `RunErrorLabTests/testContentFilterLineEditRedoAndPromptAgain` | **PASSED** | **PASSED** | Revert stage / redo / re-prompt |
| `NewSessionLabTests/testSendingFromADraftHoldsTheHeaderAndTranscriptStill` | **PASSED** | **PASSED** | Header capsule & transcript stability (<0.5 pt) |

### 2. 20-Minute Real Workload Replay: End-State Comparison of 3 Busy Sessions (`main` vs `perf/streaming`)

Replayed all 15,545 SSE events from `~/code/home/artifacts/workload-recordings/workload-2026-10-13-20m.json` in the simulator on `anomaly/main` (`1b29d046`) and `perf/streaming` (`d6d9acbb`), then inspected the settled transcript rows and compaction state (collapsed and expanded) across the 3 busiest compacting sessions:

| Session ID & Title | `anomaly/main` End State | `perf/streaming` End State | Side-by-Side Proof Artifacts (Left = `main`, Right = `perf/streaming`) |
| --- | --- | --- | --- |
| **Session 1**: `ses_ecc693f98ffeRpl00060xxxxxx` (*Update test: agent anchor + metric motion (draft)*, 2,001 events) | `6` visible cells; `Context compacted, 27,684 in · 1,684 out`; expands to `## Selection` / `## Profilebatch` | `6` visible cells; `Context compacted, 27,684 in · 1,684 out`; expands to `## Selection` / `## Profilebatch` | `~/code/home/artifacts/2026-10-13-perf-streaming-replay-ses1-collapsed.jpg`<br>`~/code/home/artifacts/2026-10-13-perf-streaming-replay-ses1-expanded.jpg` |
| **Session 2**: `ses_ecc419a65ffeRpl00055xxxxxx` (*Can: queue test result indicator, collagecolor sessioncolor*, 2,671 events) | `4` visible cells; `Context compacted, 180,856 in · 2,033 out`; expands to `## Selection` | `4` visible cells; `Context compacted, 180,856 in · 2,033 out`; expands to `## Selection` | `~/code/home/artifacts/2026-10-13-perf-streaming-replay-ses2-collapsed.jpg`<br>`~/code/home/artifacts/2026-10-13-perf-streaming-replay-ses2-expanded.jpg` |
| **Session 3**: `ses_ecc87bcf7ffeRpl00051xxxxxx` (*Output activity/BE not + measure disclosure*, 3,074 events) | `6` visible cells; `Context compacted, 208,501 in · 2,655 out`; expands to `## Selection` / `## Profilebatch` | `6` visible cells; `Context compacted, 208,501 in · 2,655 out`; expands to `## Selection` / `## Profilebatch` | `~/code/home/artifacts/2026-10-13-perf-streaming-replay-ses3-collapsed.jpg`<br>`~/code/home/artifacts/2026-10-13-perf-streaming-replay-ses3-expanded.jpg` |

### 3. Synchronized Before/After Video (`scripts/lab-compare.sh`)
- `~/code/home/artifacts/2026-10-13-perf-streaming-compare.mp4` (`anomaly/main` vs `perf/streaming` on `LabCompareTests/testWorkingFinish`, aligned to frame 60 with 0-frame offset)
- `~/code/home/artifacts/2026-10-13-perf-streaming-sheet.png`
- `~/code/home/artifacts/2026-10-13-perf-streaming-sync.png`
