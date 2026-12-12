import ComposableArchitecture
import Foundation
import Observation
import Sharing
import Synchronization
import SwiftUI
import UIKit

@MainActor
extension PlaygroundFixtureEngine {
  // MARK: - Composer Playground States & Scripted Lifecycles

  func applyComposerState(
    _ targetState: ComposerPlaygroundState,
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    cancelsReplay: Bool = true
  ) {
    if cancelsReplay {
      cancelTasks()
    } else {
      cancelAudioAndPanelTasks()
    }

    // Ensure a clean base session is open unless needed otherwise
    if store.sessionDetail == nil {
      loadTranscriptPreset(.allRows)
    }

    // Reset overlays and requests first
    #if DEBUG
    MotionXRay.shared.beginApplyingComposerState(targetState)
    defer { MotionXRay.shared.endApplyingComposerState(targetState) }
    #endif
    bridge.send(.setAttachmentMenu(.closed))
    bridge.send(.setModelList(false))
    bridge.send(.setLevelPanel(false))
    bridge.send(.setBackgroundWorkPanel(false))
    setDockedRequest(.none, in: store)

    guard var detail = store.sessionDetail else { return }
    detail.voice = nil
    detail.dictationHold = nil
    detail.dictationPhase = .idle
    detail.dictationBase = ""
    detail.dictationError = nil
    detail.pendingAttachments = []
    detail.pendingFiles = []
    detail.pendingLocation = nil
    detail.isLocating = false
    detail.isExternallyActive = false
    detail.isAwaitingReply = false
    detail.isInterrupting = false
    detail.activeFamilySessionIDs = []
    detail.shells = []
    detail.queuedInputs = []
    detail.draft = ""
    if detail.session == nil {
      detail.session = sessions.first ?? OpenCodeSession(
        id: Self.rootSessionID,
        title: "Composer Playground",
        projectID: Self.projects[0].id,
        directory: Self.directory,
        updatedAt: .now,
        model: Self.defaultModelRef
      )
    }
    let sessionID = detail.session!.id
    detail.familyRootID = sessionID
    detail.models = Self.modelCatalog.models
    detail.currentModel = Self.defaultModelRef

    switch targetState {
    case .empty:
      bridge.send(.setFocus(false))

    case .typingOneLine:
      detail.draft = "Dial in the composer bar height and side margins"
      bridge.send(.setFocus(false))

    case .multiLine:
      detail.draft = """
      Line 1: We should have a configurator where I can play with the scale and sizing.
      Line 2: Compare 1 Today (56 pt bar, 20 pt side margin) with 2 Compact (46 pt bar, 38 pt margin).
      Line 3: Keep every button’s hit target at least 44 × 44 pt.
      Line 4: Check the model and thinking-level row spacing below.
      """
      bridge.send(.setFocus(false))

    case .attachments:
      let image = OpenCodeOutgoingAttachment(
        data: Self.fixturePNG(index: 0, width: 320, height: 240),
        mime: "image/png",
        name: "composer-reference.png"
      )
      let longPaste = (1...18).map { "  static let knob\($0) = Tunable<CGFloat>(\"composer.knob.\($0)\", default: \($0 * 2))" }.joined(separator: "\n")
      let pasted = PastedText.attachment(longPaste)
      detail.pendingAttachments = [image, pasted]
      detail.draft = "Attached the reference screenshot and the tunable declarations."
      bridge.send(.setFocus(false))

    case .withPills:
      detail.shells = [
        OpenCodeShell(id: "sh_pg_1", command: "bun scripts/tune-server.ts", sessionID: sessionID, isListed: true, status: .running, startedAt: .now.addingTimeInterval(-180)),
        OpenCodeShell(id: "sh_pg_2", command: "bun run test --watch", sessionID: sessionID, isListed: true, status: .running, startedAt: .now.addingTimeInterval(-60)),
      ]
      detail.familySessions = [
        detail.session!,
        OpenCodeSession(id: Self.childSessionID, title: "Audit composer layout", projectID: Self.projects[0].id, directory: Self.directory, updatedAt: .now, parentID: sessionID, agent: "explore"),
      ]
      detail.activeFamilySessionIDs = [Self.childSessionID]
      detail.queuedInputs = [
        OpenCodePendingInput(id: "msg_pg_q1", text: "Verify Compact preset on 440 pt width", delivery: .queue),
        OpenCodePendingInput(id: "msg_pg_q2", text: "Check Dynamic Type AX2 scaling", delivery: .queue),
      ]
      bridge.send(.setFocus(false))

    case .runningStop:
      detail.isExternallyActive = true
      bridge.send(.setFocus(false))

    case .keyboardUp:
      detail.draft = "Focused composer above the keyboard"
      bridge.send(.setFocus(true))

    case .dictationHold:
      detail.dictationPhase = .recording
      detail.dictationHold = .init(text: "", isLocked: false, armed: nil)
      bridge.send(.setFocus(false))
      bridge.send(.setHoldGuides(true))
      startDictationLevelAnimation()

    case .dictationLocked:
      detail.dictationPhase = .recording
      let baseText = "We should have a configurator where I can play with the scale and sizing of the bottom composer"
      detail.dictationHold = .init(text: baseText, isLocked: true, armed: .lock)
      detail.draft = baseText
      bridge.send(.setFocus(false))
      startDictationLevelAnimation(streamingInto: store)

    case .dictationCancelArmed:
      detail.dictationPhase = .recording
      detail.dictationHold = .init(text: "", isLocked: false, armed: .cancel)
      bridge.send(.setFocus(false))
      bridge.send(.setHoldGuides(true))
      DictationLevels.shared.set(0.35)

    case .dictationFinishing:
      detail.dictationPhase = .finishing(send: nil)
      let finishingText = "Finishing transcription into the composer draft…"
      detail.dictationHold = .init(text: finishingText, isLocked: true, armed: .lock)
      detail.draft = finishingText
      bridge.send(.setFocus(false))
      DictationLevels.shared.set(0)

    case .callConnecting:
      configureCall(&detail, phase: .connecting)

    case .callIdle:
      configureCall(&detail, connectedSecondsAgo: 42)
      VoiceAudioLevels.shared.setLevels(user: 0.02, assistant: 0.02)

    case .callYouSpeaking:
      configureCall(&detail, connectedSecondsAgo: 64)
      startVoiceLevelAnimation(userSpeaking: true, agentSpeaking: false)

    case .callAgentSpeaking:
      configureCall(&detail, connectedSecondsAgo: 88) { $0.isAssistantSpeaking = true }
      startVoiceLevelAnimation(userSpeaking: false, agentSpeaking: true)

    case .callBothSpeaking:
      configureCall(&detail, connectedSecondsAgo: 105) { $0.isAssistantSpeaking = true }
      startVoiceLevelAnimation(userSpeaking: true, agentSpeaking: true)

    case .callMuted:
      configureCall(&detail, connectedSecondsAgo: 120) { $0.isMuted = true }
      startVoiceLevelAnimation(userSpeaking: false, agentSpeaking: true)

    case .callReconnecting:
      configureCall(&detail, connectedSecondsAgo: 140) { $0.isReconnecting = true }

    case .callCaptions:
      configureCall(&detail, connectedSecondsAgo: 151) { voice in
        voice.captions = [
          .init(id: "cap_u1", role: .user, text: "Can we make the bottom composer more compact, like 46 points tall?"),
          .init(id: "cap_a1", role: .assistant, text: "Sure — I’ve added the Compact preset with a 46 pt bar height, 38 pt side margin, and 32 pt trailing circle."),
          .init(id: "cap_u2", role: .user, text: "Keep the touch targets at 44 points though."),
        ]
        voice.liveAssistantItemID = "cap_a2"
        voice.liveAssistantText = "Every button keeps a 44 by 44 point hit target while its visual circle scales independently."
      }
      startVoiceLevelAnimation(userSpeaking: false, agentSpeaking: true, streamingCaptionsInto: store)

    case .callNeedsInput:
      configureCall(&detail, connectedSecondsAgo: 95) { $0.targetNeedsInput = true }
      VoiceAudioLevels.shared.setLevels(user: 0.04, assistant: 0.04)

    case .callEnded:
      configureCall(&detail, phase: .dropped)

    case .callFailed:
      configureCall(&detail, phase: .failed("Couldn’t connect to the voice service. Check your connection and try again."))

    case .permissionDock:
      store.send(.playgroundSetSessionDetail(detail))
      setDockedRequest(.permission, in: store)
      return

    case .questionDock:
      store.send(.playgroundSetSessionDetail(detail))
      setDockedRequest(.question, in: store)
      return

    case .modelList:
      detail.draft = "Opening the model list out of the composer’s glass"
      store.send(.playgroundSetSessionDetail(detail))
      scheduleBridgeCommand(.setModelList(true), on: bridge)
      return

    case .levelPickerBars:
      detail.draft = "Scrubbing thinking effort on the bar panel"
      store.send(.playgroundSetSessionDetail(detail))
      scheduleBridgeCommand(.setLevelPanel(true), on: bridge)
      return

    case .levelPickerPill:
      detail.draft = "Scrubbing thinking effort on the stretch pill track"
      store.send(.playgroundSetSessionDetail(detail))
      scheduleBridgeCommand(.setLevelPanel(true), on: bridge)
      return

    case .attachmentMenu:
      store.send(.playgroundSetSessionDetail(detail))
      scheduleBridgeCommand(.setAttachmentMenu(.menu), on: bridge)
      return

    case .photoCard:
      store.send(.playgroundSetSessionDetail(detail))
      scheduleBridgeCommand(.setAttachmentMenu(.photos), on: bridge)
      return
    }

    store.send(.playgroundSetSessionDetail(detail))
  }

