# Motion Tooling

Sent-photo proof (`SentImageFlightLabTests/testSentPhotosLand`) also records the
composer at each frame under `-lab-expand-trace`: `composer-send-trace` contains
`[ms, top, height, bottom, placeholderX, caretX, placeholderAlpha]` through 1.6 s
after Send. Geometry is read from presentation layers, without recording text.

Four complementary tools catch non-perfect animations where rows or chrome jump, snap, flash, or pop in/out instead of transitioning smoothly.

## 1. Live In-App Motion Watch (`OpenCode/Diagnostics/Traces/MotionWatch.swift`)

- **Where:** `Settings → Diagnostics → Developer Mode → Motion Watch` (off by default; available in `DEBUG` and TestFlight builds when Developer Mode is enabled, or via `-lab-motion-watch` in Debug).
- **Perf builds:** the PERF build honours `-lab-motion-watch` and `OPENCODE_MOTION_WATCH=1` too, and posts each finding as a `motion_finding` lab mark for `scripts/perf-run.sh --smooth` (docs/performance.md, "Smoothness").
- **Zero cost when off:** `TranscriptMotionTrace.isActive` and `MotionWatch.shared.isActive` are backed by relaxed `Atomic<Bool>` flags. When off, no `CADisplayLink` is created, no closures or dictionaries are allocated at transcript/drawer hooks, and per-frame cost is zero.
- **On-demand sampling while moving:** When enabled, `TranscriptMotionTrace` wakes before `applySnapshot`, `toggleDisclosure`, `scrollViewDidScroll`, `startMotionLink`, and `SessionDrawerContainer` drag/spring movement, samples visible cells' presentation layers (`y`, `height` including disclosure/growth masks, `alpha`, `animated`, `cardX`, `offset`, `contentHeight`, and running motion kinds), and automatically pauses `CADisplayLink` once the transcript and drawer have been still for `1.2 s`.
- **Detector & 2 s frame window:** `MotionWatch` feeds each frame into `MotionAuditDetector.Scanner` (`OpenCode/Transcript/MotionAudit.swift`). On any error finding (`pop-in`, `pop-out`, `snap`, `offset-jump`, `height-snap`, `duplicate`, `order`, `overlap`), it records:
  - A `DiagnosticsEvent` mark (`motion_jump_<kind>`) in `DiagnosticsRecorder.shared` (surfaced in `ProblemReportBuilder.highlights`) and a structured log line in `AppLog.app`.
  - A `MotionWatchEvent` containing the timestamp, `sessionID`, finding kind, `rowKinds`, stable row IDs (never message text, URLs, or credentials), and the **2 s window (`[-1.0 s, +1.0 s]`)** of `MotionFrame`s around the jump.
- **Riding the composer:** each frame also records the composer's drawn top (`composerTop`, wire key `ct`, from the presentation layer of `ComposerTopEdge`'s container). A row that moves with it in the same frame, within 1 pt, is riding the bottom chrome (a new line, attachments easing in; docs/transcript.md, "Bottom chrome moves as one") and isn't a `snap` or `offset-jump`, as long as the composer itself moved smoothly. Its own track is judged per display frame (`dn`, so a stall's merged step counts as the frames it covers) by the moving rows' limits: more than 24 pt a frame, or a step changing by more than 10 pt from the last, and the rows riding it are an `offset-jump`. From rest only the 24 pt limit applies. A drawn step of more than 10 pt that the composer then stops dead after is a snap however many frames it merged (only a spring glides on); the trace skips ticks that draw nothing new, so a gap in tick index or wall time counts as resting, and the rows that rode that step are reported as an `offset-jump` in the next recorded frame. A row moving while the composer stays put, or moving farther than it, is still flagged (`MotionAuditDetectorTests/rowsRidingTheComposersDrawnTopAreNotAnOffsetJump`; `MotionAuditTests/testTypingAddsAndRemovesLines` adds and removes lines).
- **Riding the keyboard:** under `keyboard`, a row may step up to 60 pt a 60 Hz frame. The keyboard's first frame carries the composer farther (64–73 pt), so a row moving with the composer's drawn top in that frame, within 1 pt and up to 90 pt, isn't a jump; it's still a pop if the row then stops dead instead of gliding on, wherever in the glide that step falls (`MotionAuditDetectorTests/rowsRidingTheKeyboardsFirstFrameAreNotAJump`).
- **Surfacing & uploads:**
  - `DiagnosticsView` displays a **Motion Watch** count in Summary and a dedicated **Motion Watch** section listing each jump and its 2 s frame count.
  - `TraceUploadsFeature` / `ProblemReportBuilder` attaches `motion-jumps.json` (bounded, preserving the jump frame on trim) and `motion-jumps.txt` to Developer Mode trace uploads (`/c/<owner>/t/<id>`).

