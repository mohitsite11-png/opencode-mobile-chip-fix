import ComposableArchitecture
import Foundation
import Observation
import Sharing

/// Owns the isolated TCA store, in-memory storage dependencies, and lifecycle
/// token for an active Playground session so nothing touches real user state.
@MainActor
@Observable
final class PlaygroundSessionHost {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  let token = UUID()
  let engine: PlaygroundFixtureEngine
  let bridge = ComposerPlaygroundBridge()
  let motionWatch = MotionWatch(enabled: true, defaults: nil)
  let dependencies: DependencyValues
  let store: StoreOf<HomeFeature>

  init(initialPreset: TranscriptPlaygroundPreset = .allRows) {
    let engine = PlaygroundFixtureEngine()
    var captured = DependencyValues._current
    Self.configureDependencies(&captured, engine: engine)
    let builtStore = withDependencies {
      $0 = captured
    } operation: {
      engine.loadTranscriptPreset(initialPreset)
      let session = engine.sessions.first!
      let items = engine.itemsBySession[session.id] ?? []
      let snapshot = OpenCodeHomeSnapshot(
        projects: PlaygroundFixtureEngine.projects,
        sessions: engine.sessions,
        activeSessionIDs: engine.activeSessionIDs,
        activeSessionParents: engine.activeSessionParents
      )
      var state = HomeFeature.State(
        server: PlaygroundFixtureEngine.server,
        snapshot: snapshot,
        loaded: true
      )
      if initialPreset == .draft {
        state.sessionDetail = state.makeDraft()
      } else {
        state.sessionDetail = state.makeDetail(for: session, cachedItems: items)
      }
      state.hasConnected = true
      state.isEventStreamLive = true
      if var detail = state.sessionDetail {
        detail.projects = PlaygroundFixtureEngine.projects
        detail.draftProject = PlaygroundFixtureEngine.projects.first
        Self.populateFixtureDetail(&detail, session: session, engine: engine)
        state.sessionDetail = detail
      }
      return Store(initialState: state) { HomeFeature() }
    }
    self.engine = engine
    self.dependencies = captured
    self.store = builtStore
  }

  private static func populateFixtureDetail(
    _ detail: inout SessionFeature.State,
    session: OpenCodeSession,
    engine: PlaygroundFixtureEngine
  ) {
    detail.models = PlaygroundFixtureEngine.modelCatalog.models
    detail.currentModel = PlaygroundFixtureEngine.defaultModelRef
    detail.shells = engine.shells
    detail.queuedInputs = engine.pendingInputsBySession[session.id] ?? []
    detail.familySessions = [
      session,
      OpenCodeSession(
        id: PlaygroundFixtureEngine.childSessionID,
        title: "Explore: Audit transcript row spacing",
        projectID: session.projectID,
        directory: session.directory,
        updatedAt: .now,
        parentID: session.id,
        agent: "explore"
      ),
    ]
    detail.activeFamilySessionIDs = engine.activeSessionIDs
    detail.contextUsage = OpenCodeContextUsage(tokens: 272_000, model: PlaygroundFixtureEngine.defaultModelRef)
  }

  func reconfigureForTranscript(_ preset: TranscriptPlaygroundPreset) {
    withDependencies {
      $0 = dependencies
    } operation: {
      engine.loadTranscriptPreset(preset, now: engine.currentFixtureDate)
      let session = engine.sessions.first!
      var detail: SessionFeature.State
      if preset == .draft {
        detail = SessionFeature.State(
          server: PlaygroundFixtureEngine.server,
          draftProject: PlaygroundFixtureEngine.projects.first,
          projects: PlaygroundFixtureEngine.projects
        )
      } else {
        detail = engine.makeTranscriptDetail(for: session)
      }
      Self.populateFixtureDetail(&detail, session: session, engine: engine)
      if preset == .errors {
        let failedPrompt = SessionFeature.PendingPrompt(
          messageID: "msg_pg_failed_send",
          text: "Deploy the release build to production",
          attachments: [],
          files: [],
          delivery: .steer,
          requestEpoch: 1
        )
        detail.failedSends = [.init(pending: failedPrompt, reason: "Couldn’t send message")]
        detail.items.append(.userText(id: "msg_pg_failed_send", text: failedPrompt.text))
        detail.promptStates["msg_pg_waiting_send"] = .init(requestEpoch: 2, admission: .sent)
        detail.items.append(.userText(id: "msg_pg_waiting_send", text: "Notify #mooey once the build is live"))
      }
      store.send(.playgroundSetSessionDetail(detail))
      TranscriptMotionTrace.shared.resetPlaygroundCount()
    }
  }

  func reconfigureForDrawer(_ configuration: PlaygroundFixtureEngine.DrawerConfiguration) {
    withDependencies {
      $0 = dependencies
    } operation: {
      let built = engine.buildDrawerHomeState(configuration: configuration, now: engine.currentFixtureDate)
      @Shared(.pinnedSessionKeys) var pinnedKeys
      @Shared(.manuallyUnreadSessionKeys) var unreadKeys
      @Shared(.mutedSessionKeys) var mutedKeys
      @Shared(.whatsNewSeenIDs) var seenWhatsNew
      @Shared(.whatsNewButtonEnabled) var whatsNewEnabled
      @Shared(.savedServers) var savedServers
      $pinnedKeys.withLock { $0 = built.pinnedKeys }
      $unreadKeys.withLock { $0 = built.unreadKeys }
      $mutedKeys.withLock { $0 = built.mutedKeys }
      $seenWhatsNew.withLock { $0 = built.whatsNewSeenIDs }
      $whatsNewEnabled.withLock { $0 = built.whatsNewEnabled }
      $savedServers.withLock {
        $0 = configuration.preset == .offline
          ? [PlaygroundFixtureEngine.server, PlaygroundFixtureEngine.studioServer, PlaygroundFixtureEngine.kitboxServer]
          : [PlaygroundFixtureEngine.server]
      }
      store.send(.playgroundReplaceState(built.state))
    }
  }

