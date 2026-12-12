# Native performance pass — 2026-10-06

The retained change is an ASCII-only Markdown fence scanner. Optimized same-process
comparisons cut scanner time by 69–71%; the paired ASCII prose-streaming kernel
also improves. Unicode keeps the original scanner. No measured launch or
whole-app speedup is claimed. The larger opportunities are transcript snapshot/layout
work and voice rendering, both owned by parallel branches.

The finished branch is rebased onto fetched `anomaly/main` at `70ce5ad`.
The retained production change is `2126f2d`. Post-rebase verification passes
621 unit tests (7 opt-in skips; 681 parameterized executions) and all four native
voice metric tests. No version changes or push are part of this pass.

| Rank | Experiment | Decision | Evidence |
| --- | --- | --- | --- |
| 1 | H3: NSString for ASCII, original scanner for Unicode | Keep | 69–71% less scanner time across two runs; byte-equivalence tests pass |
| 2 | H2: native `String.split` for every input | Discard | Full-parser gains did not survive paired controls; uncached mixed parsing regressed |
| 3 | H1: NSString for every input | Discard | Changed 166 of 1,331 Unicode boundary cases |

## Scope and method

Baseline: `e1242b7`, branch `ios-perf-pass`. Dedicated iPhone 17 Pro Max / iOS
26.5 simulator `FD6A0388-A15A-41D5-B392-AADD7376C60C`, Xcode 27.0 (27A266a).
Private derived data `.lab-build` (optimized kernels) and `.lab-build-ui`
(native DEBUG lab); fixture ports 4400–4499. No device claims.

Primary metric: repeated Markdown projection CPU time, subject to the baseline
and native profile identifying a real cost. Secondary: cold remembered launch,
session switching, drawer projections, layout/hitches, and retained memory.
One warmup plus seven samples; median and MAD. No timing assertions in tests.

Existing CPU harness:

```sh
python3 scripts/bench-transcript-cpu.py --device FD6A0388-A15A-41D5-B392-AADD7376C60C --label baseline
```

Native `PerformanceLabTests` is opt-in (`NATIVE_PERF=1`, `PERF_PORT=4400` in the
test runner). It collects XCTest clock, launch, and memory metrics and uses the
existing first-frame fixture marks. XCTest readiness overhead is reported
separately from app marks. Raw local evidence lives in `.lab-output/`.

Do not edit the scrolling/controller, refresh/merge, or voice-rendering paths
owned by parallel branches. Report measured opportunities there instead.

## Baseline caveats

- Production home snapshots request 50 root sessions. The 500/2,000-session
  kernels are stress cases; they do not represent a normal cold drawer.
- `LabMarks.isEnabled` turns on an all-session indicator projection after every
  Home action. The standalone streaming profiler leaves HTTP marks disabled.
- Unchanged Python session-lab tests currently fail the rename validation test
  and, under concurrent builds, the live-image settlement timing test (24/26
  pass). Family fixture tests pass (8/8). These are recorded before any app edit.

## Initial measurements

The three native metric tests pass. Seven measured XCTest iterations follow
XCTest's warmup. `baseline/metrics.json` retains every sample.

| Target | Baseline | Method |
| --- | ---: | --- |
| Remembered launch, app construction → transcript | 644 ms p50, 658 ms max | Fixture first-frame marks, 9 launches including setup |
| Launch | 2,294 ± 12 ms | XCTest OS AppLaunch signpost, median ± MAD |
| Warm session switch | 24–43 ms | First-frame marks after warmup/cache fill |
| Switch physical-memory peak | 56.36 MB ± 0.02 MB | XCTest, median ± MAD |
| Build 240 transcript items | 0.118 ± 0.001 ms | Optimized CPU kernel |
| Rebuild + compare 240 items | 0.259 ± 0.004 ms | Optimized CPU kernel |
| Row identity for 240 items | 0.188 ± 0.011 ms | Optimized CPU kernel |
| 128 mixed streaming flushes | 351.5 ± 26.0 ms | Optimized CPU kernel, cold cache per sample |
| 128 table streaming flushes | 92.2 ± 0.8 ms | Same |
| 128 prose streaming flushes | 111.8 ± 0.3 ms | Same |

