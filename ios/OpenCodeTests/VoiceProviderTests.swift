import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Voice Provider (Server Voice): each provider's state from what its server
/// reports, the order Automatic tries them in, a pick that never moves, and
/// the one sentence and fix a failed call offers.
@MainActor
@Suite("Voice Provider", .serialized)
struct VoiceProviderTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
  private let studio = OpenCodeServer(url: "http://studio.local:4096", username: "opencode", password: "studio", name: "Studio")
  private let session = OpenCodeSession(
    id: "ses_voice",
    title: "Voice Provider",
    projectID: "proj_1",
    directory: "/Users/kit/code/open-source/opencode-ios",
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
  )
  private let gptLive = ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: true)
  private let keyless = ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: false)

  private func reset() {
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.callVoice) var callVoice = .marin
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord] = [:]
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport] = [:]
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .marin }
    $apiKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
    $transcripts.withLock { $0 = [:] }
    $serverVoiceProvider.withLock { $0 = .openAI }
    $voiceServer.withLock { $0 = .automatic }
    $supportByServer.withLock { $0 = [:] }
    @Shared(.voiceModelsEpochs) var voiceModelsEpochs: [String: Int]
    $voiceModelsEpochs.withLock { $0 = [:] }
    $voiceModels.withLock { $0 = [:] }
    $savedServers.withLock { $0 = [] }
    $savedServer.withLock { $0 = nil }
  }

  /// `server` connected, `servers` saved, `choice` stored.
  private func save(_ servers: [OpenCodeServer], choice: VoiceServerChoice = .automatic) {
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    @Shared(.voiceServerChoice) var voiceServer
    $savedServers.withLock { $0 = servers }
    $savedServer.withLock { $0 = server }
    $voiceServer.withLock { $0 = choice }
  }

  private func savePhoneKey() {
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    $apiKey.withLock { $0 = "sk-phone" }
    $verifiedKeyFingerprint.withLock { $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID) }
  }

  private func know(support: [String: ServerVoiceSupport] = [:], models: [String: ServerVoiceModelsAnswer] = [:]) {
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport]
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    $supportByServer.withLock { $0 = support }
    $voiceModels.withLock { $0 = models }
  }

  // MARK: States

  /// Ready, No key, Update OpenCode and Offline come from the models list,
  /// the voice route probe and whether the server answered. A server that
  /// brokers calls but predates the list can't say: no state.
  @Test func eachStateComesFromWhatTheServerReports() {
    let call = VoiceRoute.Server.openAI(.gptLive)
    #expect(VoiceProviderState.server(nil, support: nil, call: call) == .unknown)
    #expect(VoiceProviderState.server(.listed([gptLive]), support: nil, call: call) == .ready)
    #expect(VoiceProviderState.server(.listed([gptLive]), support: .supported, call: call) == .ready)
    #expect(VoiceProviderState.server(.listed([keyless]), support: .supported, call: call) == .noKey)
    #expect(VoiceProviderState.server(.listed([gptLive]), support: .unsupported, call: call) == .needsUpdate)
    #expect(VoiceProviderState.server(.listed([]), support: nil, call: call) == .needsUpdate, "No models route (a 404)")
    #expect(VoiceProviderState.server(.listed([]), support: .supported, call: call) == .unknown)
    #expect(VoiceProviderState.server(.noAnswer, support: nil, call: call) == .offline)
    #expect(VoiceProviderState.server(nil, support: .unsupported, call: call) == .needsUpdate)
    #expect(VoiceProviderState.server(.listed([gptLive]), support: nil, call: .openAI(.realtime)) == .noKey, "GPT-Live's key isn't Realtime's")
    #expect(VoiceProviderState.phone(hasKey: true) == .ready)
    #expect(VoiceProviderState.phone(hasKey: false) == .noKey)

    #expect([VoiceProviderState.ready, .noKey, .needsUpdate, .offline].map(\.label) == ["Ready", "No key", "Update OpenCode", "Offline"])
    #expect(VoiceProviderState.unknown.label == nil && VoiceProviderState.unknown.symbol == nil)
  }

  // MARK: Automatic

  /// Automatic takes the connected server while it can (or can't be known
  /// not to), then this iPhone's key, then another saved server that's
  /// ready, else the connected server, whose failure says why.
  @Test func automaticTriesTheConnectedServerThenThePhoneThenAnotherReadyServer() {
    func pick(_ readiness: VoiceReadiness) -> VoicePick {
      VoicePick.resolve(choice: .automatic, provider: .openAI, connected: server, saved: [server, studio], readiness: readiness)
    }
    let ready: [String: ServerVoiceModelsAnswer] = [server.persistenceID: .listed([gptLive]), studio.persistenceID: .listed([gptLive])]
    #expect(pick(VoiceReadiness()).server == server, "Not heard from yet: its probe decides")
    #expect(pick(VoiceReadiness(answers: ready, hasPhoneKey: true)).server == server)

    let tooOld = [server.persistenceID: ServerVoiceSupport.unsupported]
    #expect(pick(VoiceReadiness(answers: ready, support: tooOld, hasPhoneKey: true)).place == .phone)
    #expect(pick(VoiceReadiness(answers: ready, support: tooOld)).server == studio)
    #expect(pick(VoiceReadiness(answers: [server.persistenceID: .listed([keyless]), studio.persistenceID: .listed([gptLive])])).server == studio)
    #expect(pick(VoiceReadiness(answers: [server.persistenceID: .noAnswer, studio.persistenceID: .noAnswer])).server == server)
    #expect(pick(VoiceReadiness(answers: [server.persistenceID: .noAnswer, studio.persistenceID: .noAnswer])).isAutomatic)

    let picked = VoicePick.resolve(
      choice: VoiceServerChoice(studio), provider: .openAI, connected: server, saved: [server, studio],
      readiness: VoiceReadiness(answers: [studio.persistenceID: .noAnswer], hasPhoneKey: true)
    )
    #expect(picked.server == studio && !picked.isAutomatic, "A pick stays, ready or not")
    let gemini = VoicePick.resolve(choice: .automatic, provider: .geminiLive, connected: server, saved: [], readiness: VoiceReadiness(hasPhoneKey: true))
    #expect(gemini.server == server && gemini.provider == .geminiLive && !gemini.isAutomatic, "Gemini Live picked stays")
  }

  /// A connected server known to be too old: Automatic starts the call on
  /// this iPhone's key, asking no server.
  @Test func automaticCallsOnThePhoneKeyPastAConnectedServerThatNeedsAnUpdate() async {
    reset()
    defer { reset() }
    save([server, studio])
    savePhoneKey()
    know(support: [server.persistenceID: .unsupported], models: [studio.persistenceID: .listed([gptLive])])
    let keys = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in
        Issue.record("The phone's key asks no server")
        return .supported
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(config.serverVoice == nil)
        keys.withValue { $0.append(key) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 1_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))
    #expect(keys.value == ["sk-phone"])
  }

  /// No key on this iPhone: Automatic moves on to a saved server that's
  /// ready, and the call bar names it.
  @Test func automaticCallsThroughAnotherReadyServerWithoutAPhoneKey() async {
    reset()
    defer { reset() }
    save([server, studio])
    know(
      support: [server.persistenceID: .unsupported, studio.persistenceID: .supported],
      models: [studio.persistenceID: .listed([gptLive])]
    )
    let brokers = LockIsolated<[OpenCodeServer?]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.serverVoice.checkSupport = { _ in
        Issue.record("Studio's support is known")
        return .supported
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        brokers.withValue { $0.append(config.serverVoice) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.serverVoiceBroker = studio
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "Studio", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    #expect(store.state.statusText == "Connecting…")
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 2_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 2_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))
    #expect(brokers.value == [studio])
  }

  /// The connected server's probe finds it too old as the call starts:
  /// Automatic moves the call to this iPhone's key.
  @Test func automaticMovesToThePhoneKeyWhenTheProbeFindsTheServerTooOld() async {
    reset()
    defer { reset() }
    save([server])
    savePhoneKey()
    let keys = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.serverVoice.checkSupport = { _ in .unsupported }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(config.serverVoice == nil)
        keys.withValue { $0.append(key) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.unsupported)) {
      $0.serverVoiceSupport = .unsupported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .unsupported }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.unsupported)))
    await store.receive(.callPlaceChanged(nil)) {
      $0.callPlace = nil
    }
    await store.receive(.callRouteResolved(.phoneKey(.gptLive), usesDelegator: false)) {
      $0.activeRoute = .phoneKey(.gptLive)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 3_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 3_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))
    #expect(keys.value == ["sk-phone"])
  }

  // MARK: A pick

  /// The connected server picked, and too old: the call fails saying so,
  /// with Update OpenCode, and never moves to the phone's key it has.
  @Test func aPickedServerThatFailsIsNeverSwappedForThePhoneKey() async {
    reset()
    defer { reset() }
    save([server], choice: VoiceServerChoice(server))
    savePhoneKey()
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.serverVoice.checkSupport = { _ in .unsupported }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.realtimePreflight.verify = { _, _ in Issue.record("A pick never moves to the phone's key") }
      $0.voiceCall.start = { _, _ in
        Issue.record("A pick never moves to the phone's key")
        throw CancellationError()
      }
      $0.voiceCall.end = {}
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.unsupported)) {
      $0.serverVoiceSupport = .unsupported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .unsupported }
      // Shared: the failure below has already saved the call's transcript.
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 4_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.unsupported)))
    await store.receive(.callRouteResolved(.unavailable(.serverUnsupported), usesDelegator: false)) {
      $0.activeRoute = .unavailable(.serverUnsupported)
    }
    await store.receive(.callEnded(errorMessage: ServerVoiceError.unsupportedServerNotice)) {
      $0.phase = .failed(ServerVoiceError.unsupportedServerNotice)
      $0.replyWatch.callPhase = .ended
    }
    #expect(store.state.failureDiagnosis == VoiceCallDiagnosis(
      sentence: "My Mac needs a newer OpenCode for voice calls.", fix: .updateOpenCode, place: "My Mac"
    ))
  }

  // MARK: Pins and reconnects

  /// Choose Automatically off on My Mac pins My Mac itself: switched to
  /// Studio, calls still go through My Mac.
  @Test func aPinnedConnectedServerStaysPinnedAfterASwitch() async {
    reset()
    defer { reset() }
    let readiness = VoiceReadiness(
      answers: [server.persistenceID: .listed([gptLive]), studio.persistenceID: .listed([gptLive])],
      support: [server.persistenceID: .supported, studio.persistenceID: .supported]
    )
    let catalog = VoiceProviderCatalog(choice: .automatic, provider: .openAI, connected: server, others: [studio], readiness: readiness)
    #expect(catalog.active.choice == VoiceServerChoice(server))

    save([server, studio], choice: catalog.active.choice)
    savePhoneKey()
    know(support: readiness.support, models: readiness.answers)
    let brokers = LockIsolated<[OpenCodeServer?]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: studio, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 5_000)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, config in
        brokers.withValue { $0.append(config.serverVoice) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.serverVoiceBroker = server
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: studio, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    #expect(store.state.statusText == "Connecting…")
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 5_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock {
        $0["\(studio.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 5_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))
    #expect(brokers.value == [server])
  }

  /// An earlier “connected server” pin becomes the pin of the server
  /// connected when it's read, so it no longer follows a switch.
  @Test func aLegacyConnectedPinBecomesTheConnectedServersOwn() async {
    reset()
    defer { reset() }
    save([server, studio], choice: .connected)
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server)) {
      HomeSettingsFeature()
    } withDependencies: {
      $0.serverVoice.models = { _ in
        Issue.record("A pick doesn't ask the models list")
        return nil
      }
      $0.serverVoice.checkSupport = { requested in
        #expect(requested == server)
        return .supported
      }
    }
    await store.send(.checkServerVoiceSupport)
    await store.receive(.serverVoiceSupportLoaded(serverID: server.persistenceID, .supported))
    @Shared(.voiceServerChoice) var choice
    #expect(choice == VoiceServerChoice(server))
    let pick = VoicePick.resolve(choice: choice, provider: .openAI, connected: studio, saved: [server, studio], readiness: VoiceReadiness())
    #expect(pick == VoicePick(place: .server(server), provider: .openAI, isAutomatic: false))
    #expect(VoiceServerChoice.automatic.pinningConnected(to: server) == .automatic)
  }

  /// A keyless answer cached before the server was set up doesn't outlive
  /// its reconnect: Automatic goes back to the server instead of the
  /// phone's key, and an answer asked before the reconnect doesn't land.
  @Test func aReconnectForgetsTheServersModelsAndAnyAnswerStillComing() async {
    reset()
    defer { reset() }
    save([server])
    savePhoneKey()
    know(support: [server.persistenceID: .supported], models: [server.persistenceID: .listed([keyless])])
    @Shared(.voiceModelsByServer) var models: [String: ServerVoiceModelsAnswer]
    func pick() -> VoicePick {
      VoicePick.resolve(
        choice: .automatic, provider: .openAI, connected: server, saved: [server],
        readiness: VoiceReadiness(answers: models, support: [server.persistenceID: .supported], hasPhoneKey: true)
      )
    }
    #expect(pick().place == .phone)

    let gate = AsyncStream.makeStream(of: Void.self)
    let keyless = keyless
    let store = TestStore(initialState: HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.serverVoice.models = { _ in
        for await _ in gate.stream { break }
        return [keyless]
      }
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Asked before the reconnect…
    await store.send(.settings(.checkServerVoiceSupport))
    await store.send(.serverEvent(.connected))
    #expect(models[server.persistenceID] == nil)
    #expect(pick() == VoicePick(place: .server(server), provider: .openAI, isAutomatic: true))

    // …answered after it: the server may have changed since, so it's dropped.
    gate.continuation.yield()
    await store.receive(.settings(.voiceModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([keyless]))))
    #expect(models[server.persistenceID] == nil)
    #expect(pick().place == .server(server))
    await store.skipInFlightEffects()
  }

  // MARK: Failures

  /// One sentence and the button that fixes it: a server's failure never
  /// offers the phone's key.
  @Test func aFailedCallSaysWhyAndOffersTheOneFix() {
    let server = VoiceRoute.server(.openAI(.gptLive))
    func diagnose(_ message: String, _ route: VoiceRoute, _ place: String? = "My Mac") -> VoiceCallDiagnosis {
      .diagnose(message: message, route: route, place: place)
    }
    let missingServerKey = "Couldn’t start voice: Voice needs an OpenAI API key on the server (a stored key or OPENAI_API_KEY). ChatGPT sign-in can’t start voice sessions."
    #expect(diagnose(missingServerKey, server) == VoiceCallDiagnosis(sentence: "My Mac doesn’t have a key for voice calls.", fix: .chooseProvider, place: "My Mac"))
    #expect(diagnose("No connection.", server).sentence == "Couldn’t reach My Mac.")
    #expect(diagnose("No connection.", server).fix == .chooseProvider)
    #expect(diagnose("Couldn’t start voice: boom", server).sentence == "My Mac couldn’t start the call.")
    #expect(diagnose(ServerVoiceError.unsupportedServerNotice, .unavailable(.serverUnsupported)).fix == .updateOpenCode)

    let missingPhoneKey = VoiceRoute.Reason.missingPhoneKey(.gptLive)
    #expect(diagnose(missingPhoneKey.message, .unavailable(missingPhoneKey), nil) == VoiceCallDiagnosis(
      sentence: "Add your OpenAI API key to call from this iPhone.", fix: .setUpOnIPhone, place: nil
    ))
    let rejected = RealtimePreflightError.rejectedAPIKey.errorDescription ?? ""
    #expect(diagnose(rejected, .phoneKey(.gptLive), nil).fix == .setUpOnIPhone)
    let microphone = VoiceAudioError.microphoneDenied.errorDescription ?? ""
    #expect(diagnose(microphone, server).fix == .openSettings)
    #expect([VoiceCallFix.setUpOnIPhone, .chooseProvider, .updateOpenCode].map(\.title) == ["Set Up on iPhone", "Choose Provider", "Update OpenCode"])
  }

  /// The card's button opens the page that fixes it: Your OpenAI Account for
  /// this iPhone's key and Voice Provider for a server's failure. Update
  /// OpenCode opens the download page.
  @Test func theFixButtonOpensThePageThatFixesIt() async {
    let opened = LockIsolated<[URL]>([])
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .failed("No connection.")
    state.diagnosesFailure = true
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.openURL = OpenURLEffect { url in
        opened.withValue { $0.append(url) }
        return true
      }
    }
    await store.send(.failureFixTapped(.setUpOnIPhone))
    await store.receive(.delegate(.openVoiceSettings(.account)))
    await store.send(.failureFixTapped(.chooseProvider))
    await store.receive(.delegate(.openVoiceSettings(.provider)))
    await store.send(.failureFixTapped(.updateOpenCode))
    #expect(opened.value == [VoiceCallFix.downloadURL])
  }

  /// A Grok call's plain card: Check API Key opens Settings › Voice, where
  /// its xAI key lives.
  @Test func aGrokFailureOpensVoiceSettings() async {
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .failed("Add your xAI API key in Settings to use Voice.")
    let store = TestStore(initialState: state) { VoiceFeature() }
    #expect(store.state.failureDiagnosis == nil)
    await store.send(.failureFixTapped(.setUpOnIPhone))
    await store.receive(.delegate(.openVoiceSettings(.voice)))
  }

  // MARK: Settings

  /// The Voice Provider row: who runs calls and where, in Settings, with
  /// OpenCode named when its Console connection hosts them; Your OpenAI
  /// Account once the phone takes them.
  @Test func theRowNamesTheProviderItsPlaceAndItsState() {
    reset()
    defer { reset() }
    save([server, studio])
    let settings = VoiceSettingsFeature.State(server: server)
    #expect(settings.showsProviderRow)
    #expect(settings.modelRowValue == "GPT-Live")
    #expect(settings.providerCatalog.active.name == "OpenAI on My Mac")
    #expect(settings.providerCatalog.active.state == .unknown)

    know(models: [server.persistenceID: .listed([ServerVoiceModel(model: "gpt-live-1", provider: "opencode", available: true)])])
    #expect(settings.providerCatalog.active.name == "OpenCode on My Mac")
    #expect(settings.providerCatalog.active.state == .ready)

    know(models: [server.persistenceID: .noAnswer])
    #expect(settings.providerCatalog.active.name == "My Mac")
    #expect(settings.providerCatalog.active.state == .offline)
    #expect(settings.providerCatalog.account.state == .noKey)

    savePhoneKey()
    #expect(settings.providerCatalog.active.name == "Your OpenAI Account on This iPhone")
    #expect(settings.providerCatalog.active.state == .ready)
    #expect(settings.providerCatalog.isAutomatic)
    #expect(settings.providerCatalog.unavailable.map(\.title) == ["My Mac"])

    // Grok runs only on this iPhone's xAI key: its key row, no provider row.
    settings.$voiceEngine.withLock { $0 = .grok }
    #expect(!settings.showsProviderRow)
    #expect(settings.modelRowValue == "xAI · \(VoiceEngine.grok.title)")
  }
}
