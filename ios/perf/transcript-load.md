# Transcript open latency

## Goal
Minimize tap → transcript visible for session detail.

## Current implementation (September 15, 2026)

Initial loads request the newest 30 messages and show the last 20 rendered items.
Earlier history now uses 40-message cursor pages through `historyPage`, with
independent cancellation and retry state. It is no longer capped by one
200-message fetch. The figures below are historical measurements, not a new
benchmark of cursor paging or the current server.

## Benchmarks
- Pipeline stages (fetch/decode/map): `OpenCodeTests/TranscriptBenchmarkTests` (gated on `TEST_RUNNER_BENCH=1`, needs `TEST_RUNNER_OPENCODE_PASSWORD` and `TEST_RUNNER_BENCH_SESSION`)
- Perceived open: the [responsiveness gauntlet](../scripts/GAUNTLET.md). `GauntletTests` (for example `testMeasureNonPrefetchedSessionOpenAtRTT0`) drives real opens and `python3 scripts/gauntlet-fixture.py report` pairs the DEBUG app's lab marks.
  - Marks: `session_tap` → `session_data` → `session_first_frame` → `session_layout_done`
  - The August findings below came from a since-retired OSLog script (`scripts/bench-open.sh`); the gauntlet replaced it.
- Do NOT benchmark via serve-sim AX polling: one AX dump takes ~3.6s and dominates the measurement.

## Findings (2026-08-07, iPhone 17 Pro Max sim, local next-17000)
- Payload for `limit=60` was 1.18MB / 400–1500ms server time; `limit=30` is 185KB / 100–250ms (superlinear: a huge message sits between position 30–60).
- Decode (2ms) and markdown mapping (9ms) are negligible.
- Eager layout of 60 items cost ~300ms after data; windowed 20 items ~150ms.

## Experiments
| Hypothesis | Change | Before | After | Decision |
|---|---|---|---|---|
| Layout of 60 eager items dominates | Render last 20, "Show earlier" reveals more | data→frame ~300ms | ~150ms | keep |
| Payload size dominates fetch | Initial fetch limit 60 → 30 (then used a 200-message expansion) | tap→data ~441ms | ~250ms | keep initial limit; expansion replaced by cursor paging |
| Refetch on reopen wastes the whole fetch | In-memory transcript cache in HomeFeature, stale-while-revalidate | fetch on every open | instant reopen | keep |

## Dead ends
- Flipped LazyVStack for lazy bottom anchoring: breaks iOS 26 scroll-edge effect (blur covers whole screen). Reverted.
- LazyVStack + `defaultScrollAnchor(.bottom)`: overshoots past content (items at negative y).
- AX-poll perceived benchmark: pure tooling noise (3.6s/dump).

## Remaining floor in the August measurement
- Server fetch ~100–250ms (server-bound) + ~350ms push animation (overlapped). Next plausible wins are server-side or speculative prefetch of top sessions after home load.