The XCTest clock also includes automation, readiness waits, typing and
termination (6.2 s for switch, 19.6 s for the heavy-session cycle). It must not
be reported as app latency. The preliminary heavy run mixed cold/warm disk
state and its marks were cleared by the next test, so it is not an optimization
baseline. The harness now disables its disk cache and retains marks.

### Time Profiler diagnosis

`stream-time/profile.trace` records 30 s of the DEBUG app with HTTP timing
marks disabled, including 240 scheduled text deltas at 100 ms intervals.
The main thread has 3,803 ms of sampled CPU. Inclusive samples overlap:

- Transcript snapshot application: 1,886 ms. This is in the scrolling branch's
  files; defer edits and hand the trace to that branch.
- `SessionFeature.upsertLiveText`: 485 ms, with 481 ms in Markdown parsing.
- `appendTextBlocks`: 244 ms; file-card projection: 127 ms.
- `appendPullRequests`: 76 ms, mostly generic substring search even when the
  paragraph has no GitHub link.
- Entry building: 10 ms; row identities: 13 ms. Neither warrants another cache.

H1: the generic Swift Foundation `components(separatedBy:)` spends time in
`_StringCompareOptionsIterable._range` and `Substring` indexing. Test the
equivalent NSString splitter, keeping the Markdown grammar and cache policy.

**Discard H1:** a UTF-8 comparison across fence boundaries found 166 changed
outputs among 1,331 cases with NSString, including a joiner attached to the last
backtick. Its build also caught a non-void return in the new test helper; that
helper is fixed. No H1 performance result is claimed.

H2 uses native `String.split(separator:omittingEmptySubsequences:)` instead.
It matches the original splitter in all 1,331 host boundary cases, including
empty segments, runs of backticks, decomposed accents and emoji. Add native
parser regression tests for the fence/joiner and fence/accent cases too.

The initial H2 result is not a win: mixed streaming is 743 ± 146 ms, compared
with 351 ± 26 ms. Table/prose controls also slowed while another build ran.
Both original and candidate app/test binaries have been saved for an alternating
confirmation with no intervening compilation; do not keep the change on the
strength of the shorter repeated-section workload alone.

**Discard H2:** alternating saved binaries still moves the controls substantially.
Mixed cached parsing is 678 → 560 ms, while uncached mixed parsing is
2,207 → 2,413 ms; the 64-flush workload is essentially unchanged at 123.5 →
121.0 ms. This is insufficient evidence for changing the Unicode path.

H3 uses NSString only for all-ASCII input, retaining the original implementation
for Unicode. The Release harness now compares both scanners in the same process
on ASCII and Unicode documents, 50 scans per sample, alongside the full parser
workloads. A 2,197-case byte-equivalence test covers delimiters, NULs, empty
segments, CRLF, joiners, accents, emoji and canonically equivalent grave accents.

The first optimized same-process results (`transcript-cpu/ascii-fences`) are
17.752 ± 0.479 → 5.190 ± 0.039 ms for 50 ASCII scans, and
33.281 ± 0.752 → 33.186 ± 1.691 ms for Unicode. Every checksum matches. The
ASCII check is included in the candidate measurement.

**Keep H3:** the final no-build original → H3 → original comparison confirms
the same-process scanner gain: 20.394 ± 0.676 → 6.293 ± 0.276 ms (69%).
Unicode is 37.646 ± 0.322 → 37.888 ± 0.708 ms, within the observed spread.
The full-parser kernels are below; all three binaries produce identical shared
checksums. Each cell is median ± MAD in milliseconds, with one warmup and seven
samples. Evidence: `confirm-original-a`, `confirm-ascii`, `confirm-original-b`.

