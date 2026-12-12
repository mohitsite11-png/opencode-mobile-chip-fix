# Transcript CPU review (2026-10-05)

## Target and method

Primary metric: `stream_64_flushes_ms`, CPU time spent parsing 64 successive
prefixes of a mixed Markdown reply through the production parser used by
`SessionFeature.upsertLiveText`. Secondary metrics isolate complete-document
parsing, syntax highlighting, 240-item transcript grouping, and row identity.

```sh
python3 scripts/bench-transcript-cpu.py \
  --device <iPhone-17-Pro-Max-UDID> --label baseline
```

The harness builds **Release** with testability enabled. Each metric has one
warmup and seven measured runs using `ContinuousClock`; output includes median,
median absolute deviation, min/max, and a consumed-output checksum. Synthetic
inputs require no live server or credentials. Artifacts go under
`.lab-output/transcript-cpu/<label>/`. Use a unique label for each experiment.

These are simulator CPU measurements, not frame-time or physical-phone claims.
The baseline includes the checkout's pre-existing uncommitted work.

## Review

- Live text re-parses the growing reply on each flush; the parser highlights
  every code fence, including already-completed fences.
- The highlighter constructs and appends a separate `AttributedString` for
  every token and intervening unstyled span.
- `TranscriptEntry.build` serializes all completed replies back to Markdown
  when the transcript view recomputes, even when Copy is never tapped.
- Row identity already skips overlap matching for unchanged rows. SSE already
  coalesces adjacent deltas before sending them to the reducer.
- Network work already has a first-frame critical lane, bounded prefetch and
  location reads, targeted settlement, and stream-aware watchdogs. Prior network
  experiments and their rejected hypotheses remain in `responsiveness.md`.

## Experiments

Baseline (`baseline-pooled`, iOS 26.5 simulator, Xcode 27.0):

| Metric | Median ms | MAD ms |
| --- | ---: | ---: |
| 64 streaming flushes | 430.631 | 8.058 |
| Complete Markdown document | 12.534 | 0.222 |
| Highlight 200 lines | 11.196 | 0.036 |
| Build 240 transcript items | 4.097 | 0.180 |
| Plan 240-item row identities | 0.145 | 0.002 |

H1: construct the attributed code string once and color token ranges in place,
instead of allocating and appending an attributed string per token/plain span.

**Keep H1:** highlighting 11.196 → 4.847 ms (confirmation 4.730 ± 0.055 MAD),
58% faster. The primary streaming workload moved 430.631 → 375.775 ms, but its
confirmation was 403.917 ± 9.606 ms; treat the streaming benefit as variable.
Complete-document parse and entry construction did not clearly change. Output
checksums match; optimized Markdown and agent-file tests pass, including added
Unicode, escaped quote, and incomplete-token boundaries.

H2: completed replies should retain their existing parsed blocks for Copy;
serialize to Markdown only on the tap. Extend the benchmark before changing
production code to include a normal 20-item window and a 240-item rebuild plus
equality check (the UIKit update path), so moving work into equality is visible.

**Keep H2:** the 240-item rebuild+comparison fell 5.301 → 0.184 ms; construction
alone fell 5.050 → 0.092 ms and the normal 20-item window 0.379 → 0.0067 ms.
The baseline run's other kernels were slower too, so don't interpret the exact
ratio as universal. Against the original cooler baseline, construction still
fell from 4.097 ms to about 0.09 ms. All 115 focused optimized tests pass.
Copy still converts the whole turn with the same serializer, now on demand;
the formatted-copy test exercises the reply-end payload as well as the parser.

### Paired confirmation (before → after → before, no intervening compilation)

Saved the candidate app/test bundle, built the old highlighter with H2 retained,
then alternated those binaries. The row work acts as an unchanged control.

