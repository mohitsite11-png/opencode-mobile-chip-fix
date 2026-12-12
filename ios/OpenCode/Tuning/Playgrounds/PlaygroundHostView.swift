import ComposableArchitecture
import Dependencies
import Sharing
#if !APP_STORE
import ScrawlKit
#endif
import SwiftUI
import UIKit

/// Which tuning playground is active. Available in Debug builds and in
/// TestFlight builds while Developer Mode is on (`TuningAccess.isAvailable`).
nonisolated enum TuningPlayground: String, CaseIterable, Identifiable, Codable, Sendable {
  case transcript
  case sessionList
  case composer
  /// The motion roles on one screen (`MotionPlaygroundView`), no session.
  case motion

  var id: String { rawValue }

  var title: String {
    switch self {
    case .transcript: "Transcript"
    case .sessionList: "Session List"
    case .composer: "Composer"
    case .motion: "Motion"
    }
  }

  var symbol: String {
    switch self {
    case .transcript: "text.bubble"
    case .sessionList: "sidebar.left"
    case .composer: "slider.horizontal.below.rectangle"
    case .motion: "wind"
    }
  }

  var tuningContext: TuningContext {
    switch self {
    case .transcript: .transcriptPlayground
    case .sessionList: .sessionListPlayground
    case .composer: .composerPlayground
    case .motion: .motionPlayground
    }
  }

  init?(argument: String) {
    switch argument.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
    case "transcript": self = .transcript
    case "session-list", "sessionlist", "drawer": self = .sessionList
    case "composer": self = .composer
    case "motion": self = .motion
    default: return nil
    }
  }
}

nonisolated enum PlaygroundAppearance: String, CaseIterable, Identifiable, Sendable {
  case system, dark, light

  var id: String { rawValue }
  var title: String {
    switch self {
    case .system: "Auto"
    case .dark: "Dark"
    case .light: "Light"
    }
  }

  var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .dark: .dark
    case .light: .light
    }
  }
}

nonisolated enum PlaygroundTextSize: String, CaseIterable, Identifiable, Sendable {
  case standard, xxl, ax2

  var id: String { rawValue }
  var title: String {
    switch self {
    case .standard: "100%"
    case .xxl: "XXL"
    case .ax2: "AX2"
    }
  }

  var dynamicTypeSize: DynamicTypeSize? {
    switch self {
    case .standard: nil
    case .xxl: .xxxLarge
    case .ax2: .accessibility2
    }
  }
}

/// Full-screen host for the Transcript, Session List, and Composer playgrounds.
/// Renders the real `HomeView` and `SessionView` against an isolated in-memory
/// `PlaygroundSessionHost`, with a collapsible control deck (or clean-screen
/// "Controls on Mac" mode) for switching presets, states, slow motion, and live
/// arrival replays.
struct PlaygroundHostView: View {
  let playground: TuningPlayground
  let onSelectPlayground: (TuningPlayground) -> Void
  let onClose: () -> Void

  @Dependency(\.playgroundCommands) private var playgroundCommands
  @State private var host = PlaygroundSessionHost()
  @State private var timeScale: Double = AnimationTimeScale.shared.scale
  @State private var lastReplay: String?
  @State private var transcriptPreset: TranscriptPlaygroundPreset = .allRows
  @State private var drawerConfig = PlaygroundFixtureEngine.DrawerConfiguration()
  @State private var composerCategory: ComposerPlaygroundState.Category = .composer
  @State private var composerState: ComposerPlaygroundState = .empty
  @State private var appearance: PlaygroundAppearance = .system
  @State private var textSize: PlaygroundTextSize = .standard
  @State private var reduceMotionOverride = false
  @State private var motionJumpCount = 0
  @State private var motionFrameCount = 0
  @State private var detectedJumps: [MotionWatchEvent] = []
  @State private var scenarioTask: Task<Void, Never>?
  @State private var floatingCallTask: Task<Void, Never>?
  @State private var loopTask: Task<Void, Never>?
  @State private var loopingAction: String?