| Kernel | Original A | H3 | Original B | Interpretation |
| --- | ---: | ---: | ---: | --- |
| ASCII prose, 128 cached streaming flushes | 159.9 ± 2.9 | 101.3 ± 1.7 | 176.3 ± 5.7 | 37–43% below both controls |
| ASCII prose, 128 uncached flushes | 1,269.6 ± 43.4 | 873.1 ± 32.7 | 1,290.3 ± 27.9 | 31–32% below both controls |
| ASCII table, 128 cached flushes | 135.8 ± 2.3 | 119.5 ± 1.3 | 139.1 ± 2.5 | 12–14% below both controls |
| Repeated ASCII document | 6.25 ± 0.05 | 6.09 ± 0.49 | 6.11 ± 0.34 | No clear whole-document gain |
| Repeated ASCII, 64 flushes | 141.9 ± 7.7 | 115.3 ± 4.2 | 113.3 ± 2.9 | Control drift; no gain claimed |
| Mixed Unicode, 128 cached flushes | 559.1 ± 9.3 | 498.7 ± 13.3 | 494.1 ± 18.0 | Control drift; no gain claimed |
| Highlighting control | 7.09 ± 0.21 | 7.19 ± 0.45 | 6.69 ± 0.21 | Unchanged code, shared-host variation |

No build or profiling ran in this worktree during the comparison. Other branches
were using the shared host, so the same-process scanner result and the bracketed
ASCII workloads carry more weight than comparisons with the morning baseline.

A second caller-owned simulator, `387E92C6-E42D-48FE-A257-83204693B5BD`
(OpenCode Perf Traces, same model/runtime), isolates profiling from optimized
test installation. The first Allocations attempt captured onboarding because
the CPU harness had installed Release, whose lab environment is disabled. It
is excluded. The profiling script now installs the explicit DEBUG app first.

### Memory and frame-time limits

The corrected `baseline-allocations/profile.trace` captures the 300-delta long
reply and its painted final paragraph. Its allocation tracks are retained for
Instruments review; `xctrace export --toc` exposes only the signpost tables for
this template, so no allocation count is inferred from that export.

`baseline-memory-tail` samples host resident memory once a second through the
same 30-second growing reply and 35 seconds afterward. RSS starts at 286 MiB,
reaches about 347 MiB after settlement, then falls to 335 MiB at 65 s. This is
not XCTest's physical-footprint metric, and it is not evidence of a leak: the
app retains the newly rendered reply. A minutes-long phone soak is still needed.

The Animation Hitches instrument explicitly fails on the simulator:
`Hitches is not supported on this platform.` Its capture is excluded from
frame-time claims. Measure dropped frames, hitch ratios and Metal energy on a
phone. The Time Profiler traces and XCTest CPU/memory measurements remain valid
for their stated simulator workloads.

The unchanged Release Home kernel reports 50-session priority sorting at
0.185 ± 0.003 ms, indicators at 14.6 ± 0.25 ms, and drawer grouping at
11.3 ± 0.06 ms. At 2,000 sessions these are 17.0, 888 and 428 ms. These
include Shared/test-tracking reads and deliberately repeated ancestry, so they
are stress evidence, not native drawer latency. The actual text-stream trace
does not show Home projection dominating; no Home cache is added.

### Voice baseline

The first three native voice metric tests pass. Their 3-second samples report
4.5 ± 4.2 ms CPU idle, 44.9 ± 9.6 ms backgrounded, and 2,799 ± 16 ms with the
scripted call on screen. Call physical memory is flat at 58.35 MB; the background
call is flat at 51.05 MB. The demo repeats its loudness envelope every 14 seconds,
even after its captions finish, so this first run is an active scripted call,
despite the initial test's `testQuietVoiceCall` name. The harness now supplies an
empty recorded script for genuine quiet-call and covered-by-Settings samples.

The voice source is unchanged and belongs to the voice branch. Confirm the CPU
cost in an optimized phone build before treating simulator rendering cost as a
battery estimate. Background pausing works in this baseline.

### Confirmed silent and covered calls

