import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A call started right after launch, before anything asked the server what
/// voice keys it holds: the call asks once first, so “not known yet” is never
/// read as “no key”, and no answer reads as out of reach (Jay, v0.520.0).
@MainActor
@Suite("Voice cold start", .serialized)
struct VoiceColdStartTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "AirMini")
  private let session = OpenCodeSession(
    id: "ses_voice",
    title: "Voice cold start",
    projectID: "proj_1",
    directory: "/Users/kit/code/open-source/opencode-ios",
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
  )
  /// GPT-Live on the server's OpenCode Console connection.
  private let hosted = ServerVoiceModel(model: "gpt-live-1", provider: "opencode", available: true)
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
    @Shared(.voiceModelsEpochs) var voiceModelsEpochs: [String: Int]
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
    $voiceModelsEpochs.withLock { $0 = [:] }
    $voiceModels.withLock { $0 = [:] }
    $savedServers.withLock { $0 = [] }
    $savedServer.withLock { $0 = nil }
  }

  /// Just launched: `server` saved and connected, nothing known of it yet.
  private func launch(choice: VoiceServerChoice = .automatic) {
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    @Shared(.voiceServerChoice) var voiceServer
    $savedServers.withLock { $0 = [server] }
    $savedServer.withLock { $0 = server }
    $voiceServer.withLock { $0 = choice }
  }

  private var transcript: [String: VoiceTranscriptRecord] {
    ["\(server.id):\(session.id)": VoiceTranscriptRecord(endedAt: Date(timeIntervalSince1970: 1_000), tail: [], log: [])]
  }

  /// Unknown, asked, has the key: the call starts on the server, after the
  /// answer, and its tile shows OpenCode runs it.
  @Test func aCallRightAfterLaunchAsksTheServerFirstThenStarts() async {
    reset()
    defer { reset() }
    launch()
    let steps = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let hosted = hosted
    let server = server
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.serverVoice.models = { asked in
        #expect(asked == server)
        steps.withValue { $0.append("models") }
        return [hosted]
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        #expect(config.serverVoice == server)
        steps.withValue { $0.append("start") }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
      // Shared: what the call learned below has already landed.
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([hosted]) }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.openAI(.gptLive)), usesDelegator: false))
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([hosted])))
    await store.receive(.callPlaceChanged(VoiceCallPlace(name: "AirMini", brand: .openCode))) {
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openCode)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock { $0 = transcript }
    }
    await store.receive(.delegate(.ended))
    #expect(steps.value == ["models", "start"])
  }

  /// A call that asks first and starts on the server whatever `models`
  /// answers, as a call did before it asked (`1df8951b`).
  private func startsOnTheServer(
    choice: VoiceServerChoice = .automatic,
    models: @escaping @Sendable (OpenCodeServer) async -> [ServerVoiceModel]?,
    answer: ServerVoiceModelsAnswer
  ) async {
    reset()
    defer { reset() }
    launch(choice: choice)
    let starts = LockIsolated(0)
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let server = server
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.serverVoice.models = models
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        #expect(config.serverVoice == server)
        starts.withValue { $0 += 1 }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
      // Shared: what the call learned below has already landed.
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = answer }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.openAI(.gptLive)), usesDelegator: false))
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, answer))
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock { $0 = transcript }
    }
    await store.receive(.delegate(.ended))
    #expect(starts.value == 1)
  }

  /// A server without the models list (a 404, an OpenCode before it): it
  /// can't say what it holds, so the call starts its session as it did
  /// before calls asked, never “no key” (Dan, v0.523.1).
  @Test func aServerWithoutTheModelsListStillGetsTheCall() async {
    await startsOnTheServer(models: { _ in [] }, answer: .listed([]))
    await startsOnTheServer(choice: VoiceServerChoice(server), models: { _ in [] }, answer: .listed([]))
  }

  /// No answer within `ServerVoiceModels.timeout` (or an error, or a body
  /// it can't read) says nothing of its keys either: the session is tried.
  @Test func aServerThatDoesntAnswerTheModelsListStillGetsTheCall() async {
    // What the live client gives for a request past its timeout
    // (`VoiceServerPickerTests.onlyAnAnswerSaysWhichModelsAServerHas`).
    let timedOut: @Sendable (OpenCodeServer) async -> [ServerVoiceModel]? = { _ in nil }
    await startsOnTheServer(models: timedOut, answer: .noAnswer)
    await startsOnTheServer(choice: VoiceServerChoice(server), models: timedOut, answer: .noAnswer)
  }

  /// Picked, asked, and its answer lists no key: the call says so at once,
  /// without a session the server would refuse.
  @Test func aFreshAnswerWithNoKeyFailsSayingSo() async {
    reset()
    defer { reset() }
    launch(choice: VoiceServerChoice(server))
    let keyless = keyless
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.serverVoice.models = { _ in [keyless] }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, _ in
        Issue.record("No session on a server that lists no key")
        throw CancellationError()
      }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
      // Shared: what the call learned, and the failure, below have already landed.
      $0.$transcripts.withLock { $0 = transcript }
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([keyless]) }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.openAI(.gptLive)), usesDelegator: false))
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([keyless])))
    await store.receive(.callEnded(errorMessage: ServerVoiceError.missingKeyNotice)) {
      $0.phase = .failed(ServerVoiceError.missingKeyNotice)
      $0.replyWatch.callPhase = .ended
    }
    #expect(store.state.failureDiagnosis == VoiceCallDiagnosis(
      sentence: "AirMini doesn’t have a key for voice calls.", fix: .chooseProvider, place: "AirMini"
    ))
  }

  /// Known, has the key: nothing to ask, the call starts straight away. An
  /// answer that was “no answer” is asked again first.
  @Test func aKnownAnswerIsntAskedAgainButNoAnswerIs() async {
    reset()
    defer { reset() }
    launch()
    let hosted = hosted
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport]
    $supportByServer.withLock { $0 = [server.persistenceID: .supported] }
    $voiceModels.withLock { $0 = [server.persistenceID: .listed([hosted])] }
    var state = VoiceFeature.State(server: server, session: session)
    state.serverVoiceSupport = .supported
    let asked = LockIsolated(0)
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.models = { _ in
        asked.withValue { $0 += 1 }
        return [hosted]
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, _ in
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }
    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openCode)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock { $0 = transcript }
    }
    await store.receive(.delegate(.ended))
    #expect(asked.value == 0)

    // Offline last time: asked again, and this time it answers.
    $voiceModels.withLock { $0 = [server.persistenceID: .noAnswer] }
    let again = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    store.dependencies.voiceCall.start = { _, _ in
      again.continuation.yield(.connected)
      return again.stream
    }
    store.dependencies.voiceCall.end = { again.continuation.finish() }
    await store.send(.start) {
      $0.connectedAt = nil
      $0.phase = .connecting
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openAI)
      $0.$voiceModelsByServer.withLock { $0 = [server.persistenceID: .noAnswer] }
    }
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([hosted]))) {
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([hosted]) }
    }
    await store.receive(.callPlaceChanged(VoiceCallPlace(name: "AirMini", brand: .openCode))) {
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openCode)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
    }
    again.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
    }
    await store.receive(.delegate(.ended))
    #expect(asked.value == 1)
  }

