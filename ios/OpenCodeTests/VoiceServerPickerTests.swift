import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Settings › Voice › Voice Provider (Server Voice): which saved servers can
/// broker a call, the choice Home saves, and the calls a chosen server
/// brokers while each call's own work stays on its server.
@MainActor
@Suite("Voice Server", .serialized)
struct VoiceServerPickerTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
  private let studio = OpenCodeServer(url: "http://studio.local:4096", username: "opencode", password: "studio", name: "Studio")
  private let grokBox = OpenCodeServer(url: "http://grok.local:4096", username: "opencode", password: "grok", name: "Grok Box")
  private let oldBox = OpenCodeServer(url: "http://old.local:4096", username: "opencode", password: "old", name: "Old Box")
  private let session = OpenCodeSession(
    id: "ses_voice",
    title: "Voice Server",
    projectID: "proj_1",
    directory: "/Users/kit/code/open-source/opencode-ios",
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
  )
  private let gptLive = ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: true)
  private let grok = ServerVoiceModel(model: "grok-voice-1", provider: "xai", available: true)
  private let geminiLive = ServerVoiceModel(model: "gemini-3.8-live", provider: "google", available: true)

  private func resetSharedState() {
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.callVoice) var callVoice = .default
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord] = [:]
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport] = [:]
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    @Shared(.voiceModelsEpochs) var voiceModelsEpochs: [String: Int]
    $voiceModelsEpochs.withLock { $0 = [:] }
    $voiceModels.withLock { $0 = [:] }
    $voiceModeEnabled.withLock { $0 = false }
    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .default }
    $apiKey.withLock { $0 = nil }
    $xaiAPIKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
    $transcripts.withLock { $0 = [:] }
    $serverVoiceProvider.withLock { $0 = .openAI }
    $voiceServer.withLock { $0 = .automatic }
    $supportByServer.withLock { $0 = [:] }
    $savedServers.withLock { $0 = [] }
    $savedServer.withLock { $0 = nil }
  }

  /// `servers` saved and `server` the one in use, with `choice` in Voice Server.
  private func save(_ servers: [OpenCodeServer], choice: VoiceServerChoice = .automatic) {
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    @Shared(.voiceServerChoice) var voiceServer
    $savedServers.withLock { $0 = servers }
    $savedServer.withLock { $0 = server }
    $voiceServer.withLock { $0 = choice }
  }

  /// `servers` already said they hold a GPT-Live key, so a call asks no models first.
  private func knowReady(_ servers: [OpenCodeServer]) {
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    $voiceModels.withLock { answers in
      for server in servers { answers[server.persistenceID] = .listed([gptLive]) }
    }
  }

  private func setSupport(_ support: [String: ServerVoiceSupport]) {
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport]
    $supportByServer.withLock { $0 = support }
  }

  private func savePhoneKey() {
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    $apiKey.withLock { $0 = "sk-phone" }
    $verifiedKeyFingerprint.withLock { $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID) }
  }

  // MARK: Which servers offer it

  /// The documented model list decodes. A server can broker a call only with
  /// a key for GPT-Live, Realtime or Gemini Live: Grok alone never counts.
  @Test func aServerOffersVoiceWithAKeyForAModelItCanBroker() throws {
    let list = Data("""
    { "data": { "models": [
      { "model": "gpt-live-1", "provider": "openai", "transports": ["webrtc"], "available": false },
      { "model": "gpt-realtime-2.1", "provider": "opencode", "transports": ["webrtc"], "available": false },
      { "model": "grok-voice-1", "provider": "xai", "transports": ["websocket"], "available": true },
      { "model": "gemini-3.8-live", "provider": "google", "transports": ["websocket"], "available": false }
    ], "default": "gpt-live-1" } }
    """.utf8)
    let models = try JSONDecoder().decode(ServerVoiceModels.Envelope.self, from: list).data.models
    #expect(models == [
      ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: false),
      ServerVoiceModel(model: "gpt-realtime-2.1", provider: "opencode", available: false),
      ServerVoiceModel(model: "grok-voice-1", provider: "xai", available: true),
      ServerVoiceModel(model: "gemini-3.8-live", provider: "google", available: false),
    ])
    #expect(!ServerVoiceModels.offers(.openAI(.gptLive), in: models), "Only Grok has a key")
    #expect(ServerVoiceModels.offers(.openAI(.gptLive), in: [ServerVoiceModel(model: "gpt-live-1", available: true)]))
    #expect(
      ServerVoiceModels.offers(.openAI(.gptLive), in: [ServerVoiceModel(model: "gpt-live-1.1", available: true)]),
      "A server listing either GPT-Live version brokers the phone's gpt-live-1.1 calls"
    )
    #expect(ServerVoiceModels.offers(.openAI(.realtime), in: [ServerVoiceModel(model: "gpt-realtime-2.1", available: true)]))
    #expect(ServerVoiceModels.offers(.geminiLive, in: [ServerVoiceModel(model: "gemini-3.8-live", available: true)]))
    #expect(!ServerVoiceModels.offers(.openAI(.gptLive), in: [ServerVoiceModel(model: "gpt-live-1", available: false)]))
    #expect(!ServerVoiceModels.offers(.openAI(.gptLive), in: []), "A server without the list (a 404)")
  }

  /// The models come from `GET /api/experimental/voice/models`. A server
  /// without the route (404) offers none; one that doesn't answer, or
  /// answers otherwise, says nothing.
  @Test func onlyAnAnswerSaysWhichModelsAServerHas() async throws {
    func ask(_ reply: WireFixture.Reply) async -> ([ServerVoiceModel]?, [WireFixture.Request]) {
      let fixture = WireFixture(scheme: "http") { _ in reply }
      defer { fixture.close() }
      return (await ServerVoiceClient.liveValue.models(fixture.server), fixture.requests)
    }
    let list = #"{ "data": { "models": [{ "model": "gpt-live-1", "provider": "openai", "transports": ["webrtc"], "available": true }], "default": "gpt-live-1" } }"#

    let (models, requests) = await ask(.json(status: 200, body: list))
    #expect(models == [gptLive])
    #expect(try #require(requests.first).route == "GET /api/experimental/voice/models")
    #expect(try #require(requests.first).timeoutInterval == ServerVoiceModels.timeout)
    #expect(await ask(.status(404)).0 == [])
    #expect(await ask(.status(503)).0 == nil)
    #expect(await ask(.json(status: 200, body: "<html>Sign in</html>")).0 == nil)
    #expect(await ask(.failure(.notConnectedToInternet)).0 == nil)
    #expect(await ask(.failure(.timedOut)).0 == nil)
  }

  /// Settings › Voice asks only the connected server; opening Voice Provider
  /// asks the other saved servers, and it lists the ones ready to take calls:
  /// not a Grok-only server (No key) or one without the list (Update
  /// OpenCode). A server that doesn't answer next time reads as offline.
  @Test func settingsAsksTheConnectedServerAndTheProviderPageAsksTheOthers() async {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio, grokBox, oldBox])
    let clock = TestClock()
    let round = LockIsolated(1)
    let asked = LockIsolated<[String]>([])
    let server = server, studio = studio, grokBox = grokBox, gptLive = gptLive, grok = grok, geminiLive = geminiLive
    let order = [server, studio, grokBox, oldBox].map(\.persistenceID)
    let store = TestStore(initialState: VoiceSettingsFeature.State(server: server)) {
      VoiceSettingsFeature()
    } withDependencies: {
      $0.serverVoice.models = { requested in
        asked.withValue { $0.append(requested.persistenceID) }
        // Each answers a second after the one before it, so answers arrive in order.
        try? await clock.sleep(for: .seconds((order.firstIndex(of: requested.persistenceID) ?? 0) + 1))
        switch requested.persistenceID {
        case server.persistenceID: return [gptLive]
        case studio.persistenceID: return round.value == 1 ? [gptLive] : nil
        case grokBox.persistenceID: return round.value == 1 ? [grok] : [grok, geminiLive]
        default: return []
        }
      }
    }
    #expect(store.state.providerCatalog.others.isEmpty)
    #expect(store.state.providerCatalog.unavailable.isEmpty, "Servers not heard from aren't listed")

    await store.send(.task)
    await clock.advance(by: .seconds(1))
    await store.receive(.voiceModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([gptLive]))) {
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([gptLive]) }
    }
    await clock.advance(by: .seconds(10))
    #expect(asked.value == [server.persistenceID], "Settings › Voice leaves the other saved servers alone")
    #expect(store.state.providerCatalog.unavailable.isEmpty)

    await store.send(.providerPageAppeared)
    await clock.advance(by: .seconds(2))
    await store.receive(.voiceModelsLoaded(serverID: studio.persistenceID, asked: 0, .listed([gptLive]))) {
      $0.$voiceModelsByServer.withLock { $0[studio.persistenceID] = .listed([gptLive]) }
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.voiceModelsLoaded(serverID: grokBox.persistenceID, asked: 0, .listed([grok]))) {
      $0.$voiceModelsByServer.withLock { $0[grokBox.persistenceID] = .listed([grok]) }
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.voiceModelsLoaded(serverID: oldBox.persistenceID, asked: 0, .listed([]))) {
      $0.$voiceModelsByServer.withLock { $0[oldBox.persistenceID] = .listed([]) }
    }
    #expect(asked.value.sorted() == order.sorted())
    var catalog = store.state.providerCatalog
    #expect(catalog.active.name == "OpenAI on My Mac")
    #expect(catalog.active.state == .ready)
    #expect(catalog.isAutomatic)
    #expect(catalog.others.map(\.name) == ["OpenAI on Studio"])
    #expect(catalog.unavailable.map(\.title) == ["Grok Box", "Old Box"])
    #expect(catalog.unavailable.map(\.state) == [.noKey, .needsUpdate])

    round.setValue(2)
    await store.send(.task)
    await clock.advance(by: .seconds(1))
    await store.receive(.voiceModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([gptLive])))
    await store.send(.providerPageAppeared)
    await clock.advance(by: .seconds(2))
    await store.receive(.voiceModelsLoaded(serverID: studio.persistenceID, asked: 0, .noAnswer)) {
      $0.$voiceModelsByServer.withLock { $0[studio.persistenceID] = .noAnswer }
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.voiceModelsLoaded(serverID: grokBox.persistenceID, asked: 0, .listed([grok, geminiLive]))) {
      $0.$voiceModelsByServer.withLock { $0[grokBox.persistenceID] = .listed([grok, geminiLive]) }
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.voiceModelsLoaded(serverID: oldBox.persistenceID, asked: 0, .listed([])))
    #expect(asked.value.count == 8)
    catalog = store.state.providerCatalog
    #expect(catalog.others.map(\.name) == ["Gemini Live on Grok Box"])
    #expect(catalog.others.map(\.choice) == [VoiceServerChoice(grokBox)])
    #expect(catalog.unavailable.map(\.title) == ["Studio", "Old Box"])
    #expect(catalog.unavailable.map(\.state) == [.offline, .needsUpdate])
    await store.finish()
  }

  /// A picked server brokers before its check answers. A pick that's no
  /// longer saved chooses automatically; This iPhone brokers nothing.
  @Test func aPickBrokersAndAStaleOneChoosesAutomatically() {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio], choice: VoiceServerChoice(studio))
    let settings = VoiceSettingsFeature.State(server: server)
    #expect(settings.broker.isEnabled && settings.broker.server == studio && !settings.broker.isAutomatic)
    #expect(settings.providerCatalog.active.placeName == "Studio")
    #expect(!settings.providerCatalog.isAutomatic)

    let onStudio = VoiceSettingsFeature.State(server: studio)
    #expect(onStudio.broker.server == studio)

    @Shared(.savedServers) var savedServers
    $savedServers.withLock { $0 = [server] }
    #expect(settings.broker.server == server)
    #expect(settings.broker.isAutomatic)
    #expect(settings.providerCatalog.isAutomatic)

    settings.$voiceServer.withLock { $0 = .phone }
    #expect(!settings.broker.isEnabled && settings.broker.server == nil)
    #expect(settings.providerCatalog.active.name == "Your OpenAI Account on This iPhone")
    #expect(settings.providerCatalog.active.state == .noKey)
  }

  // MARK: Who pays

  /// A broker that lists the call's model as OpenCode's starts it through its
  /// OpenCode Console connection, so the key row names OpenCode and the footer
  /// the workspace it bills. Any other answer keeps the provider's key.
  @Test func theKeyRowNamesOpenCodeWhenTheBrokerHostsTheCallThroughIt() {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio])
    let hosted = ServerVoiceModel(model: "gpt-live-1", provider: "opencode", available: true)
    let settings = VoiceSettingsFeature.State(server: server)
    settings.$voiceModelsByServer.withLock { $0 = [server.persistenceID: .listed([hosted]), studio.persistenceID: .listed([gptLive])] }
    #expect(settings.keySource == .openCode)
    #expect(settings.keyRowTitle == "Key on Your Server")
    #expect(settings.keyBadgeTitle == "OpenCode")
    #expect(settings.keySource.footer == "Calls are billed to your server’s OpenCode Console workspace.")

    settings.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([ServerVoiceModel(model: "gpt-live-1", provider: "opencode", available: false)]) }
    #expect(settings.keySource == .server(providerName: "OpenAI"), "A listing without the connection")
    settings.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([hosted]) }

    settings.$voiceEngine.withLock { $0 = .realtime }
    #expect(settings.keySource == .server(providerName: "OpenAI"), "OpenCode hosts only GPT-Live there")
    #expect(settings.keySource.footer == "Calls use your server’s OpenAI key.")
    settings.$voiceEngine.withLock { $0 = .gptLive }

    settings.$voiceServer.withLock { $0 = VoiceServerChoice(studio) }
    #expect(settings.keySource == .server(providerName: "OpenAI"), "Studio brokers with its own OpenAI key")

    settings.$voiceServer.withLock { $0 = .phone }
    #expect(settings.keySource == .phone(.openAI))
  }

  // MARK: The choice

  /// Home saves Voice Server and asks the server it names whether it brokers
  /// calls, keeping the answer under that server: the chosen one, the
  /// connected one once the chosen one is gone, and none for This iPhone.
  @Test func homeSavesTheChoiceAndAsksTheServerItNames() async {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio])
    let asked = LockIsolated<[String]>([])
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server)) {
      HomeSettingsFeature()
    } withDependencies: {
      $0.serverVoice.models = { _ in nil }
      $0.serverVoice.checkSupport = { requested in
        asked.withValue { $0.append(requested.persistenceID) }
        return .supported
      }
    }
    @Shared(.voiceServerChoice) var choice
    @Shared(.serverVoiceSupportByServer) var support: [String: ServerVoiceSupport]

    await store.send(.voiceServerChanged(VoiceServerChoice(studio)))
    #expect(choice == VoiceServerChoice(studio))
    await store.send(.checkServerVoiceSupport)
    await store.receive(.serverVoiceSupportLoaded(serverID: studio.persistenceID, .supported))
    #expect(support == [studio.persistenceID: .supported])

    await store.send(.voiceServerChanged(.phone))
    #expect(choice == .phone)
    await store.send(.checkServerVoiceSupport)

    // A pick no longer saved chooses automatically, which reads the
    // connected server's models; one that doesn't answer reads as offline.
    await store.send(.voiceServerChanged(.saved(serverID: "srv_gone")))
    await store.send(.checkServerVoiceSupport)
    await store.receive(.voiceModelsLoaded(serverID: server.persistenceID, asked: 0, .noAnswer))
    await store.receive(.serverVoiceSupportLoaded(serverID: server.persistenceID, .supported))
    #expect(asked.value == [studio.persistenceID, server.persistenceID])
    #expect(support == [studio.persistenceID: .supported, server.persistenceID: .supported])
    await store.finish()
  }

  /// Settings, the session and Home route by the chosen server's support,
  /// never the connected server's. A picked server without the voice routes
  /// fails rather than move to the phone's key.
  @Test func everyEntryPointRoutesByTheChosenServersSupport() {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio], choice: VoiceServerChoice(studio))
    savePhoneKey()
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    $voiceModeEnabled.withLock { $0 = true }
    let settings = VoiceSettingsFeature.State(server: server)
    let preferences = VoiceRoutePreferences()

    setSupport([server.persistenceID: .supported, studio.persistenceID: .unsupported])
    #expect(settings.route == .unavailable(.serverUnsupported))
    #expect(settings.providerCatalog.active.state == .needsUpdate)
    #expect(SessionFeature.State(server: server, session: session).voiceRoute == .unavailable(.serverUnsupported))
    #expect(preferences.route(server: server) == .unavailable(.serverUnsupported))

    setSupport([server.persistenceID: .unsupported, studio.persistenceID: .supported])
    #expect(settings.route == .server(.openAI(.gptLive)))
    #expect(settings.keySource == .server(providerName: "OpenAI"))
    #expect(SessionFeature.State(server: server, session: session).voiceRoute == .server(.openAI(.gptLive)))
    #expect(preferences.route(server: server) == .server(.openAI(.gptLive)))
  }

  // MARK: Calls

  /// A chosen saved server is asked, keeps its support and brokers the
  /// session (`config.serverVoice`). The call's target, recent messages and
  /// transcript stay on the call's own server.
  @Test func aChosenServerBrokersTheCallWhileItsWorkStaysOnTheCallsServer() async {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio], choice: VoiceServerChoice(studio))
    knowReady([studio])
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let probed = LockIsolated<[String]>([])
    let read = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { requested in
        probed.withValue { $0.append(requested.persistenceID) }
        return .supported
      }
      $0.voiceWork.recentMessages = { requested, _, _ in
        read.withValue { $0.append(requested.persistenceID) }
        return []
      }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        configs.withValue { $0.append(config) }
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
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[studio.persistenceID] = .supported }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.openAI(.gptLive)), usesDelegator: false))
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

    #expect(probed.value == [studio.persistenceID])
    #expect(read.value == [server.persistenceID])
    #expect(configs.value.map(\.serverVoice) == [studio])
  }

  /// What a call knew of one broker's support isn't another's: with the
  /// choice back on the connected server, the next start asks it.
  @Test func theNextStartAsksANewBrokerAfresh() async {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio])
    knowReady([server])
    var state = VoiceFeature.State(server: server, session: session)
    state.serverVoiceBroker = studio
    state.serverVoiceSupport = .supported
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let probed = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.serverVoice.checkSupport = { requested in
        probed.withValue { $0.append(requested.persistenceID) }
        return .supported
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, config in
        configs.withValue { $0.append(config) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.serverVoiceBroker = nil
      $0.serverVoiceSupport = .unknown
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.openAI(.gptLive)), usesDelegator: false))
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

    #expect(probed.value == [server.persistenceID])
    #expect(configs.value.map(\.serverVoice) == [server])
  }

  /// This iPhone: with Server Voice on, calls use the phone's own key with no
  /// probe or broker, as Settings, the session and Home agree. Without a key
  /// nothing offers a call.
  @Test func thisIPhoneUsesThePhonesOwnKey() async {
    resetSharedState()
    defer { resetSharedState() }
    save([server, studio], choice: .phone)
    setSupport([server.persistenceID: .supported, studio.persistenceID: .supported])
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    $voiceModeEnabled.withLock { $0 = true }
    #expect(VoiceSettingsFeature.State(server: server).route == .unavailable(.missingPhoneKey(.gptLive)))
    #expect(SessionFeature.State(server: server, session: session).voiceRoute == .unavailable(.missingPhoneKey(.gptLive)))
    #expect(!VoiceRoutePreferences().isAvailable(server: server))

    savePhoneKey()
    let settings = VoiceSettingsFeature.State(server: server)
    #expect(settings.route == .phoneKey(.gptLive))
    #expect(settings.keySource == .phone(.openAI))
    #expect(SessionFeature.State(server: server, session: session).voiceRoute == .phoneKey(.gptLive))
    #expect(VoiceRoutePreferences().route(server: server) == .phoneKey(.gptLive))

    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.serverVoice.checkSupport = { _ in
        Issue.record("This iPhone asks no server")
        return .supported
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key == "sk-phone")
        configs.withValue { $0.append(config) }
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

    #expect(configs.value.map(\.serverVoice) == [nil])
  }

  /// A chosen server that's no longer saved: calls go through the connected
  /// server, as they do by default.
  @Test func aChoiceNoLongerSavedBrokersThroughTheConnectedServer() async {
    resetSharedState()
    defer { resetSharedState() }
    save([server], choice: VoiceServerChoice(studio))
    setSupport([server.persistenceID: .supported])
    knowReady([server])
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.serverVoice.checkSupport = { _ in
        Issue.record("The connected server's support is known")
        return .supported
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        configs.withValue { $0.append(config) }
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
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 4_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 4_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))

    #expect(configs.value.map(\.serverVoice) == [server])
  }
}