  var body: some View {
    let commandGen = playgroundCommands.commandGeneration
    let _ = host.engine.isReplaying
    hostedAppView
    .id(playground == .sessionList ? "drawer-\(drawerConfig.preset.rawValue)" : "session")
    .environment(\.isTuningPlayground, true)
    // The real screens inside stay quiet (`screenName`); the playground names itself.
#if !APP_STORE
    .scrawlScreen("Playground › \(playground.title)")
    .scrawlContext("playground", playground.rawValue)
#endif
    .environment(\.composerPlaygroundBridge, host.bridge)
    .environment(\.playgroundPhotoLibrary, host.dependencies.photoLibrary)
    .preferredColorScheme(appearance.colorScheme)
    .background { if TuningPerf.enabled { TuningPresetRenderProbe() } }
    .modifier(OptionalDynamicTypeModifier(size: textSize.dynamicTypeSize))
    .transformEnvironment(\._accessibilityReduceMotion) { value in
      if reduceMotionOverride { value = true }
    }
    .onAppear {
      TranscriptMotionTrace.shared.setPlaygroundWatch(host.motionWatch)
      motionJumpCount = 0
      motionFrameCount = 0
      detectedJumps = []
      timeScale = AnimationTimeScale.shared.scale
      activatePlayground(playground, isInitial: true)
      drainRemoteCommands()
      syncPlaygroundStatus()
    }
    .onChange(of: commandGen) { _, _ in
      drainRemoteCommands()
    }
    .onReceive(NotificationCenter.default.publisher(for: PlaygroundCommandCenter.didEnqueue, object: playgroundCommands)) { _ in
      drainRemoteCommands()
    }
    .onReceive(NotificationCenter.default.publisher(for: MotionWatch.didChange)) { _ in
      refreshMotionWatchState()
    }
    .onReceive(NotificationCenter.default.publisher(for: PlaygroundFixtureEngine.replayDidChange)) { _ in
      refreshMotionWatchState()
      syncPlaygroundStatus()
    }
    .onChange(of: host.engine.isReplaying) { _, _ in
      refreshMotionWatchState()
      syncPlaygroundStatus()
    }
    .onChange(of: playground) { _, next in
      activatePlayground(next, isInitial: false)
      drainRemoteCommands()
      syncPlaygroundStatus()
    }
    .onDisappear {
      scenarioTask?.cancel()
      scenarioTask = nil
      loopTask?.cancel()
      loopTask = nil
      loopingAction = nil
      floatingCallTask?.cancel()
      #if DEBUG
      _ = MotionXRay.shared.stop(emitToServer: false)
      #endif
      FloatingCallCenter.shared.scene = nil
      host.shutdown()
      OnePickerTunables.register()
      TuningStore.shared.setJumps([])
    }
    .accessibilityIdentifier("playground-host-\(playground.rawValue)")
  }

  private var hostedAppView: some View {
    withDependencies {
      $0 = host.dependencies
    } operation: {
      HomeView(
        store: host.store,
        initiallyOpenDrawer: playground == .sessionList && drawerConfig.preset != .catchUp
      )
      .environment(\.raiseToEar, host.dependencies.raiseToEar)
    }
  }

  private func registerAllPlaygroundTunables() {
    LaunchTunables.register()
    DrawerTunables.register()
    CatchUpTunables.register()
    HeaderBlurTunables.register()
    ComposerTunables.register()
    ComposerMorphTunables.register()
    OnePickerTunables.register()
    ComposerMorphTunables.registerPlusMenuSheet()
    TranscriptTunables.register()
    FloatingCallTunables.register()
  }

  private var currentPresetName: String {
    switch playground {
    case .transcript: transcriptPreset.rawValue
    case .sessionList: drawerConfig.preset.rawValue
    case .composer: composerState.rawValue
    case .motion: ""
    }
  }

  private func updateReplayContext(action: String) {
    lastReplay = action
    host.motionWatch.replayContext = PlaygroundReplayContext(
      playground: playground.rawValue,
      preset: currentPresetName,
      action: action,
      timeScale: timeScale
    )
  }