#if !APP_STORE
  /// Automatic, asked, and the server lists no key: the call moves to this
  /// iPhone's key, as Automatic would have had it known.
  @Test func automaticMovesToThePhoneKeyWhenTheAnswerListsNoKey() async {
    reset()
    defer { reset() }
    launch()
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    $apiKey.withLock { $0 = "sk-phone" }
    $verifiedKeyFingerprint.withLock { $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID) }
    let keyless = keyless
    let keys = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.serverVoice.models = { _ in [keyless] }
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
      $0.callPlace = VoiceCallPlace(name: "AirMini", brand: .openAI)
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.serverVoiceSupportUpdated(.supported)) {
      $0.serverVoiceSupport = .supported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .supported }
      // Shared: what the call learned below has already landed.
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([keyless]) }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.supported)))
    await store.receive(.callRouteResolved(.server(.openAI(.gptLive)), usesDelegator: false))
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([keyless])))
    await store.receive(.callPlaceChanged(nil)) {
      $0.callPlace = nil
    }
    await store.receive(.callRouteResolved(.phoneKey(.gptLive), usesDelegator: false)) {
      $0.activeRoute = .phoneKey(.gptLive)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 1_000)
    }
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock { $0 = transcript }
    }
    await store.receive(.delegate(.ended))
    #expect(keys.value == ["sk-phone"])
  }
#endif

  /// The sentence for a call stopped by the server's own models list.
  @Test func theMissingKeyNoticeReadsAsNoKey() {
    #expect(VoiceCallDiagnosis.diagnose(
      message: ServerVoiceError.missingKeyNotice, route: .server(.openAI(.gptLive)), place: "AirMini"
    ) == VoiceCallDiagnosis(sentence: "AirMini doesn’t have a key for voice calls.", fix: .chooseProvider, place: "AirMini"))
  }
}