## 2. Video Jump Analyzer (`scripts/find-jumps.py`)

### Photo flights

`PhotoFlights` feeds its drawn rectangles to `PhotoFlightAudit` when Motion Watch
or `-lab-glass-trace` is enabled. The audit checks departure, continuity, reversals
and the final thumbnail frame. The opt-in lab recording driver prints each traced
landing and the attachment's final on-screen frame for comparison; it does not
assert visual behavior. A capped simulation step and
elapsed display frames are recorded separately, so a keyboard hitch is reported as
a hitch rather than inventing an acceleration when rendering resumes. Trace IDs
identify attachments, not photo-library assets.

Analyzes any 60 fps screen recording (such as iPhone `ScreenRecording_*.mp4` at `1320×2868` or `lab-compare` videos at `590×1282`) directly from pixels:

```sh
python3 scripts/find-jumps.py <recording.mp4> \
  --sheet ~/code/home/artifacts/2026-10-13-jumps-sheet.jpg \
  --json ~/code/home/artifacts/2026-10-13-jumps.json \
  --top 20
```

- **Scroll compensation:** Estimates per-frame vertical scroll shift (`dy`) and horizontal drawer shift (`dx`) on the transcript region (`11%..80%` height) via windowed 2D FFT phase correlation on spatial gradients with parabolic sub-pixel refinement, warping frame `t-1` before taking residuals.
- **Discontinuity classification (5-frame window `t-2..t+2`):**
  - `pop-in` / `pop-out`: contiguous region that is static before or after, changes abruptly in 1–2 frames (`temporal_spike` high vs neighbor frames), and persists across `t+2`.
  - `flash`: region that changes sharply at frame `t` and reverts within 1–2 frames (`persist < 0.45 * mean_diff`).
  - `position-step`: 1-frame global scroll displacement impulse or local vertical jump with paired positive/negative difference bands.
- **False-positive suppression:** Filters steady scrolling, continuous keyboard/sheet translation, 12-frame `TranscriptTextReveal` opacity fades, status bar / home indicator chrome, and single-block shimmers.
- **Contact sheet:** Writes a downscaled contact sheet (`<= 1280 px` on the long edge) showing `(before, after, 3× diff)` triplets with highlighted bounding boxes.
- **Unit tests:** `python3 -m unittest discover -s scripts -p 'test_find_jumps.py' -v`.

## 3. Automated Lab Motion Sweep (`scripts/motion-audit.sh`)

Runs `OpenCodeUITests/MotionAuditTests` across 23 scenarios in both `light` and `dark` appearances with all lab traces active (`-lab-motion-trace`, `-lab-scroll-trace`, `-lab-glass-trace`, `-lab-count-trace`, `-lab-promotion-trace`, `-lab-working-trace`, `-lab-link-previews`, `-lab-motion-watch`):