  func applyComposerState(_ state: ComposerPlaygroundState) {
    withDependencies {
      $0 = dependencies
    } operation: {
      engine.applyComposerState(state, in: store, bridge: bridge)
    }
  }

  func shutdown() {
    TranscriptMotionTrace.shared.setPlaygroundWatch(nil)
    engine.shutdown()
    TuningStore.shared.clearPlaygroundContext(token: token)
  }

  private static func configureDependencies(_ values: inout DependencyValues, engine: PlaygroundFixtureEngine) {
    values.date = .init { Date() }
    values.uuid = .init { UUID() }
    values.continuousClock = ContinuousClock()
    values.openCodeClient = engine.client
    PlaygroundFixtureEngine.installAutocompleteFixtures(in: &values.openCodeClient)
    values.defaultFileStorage = .inMemory
    values.defaultAppStorage = .inMemory
    values.keychainStorage = .inMemory()
    values.transcriptCachePersistence = TranscriptCachePersistence.make(storage: ProtectedFileStorage.inMemory())
    values.promptOutbox = PromptOutbox()
    values.undeliveredPrompts = UndeliveredPrompts()
    values.linkPreviewClient = LinkPreviewFixtures.immediateClient
    values.photoLibrary = .labFixture(limited: false)
    values.systemIntegration = .testValue
    values.sessionNotifications = .testValue
    values.notificationPermission = .testValue
    values.inAppNoticeSettings = .testValue
    values.deliveredNotifications = .testValue
    values.appIconBadge = .testValue
    values.voiceLiveActivity = .testValue
    values.dictationLiveActivity = .testValue
    values.sessionLiveActivity = .testValue
    values.voiceCallLog = .testValue
    values.shareInbox = .testValue
#if !APP_STORE
    values.traceUploader = .testValue
    values.problemReportCapture = .testValue
#endif
    values.liveSocketWarmer = .testValue
    values.raiseToEar = .testValue
    values.realtimePreflight = RealtimePreflightClient(verify: { _, _ in })
    values.voiceCall = VoiceCallClient(
      start: { _, _ in
        AsyncThrowingStream { continuation in
          let task = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            continuation.yield(.connected)
            let start = ContinuousClock.now
            var script = VoiceScriptedDemo.script
            while !Task.isCancelled {
              let elapsed = (ContinuousClock.now - start).seconds
              let levels = VoiceScriptedDemo.levels(at: elapsed.truncatingRemainder(dividingBy: VoiceScriptedDemo.loop))
              VoiceAudioLevels.shared.setLevels(user: levels.user, assistant: levels.agent)
              while let next = script.first, next.time <= elapsed {
                continuation.yield(next.event)
                script.removeFirst()
              }
              try? await Task.sleep(for: .milliseconds(16))
            }
          }
          continuation.onTermination = { _ in
            task.cancel()
            VoiceAudioLevels.shared.reset()
          }
        }
      },
      completeFunction: { _, _ in },
      setMuted: { _ in },
      updateInstructions: { _, _ in },
      end: {}
    )
    let dictationContinuations = LockIsolated<[Int: AsyncThrowingStream<String, Error>.Continuation]>([:])
    let nextPress = LockIsolated(0)
    values.dictation = DictationClient(
      prepare: {},
      begin: {
        nextPress.withValue {
          $0 += 1
          return $0
        }
      },
      start: { press in
        AsyncThrowingStream { continuation in
          dictationContinuations.withValue { $0[press] = continuation }
          let words = "We should have a configurator where I can play with the scale and sizing of the bottom composer".split(separator: " ")
          let task = Task {
            for index in words.indices {
              try? await Task.sleep(for: .milliseconds(140))
              guard !Task.isCancelled else { return }
              DictationLevels.shared.set(.random(in: 0.3...0.85))
              continuation.yield(words[...index].joined(separator: " "))
            }
            DictationLevels.shared.set(0)
          }
          continuation.onTermination = { _ in
            task.cancel()
            _ = dictationContinuations.withValue { $0.removeValue(forKey: press) }
            DictationLevels.shared.set(0)
          }
        }
      },
      stop: { press in
        DictationLevels.shared.set(0)
        dictationContinuations.withValue { $0.removeValue(forKey: press) }?.finish()
      },
      cancel: { press in
        DictationLevels.shared.set(0)
        dictationContinuations.withValue { $0.removeValue(forKey: press) }?.finish()
      }
    )

    // Seed an API key and voice mode in the playground's in-memory keychain/appStorage
    // so the composer shows the Voice Call button by default.
    withDependencies {
      $0 = values
    } operation: {
      @Shared(.voiceModeEnabled) var voiceModeEnabled = false
      @Shared(.openAIAPIKey) var openAIAPIKey: String?
      $voiceModeEnabled.withLock { $0 = true }
      $openAIAPIKey.withLock { $0 = "sk-playground-fixture" }
    }
  }
}