The final measurements use an empty script, open captions to verify that fallback
demo speech is absent, and wait for a readiness mark before profiling. Seven
3-second windows, median ± MAD:

| State | CPU time per window | Peak physical memory |
| --- | ---: | ---: |
| Idle transcript | 0.009 ± 0.007 s | 57.22 MB |
| Silent muted call | 2.803 ± 0.030 s | 58.64 MB |
| Muted call behind Settings | 2.752 ± 0.048 s | 63.13 MB |
| Background call | 0.033 ± 0.002 s | 51.07 MB |

Evidence: `voice-confirmed` (silent, covered, idle) and
`voice-background-confirmed` (background). Physical memory is flat during the
silent/covered windows. The covered screenshot shows the call beneath the
translucent Settings sheet, rather than an absent call.

Separate 20-second Time Profiler replays attribute 18.44 s of silent-call samples
and 17.62 s of covered-call samples to `DotScopeRenderer.draw(in:)`. Of those,
`DotScopeSimulation.raster` accounts for 14.67 and 13.91 s. These are inclusive,
overlapping samples in DEBUG; the profiled replays' XCTest metrics are excluded.
Evidence: `voice-quiet-profile` and `voice-covered-profile`.

The first resumed `voice-final` run loaded an older runner and omitted the new
assertions/test; it is excluded. The corrected runner exposed a fixture-helper
mismatch (marks return 204, not 200), which is fixed in the probe. A subsequent
background test stopped at onboarding before measurement; its hierarchy is
retained, and the isolated background run passed. Explicitly installing both
the runner and DEBUG app, plus checking the expected metric test IDs, now avoids
silently accepting a stale runner or a zero-test run. No app workaround was added.

### Uncached heavy-session opening

`heavy-installed` passes with transcript disk caching disabled. Its final eight
opens are the current run; the fixture report also retains eight older opens in
its archive. Excluding the current run's warmup gives **182 ± 19 ms** from tap to
first frame and layout, with a 211 ms maximum. Each open receives 29,128 wire
bytes before the frame; decoding peaks at 17 ms. This is a paged opening on
loopback, not eager rendering of the complete heavy history. The preceding
`heavy-confirmed` launch stopped at onboarding and produced no valid measurement.
This is a baseline for future work, not a before/after gain.

### Rebase verification

The fetched main includes the Call & Answer voice-stage and audio changes
(`dda83b0`, `70ce5ad`). The rebase applied cleanly. Rebuilt Debug app and tests,
then reran the entire unit suite and all voice measurements in the foreground.
`rebased-unit.xcresult` reports 621 passed, 7 opt-in skips, zero failures; counting
parameterized executions separately gives 681 passes. `voice-rebased` passes all
four tests, including the silence assertion and Settings-covered call.

| Rebased voice state | CPU seconds per 3 s, median ± MAD | Peak physical memory |
| --- | ---: | ---: |
| Idle transcript | 0.0006 ± 0.0004 | 57.56 MB |
| Silent muted call | 2.784 ± 0.035 | 60.98 MB |
| Muted call behind Settings | 2.796 ± 0.033 | 66.32 MB |
| Background call | 0.074 ± 0.002 | 65.93 MB |

Silent/covered drawing remains costly in this DEBUG simulator after the upstream
voice-stage change. Those upstream changes include audio work, so do not attribute
the background CPU or memory difference to the ASCII scanner. The detailed
raster traces above predate the rebase; the four-state table is the final branch.

## Correctness and rendered evidence

- Complete Debug unit suite: 615 passed, 7 opt-in skips, no failures. With
  parameterized executions counted individually, xcresult reports 675 passes.
- Optimized focused suite: 41 passed across Markdown, file references and
  transcript entries, including the 2,197 exact-byte fence boundary comparisons.
- Six native lab tests passed: long-form Markdown in light/dark, streaming
  tables, wide streaming tables, jump-to-latest with keyboard/history, painted
  live tool images, and tool bursts. Uncropped screenshots were exported to
  `final-native/attachments`; inspected pixels show the code/table bands, streamed
  rows, checkerboard image and preserved keyboard draft.