```sh
# Full sweep on the fleet in report-only mode (writes .lab-output/motion-audit/):
MAC_REMOTE_FORCE=1 ~/bin/mac-sim-lease -- scripts/motion-audit.sh --report-only

# Targeted scenarios:
MAC_REMOTE_FORCE=1 ~/bin/mac-sim-lease -- scripts/motion-audit.sh --report-only \
  --only testWorkloadReplay,testModelSwitchRowAndLevelPicker,testCatchUpSwipeAndReturn

# From the Studio, sharded across four simulators on another worker:
~/bin/hivemind run --worker mini --transparent -- scripts/motion-audit.sh
```

The return matrix is one test per combination (`testReturnTo<Shape>[WithDivider]_<bottom|up>_<foreground|drawer>`), and each test is passed as its own `-only-testing`, so a mac-remote worker shards the suite across simulators.

Each scenario writes `<scenario>-<appearance>.txt`, `<scenario>-<appearance>.json`, and `summary.jsonl` in `.lab-output/motion-audit/` (and attaches the report to the `.xcresult`), combining presentation-layer `MotionFinding`s with `-lab-scroll-trace` (`follow`, `back`, `drift`, `tail`, `disclosures`, `anchor`, `overshoot`, `step`, `share`, `arrivals`), `-lab-glass-trace` (`coverage`, `ink`), `-lab-promotion-trace`, and `-lab-working-trace`.

## 4. Slow-Motion & Key-Moment Recording Pipeline (`scripts/record-moment.sh`)

Produces full-resolution (`1320×2868`), 60 fps constant-frame-rate (CFR) review clips trimmed to the exact moment of interest (`[moment - pre, moment + post]`), with true render-time slow motion (`1×`, `0.25×`, `0.1×`) instead of post-hoc frame stretching.

### Why naïve simulator videos look janky

1. **VFR drops and broken DTS in `simctl io recordVideo`:** Simulator's encoder only emits packets when the IOSurface framebuffer dirties, producing variable frame rates (`avg_frame_rate` ~20–24 fps across a test run), negative/mismatched `pkt_dts_time` on ~99% of packets, and 3–13 ms mid-tick phase shifts when out-of-phase `CATransaction` commits land between vsync boundaries.
2. **Stretched slow-motion judder:** Post-hoc `setpts=4*PTS,fps=60` (`lab-compare.sh --slow 4`) duplicates each 60 Hz frame 4 times (`75%` frozen frames = effective `15 fps` judder), and a `200 ms` `TranscriptTextReveal` fade only has 12 unique frames at 60 Hz (`~10` after VFR boundary drops).
3. **Startup and trailing dead air:** Raw UI-test recordings spend 10–15 s launching and navigating before the action, and 65–72% of frames in untrimmed clips are static waiting.
4. **Downscaling blur:** Scaling `1320×2868` down to `590×1282` (`2.24×` linear, `5×` fewer pixels) with 4:2:0 chroma subsampling softens `28 pt` `growthMask` gradients and `200 ms` per-word opacity fades.

### How `scripts/record-moment.sh` fixes it

- **True render-time slow motion (`AnimationTimeScale` + lab-scaled SSE clock):**
  - Setup and session navigation run at `1×`. Right before the first `markMoment()` / `markSyncPoint()`, `FixtureUITestCase.setLabTimeScale(_:)` posts `ai.opencode.lab-sync.speed` (handled by both `AnimationTimeScale.installLabHooksIfRequested()` and `scripts/lab-sync-marker.m` for older builds) and `POST /lab/time-scale` `{"scale": s}` to `scripts/session-lab.py`.
  - Core Animation (`window.layer.speed`), SwiftUI transactions (`ArrivalFade`, `WorkingLineRow`), `MotionDisplayLink`, `RowGrowth`, `BottomSpring`, `EventBatcher` (75 ms virtual flush window), and `session-lab.py` token streams all scale from the same virtual clock. Recording at `0.25×` at 60 fps captures **240 fps-equivalent** unique frames (`48` frames per `200 ms` fade); `0.1×` captures **600 fps-equivalent** (`120` frames per `200 ms` fade) with zero frame duplication.
