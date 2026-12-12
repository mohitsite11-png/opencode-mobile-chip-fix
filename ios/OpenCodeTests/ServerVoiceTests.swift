import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
@Suite("Server Voice and Gemini Live", .serialized)
struct ServerVoiceTests {
  private let server = OpenCodeServer(
    url: "http://127.0.0.1:4096",
    username: "opencode",
    password: "secret"
  )
  private let session = OpenCodeSession(
    id: "ses_voice",
    title: "Server Voice",
    projectID: "proj_1",
    directory: "/Users/kit/code/open-source/opencode-ios",
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
  )

  private func resetSharedVoiceState() {
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var serverVoiceSupportByServer: [String: ServerVoiceSupport] = [:]
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    @Shared(.voiceModelsEpochs) var voiceModelsEpochs: [String: Int]
    $voiceModelsEpochs.withLock { $0 = [:] }
    $voiceModels.withLock { $0 = [:] }
    @Shared(.callVoice) var callVoice = .marin
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord] = [:]
    $voiceEngine.withLock { $0 = .gptLive }
    $serverVoiceProvider.withLock { $0 = .openAI }
    $voiceServer.withLock { $0 = .automatic }
    $serverVoiceSupportByServer.withLock { $0 = [:] }
    $callVoice.withLock { $0 = .marin }
    $apiKey.withLock { $0 = nil }
    $xaiAPIKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
    $transcripts.withLock { $0 = [:] }
  }

  /// `server` already said it holds keys for every call, so a call asks no models first.
  private func knowReady() {
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    $voiceModels.withLock {
      $0[server.persistenceID] = .listed(["gpt-live-1", "gpt-realtime-2", "gemini-3.8-live"].map {
        ServerVoiceModel(model: $0, provider: nil, available: true)
      })
    }
  }

  @Test func openAPIDetectsWhetherServerSupportsVoiceSessionEndpoint() async {
    let supportedSpec = Data("""
    {
      "openapi": "3.1.0",
      "paths": {
        "/api/info": { "get": {} },
        "/api/experimental/voice/session": { "post": {} }
      }
    }
    """.utf8)
    let unsupportedSpec = Data("""
    {
      "openapi": "3.1.0",
      "paths": {
        "/api/info": { "get": {} },
        "/api/session": { "get": {} }
      }
    }
    """.utf8)

    #expect(ServerVoiceSupportDetector.support(openAPIJSON: supportedSpec) == .supported)
    #expect(ServerVoiceSupportDetector.support(openAPIJSON: unsupportedSpec) == .unsupported)
    #expect(ServerVoiceSupportDetector.support(openAPIJSON: Data("not-json".utf8)) == .unknown)

    let invalidServer = OpenCodeServer(url: "://invalid", username: "", password: "")
    let invalidURLResult = await ServerVoiceClient.liveValue.checkSupport(invalidServer)
    #expect(invalidURLResult == .unknown)

    let unreachableServer = OpenCodeServer(url: "http://127.0.0.1:1", username: "", password: "")
    // Loopback port 1 refuses the connection: a real transport error, never off the device.
    let transportErrorResult = await TestNetworkBlock.withRealNetworkAllowed {
      await ServerVoiceClient.liveValue.checkSupport(unreachableServer)
    }
    #expect(transportErrorResult == .unknown)
  }

  @Test func serverVoiceRequestAndResponseShapesMatchServerContract() throws {
    let webrtcRequest = ServerVoiceSessionRequest(
      model: "gpt-live-1.1",
      session: .object(["instructions": .string("Be concise.")]),
      transport: .webrtc(sdp: "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n", dcid: 4)
    )
    let webrtcData = try JSONEncoder().encode(webrtcRequest)
    let webrtcJSON = try JSONDecoder().decode(RealtimeJSON.self, from: webrtcData)
    #expect(webrtcJSON["model"] == .string("gpt-live-1.1"))
    #expect(webrtcJSON["session"]?["instructions"] == .string("Be concise."))
    #expect(webrtcJSON["transport"]?["type"] == .string("webrtc"))
    #expect(webrtcJSON["transport"]?["sdp"] == .string("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n"))
    #expect(webrtcJSON["transport"]?["dcid"] == .number(4))

    let wsRequest = ServerVoiceSessionRequest(
      model: "gemini-3.8-live",
      session: nil,
      transport: .websocket
    )
    let wsData = try JSONEncoder().encode(wsRequest)
    let wsJSON = try JSONDecoder().decode(RealtimeJSON.self, from: wsData)
    #expect(wsJSON["model"] == .string("gemini-3.8-live"))
    #expect(wsJSON["session"] == nil)
    #expect(wsJSON["transport"]?["type"] == .string("websocket"))

    let webrtcResponseJSON = Data("""
    {
      "data": {
        "transport": {
          "type": "webrtc",
          "sdp": "v=0\\r\\na=answer\\r\\n"
        }
      }
    }
    """.utf8)
    let webrtcEnvelope = try JSONDecoder().decode(ServerVoiceSessionEnvelope.self, from: webrtcResponseJSON)
    #expect(webrtcEnvelope.data.transport == .webrtc(sdp: "v=0\r\na=answer\r\n"))

    let wsResponseJSON = Data("""
    {
      "data": {
        "transport": {
          "type": "websocket",
          "url": "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained",
          "token": "auth_tokens/ephemeral-123",
          "expiresAt": 1760800000
        }
      }
    }
    """.utf8)
    let wsEnvelope = try JSONDecoder().decode(ServerVoiceSessionEnvelope.self, from: wsResponseJSON)
    #expect(
      wsEnvelope.data.transport == .websocket(
        url: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained",
        token: "auth_tokens/ephemeral-123",
        expiresAt: 1_760_800_000
      )
    )
  }

  @Test func serverVoiceErrorMappingFormatsMissingServerKeyAnd404Fallback() {
    let notFound = ServerVoiceError.fromHTTPResponse(statusCode: 404, data: Data("Not Found".utf8))
    #expect(notFound == .unsupportedRoute)
    #expect(notFound.localizedDescription == "This server needs a newer OpenCode for voice calls")

    let missingOpenAIKeyBody = Data("""
    {
      "name": "ServiceUnavailableError",
      "message": "Voice needs an OpenAI API key on the server (a stored key or OPENAI_API_KEY). ChatGPT sign-in can't start voice sessions."
    }
    """.utf8)
    let missingOpenAI = ServerVoiceError.fromHTTPResponse(statusCode: 503, data: missingOpenAIKeyBody)
    #expect(
      missingOpenAI == .rejected(
        status: 503,
        message: "Couldn’t start voice: Voice needs an OpenAI API key on the server (a stored key or OPENAI_API_KEY). ChatGPT sign-in can’t start voice sessions."
      )
    )
    #expect(missingOpenAI.localizedDescription.contains("Couldn’t start voice"))
    #expect(missingOpenAI.localizedDescription.contains("Voice needs an OpenAI API key on the server"))

    let nestedErrorBody = Data("""
    {
      "error": {
        "message": "Voice needs a Google API key on the server (a stored key, GEMINI_API_KEY, GOOGLE_GENERATIVE_AI_API_KEY, or GOOGLE_API_KEY)."
      }
    }
    """.utf8)
    let missingGoogle = ServerVoiceError.fromHTTPResponse(statusCode: 503, data: nestedErrorBody)
    #expect(
      missingGoogle.localizedDescription == "Couldn’t start voice: Voice needs a Google API key on the server (a stored key, GEMINI_API_KEY, GOOGLE_GENERATIVE_AI_API_KEY, or GOOGLE_API_KEY)."
    )
  }

  @Test func serverVoiceStartsOpenAIAndGeminiCallsWithoutPhoneKey() async {
    resetSharedVoiceState()
    knowReady()
    let capturedConfigs = LockIsolated<[RealtimeSessionConfig]>([])
    let openAIStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)

    var openAIState = VoiceFeature.State(server: server, session: session)
    openAIState.serverVoiceSupport = .supported
    openAIState.$serverVoiceProvider.withLock { $0 = .openAI }

    let openAIStore = TestStore(initialState: openAIState) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        capturedConfigs.withValue { $0.append(config) }
        openAIStream.continuation.yield(.connected)
        return openAIStream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { openAIStream.continuation.finish() }
    }

    await openAIStore.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "Server 1", brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = false
    }
    await openAIStore.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
      $0.replyWatch.callPhase = .live
    }
    openAIStream.continuation.finish()
    await openAIStore.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(
          endedAt: Date(timeIntervalSince1970: 1_000),
          tail: [],
          log: []
        )
      }
    }
    await openAIStore.receive(.delegate(.ended))

    #expect(capturedConfigs.value.count == 1)
    #expect(capturedConfigs.value[0].serverVoice == server)
    #expect(capturedConfigs.value[0].provider == .openAI)
    #expect(capturedConfigs.value[0].model == "gpt-live-1.1")

    resetSharedVoiceState()
    knowReady()
    let geminiStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    var geminiState = VoiceFeature.State(server: server, session: session)
    geminiState.serverVoiceSupport = .supported
    geminiState.$serverVoiceProvider.withLock { $0 = .geminiLive }

    let geminiStore = TestStore(initialState: geminiState) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        capturedConfigs.withValue { $0.append(config) }
        geminiStream.continuation.yield(.connected)
        return geminiStream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { geminiStream.continuation.finish() }
    }

    await geminiStore.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "Server 1", brand: .gemini)
      $0.activeRoute = .server(.geminiLive)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = false
    }
    await geminiStore.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 2_000)
      $0.replyWatch.callPhase = .live
    }
    geminiStream.continuation.finish()
    await geminiStore.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(
          endedAt: Date(timeIntervalSince1970: 2_000),
          tail: [],
          log: []
        )
      }
    }
    await geminiStore.receive(.delegate(.ended))

    #expect(capturedConfigs.value.count == 2)
    #expect(capturedConfigs.value[1].serverVoice == server)
    #expect(capturedConfigs.value[1].provider == .geminiLive)
    #expect(capturedConfigs.value[1].model == "gemini-3.8-live")
    #expect(capturedConfigs.value[1].tools.map(\.name) == ["delegate", "end_voice_session"])
  }

  @Test func serverVoiceFallsBackToPhoneKeyWhenServerDoesNotSupportEndpoint() async {
    resetSharedVoiceState()
    let capturedStarts = LockIsolated<[(key: String, serverVoice: OpenCodeServer?)]>([])
    let fallbackStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)

    let state = VoiceFeature.State(server: server, session: session)
    state.$apiKey.withLock { $0 = "sk-phone-fallback" }
    state.$verifiedKeyFingerprint.withLock {
      $0 = VoiceKeyFingerprint.make(key: "sk-phone-fallback", model: VoiceEngine.gptLive.modelID)
    }
    state.$serverVoiceProvider.withLock { $0 = .openAI }

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 3_000)
      $0.serverVoice.checkSupport = { _ in .unsupported }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        capturedStarts.withValue { $0.append((key, config.serverVoice)) }
        fallbackStream.continuation.yield(.connected)
        return fallbackStream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { fallbackStream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "Server 1", brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = false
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
      $0.replyWatch.callPhase = .live
    }
    fallbackStream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(
          endedAt: Date(timeIntervalSince1970: 3_000),
          tail: [],
          log: []
        )
      }
    }
    await store.receive(.delegate(.ended))

    #expect(capturedStarts.value.count == 1)
    #expect(capturedStarts.value[0].key == "sk-phone-fallback")
    #expect(capturedStarts.value[0].serverVoice == nil)
  }

  @Test func serverVoiceReprobesOnceWhenUnsupportedAndClearsCacheOnReconnect() async {
    resetSharedVoiceState()
    knowReady()
    let probeCount = LockIsolated(0)
    let callStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)

    // 1. Even if previously marked `.unsupported`, `.start` probes once and
    // upgrades to `.supported` when the server now advertises the route.
    var state = VoiceFeature.State(server: server, session: session)
    state.serverVoiceSupport = .unsupported
    state.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .unsupported }
    state.$serverVoiceProvider.withLock { $0 = .geminiLive }

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 3_500)
      $0.serverVoice.checkSupport = { _ in
        probeCount.withValue { $0 += 1 }
        return .supported
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        #expect(config.serverVoice == server)
        #expect(config.provider == .geminiLive)
        callStream.continuation.yield(.connected)
        return callStream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { callStream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.activeRoute = .unavailable(.serverUnsupported)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = false
    }
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.geminiLive), usesDelegator: false)) {
      $0.activeRoute = .server(.geminiLive)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 3_500)
      $0.replyWatch.callPhase = .live
    }
    callStream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(
          endedAt: Date(timeIntervalSince1970: 3_500),
          tail: [],
          log: []
        )
      }
    }
    await store.receive(.delegate(.ended))
    #expect(probeCount.value == 1)

    // 2. In HomeFeature, transport errors in checkServerVoiceSupport leave the
    // cache `.unknown`, and event-stream `.connected` clears any cached entry.
    resetSharedVoiceState()
    let homeState = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [], activeSessionIDs: [])
    )
    let homeStore = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.serverVoice.checkSupport = { _ in .unknown }
      $0.serverVoice.models = { _ in nil }
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    homeStore.exhaustivity = .off(showSkippedAssertions: false)

    await homeStore.send(.settings(.checkServerVoiceSupport))
    await homeStore.receive(.settings(.serverVoiceSupportLoaded(serverID: server.persistenceID, .unknown)))
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport] = [:]
    #expect(supportByServer[server.persistenceID] == nil)

    await homeStore.send(.settings(.serverVoiceSupportLoaded(serverID: server.persistenceID, .unsupported)))
    #expect(supportByServer[server.persistenceID] == .unsupported)

    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    #expect(voiceModels[server.persistenceID] == .noAnswer)
    await homeStore.send(.serverEvent(.connected))
    #expect(supportByServer[server.persistenceID] == nil)
    #expect(voiceModels[server.persistenceID] == nil, "It answers again: not offline")
    await homeStore.skipInFlightEffects()
  }

  @Test func serverVoiceSurfacesReadableMissingServerKeyError() async {
    resetSharedVoiceState()
    knowReady()
    var state = VoiceFeature.State(server: server, session: session)
    state.serverVoiceSupport = .supported
    state.$serverVoiceProvider.withLock { $0 = .openAI }

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, _ in
        throw ServerVoiceError.fromHTTPResponse(
          statusCode: 503,
          data: Data("""
          {"message":"Voice needs an OpenAI API key on the server (a stored key or OPENAI_API_KEY). ChatGPT sign-in can't start voice sessions."}
          """.utf8)
        )
      }
      $0.voiceCall.end = {}
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "Server 1", brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = false
    }
    await store.receive(
      .callEnded(
        errorMessage: "Couldn’t start voice: Voice needs an OpenAI API key on the server (a stored key or OPENAI_API_KEY). ChatGPT sign-in can’t start voice sessions."
      )
    ) {
      $0.phase = .failed(
        "Couldn’t start voice: Voice needs an OpenAI API key on the server (a stored key or OPENAI_API_KEY). ChatGPT sign-in can’t start voice sessions."
      )
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(
          endedAt: Date(timeIntervalSince1970: 4_000),
          tail: [],
          log: []
        )
      }
    }
  }

  @Test func geminiLiveProtocolEncodesSetupAudioAndToolResponsesAndDecodesFixtures() throws {
    let config = GeminiLiveSessionConfig(
      model: "gemini-3.8-live",
      voice: .marin,
      instructions: "You are a voice coding assistant.",
      tools: VoiceInstructions.tools
    )
    let setupData = try GeminiLiveCommand.setup(config).encoded()
    let setupJSON = try JSONDecoder().decode(RealtimeJSON.self, from: setupData)
    #expect(setupJSON["setup"]?["model"] == .string("models/gemini-3.8-live"))
    #expect(
      setupJSON["setup"]?["generationConfig"]?["responseModalities"]
        == .array([.string("AUDIO")])
    )
    #expect(
      setupJSON["setup"]?["generationConfig"]?["speechConfig"]?["voiceConfig"]?["prebuiltVoiceConfig"]?["voiceName"]
        == .string("Aoede")
    )
    #expect(
      setupJSON["setup"]?["systemInstruction"]?["parts"]
        == .array([.object(["text": .string("You are a voice coding assistant.")])])
    )
    #expect(setupJSON["setup"]?["inputAudioTranscription"] == .object([:]))
    #expect(setupJSON["setup"]?["outputAudioTranscription"] == .object([:]))
    #expect(
      setupJSON["setup"]?["tools"]
        == .array([
          .object([
            "functionDeclarations": .array([
              .object([
                "name": .string(VoiceInstructions.tools[0].name),
                "description": .string(VoiceInstructions.tools[0].description),
                "parametersJsonSchema": VoiceInstructions.tools[0].parameters,
              ]),
              .object([
                "name": .string(VoiceInstructions.tools[1].name),
                "description": .string(VoiceInstructions.tools[1].description),
                "parametersJsonSchema": VoiceInstructions.tools[1].parameters,
              ]),
            ]),
          ]),
        ])
    )

    let pcm16k = Data([0x01, 0x02, 0x03, 0x04])
    let audioData = try GeminiLiveCommand.realtimeInputAudio(pcm16k).encoded()
    let audioJSON = try JSONDecoder().decode(RealtimeJSON.self, from: audioData)
    #expect(audioJSON["realtimeInput"]?["audio"]?["mimeType"] == .string("audio/pcm;rate=16000"))
    #expect(audioJSON["realtimeInput"]?["audio"]?["data"] == .string(pcm16k.base64EncodedString()))

    let toolResponseData = try GeminiLiveCommand.toolResponse([
      GeminiLiveFunctionResponse(
        id: "call_42",
        name: "delegate",
        response: .object(["result": .string("Tests passed.")])
      ),
    ]).encoded()
    let toolResponseJSON = try JSONDecoder().decode(RealtimeJSON.self, from: toolResponseData)
    #expect(
      toolResponseJSON["toolResponse"]?["functionResponses"]
        == .array([
          .object([
            "id": .string("call_42"),
            "name": .string("delegate"),
            "response": .object(["result": .string("Tests passed.")]),
          ]),
        ])
    )

    let setupCompleteEvents = try GeminiLiveServerEvent.decodeAll(Data(#"{"setupComplete":{}}"#.utf8))
    #expect(setupCompleteEvents == [.setupComplete])

    let outputPCM = Data([0x10, 0x20, 0x30, 0x40])
    let serverContentFixture = Data("""
    {
      "serverContent": {
        "inputTranscription": { "text": "Run the voice tests", "finished": true },
        "modelTurn": {
          "parts": [
            {
              "inlineData": {
                "mimeType": "audio/pcm;rate=24000",
                "data": "\(outputPCM.base64EncodedString())"
              }
            }
          ]
        },
        "outputTranscription": { "text": "Running the voice tests now.", "finished": true },
        "turnComplete": true
      }
    }
    """.utf8)
    let contentEvents = try GeminiLiveServerEvent.decodeAll(serverContentFixture)
    #expect(
      contentEvents == [
        .inputTranscription(text: "Run the voice tests", finished: true),
        .audio(outputPCM),
        .outputTranscription(text: "Running the voice tests now.", finished: true),
        .turnComplete,
      ]
    )

    let interruptedFixture = Data(#"{"serverContent":{"interrupted":true}}"#.utf8)
    #expect(try GeminiLiveServerEvent.decodeAll(interruptedFixture) == [.interrupted])

    let toolCallFixture = Data("""
    {
      "toolCall": {
        "functionCalls": [
          {
            "id": "fn_1",
            "name": "delegate",
            "args": { "request": "Run the voice tests" }
          },
          {
            "id": "fn_2",
            "name": "end_voice_session",
            "args": {}
          }
        ]
      }
    }
    """.utf8)
    #expect(
      try GeminiLiveServerEvent.decodeAll(toolCallFixture) == [
        .functionCall(
          GeminiLiveFunctionCall(
            id: "fn_1",
            name: "delegate",
            args: .object(["request": .string("Run the voice tests")])
          )
        ),
        .functionCall(
          GeminiLiveFunctionCall(
            id: "fn_2",
            name: "end_voice_session",
            args: .object([:])
          )
        ),
      ]
    )
  }

  @Test func geminiPCMResamplerDownsamples24kHzTo16kHzAcrossChunkBoundaries() {
    var samples24k = Data()
    for i in 0..<240 {
      var sample = Int16(i * 10).littleEndian
      withUnsafeBytes(of: &sample) { samples24k.append(contentsOf: $0) }
    }
    var resampler = GeminiPCMResampler()
    let part1 = resampler.downsample24kTo16k(samples24k.prefix(100)) // 50 samples (16 triplets + 2 remainder)
    let part2 = resampler.downsample24kTo16k(samples24k.dropFirst(100)) // 190 + 2 = 192 samples (64 triplets)
    let combined = part1 + part2
    // 240 input samples at 24 kHz -> 160 output samples (320 bytes) at 16 kHz.
    #expect(combined.count == 320)
  }

  @Test func geminiCallCoordinatorStreamsAudioTranscriptsToolCallsAndInterruptions() async throws {
    let serverEvents = AsyncThrowingStream<GeminiLiveServerEvent, any Error>.makeStream()
    let micCapture = AsyncStream<Data>.makeStream()
    let audioEvents = AsyncStream<VoiceAudioEvent>.makeStream()
    let sentCommands = LockIsolated<[GeminiLiveCommand]>([])
    let enqueuedAudio = LockIsolated<[Data]>([])
    let flushedCount = LockIsolated(0)

    let coordinator = GeminiCallCoordinator()
    let geminiClient = GeminiLiveClient(connect: { _, _ in
      GeminiLiveConnection(
        events: serverEvents.stream,
        send: { command in sentCommands.withValue { $0.append(command) } },
        close: {}
      )
    })
    let audioClient = VoiceAudioClient(start: {
      VoiceAudioSession(
        capture: micCapture.stream,
        events: audioEvents.stream,
        enqueue: { pcm, _ in enqueuedAudio.withValue { $0.append(pcm) } },
        flush: { flushedCount.withValue { $0 += 1; return 120 } },
        setMuted: { _ in },
        stop: {}
      )
    })

    let callEvents = try await coordinator.start(
      apiKey: "auth_tokens/test",
      config: GeminiLiveSessionConfig(
        instructions: "Test instructions",
        tools: VoiceInstructions.tools
      ),
      gemini: geminiClient,
      audio: audioClient
    )
    var iterator = callEvents.makeAsyncIterator()

    serverEvents.continuation.yield(.setupComplete)
    #expect(try await iterator.next() == .connected)

    // Send 6 samples (12 bytes) at 24 kHz -> 4 samples (8 bytes) at 16 kHz.
    micCapture.continuation.yield(Data(repeating: 0x02, count: 12))
    while sentCommands.value.isEmpty {
      await Task.yield()
    }
    if case let .realtimeInputAudio(pcm16k) = sentCommands.value.first {
      #expect(pcm16k.count == 8)
    } else {
      Issue.record("Expected realtimeInputAudio command")
    }

    let sampleOutPCM = Data([0x11, 0x22, 0x33, 0x44])
    serverEvents.continuation.yield(.inputTranscription(text: "Check the build", finished: true))
    serverEvents.continuation.yield(.audio(sampleOutPCM))
    serverEvents.continuation.yield(.outputTranscription(text: "Checking now.", finished: true))
    serverEvents.continuation.yield(.turnComplete)

    #expect(try await iterator.next() == .userSpeechStarted)
    #expect(try await iterator.next() == .userTranscript(itemID: "gemini-user-1", text: "Check the build", final: true))
    #expect(try await iterator.next() == .assistantDelta(itemID: "gemini-assistant-2", delta: "Checking now."))
    #expect(try await iterator.next() == .assistantDone(itemID: "gemini-assistant-2", text: "Checking now."))
    #expect(enqueuedAudio.value == [sampleOutPCM])

    serverEvents.continuation.yield(
      .functionCall(
        GeminiLiveFunctionCall(
          id: "call_1",
          name: "delegate",
          args: .object(["request": .string("Check the build")])
        )
      )
    )
    #expect(
      try await iterator.next()
        == .functionCall(
          callID: "call_1",
          name: "delegate",
          arguments: .object(["request": .string("Check the build")])
        )
    )

    await coordinator.completeFunction(callID: "call_1", output: "Build succeeded.")
    #expect(
      sentCommands.value.last
        == .toolResponse([
          GeminiLiveFunctionResponse(
            id: "call_1",
            name: "delegate",
            response: .object(["result": .string("Build succeeded.")])
          ),
        ])
    )

    serverEvents.continuation.yield(.interrupted)
    #expect(try await iterator.next() == .userSpeechStarted)
    #expect(flushedCount.value == 1)

    await coordinator.end()
  }

  // MARK: Responses delegation (the delegator on the server's key)

  @Test func responsesDelegationEncodesTheDocumentedShapes() throws {
    let backend = LiveResponsesDelegation(
      model: "gpt-6.1-sol",
      instructions: "Run OpenCode tools.",
      tools: .array([.object(["type": .string("function"), "name": .string("list_projects")])]),
      reasoningEffort: "low"
    )
    let payload = LiveSessionConfig(instructions: "Be brief.", delegation: .responses(backend))
      .sessionPayload(includeAudioFormat: false)
    #expect(payload["delegation"] == .object([
      "type": .string("responses"),
      "responses": .object([
        "model": .string("gpt-6.1-sol"),
        "instructions": .string("Run OpenCode tools."),
        "tools": .array([.object(["type": .string("function"), "name": .string("list_projects")])]),
        "reasoning": .object(["effort": .string("low")]),
      ]),
    ]))
    #expect(LiveSessionConfig(instructions: "Be brief.").sessionPayload(includeAudioFormat: false)["delegation"]
      == .object(["type": .string("client")]))

    // The real delegator: its model, prompt with the screen, and every tool.
    let delegator = VoiceDelegator.responsesDelegation(context: "Viewing session \"Server Voice\".")
    #expect(delegator.model == VoiceDelegator.model)
    #expect(delegator.instructions.hasPrefix(VoiceDelegator.instructions))
    #expect(delegator.instructions.contains("Viewing session \"Server Voice\"."))
    guard case let .array(tools) = delegator.tools else { Issue.record("No tools"); return }
    #expect(tools.compactMap { $0["name"]?.stringValue } == VoiceDelegator.tools.compactMap { $0["name"] as? String })
    #expect(tools.allSatisfy { $0["type"] == .string("function") && $0["parameters"]?["type"] == .string("object") })

    func decoded(_ command: LiveCommand) throws -> RealtimeJSON {
      try JSONDecoder().decode(RealtimeJSON.self, from: try command.encoded())
    }
    #expect(try decoded(.responseItemCreate(eventID: "i1", item: VoiceDelegator.InputItem.toolOutput(callID: "call_1", output: "{\"ok\":true}").liveItem)) == .object([
      "type": .string("response.item.create"),
      "event_id": .string("i1"),
      "item": .object([
        "type": .string("function_call_output"),
        "call_id": .string("call_1"),
        "output": .string("{\"ok\":true}"),
      ]),
    ]))
    #expect(try decoded(.responseItemCreate(eventID: "i2", item: VoiceDelegator.InputItem.user("Answer now.").liveItem))["item"] == .object([
      "type": .string("message"),
      "role": .string("user"),
      "content": .array([.object(["type": .string("input_text"), "text": .string("Answer now.")])]),
    ]))
    #expect(try decoded(.responseCreate(eventID: "c1")) == .object(["type": .string("response.create"), "event_id": .string("c1")]))
    #expect(try decoded(.updateDelegatorInstructions(eventID: "u1", instructions: "New screen.")) == .object([
      "type": .string("session.update"),
      "event_id": .string("u1"),
      "session": .object([
        "delegation": .object([
          "type": .string("responses"),
          "responses": .object(["instructions": .string("New screen.")]),
        ]),
      ]),
    ]))
  }

  @Test func responsesDelegationDecodesNestedBackendEvents() throws {
    let cases: [(String, LiveServerEvent)] = [
      (
        #"{"type":"session.delegation.created","event_id":"e1","offset_ms":3600,"delegation":{"id":"del_1","type":"delegation","target":"responses","response_id":"resp_1"}}"#,
        .delegationCreated(id: "del_1", target: "responses", offsetMilliseconds: 3_600)
      ),
      (
        #"{"type":"response.event","event_id":"e2","delegation_id":"del_1","event":{"type":"response.created","sequence_number":0,"response":{"id":"resp_1","status":"in_progress","output":[],"tools":[],"instructions":null}}}"#,
        .responseEvent(delegationID: "del_1", .created(responseID: "resp_1"))
      ),
      (
        #"{"type":"response.event","event_id":"e3","delegation_id":"del_1","event":{"type":"response.output_item.done","output_index":0,"sequence_number":5,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"list_projects","arguments":"{}","status":"completed"}}}"#,
        .responseEvent(delegationID: "del_1", .functionCall(VoiceDelegator.ToolCall(callID: "call_1", name: "list_projects", arguments: "{}")))
      ),
      (
        #"{"type":"response.event","event_id":"e4","delegation_id":"del_1","event":{"type":"response.output_item.done","output_index":0,"sequence_number":9,"item":{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"You have one project.","annotations":[]}]}}}"#,
        .responseEvent(delegationID: "del_1", .message("You have one project."))
      ),
      (
        #"{"type":"response.event","event_id":"e5","delegation_id":"del_1","event":{"type":"response.completed","sequence_number":10,"response":{"id":"resp_2","status":"completed","output":[]}}}"#,
        .responseEvent(delegationID: "del_1", .finished(responseID: "resp_2", status: "completed", error: nil))
      ),
      (
        #"{"type":"response.event","event_id":"e6","delegation_id":"del_1","event":{"type":"response.failed","sequence_number":3,"response":{"id":"resp_3","status":"failed","error":{"code":"server_error","message":"The backend failed."}}}}"#,
        .responseEvent(delegationID: "del_1", .finished(responseID: "resp_3", status: "failed", error: "The backend failed."))
      ),
      (
        #"{"type":"response.event","event_id":"e7","delegation_id":"del_1","event":{"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":"You have","sequence_number":4,"logprobs":[]}}"#,
        .ignored
      ),
    ]
    for (json, expected) in cases {
      #expect(try LiveServerEvent.decode(Data(json.utf8)) == expected, "\(json)")
    }
  }

  /// Server Voice with GPT-Live: the session asks OpenAI to run the delegator
  /// (Responses delegation on the server's key), the phone's delegator never
  /// runs, and each round's tool calls run here and go back over the call.
  @Test func serverVoiceRunsTheDelegatorOnTheServerAndItsToolsOnThePhone() async {
    resetSharedVoiceState()
    knowReady()
    let project = OpenCodeProject(id: "ios", name: "opencode-ios", directory: "/Users/kit/code/open-source/opencode-ios")
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let submitted = LockIsolated<[[VoiceDelegator.InputItem]]>([])
    let completed = LockIsolated<[[String]]>([])
    let rounds = LockIsolated<[Result<VoiceDelegator.Response, OpenCodeClientError>]>([
      .success(VoiceDelegator.Response(id: "resp_1", calls: [VoiceDelegator.ToolCall(callID: "call_1", name: "list_projects", arguments: "{}")], text: "")),
      .success(VoiceDelegator.Response(id: "resp_2", calls: [], text: "You have one project, opencode-ios.")),
    ])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    var state = VoiceFeature.State(server: server, session: session)
    state.serverVoiceSupport = .supported

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        Issue.record("The phone's delegator must not run on a Server Voice call")
        throw OpenCodeClientError(message: "unused")
      }
      $0.openCodeClient.homeSnapshot = { _ in OpenCodeHomeSnapshot(projects: [project], sessions: [], activeSessionIDs: []) }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        configs.withValue { $0.append(config) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.delegatorRound = { delegationID in
        #expect(delegationID == "del_1")
        return rounds.withValue { $0.removeFirst() }
      }
      $0.voiceCall.submitDelegatorInput = { delegationID, input in
        #expect(delegationID == "del_1")
        submitted.withValue { $0.append(input) }
        return true
      }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append([callID, output]) } }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "Server 1", brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = true
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 4_000)
      $0.replyWatch.callPhase = .live
    }

    stream.continuation.yield(.serverDelegation(callID: "del_1"))
    await store.receive(.callEvent(.serverDelegation(callID: "del_1"))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.tail.accept(capture)
      $0.delegatorWork = ["del_1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_1"))
    }
    let reply = "You have one project, opencode-ios."
    await store.receive(.delegatorFinished(callID: "del_1", .success(VoiceDelegator.Outcome(
      reply: reply, responseID: "resp_2", unanswered: [], spoken: true
    )))) {
      $0.delegatorWork = []
      $0.delegatorResponseID = "resp_2"
      _ = $0.replyWatch.step(.sent([]))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_1", spoken: reply))
    }

    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 4_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))

    // The session JSON the server passes through asks for Responses delegation.
    #expect(configs.value.count == 1)
    #expect(configs.value[0].serverVoice == server)
    guard case let .responses(backend) = configs.value[0].liveDelegation else {
      Issue.record("Server Voice must delegate to Responses")
      return
    }
    #expect(backend.model == VoiceDelegator.model)
    #expect(backend.instructions.contains("\"Server Voice\""))
    #expect(configs.value[0].liveSessionConfig().sessionPayload(includeAudioFormat: false)["delegation"]?["type"] == .string("responses"))
    // The tool ran on the phone and its result went back over the call.
    #expect(submitted.value.count == 1)
    guard case let .toolOutput(callID, output)? = submitted.value.first?.first else {
      Issue.record("No tool result went back")
      return
    }
    #expect(callID == "call_1")
    #expect(output.contains(#""name":"opencode-ios""#))
    // The backend's answer reached GPT-Live without the phone: nothing to append.
    #expect(completed.value == [["del_1", ""]])
  }

  /// On the phone's own key (This iPhone) GPT-Live keeps client delegation
  /// and the phone's delegator.
  @Test func phoneKeyCallsKeepClientDelegationAndThePhoneDelegator() async {
    resetSharedVoiceState()
    defer { resetSharedVoiceState() }
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let state = VoiceFeature.State(server: server, session: session)
    state.$voiceServer.withLock { $0 = .phone }
    state.$apiKey.withLock { $0 = "sk-phone" }
    state.$verifiedKeyFingerprint.withLock {
      $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID)
    }

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 5_000)
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "unused")
      }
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
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeVoice = .marin
      $0.usesDelegator = true
      $0.diagnosesFailure = true
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 5_000)
      $0.replyWatch.callPhase = .live
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.replyWatch.callPhase = .ended
      $0.$transcripts.withLock {
        $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 5_000), tail: [], log: [])
      }
    }
    await store.receive(.delegate(.ended))

    #expect(configs.value.count == 1)
    #expect(configs.value[0].serverVoice == nil)
    #expect(configs.value[0].liveDelegation == .client)
    #expect(configs.value[0].liveSessionConfig().sessionPayload(includeAudioFormat: false)["delegation"] == .object(["type": .string("client")]))
  }

  /// A phone-key delegation still runs the phone's delegator against
  /// `/v1/responses` with the phone's key, and never asks the call for rounds.
  @Test func phoneKeyDelegationRunsThePhoneDelegator() async {
    resetSharedVoiceState()
    let project = OpenCodeProject(id: "ios", name: "opencode-ios", directory: "/Users/kit/code/open-source/opencode-ios")
    let requests = LockIsolated<[[VoiceDelegator.InputItem]]>([])
    let completed = LockIsolated<[[String]]>([])
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesDelegator = true
    state.$apiKey.withLock { $0 = "sk-phone" }
    _ = state.tail.record(.user, "Which projects do I have?", id: "u1")

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 6_000)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { key, input, previous throws(OpenCodeClientError) in
        #expect(key == "sk-phone")
        let round = requests.withValue { $0.append(input); return $0.count }
        if round == 1 {
          #expect(previous == nil)
          return VoiceDelegator.Response(id: "resp_1", calls: [VoiceDelegator.ToolCall(callID: "call_1", name: "list_projects", arguments: "{}")], text: "")
        }
        #expect(previous == "resp_1")
        return VoiceDelegator.Response(id: "resp_2", calls: [], text: "You have one project, opencode-ios.")
      }
      $0.openCodeClient.homeSnapshot = { _ in OpenCodeHomeSnapshot(projects: [project], sessions: [], activeSessionIDs: []) }
      $0.voiceCall.delegatorRound = { _ in
        Issue.record("A phone-key call has no rounds on the call")
        return .failure(OpenCodeClientError(message: "unused"))
      }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append([callID, output]) } }
    }

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.tail.accept(capture)
      $0.delegatorWork = ["d1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "d1"))
    }
    let reply = "You have one project, opencode-ios."
    await store.receive(.delegatorFinished(callID: "d1", .success(VoiceDelegator.Outcome(
      reply: reply, responseID: "resp_2", unanswered: []
    )))) {
      $0.delegatorWork = []
      $0.delegatorResponseID = "resp_2"
      _ = $0.replyWatch.step(.sent([]))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "d1", spoken: reply))
    }

    #expect(requests.value.count == 2)
    guard case let .user(request)? = requests.value.first?.first else {
      Issue.record("No request")
      return
    }
    #expect(request.contains("Which projects do I have?"))
    guard case let .toolOutput(callID, output)? = requests.value.last?.first else {
      Issue.record("No tool result")
      return
    }
    #expect(callID == "call_1")
    #expect(output.contains(#""name":"opencode-ios""#))
    #expect(completed.value == [["d1", VoiceHandoff.completion(reply)]])
  }
}