  private func refreshMotionWatchState() {
    let snapshot = host.motionWatch.snapshot()
    detectedJumps = snapshot
    motionJumpCount = snapshot.count
    motionFrameCount = TranscriptMotionTrace.shared.playgroundFrameCount
    TuningStore.shared.setJumps(snapshot)
    syncPlaygroundStatus()
  }

  private func syncPlaygroundStatus() {
    let status = PlaygroundStatus(
      active: playground,
      controlsOnMac: playgroundCommands.controlsOnMac,
      timeScale: timeScale,
      eventSpeed: host.engine.eventSpeed,
      isReplaying: host.engine.isReplaying,
      lastReplay: lastReplay,
      transcriptPreset: transcriptPreset.rawValue,
      drawer: .init(
        preset: drawerConfig.preset.rawValue,
        shortcuts: drawerConfig.shortcuts.rawValue,
        sections: drawerConfig.sections.rawValue,
        longTitles: drawerConfig.longTitles,
        includesMuted: drawerConfig.includesMuted,
        showsDeletionError: drawerConfig.showsDeletionError
      ),
      composerCategory: composerCategory.rawValue,
      composerState: composerState.rawValue,
      appearance: appearance.rawValue,
      textSize: textSize.rawValue,
      reduceMotion: reduceMotionOverride,
      usesNewModelPicker: true,
      frameCount: motionFrameCount,
      jumpCount: motionJumpCount
    )
    TuningStore.shared.setPlaygroundStatus(status)
  }

  private func activatePlayground(_ target: TuningPlayground, isInitial: Bool) {
    registerAllPlaygroundTunables()
    let context: TuningContext = if target == .sessionList && drawerConfig.preset == .catchUp {
      .catchUpPlayground
    } else {
      target.tuningContext
    }
    TuningStore.shared.setPlaygroundContext(context, token: host.token)
    switch target {
    case .transcript:
      if !isInitial {
        host.reconfigureForTranscript(transcriptPreset)
      }
      updateReplayContext(action: "preset:\(transcriptPreset.rawValue)")
    case .sessionList:
      host.reconfigureForDrawer(drawerConfig)
      updateReplayContext(action: "drawer:\(drawerConfig.preset.rawValue)")
    case .composer:
      host.reconfigureForTranscript(.streaming)
      host.applyComposerState(composerState)
      updateReplayContext(action: "state:\(composerState.rawValue)")
    case .motion:
      break
    }
    refreshMotionWatchState()
  }

  private func setTimeScale(_ scale: Double) {
    timeScale = AnimationTimeScale.shared.setScale(scale)
    if var ctx = host.motionWatch.replayContext {
      ctx.timeScale = timeScale
      host.motionWatch.replayContext = ctx
    }
    syncPlaygroundStatus()
  }

  private func clearJumps() {
    TranscriptMotionTrace.shared.resetPlaygroundCount()
    motionJumpCount = 0
    motionFrameCount = 0
    detectedJumps = []
    TuningStore.shared.setJumps([])
    syncPlaygroundStatus()
  }

