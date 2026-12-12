import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct VoiceRouteTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "route", title: "Routing", projectID: "p", directory: "/project", updatedAt: .distantPast)

  /// 192 combinations. Expected precedence is tabulated independently of the resolver:
  /// Grok always phone; active Gemini always server; a broker whose support is
  /// supported/undetermined owns remaining OpenAI; confirmed 404 falls back.
  @Test func completePrecedenceTable() {
    var count = 0
    for engine in VoiceEngine.allCases {
      for provider in ServerVoiceProvider.allCases {
        for enabled in [false, true] {
          for support in [ServerVoiceSupport.unknown, .checking, .supported, .unsupported] {
            for openAI in [false, true] {
              for xai in [false, true] {
                let expected: VoiceRoute
                switch (engine, enabled, provider, support) {
                case (.grok, _, _, _):
                  expected = xai ? .phoneKey(.grok) : .unavailable(.missingPhoneKey(.grok))
                case (_, true, .geminiLive, .unsupported):
                  expected = .unavailable(.serverUnsupported)
                case (_, true, .geminiLive, _):
                  expected = .server(.geminiLive)
                case (_, true, _, .unknown), (_, true, _, .checking), (_, true, _, .supported):
                  expected = .server(.openAI(engine == .gptLive ? .gptLive : .realtime))
                default:
                  expected = openAI ? .phoneKey(engine) : .unavailable(.missingPhoneKey(engine))
                }
                let route = VoiceRoute.resolve(
                  selectedEngine: engine,
                  serverVoiceEnabled: enabled, serverVoiceProvider: provider, serverVoiceSupport: support,
                  hasOpenAIKey: openAI, hasXAIKey: xai
                )
                #expect(route == expected)
                #expect(route.warmsPhoneConnection == (expected == .phoneKey(.gptLive)))
                count += 1
              }
            }
          }
        }
      }
    }
    #expect(count == 192)
  }

  /// Restores the real shared values, including any prior test's values.
  func preserveSettings() -> () -> Void {
    let state = VoiceRoutePreferences()
    let enabled = state.enabled, engine = state.engine, openAI = state.openAIKey, xai = state.xaiKey
    let provider = state.provider, support = state.support
    let voiceServer = state.voiceServer
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    let oldTranscripts = transcripts, oldModels = voiceModels
    state.$enabled.withLock { $0 = true }
    state.$engine.withLock { $0 = .gptLive }
    state.$openAIKey.withLock { $0 = nil }
    state.$xaiKey.withLock { $0 = nil }
    state.$provider.withLock { $0 = .openAI }
    state.$voiceServer.withLock { $0 = .automatic }
    state.$support.withLock { $0 = [:] }
    $transcripts.withLock { $0 = [:] }
    $voiceModels.withLock { $0 = [:] }
    return {
      state.$enabled.withLock { $0 = enabled }
      state.$engine.withLock { $0 = engine }
      state.$openAIKey.withLock { $0 = openAI }
      state.$xaiKey.withLock { $0 = xai }
      state.$provider.withLock { $0 = provider }
      state.$voiceServer.withLock { $0 = voiceServer }
      state.$support.withLock { $0 = support }
      $transcripts.withLock { $0 = oldTranscripts }
      $voiceModels.withLock { $0 = oldModels }
    }
  }

  /// A stored Gemini choice has no effect while This iPhone takes calls:
  /// GPT-Live needs the phone's key, and Settings, the session and Home agree.
  @Test func inactiveGeminiNeverDisablesThePhoneKeyAcrossEntryPoints() {
    let restore = preserveSettings(); defer { restore() }
    let preferences = VoiceRoutePreferences()
    preferences.$voiceServer.withLock { $0 = .phone }
    preferences.$provider.withLock { $0 = .geminiLive }
    #expect(!SessionFeature.State(server: server, session: session).isVoiceAvailable)
    #expect(!preferences.isAvailable(server: server))

    preferences.$openAIKey.withLock { $0 = "sk-phone" }
    let settings = VoiceSettingsFeature.State(server: server)
    let detail = SessionFeature.State(server: server, session: session)
    #expect(settings.keySource == .phone(.openAI))
    #expect(settings.keyRowTitle == "OpenAI Key")
    #expect(detail.isVoiceAvailable)
    #expect(preferences.isAvailable(server: server))
    #expect(detail.voiceRoute.warmsPhoneConnection)
  }

  @Test func grokSuppressesUnrelatedServerErrors() {
    let restore = preserveSettings(); defer { restore() }
    let preferences = VoiceRoutePreferences()
    preferences.$support.withLock { $0[server.persistenceID] = .unsupported }
    let settings = VoiceSettingsFeature.State(server: server)
    preferences.$engine.withLock { $0 = .grok }
    #expect(settings.keySource == .phone(.xAI))
    #expect(settings.keyRowTitle == "xAI Key")
    #expect(!SessionFeature.State(server: server, session: session).isVoiceAvailable)
    preferences.$xaiKey.withLock { $0 = "xai-test" }
    #expect(SessionFeature.State(server: server, session: session).isVoiceAvailable)
  }

  @Test(arguments: [VoiceEngine.grok, .gptLive, .realtime])
  func serverEnabledStartupUsesResolvedModelAndCredentials(engine: VoiceEngine) async throws {
    let restore = preserveSettings(); defer { restore() }
    let preferences = VoiceRoutePreferences()
    preferences.$engine.withLock { $0 = engine }
    preferences.$provider.withLock { $0 = .geminiLive }
    preferences.$xaiKey.withLock { $0 = "xai-test" }
    // The server already said it holds a Gemini Live key.
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    $voiceModels.withLock {
      $0[server.persistenceID] = .listed([ServerVoiceModel(model: "gemini-3.8-live", provider: "google", available: true)])
    }
    let route: VoiceRoute = engine == .grok ? .phoneKey(.grok) : .server(.geminiLive)
    var state = VoiceFeature.State(server: server, session: session)
    state.serverVoiceSupport = .supported
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let directory = FileManager.default.temporaryDirectory.appending(path: "voice-route-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    let logID = UUID()
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.uuid = .constant(logID)
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.realtimePreflight.verify = { key, model in
        #expect(engine == .grok && key == "xai-test" && model == VoiceEngine.grok.modelID)
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.serverVoice.checkSupport = { _ in Issue.record("No probe needed"); return .unsupported }
      $0.voiceCall.start = { key, config in
        #expect(key == (engine == .grok ? "xai-test" : ""))
        configs.withValue { $0.append(config) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }
    await store.send(.start) {
      $0.callLogID = logID
      $0.startedTarget = state.target
      $0.activeRoute = route
      $0.activeVoice = state.callVoice.resolved(for: engine)
      if engine != .grok {
        $0.diagnosesFailure = true
        $0.callPlace = VoiceCallPlace(name: "Localhost", brand: .gemini)
      }
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 100)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.callLogID = nil
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 100), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))
    await store.finish()
    let config = try #require(configs.value.first)
    #expect(config.engine == route.engine)
    #expect(config.serverVoice == (engine == .grok ? nil : server))
    #expect(recorder.list().first?.engine == route.logEngine)
    if engine != .grok {
      #expect(config.instructions.contains("Gemini Live (gemini-3.8-live) from Google"))
      #expect(!config.instructions.contains("voice layer is the Realtime model"))
    }
  }

  @Test func retargetUsesTheStartedRouteEvenAfterSettingsChange() async {
    let restore = preserveSettings(); defer { restore() }
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesDelegator = true
    // A phone-key call must not start updating a server delegator just because
    // Server Voice is switched on mid-call.
    state.activeRoute = .phoneKey(.gptLive)
    let updates = LockIsolated(0)
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in }
      $0.voiceCall.updateDelegatorInstructions = { _ in updates.withValue { $0 += 1 } }
    }
    await store.send(.targetChanged)
    await store.finish()
    #expect(updates.value == 0)
  }

  @Test(arguments: [false, true])
  func hangingUpDuringProbeOrPreflightNeverStartsTheCall(probing: Bool) async {
    let restore = preserveSettings(); defer { restore() }
    let preferences = VoiceRoutePreferences()
    preferences.$openAIKey.withLock { $0 = "test-phone" }
    if !probing { preferences.$voiceServer.withLock { $0 = .phone } }
    let clock = TestClock()
    let entered = AsyncStream.makeStream(of: Void.self)
    defer { entered.continuation.finish() }
    let state = VoiceFeature.State(server: server, session: session)
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.serverVoice.checkSupport = { _ in
        entered.continuation.yield(())
        try? await clock.sleep(for: .seconds(60))
        return .supported
      }
      $0.realtimePreflight.verify = { _, _ in
        entered.continuation.yield(())
        try? await clock.sleep(for: .seconds(60))
      }
      $0.voiceCall.start = { _, _ in
        Issue.record("A cancelled startup must never open a call")
        throw CancellationError()
      }
      $0.voiceCall.end = {}
    }
    await store.send(.start) {
      $0.startedTarget = state.target
      $0.activeRoute = probing ? .server(.openAI(.gptLive)) : .phoneKey(.gptLive)
      $0.activeVoice = .marin
      $0.diagnosesFailure = true
      if probing {
        $0.callPlace = VoiceCallPlace(name: "Localhost", brand: .openAI)
      }
    }
    var iterator = entered.stream.makeAsyncIterator()
    await iterator.next()
    await store.send(.endTapped) {
      $0.phase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 100), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))
    await store.finish()
  }

  /// The server brokers the call's own session and hands back its SDP answer.
  @Test func theServerBrokerSendsTheCallsSessionAndReturnsItsAnswer() async throws {
    let config = LiveSessionConfig(instructions: "context")
    let expectedRequest = ServerVoiceSessionRequest(
      model: config.model, session: config.sessionPayload(includeAudioFormat: false),
      transport: .webrtc(sdp: "offer", dcid: Int(LiveRTC.dataChannelID))
    )
    try await withDependencies {
      $0.serverVoice.createSession = { requested, request in
        #expect(requested == server)
        #expect(request == expectedRequest)
        return .webrtc(sdp: "server-answer")
      }
    } operation: {
      let answer = try await VoiceBrokerTransport(server: server).exchange(config: config, sdp: "offer")
      #expect(answer == "server-answer")
    }
  }

  /// A refusal keeps its status: 0 when the server didn't answer, 404 without
  /// the voice route, otherwise the server's own.
  @Test func serverBrokerRejectsWrongTransportAndPreservesRefusals() async {
    let refusals: [(ServerVoiceError, LiveRTCRejected)] = [
      (.unsupportedRoute, LiveRTCRejected(status: 404, message: ServerVoiceError.unsupportedServerNotice)),
      (
        .rejected(status: 0, message: "Couldn’t start voice: The network connection was lost."),
        LiveRTCRejected(status: 0, message: "Couldn’t start voice: The network connection was lost.")
      ),
      (
        .rejected(status: 503, message: "Couldn’t start voice: Voice needs an OpenAI API key on the server"),
        LiveRTCRejected(status: 503, message: "Couldn’t start voice: Voice needs an OpenAI API key on the server")
      ),
    ]
    for (error, rejected) in refusals {
      await withDependencies {
        $0.serverVoice.createSession = { _, _ in throw error }
      } operation: {
        await #expect(throws: rejected) {
          try await VoiceBrokerTransport(server: server).exchange(config: LiveSessionConfig(instructions: "test"), sdp: "offer")
        }
      }
    }
    await withDependencies {
      $0.serverVoice.createSession = { _, _ in .websocket(url: "unused", token: "unused", expiresAt: nil) }
    } operation: {
      await #expect(throws: LiveRTCRejected(status: 0, message: ServerVoiceError.invalidResponse.localizedDescription)) {
        try await VoiceBrokerTransport(server: server).exchange(config: LiveSessionConfig(instructions: "test"), sdp: "offer")
      }
    }
  }
}
