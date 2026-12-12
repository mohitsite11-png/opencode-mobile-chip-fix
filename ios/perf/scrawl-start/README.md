# Scrawl startup benchmark

Run the synthetic SDK host through a simulator lease:

```sh
hivemind run --transparent --worker mini --fetch -- bash perf/scrawl-start/run.sh
hivemind run --transparent --worker mini --fetch -- env SCRAWL_BENCH_PREWARM=1 bash perf/scrawl-start/run.sh
hivemind run --transparent --worker mini --fetch -- bash perf/scrawl-start/test.sh
```

The runner launches ten fresh processes, then one process with an unreported first
press and ten warm presses. An eight-second gap waits out discard and overlay exit,
so every press starts without a window. Each capture is discarded. It never sends footage or
plays sound. Microphone permission is pregranted to this isolated fixture bundle.
`startup.json` contains every stage, monotonic milliseconds and thread attribution.

The trigger calls the same `Scrawl.toggle()` entry point as a recognized three-finger
press; it does not synthesize three touches. The optional prewarm run simulates the
potential press's 500 ms hold between `prepareToStart()` and recognition. This is
SDK-host evidence, not full OpenCode interaction or device evidence. Cold means the
first press since process launch, not a reboot or a permission prompt.

`stripLayout` means a nontransparent strip has laid out. `firstDraw` is the following
display-link callback, bounding its first presentation opportunity. It does not prove
render-server pixels or guarantee a 120 Hz phone deadline. `firstCapture` is a frame
drawn and enqueued; `ready` requires both it and the microphone startup outcome.
Missing microphone readiness is a failure, not a silently faster video-only sample.

Startup XCTest coverage lives in `Vendor/ScrawlKit/Tests/ScrawlKitTests/StartupTests.swift`
and runs in this host. Unhosted package runners skip its iOS scene-dependent tests;
`swift test` still runs the platform-independent ScrawlKit suite.
