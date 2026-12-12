# Session-list CPU review (2026-10-05)

Target: `HomeFeature.State.sessionsByPriority()` latency, used by transcript
prefetch and persistence. Its comparison currently calls `busySessionIDs`, which
traverses active-session ancestry and allocates a set on every comparison.
Hypothesis: snapshot that derived set once per sort to remove repeated work
without adding stored state or invalidation rules.

`HomeFeatureTests.homeCPUPerformance` is opt-in (`HOME_CPU_BENCH=1`). Run with
Release/testability on iPhone 17 Pro Max. One warmup and seven measured samples
report median and MAD for priority sorting, indicators, and drawer grouping.
Inputs are deterministic 50/500/2,000-session histories with 16 active nested
subagents and one attention session. Results are consumed through checksums;
these are simulator CPU timings, not device frame times.

Baseline (`home-baseline-selected.log`): priority sort is 5.234 ± 0.046 ms
at 50 sessions, 146.167 ± 0.395 ms at 500, and 592.124 ± 1.290 ms at 2,000.
The first attempt omitted the Swift Testing method's `()` in the test selector
and ran zero tests; only the corrected selector's run is a baseline.

Reproduce:

```sh
TEST_RUNNER_HOME_CPU_BENCH=1 xcodebuild test \
  -project OpenCode.xcodeproj -scheme OpenCode -configuration Release \
  -destination 'platform=iOS Simulator,id=<UDID>' -derivedDataPath .lab-build \
  -parallel-testing-enabled NO \
  '-only-testing:OpenCodeTests/HomeFeatureTests/homeCPUPerformance()' \
  CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES
```

## Result

**Keep:** compute `let busy = busySessionIDs` once per invocation, keeping the
same comparison and no stored cache. Same-binary paired confirmation
(`home-sort-paired.log`), median ms ± MAD:

| Sessions | Repeated ancestry | Once per sort | Reduction |
| --- | ---: | ---: | ---: |
| 50 | 5.357 ± 0.019 | 0.151 ± 0.001 | 97% |
| 500 | 146.399 ± 0.243 | 3.695 ± 0.020 | 97% |
| 2,000 | 591.547 ± 1.172 | 14.695 ± 0.123 | 98% |

The benchmark asserts exact output equivalence against the old comparator.
The ordering regression covers nested activity and attention being removed
between invocations. Independent review found no blockers.

These timings include TCA observation and the test runtime; they do not establish
on-device drawer latency. Indicator aggregation and drawer grouping also show
cost at large histories, but both read shared persistence/test-tracking state.
Profile those in the running app before interpreting their test times as a
production bottleneck. Shell output already appends in place and transcript
persistence already coalesces writes; no speculative changes to either path.

## Integration verification

After rebasing onto `13f7656` (including its Markdown task-list changes):

- Full Debug unit suite: **471 passed, 6 opt-in skips**.
- Focused Release suite: **111 passed**, including parser, live projection,
  whole-reply Copy, and the new priority ordering regression.
- Native lab: **4 passed**: drawer selection, light/dark Markdown, streaming
  tables, and wide streaming tables. Reviewed uncropped final captures.
- Independent review approved the performance changes; `git diff --check`
  passed. All evidence is under `.lab-output/transcript-cpu/`, with result
  labels `debug-integrated-unit`, `release-integrated-focused`, `push-native`.

A full Release suite attempt (`release-integrated-unit`) failed six shared-state
tests with eight assertions: AppFeature's malformed-link test, Catch Up's child
return, file upload absorption, Home's server-events and connection-retry tests,
and Voice's failed-call persistence. Debug passes all of them; the malformed-link
test also passes by itself in the focused Release run. The likely isolation
cause is the pinned IssueReporting `_currentTest()` implementation: its fallback
to `Test.current` is DEBUG-only when the dynamic test-support symbol is absent,
while Dependencies keys its test caches by that context. This full Release run
is **not** counted as passing; test-support configuration needs separate work.