- These native tests exercise accessibility queries and rendered pixels. They
  do not establish VoiceOver behavior or physical-device glass/scroll-edge quality.
- The unchanged Python session-lab rename test still fails (expected 422,
  received 204). The initial full Python run also hit a live-image timing failure;
  the final native live-image test passes. The Python suite is not reported green.

## Next experiments, ranked by the captured costs

1. **Transcript snapshot/layout work:** 1,886 ms inclusive main-thread samples
   in a 30 s stream. Ask the scrolling branch to compare snapshot frequency and
   self-sizing work while retaining the idle repaint and reading anchors. Entry
   building and identity planning total only 10 and 13 ms in that trace.
   The edit boundary is `TranscriptListViewController.applySnapshot` / `apply`.
   Keep the final idle reload and controller-owned disclosure state; reconfigure
   alone can pass accessibility checks while the cell paints stale content.
   Re-prove tables, live images, keyboard history and browsing anchors with pixels.
2. **Voice rendering visibility:** compare active, silent, Settings-covered and
   background states on a phone with an optimized build. The rebased silent and
   covered calls use about 2.8 CPU-seconds per 3-second window. Test a lower visual
   cadence or a visibility gate in `DotScopeView` / `DotScopeRenderer`; the current
   pause gate covers scene inactivity and Reduce Motion, not Settings occlusion.
   Profile the optimized `DotScopeSimulation.raster` before changing its loops.
   Keep audio, the fixed simulation timestep and Call & Answer cue synchronization
   correct, including resume after a visibility pause. These files remain untouched.
3. **Remaining Markdown work:** 481 ms inclusive in the stream trace. File-card
   projection accounts for 127 ms; pull-request detection accounts for 76 ms.
   Test cheap negative checks before those scans, with path/link boundary tests,
   only after an isolated benchmark proves a gain. No additional cache is justified.
   For the refresh/flicker branch, measure `SessionFeature.mergeTranscript` and
   `.refreshResponse` with actual refresh traffic before changing batching. The
   steady text-stream trace alone does not establish a merge bottleneck. Preserve
   SSE-only rows until durable settlement and never replay their accumulated text
   into a refreshed REST snapshot.
4. **Large-session and memory follow-up:** compare the 182 ms uncached heavy-session
   first-frame baseline under real network latency and run a minutes-long phone
   streaming soak. The initial heavy-cycle clock includes XCTest work and is unsuitable for latency claims.
   Inspect the retained Allocations trace for ownership before calling RSS growth
   a leak. Home's 2,000-session kernel is a stress case, not production drawer latency.

## Reproduce the measurements

Run fixtures in separate terminals, then build once before native measurements.
Use caller-owned simulator IDs and run kernels, builds and profiling sequentially.
Other work on this shared host can still affect timings.

```sh
python3 scripts/gauntlet-fixture.py --port 4400 serve
python3 scripts/session-lab.py --port 4401 serve

xcodebuild build-for-testing -project OpenCode.xcodeproj -scheme OpenCodeApprovals \
  -configuration Debug -destination 'platform=iOS Simulator,id=<owned-udid>' \
  -derivedDataPath .lab-build-ui CODE_SIGNING_ALLOWED=NO
python3 scripts/bench-native-pass.py --device <owned-udid> --label native-baseline
python3 scripts/bench-native-pass.py --device <owned-udid> --label voice-baseline \
  --only PerformanceVoiceLabTests
python3 scripts/profile-native-pass.py --device <owned-udid> --label stream-profile
python3 scripts/bench-transcript-cpu.py --device <owned-udid> --label cpu-baseline
```

Evidence is local and gitignored. Native results are under
`.lab-output/native-pass/`, optimized kernels under `.lab-output/transcript-cpu/`.
Retain `.xcresult`, raw `METRIC` lines and trace bundles when comparing another
branch; use unique labels so a new run cannot replace the baseline.