- **60 Hz vsync heartbeat + circular-mean phase locking:**
  - `scripts/lab-sync-marker.m` runs a `60 Hz` `CADisplayLink` that toggles a 2×2 grayscale pixel inside the status-bar `delogo` cover region so `backboardd` and `simctl recordVideo` emit a frame on every 60 Hz vsync tick.
  - `compute_vsync_phase_offset` (`scripts/record_moment_lib.py`) computes the circular mean of active vsync frame timestamps relative to the sync marker and shifts `setpts` so every input frame sits at the center (`0.5 / 60 s`) of its CFR output bucket, eliminating boundary drops.
- **Key-moment trimming & automatic idle removal (`markMoment`):**
  - Call `try await markMoment("name", at: .now | .nextTouch, pre: 0.15, post: 1.2)` in `OpenCodeUITests/LabCompare.swift` (or pass `--moments arrival,line-wrap,settle` for `stream-text`).
  - `record_moment_lib.py` aligns on the status-bar magenta flash (`delogo`-cleaned in the output), keeps `--pre` (`0.15 s` = 9 viewer frames) before the action, and automatically trims trailing stillness after the animation settles (`trim_idle_bounds`).
- **Full-resolution, close-up crop, HUD, loop, and verified contact strip:**
  - Outputs native `1320×2868` H.264 High profile (`-q:v 82`, `-r 60 -fps_mode cfr`, `+faststart`), plus optional 1:1 Retina close-up crops (`--crop transcript-tail` or `--also-crop transcript-tail` at `1320×1490`), a CoreText/CoreGraphics HUD pill (`scripts/render-hud.swift`, toggleable via `--hud` / `--no-hud`), a loop-friendly `-loop.mp4` (`0.35 s` hold on the settled frame), a verified non-blank 6×2 `-strip.png`, and `<name>-metrics.json`.

### Usage

```sh
# Record assistant text streaming arrival at 1×, 0.25× (4× slow), and 0.1× (10× slow),
# emitting both full-screen (1320×2868) and 1:1 Retina close-up (1320×1490) clips:
scripts/record-moment.sh stream-text --speeds 1,0.25,0.1 --also-crop transcript-tail

# Record bursty or slow token cadence, or slice specific sub-moments:
scripts/record-moment.sh stream-text --cadence bursty --speeds 0.25 --crop transcript-tail
scripts/record-moment.sh stream-text --speeds 0.25 --moments arrival,paragraph-break,settle --crop transcript-tail

# Record a synced before/after side-by-side comparison at 1× and 0.25×:
scripts/record-moment.sh stream-text --speeds 1,0.25 --compare anomaly/main --crop transcript-tail

# Record any LabCompareTests method by name or Class/method:
scripts/record-moment.sh dictation-fold --speeds 1,0.25
```

- **Unit tests:** `python3 -m unittest scripts/test_record_moment.py scripts/test_session_lab.py`.
## 5. One-Step Visual & Motion Proof (`scripts/proof`)

`scripts/proof` wraps `scripts/lab-compare.sh`, `AnimationTimeScale` render-time slow motion, lockstep idle auto-trimming, 6×2 frame strips, quality verification, default pixel jump analysis (`--no-jumps` to skip; `--fail-on-jumps` to fail on net-new high-severity jumps), and Problems board uploads into a single command:

```sh
scripts/proof <scenario or lab link> --feature OC-x [--review R-y] [--before <ref>] [--slow 0.25] [--trim auto] [--fail-on-jumps]
```

- **Unit tests:** `python3 -m unittest scripts/test_proof.py -v`.

## 6. Motion X-Ray (`OpenCode/Tuning/MotionXRay.swift`, `scripts/xray.ts`)