  func scheduleBridgeCommand(_ command: ComposerPlaygroundBridge.Command, on bridge: ComposerPlaygroundBridge) {
    panelTask?.cancel()
    panelTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(50))
      guard !Task.isCancelled else { return }
      bridge.send(command)
    }
  }

  /// Plays the full Voice Call lifecycle sequence automatically:
  /// Connecting -> Connected Idle -> You Speaking -> Agent Speaking (with captions) -> Both -> Ended.
  func playVoiceCallSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    playComposerSequence(
      [
        (.callConnecting, 1_100),
        (.callIdle, 900),
        (.callYouSpeaking, 1_800),
        (.callAgentSpeaking, 1_800),
        (.callCaptions, 2_600),
        (.callBothSpeaking, 1_500),
        (.callEnded, 1_200),
      ],
      in: store,
      bridge: bridge,
      dependencies: dependencies,
      onStateChanged: onStateChanged
    )
  }

  /// Plays the full Dictation lifecycle sequence automatically:
  /// Hold to Talk -> Locked (Streaming words) -> Finishing -> Typing 1 Line.
  func playDictationSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    playComposerSequence(
      [
        (.dictationHold, 1_400),
        (.dictationLocked, 2_400),
        (.dictationFinishing, 900),
        (.typingOneLine, 800),
      ],
      in: store,
      bridge: bridge,
      dependencies: dependencies,
      onStateChanged: onStateChanged
    )
  }

  private func configureCall(
    _ detail: inout SessionFeature.State,
    phase: VoiceFeature.State.Phase = .live,
    connectedSecondsAgo: TimeInterval? = nil,
    update: (inout VoiceFeature.State) -> Void = { _ in }
  ) {
    var voice = VoiceFeature.State(server: Self.server, session: detail.session!)
    voice.phase = phase
    if let connectedSecondsAgo {
      voice.connectedAt = .now.addingTimeInterval(-connectedSecondsAgo)
    }
    voice.startedTarget = voice.target
    update(&voice)
    detail.voice = voice
  }

  private func playComposerSequence(
    _ steps: [(ComposerPlaygroundState, Double)],
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues?,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    playPanelSequence(
      in: store,
      bridge: bridge,
      dependencies: dependencies,
      onStateChanged: onStateChanged,
      steps: steps.map { (.state($0.0), $0.1) }
    )
  }

  /// The model list's whole round trip, to judge its motion: the keyboard
  /// up, the list growing as the keyboard leaves, up to its large rest and
  /// back, then folding as the keyboard returns.
  func playModelPickerSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.state(.keyboardUp), 900),
      (.command(.setModelList(true), .modelList), 1_300),
      (.command(.setModelListDetent(.large), nil), 1_100),
      (.command(.setModelListDetent(.medium), nil), 1_100),
      (.command(.setModelList(false), .keyboardUp), 1_200),
    ])
  }

  /// The New Model Picker's stock sheet (Picker Interactions Lab): the chip
  /// opens it with the keyboard up, the current model's level menu steps up
  /// and back, and tapping its row closes it as the keyboard returns.
  func playModelSheetSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    bridge.setDrawer(false)
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.command(.setAttachmentMenu(.closed), nil), 40),
      (.state(.keyboardUp), 900),
      (.command(.setModelList(true), nil), 1_500),
      (.command(.sheetStepLevel(1), nil), 800),
      (.command(.sheetStepLevel(-1), nil), 900),
      (.command(.sheetPickCurrent, .keyboardUp), 1_500),
    ])
  }

  /// The level picker: it grows out of the level, steps up and back down a
  /// stop at a time, then folds away.
  func playLevelSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.state(.typingOneLine), 600),
      (.command(.stepLevel(-8), nil), 200),
      (.command(.setLevelPanel(true), .levelPickerBars), 800),
      (.command(.stepLevel(1), nil), 450),
      (.command(.stepLevel(1), nil), 450),
      (.command(.stepLevel(1), nil), 700),
      (.command(.stepLevel(-1), nil), 450),
      (.command(.stepLevel(-1), nil), 700),
      (.command(.setLevelPanel(false), .typingOneLine), 900),
    ])
  }

  /// Replays the cold-launch Bloom transition in-place over the active window
  /// without relaunching the process.
  func playLaunchBloom(
    bridge: ComposerPlaygroundBridge,
    reducedMotion: Bool? = nil,
    colorScheme: ColorScheme? = nil
  ) {
    cancelTasks()
    bridge.setDrawer(false)
    bridge.send(.setModelList(false))
    bridge.send(.setAttachmentMenu(.closed))
    isReplaying = true
    LaunchBloomController.replay(reducedMotion: reducedMotion, colorScheme: colorScheme)
    activeReplayTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer { if !Task.isCancelled { self.isReplaying = false } }
      while !Task.isCancelled, LaunchBloomController.coldLaunchController.isRunning {
        try? await Task.sleep(for: .milliseconds(30))
      }
    }
  }

  /// Opens the + menu out of the composer's + button, holds, and closes it back.
  func playPlusMenuSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    bridge.setDrawer(false)
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.command(.setModelList(false), nil), 40),
      (.command(.setAttachmentMenu(.closed), .typingOneLine), 180),
      (.command(.setAttachmentMenu(.menu), .attachmentMenu), 950),
      (.command(.setAttachmentMenu(.closed), .typingOneLine), 750),
    ])
  }

  /// Opens the + menu, morphs its glass into the Photos sheet, picks 2 photos,
  /// and taps Add so the sheet steps aside downward while the 2 photos fly into
  /// the rising real composer's attachment strip.
  func playPlusPhotosSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    bridge.setDrawer(false)
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.command(.setModelList(false), nil), 40),
      (.state(.typingOneLine), 80),
      (.command(.setAttachmentMenu(.closed), .typingOneLine), 180),
      (.command(.setAttachmentMenu(.menu), .attachmentMenu), 650),
      (.command(.setAttachmentMenu(.photos), .photoCard), 950),
      (.command(.pickPhoto(0), nil), 320),
      (.command(.pickPhoto(1), nil), 380),
      (.command(.commitPickedPhotos, .attachments), 1_150),
    ])
  }

  /// Slides the session card aside to open the drawer on `DrawerSpring`, holds,
  /// and slides it back shut.
  func playDrawerSequence(bridge: ComposerPlaygroundBridge) {
    cancelTasks()
    isReplaying = true
    activeReplayTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer { if !Task.isCancelled { self.isReplaying = false } }
      bridge.send(.setModelList(false))
      bridge.send(.setAttachmentMenu(.closed))
      bridge.send(.setFocus(false))
      if bridge.requestedDrawerOpen {
        bridge.setDrawer(false)
        guard await self.pause(milliseconds: 450) else { return }
      }
      bridge.setDrawer(true)
      guard await self.pause(milliseconds: 1_050) else { return }
      bridge.setDrawer(false)
      guard await self.pause(milliseconds: 800) else { return }
    }
  }

  /// Populates a one-line composer draft so the text view paints, then sends it
  /// flying into the transcript.
  func playSendSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    bridge.setDrawer(false)
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.state(.typingOneLine), 380),
      (.command(.sendSample("Can we make the bottom composer more compact?"), .empty), 950),
    ])
  }

  enum PanelStep {
    case state(ComposerPlaygroundState)
    /// A command, and the state to report it as (nil keeps the last).
    case command(ComposerPlaygroundBridge.Command, ComposerPlaygroundState?)
    /// Arbitrary work on the playground store (typing a draft, for one).
    case run(@MainActor () -> Void)
  }

  func playPanelSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues?,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void,
    steps: [(PanelStep, Double)]
  ) {
    cancelTasks()
    isReplaying = true
    activeReplayTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer { if !Task.isCancelled { self.isReplaying = false } }
      for (step, durationMs) in steps {
        guard !Task.isCancelled else { return }
        switch step {
        case let .state(state):
          onStateChanged(state)
          if let dependencies {
            withDependencies { $0 = dependencies } operation: {
              self.applyComposerState(state, in: store, bridge: bridge, cancelsReplay: false)
            }
          } else {
            self.applyComposerState(state, in: store, bridge: bridge, cancelsReplay: false)
          }
        case let .command(command, state):
          if let state { onStateChanged(state) }
          bridge.send(command)
        case let .run(work):
          if let dependencies {
            withDependencies { $0 = dependencies } operation: { work() }
          } else {
            work()
          }
        }
        guard await self.pause(milliseconds: durationMs) else { return }
      }
    }
  }

  func startVoiceLevelAnimation(
    userSpeaking: Bool,
    agentSpeaking: Bool,
    streamingCaptionsInto store: StoreOf<HomeFeature>? = nil
  ) {
    audioAnimationTask?.cancel()
    let extraWords = ["And", "you", "can", "roll", "the", "dice", "on", "the", "composer", "group", "anytime."]
    audioAnimationTask = Task { @MainActor in
      let start = AnimationTimeScale.shared.now()
      var wordIndex = 0
      var lastWordTime = 0.0
      while !Task.isCancelled {
        let elapsed = max(0, AnimationTimeScale.shared.now() - start)
        let u = userSpeaking ? VoiceScriptedDemo.continuousSpeechLevel(at: elapsed, rate: 4.5, seed: 0.4) : 0.01
        let a = agentSpeaking ? VoiceScriptedDemo.continuousSpeechLevel(at: elapsed, rate: 4.2, seed: 1.9) : 0.01
        VoiceAudioLevels.shared.setLevels(user: u, assistant: a)
        if let store, wordIndex < extraWords.count, elapsed - lastWordTime >= 0.22 {
          lastWordTime = elapsed
          let word = extraWords[wordIndex]
          wordIndex += 1
          if var detail = store.sessionDetail, var voice = detail.voice {
            voice.liveAssistantText += " " + word
            detail.voice = voice
            store.send(.playgroundSetSessionDetail(detail))
          }
        }
        try? await Task.sleep(for: .milliseconds(16))
      }
    }
  }

  func startDictationLevelAnimation(streamingInto store: StoreOf<HomeFeature>? = nil) {
    audioAnimationTask?.cancel()
    let words = ["like", "a", "widget,", "a", "gizmo,", "on", "the", "desktop", "tuning", "surface."]
    audioAnimationTask = Task { @MainActor in
      let start = AnimationTimeScale.shared.now()
      var wordIndex = 0
      var lastWordTime = 0.0
      while !Task.isCancelled {
        let elapsed = max(0, AnimationTimeScale.shared.now() - start)
        let level = VoiceScriptedDemo.continuousSpeechLevel(at: elapsed, rate: 4.6, seed: 0.9)
        DictationLevels.shared.set(level)
        if let store, wordIndex < words.count, elapsed - lastWordTime >= 0.25 {
          lastWordTime = elapsed
          let word = words[wordIndex]
          wordIndex += 1
          if var detail = store.sessionDetail {
            detail.draft += " " + word
            store.send(.playgroundSetSessionDetail(detail))
          }
        }
        try? await Task.sleep(for: .milliseconds(16))
      }
    }
  }
}
