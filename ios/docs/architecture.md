# OpenCode iOS Architecture Decisions

This document defines the architecture decisions and boundary rules for the OpenCode iOS app (`iOS 26.0+`, Xcode 27, TCA `1.26.2`), grounded in the `anomaly/main` codebase and measured benchmarks in [`perf/`](../perf/).

## Lede: The Short Answers

1. **How do we split state and effects between TCA and plain objects?**
   **TCA reducers own durable state, navigation, and cancellable I/O; plain `@MainActor` or `Sendable` objects own 60–120 Hz frame/audio loops and stream batching.** `SessionFeature` composes child reducers (`VoiceFeature`, `BrowserFeature`, `ShellOutputFeature`, `SessionSheetFeature`, `FolderBrowserFeature`, and the scoped `DictationFeature`, `RequestDockFeature` and `ComposerAttachmentsFeature`) and `HomeFeature` composes `CatchUpFeature` and `WhatsNewFeature`. Continuous 60–120 Hz simulations (scroll springs, orb rotors, dot-scope physics, audio meters) and byte-stream coalescing (`EventBatcher`) stay in plain objects and send coarse semantic events to reducers. Leaf feature tests are exhaustive by default; `RequestDockFeature` is exercised through `SessionFeature` while its effect handlers live there (see §1's testing rule).
2. **Is there a performance compromise between `@Dependency` and `static let shared` singletons?**
   **Only in 60–120 Hz hot paths and per-row loops — never in reducers or async effects.** Every `@Dependency(\.x)` read performs a Swift `@TaskLocal` lookup (`swift_task_getValue`) plus an `ObjectIdentifier` dictionary lookup and existential unbox, whereas a stored reference is a direct pointer load. At reducer cadence (user taps or 75 ms `EventBatcher` flushes), `@Dependency` lookup cost is negligible. In 60–120 Hz display links, Metal draw callbacks, and real-time audio taps, the rule is: **keep one process-wide instance backing `DependencyKey.liveValue`, resolve it once in `init`, and hold a direct reference for the hot loop.**
3. **Should we switch everything to UIKit?**
   **No — keep the explicit UIKit / SwiftUI split.** UIKit owns the six surfaces where 120 Hz scroll physics, gesture-recognizer arbitration, or responder identity require imperative control: the transcript `UICollectionView`, the drawer/card pan container, the Catch Up card stack, composer `UITextView` + `MicPressRecognizer`, full-screen pinch-zoom media, and persistent `WKWebView`/camera views. SwiftUI owns chrome, Liquid Glass morphs (`GlassEffectContainer` / `glassEffectID`), sheets, menus, settings, and hosted cell content. Time Profiler traces (`perf/native-pass.md`, `perf/streaming-pass.md`) show SwiftUI view-body projection takes `0.016 ms` per 75 ms streaming flush (`< 0.2%` of a 120 Hz frame) once projections are memoized (`ProjectionCache`) and `UIHostingConfiguration` cells receive value props plus an action closure instead of `StoreOf<SessionFeature>`.
4. **Where do we use Metal?**
   **Use Metal for continuous per-frame visuals; never for text or layout.** Full-bleed 30–60 fps grids (`DotScopeView`, `ConnectionScopeView`, `CatchUpDriftFieldView`) use `MTKView` via `DotScopeMetalView` and `DotScopeMetalRenderer`, sharing one `MTLDevice`, `MTLCommandQueue`, `MTLLibrary`, and triple-buffered semaphore ring (`DotScopeMetalShared` + `DotScopeFieldBuffers`). Inline procedural shaders (`AgentActivityOrb`, `AgentMessageRevealLight`, `RollingNumber`) use SwiftUI `.colorEffect` / `.layerEffect`. Never apply `.layerEffect` to a view hierarchy that contains a `UIViewRepresentable` or `UIViewControllerRepresentable` (RenderBox flattens the subtree and unmounts UIKit views).
5. **What is our policy on private APIs and progressive blur?**
   **Allowed only when no public API achieves the visual or interaction effect, gated behind `PrivateAPI` (`OpenCode/Drawer/DrawerKeyboardHold.swift`) with a runtime kill switch, `AppLog.app` logging, and a tested public fallback.** On iOS 26/27, public `UIScrollEdgeEffect` (`.soft`) + `UIScrollEdgeElementContainerInteraction` handles the default session header blur on iOS 27. However, no public API can blur live UIKit scroll/text content behind an arbitrary mask or mid-screen band (`DrawerEdgeBlur`, iOS 26 `SessionHeaderAppBlur`) without material tint or ghosting, and no public API can translate the out-of-process `UIRemoteKeyboardWindow` horizontally with the drawer card. Both stay gated behind `PrivateAPI`.
6. **How do we govern logging, networking, persistence, and voice?**
   One rule per subsystem: log only through `AppLog` / `DiagnosticsRecorder`; route every server request through `OpenCodeClient` + `NetworkRetry` with one retry layer; mutate `@Shared` persistence only at reducer boundaries when the value changes; share transport/rotation/reconnect machinery (`VoiceSessionCoordinator`, `LiveTransportChoice`) across Voice engines beneath `VoiceCallEvent`.
7. **How do we keep tap areas from breaking?**
   One owner for hit shapes (`TapTarget.swift`), a lint (`correct-check.py` `tap-target`) and a release-gating audit (`TapTargetAuditTests`). See §7.

```mermaid
flowchart TB
  subgraph TCA["TCA Reducers (Durable State & Cancellable I/O)"]
    App["AppFeature"] --> Home["HomeFeature\n+ CatchUpFeature"]
    Home --> Session["SessionFeature\n+ DictationFeature\n+ RequestDockFeature\n+ ComposerAttachmentsFeature"]
    Session --> Children["VoiceFeature · BrowserFeature\nShellOutputFeature · SessionSheetFeature\nFolderBrowserFeature"]
  end

  subgraph Plain["Plain Objects (60–120 Hz Loops & Stream Batching)"]
    Batcher["EventBatcher (75 ms SSE)"] --> Session
    Motion["TranscriptListViewController\nmotionLink (120 Hz)"]
    Audio["VoiceAudioLevels · DictationLevels\nVoiceCallSounds · AgentActivityLedger"]
    Metal["DotScopeMetalShared · MTKView (30–60 Hz)\nShaderLibrary (.colorEffect / .layerEffect)"]
  end

  subgraph Deps["@Dependency Seam (Resolved Once at Boundary)"]
    Client["OpenCodeClient + NetworkRetry + PromptOutbox"]
    Platform["HapticsClient · DictationClient · VoiceCallClient\nDiagnosticsClient · SharedKeys · Keychain"]
  end

  TCA --> Deps
  Deps -. "init-time reference" .-> Plain
```

---

## 1. State & Effects (TCA vs. Plain Objects)

### Decision

- **TCA `@Reducer` features** own durable domain state, screen/sheet presentation, cross-feature coordination, and cancellable async I/O effects (REST requests, SSE lifecycles, timers, persistence, system intents).
- **Plain `@MainActor` or `Sendable` objects** own high-frequency (30–120 Hz) continuous mechanics (scroll springs, cell height interpolation, gyro/torus physics, audio level meters), wire-level byte parsing and 75 ms `EventBatcher` coalescing, and imperative UIKit responder/gesture coordination.
- **Big features split into child reducers** composed via `Scope` or `.ifLet` (`VoiceFeature`, `BrowserFeature`, `ShellOutputFeature`, `SessionSheetFeature`, `FolderBrowserFeature` under `SessionFeature`, and `CatchUpFeature`, `WhatsNewFeature` under `HomeFeature`). `DictationFeature`, `RequestDockFeature` and `ComposerAttachmentsFeature` are `Scope`d children too; `DictationFeature` and `ComposerAttachmentsFeature` own their effects, while `RequestDockFeature` holds the pending requests' state and returns `.none` for most actions, with its effect handlers still in `SessionFeature` (`SessionFeature+Requests.swift`).

### Why (Evidence & Measured Costs)

- **`.onChange` selector cost:** Every action sent to a parent reducer evaluates its `.onChange` selectors twice (`old` and `new`). Keying `.onChange` on O(1) Copy-on-Write input structs (`InAppNoticeInput`, `AppBadgePublication`, `ShareTargetsPublication`, `DrawerPublicationSources` in `perf/switching-pass.md`) cut 20 `contentBatch` flushes through `HomeFeature` from **`2,363.4 ms` (`118.2 ms/flush`)** in `-Onone` to **`121.9 ms` (`-94.8%`, `19.4×` faster)**.
- **Compile-time type-checker ceilings:** Splitting large reducer bodies into `coreChain` (`SessionFeature`) and `detailChain` (`HomeFeature`) plus extracted child reducers keeps Swift type-checking well under the 500 ms warning threshold.
- **No recursive `reduce(into:action:)` re-entrancy:** Calling `self.reduce(into: &state, action:)` inside a reducer re-enters `body` from the top and runs `.onChange` hooks on partially mutated state before the outer action completes. Shared transitions use `private func` helpers (`sendComposer`, `replyPermission`, `changeQuestionPage`, `submitForm`, `cancelForm`, `dismissRequest`).

### Rules

- **Put state in a TCA `@Reducer` when:**
  - It represents user-visible domain state, navigation/presentation, or an async request/stream lifecycle that needs deterministic cancellation (`CancelID`) or `TestStore` verification.
- **Put state in a plain object when:**
  - It ticks at 30–120 Hz on a `CADisplayLink`, `MTKViewDelegate`, `TimelineView`, or `AVAudioNode` tap (`TranscriptScrollBehavior`, `ActivityGyro`, `DotScopeSimulation`, `VoiceAudioLevels`, `DictationLevels`), or buffers high-frequency wire bytes before emitting semantic batches (`EventBatcher`).
  - Communicate between plain objects and TCA via **coarse semantic boundary events** (`.transcriptBrowsingChanged(Bool)`, `.firstContentFrameRendered`, `.workingRunElapsed(Int)`, `.contentBatch(sessionID:events:)`), never per-frame actions.
- **Never call `reduce(into: &state, action:)` from inside a reducer.** Extract a `private func` helper that mutates `state` and returns `Effect<Action>`.
- **Key every `.onChange` on a small, `Equatable`, Copy-on-Write value struct** that short-circuits by buffer pointer identity when unrelated state changes.
- **No side effects in SwiftUI `View` bodies or button closures:** Route pasteboard writes (`@Dependency(\.pasteboard)`), URL opening (`@Dependency(\.universalLinks)`), file export cleanup (`@Dependency(\.sessionExport)`), ear-proximity detection (`@Dependency(\.raiseToEar)`), shell byte recording (`@Dependency(\.shellOutputMeter)`), and socket warming (`@Dependency(\.liveSocketWarmer)`) through reducer actions and dependencies.
- **Presentation rule:** Use `@Presents var child: ChildFeature.State?` + `.ifLet(\.$child, action: \.child)` whenever the child's state and effects live and die with its presentation (`voice`, `shellOutput`, `folderBrowser`). When a child's effects intentionally outlive dismissal (such as `sessionSheet` completing an in-flight `Fork` or `Export` after dismissal), document that invariant on the property. Keep `subagentStack` guarded before `.forEach` so late disappear actions from an animating-out subagent view never trap.
- **Testing rule:** Use default **exhaustive `TestStore`** (`store.exhaustivity = .on`) for leaf features (`DictationFeature`, `ComposerAttachmentsFeature`, `CatchUpFeature`, `BrowserFeature`, `TraceUploadsFeature`). `RequestDockFeature` is exercised through `SessionFeature` (`RequestAnswerTests`) while its effect handlers live there. Never add test-only booleans to production `State`; configure timers and background checks through `@Dependency` (`SessionTimers`).

---

## 2. Singletons vs. Dependencies

### Decision

- **No raw `Foo.shared` calls for business logic, network state, or persisted user state inside `@Reducer` bodies, `.run` effects, or views.** Reducers, effects, and views access shared services through `@Dependency(\.foo)`.
- **Process-global singletons are valid only as the private or internal backing of `DependencyKey.liveValue`, shared GPU/UIKit coordinators, or bounded view-continuity caches** when they own process-wide hardware resources (`LiveHaptics`, `NetworkPathMonitor`, `MermaidRenderer`, `BrowserWebViews`, `DotScopeMetalShared`), cross-boundary OS intent/ActivityKit queues (`SystemActionInbox`, `VoiceCallCommands`, `DictationCommands`, `LiveActivityCommands`, `LiveActivityRunner`), or bounded thread-safe/view-continuity caches (`OpenCodeReadCache`, `InlineCache`, `LinkPreviewLoader`, `SiteIconLoader`, `AgentActivityGlyphModels`, `ShellGlyphModels`).
- **In 60–120 Hz hot paths** (display links, Metal `MTKViewDelegate.draw(in:)`, `TimelineView` glyph stepping, and real-time `AVAudioNode` taps), **resolve dependencies once at initialization (`init`) and hold a direct stored reference**, or read an `Atomic`-gated process-global probe (`AnimationTimeScale.shared`, `TranscriptMotionTrace.isActive`).

### Why: Lookup Mechanics of `@Dependency`, `static let shared`, and `@Shared`

Point-Free's `swift-dependencies` stores the active `DependencyValues` container in a Swift `@TaskLocal` (`DependencyValues._current`). Every time code evaluates a `@Dependency(\.client)` property getter:

1. The Swift Concurrency runtime calls `swift_task_getValue` to walk the current `AsyncTask`'s task-local storage chain (or falls back to thread-local / default storage when called synchronously on `@MainActor` outside an `AsyncTask`, such as from a `CADisplayLink` or `UICollectionView` layout pass).
2. `swift-dependencies` merges the task-local `DependencyValues` with the `@Dependency` wrapper's captured `initialValues`, hashes `ObjectIdentifier(Key.self)` in its `[ObjectIdentifier: AnySendable]` dictionary, unboxes the existential, and (when hitting a default value) checks `IssueReporting.isTesting`.

| Access Pattern | What Happens on Read | Where to Use |
| --- | --- | --- |
| Direct stored `let` or `static let shared` | Direct pointer load with zero task-local, dictionary, or lock overhead | 60–120 Hz display links, Metal `draw(in:)` callbacks, real-time audio taps, and per-row inner loops (resolved once in `init`) |
| `@Dependency(\.key)` property getter | `@TaskLocal` lookup + `ObjectIdentifier` dictionary lookup + existential unbox | Reducer actions, `.run` effect entry points (captured into a local `let` before loops), and view initialization |
| `@Shared(.fileStorage / .appStorage)` read/write | Lock acquisition + `@Observable` access tracking / change notification | Reducer state transitions; **never** inside per-row view loops (snapshotting `@Shared` once via `HomeFeature.State.StatusSnapshot` cut 50 drawer row evaluations from **`78.30 ms` → `1.86 ms`, `42.1×` faster**, in `perf/switching-pass.md`) |

**The hot-path rule (resolve once, hold a reference):**

```swift
// Reducers & async effects: resolve once before the effect closure or loop.
let openCodeClient = self.openCodeClient
let clock = self.clock
return .run { send in
  try await clock.sleep(for: .milliseconds(600))
  let page = try await openCodeClient.transcript(...)
  await send(.transcriptResponse(page))
}

// 60–120 Hz coordinators & audio pipelines: resolve once in init, read stored `let` in draw/tap.
final class LiveCallCoordinator: @unchecked Sendable {
  private let audioLevels: VoiceAudioLevels
  private let callSounds: VoiceCallSounds
  private let transportChoice: LiveTransportChoice

  init(
    audioLevels: VoiceAudioLevels,
    callSounds: VoiceCallSounds,
    transportChoice: LiveTransportChoice
  ) {
    self.audioLevels = audioLevels
    self.callSounds = callSounds
    self.transportChoice = transportChoice
  }
}
```

### Ownership Categories

Every shared service or cache in `OpenCode/` belongs to one of four categories:

1. **Injected `@Dependency` clients (business, network, and persisted state):**
   - `OpenCodeClient` (`@Dependency(\.openCodeClient)`), including Markdown image loading and its `NSCache` (`cachedMarkdownImage` / `markdownImage`), plus `PromptOutbox` (`@Dependency(\.promptOutbox)`) and `UndeliveredPrompts` (`@Dependency(\.undeliveredPrompts)`).
   - `LocationClient` (`@Dependency(\.location)`, owning map snapshot caching behind `location.snapshot`).
   - `PlaygroundCommandCenter` (`@Dependency(\.playgroundCommands)`), `LiveTransportChoice` (`@Dependency(\.liveTransportChoice)`), and `LiveSocketWarmerClient` (`@Dependency(\.liveSocketWarmer)`).
   - `DiagnosticsClient` (`@Dependency(\.diagnostics)`), `HapticsClient` (`@Dependency(\.haptics)`), `DictationClient` (`@Dependency(\.dictation)`), `VoiceCallClient` (`@Dependency(\.voiceCall)`), `VoiceCallLogClient` (`@Dependency(\.voiceCallLog)`), `ShellOutputMeterClient` (`@Dependency(\.shellOutputMeter)`), `LinkPreviewClient` (`@Dependency(\.linkPreviewClient)`, including site icons), `PageReaderClient` (`@Dependency(\.pageReader)`), and `TouchRecoveryClient` (`@Dependency(\.touchRecovery)`, whose live value samples every `TouchRecovery` watch in windows armed by touches and transitions; inert in tests).
2. **Screen-local `@State` bridges (never process-global):**
   - Per-session scroll, header, and Working-line first-frame timing state lives on `SessionScrollEdgeBridge` (`SessionScrollEdgeBridge.workingRunTime(_:now:)` owned by `SessionView`'s `@State`), keeping `WorkingRun` pure while preserving first-drawn-frame timing across transcript remounts.
3. **Process-wide hardware, OS-intent, and view-continuity backings:**
   - Hardware & network monitors backing `liveValue`: `LiveHaptics`, `NetworkPathMonitor`, `ServerContact`, `IdleTimerHold`, `DictationLevels`, `VoiceAudioLevels`, `VoiceCallSounds`, `LiveDictationActivity`, `LiveVoiceActivity`, `LiveActivityRunner`.
   - Cross-boundary OS intent & ActivityKit queues: `SystemActionInbox`, `VoiceCallCommands`, `DictationCommands`, `LiveActivityCommands`.
   - GPU pipelines, UIKit coordinators, and view-continuity LRU caches: `DotScopeRenderer`, `ConnectionScopeRenderer`, `CatchUpDriftRenderer`, `AgentActivityGlyphModels`, `ShellGlyphModels`, `AgentActivityLedger`, `MediaZoomSources`, `DrawerKeyboardMonitor`, `DockedKeyboard`, `MermaidRenderer`, `TuningStore.shared`, `TuningOverlay`, `FloatingCallCenter`.
4. **Lock-free `Atomic` clocks and `#if DEBUG` lab probes:**
   - `AnimationTimeScale.shared`, `MotionWatch.shared`, `TranscriptMotionTrace.shared`, `WorkingHandoffTrace.shared`, `CatchUpSwipeTrace.shared`, `AgentActivityLab.shared`, `TitleLoadingReplay.shared`.

### Rules for New Code

- Never add a new `static let shared` for business logic, network state, or persisted user state; define a `DependencyKey` struct (`FooClient`) whose `testValue` is inert/isolated and whose `liveValue` owns the underlying actor or coordinator.
- When a `liveValue` genuinely requires a single process-wide instance (hardware generators, a single `NWPathMonitor`, or a single `WKWebView`), keep `static let shared` `private` to that file and expose it only through `DependencyValues`.
- In reducers and `.run` effects, capture `@Dependency` properties into local `let` constants before entering closures or loops.
- In 60–120 Hz classes (`MTKViewDelegate`, `CADisplayLink` targets, audio tap handlers), pass the resolved dependency or shared buffer box into `init` and store it in a `let` property so per-frame reads are direct pointer loads with zero `TaskLocal` overhead.

---

## 3. SwiftUI vs. UIKit

### Decision

**Do not rewrite the app into all-UIKit or all-SwiftUI.** Maintain a strict, explicit split:

- **UIKit owns containers, lists and collections, keyboard geometry, gesture arbitration, responders, and anything that updates per frame**: the container and input surfaces below, where synchronous 120 Hz scroll/offset control, multi-recognizer gesture arbitration, or first-responder lifecycle cannot be expressed reliably in SwiftUI, and every list that could be slow (a `UICollectionView` with a diffable data source and native cells; TCA through `observe {}` / `UIKitNavigation`). A new list is a collection view; a new scrolling row is a native cell unless it needs a glass morph.
- **SwiftUI owns leaves: chrome, Liquid Glass controls and morph transitions, sheets, menus, forms and Settings, and the interior content of transcript cells (hosted Markdown until a native renderer matches it).**
- **One host per surface.** No environment overrides (`scenePhase`) to make hosted content work; if a fix needs one, that leaf moves to UIKit.
- The drawer's session list is the first list moved under this rule ([drawer-and-settings.md](drawer-and-settings.md#drawer); shipped as an experiment, then the default). On the mini, the drawer `List` spent 4.91 ms of main-thread time per fling frame against UIKit's 1.07 ms; with 20 status changes a second it hitched 8.33 ms/s (worst frame 45.7 ms) against 0 (5.4 ms); first render took 137.9 against 44.7 ms and 12.2 against 3.9 MB (`spike/uikit-drawer`, `2026-10-21-uikit-migration.md`).
- **At the boundary (`UIHostingConfiguration` / `UIViewControllerRepresentable`), pass immutable value structs (`RowProps`, `TranscriptSubagent`) and action closures (`send: (SessionFeature.Action) -> Void`) — never `StoreOf<SessionFeature>` or rapidly mutating geometry bindings.**

### Why Not Switch Everything to UIKit?

1. **Liquid Glass morphing is SwiftUI-only in public API:**
   On iOS 26 and iOS 27, Apple's Liquid Glass morphing primitives — `GlassEffectContainer`, `.glassEffect(_:in:)`, `.glassEffectID(_:in:)`, and `.glassEffectTransition(.matchedGeometry)` (`OpenCode/Core/Glass.swift`) — are SwiftUI APIs. UIKit exposes `UIGlassEffect` and `UIGlassContainerEffect` for `UIVisualEffectView`, but has **no public equivalent** to `@Namespace`-driven matched-geometry glass morphs or stitchable `.colorEffect` / `.layerEffect` Metal modifiers. Our signature transitions (`BackgroundWorkPanel` morphing out of its capsule verified by `-lab-glass-trace`, `DrawerSearchPill` morphing from a 44 pt circle into the search bar, `PlusMenuGlassSurface` growing from a seed above `+` into the menu, and `ComposerExpansion` growing the composer capsule into the request dock, model list, and voice captions) rely directly on SwiftUI's Liquid Glass engine.
2. **What our benchmarks prove about SwiftUI vs. UIKit performance:**
   - In the 30-second streaming Time Profiler capture (`perf/native-pass.md:81-93`, `3,803 ms` main-thread CPU), **UIKit `UICollectionView` snapshot application and self-sizing took `1,886 ms` (49.6%)** and **Markdown parsing took `485 ms` (12.8%)**, while SwiftUI entry construction and row-identity planning took **`10 ms` and `13 ms` (0.6% combined)**.
   - Memoizing `TranscriptTimeStamps` and preserving Copy-on-Write buffers in `SessionTranscriptView.ProjectionCache` (`perf/streaming-pass.md`) cut view-body projection from **`60.045 ms` → `1.039 ms` (`0.016 ms/flush`, `57.8×` faster)**.
   - Passing value props (`RowProps`) instead of `StoreOf<SessionFeature>` into `UIHostingConfiguration` cells and isolating `SessionTranscriptView` from `composerHeight` via `TranscriptListHost` cut 64 geometry updates on a 500-item transcript from **`872.09 ms` to `64.08 ms` (`13.6×` faster)** and 64 streamed flushes from **`1,063.36 ms` to `912.69 ms` (`-14.2%`)**.
3. **Code size, accessibility, and `HotReloadKit` velocity:**
   SwiftUI gives us declarative Dynamic Type, `.accessibilityElement(children: .combine)`, `.accessibilityAction`, `.accessibilityAdjustableAction`, automatic light/dark/high-contrast trait propagation, and sub-second `HotReloadKit` iteration (`scripts/hotreload-local.sh`).

### Explicit Surface Split

| Surface | Technology | Files | Why It Lives Here |
| --- | --- | --- | --- |
| **Transcript list & scroll engine** | **UIKit** (`UICollectionView` + `UICollectionViewDiffableDataSource` + `CADisplayLink`) | `Transcript/TranscriptListViewController.swift`, `TranscriptScrollBehavior.swift` | Requires 120 Hz synchronous `contentOffset` authority (`BottomSpring`, `JumpGlide`), self-sizing cell height interpolation (`RowGrowth` / `GrowthRide` with top-anchored cells and 28 pt soft-edge masks), keyboard-dismissal space draining (`HeldSpaceDrain` reading presentation layers), two-stage steering promotion (`PromotionMotion`), and explicit `reloadItems` vs `reconfigureItems` to avoid `UIHostingConfiguration`'s blank-bitmap bug when tool images land. |
| **Session drawer & card pan container** | **UIKit** (`UIViewController` container + `UIPanGestureRecognizer` + `CADisplayLink`) | `SessionDrawerContainer.swift`, `HomeView.swift` (`DrawerRowInteraction`), `DrawerKeyboardHold.swift`, `BackSwipe.swift` | Requires 1:1 finger tracking, synchronous gesture arbitration (`SystemBackSwipeGate` yielding to long-press text selection, pin drag-reorder, and horizontal code/table scrolling), critically damped `DrawerSpring`, frozen row lift bitmaps, and `UIRemoteKeyboardWindow` tracking. |
| **Drawer session list** | **UIKit** (`UICollectionView` compositional list + diffable data source + native cells) | `Drawer/DrawerListController.swift`, `DrawerListSessionCell.swift`, `DrawerListModel.swift` | A list that could be slow: status churn mid-scroll, 120 Hz rings, the time reveal's per-frame slide and the pin drag's row moves stay out of SwiftUI's diffing; shortcut rows stay hosted SwiftUI. |
| **Catch Up card stack** | **UIKit** (gesture recognizer + display-link flight physics hosting `SessionView` cards) | `CatchUpStack.swift` | Requires mid-flight card catching, velocity-projected throw vs snap-back springs, and card promotion without remounting the hosted session view. |
| **Composer text input, paste & mic touch-down** | **UIKit** (`UITextView` subclass + `UIPasteControl` + `UIGestureRecognizer`) | `ComposerTextInput.swift`, `MicPressGesture.swift`, `AttachmentMenu.swift` | `ImagePasteTextView` intercepts pastes `> 12` lines or `> 1,000` chars before TextKit lays out megabytes of text and preserves first-responder identity when clearing/folding the draft; `MicPressRecognizer` fires in `touchesBegan` (~2 ms latency) before SwiftUI gesture disambiguation; `UIPasteControl` requires strict UIKit hit-test/opacity trust rules. |
| **Full-screen media zoom & dismiss** | **UIKit** (`UIPageViewController` + `UIScrollView` + pan gesture) | `Media/MediaPresentation.swift` (`MediaDismissDrag`), `Media/ZoomableImagePage.swift` (`MediaZoomScrollView`) | Native `UIScrollView` pinch-zoom (`contentInset` centering, rubber-banding, edge handoff to pager) and interactive pan-to-dismiss shrinking into the exact on-screen `MediaZoomSourceView` thumbnail frame and corner shape. |
| **WebKit & Camera viewfinders** | **UIKit** (`WKWebView`, `AVCaptureVideoPreviewLayer`) | `Mermaid/MermaidRenderer.swift`, `Browser/BrowserWebViews.swift`, `AttachmentCameraView.swift` | Imperative OS media/web views whose lifetimes or session queues must outlive SwiftUI view rebuilds. |
| **Transcript cell interiors** | **SwiftUI** inside `UIHostingConfiguration` | `Transcript/TranscriptEntryView.swift`, `TranscriptUserMessage.swift`, `Transcript/MarkdownBlockView.swift`, `Transcript/InlineRows.swift` | Rich declarative composition of Markdown blocks, syntax-highlighted code bands, scrolling tables, LaTeX math (`SwiftMath`), justified image rows, tool disclosures, and `AgentActivityOrb`s. |
| **Session chrome, composer capsule & Liquid Glass overlays** | **SwiftUI** | `SessionView.swift`, `BackgroundWorkPanel.swift`, `AttachmentMenu.swift`, `ModelPicker/*`, `RequestDockView.swift`, `Voice/VoiceView.swift` | Uses `GlassEffectContainer`, `.glassEffect`, `glassEffectID`, `ComposerExpansion`, `ComposerFoldLayout`, and `DraftProjectStack`. |
| **Drawer chrome, Catch Up row, header search morph & Settings / Sheets** | **SwiftUI** | `HomeView.swift`, `HomeView+Drawer.swift`, `SettingsView.swift`, `Settings/*`, `SessionSheetView.swift`, `DraftProjects.swift` (`FolderBrowserView`), `ShellOutputView.swift`, `WhatsNew/*` | Form/list layouts, navigation stacks, search bars, sheets, and accessibility actions where SwiftUI is concise, hot-reloadable, and fast. |

### Rules for the SwiftUI ↔ UIKit Boundary

1. **`UIHostingConfiguration` cells take `Equatable` value props + an action closure, never `StoreOf<SessionFeature>`:**
   `TranscriptEntryView`, `TranscriptMessageRow`, and `WorkingLineRow` receive value snapshots (`RowProps`, `TranscriptSubagent`) and `send: (SessionFeature.Action) -> Void`. Never pass a TCA `Store` into a collection view cell.
2. **Never store disclosure or animation state in cell `@State`:**
   `UICollectionView` cell reuse and `reconfigureItems` discard or mismatch SwiftUI `@State`. All row disclosure state (`TranscriptDisclosureState`), streamed character-reveal watermarks (`TranscriptTextReveal`), and agent-message glow arrival times (`TranscriptAgentMessageReveal`) live on `TranscriptListViewController` and pass into cells as values.
3. **Isolate `SessionTranscriptView` from high-frequency geometry state:**
   Keep rapidly changing geometry (`scrollEdgeBridge.composerHeight`, `scrollEdgeBridge.jumpRequest`, `scrollEdgeBridge.scrolledUnderHeader`) observed in leaf bridges (`TranscriptListHost`, `SessionHeaderBackdrop`) so keyboard and scroll animations never re-evaluate `SessionTranscriptView.ProjectionCache`.
4. **Defer UIKit-to-SwiftUI state callbacks out of layout passes:**
   Never mutate SwiftUI `@Binding` or `@FocusState` synchronously inside `layoutSubviews()` or `scrollViewDidScroll(_:)`.
5. **Share `#if DEBUG` pass-through probe windows via `LabTraceWindow.install` (`OpenCode/Diagnostics/LabMarks.swift`).**

---

## 4. Metal

### Decision

- **Use Metal where visuals animate continuously per frame (30–120 Hz) across many pixels or primitives:** dot-matrix scopes (`DotScopeView`, `ConnectionScopeView`, `CatchUpDriftFieldView`), 7×7 activity orbs (`AgentActivityOrb`), inner-glow arrival decay (`AgentMessageRevealLight`), and vertical motion-blurred digit reels (`RollingNumber`).
- **Never use Metal for text rendering, layout, or over subtrees containing hosted UIKit views.**
- **Share one `MTLDevice`, `MTLCommandQueue`, and default `MTLLibrary` across the entire process (`DotScopeMetalShared`), and share `DotScopeMetalView` + `DotScopeMetalRenderer` + `DotScopeFieldBuffers` across all `MTKView` renderers.**

### Current Metal Inventory & Architecture

| Visual Surface | Integration Path | Shader File & Function | Why Metal Wins Here |
| --- | --- | --- | --- |
| **Voice & dictation dot scope** (`DotScopeView`) | `MTKView` (60 fps, 30 when quiet) + `DotScopeMetalRenderer` + `DotScopeBeamField` | `Voice/DotScopeShaders.metal` (`dotScopeBeam`, `dotScopeVertex`, `dotScopeFragment`) | A compute pass lights each LED from the 120 Hz beam samples (trace distance and phosphor), then one full-screen triangle evaluates dual-voice Gaussian lobes, capsule SDF mask, dithering, and per-dot exponential bloom across ~1,200 LEDs. |
| **Settings connection EKG scope** (`ConnectionScopeView`) | `MTKView` (30 fps) + `ConnectionScopeRenderer` + `DotScopeFieldBuffers` | `Settings/ConnectionScopeShaders.metal` (`connectionScopeFragment`) | Renders the live `/api/info` health trace and afterglow grid at 30 fps with zero CoreGraphics path allocations. |
| **Catch Up ambient drift backdrop** (`CatchUpDriftFieldView`) | `MTKView` (30 fps, 0.75× pixel density) + `CatchUpDriftRenderer` (`DotScopeMetalRenderer`) | `Voice/DotScopeShaders.metal` (`catchUpDriftFragment`) | Evaluates domain-warped FBM simplex noise and radial pulse across the full screen in fragment math without a CPU field buffer. |
| **7×7 Agent & Shell activity orbs** (`AgentActivityOrb`) | SwiftUI `.colorEffect(ShaderLibrary.activityOrbField(...))` | `AgentActivity/AgentActivityShaders.metal` (`activityOrbField`) | Replaces ~110 CPU CoreGraphics `Path` + `Gradient.Stop` draws per orb per frame with a single 268-float (1,072 B) uniform array and 1 GPU quad pass. |
| **Agent message arrival glow** (`AgentMessageRevealLight`) | SwiftUI `.colorEffect(ShaderLibrary.agentMessageRevealGlow(...))` | `AgentActivity/AgentActivityShaders.metal` (`agentMessageRevealGlow`) | Evaluates superellipse SDF corner radii, fill lift, and `exp(-depth / 7 pt)` inner edge glow in one pass without offscreen blur buffers. |
| **Rolling number motion blur** (`RollingNumber`) | SwiftUI `.layerEffect(ShaderLibrary.rollingBlur(...))` | `RollingNumber/RollingNumberShaders.metal` (`rollingBlur`) | Applies 1D vertical Gaussian motion blur (`±radius`) only to fast-moving digit columns while keeping stationary digits crisp. |

### Rules for Metal in OpenCode

1. **Choose `MTKView` vs. SwiftUI `.colorEffect` / `.layerEffect` by data size and subtree content:**
   - Use **SwiftUI `.colorEffect`** when the shader is a pure function of pixel position and an inline uniform payload within Metal's 4 KB constant limit (such as `activityOrbField`'s 268 floats / 1,072 B or `agentMessageRevealGlow`). SwiftUI batches `.colorEffect` directly into the RenderBox display list without allocating an offscreen texture or `CAMetalLayer`.
   - Use **SwiftUI `.layerEffect`** only when sampling neighbor pixels of a **pure-SwiftUI leaf view** (`RollingNumber`). **Never** attach `.layerEffect` to a view whose subtree contains a `UIViewRepresentable` or `UIViewControllerRepresentable` (`UICollectionView`, `UITextView`, `WKWebView`): SwiftUI flattens `.layerEffect` subtrees into an `RBDrawingLayer`, which unmounts hosted UIKit views.
   - Use **`MTKView` (`DotScopeMetalView` + `DotScopeMetalRenderer` + `DotScopeFieldBuffers`)** when streaming dynamic CPU-simulated buffers (`MTLBuffer` triple-buffered via `DispatchSemaphore(value: 3)`) or rendering a continuous 30–60 fps canvas independent of SwiftUI redraws.
2. **Always pause `MTKView` and `TimelineView` when still, covered, or inactive:**
   - Every `MTKView` uses `DotScopeMetalView.updateUIView(_:context:)` so `view.isPaused = paused` and `view.enableSetNeedsDisplay = paused` when Reduce Motion (`isStill`) is on, when `scenePhase != .active`, or when covered by another surface (such as Settings or an open floating-call panel).
   - Under Reduce Motion, render a single static frame (`view.setNeedsDisplay()` on size or state change) and keep the display link paused.
3. **Pre-warm pipelines off the main actor:**
   - Call `DotScopeRenderer.prepare()` before first use (it compiles on a detached task, once a launch, and only once a scope has been shown on the install), and share `DotScopeMetalShared`'s device, command queue, and default library across all renderers.
4. **Never render transcript text in a custom Metal view:**
   - Streamed assistant text reveal (`TranscriptTextReveal`) lays out native `Text` once and animates only layer opacity/blur on arriving character runs (`AGENTS.md`), preserving native text selection and accessibility.

---

## 5. Private APIs & Progressive Blur

### Decision

- **Policy:** Private APIs are permitted **only** when no public iOS 26/27 API can achieve the required visual or interaction fidelity.
- **Every private API call lives behind `PrivateAPI` (`OpenCode/Drawer/DrawerKeyboardHold.swift`)** with:
  1. **Runtime availability & type checks** (`responds(to:)`, return-type verification).
  2. **A runtime kill switch** (`UserDefaults` key `private-apis-disabled`, launch argument `-disable-private-apis`, environment variable `OPENCODE_DISABLE_PRIVATE_APIS=1`, or task-local `PrivateAPI.$disabledOverride`).
  3. **Once-per-process structured logging via `AppLog.app`** (`private_api name=<name> status=used|disabled|unavailable|not_found`).
  4. **A clean, tested public fallback** (`SessionHeaderStyleTests.privateAPIKillSwitchDisablesVariableBlurAndRemoteKeyboardLookup`) that activates automatically when the kill switch is on, Assistive Technology requires it, or a future OS release changes the symbol.
- **The App Store build (`APP_STORE`) compiles all of it out** (docs/releasing.md#app-store-build): `PrivateAPI` becomes a stub with no names, selectors or log strings, `VariableBlurView` never attaches a filter, and the share extension skips its responder-chain open. Only the public fallbacks run there (`SessionHeaderStyleTests.appStoreBuildTakesOnlyThePublicFallbacks`), and `scripts/app-store-check.sh` fails if a name reaches the binary.

The experimental Plus menu also reuses `PrivateAPI.remoteKeyboardWindow` to host
its glass above the remote keys without taking first responder. Public app-window
levels cannot cover those keys on iOS 27. The same kill switch and logging apply;
with lookup disabled/unavailable or VoiceOver/Switch Control active, a non-key
app window positions the panel above the keyboard (`PlusMenuPlacementTests`).
Its Photos sheet draws whole on the same window with the keyboard up, through the
same lookup. Without it, the sheet rests on the keys' top in the app window
(`PlusMenuLabTests.testPhotosWithTheKeyboardUpWithoutPrivateAPIsRestsOnTheKeys`).

### Current Private / Undocumented API Inventory

| # | Mechanism | Location | What It Does | Public Fallback When Unavailable / Disabled |
| ---: | --- | --- | --- | --- |
| 1 | **`CAFilter(type: "variableBlur")`** + KVC keys (`inputRadius`, `inputMaskImage`, `inputNormalizeEdges`) on `UIVisualEffectView`'s internal `_UIVisualEffectBackdropView` (`CABackdropLayer`) + KVC `"scale"` | `PrivateAPI.makeVariableBlurFilter()` (`DrawerKeyboardHold.swift:533`), used by `VariableBlurView` (`SessionView.swift:1393`) for `SessionHeaderAppBlur`, `DrawerEdgeBlur`, and `ProgressiveBlur` | Applies a render-server variable-radius Gaussian blur (`σ(y) = radius × maskAlpha(y)`) over live scrolling UIKit content without material tint. | **On iOS 27 session header:** Public `UIScrollEdgeEffect` (`.soft`) + `UIScrollEdgeElementContainerInteraction` (`SessionHeaderStyle.usesAppBlur == false`).<br>**When `VariableBlurView` is disabled/unavailable:** `VariableBlurView` calls `disableFilterFallback()` (`isHidden = true`, never drawing a hard rectangular blur), and `SessionHeaderBackdrop` / `DrawerEdge` falls back to its smoothstep background-color gradient wash (`SessionHeaderStyle.Appearance`). |
| 2 | **`UIWindow.allWindowsIncludingInternalWindows:onlyVisibleWindows:`** + **`UIRemoteKeyboardWindow`** transform, `layer.mask`, and `veilView` subview | `PrivateAPI.remoteKeyboardWindow(on:)` (`DrawerKeyboardHold.swift:558`) | Locates the out-of-process system keyboard window so the keys translate horizontally 1:1 with the session card during a drawer pan, clip to the card's display corner radius, and dim under the drawer scrim. | When `remoteKeyboardWindow` returns `nil` (or under VoiceOver / Switch Control), the keys stay in place during the drag and step down at rest by setting `field.inputView = EmptyInputView()` (`sendKeysAway()`), preserving the composer's first-responder focus and restoring the keys on close (`bringKeysBack()`). |
| 3 | **Responder-chain `UIApplication.open(_:options:completionHandler:)` in Share Extension** | `OpenCodeShare/ShareViewController.swift:122-132` | Walks `UIResponder.next` from `ShareViewController` to find `UIApplication` and open `opencode://share` when the user taps **Continue in OpenCode** (iOS restricts `NSExtensionContext.open` to Today/Widget extensions). | If `UIApplication` is not found or `open` returns `false`, posts a local notification (`ShareNotifier.continueInApp`) whose tap opens the session, and otherwise shows `"Saved. Open OpenCode to continue"`. |

### Why Public iOS 26/27 APIs Cannot Replace All Uses of `VariableBlurView`

| Approach | API Status | Where It Works in OpenCode | Why It Cannot Replace All Uses of `VariableBlurView` |
| --- | --- | --- | --- |
| **1. `UIScrollView.topEdgeEffect` (`UIScrollEdgeEffect.Style.soft`) + `UIScrollEdgeElementContainerInteraction`** | **Public (iOS 26.0+)** | **Used by default on iOS 27 for the session header** (`SessionHeaderStyle.usesAppBlur == false` when tuning knobs are at defaults). | **1. Broken pocket sizing on iOS 26:** When the navigation bar is hidden, iOS 26 fails to size the top soft-edge pocket from `UIScrollEdgeElementContainerInteraction`, leaving the session title unblurred.<br>**2. Bottom edge & keyboard bug:** On iOS 26+, `UIScrollView.bottomEdgeEffect` clamps to the keyboard's top edge above `.safeAreaBar`, inverting the pocket mid-list (`DrawerPeek.swift:175`).<br>**3. No radius, curve, or mid-screen band control:** Cannot render a mid-screen blur band or respond to `HeaderBlurTunables` radius/fade sliders. |
| **2. SwiftUI `.scrollEdgeEffectStyle(.soft, for:)` + `.safeAreaBar(edge:)`** | **Public (iOS 26.0+)** | Pure-SwiftUI `ScrollView` / `List` with native toolbars. | Does not bridge into UIKit `TranscriptListViewController` (`UICollectionView`) and shares the iOS 26 pocket-sizing, bottom-edge, and fixed-radius limitations of `UIScrollEdgeEffect`. |
| **3. SwiftUI `.backgroundExtensionEffect()` / `UIBackgroundExtensionView`** | **Public (iOS 26.0+)** | Extending hero backgrounds under split-view sidebars. | Mirrors edge pixels under a uniform blur rather than blurring live scrolling content with a spatially varying radius (`σ(y): radius → 0`). |
| **4. `UIVisualEffectView(effect: UIBlurEffect)` / `Material` + `LinearGradient` alpha mask** | **Public** | Optional material wash fallback (`SessionHeaderBackdrop`). | Fading the *alpha* of a constant-radius blur blends sharp text with wide-blurred halos ("ghosted double-vision" at 50% mask alpha) instead of shrinking `σ(y)` to `0`, and `UIBlurEffect` applies material tint that lifts a black dark-mode transcript into a gray band. |
| **5. SwiftUI `.layerEffect` (custom Metal Gaussian blur)** | **Public (iOS 17.0+)** | Pure-SwiftUI leaf views. | SwiftUI flattens `.layerEffect` subtrees into a RenderBox `RBDrawingLayer`, which **unmounts hosted UIKit views** (`UICollectionView`, `UITextView`), and an overlay cannot sample pixels behind itself in public Metal/CoreImage without a per-frame hierarchy snapshot. |
| **6. `CAFilter("variableBlur")` on `UIVisualEffectView`'s `CABackdropLayer`** | **Private (`QuartzCore`)** | `SessionHeaderAppBlur` (iOS 26 + custom tuning) and `DrawerEdgeBlur`. | Runs in the `backboardd` render server on the live `CABackdropLayer` with zero app-process texture copies and zero material tint; gated behind `PrivateAPI`. |

### Rules for New Code

- Never call `NSClassFromString`, `NSSelectorFromString`, private KVC keys, or `unsafeBitCast` on ObjC methods outside `PrivateAPI`.
- Any proposed new private API requires: (1) proof that public iOS 26/27 APIs cannot achieve the effect, (2) a `PrivateAPI` wrapper with availability validation, runtime kill switch, and `AppLog.app` logging, and (3) an automated test exercising the public fallback path under `PrivateAPI.$disabledOverride.withValue(true)`.

---

## 6. Subsystems: Logging, Networking, Persistence, and Voice

### Logging & Diagnostics

`AppLog` (`OpenCode/Core/AppLog.swift`) writes privacy-safe `.public` lines to the unified log (`subsystem: "ai.opencode.mobilecode"`, categories `send`, `network`, `stream`, `voice`, `app`, plus `#if DEBUG` `perf`) using lazy `@autoclosure` message evaluation and redact-by-construction summaries (`OpenCodeClientError.logSummary`, `OpenCodeClient.logDescription`) that never include tokens, server URLs, pairing codes, or message text. `DiagnosticsRecorder` (`OpenCode/Diagnostics/Diagnostics.swift`, `@Dependency(\.diagnostics)`) keeps a bounded lock-protected ring buffer (2,000–5,000 events) and a rolling disk journal that survives crashes for Developer Mode trace uploads (`TraceUploadsFeature`). `MetricKitClient` (`OpenCode/Diagnostics/MetricKitClient.swift`, read through `DiagnosticsClient.metricKitPayloads`) subscribes to `MXMetricManager` (and `#if compiler(>=6.4)` iOS 27 `MetricManager` streams) behind a private process-wide subscriber, retaining up to 20 diagnostic and daily metric payloads (capped at 256 KiB per payload with JSON summarization for oversized payloads and 2 MiB total encoded file bytes on a background serial queue) on device in Application Support and including them in the user-initiated Settings › Diagnostics › Troubleshooting Share export without automatic uploads. **The one rule:** Every log line in production code goes through `AppLog.<category>` (never raw `Logger(...)`, unguarded `NSLog(...)`, URLs, credentials, or user text), while structured request/navigation/motion telemetry goes through `@Dependency(\.diagnostics)` and `#if DEBUG` `LabMarks`.

### Networking

`OpenCodeClient` (`OpenCode/Server/OpenCodeClient.swift`), `NetworkRetry` (`OpenCode/Server/NetworkRetry.swift`), and `PromptOutbox` (`OpenCode/Composer/PromptOutbox.swift`) form the V2 transport layer (`docs/network-resilience.md`): REST snapshots are authoritative, SSE (`/api/event`) is coalesced into 75 ms batches by `EventBatcher` with unhandled event payloads skipped before JSON decoding (`perf/streaming-pass.md`), `ServerContact` wakes backoff sleeps as soon as the server answers anything and recovers intermittent CFNetwork ATS `-1022` rejections on proven HTTP origins, and every prompt and session creation carries a client-minted `msg_` / `ses_` ID so `PromptOutbox`'s 5-minute `.send` retry window can never duplicate a message. **The one rule:** Every request to an OpenCode server — including Markdown images (`openCodeClient.markdownImage`), agent file transfers (`AgentFileLoader`), connection probes (`ConnectionProbeClient`), and shell size probes (`openCodeClient.shellOutput`) — must go through `OpenCodeClient` or `OpenCodeServer.authorize` with **exactly one retry layer** (`NetworkRetry.$policy.withValue(.once)` inside `PromptOutbox`, `/wait`, and Stop loops), and any `location[directory]`-scoped or permission/form read must stay bounded to `HomeFeature.attentionDirectories` (`attentionDirectoryLimit = 8`) or an explicit user tap so the phone never boots historical server directory graphs.

### Persistence

Persistence is split by sensitivity and target scope: credentials and custom proxy headers live in `KeychainStorage` (`OpenCode/Core/Keychain.swift`) and the App Group's `ShareCredentialStore` (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`); user preferences, pin/mute sets, and cached Home snapshots live in `@Shared` keys (`OpenCode/Core/SharedKeys.swift`); recent 30-row transcript windows are persisted with `.completeFileProtection` and 500 ms write coalescing via `TranscriptCachePersistence` (a write refused while the phone is locked keeps the latest snapshot pending, skips encoding until protected data returns, then writes it once) (capped at 16 sessions / 4 MB; the open session's entry takes a new access time when it's opened or a read changes its rows, never on a read that finds nothing new, so routine refreshes write nothing; delivering ~159 ms warm opens in `perf/responsiveness.md`); and non-secret link-preview and site-icon caches share `CoalescedDiskCache` (`OpenCode/Media/LinkPreviews/LinkPreviewClient.swift`). **The one rule:** Mutate `@Shared` keys only inside reducer actions after checking that the new value differs from the current value, and snapshot `@Shared` collections once before any per-row loop, as `HomeFeature.State.StatusSnapshot` does.

### Voice

The Voice subsystem (`OpenCode/Voice/`, `docs/voice-gpt-live.md`) supports two engines behind the `VoiceCallEvent` seam — **GPT-Live** (`LiveCallCoordinator` + the `VoiceDelegator` tool-calling planner) and **Realtime** (`VoiceCallCoordinator`) — sharing `VoiceSessionCoordinator` (`OpenCode/Voice/VoiceCallClient.swift`) for standby socket rotation, reconnect backoff, and `VoiceUplinkWatch` polling; `LiveTransportChoice` (`@Dependency(\.liveTransportChoice)`) for WebRTC-first → WebSocket fallback; `VoiceAudioClient` (with `PlaybackScheduler`'s adaptive pre-roll); `VoiceTurnTaking` / `ReplyWatch.QuietGate`; `RetryBudget.scope`; and `VoiceLiveActivity`. **The one rule:** Share all engine-agnostic transport lifecycle (`VoiceSessionCoordinator`, `LiveTransportChoice`, `LiveSocketWarmerClient`) beneath the `VoiceCallEvent` seam, while keeping 60 fps audio level metering (`VoiceAudioLevels`) and phase-locked turnaround cues (`VoiceCallSounds`) in plain `Sendable` objects outside TCA reducer state.

---

## 7. Tap Targets

### Decision

What lights, what takes the tap and what VoiceOver outlines are one rectangle, owned in one
place: `.openCodeTapTarget()` and `.openCodeGlassCircle(_:)` (`OpenCode/Core/TapTarget.swift`).

### Why

Every tap-area bug so far was one of three drifts: a glass circle that lit across its square
while only touches inside the circle counted (OC-466's … menu, the transcript took the
corners); an accessibility frame wider than the control (62e028e9, the call button over the
mic); and a neighbour taking the touch, invisible to geometry: SwiftUI hands a touch near a
Button to it across about 13 pt past its frame unless the view under the finger is itself a
control, so the mic's UIKit press recognizer lost its right third to Send and Call (OC-471).

### Rules

1. Icon and glass controls use the shared modifiers; never `.contentShape(.circle)` or
   `.capsule`. A label shared by buttons that pin their own VoiceOver frame passes
   `accessibility: false`.
2. A view that owns its touch through a UIKit recognizer sits in a `Button` that does nothing
   (`HoldToDictateButton`), so SwiftUI's hit testing gives it its own touches.
3. A view faded to 0 also stops taking touches and leaves VoiceOver, or says why not.
4. `.openCodeTapTarget()` only sets a minimum, so it never changes what a control draws:
   size the glass first (`.frame(minHeight: 44)` before a capsule's glass), and pin a
   flexible base (`Color.clear`, a shape) to an exact frame, or it stretches across its row.
5. Empty space beside a control needs a view of its own for whatever a tap there should
   reach. Left only to an ancestor's background tap, it goes to any control within 13 pt.
   The composer's row gap belonged only to the composer's background tap, which loses to any
   nearby control, so taps aimed at the text kept opening the model picker. The field now
   reaches down across the gap with a clear view that takes the tap itself (`composerTextReach`,
   which runs the composer's tap; a bare shape there still lost, since only a view with its own
   gesture keeps a touch from a nearby button), and the row's pickers
   lower their 44 pt targets to the glass's bottom edge (`openCodeTapTarget(lowered:)`), away
   from the text (`ComposerTapZoneLabTests`). A `Menu` takes touches across its label's
   frame whatever its content shape says, so the agent chip moves the whole menu down with
   `.offset` and its ink back up instead. Only bare-text controls with no visible edge may
   lower a target; a glass or circle face keeps its target on the face you can see.
6. Enforced by `scripts/correct-check.py` (`tap-target`, escape hatch
   `// tap-target: ok <reason>`) and by `TapTargetAuditTests`: under `-lab-tap-audit` the
   DEBUG root reducer (`LabTapAuditReducer`, `OpenCode/Diagnostics/LabTapAudit.swift`)
   records and drops the named actions, so the test taps each control's centre and 0.1 / 0.9
   corners and checks its own action fired, keyboard up and down and at accessibility text
   sizes; an in-process sweep hit-tests every button for invisible layers on top. It runs in
   smoke, nightly (Full), and as a required ship step on mini (Pro Max) and ios-devbox (Pro).
   Shared UI-test taps (`tap(_:)`, `tapDrawn()`) rotate audited controls through their corners.

---

## 8. Declarative Project Graph (`Keel`)

### Decision

`Project.swift` is the single typed source of truth for targets, schemes, build settings,
and Swift package dependencies; `OpenCode.xcodeproj` is gitignored and deterministically
materialized on demand via `keel ensure` (`scripts/ensure-project.sh`).

### Rules

1. Add or move Swift and resource files directly under their target folder on disk; globbed
   sources in `Project.swift` pick them up on the next `keel ensure` (~2 ms incremental check)
   with zero `project.pbxproj` merge conflicts across parallel agent branches.
2. Root `Package.resolved` is tracked in git and synced bidirectionally with
   `OpenCode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` by Keel.
3. Optional local overlays (such as `HotReloadKit` via `Env.flag("HOT_RELOAD")` in
   `scripts/hotreload-local.sh`) live directly in `Project.swift`.
4. `Vendor/Keel` and `scripts/ensure-project.sh` self-bootstrap a cached `keel` binary on
   machines without `~/bin/keel` (Xcode Cloud's `ci_scripts/ci_post_clone.sh` and `ios-devbox`).