  private func runReplayAction(_ action: String, restoringPreset preset: String? = nil) {
    if let preset {
      if playground == .transcript, let tp = TranscriptPlaygroundPreset(rawValue: preset) {
        transcriptPreset = tp
        host.reconfigureForTranscript(tp)
      } else if playground == .sessionList, let dp = SessionListPlaygroundPreset(rawValue: preset) {
        drawerConfig.preset = dp
        host.reconfigureForDrawer(drawerConfig)
      } else if playground == .composer, let cs = ComposerPlaygroundState(rawValue: preset) {
        composerState = cs
        composerCategory = cs.category
        host.applyComposerState(cs)
      }
    }
    updateReplayContext(action: action)
    switch action {
    case "stream":
      host.engine.playStreamReply(in: host.store)
    case "promote":
      host.engine.playSteerAndPromote(in: host.store)
    case "tools":
      host.engine.playToolBurst(in: host.store)
    case "send":
      if playground == .composer {
        composerCategory = .composer
        host.engine.playSendSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies) { step in
          composerState = step
          syncPlaygroundStatus()
        }
      } else {
        host.bridge.send(.sendSample("Testing composer send flight into the transcript"))
      }
    case "launchBloom":
      host.engine.playLaunchBloom(
        bridge: host.bridge,
        reducedMotion: reduceMotionOverride ? true : nil,
        colorScheme: appearance.colorScheme
      )
    case "drawer":
      host.engine.playDrawerSequence(bridge: host.bridge)
    case "plusMenu", "plusPhotos", "modelSheet":
      guard playground == .composer else {
        onSelectPlayground(.composer)
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(400))
          playgroundCommands.enqueue(PlaygroundCommand(action: "replay", value: action))
        }
        return
      }
      composerCategory = .panels
      let onStep: (ComposerPlaygroundState) -> Void = { step in
        composerState = step
        syncPlaygroundStatus()
      }
      if action == "plusMenu" {
        host.engine.playPlusMenuSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies, onStateChanged: onStep)
      } else if action == "modelSheet" {
        host.engine.playModelSheetSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies, onStateChanged: onStep)
      } else {
        host.engine.playPlusPhotosSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies, onStateChanged: onStep)
      }
    case "disclosures":
      host.bridge.send(.toggleDisclosures)
    case "jump":
      host.bridge.send(.jumpToLatest)
    case "new":
      host.engine.showNewMessagesDivider(in: host.store)
    case "permission":
      host.engine.setDockedRequest(.permission, in: host.store)
    case "question":
      host.engine.setDockedRequest(.question, in: host.store)
    case "floatingCall":
      startFloatingCall()
    case "floatIdle", "floatListening", "floatAgent", "floatBoth", "floatTool", "floatRequest", "floatLive":
      let scene: FloatingCallScene? = switch action {
      case "floatIdle": .idle
      case "floatListening": .listening
      case "floatAgent": .agentSpeaking
      case "floatBoth": .bothSpeaking
      case "floatTool": .thinking
      case "floatRequest": .needsInput
      default: nil
      }
      withFloatingCall { FloatingCallCenter.shared.scene = scene }
    case "floatExpand":
      withFloatingCall {
        FloatingCallCenter.shared.requestPanel(true)
        try? await Task.sleep(for: .seconds(3))
        FloatingCallCenter.shared.requestPanel(false)
      }
    case "title":
      TitleLoadingReplay.shared.play()
    case "call":
      floatingCallTask?.cancel()
      FloatingCallCenter.shared.scene = nil
      composerCategory = .voice
      host.engine.playVoiceCallSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies) { step in
        composerState = step
        syncPlaygroundStatus()
      }
    case "picker", "level":
      guard playground == .composer else {
        // Played once the Composer playground is up.
        onSelectPlayground(.composer)
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(400))
          playgroundCommands.enqueue(PlaygroundCommand(action: "replay", value: action))
        }
        return
      }
      composerCategory = .panels
      let onStep: (ComposerPlaygroundState) -> Void = { step in
        composerState = step
        syncPlaygroundStatus()
      }
      if action == "picker" {
        host.engine.playModelPickerSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies, onStateChanged: onStep)
      } else {
        host.engine.playLevelSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies, onStateChanged: onStep)
      }
    case "autocomplete":
      guard playground == .composer else {
        onSelectPlayground(.composer)
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(400))
          playgroundCommands.enqueue(PlaygroundCommand(action: "replay", value: action))
        }
        return
      }
      composerCategory = .composer
      host.engine.playAutocompleteSearchSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies) { step in
        composerState = step
        syncPlaygroundStatus()
      }
    case "dictation":
      composerCategory = .dictation
      host.engine.playDictationSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies) { step in
        composerState = step
        syncPlaygroundStatus()
      }
    default:
      if action.hasPrefix("state:"), let cs = ComposerPlaygroundState(rawValue: String(action.dropFirst("state:".count))) {
        composerState = cs
        composerCategory = cs.category
        host.applyComposerState(cs)
      } else if let cs = ComposerPlaygroundState(rawValue: action) {
        composerState = cs
        composerCategory = cs.category
        host.applyComposerState(cs)
      }
    }
    syncPlaygroundStatus()
  }

  /// Start Floating Call: the empty composer, then a real call from its phone button (the scripted
  /// lab call: you speak, the agent answers), breaking out into the orb; its
  /// panel opens after a few seconds and folds back.
  /// Runs `scene` on the floating call, starting one first when none is up.
  private func withFloatingCall(_ scene: @escaping @MainActor () async -> Void) {
    if host.store.sessionDetail?.voice != nil {
      floatingCallTask?.cancel()
      floatingCallTask = Task { @MainActor in await scene() }
      return
    }
    startFloatingCall(showsPanel: false)
    let started = floatingCallTask
    floatingCallTask = Task { @MainActor in
      await started?.value
      try? await Task.sleep(for: .seconds(2.2))
      guard !Task.isCancelled else { return }
      await scene()
    }
  }

  private func startFloatingCall(showsPanel: Bool = true) {
    floatingCallTask?.cancel()
    host.engine.cancelTasks()
    FloatingCallCenter.shared.scene = nil
    composerCategory = .composer
    composerState = .empty
    host.applyComposerState(.empty)
    floatingCallTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(900))
      guard !Task.isCancelled else { return }
      // As a tap on the drawer's Call button would: out of it, while the
      // drawer is open; otherwise the call appears where it rests.
      FloatingCallCenter.shared.breakoutFrom = FloatingCallCenter.shared.landingButton
      withDependencies { $0 = host.dependencies } operation: {
        host.store.send(.sessionDetail(.presented(.voiceTapped)))
      }
      guard showsPanel else { return }
      try? await Task.sleep(for: .seconds(7))
      guard !Task.isCancelled else { return }
      FloatingCallCenter.shared.requestPanel(true)
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled else { return }
      FloatingCallCenter.shared.requestPanel(false)
    }
  }

  private func drainRemoteCommands() {
    let commands = playgroundCommands.drain()
    guard !commands.isEmpty else { return }
    for command in commands {
      applyRemoteCommand(command)
    }
    syncPlaygroundStatus()
  }

  private func applyRemoteCommand(_ command: PlaygroundCommand) {
    switch command.action {
    case "select":
      if let raw = command.value, let target = TuningPlayground(rawValue: raw) ?? TuningPlayground(argument: raw) {
        if target != playground { onSelectPlayground(target) }
      } else {
        onClose()
      }
    case "transcriptPreset":
      guard let raw = command.value, let preset = TranscriptPlaygroundPreset(rawValue: raw) else { return }
      transcriptPreset = preset
      host.reconfigureForTranscript(preset)
      updateReplayContext(action: "preset:\(preset.rawValue)")
      refreshMotionWatchState()
    case "drawerPreset":
      guard let raw = command.value, let preset = SessionListPlaygroundPreset(rawValue: raw) else { return }
      drawerConfig.preset = preset
      TuningStore.shared.setPlaygroundContext(
        preset == .catchUp ? .catchUpPlayground : .sessionListPlayground,
        token: host.token
      )
      host.reconfigureForDrawer(drawerConfig)
      updateReplayContext(action: "drawer:\(preset.rawValue)")
      refreshMotionWatchState()
    case "drawerToggle":
      guard let key = command.key else { return }
      switch key {
      case "shortcuts":
        if let val = command.value, let mode = DrawerShortcutsMode(rawValue: val) { drawerConfig.shortcuts = mode }
      case "sections":
        if let val = command.value, let mode = DrawerSectionsMode(rawValue: val) { drawerConfig.sections = mode }
      case "longTitles":
        drawerConfig.longTitles = command.flag ?? !drawerConfig.longTitles
      case "includesMuted":
        drawerConfig.includesMuted = command.flag ?? !drawerConfig.includesMuted
      case "showsDeletionError":
        drawerConfig.showsDeletionError = command.flag ?? !drawerConfig.showsDeletionError
      default:
        return
      }
      host.reconfigureForDrawer(drawerConfig)
    case "composerCategory":
      guard let raw = command.value, let cat = ComposerPlaygroundState.Category(rawValue: raw) else { return }
      composerCategory = cat
      if let first = ComposerPlaygroundState.allCases.first(where: { $0.category == cat }) {
        composerState = first
        updateReplayContext(action: "state:\(first.rawValue)")
        host.applyComposerState(first)
      }
    case "composerState":
      guard let raw = command.value, let state = ComposerPlaygroundState(rawValue: raw) else { return }
      composerCategory = state.category
      composerState = state
      updateReplayContext(action: "state:\(state.rawValue)")
      host.applyComposerState(state)
    case "replay":
      guard let action = command.value else { return }
      if let activeLoop = loopingAction, activeLoop != action {
        setLooping(action: nil, enabled: false)
      }
      runReplayAction(action, restoringPreset: command.key)
    case "loop":
      let enabled = command.flag ?? (command.value != nil && command.value != "")
      setLooping(action: command.value, enabled: enabled, restoringPreset: command.key)
    case "eventSpeed":
      guard let speed = command.number else { return }
      host.engine.eventSpeed = min(max(speed, 0.1), 4.0)
    case "timeScale":
      guard let scale = command.number else { return }
      setTimeScale(scale)
    case "controlsOnMac":
      let next = command.flag ?? (command.value == "true" || command.value == "1")
      playgroundCommands.controlsOnMac = next
    case "environment":
      guard let key = command.key else { return }
      switch key {
      case "appearance":
        if let val = command.value, let mode = PlaygroundAppearance(rawValue: val) { appearance = mode }
      case "textSize":
        if let val = command.value, let size = PlaygroundTextSize(rawValue: val) { textSize = size }
      case "reduceMotion":
        reduceMotionOverride = command.flag ?? !reduceMotionOverride
      default:
        break
      }
    case "clearJumps":
      clearJumps()
    case "syntheticJump":
      updateReplayContext(action: command.value ?? "promote")
      let f1 = MotionFrame(
        launch: "pg", index: 1, sequence: 1, elapsed: 1, wall: 1_000,
        offset: 120, insetTop: 80, insetBottom: 90, contentHeight: 900, height: 956,
        cardX: 0, width: 440, gesture: false, motions: ["promotion"], phase: "live",
        reduceMotion: false, timeScale: timeScale, session: PlaygroundFixtureEngine.rootSessionID,
        rows: [.init(id: "msg_pg_stream_steer_1", y: 320, h: 52, alpha: 1, kind: "user", animated: false)],
        events: [.init(name: "apply", inserted: ["msg_pg_stream_steer_1"], order: ["msg_pg_stream_steer_1"], isInitial: true)]
      )
      let f2 = MotionFrame(
        launch: "pg", index: 2, sequence: 2, elapsed: 1, wall: 1_016,
        offset: 120, insetTop: 80, insetBottom: 90, contentHeight: 900, height: 956,
        cardX: 0, width: 440, gesture: false, motions: ["promotion"], phase: "live",
        reduceMotion: false, timeScale: timeScale, session: PlaygroundFixtureEngine.rootSessionID,
        rows: [.init(id: "msg_pg_stream_steer_1", y: 284, h: 52, alpha: 1, kind: "user", animated: false)],
        events: []
      )
      host.motionWatch.ingest(f1, forcedActive: true)
      host.motionWatch.ingest(f2, forcedActive: true)
      refreshMotionWatchState()
    case "runScenario":
      guard let scenario = command.scenario else { return }
      runScenario(scenario, loop: command.flag == true)
    case "stopScenario":
      scenarioTask?.cancel()
      scenarioTask = nil
      setLooping(action: nil, enabled: false)
      host.engine.cancelTasks()
      _ = TranscriptMotionTrace.shared.endCapture()
      #if DEBUG
      _ = MotionXRay.shared.stop(emitToServer: true)
      #endif
      syncPlaygroundStatus()
    case "startXRay":
      #if DEBUG
      if let scale = command.number {
        setTimeScale(scale)
      }
      let actionName = command.value ?? lastReplay ?? "manual"
      let title = command.key ?? "Motion X-Ray: \(actionName)"
      MotionXRay.shared.start(title: title, action: actionName, playground: playground.rawValue)
      #endif
    case "stopXRay":
      #if DEBUG
      _ = MotionXRay.shared.stop(emitToServer: true)
      #endif
    case "runXRay":
      #if DEBUG
      let actionName = command.value ?? "plusPhotos"
      let title = command.key ?? "Motion X-Ray: \(actionName)"
      scenarioTask?.cancel()
      setLooping(action: nil, enabled: false)
      if let scale = command.number {
        setTimeScale(scale)
      }
      scenarioTask = Task { @MainActor in
        let composerActions: Set<String> = ["plusPhotos", "plusMenu", "modelSheet", "picker", "level", "dictation", "send", "call", "floatingCall", "autocomplete"]
        let transcriptActions: Set<String> = ["stream", "promote", "tools", "disclosures", "jump"]
        if composerActions.contains(actionName), playground != .composer {
          onSelectPlayground(.composer)
          try? await Task.sleep(for: .milliseconds(350))
        } else if transcriptActions.contains(actionName), playground != .transcript {
          onSelectPlayground(.transcript)
          try? await Task.sleep(for: .milliseconds(350))
        }
        guard !Task.isCancelled else { return }
        MotionXRay.shared.start(title: title, action: actionName, playground: playground.rawValue)
        runReplayAction(actionName)
        try? await Task.sleep(for: .milliseconds(120))
        while !Task.isCancelled, host.engine.isReplaying {
          try? await Task.sleep(for: .milliseconds(40))
        }
        let settleMs = 650.0 / max(0.1, min(1.0, timeScale))
        try? await Task.sleep(for: .milliseconds(settleMs))
        _ = MotionXRay.shared.stop(emitToServer: true)
        syncPlaygroundStatus()
      }
      #endif
    default:
      break
    }
  }

  private func setLooping(action: String?, enabled: Bool, restoringPreset preset: String? = nil) {
    loopTask?.cancel()
    loopTask = nil
    guard enabled, let action, !action.isEmpty else {
      loopingAction = nil
      return
    }
    loopingAction = action
    loopTask = Task { @MainActor in
      while !Task.isCancelled, loopingAction == action {
        if !host.engine.isReplaying {
          runReplayAction(action, restoringPreset: preset)
          try? await Task.sleep(for: .milliseconds(80))
        }
        while !Task.isCancelled, host.engine.isReplaying {
          try? await Task.sleep(for: .milliseconds(40))
        }
        guard !Task.isCancelled, loopingAction == action else { return }
        let settleMs = 450.0 / max(0.25, min(1.0, timeScale))
        try? await Task.sleep(for: .milliseconds(settleMs))
      }
    }
  }

  private func runScenario(_ scenario: PlaygroundScenario, loop: Bool) {
    scenarioTask?.cancel()
    if scenario.playground != playground {
      onSelectPlayground(scenario.playground)
    }
    scenarioTask = Task { @MainActor in
      repeat {
        guard !Task.isCancelled else { return }
        host.engine.beginSeededScenario(seed: scenario.seed)
        if let tunables = scenario.tunables {
          for (key, value) in tunables.sorted(by: { $0.key < $1.key }) {
            TuningStore.shared.set(key, to: value)
          }
        }
        if let scale = scenario.timeScale {
          setTimeScale(scale)
        }
        if let speed = scenario.eventSpeed {
          host.engine.eventSpeed = speed
        }
        // Reset initial scene deterministically from `scenario.initialPreset` and `scenario.seed`.
        switch scenario.playground {
        case .transcript:
          let preset = TranscriptPlaygroundPreset(rawValue: scenario.initialPreset) ?? .streaming
          transcriptPreset = preset
          host.reconfigureForTranscript(preset)
        case .sessionList:
          let preset = SessionListPlaygroundPreset(rawValue: scenario.initialPreset) ?? .richMix
          drawerConfig = .init(preset: preset)
          host.reconfigureForDrawer(drawerConfig)
        case .composer:
          let state = ComposerPlaygroundState(rawValue: scenario.initialPreset) ?? .empty
          composerCategory = state.category
          composerState = state
          host.reconfigureForTranscript(.streaming)
          host.applyComposerState(state)
        case .motion:
          break
        }
        clearJumps()
        updateReplayContext(action: "scenario:\(scenario.id)")
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }

        TranscriptMotionTrace.shared.beginCapture()
        let orderedSteps = scenario.steps.sorted { $0.atMs < $1.atMs }
        var elapsedMs = 0
        for step in orderedSteps {
          let waitMs = max(0, step.atMs - elapsedMs)
          if waitMs > 0 {
            let scaledWait = Double(waitMs) / max(0.1, min(1.0, timeScale))
            try? await Task.sleep(for: .milliseconds(scaledWait))
          }
          guard !Task.isCancelled else {
            _ = TranscriptMotionTrace.shared.endCapture()
            return
          }
          elapsedMs = max(elapsedMs, step.atMs)
          switch step.action {
          case "transcriptPreset", "drawerPreset", "drawerToggle", "composerState", "environment":
            applyRemoteCommand(
              PlaygroundCommand(
                action: step.action,
                value: step.value,
                key: step.key,
                flag: step.flag
              )
            )
          default:
            runReplayAction(step.action, restoringPreset: step.key)
          }
        }
        let tailMs = max(250, scenario.durationMs - elapsedMs)
        let scaledTail = Double(tailMs) / max(0.1, min(1.0, timeScale))
        try? await Task.sleep(for: .milliseconds(scaledTail))
        guard !Task.isCancelled else {
          _ = TranscriptMotionTrace.shared.endCapture()
          return
        }

        let frames = TranscriptMotionTrace.shared.endCapture()
        refreshMotionWatchState()
        let captureID = commandCaptureID(for: scenario)
        let capture = MotionCaptureWire(
          id: captureID,
          scenarioID: scenario.id,
          title: scenario.title,
          playground: scenario.playground.rawValue,
          seed: scenario.seed,
          appBuild: TuningStore.shared.appBuild,
          device: UIDevice.current.name,
          timeScale: timeScale,
          values: TuningStore.shared.overrides,
          frames: frames,
          jumps: host.motionWatch.snapshot()
        )
        TuningStore.shared.emitCapture(capture)
      } while loop && !Task.isCancelled
    }
  }

  private func commandCaptureID(for scenario: PlaygroundScenario) -> String {
    let stamp = Int(Date.now.timeIntervalSince1970 * 1000)
    return "cap_\(scenario.id)_\(stamp)"
  }

}

private struct TuningPresetRenderProbe: View {
  var body: some View {
    let revision = TuningStore.shared.revision
    let _ = TuningPerf.rendered(revision)
    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
  }
}

private struct OptionalDynamicTypeModifier: ViewModifier {
  let size: DynamicTypeSize?

  @ViewBuilder
  func body(content: Content) -> some View {
    if let size {
      content.dynamicTypeSize(size)
    } else {
      content
    }
  }
}

/// The active playground: Motion on its own screen, the others in the
/// session host.
struct TuningPlaygroundView: View {
  let playground: TuningPlayground
  let onSelectPlayground: (TuningPlayground) -> Void
  let onClose: () -> Void

  var body: some View {
    if playground == .motion {
      MotionPlaygroundView()
    } else {
      PlaygroundHostView(playground: playground, onSelectPlayground: onSelectPlayground, onClose: onClose)
    }
  }
}