| Metric | Before | After | Before again |
| --- | ---: | ---: | ---: |
| 64 streaming flushes | 392.460 ± 4.162 | **343.335 ± 2.927** | 390.075 ± 2.001 |
| Complete Markdown document | 12.521 ± 0.152 | **10.615 ± 0.168** | 12.597 ± 0.222 |
| Highlight 200 lines | 11.663 ± 0.173 | **4.444 ± 0.028** | 11.404 ± 0.127 |
| 240-item rebuild + comparison | 0.211 ± 0.008 | 0.202 ± 0.001 | 0.210 ± 0.011 |

Values are median ms ± MAD. H1 removes **12%** of mixed-stream parsing time,
**15%** of complete-document parsing and **61–62%** of highlighting in this
paired check. Checksums match in every run. Evidence labels:
`paired-before`, `paired-after`, `paired-before-confirm`.

### First-pass stopping point

Identity planning is about 0.14 ms and entry rebuilding/comparison about 0.2 ms
for 240 items. Further streaming gains would require incremental Markdown
parsing or cached parse results, with explicit invalidation, bounded memory,
and tests for incomplete fences/tables/links. These changes are larger than
the measured local fixes and are deferred pending a device trace showing the
remaining parse cost dominates. No network or cache-policy changes were made.

## Verification

- Full final Debug unit suite: **421 passed, 5 opt-in tests skipped**, no failures
  (`final-unit.xcresult`). The CPU benchmark is deliberately opt-in.
- Native iPhone 17 Pro Max lab: **4 passed** (`final-native.xcresult`):
  light/dark long-form Markdown and code, streamed tables including the final
  paragraph's pixel assertion, browsing position through streaming, and
  jump-to-latest with the keyboard after loading history.
- Reviewed uncropped native captures: adaptive code colors render correctly in
  both appearances; keyboard layout, Copy controls, and final streamed content
  paint. Screenshots and their manifest are in `final-native-attachments/`.
- Lab fixture: **25 Python tests passed**. `git diff --check` passed.
- Physical-phone frame times, energy, and memory were not measured. This pass
  establishes CPU improvements and simulator correctness, not a universal
  performance guarantee.

### Harness corrections

The initial XCTest needed `nonisolated` because the project defaults to main
actor isolation. The first running synchronous harness was killed during the
streaming workload. Benchmarks now run in a detached task and drain an
autorelease pool per sample and per simulated flush, matching temporary-object
lifetime between real stream deliveries. Only the completed `baseline-pooled`
run is used for comparisons.

## Second pass: repeated inline parsing

The continuation uses a dedicated iPhone 17 Pro Max simulator and an isolated
source snapshot of `7bdafb8` plus this pass's benchmark/parser changes. Parallel
Voice Mode edits broke the working checkout's Release build; a shared-simulator
test process was also killed. The dedicated simulator completed all workloads.

H3 hypothesis: unchanged paragraphs and table cells repeatedly invoke
Foundation's inline Markdown parser and file-link projection. Reusing exact
inline source values can save that work without implementing an incremental
Markdown grammar. The cache must have hard entry/source-size bounds, remain
thread-safe for REST decoding and live projection, and parse misses outside its
lock. Structural Markdown parsing and full-document card deduplication still run
on every input, so edits, unfinished syntax and table growth stay authoritative.

Baseline `h3-dedicated-baseline`, median ms ± MAD:

| Workload | Before |
| --- | ---: |
| Unique mixed document, cold | 21.973 ± 0.498 |
| 128 flushes, unique mixed reply | 1,468.646 ± 48.524 |
| 128 flushes, growing table | 887.513 ± 5.741 |
| 128 flushes, prose and links | 915.507 ± 6.206 |

The new workloads use unique headings, paragraphs, file names, links and code.
Candidate measurements start with a new empty cache for each sample and retain
it only across that sample's flushes; no process-warm cache can game the result.

