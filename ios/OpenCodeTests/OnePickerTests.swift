import ComposableArchitecture
import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Exhaustive reducer, catalog, provider-mark, and 120 Hz motion-audit tests
/// for One Picker (`t785`).
@MainActor
struct OnePickerTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private let opusZen = OpenCodeModel(
    modelID: "claude-opus-5-5",
    providerID: "opencode",
    name: "Claude Opus 5.5",
    variants: ["low", "medium", "high", "max"]
  )
  private let sonnetAnthropic = OpenCodeModel(
    modelID: "claude-sonnet-5-5",
    providerID: "anthropic",
    name: "Claude Sonnet 5.5",
    variants: ["low", "medium", "high"]
  )
  private let astra = OpenCodeModel(
    modelID: "gpt-6-astra",
    providerID: "openai",
    name: "GPT-6 Astra",
    variants: ["minimal", "low", "medium", "high", "xhigh"]
  )
  private let carbon = OpenCodeModel(
    modelID: "gemini-4-carbon",
    providerID: "console-google",
    name: "Gemini 4 Carbon",
    variants: ["low", "high"]
  )
  private let haiku = OpenCodeModel(
    modelID: "claude-haiku-5-5",
    providerID: "opencode",
    name: "Claude Haiku 5.5"
  )
  private let halcyonLumen = OpenCodeModel(
    modelID: "lumen-r1",
    providerID: "halcyon",
    name: "Lumen R1",
    variants: ["low", "high"]
  )

  private var catalog: [OpenCodeModel] {
    [opusZen, haiku, sonnetAnthropic, astra, carbon, halcyonLumen]
  }

  private func makeState(model: OpenCodeModelRef?) -> SessionFeature.State {
    let session = OpenCodeSession(
      id: "ses_one_picker",
      title: "One Picker Test",
      projectID: "proj_1",
      directory: "/tmp/project",
      updatedAt: .now,
      model: model
    )
    var state = SessionFeature.State(server: server, session: session)
    state.models = catalog
    return state
  }

  // MARK: - Catalog Sections & Search

  @Test func idleSectionsPlaceFavoritesThenFrozenRecentsWithCurrentModelThenProviders() {
    let sections = OnePickerCatalog.sections(
      models: catalog,
      favorites: [sonnetAnthropic.id],
      recents: [sonnetAnthropic.id, astra.id, carbon.id],
      currentModelID: opusZen.id,
      filter: "",
      recentLimit: 3,
      showsAllModels: true
    )

    #expect(sections.map(\.title) == [
      "Favorites",
      "Recent",
      "OpenCode",
      "Anthropic",
      "OpenAI",
      "Console Google",
      "Halcyon",
    ])
    #expect(sections[0].models == [sonnetAnthropic])
    #expect(
      sections[1].models == [opusZen, astra, carbon],
      "Current model stays visible at the top of Recent when not in Favorites, excluding favorited models"
    )
    #expect(sections[2].models == [opusZen, haiku])
  }

  @Test func curatedModeHidesProviderSectionsOnlyWhenFavoritesAndRecentHaveEnoughPicks() {
    let curated = OnePickerCatalog.sections(
      models: catalog,
      favorites: [opusZen.id],
      recents: [astra.id],
      currentModelID: opusZen.id,
      filter: "",
      recentLimit: 3,
      showsAllModels: false
    )
    #expect(curated.map(\.title) == ["Favorites", "Recent"])

    let unconfigured = OnePickerCatalog.sections(
      models: catalog,
      favorites: [],
      recents: [],
      currentModelID: opusZen.id,
      filter: "",
      recentLimit: 3,
      showsAllModels: false
    )
    #expect(unconfigured.count > 2, "Falls back to full provider catalog when fewer than 2 curated picks exist")
  }

  @Test func searchDropsSectionsMatchesWordsInAnyOrderAndParsesLevelWords() {
    let results = OnePickerCatalog.sections(
      models: catalog,
      favorites: [opusZen.id],
      recents: [astra.id],
      currentModelID: opusZen.id,
      filter: "astra extra high",
      recentLimit: 3,
      showsAllModels: false
    )
    #expect(results.count == 1)
    #expect(results[0].kind == .searchResults)
    #expect(results[0].models.first == astra)

    let parsedAstra = OnePickerCatalog.parsedSearchLevel(query: "astra extra high", for: astra)
    #expect(parsedAstra.matched && parsedAstra.level == "xhigh")

    let parsedHaiku = OnePickerCatalog.parsedSearchLevel(query: "haiku high", for: haiku)
    #expect(!parsedHaiku.matched && parsedHaiku.level == nil, "Non-adjustable models never invent a level")
  }

  // MARK: - Provider Marks & Filled Fallback

  @Test func providerMarksUseRealAssetsAndFilledFallbackForUnknownProviders() {
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "anthropic", canonical: nil) == "provider-anthropic")
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "openai", canonical: nil) == "provider-openai")
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "opencode", canonical: nil) == "provider-opencode")
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "console-google", canonical: nil) == "provider-google")
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "ollama", canonical: nil) == "provider-ollama-cloud")

    // Unknown/fictional providers return nil so the filled monogram renders instead of stroked sparkles.
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "halcyon", canonical: nil) == nil)
    #expect(OnePickerProviderMark.resolvedAssetName(providerID: "meridian", canonical: nil) == nil)
    #expect(OnePickerProviderMark.fallbackInitial(providerID: "halcyon") == "H")
    #expect(OnePickerProviderMark.fallbackInitial(providerID: "meridian") == "M")

    let fallbackImg = OnePickerProviderMark.templateImage(providerID: "halcyon", canonical: nil, size: 20, displayScale: 3)
    #expect(fallbackImg.size == CGSize(width: 20, height: 20))
    #expect(fallbackImg.renderingMode == .alwaysTemplate)
  }

  // MARK: - Exhaustive TCA Reducer Tests (Pending Until Next Send, Level Memory, Haptics)

  @Test func pickingModelAndChangingInlineLevelWaitsForNextSendAndPlaysExactHaptics() async {
    var initial = makeState(model: opusZen.ref(variant: "high"))
    initial.$favoriteModelIDs.withLock { $0 = [] }
    initial.$modelVariants.withLock { $0 = [:] }
    initial.$recentModelIDs.withLock { $0 = [opusZen.id] }

    let hapticsLog = LockIsolated<[String]>([])
    let switchedOnServer = LockIsolated<Int>(0)
    let catalogSnapshot = catalog
    let defaultOpus = opusZen

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.openCodeClient.switchModel = { _, _, _ in
        switchedOnServer.withValue { $0 += 1 }
      }
      $0.openCodeClient.modelCatalog = { _, _ in
        OpenCodeModelCatalog(models: catalogSnapshot, defaultModel: defaultOpus)
      }
    }
    defer {
      store.state.$favoriteModelIDs.withLock { $0 = [] }
      store.state.$modelVariants.withLock { $0 = [:] }
      store.state.$recentModelIDs.withLock { $0 = [] }
    }

    // 1. Entry point `.modelButtonTapped` sets `.model` and refreshes catalog.
    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
    }
    await store.receive(\.modelsResponse.success) {
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: catalogSnapshot) }
    }

    // 2. Favorite a model (swipe or hold): plays `.selection`.
    await store.send(.toggleFavoriteModel(astra)) {
      $0.$favoriteModelIDs.withLock { $0 = [self.astra.id] }
    }
    #expect(hapticsLog.value == ["selection"])

    // 3. Inline level pick on a row: updates level + remembers variant + keeps picker open, no server POST yet!
    await store.send(.modelLevelPicked(astra, "xhigh")) {
      $0.currentModel = self.astra.ref(variant: "xhigh")
      $0.pendingModel = self.astra.ref(variant: "xhigh")
      $0.$modelVariants.withLock { $0 = [self.astra.id: "xhigh"] }
      $0.$recentModelIDs.withLock { $0 = [self.astra.id, self.opusZen.id] }
    }
    #expect(hapticsLog.value == ["selection", "selection"])
    #expect(switchedOnServer.value == 0, "Picking never eagerly POSTs /model; it waits for the next send")

    // 4. Re-picking the exact same model & level is a quiet no-op (no duplicate haptic), closing activePicker.
    await store.send(.modelPickedWithLevel(astra, "xhigh")) {
      $0.activePicker = nil
    }
    #expect(hapticsLog.value == ["selection", "selection"], "No-op pick plays no extra haptic")

    // 5. Closing clears any search text and `showsAllModels`.
    await store.send(\.binding.modelFilter, "opus") {
      $0.modelFilter = "opus"
    }
    await store.send(.showAllModelsToggled) {
      $0.showsAllModels = true
    }
    await store.send(.modelListClosed) {
      $0.modelFilter = ""
      $0.showsAllModels = false
    }
    #expect(switchedOnServer.value == 0)
  }

  // MARK: - 120 Hz Motion Audit: Zero Jumps, Stationary-Edge Lock, Velocity Continuity & Keyboard Ride

  @Test func morphTrajectoryAt120HzHasZeroJumpsWidthLeadsAndStationaryBottomNeverJiggles() {
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let composerBottom = CGRect(x: 20, y: 786, width: 362, height: 56)
    let metrics = OnePickerSimulation.Metrics(
      viewport: viewport,
      sourceRect: composerBottom,
      sourceRadius: 28,
      ceiling: 104,
      compactHeight: 460,
      sideInset: 8,
      bottomInset: 8
    )

    var sim = OnePickerSimulation(metrics: metrics)
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    sim.launchOpen(openDuration: 0.35, openBounce: 0.08, widthDuration: 0.25, bottomDuration: 0.34, contentDuration: 0.28)

    let dt: CGFloat = 1.0 / 120.0
    var openFrames: [CGRect] = [sim.drawnFrame().rect]
    var widthReached90At: Int?
    var topReached90At: Int?
    let targetTop = metrics.compactTopY

    for frame in 1...120 {
      let settled = sim.step(dt: dt)
      let pose = sim.drawnFrame()
      openFrames.append(pose.rect)
      if widthReached90At == nil, sim.sideProgress.value >= 0.90 {
        widthReached90At = frame
      }
      let topProgress = (composerBottom.minY - pose.rect.minY) / (composerBottom.minY - targetTop)
      if topReached90At == nil, topProgress >= 0.90 {
        topReached90At = frame
      }
      if settled { break }
    }

    #expect(sim.isAllSettled, "Open spring settles cleanly within 1 second")
    #expect((widthReached90At ?? 999) < (topReached90At ?? 0), "Width leads height during expansion")

    let openSteps = zip(openFrames, openFrames.dropFirst()).map { abs($1.minY - $0.minY) }
    let maxOpenTopStep = openSteps.max() ?? 0
    let maxOpenJerk = zip(openSteps, openSteps.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    #expect(maxOpenTopStep < 24, "Within MotionAudit 24 pt/frame 120 Hz velocity ceiling (max step: \(maxOpenTopStep) pt)")
    #expect(maxOpenJerk < 10, "Within MotionAudit 10 pt/frame² 120 Hz jerk ceiling (max Δstep: \(maxOpenJerk) pt)")

    let settledCompact = openFrames.last!
    #expect(abs(settledCompact.minY - metrics.compactTopY) < 0.05)
    #expect(abs(settledCompact.maxY - metrics.floorY) < 0.05)

    // Expand `.medium` -> `.large`: bottom edge must stay mathematically locked (`0.0 pt` jitter).
    sim.setDetent(.large, duration: 0.34, bounce: 0.04)
    let anchoredBottom = sim.drawnFrame().rect.maxY
    for _ in 1...120 {
      let done = sim.step(dt: dt)
      let rect = sim.drawnFrame().rect
      #expect(rect.maxY == anchoredBottom, "Two-edge 1/64 pt snap locks stationary bottom edge with 0.0 pt jitter")
      if done { break }
    }
    #expect(abs(sim.drawnFrame().rect.minY - metrics.ceiling) < 0.05)
  }

  @Test func midFlightReversalAndSearchKeyboardRidePreserveVelocityWithZeroJumps() {
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let composerKeyboardUp = CGRect(x: 20, y: 472, width: 362, height: 64)
    let metrics = OnePickerSimulation.Metrics(
      viewport: viewport,
      sourceRect: composerKeyboardUp,
      sourceRadius: 28,
      ceiling: 104,
      compactHeight: 460
    )

    var sim = OnePickerSimulation(metrics: metrics)
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    sim.launchOpen()

    let dt: CGFloat = 1.0 / 120.0
    var previousRect = sim.drawnFrame().rect

    // Step 10 frames (~83 ms) into open, then reverse to close mid-flight!
    for _ in 0..<10 {
      sim.step(dt: dt)
      let next = sim.drawnFrame().rect
      #expect(abs(next.minY - previousRect.minY) < 20)
      previousRect = next
    }
    sim.startClose(to: composerKeyboardUp)
    let postCloseReversalRect = sim.drawnFrame().rect
    #expect(postCloseReversalRect == previousRect, "Reversing open -> close mid-flight has 0.0 pt position snap")

    // Step 8 frames (~67 ms) into close, then re-open mid-fold!
    for _ in 0..<8 {
      sim.step(dt: dt)
      let next = sim.drawnFrame().rect
      #expect(abs(next.minY - previousRect.minY) < 24)
      previousRect = next
    }
    let velocityBeforeReopen = sim.top.velocity
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    sim.launchOpen()
    #expect(sim.top.velocity == velocityBeforeReopen, "Re-opening mid-fold preserves live velocity")
    #expect(sim.drawnFrame().rect == previousRect, "Re-opening mid-fold has 0.0 pt position snap")

    // Settle open, then raise the bottom-search keyboard (`keyboardTop = 548`).
    for _ in 0..<120 where !sim.step(dt: dt) {}
    previousRect = sim.drawnFrame().rect

    sim.updateKeyboardTop(548, rideDuration: 0.34)
    #expect(sim.drawnFrame().rect == previousRect, "Focusing bottom search never teleports on Frame 0")

    var maxBottomStep: CGFloat = 0
    for _ in 0..<120 {
      let done = sim.step(dt: dt)
      let rect = sim.drawnFrame().rect
      maxBottomStep = max(maxBottomStep, abs(rect.maxY - previousRect.maxY))
      previousRect = rect
      if done { break }
    }
    #expect(maxBottomStep > 2 && maxBottomStep < 24, "Bottom search rides keyboard smoothly without a jump (max step: \(maxBottomStep) pt)")
    #expect(abs(previousRect.maxY - (548 - metrics.keyboardGap)) < 0.05)
    #expect(abs(previousRect.minY - metrics.ceiling) < 0.05)
  }

  @Test func interactiveDragCarriesReleaseVelocityAndReduceMotionEliminatesTravel() {
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let source = CGRect(x: 20, y: 786, width: 362, height: 56)
    let metrics = OnePickerSimulation.Metrics(viewport: viewport, sourceRect: source, ceiling: 104, compactHeight: 460)

    var sim = OnePickerSimulation(metrics: metrics)
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    sim.launchOpen()
    for _ in 0..<120 where !sim.step(dt: 1.0 / 120.0) {}

    sim.beginDrag()
    let crossedEarly = sim.updateDrag(translationY: 40, dragCloses: 88)
    let crossedThreshold = sim.updateDrag(translationY: 92, dragCloses: 88)
    let crossedRepeat = sim.updateDrag(translationY: 110, dragCloses: 88)
    #expect(!crossedEarly)
    #expect(crossedThreshold, "Crossing dragCloses fires threshold once")
    #expect(!crossedRepeat, "Does not re-fire while staying past threshold")

    let outcome = sim.endDrag(translationY: 110, velocityY: 940, dragCloses: 88, throwCloses: 680)
    #expect(outcome == .dismiss)
    #expect(sim.phase == .closing)
    #expect(sim.top.velocity == 940, "Release velocity transfers 1:1 into the closing spring")

    for _ in 0..<120 where !sim.step(dt: 1.0 / 120.0) {}
    #expect(sim.phase == .closed)

    // Reduce Motion: zero spatial travel across open and close, smooth fade only.
    var reduced = OnePickerSimulation(metrics: metrics)
    reduced.arm(metrics: metrics, initialDetent: .medium, reduceMotion: true)
    reduced.launchOpen()
    var rects: Set<String> = []
    for _ in 0..<60 {
      let done = reduced.step(dt: 1.0 / 120.0)
      let pose = reduced.drawnFrame()
      rects.insert("\(pose.rect)")
      if done { break }
    }
    #expect(rects.count == 1, "Under Reduce Motion, the picker fades in place with zero spatial travel")
    #expect(reduced.drawnFrame().glassOpacity == 1)
  }

  @Test func tunablesRegisterAndUnregisterCleanly() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    OnePickerTunables.register(in: store)
    #expect(!store.descriptors.contains { $0.key == "modelPicker.one.open.duration" }, "Its timing is the motion roles'")
    #expect(store.descriptors.contains { $0.key == "modelPicker.one.compactHeight" })
    #expect(!store.descriptors.contains { $0.key == "modelPicker.one.levelBlur" })
    #expect(!store.descriptors.contains { $0.key == "modelPicker.one.levelDim" })
    #expect(!OnePickerTunables.chipShowsArc.value, "Arc glyph dropped from chip by default")
    #expect(!OnePickerTunables.rowShowsArc.value, "Arc glyph dropped from rows by default")
    OnePickerTunables.unregister(in: store)
    #expect(!store.descriptors.contains { $0.key.hasPrefix("modelPicker.one.") })
  }

  @Test func keyboardDropOnOpenAndReturnOnCloseMoveInLockstepWithZeroGap() {
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let keyboardStartY: CGFloat = 538
    let keyboardEndY: CGFloat = 874
    let composerAboveKeys = CGRect(x: 20, y: 472, width: 362, height: 58) // maxY = 530 (8 pt above 538)
    let metrics = OnePickerSimulation.Metrics(
      viewport: viewport,
      sourceRect: composerAboveKeys,
      sourceRadius: 28,
      ceiling: 104,
      compactHeight: 460,
      sideInset: 8,
      bottomInset: 8, // floorY = 866 (8 pt above 874)
      keyboardGap: 6,
      keyboardTop: nil
    )

    let kbDuration = 0.267
    let kbOmega = Double(SpringSolver.parameters(duration: kbDuration, bounce: 0).omega)

    var sim = OnePickerSimulation(metrics: metrics)
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    #expect(sim.drawnFrame().composerOpacity == 1)
    #expect(sim.drawnFrame().glassOpacity == 1, "Single glass surface owns the capsule from arm through settle")

    sim.launchOpen(openDuration: 0.35, openBounce: 0.06, widthDuration: 0.25, bottomDuration: kbDuration, contentDuration: 0.24)
    let dt: CGFloat = 1.0 / 120.0
    var prev = sim.drawnFrame()
    #expect(prev.rect == composerAboveKeys, "Open starts at exact composer rect above keyboard")
    #expect(prev.composerOpacity == 1, "Composer controls dissolve smoothly as glass grows; never a 1-frame empty box")
    #expect(prev.glassOpacity == 1)

    for stepIdx in 1...120 {
      let done = sim.step(dt: dt)
      let next = sim.drawnFrame()
      let t = Double(stepIdx) * Double(dt)
      let kbProgress = 1 - (1 + kbOmega * t) * exp(-kbOmega * t)
      let simulatedKeyboardTop = keyboardStartY + (keyboardEndY - keyboardStartY) * CGFloat(kbProgress)
      let gapToKeys = simulatedKeyboardTop - next.rect.maxY
      #expect(abs(gapToKeys - 8) < 1.5, "Bottom edge tracks retreating keyboard within 1.5 pt at frame \(stepIdx) (gap=\(gapToKeys))")
      #expect(abs(next.rect.minY - prev.rect.minY) < 24, "Smooth 120 Hz open top trajectory")
      #expect(next.glassOpacity == 1)
      #expect(max(next.composerOpacity, Double(next.contentReveal)) >= 0.35, "Glass is never visible without content on open")
      #expect(min(next.composerOpacity, Double(next.searchBarReveal)) == 0, "Composer controls and Search Models never overlap")
      prev = next
      if done { break }
    }
    #expect(sim.isAllSettled)
    #expect(abs(prev.rect.maxY - metrics.floorY) < 0.05)

    // Close with message-box keyboard returning (`874 -> 538`): bottom rises in lockstep, exact reverse of open!
    let openLayoutSize = prev.layoutSize
    sim.startClose(to: composerAboveKeys, keepsKeyboard: false, closeDuration: kbDuration, contentOutDuration: 0.16)
    for stepIdx in 1...120 {
      let done = sim.step(dt: dt)
      let next = sim.drawnFrame()
      let t = Double(stepIdx) * Double(dt)
      let kbProgress = 1 - (1 + kbOmega * t) * exp(-kbOmega * t)
      let risingKeyboardTop = keyboardEndY + (keyboardStartY - keyboardEndY) * CGFloat(kbProgress)
      let gapToKeys = risingKeyboardTop - next.rect.maxY
      if sim.phase != .closed {
        #expect(abs(gapToKeys - 8) < 1.5, "Bottom edge rides returning keyboard within 1.5 pt at frame \(stepIdx) (gap=\(gapToKeys))")
        #expect(next.layoutSize == openLayoutSize, "List layout size never resizes during fold")
        #expect(next.glassOpacity == 1)
        #expect(max(next.composerOpacity, Double(next.contentReveal)) >= 0.35, "Glass is never visible without content on close")
        #expect(min(next.composerOpacity, Double(next.searchBarReveal)) == 0, "Composer controls and Search Models never overlap")
      }
      prev = next
      if done { break }
    }
    #expect(sim.phase == .closed)
    #expect(sim.drawnFrame().composerOpacity == 1)
    #expect(sim.drawnFrame().glassOpacity == 0)
  }

  #if DEBUG
  @MainActor
  @Test func motionXRayCatchesRound4DefectsAndPassesNewSingleGlassTrajectory() async {
    let xray = MotionXRay.shared

    // Part A: Prove the new MotionXRay checks catch BOTH marked Round-4 defect frames:
    // 1. Frame `t785-r10-4.8s` (opening): an empty glass box (`S:level-popover-glass` at opacity 1.0
    //    while `S:level-popover-content` is at opacity 0.03), PLUS two overlapping labels mid-crossfade
    //    ("High" + "Medium" -> "Mightium") in the same row cell!
    // 2. Frame `t785-r10-8.6s` (closing): the level menu's stops (`S:level-popover-content` at opacity 0.34)
    //    floating with NO glass behind them (`S:level-popover-glass` vanished early at progress <= 0.22)!
    let r10OpenFrame = MotionXRay.FrameLine(
      index: 0, wallMs: 4800, virtualMs: 4800, dtMs: 16.67, timeScale: 1.0,
      syncFlash: false, heartbeat: 0, captureCostMs: 0.1, visitedLayerCount: 4, emittedLayerCount: 4,
      activeAction: "round4-defect-open", events: [],
      morphState: .init(morphs: [:], attachmentMenu: nil, composerHandoff: nil, flights: []),
      layers: [
        MotionXRay.LayerRecord(
          id: "S:level-popover-glass", label: "Level Menu · Glass", group: "Level Scrubber",
          viewClass: "OnePickerLevelPopoverView", layerClass: "GlassEffectLayer", swiftUIName: "Glass",
          accessibilityID: "level-popover-glass", textSnippet: nil, parentID: nil,
          lineage: ["UIWindow(0)", "LevelPopover"], depth: 4, zOrder: 100, frame: [280, 440, 88, 120],
          opacity: 1.0, effectiveOpacity: 1.0, cornerRadius: 16, isGlass: true, glassMaterial: "Liquid Glass",
          tunableAttribution: ["modelPicker.one.levelIn.duration"],
          sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:575", isSyntheticSurface: true
        ),
        MotionXRay.LayerRecord(
          id: "S:level-popover-content", label: "Level Menu · Stops", group: "Level Scrubber",
          viewClass: "OnePickerLevelPopoverView", layerClass: "CALayer", swiftUIName: "Stops",
          accessibilityID: "level-panel", textSnippet: "Max · High · Medium", parentID: "S:level-popover-glass",
          lineage: ["UIWindow(0)", "LevelPopover", "Stops"], depth: 5, zOrder: 102, frame: [280, 440, 88, 120],
          opacity: 0.03, effectiveOpacity: 0.03, tunableAttribution: ["modelPicker.one.levelIn.duration"],
          sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:610", isSyntheticSurface: true
        ),
        MotionXRay.LayerRecord(
          id: "L:row-level-old", label: "Cirrus 4 Level Old", group: "Model Picker",
          viewClass: "_UIReplicantView", layerClass: "_UIReplicantLayer", swiftUIName: nil,
          accessibilityID: nil, textSnippet: "High", parentID: "Cell:cirrus-4",
          lineage: ["UIWindow(0)", "OnePickerRowCell", "_UIReplicantView"], depth: 6, zOrder: 96, frame: [318, 560, 56, 20],
          opacity: 0.52, effectiveOpacity: 0.52, tunableAttribution: [],
          sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerListView.swift:731"
        ),
        MotionXRay.LayerRecord(
          id: "L:row-level-new", label: "Cirrus 4 Level New", group: "Model Picker",
          viewClass: "UILabel", layerClass: "UILabelLayer", swiftUIName: nil,
          accessibilityID: nil, textSnippet: "Medium", parentID: "Cell:cirrus-4",
          lineage: ["UIWindow(0)", "OnePickerRowCell", "UILabel"], depth: 6, zOrder: 97, frame: [312, 560, 62, 20],
          opacity: 0.48, effectiveOpacity: 0.48, tunableAttribution: [],
          sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerListView.swift:736"
        ),
      ]
    )

    let r10CloseFrame = MotionXRay.FrameLine(
      index: 1, wallMs: 8600, virtualMs: 8600, dtMs: 16.67, timeScale: 1.0,
      syncFlash: false, heartbeat: 1, captureCostMs: 0.1, visitedLayerCount: 1, emittedLayerCount: 1,
      activeAction: "round4-defect-close", events: [],
      morphState: .init(morphs: [:], attachmentMenu: nil, composerHandoff: nil, flights: []),
      layers: [
        MotionXRay.LayerRecord(
          id: "S:level-popover-content", label: "Level Menu · Stops", group: "Level Scrubber",
          viewClass: "OnePickerLevelPopoverView", layerClass: "CALayer", swiftUIName: "Stops",
          accessibilityID: "level-panel", textSnippet: "Extra High · High · Medium", parentID: "S:level-popover-glass",
          lineage: ["UIWindow(0)", "LevelPopover", "Stops"], depth: 5, zOrder: 102, frame: [275, 620, 96, 160],
          opacity: 0.34, effectiveOpacity: 0.34, tunableAttribution: ["modelPicker.one.levelOut.duration"],
          sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:610", isSyntheticSurface: true
        ),
      ]
    )

    let round4Findings = xray.analyzeFindings(frames: [r10OpenFrame, r10CloseFrame])
    let round4Kinds = Set(round4Findings.map(\.kind))
    #expect(round4Kinds.contains("emptyGlassSurface"), "Catches t785-r10-4.8s empty glass box")
    #expect(round4Kinds.contains("overlappingLabelCrossfade"), "Catches t785-r10-4.8s 'Mightium' label crossfade")
    #expect(round4Kinds.contains("contentOutsideOrWithoutGlass"), "Catches t785-r10-8.6s text floating without glass")

    // Part B: Verify the new single-glass OnePickerController open + close trajectory produces ZERO findings.
    xray.start(title: "One Picker Single Glass", action: "onePicker", playground: "composer", showsSyncFlash: false)
    defer { _ = xray.stop(emitToServer: false) }

    let controller = OnePickerController()
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let composerRect = CGRect(x: 20, y: 472, width: 362, height: 58)
    let dt: CGFloat = 1.0 / 120.0
    var syntheticFrames: [MotionXRay.FrameLine] = []
    var frameIdx = 0

    func captureSyntheticFrame() {
      var layers: [MotionXRay.LayerRecord] = []
      var z = 0
      xray.appendSyntheticMorphSurfaces(into: &layers, zCounter: &z)
      let ms = Double(frameIdx) * (1000.0 / 120.0)
      syntheticFrames.append(MotionXRay.FrameLine(
        index: frameIdx,
        wallMs: ms,
        virtualMs: ms,
        dtMs: 1000.0 / 120.0,
        timeScale: 1.0,
        syncFlash: false,
        heartbeat: frameIdx,
        captureCostMs: 0.1,
        visitedLayerCount: layers.count,
        emittedLayerCount: layers.count,
        activeAction: "onePicker",
        events: [],
        morphState: .init(
          morphs: xray.morphTelemetry,
          attachmentMenu: nil,
          composerHandoff: nil,
          flights: []
        ),
        layers: layers
      ))
      frameIdx += 1
    }

    var launched = false
    controller.open(
      sourceRect: composerRect,
      viewport: viewport,
      ceiling: 104,
      recentModelIDs: [opusZen.id],
      hadKeyboard: true,
      initialDetent: .medium,
      reduceMotion: false,
      onLaunch: { launched = true },
      onOpened: {}
    )
    for _ in 0..<20 where !launched {
      await Task.yield()
    }
    for _ in 0..<90 {
      let action = controller.stepFrame(dt: dt)
      captureSyntheticFrame()
      if action == .stop { break }
    }

    controller.close(to: composerRect, freezeSections: { [] })
    for _ in 0..<90 {
      let action = controller.stepFrame(dt: dt)
      captureSyntheticFrame()
      if action == .stop { break }
    }

    let allIDs = Set(syntheticFrames.flatMap { $0.layers.map(\.id) })
    #expect(allIDs.contains("S:model-sheet-glass"))
    #expect(allIDs.contains("S:model-sheet-composer-controls"))
    #expect(allIDs.contains("S:model-sheet-content"))

    let cleanFindings = xray.analyzeFindings(frames: syntheticFrames)
    #expect(cleanFindings.isEmpty)
    controller.reset()
  }

  @MainActor
  @Test func overlapDetectorsCatchRound5RecentOverMessageCloseFrameAndPassRound6() async {
    let xray = MotionXRay.shared

    // 1. Reproduce Round 5's exact close defect frame (`glass-level-2-strip.png` tile 12):
    //    sheet glass shrunk to 124 pt (`y = 466..590`), 94 pt expanded composer (`y = 496..590`,
    //    `composerOpacity = 0.65`), and unclipped picker content (`contentReveal = 0.28`,
    //    "Recent" header at `y = 492..510` overlapping "Message" at `y = 500..522`).
    let round5TextOverlap = OnePickerIntegrityMonitor.findOverlappingTextPair([
      .init(surface: "picker-list", groupKey: "picker-list", text: "Recent", rect: CGRect(x: 30, y: 492, width: 62, height: 18), alpha: 0.28),
      .init(surface: "composer", groupKey: "composer-input", text: "Message", rect: CGRect(x: 24, y: 500, width: 88, height: 22), alpha: 0.65),
    ])
    #expect(round5TextOverlap != nil, "Live integrity detector flags Round 5 'Recent' over 'Message' cross-surface overlap")
    #expect(round5TextOverlap?.contains("Recent") == true)
    #expect(round5TextOverlap?.contains("Message") == true)

    let round5CloseFrame = MotionXRay.FrameLine(
      index: 0, wallMs: 24400, virtualMs: 24400, dtMs: 16.67, timeScale: 1.0,
      syncFlash: false, heartbeat: 0, captureCostMs: 0.1, visitedLayerCount: 3, emittedLayerCount: 3,
      activeAction: "round5-defect-close", events: [],
      morphState: .init(morphs: [:], attachmentMenu: nil, composerHandoff: nil, flights: []),
      layers: [
        MotionXRay.LayerRecord(
          id: "S:model-sheet-glass", label: "Model Picker Sheet · Morph Glass", group: "Model Picker",
          viewClass: "OnePickerGlassBackdrop", layerClass: "GlassEffectLayer", swiftUIName: "Glass",
          accessibilityID: "model-sheet-glass", textSnippet: nil, parentID: nil,
          lineage: ["UIWindow(0)", "OnePickerGlassBackdrop"], depth: 3, zOrder: 92, frame: [8, 466, 386, 124],
          opacity: 1.0, effectiveOpacity: 1.0, cornerRadius: 30, isGlass: true, glassMaterial: "Liquid Glass",
          tunableAttribution: [], sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:91",
          isSyntheticSurface: true
        ),
        MotionXRay.LayerRecord(
          id: "L:picker-recent-header", label: "OnePicker · Recent Header", group: "Model Picker",
          viewClass: "OnePickerSectionHeaderView", layerClass: "UILabelLayer", swiftUIName: nil,
          accessibilityID: "model-section-recent", textSnippet: "Recent", parentID: "S:model-sheet-glass",
          lineage: ["UIWindow(0)", "OnePickerCollectionView", "OnePickerSectionHeaderView"], depth: 5, zOrder: 96,
          frame: [30, 492, 62, 18], opacity: 0.28, effectiveOpacity: 0.28, maskFrame: [8, 466, 386, 124],
          tunableAttribution: [], sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerListView.swift:432"
        ),
        MotionXRay.LayerRecord(
          id: "L:composer-message-placeholder", label: "Composer · Message Placeholder", group: "Composer",
          viewClass: "UITextView", layerClass: "CALayer", swiftUIName: nil,
          accessibilityID: "composer-input", textSnippet: "Message", parentID: "S:model-sheet-glass",
          lineage: ["UIWindow(0)", "ComposerTextInput"], depth: 5, zOrder: 94,
          frame: [24, 500, 88, 22], opacity: 0.65, effectiveOpacity: 0.65, maskFrame: [12, 496, 378, 94],
          tunableAttribution: [], sourceLocation: "OpenCode/Composer/ComposerTextInput.swift:1"
        ),
      ]
    )
    let round5Findings = xray.analyzeFindings(frames: [round5CloseFrame])
    #expect(round5Findings.contains { $0.kind == "overlappingLabelCrossfade" }, "MotionXRay catches Round 5 'Recent' over 'Message' close frame")

    // 2. Prove Round 6's spatially clipped 94 pt expanded-composer open + close trajectory
    //    produces ZERO cross-surface overlaps in both MotionXRay and OnePickerIntegrityMonitor!
    xray.start(title: "One Picker Round 6 Disjoint Close", action: "onePicker", playground: "composer", showsSyncFlash: false)
    defer { _ = xray.stop(emitToServer: false) }

    let controller = OnePickerController()
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let expandedComposer = CGRect(x: 12, y: 496, width: 378, height: 94)
    let dt: CGFloat = 1.0 / 120.0
    var frames: [MotionXRay.FrameLine] = []
    var idx = 0

    func stepAndVerify() -> MotionDisplayLink.Action {
      let action = controller.stepFrame(dt: dt)
      let p = controller.pose
      if controller.isShown {
        var samples: [OnePickerIntegrityMonitor.TextSample] = []
        let clipBox = CGRect(x: p.rect.minX, y: p.rect.minY, width: p.rect.width, height: p.contentClipHeight)
        let recentVis = CGRect(x: p.rect.minX + 22, y: p.rect.minY + 26, width: 62, height: 18).intersection(clipBox)
        if !recentVis.isNull, recentVis.height > 1 {
          samples.append(.init(surface: "picker-list", groupKey: "picker-list", text: "Recent", rect: recentVis, alpha: p.contentReveal))
        }
        let rowVis = CGRect(x: p.rect.minX + 54, y: p.rect.minY + 50, width: 120, height: 22).intersection(clipBox)
        if !rowVis.isNull, rowVis.height > 1 {
          samples.append(.init(surface: "picker-list", groupKey: "cell-0", text: "Cirrus 4", rect: rowVis, alpha: p.contentReveal))
        }
        let msgRect = CGRect(x: expandedComposer.minX + 12, y: p.rect.maxY - expandedComposer.height + 6, width: 88, height: 22)
        samples.append(.init(surface: "composer", groupKey: "composer-input", text: "Message", rect: msgRect, alpha: CGFloat(p.composerOpacity)))
        let chipRect = CGRect(x: expandedComposer.minX + 48, y: p.rect.maxY - 38, width: 132, height: 22)
        samples.append(.init(surface: "composer", groupKey: "composer-chip", text: "Ember 3 Extra High", rect: chipRect, alpha: CGFloat(p.composerOpacity)))

        let overlap = OnePickerIntegrityMonitor.findOverlappingTextPair(samples)
        #expect(overlap == nil, "No cross-surface text overlap at rect=\(p.rect) clipH=\(p.contentClipHeight): \(overlap ?? "")")

        var layers: [MotionXRay.LayerRecord] = []
        var z = 0
        xray.appendSyntheticMorphSurfaces(into: &layers, zCounter: &z)
        layers.append(MotionXRay.LayerRecord(
          id: "L:picker-recent-header", label: "OnePicker · Recent Header", group: "Model Picker",
          viewClass: "OnePickerSectionHeaderView", layerClass: "UILabelLayer", swiftUIName: nil,
          accessibilityID: "model-section-recent", textSnippet: "Recent", parentID: "S:model-sheet-glass",
          lineage: ["UIWindow(0)", "OnePickerCollectionView", "OnePickerSectionHeaderView"], depth: 5, zOrder: 97,
          frame: [Double(p.rect.minX + 22), Double(p.rect.minY + 26), 62, 18],
          opacity: Double(p.contentReveal), effectiveOpacity: Double(p.contentReveal),
          maskFrame: [Double(p.rect.minX), Double(p.rect.minY), Double(p.rect.width), Double(p.contentClipHeight)],
          tunableAttribution: [], sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerListView.swift:432"
        ))
        layers.append(MotionXRay.LayerRecord(
          id: "L:composer-message-placeholder", label: "Composer · Message Placeholder", group: "Composer",
          viewClass: "UITextView", layerClass: "CALayer", swiftUIName: nil,
          accessibilityID: "composer-input", textSnippet: "Message", parentID: "S:model-sheet-glass",
          lineage: ["UIWindow(0)", "ComposerTextInput"], depth: 5, zOrder: 94,
          frame: [Double(msgRect.minX), Double(msgRect.minY), Double(msgRect.width), Double(msgRect.height)],
          opacity: p.composerOpacity, effectiveOpacity: p.composerOpacity,
          maskFrame: [Double(p.rect.minX), Double(p.rect.minY), Double(p.rect.width), Double(p.rect.height)],
          tunableAttribution: [], sourceLocation: "OpenCode/Composer/ComposerTextInput.swift:1"
        ))
        let ms = Double(idx) * (1000.0 / 120.0)
        frames.append(MotionXRay.FrameLine(
          index: idx, wallMs: ms, virtualMs: ms, dtMs: 1000.0 / 120.0, timeScale: 1.0,
          syncFlash: false, heartbeat: idx, captureCostMs: 0.1, visitedLayerCount: layers.count,
          emittedLayerCount: layers.count, activeAction: "onePicker", events: [],
          morphState: .init(morphs: xray.morphTelemetry, attachmentMenu: nil, composerHandoff: nil, flights: []),
          layers: layers
        ))
        idx += 1
      }
      return action
    }

    var launched = false
    controller.open(
      sourceRect: expandedComposer,
      viewport: viewport,
      ceiling: 104,
      recentModelIDs: [opusZen.id],
      hadKeyboard: true,
      initialDetent: .medium,
      reduceMotion: false,
      onLaunch: { launched = true },
      onOpened: {}
    )
    for _ in 0..<20 where !launched {
      await Task.yield()
    }
    for _ in 0..<90 {
      if stepAndVerify() == .stop { break }
    }
    controller.close(to: expandedComposer, matchingKeyboardSpring: true, freezeSections: { [] })
    for _ in 0..<90 {
      if stepAndVerify() == .stop { break }
    }

    let findings = xray.analyzeFindings(frames: frames)
    #expect(findings.isEmpty, "Zero MotionXRay findings across full 94 pt composer open & close: \(findings)")
    controller.reset()
  }
  #endif

  @MainActor
  @Test func transcriptHoldsKeyboardPlaceAcrossOpenSearchAndCloseAndReleasesOnInterruptions() throws {
    let items: [OpenCodeTranscriptItem] = (1...12).flatMap { i -> [OpenCodeTranscriptItem] in
      [
        .userText(id: "u_\(i)", text: "Prompt \(i) asking about layout invariants."),
        .assistantMarkdown(
          id: "a_\(i)",
          blocks: OpenCodeMarkdownBlock.blocks(
            from: "Reply \(i) with several lines of explanation so the transcript scrolls well past one screen.\n\n- Point A\n- Point B"
          )
        ),
      ]
    }
    let config = TranscriptListViewController.Configuration(
      sessionID: "ses_hold",
      historyGeneration: 0,
      entries: TranscriptEntry.build(from: items),
      hasEarlierItems: false,
      isLoadingEarlier: false,
      earlierHistoryError: nil,
      isLoading: false,
      isRunning: false,
      hasPendingRequests: false,
      isDraft: false,
      queuedInputs: [],
      sentItemID: nil,
      sendGeneration: 0
    )
    let bridge = SessionScrollEdgeBridge()
    let transcript = TranscriptListViewController(
      configuration: config,
      composerHeight: 96,
      scrollEdgeBridge: bridge,
      top: .init(),
      reduceMotion: false,
      setShowsJumpButton: { _ in },
      dismissKeyboard: {},
      onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer {
      bridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
      window.rootViewController = nil
      window.isHidden = true
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
        ]
      )
    }
    let container = UIViewController()
    container.addChild(transcript)
    container.view.addSubview(transcript.view)
    transcript.view.frame = container.view.bounds
    transcript.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    transcript.didMove(toParent: container)
    window.frame = scene.screen.bounds
    window.rootViewController = container
    window.isHidden = false
    window.layoutIfNeeded()
    container.view.layoutIfNeeded()

    let scroll = try #require(transcript.view as? UICollectionView)
    let screenBounds = window.screen.bounds
    let kbUpFrame = CGRect(x: 0, y: screenBounds.maxY - 320, width: screenBounds.width, height: 320)
    let kbDownFrame = CGRect(x: 0, y: screenBounds.maxY, width: screenBounds.width, height: 320)

    // 1. Dock the keyboard first (unanimated setup so baseline is settled with keyboard up).
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: kbUpFrame,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
      ]
    )
    container.view.layoutIfNeeded()
    let keyboardUpInset = scroll.contentInset.bottom
    let keyboardUpOffset = scroll.contentOffset.y
    #expect(keyboardUpInset > 350, "Baseline includes composer + docked keyboard inset (\(keyboardUpInset))")
    #expect(keyboardUpOffset > 100, "Long transcript scrolled to bottom above keyboard (\(keyboardUpOffset))")

    // 2. Open One Picker: hold keyboard place, then slide keyboard down -> transcript stays 100% still!
    bridge.holdKeyboardPlace()
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: kbDownFrame,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.25,
      ]
    )
    container.view.layoutIfNeeded()
    #expect(scroll.contentInset.bottom == keyboardUpInset, "Inset held constant while keyboard drops under picker")
    #expect(scroll.contentOffset.y == keyboardUpOffset, "Offset held constant while keyboard drops under picker")
    #expect(transcript.keyboardMove == nil, "No additive KeyboardMove started while held")

    // 3. Search inside picker: keyboard rises -> transcript still doesn't move!
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: kbUpFrame,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.25,
      ]
    )
    container.view.layoutIfNeeded()
    #expect(scroll.contentInset.bottom == keyboardUpInset)
    #expect(scroll.contentOffset.y == keyboardUpOffset)
    #expect(transcript.keyboardMove == nil)

    // 4. Close with keyboard returning: release quietly with zero jump or animation!
    bridge.releaseKeyboardPlace(expectingKeyboardReturn: true, animated: true)
    #expect(transcript.heldBottomObstruction == nil)
    #expect(scroll.contentInset.bottom == keyboardUpInset)
    #expect(scroll.contentOffset.y == keyboardUpOffset)
    #expect(transcript.keyboardMove == nil)

    // 5. Open again with keyboard up, drop keyboard, then close WITHOUT keyboard returning:
    //    release settles smoothly once on KeyboardCurve!
    bridge.holdKeyboardPlace()
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: kbDownFrame,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.25,
      ]
    )
    #expect(scroll.contentInset.bottom == keyboardUpInset)
    bridge.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: true)
    #expect(transcript.heldBottomObstruction == nil)
    #expect(transcript.keyboardMove != nil, "Closing without keyboard returning settles smoothly on KeyboardMove")
    transcript.landKeyboardMove(at: nil)
    #expect(scroll.contentInset.bottom < keyboardUpInset - 200, "Settled to keyboard-down composer inset")

    // 6. Interruption safety: rotation / background clears any active hold immediately.
    bridge.holdKeyboardPlace()
    #expect(transcript.heldBottomObstruction != nil)
    NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
    #expect(transcript.heldBottomObstruction == nil, "Backgrounding releases held inset immediately")
  }

  // MARK: - Invalidation Budget

  /// The 120 Hz morph redraws only its leaves (glass, panel frame, the panel's
  /// morph reader, composer fade): `SessionView`, the composer, the panel
  /// content's body, the catalog and the list's `updateUIView` evaluate a
  /// handful of times per open or close, not per frame.
  @MainActor
  @Test func openAndCloseRedrawOnlyLeavesNotSessionComposerOrCatalogPerFrame() async throws {
    defer {
      OnePickerPerfProbe.isEnabled = false
      OnePickerPerfProbe.reset()
      OnePickerTunables.unregister()
    }

    let store = Store(initialState: makeState(model: nil)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let bridge = ComposerPlaygroundBridge()
    let hosted = try TestWindowHost(SessionView(store: store).environment(\.composerPlaygroundBridge, bridge))
    defer { hosted.close() }

    func run(_ seconds: TimeInterval) {
      let end = Date().addingTimeInterval(seconds)
      while Date() < end {
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.004))
        hosted.host.view.layoutIfNeeded()
      }
    }

    // Each frame steps the morph at 120 Hz and lets SwiftUI render it.
    func driveMorph() {
      guard let controller = OnePickerPerfProbe.controller else { return }
      for _ in 0..<240 {
        let action = controller.stepFrame(dt: 1.0 / 120.0)
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        hosted.host.view.layoutIfNeeded()
        if action == .stop { break }
      }
    }

    typealias Counts = (frames: Int, session: Int, composer: Int, panel: Int, catalog: Int, list: Int)
    func measure(_ step: () -> Void) -> Counts {
      OnePickerPerfProbe.reset()
      step()
      run(0.05)
      driveMorph()
      run(0.3)
      return (
        OnePickerPerfProbe.frames,
        OnePickerPerfProbe.sessionBodyEvaluations,
        OnePickerPerfProbe.composerEvaluations,
        OnePickerPerfProbe.panelEvaluations,
        OnePickerPerfProbe.catalogBuilds,
        OnePickerPerfProbe.listUpdates
      )
    }

    // Long enough for the catalog's prewarm (`OnePickerCatalogPrewarm`).
    run(1.0)
    OnePickerPerfProbe.isEnabled = true
    let open = measure { bridge.send(.setModelList(true)) }
    let close = measure { bridge.send(.setModelList(false)) }
    print("ONE_PICKER_PERF open=\(open) close=\(close) lastMiss=\(OnePickerPerfProbe.lastCatalogMiss)")

    for (name, counts) in [("open", open), ("close", close)] {
      #expect(counts.frames >= 12, "The \(name) morph ran on the display link: \(counts)")
      #expect(counts.session <= 6, "SessionView body per \(name): \(counts)")
      #expect(counts.composer <= 6, "Composer evaluations per \(name): \(counts)")
      #expect(counts.panel <= 3, "Panel content body per \(name), not per frame: \(counts)")
      // Prewarmed while shut, and the close freezes the rows already built.
      #expect(counts.catalog == 0, "Catalog builds per \(name): \(counts), last because of: \(OnePickerPerfProbe.lastCatalogMiss)")
      #expect(counts.list <= 4, "List updateUIView calls per \(name): \(counts)")
    }
  }

  @Test func rowGlyphsRenderOncePerParameterSet() {
    let scale = ModelLevelScale(variants: ["low", "medium", "high"])
    func arc(_ level: String?, contrast: Bool = false) -> UIImage {
      AnimatedLevelArc.templateImage(scale: scale, level: level, size: 15, displayScale: 3, increasedContrast: contrast)
    }
    #expect(arc("high") === arc("high"), "A level menu reuses its arc glyphs")
    #expect(arc("high") !== arc("low"))
    #expect(arc("high") !== arc("high", contrast: true))

    func mark(_ provider: String, size: CGFloat = 20) -> UIImage {
      OnePickerProviderMark.templateImage(providerID: provider, canonical: nil, size: size, displayScale: 3)
    }
    #expect(mark("some-unknown-provider") === mark("some-unknown-provider"), "Row marks reuse their render")
    #expect(mark("some-unknown-provider") !== mark("some-unknown-provider", size: 14))
  }
}