App-side `CADisplayLink` presentation-layer recorder, automated motion-anomaly detector, CLI before/after diff engine, and 3D isometric web viewer.

### Debug-only boundary & low capture overhead

- **Debug-only (`#if DEBUG`):** All of `OpenCode/Tuning/MotionXRay.swift` and the `.xrayCapture` playground hooks in `TuningStore.swift`, `TuningRemote.swift`, and `TuningFeature.swift` are compiled under `#if DEBUG`. Release builds contain zero `MotionXRay` symbols.
- **Per-frame cost (~0.8–2 ms/frame):** `MotionXRay` caches invariant layer metadata (`id`, `viewClass`, `layerClass`, `swiftUIName`, `accessibilityID`) per `ObjectIdentifier(CALayer)`, skips `UIHostingView.accessibilityLabel` subtree walks, reads Gaussian blur KVC only when `layer.filters` is non-empty, and keeps `FrameRecord` structs in memory during the `CADisplayLink` loop—encoding JSONL once in `stop()`.

### What it captures per display tick

On each `CADisplayLink` tick during a capture, `MotionXRay` snapshots:
- Every active `UIWindow` in screen order, walking `layer.presentation() ?? layer` for window-space `frame`, `bounds`, `anchorPoint`, `zPosition`, local and effective `opacity`, 2D/3D `transform` (`scaleX`, `scaleY`, `tx`, `ty`, `m34`), `cornerRadius`, `clipsToBounds`, `maskFrame`, Gaussian `blurRadius`, glass material class (`_UILiquidLensView`, `UIVisualEffectView`, `CABackdropLayer`), active `CAAnimation` / `CASpringAnimation` keys (`stiffness`, `damping`, `mass`, `initialVelocity`), ancestor lineage, `sourceLocation` (`file:line`), solver attribution, and tunable keys.
- Explicit synthetic morph surfaces (`S:bottom-composer`, `S:plus-menu-surface`, `S:photo-sheet-glass`, `S:photo-sheet-outgoing`, `S:photo-sheet-content`, `S:model-sheet-glass`, `S:model-sheet-outgoing`, `S:model-sheet-content`, `S:photo-flight-*`) directly from `ComposerMorph.debugSnapshots`, `ComposerHandsGlassOver.debugSnapshot`, and `PhotoFlights.debugSnapshot`.
- A 120 ms magenta top-left sync flash (`22×22 pt` at `(4, 4)`) on frame 0 so `scripts/xray.ts` locks `xcrun simctl io recordVideo` to frame 0 of the `CADisplayLink` trace.

### Automatic problem detectors (machine-readable `problems.json` & `problems.md`)

`MotionXRay.analyzeFindings(frames:)` and `bun scripts/xray.ts report` automatically flag six classes of motion bugs with frame ranges, layer IDs, metrics, and source `file:line`:
1. **`duplicateMorphSurface`:** Two surfaces representing the same control or morph handoff (e.g. `S:plus-menu-surface` + `S:photo-sheet-outgoing`, or `S:photo-sheet-outgoing` stand-in composer + `S:bottom-composer`) visible simultaneously (`effectiveOpacity > 0.15`).
2. **`opacityHandoff`:** Opacity hand-off between separate layers where combined alpha dips below `0.75` (gap/blink) or spikes above `1.35` (double-alpha stack), single-frame opacity steps (`|Δα| >= 0.45`), or one synthetic surface blinking through the backdrop (shown at `≥ 0.9`, dipping below `0.75`, shown again), such as the Call Tray's call button (`S:call-tray-button`) dissolving between its call and End colours.
3. **`glassOpacityFlip`:** `ComposerMorph` `continuousGlass` mode flipping mid-lifecycle (`true → false`) or glass surface opacity snapping while morph progress is in flight.
4. **`geometryJump`:** Single-frame position or size jumps (`>= 12 pt`, `error` at `>= 28 pt`) while a layer remains visible, where the step spikes `> 2.2×` above both neighboring frames' forward directional velocities (so smooth `1×` springs are not false-flagged while single-frame spikes and out-and-back flashes are caught).
5. **`prematureRetirement`:** A morph surface retiring (`phase → closed` while `progress > 0.001`) or a visible layer (`effectiveOpacity >= 0.12`) unmounting while its velocity is still `>= 2 pt/frame`.
6. **`overdrawHotspot`:** `>= 3` simultaneous overlapping glass/blur/morph surfaces (`area >= 8,000 pt²`, `effectiveOpacity >= 0.12`) stacked over the same screen region.

