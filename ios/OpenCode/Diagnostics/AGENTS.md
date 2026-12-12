# `OpenCode/Diagnostics`: Diagnostics Recorder, Perf Signposts, Traces & Scrawl

Specs: [docs/performance.md](../../docs/performance.md), [docs/motion-tooling.md](../../docs/motion-tooling.md).

## What lives here

- **On-device diagnostics:** `Diagnostics.swift`, `DiagnosticsTimeline.swift` (the recorder's chunked event store), `DiagnosticsClient.swift`, `DiagnosticsJournal.swift` (`InternalBuild`), `DiagnosticsView.swift` (Settings › Developer), `DiagnosticsTroubleshootingView.swift` (the only page that reads the timeline), `DiagnosticsNetwork.swift`, `MetricKitClient.swift`.
- **Performance signposts & frame sampling:** `PerfTimeline.swift` (Cold Start, First Timeline, Session Switch intervals in `opencode.perf`), `PerfFrameSampler.swift` (`PerfFrameClock` display-link deadline tracking), `LabMarks.swift` (`OPENCODE_LAB_MARKS_URL` wall-clock marks).
- **Touch Probe:** `TouchProbe.swift` (Settings › Developer; session-screen touches, hit chains and gesture states into the diagnostics timeline, docs/motion-tooling.md).
- **Tap audit (DEBUG):** `LabTapAudit.swift`: `LabTapAuditReducer` records and drops the actions `TapTargetAuditTests` names under `-lab-tap-audit`, and `LabHitSweep` hit-tests every button for invisible blockers (docs/architecture.md §7). Inert without `-lab-tap-audit` and `OPENCODE_LAB_SERVER_URL`; none of it is in Release.
- **Lab & Scrawl instrumentation:** `GlassMorphTrace.swift` (`-lab-glass-trace`), `ScreenTags.swift` (`.screenName`, `.screenContext`, `.scrawlAppContext`).
- **Developer Mode traces (`Traces/`):** `DeveloperMode.swift`, `HomeFeature+Traces.swift`, `MotionWatch.swift`, `ProblemReport.swift`, `TraceTriggers.swift`, `TraceUploads.swift`.
- **Does not belong here:** `AppLog` logger definitions (`Core/AppLog.swift`) or transcript cell layout (`Transcript/`).

## Canonical primitives (reuse, don't duplicate)

- **Timing marks & lab trace windows:** Emit gauntlet and lab timing marks through `LabMarks` and `PerfTimeline` (`AppLog.perf`), never ad-hoc `print` or `Logger` instances. Share `#if DEBUG` pass-through accessibility trace window setup through `LabMarks` instead of duplicating `UIWindow` boilerplate across `DrawerKeyboardHold`, `TranscriptListView`, and `MediaTransitionTrace`.
- **Internal build detection:** Use `InternalBuild.isEnabled` (`DiagnosticsJournal.swift`) to check whether the app is running as a Debug or TestFlight sandbox build versus an App Store release.

## Invariants & traps

- **Strict privacy in traces, Scrawl & diagnostics:** Never include message text, session titles (unless `includesTranscripts` is explicitly opted in for a local export), server addresses, usernames, passwords, tokens, or pairing codes in `DiagnosticsEvent`, `ProblemReport`, `MotionWatchEvent`, or `ScreenTags`. Screens use fixed names and sessions go by ID.
- **Nothing per delta in the recorder:** TestFlight records by default. A mark made at streaming rate (each delta batch, each in-place tail update) goes through `LabMarks.streamingMark`, which only the lab and perf-signpost runs see; `LabMarks.mark` is for coarse moments. The timeline never shifts its events (`DiagnosticsTimeline`): keep eviction constant-time.
- **Periodic work in the recorder:** `DiagnosticsRecorder.prune` sweeps `requestStarts` every 64 events or 5 s (never per event: the sweep allocates), and `DiagnosticsJournal` writes in batches (at most 250 ms apart, at once on backgrounding, and before anything reads the segments). A view body, a launch turn and a reducer never wait on the journal: `open` sets the previous run aside on the journal's queue. Keep the recorded set and its privacy identical when touching either.
- **Debug crash-report gate:** A debugger stop or `XCUIApplication.terminate()` looks like an unclean exit; `TraceUploadsFeature.reportsCrashes` is gated behind `-lab-crash-report` in `DEBUG` builds so UI tests don't trigger spurious crash uploads.

## Verification

- Unit: `DiagnosticsRecorderTests`, `TouchProbeTests`, `TraceTests`, `MotionWatchTests`, `PerfFrameWindowTests`, `PerfFreshTrackerTests`.
- UI: `GauntletTests/testDiagnosticsShowsFreshnessAndRequestTransferMetadata`, `PerformanceBaselineTests`, `PerformanceSmoothnessTests`.