Initial H3 candidate: 394.324 ms mixed, 90.860 ms table, 112.747 ms prose;
cold unique-document parse 21.286 ms. The Unicode regression test then caught
that Swift `String` keys conflate composed and decomposed source, changing
copied bytes and percent-encoded local-file links. Keys were changed to exact
UTF-8 `Data`; that correction must pass before retaining the experiment.

**Keep H3:** exact-byte keys measure 428.098 ms mixed, 95.771 ms table and
115.068 ms prose (71%, 89% and 87% less time than baseline), with cold unique
parsing at 21.435 ms. **109 focused tests pass**, including every-character
stream/rewind equivalence, Unicode byte preservation, concurrent misses,
eviction and oversized-input bypass. The cache holds at most 512 results and
128 KiB of UTF-8 source keys (not a claim about total resident memory).

H4 hypothesis: once inline parsing is reused, highlighting completed code fences
is a larger share of each flush. Reuse highlighted code from the previous row
by exact source and language, retaining no additional cross-reply cache. Changed
or unfinished code still gets highlighted whenever its source changes.

**Keep H4:** mixed streaming fell another 33%, from 428.098 → 286.309 ms;
table/prose controls stayed roughly level. The row supplies its previous code
blocks to the parser. Exact UTF-8 source/language keys prevent stale colors when
the code, language hint or Unicode encoding changes. No code-cache lifetime or
invalidation state was added to the reducer.

### Paired confirmation of the combined changes

`h4-paired` runs the same input both uncached and with reuse in the same binary.
The reuse path starts with an empty inline cache and empty previous row for
every sample; both paths retain only the latest result across their 128 flushes.

| Workload | Uncached ms ± MAD | Reused ms ± MAD | Reduction |
| --- | ---: | ---: | ---: |
| Unique mixed reply | 1,352.362 ± 25.972 | **290.075 ± 3.745** | **79%** |
| Growing table | 814.894 ± 6.487 | **98.990 ± 4.912** | **88%** |
| Prose and links | 878.809 ± 23.200 | **111.187 ± 0.882** | **87%** |

Cold unique-document parsing remains 21.422 ± 0.531 ms, compared with the
21.973 ± 0.498 ms baseline (no clear change). Every workload's output checksum
matches its uncached counterpart. Further grammar/state changes are unnecessary
for these gains: only expensive, pure rendering results are reused.

### Final checkout confirmation and verification

After the parallel build fixes landed, `h4-final-main` built and benchmarked the
working checkout directly, confirming the isolated-snapshot results:

| 128-flush workload | Uncached ms ± MAD | Reused ms ± MAD | Reduction |
| --- | ---: | ---: | ---: |
| Unique mixed reply | 1,304.117 ± 6.339 | **284.392 ± 3.474** | **78%** |
| Growing table | 821.612 ± 3.828 | **91.296 ± 0.118** | **89%** |
| Prose and links | 840.012 ± 3.923 | **111.309 ± 1.182** | **87%** |

- Full Debug suite: **467 passed, 5 opt-in skips**, no failures
  (`h4-final-unit.xcresult`).
- Native lab: **5 passed** (`h4-final-native.xcresult`): light/dark Markdown,
  streaming tables, wide streaming tables, browsing anchors, and keyboard jump
  after loading history. Reviewed uncropped light/dark, keyboard, and live-table
  screenshots in `h4-final-native-attachments/`; content and highlighting paint.
- Regression coverage compares fresh parsing with reused results through every
  character boundary and rewind, plus language/source replacements, Unicode
  byte identity, concurrent cache misses, eviction and oversized input.
- `git diff --check` passes. Independent code review found no blockers.

The cache is FIFO, bounded by entries and source bytes; replies exceeding its
working set can lose the inline speedup. The next useful investigation is a
physical-device trace of frame time, allocation pressure and energy, including
multiple active sessions and over-capacity replies. Those were not measured
here. Stop this CPU pass at the confirmed gains rather than adding incremental
grammar state without that evidence.
