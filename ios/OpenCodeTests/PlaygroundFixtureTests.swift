import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
struct PlaygroundFixtureTests {
  @Test func transcriptPresetsCoverEveryRowKindAndEntry() {
    let engine = PlaygroundFixtureEngine()

    engine.loadTranscriptPreset(.allRows)
    let allItems = engine.itemsBySession[PlaygroundFixtureEngine.rootSessionID] ?? []
    let entries = SessionTranscriptView.buildEntries(
      visibleItems: allItems,
      allItems: allItems,
      isRunning: false,
      models: PlaygroundFixtureEngine.modelCatalog.models
    )
    #expect(!entries.isEmpty)
    // Day/time stamps
    #expect(entries.contains {
      if case let .single(.info(id, _)) = $0 { return id.hasPrefix(TranscriptTimeStamps.prefix) }
      return false
    })
    // User groups (plain, attachments/pasted text, foldable long bubble, voice delegation, agent prompt)
    let userGroups = entries.compactMap { entry -> TranscriptUserMessage? in
      TranscriptUserMessage(entry: entry)
    }
    #expect(userGroups.count >= 5)
    #expect(userGroups.contains { $0.voiceDelegation?.callLogAttached == true })
    #expect(userGroups.contains { $0.isFromAgent && $0.voiceDelegation == nil })
    #expect(userGroups.contains { !$0.images.isEmpty && $0.files.contains { $0.pasted != nil } })
    // Compaction, model switch, tool groups, tool images, replyEnd with 5 links
    #expect(entries.contains { if case .single(.compaction) = $0 { true } else { false } })
    #expect(entries.contains { if case .single(.modelSwitch) = $0 { true } else { false } })
    #expect(entries.contains { if case .toolGroup = $0 { true } else { false } })
    #expect(entries.contains { !$0.toolImageAttachments.isEmpty })
    let replyEnds = entries.compactMap { entry -> [OpenCodeMarkdownBlock]? in
      if case let .replyEnd(_, blocks) = entry { return blocks }
      return nil
    }
    let linkCounts = replyEnds.map { LinkPreviewExtractor.targets(in: $0).count }
    #expect(linkCounts.contains { $0 >= 5 }, "At least 5 links in a reply-end row to exercise Show All Links")
    // Grouped steering + queued pill inputs
    let pending = engine.pendingInputsBySession[PlaygroundFixtureEngine.rootSessionID] ?? []
    #expect(pending.filter { $0.delivery == .steer }.count == 2)
    #expect(pending.filter { $0.delivery == .queue }.count == 2)

    // Errors preset covers compaction states and run errors
    engine.loadTranscriptPreset(.errors)
    let errorItems = engine.itemsBySession[PlaygroundFixtureEngine.rootSessionID] ?? []
    #expect(errorItems.filter { if case .compaction = $0 { true } else { false } }.count == 5)
    #expect(errorItems.filter { if case .runError = $0 { true } else { false } }.count == 3)
  }

  @Test func drawerPresetsAndTogglesCoverAllShortcutsAndSections() {
    let engine = PlaygroundFixtureEngine()

    for preset in SessionListPlaygroundPreset.allCases {
      let built = engine.buildDrawerHomeState(configuration: .init(preset: preset))
      switch preset {
      case .empty:
        #expect(built.state.sessions.isEmpty)
      case .minimal:
        #expect(built.state.sessions.count == 3)
        #expect(built.pinnedKeys.isEmpty)
      case .dense:
        #expect(built.state.sessions.count == 50)
      case .offline:
        #expect(built.state.connectionStatus == .disconnected)
      case .catchUp:
        #expect(built.state.catchUp != nil)
        #expect(built.state.catchUp?.queue.isEmpty == false)
        #expect(!built.state.isDrawerOpen)
      case .richMix, .busyFleet:
        #expect(!built.state.sessions.isEmpty)
        #expect(!built.state.busySessionIDs.isEmpty)
        #expect(!built.state.attentionSessionIDs.isEmpty)
      }
    }

    for shortcuts in DrawerShortcutsMode.allCases {
      let built = engine.buildDrawerHomeState(configuration: .init(preset: .richMix, shortcuts: shortcuts))
      let hasCatchUp = !built.unreadKeys.isEmpty || !built.state.attentionSessionIDs.isEmpty
      switch shortcuts {
      case .both:
        #expect(hasCatchUp && built.whatsNewEnabled)
      case .catchUp:
        #expect(hasCatchUp && !built.whatsNewEnabled)
      case .whatsNew:
        #expect(!hasCatchUp && built.whatsNewEnabled)
      case .none:
        #expect(!hasCatchUp && !built.whatsNewEnabled)
      }
    }
  }

  @Test func sessionHostIsolatesStorageAndAppliesAllComposerStates() async throws {
    @Shared(.pinnedSessionKeys) var ambientPins: [String]
    $ambientPins.withLock { $0 = ["ambient-sentinel-pin"] }
    defer { $ambientPins.withLock { $0 = [] } }

    let host = PlaygroundSessionHost(initialPreset: .allRows)
    defer { host.shutdown() }

    for preset in TranscriptPlaygroundPreset.allCases {
      host.reconfigureForTranscript(preset)
    }
    host.reconfigureForDrawer(.init(preset: .richMix))
    #expect(ambientPins == ["ambient-sentinel-pin"], "Playground drawer reconfiguration must never mutate ambient @Shared storage")

    // Verify Offline drawer preset makes events throw and preserves seeded attention in homeAttention.
    host.reconfigureForDrawer(.init(preset: .offline))
    var threwOnOfflineStream = false
    do {
      for try await _ in host.engine.client.events(PlaygroundFixtureEngine.server) {}
    } catch {
      threwOnOfflineStream = true
    }
    #expect(threwOnOfflineStream)

    host.reconfigureForDrawer(.init(preset: .richMix))
    let clientAttention = try await host.engine.client.homeAttention(PlaygroundFixtureEngine.server, [], [])
    #expect(!clientAttention.isEmpty)

    // Verify bridge command queue drains all synchronous commands in order.
    _ = host.bridge.drain()
    host.bridge.send(.setAttachmentMenu(.closed))
    host.bridge.send(.setModelList(false))
    host.bridge.send(.setFocus(true))
    #expect(host.bridge.drain() == [.setAttachmentMenu(.closed), .setModelList(false), .setFocus(true)])
    #expect(host.bridge.drain().isEmpty)

    for state in ComposerPlaygroundState.allCases {
      host.applyComposerState(state)
      let detail = host.store.sessionDetail
      #expect(detail != nil, "\(state.rawValue)")
      switch state {
      case .empty:
        #expect(detail?.draft.isEmpty == true && detail?.voice == nil && detail?.dictationHold == nil)
      case .typingOneLine, .multiLine, .keyboardUp:
        #expect(detail?.draft.isEmpty == false)
      case .attachments:
        #expect(detail?.pendingAttachments.count == 2)
      case .withPills:
        #expect(detail?.hasBackgroundWork == true)
        #expect(detail?.queuedInputRows.filter(\.waitsInQueuedPill).count == 2)
      case .runningStop:
        #expect(detail?.isRunning == true)
      case .dictationHold:
        #expect(detail?.dictationHold?.isLocked == false)
      case .dictationLocked:
        #expect(detail?.dictationHold?.isLocked == true)
      case .dictationCancelArmed:
        #expect(detail?.dictationHold?.armed == .cancel)
      case .dictationFinishing:
        #expect(detail?.isFinishingDictation == true)
      case .callConnecting:
        #expect(detail?.voice?.phase == .connecting)
      case .callIdle, .callYouSpeaking, .callAgentSpeaking, .callBothSpeaking:
        #expect(detail?.voice?.phase == .live)
      case .callMuted:
        #expect(detail?.voice?.isMuted == true)
      case .callReconnecting:
        #expect(detail?.voice?.isReconnecting == true)
      case .callCaptions:
        #expect(detail?.voice?.captions.isEmpty == false)
      case .callNeedsInput:
        #expect(detail?.voice?.targetNeedsInput == true)
      case .callEnded:
        #expect(detail?.voice?.phase == .dropped)
      case .callFailed:
        if case .failed = detail?.voice?.phase {} else { Issue.record("Expected failed call phase") }
      case .permissionDock:
        #expect(detail?.permissionRequests.isEmpty == false && detail?.isAnsweringRequest == true)
      case .questionDock:
        #expect(detail?.formRequests.isEmpty == false && detail?.isAnsweringRequest == true)
      case .modelList, .levelPickerBars, .levelPickerPill, .attachmentMenu, .photoCard:
        #expect(host.bridge.commandGeneration > 0)
      }
    }

    // Verify scripted voice and dictation sequences advance past their first step without self-cancelling.
    host.engine.eventSpeed = 20.0
    var visitedSteps: [ComposerPlaygroundState] = []
    host.engine.playDictationSequence(in: host.store, bridge: host.bridge, dependencies: host.dependencies) { step in
      visitedSteps.append(step)
    }
    try await Task.sleep(for: .milliseconds(350))
    #expect(visitedSteps.count >= 2, "Dictation sequence should advance past its first step without self-cancelling")
    #expect(ambientPins == ["ambient-sentinel-pin"])
  }

  @Test func tuningFeatureSelectsAndClearsPlaygroundsLocallyAndFromTheMac() async throws {
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    let store = TestStore(initialState: TuningFeature.State()) {
      TuningFeature()
    } withDependencies: {
      $0.tuning = tuning
    }

    #expect(TuningPlayground(argument: "transcript") == .transcript)
    #expect(TuningPlayground(argument: "session-list") == .sessionList)
    #expect(TuningPlayground(argument: "drawer") == .sessionList)
    #expect(TuningPlayground(argument: "composer") == .composer)
    #expect(TuningPlayground(argument: "unknown") == nil)

    await store.send(.playgroundSelected(.composer)) {
      $0.activePlayground = .composer
    }

    let message = try JSONDecoder().decode(
      TuningServerMessage.self,
      from: Data(#"{"type":"playground","playground":"sessionList"}"#.utf8)
    )
    #expect(message == .playground(.sessionList))
    await store.send(.remote(.message(message))) {
      $0.activePlayground = .sessionList
    }

    await store.send(.turnOffTapped) {
      $0.activePlayground = nil
      $0.$enabled.withLock { $0 = false }
    }
  }

  @Test func seededScenarioProducesDeterministicDatesAndItemIDsAcrossRuns() {
    let hostA = PlaygroundSessionHost(initialPreset: .streaming)
    defer { hostA.shutdown() }
    let hostB = PlaygroundSessionHost(initialPreset: .streaming)
    defer { hostB.shutdown() }

    hostA.engine.beginSeededScenario(seed: 1002)
    hostA.reconfigureForTranscript(.streaming)
    let itemsA = hostA.engine.itemsBySession[PlaygroundFixtureEngine.rootSessionID]?.map(\.id) ?? []

    hostB.engine.beginSeededScenario(seed: 1002)
    hostB.reconfigureForTranscript(.streaming)
    let itemsB = hostB.engine.itemsBySession[PlaygroundFixtureEngine.rootSessionID]?.map(\.id) ?? []

    #expect(!itemsA.isEmpty)
    #expect(itemsA == itemsB, "Same scenario seed must produce identical item IDs across runs")
  }

  @Test(arguments: [TranscriptPlaygroundPreset.allRows, .streaming])
  func repeatedReplaysDeliverEveryPendingMessageAndKeepRowsBounded(preset: TranscriptPlaygroundPreset) async throws {
    let host = PlaygroundSessionHost(initialPreset: preset)
    defer { host.shutdown() }
    let engine = host.engine
    let sessionID = PlaygroundFixtureEngine.rootSessionID
    let baselineCount = engine.itemsBySession[sessionID, default: []].count
    let seeded = engine.pendingInputsBySession[sessionID, default: []]
    engine.eventSpeed = 100
    let stream = engine.client.events(PlaygroundFixtureEngine.server)
    let events = Task { @MainActor in
      var enqueued: [String] = []
      var delivered: [String] = []
      for try await event in stream {
        switch event {
        case let .inputEnqueued(_, input):
          if let input { enqueued.append(input.id) }
        case let .inputQueueChanged(_, id):
          if let id { delivered.append(id) }
        default: break
        }
      }
      return (enqueued, delivered)
    }

    for _ in 0..<3 {
      for replay in [engine.playSteerAndPromote, engine.playStreamReply, engine.playToolBurst] {
        await replay(host.store).value
        let items = engine.itemsBySession[sessionID, default: []]
        let ids = items.map(\.id)
        #expect(engine.pendingInputsBySession[sessionID, default: []].isEmpty)
        #expect(!engine.activeSessionIDs.contains(sessionID))
        #expect(!engine.isReplaying)
        #expect(ids.count == Set(ids).count, "No delivered message or reply may appear twice")
        #expect(items.count <= baselineCount + seeded.count + 4, "Each replay replaces the previous replay’s rows")
        for input in seeded {
          #expect(items.contains(.userText(id: input.id, text: input.text)), "Preset steers and queued messages must settle too")
        }
      }
    }
    engine.shutdown()
    let (enqueued, delivered) = try await events.value
    #expect(enqueued.count == 6)
    #expect(Set(enqueued).count == 6)
    #expect(Set(enqueued).isSubset(of: Set(delivered)), "Every steer added by every replay emits a real promotion event")
    for input in seeded {
      #expect(delivered.filter { $0 == input.id }.count == 9)
    }
  }

  @Test func replacingAReplayCancelsItsWorkWithoutFinishingTheNewReplay() async {
    let host = PlaygroundSessionHost(initialPreset: .streaming)
    defer { host.shutdown() }
    host.engine.eventSpeed = 100
    let interrupted = host.engine.playSteerAndPromote(in: host.store)
    let replacement = host.engine.playSteerAndPromote(in: host.store)
    await interrupted.value
    #expect(host.engine.isReplaying, "A cancelled task must not mark its replacement as finished")
    await replacement.value
    let sessionID = PlaygroundFixtureEngine.rootSessionID
    #expect(host.engine.pendingInputsBySession[sessionID, default: []].isEmpty)
    #expect(host.engine.itemsBySession[sessionID, default: []].count == 7)
    #expect(!host.engine.isReplaying)
  }
}