### CLI usage (`scripts/xray.ts`)

```sh
# 1. Capture an action in the simulator (supports: plusPhotos, picker, level, drawer, dictation, send, autocomplete):
bun scripts/xray.ts capture plusPhotos --scale 0.25
bun scripts/xray.ts capture picker --scale 0.25
bun scripts/xray.ts capture drawer --scale 0.25

# Pass --no-video for fast agent-only JSONL + problems report capture (~2–4s):
bun scripts/xray.ts capture picker --scale 0.5 --no-video --json

# 2. Print or export the machine-readable problems report (Markdown or JSON):
bun scripts/xray.ts report latest
bun scripts/xray.ts report <capture-id> --json

# 3. Compare two captures (before vs after a fix or across branches):
bun scripts/xray.ts diff <before-capture-id> <after-capture-id>
bun scripts/xray.ts diff <before-capture-id> latest --json

# 4. List saved captures:
bun scripts/xray.ts list

# Lab runs: OPENCODE_LAB_XRAY=composer-focus records an X-ray alongside the trace;
# lab-compare copies each side's capture to <name>.work/<side>.xray.jsonl:
bun scripts/xray.ts import <run>/<name>.work/before.xray.jsonl --id focus-before
bun scripts/xray.ts import <run>/<name>.work/after.xray.jsonl --id focus-after
bun scripts/xray.ts diff focus-before focus-after

# 5. Serve the interactive 3D Isometric Web Viewer on port 4895:
bun scripts/xray.ts serve --port 4895
```

### Interactive 3D viewer (`http://127.0.0.1:4895/` · `https://studio.taila8e7c7.ts.net:4895/`)

- **3D Isometric Stack / Side Z-Profile / Flat 2D:** Orbit (`drag`), pan (`Shift+drag`), zoom (`scroll`), adjust Z-explosion (`Explode Z`), and inspect N-frame motion trails (`Trails`).
- **Solo Layer (`S`):** Isolate the selected layer in the 3D stack to inspect its trajectory and bounds without surrounding chrome.
- **Per-Layer Property Curves:** Switch between **Selected Layer** (`y`, `height`, `width`, `opacity`, `scaleX`, `blur`, `cornerRadius`) and **Compare Composer vs Sheet Handoff** curves.
- **Click-to-Source Inspector:** Click any layer in 3D or the Moving list to see its `viewClass`, `layerClass`, SwiftUI host name, exact source `file:line`, `Tunable` spring keys, and ancestor lineage.
- **Before/After Diff Mode:** Select a **Before** capture in the top bar (or pass `?compare=<before-id>`) to overlay dashed orange before-quads in 3D, dashed before-curves on the timeline, and resolved vs regressed issues in the **Diff** tab.
- **Shareable Frame URLs (`🔗 Share Frame`):** Syncs `?capture=<id>&compare=<before>&frame=<n>&layer=<id>&solo=1&curves=<mode>` in the URL bar so agents and Kit can link directly to an exact frame and layer.
- **Unit tests:** `OpenCodeTests/MotionXRayTests` (`OpenCodeTests/MotionXRayTests.swift`).

## 7. Touch Probe (`OpenCode/Diagnostics/TouchProbe.swift`)

For touches the session screen drops or gestures that fight the transcript's
scroll on a phone, where the simulator can't reproduce them.

- **Where:** `Settings › Developer › Touch Probe`, shown in `DEBUG` and
  TestFlight builds while Record Diagnostics is on. Off by default (`@Shared(.touchProbe)`);
  it stays on across launches until turned off. App Store builds never install it.
- **Internal-build blocker watch:** one pass-through `UIGestureRecognizer` per window
  (never cancels, delays, or recognizes) stays installed in Debug and TestFlight even
  with Touch Probe and Record Diagnostics off. A weak transcript registry checks a
  touch against the top visible page's viewport, excluding header/composer insets,
  background/covered pages, modals, drawer transitions and Catch Up. A hit outside
  that transcript (or a disabled list/ancestor/pan), except a visible UIKit/accessibility control, emits
  `transcript_touch_blocked` through `AppLog.app`. Separate app windows (Plus menu,
  floating call) are included through same-scene coordinate conversion. Once the
  list's pan or another recognizer takes a drag it can't end dead, so the window's
  recognizer fails and leaves the touch for the rest of the scroll (unless Touch
  Probe is recording it).
- **Blocker records:** hit and transcript ancestor chains, type, window-coordinate
  frame, model/presentation alpha, hidden/interaction flags, scroll and pan enabled
  flags. At most 32 ancestors per chain, numbered 800-character log chunks; a burst
   of three reports, then one per five seconds. The bucket gates accessibility
   inspection; exempt controls spend no token. Traversal stops at 48 objects or
   eight levels, including child enumeration. No text or accessibility labels.
  This identifies suspected interceptors, not proof that an overlay is unwanted.
  Detailed per-touch gesture tracking below still requires Touch Probe and recording.
- **Safety net (every build):** `TouchRecovery` watches, one per owner (transcript,
  drawer, Catch Up, call orb, sheets, zoom, browser, keyboard composer, Plus menu),
  release a blocker held for over one second of animation time and log
  `transcript_touch_recovered owner=… reason=…`. Sampled every 250 ms, only in the
  5 s windows touches and transitions arm (0 Hz at rest, never in the background); inert in unit tests, which
  drive `sample(now:)`. See
  [transcript-touch-audit.md](transcript-touch-audit.md#november-5-safety-net-touchrecovery).
- **Each touch records one `touch_probe` event** in the diagnostics timeline when the
  finger lifts: start and end points, duration, how far the transcript's content offset
  moved (`transcriptMoved`), whether the message field was focused and its frame, the
  keyboard frame, the hit-test view chain (class names and window frames), and every
  gesture recognizer on those views and on the window with the states it went through
  (`possible>began>changed>ended`, `failed`, `cancelled`). Liquid Glass interactive
  (`_UIFlexInteractionPanGestureRecognizer`) entries carry the frame of the glass they
  track (`@(x,y wxh)`); a window-level glass recognizer still claims touches over its
  frame when the glass is hidden or covered. Recognizers that stayed `possible` are
  grouped under `quiet=`.
- **Bounded and private:** at most 16 chain views, 64 recognizers and 3,000 characters per
  event; 30 touches at once, then one a second (`dropped=` counts what was skipped);
  the recorder's own ring buffer and retention apply. Class names, frames and states
  only, never text, drafts or accessibility labels.
- **Share it:** `Settings › Developer › Troubleshooting › Share › Text` (or JSON)
  exports the timeline plus recent `transcript_touch_*`, `transcript_interaction_*`
  and `transcript_handoff_*` app logs, even with recording off. Export soon after the
  freeze, before force-quitting: app logs are current-process and bounded by the
  existing log reader's retention. Problem reports also include `app-log.txt`.
  For gesture arbitration rather than an intercepted hit, enable Record Diagnostics
  and Touch Probe before reproducing.
- **Unit tests:** `TouchProbeTests`, `TranscriptTouchSafetyTests`, `MarkLoadingTests`.
