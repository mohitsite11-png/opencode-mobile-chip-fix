import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

struct LiveProtocolTests {
  @Test func sessionStartEncodesClientDelegationAudioFormatAndSeededInput() throws {
    let config = LiveSessionConfig(
      instructions: "Be concise.",
      input: [
        LiveInputMessage(role: .developer, text: "Continuing an earlier call."),
        LiveInputMessage(role: .user, text: "Check the upload test."),
        LiveInputMessage(role: .assistant, text: "Looking now."),
      ]
    )
    let data = try LiveCommand.sessionStart(config, eventID: "evt_start").encoded()
    let json = try JSONDecoder().decode(RealtimeJSON.self, from: data)
    #expect(json["type"] == .string("session.start"))
    #expect(json["event_id"] == .string("evt_start"))
    let session = try #require(json["session"])
    #expect(session["model"] == .string("gpt-live-1.1"))
    #expect(session["instructions"] == .string("Be concise."))
    #expect(session["audio"]?["format"]?["type"] == .string("audio/pcm"))
    #expect(session["audio"]?["format"]?["rate"] == .number(24_000))
    #expect(session["audio"]?["output"]?["voice"] == .string("marin"))
    #expect(session["delegation"]?["type"] == .string("client"))

    guard case let .array(input)? = session["input"], input.count == 3 else {
      Issue.record("Expected 3 seeded input messages")
      return
    }
    #expect(input[0]["role"] == .string("developer"))
    #expect(input[0]["content"] == .array([.object(["type": .string("input_text"), "text": .string("Continuing an earlier call.")])]))
    #expect(input[1]["role"] == .string("user"))
    #expect(input[1]["content"] == .array([.object(["type": .string("input_text"), "text": .string("Check the upload test.")])]))
    #expect(input[2]["role"] == .string("assistant"))
    #expect(input[2]["content"] == .array([.object(["type": .string("output_text"), "text": .string("Looking now.")])]))
  }

  @Test func commandsEncodeDocumentedWireShapes() throws {
    // Odd byte count is aligned down to complete 16-bit samples.
    let audio = try JSONDecoder().decode(
      RealtimeJSON.self,
      from: try LiveCommand.appendAudio(Data([1, 2, 3])).encoded()
    )
    #expect(audio["type"] == .string("session.input_audio.append"))
    #expect(audio["audio"] == .string(Data([1, 2]).base64EncodedString()))

    let thinking = try JSONDecoder().decode(
      RealtimeJSON.self,
      from: try LiveCommand.appendThinking(eventID: "th_1", delegationID: "item_123", content: "Running tests.").encoded()
    )
    #expect(thinking["type"] == .string("session.thinking.append"))
    #expect(thinking["event_id"] == .string("th_1"))
    #expect(thinking["delegation_id"] == .string("item_123"))
    #expect(thinking["content"] == .string("Running tests."))

    let commentary = try JSONDecoder().decode(
      RealtimeJSON.self,
      from: try LiveCommand.appendCommentary(eventID: "cm_1", delegationID: "item_123", content: "All tests pass.").encoded()
    )
    #expect(commentary["type"] == .string("session.commentary.append"))
    #expect(commentary["delegation_id"] == .string("item_123"))
    #expect(commentary["content"] == .string("All tests pass."))

    let instructions = try JSONDecoder().decode(
      RealtimeJSON.self,
      from: try LiveCommand.appendInstructions(eventID: "in_1", delegationID: nil, content: "Stay brief.").encoded()
    )
    #expect(instructions["type"] == .string("session.instructions.append"))
    #expect(instructions["delegation_id"] == .null)
    #expect(instructions["content"] == .string("Stay brief."))

    let mute = try JSONDecoder().decode(RealtimeJSON.self, from: try LiveCommand.mute(eventID: "m_1").encoded())
    #expect(mute == .object(["type": .string("session.input_audio.mute"), "event_id": .string("m_1")]))

    let unmute = try JSONDecoder().decode(RealtimeJSON.self, from: try LiveCommand.unmute(eventID: "u_1").encoded())
    #expect(unmute == .object(["type": .string("session.input_audio.unmute"), "event_id": .string("u_1")]))

    let close = try JSONDecoder().decode(RealtimeJSON.self, from: try LiveCommand.close(eventID: "cl_1").encoded())
    #expect(close == .object(["type": .string("session.close"), "event_id": .string("cl_1")]))
  }

  @Test func decodesDocumentedServerEvents() throws {
    let cases: [(String, LiveServerEvent)] = [
      (
        #"{"type":"session.started","event_id":"e1","client_event_id":"evt_start","session":{"id":"live_1","expires_at":1791314434}}"#,
        .sessionStarted(id: "live_1", expiresAt: Date(timeIntervalSince1970: 1_791_314_434))
      ),
      (
        #"{"type":"session.input_transcript.delta","event_id":"e2","delta":"What is","start_ms":1000,"end_ms":1200}"#,
        .inputTranscriptDelta(delta: "What is", startMilliseconds: 1_000, endMilliseconds: 1_200)
      ),
      (
        #"{"type":"session.output_transcript.delta","event_id":"e3","delta":" Checking","start_ms":1400,"end_ms":1600}"#,
        .outputTranscriptDelta(delta: " Checking", startMilliseconds: 1_400, endMilliseconds: 1_600)
      ),
      (
        #"{"type":"session.output_audio.delta","delta":"AAD//w==","start_ms":1400,"end_ms":1500}"#,
        .outputAudio(pcm: Data([0, 0, 255, 255]), startMilliseconds: 1_400, endMilliseconds: 1_500)
      ),
      (
        #"{"type":"session.delegation.created","event_id":"e4","offset_ms":1000,"delegation":{"id":"item_9tA","type":"delegation","target":"client"}}"#,
        .delegationCreated(id: "item_9tA", target: "client", offsetMilliseconds: 1_000)
      ),
      (
        #"{"type":"session.input_audio.muted","event_id":"e5","client_event_id":"m_1"}"#,
        .inputAudioMuted(clientEventID: "m_1")
      ),
      (
        #"{"type":"session.input_audio.unmuted","event_id":"e6","client_event_id":"u_1"}"#,
        .inputAudioUnmuted(clientEventID: "u_1")
      ),
      (
        #"{"type":"session.thinking.appended","event_id":"e7","client_event_id":"th_1","start_ms":600,"end_ms":800}"#,
        .contextAppended(kind: .thinking, clientEventID: "th_1", startMilliseconds: 600, endMilliseconds: 800)
      ),
      (
        #"{"type":"session.commentary.appended","event_id":"e8","client_event_id":"cm_1","start_ms":800,"end_ms":1000}"#,
        .contextAppended(kind: .commentary, clientEventID: "cm_1", startMilliseconds: 800, endMilliseconds: 1_000)
      ),
      (
        #"{"type":"session.instructions.appended","event_id":"e9","client_event_id":"in_1","start_ms":800,"end_ms":1000}"#,
        .contextAppended(kind: .instructions, clientEventID: "in_1", startMilliseconds: 800, endMilliseconds: 1_000)
      ),
      (
        #"{"type":"session.usage.updated","event_id":"e10","usage":{"seconds":12},"context_window":{"usage_ratio":0.42}}"#,
        .usageUpdated(seconds: 12, contextUsageRatio: 0.42)
      ),
      (
        #"{"type":"session.closed","event_id":"e11","reason":"expired","usage":{"seconds":7200}}"#,
        .sessionClosed(reason: .expired, usageSeconds: 7_200)
      ),
      (
        #"{"type":"error","event_id":"e12","error":{"type":"invalid_request_error","code":"immutable_field_update","message":"Cannot change delegation.","param":"session.delegation.type","client_event_id":"evt_u"}}"#,
        .error(LiveServerError(
          message: "Cannot change delegation.",
          code: "immutable_field_update",
          type: "invalid_request_error",
          clientEventID: "evt_u"
        ))
      ),
    ]
    for (json, expected) in cases {
      #expect(try LiveServerEvent.decode(Data(json.utf8)) == expected)
    }
  }

  @Test func commentaryChunkerStripsCompletionPrefixCollapsesCodeAndRespectsTokenLimit() {
    let raw = """
    [COMPLETE] Fixed the flaky upload test by binding an ephemeral port.

    ```swift
    let port = try server.bindEphemeral()
    ```

    All 42 tests in the suite now pass.
    """
    let chunks = LiveContentChunker.commentaryChunks(from: raw)
    #expect(chunks.count == 1)
    #expect(chunks[0].contains("Fixed the flaky upload test"))
    #expect(chunks[0].contains("All 42 tests in the suite now pass."))
    #expect(!chunks[0].contains("[COMPLETE]"))
    #expect(!chunks[0].contains("bindEphemeral"))

    let longSentence = String(repeating: "The test suite verified another module cleanly. ", count: 50)
    let split = LiveContentChunker.commentaryChunks(from: "[COMPLETE] " + longSentence, maxCharacters: 400)
    #expect(split.count > 2)
    #expect(split.allSatisfy { $0.count <= 400 })
    #expect(split.joined(separator: " ") == longSentence.trimmingCharacters(in: .whitespaces), "Every chunk is kept")
  }

  @Test func liveInstructionsFollowPromptingGuideTemplate() {
    let context = VoiceInstructions.Context(
      sessionTitle: "Voice lab",
      directoryName: "opencode-ios",
      recentMessages: ["user: check the build"],
      previousTail: ["user: hello", "assistant: hi there"],
      previousEndedAt: Date(timeIntervalSince1970: 0)
    )
    let prompt = VoiceInstructions.build(context, engine: .gptLive)
    #expect(prompt.contains("Backchannel policy:"))
    #expect(prompt.contains("Interruption policy:"))
    #expect(prompt.contains("Delegation policy:"))
    #expect(prompt.contains("Tools:"))
    #expect(prompt.contains("Delegate when:"))
    #expect(prompt.contains("Do not delegate when:"))
    #expect(prompt.contains("\"Voice lab\""))
    #expect(prompt.contains("\"opencode-ios\""))
    #expect(prompt.contains("# Session So Far"))
    #expect(prompt.contains("# Previous Voice Call"))
    #expect(prompt.contains("Always delegate any check on whether a session has responded, finished, or is still working"))

    var managed = context
    managed.managesSessions = true
    let managedPrompt = VoiceInstructions.build(managed, engine: .gptLive)
    #expect(managedPrompt.contains("You can message, read, or check any session in place without moving the user's screen; only open a session or draft when the user asks to view or switch to it."))
    #expect(VoiceDelegator.instructions.contains("Do NOT call open_session just to message, read, or check another session"))
    #expect(VoiceDelegator.instructions.contains("always call read_session (or list_sessions) in this turn"))
  }

  @Test func quietGateNeverCutsOffSpeechAndHasNoCap() {
    #expect(VoiceCallTiming.live.liveAppendQuiet == .milliseconds(900))
    #expect(VoiceCallTiming.live.liveAppendReplyWait == .milliseconds(1_500))
    #expect(VoiceCallTiming.live.liveAppendMaxHold == .zero, "Nothing forces a held update out while the user talks")
    #expect(VoiceCallTiming.live.liveUserQuietGap == .seconds(2))
    #expect(VoiceCallTiming.live.liveMicVoiceLevel == 0.35)
    #expect(VoiceCallTiming.live.liveBargeIn == .milliseconds(600))

    let t0 = ContinuousClock.Instant.now

    // 1. Assistant's 5 s response with a playback drain: the full 900 ms
    // post-speech `quietWindow` is still enforced after playback drains at 5 s.
    var assistantGate = VoiceCallTiming.live.quietGate
    assistantGate.noteAssistantSpeaking(true, at: t0)
    assistantGate.noteHeld(at: t0)
    #expect(assistantGate.delay(at: t0.advanced(by: .seconds(3))) == .milliseconds(900))
    assistantGate.noteAssistantSpeaking(false, at: t0.advanced(by: .seconds(5)))
    #expect(
      assistantGate.delay(at: t0.advanced(by: .seconds(5))) == .milliseconds(900),
      "Draining after a 5 s assistant reply must still enforce the 900 ms post-speech quiet window"
    )
    #expect(assistantGate.delay(at: t0.advanced(by: .milliseconds(5_500))) == .milliseconds(400))
    #expect(assistantGate.delay(at: t0.advanced(by: .milliseconds(5_900))) == nil)

    // 2. User's continuous 6 s utterance holds throughout, then the 2 s
    // quiet gap applies before releasing at 8 s.
    var userGate = VoiceCallTiming.live.quietGate
    userGate.noteUserSpoke(at: t0)
    userGate.noteHeld(at: t0)
    for step in 1...12 {
      let at = t0.advanced(by: .milliseconds(step * 500))
      userGate.noteUserSpoke(at: at)
      #expect(userGate.delay(at: at) == .seconds(2), "Continuous user speech at \(step * 500) ms holds")
    }
    #expect(userGate.delay(at: t0.advanced(by: .milliseconds(6_500))) == .milliseconds(1_500))
    #expect(userGate.delay(at: t0.advanced(by: .milliseconds(8_000))) == nil)

    // 3. Kit's Oct 30 dictation: transcript fragments 1.2 s apart for 20 s
    // never release a held update (a 5 s cap used to, 1.5 s into a pause).
    var dictation = VoiceCallTiming.live.quietGate
    dictation.noteUserSpoke(at: t0)
    dictation.noteHeld(at: t0)
    for fragment in 1...16 {
      let at = t0.advanced(by: .milliseconds(fragment * 1_200))
      #expect(dictation.delay(at: at.advanced(by: .milliseconds(-1))) != nil, "Held between fragments at \(fragment * 1_200) ms")
      dictation.noteUserSpoke(at: at)
    }
    // The microphone hears them talk on with no fragment for 2.5 s.
    let lastFragment = t0.advanced(by: .milliseconds(19_200))
    dictation.noteUserVoice(at: lastFragment.advanced(by: .milliseconds(2_500)))
    #expect(dictation.delay(at: lastFragment.advanced(by: .milliseconds(3_000))) == .milliseconds(1_500))
    #expect(dictation.holdReason(at: lastFragment.advanced(by: .milliseconds(3_000))) == "user speaking")
    #expect(dictation.delay(at: lastFragment.advanced(by: .milliseconds(4_500))) == nil, "Out after 2 s of real quiet")
  }
}

@Suite(.serialized)
@MainActor
struct VoiceEnginePersistenceTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  private func makeMigrationStore(
    engine: VoiceEngine?,
    openAIKey: String? = nil,
    xaiKey: String? = nil,
    verifiedFingerprint: String? = nil,
    migrated: Bool = false,
    includesHome: Bool = true,
    defaults: UserDefaults? = nil
  ) -> TestStoreOf<AppFeature> {
    let server = self.server
    return TestStore(
      initialState: {
        var state = AppFeature.State()
        if includesHome {
          state.home = HomeFeature.State(
            server: server,
            snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
          )
        }
        return state
      }()
    ) {
      AppFeature()
    } withDependencies: {
      if let defaults {
        $0.defaultAppStorage = defaults
      }
      if let engine {
        @Shared(.voiceEngine) var voiceEngine = .gptLive
        $voiceEngine.withLock { $0 = engine }
      }
      @Shared(.openAIAPIKey) var openAIAPIKey: String?
      @Shared(.xaiAPIKey) var xaiAPIKey: String?
      @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
      $openAIAPIKey.withLock { $0 = openAIKey }
      $xaiAPIKey.withLock { $0 = xaiKey }
      $verifiedKeyFingerprint.withLock { $0 = verifiedFingerprint }
      if migrated {
        @Shared(.voiceEngineMigratedToGPTLive) var migratedFlag = false
        $migratedFlag.withLock { $0 = true }
      } else if defaults == nil {
        @Shared(.voiceEngineMigratedToGPTLive) var migratedFlag = false
        $migratedFlag.withLock { $0 = false }
      }
    }
  }

  private func resetVoiceEngineState() {
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false
    $voiceEngine.withLock { $0 = .gptLive }
    $openAIAPIKey.withLock { $0 = nil }
    $xaiAPIKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
    $migrated.withLock { $0 = false }
  }

  @Test func realtimeMigratesToGPTLive() async {
    defer { resetVoiceEngineState() }
    let store = makeMigrationStore(engine: .realtime)
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false

    await store.send(.task) {
      $0.home?.sessionDetail?.$voiceEngine.withLock { $0 = .gptLive }
    }
    #expect(store.state.home?.sessionDetail?.voiceEngine == .gptLive)
    #expect(migrated)
  }

  @Test func grokWithVerifiedOpenAIKeyMigratesToGPTLive() async {
    defer { resetVoiceEngineState() }
    let fingerprint = VoiceKeyFingerprint.make(key: "sk-test", model: VoiceEngine.gptLive.modelID)
    let store = makeMigrationStore(
      engine: .grok,
      openAIKey: "sk-test",
      xaiKey: "xai-test",
      verifiedFingerprint: fingerprint
    )
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false

    await store.send(.task) {
      $0.home?.sessionDetail?.$voiceEngine.withLock { $0 = .gptLive }
    }
    #expect(store.state.home?.sessionDetail?.voiceEngine == .gptLive)
    #expect(migrated)
  }

  @Test func grokWithoutVerifiedOpenAIKeyStaysOnGrok() async {
    defer { resetVoiceEngineState() }
    let withoutKey = makeMigrationStore(engine: .grok, openAIKey: nil, xaiKey: "xai-test")
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false

    await withoutKey.send(.task)
    #expect(withoutKey.state.home?.sessionDetail?.voiceEngine == .grok)
    #expect(migrated)

    let whitespaceKey = makeMigrationStore(engine: .grok, openAIKey: "   \n ", xaiKey: "xai-test")
    await whitespaceKey.send(.task)
    #expect(whitespaceKey.state.home?.sessionDetail?.voiceEngine == .grok)
    #expect(migrated)

    let unverifiedKey = makeMigrationStore(
      engine: .grok,
      openAIKey: "sk-test",
      xaiKey: "xai-test",
      verifiedFingerprint: nil
    )
    await unverifiedKey.send(.task)
    #expect(unverifiedKey.state.home?.sessionDetail?.voiceEngine == .grok)
    #expect(migrated)

    let realtimeFingerprint = VoiceKeyFingerprint.make(key: "sk-test", model: VoiceEngine.realtime.modelID)
    let mismatchedModel = makeMigrationStore(
      engine: .grok,
      openAIKey: "sk-test",
      xaiKey: "xai-test",
      verifiedFingerprint: realtimeFingerprint
    )
    await mismatchedModel.send(.task)
    #expect(mismatchedModel.state.home?.sessionDetail?.voiceEngine == .grok)
    #expect(migrated)

    let otherKeyFingerprint = VoiceKeyFingerprint.make(key: "sk-other", model: VoiceEngine.gptLive.modelID)
    let mismatchedKey = makeMigrationStore(
      engine: .grok,
      openAIKey: "sk-test",
      xaiKey: "xai-test",
      verifiedFingerprint: otherKeyFingerprint
    )
    await mismatchedKey.send(.task)
    #expect(mismatchedKey.state.home?.sessionDetail?.voiceEngine == .grok)
    #expect(migrated)
  }

  @Test func gptLiveStaysUnchanged() async {
    defer { resetVoiceEngineState() }
    let store = makeMigrationStore(engine: .gptLive, openAIKey: "sk-test")
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false

    await store.send(.task)
    #expect(store.state.home?.sessionDetail?.voiceEngine == .gptLive)
    #expect(migrated)
  }

  @Test func freshInstallWithNoPersistedEngineWritesOnlyMarker() async {
    defer { resetVoiceEngineState() }
    let suiteName = "voice-migration-fresh-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = makeMigrationStore(engine: nil, includesHome: false, defaults: defaults)
    #expect(defaults.object(forKey: "voice-engine") == nil)
    #expect(defaults.object(forKey: "voice-engine-migrated-to-gpt-live") == nil)

    await store.send(.task)
    #expect(defaults.object(forKey: "voice-engine") == nil)
    #expect(defaults.object(forKey: "voice-engine-migrated-to-gpt-live") as? Bool == true)
  }

  @Test func newStoreWithMarkerAlreadySetDoesNothing() async {
    defer { resetVoiceEngineState() }
    let realtimeStore = makeMigrationStore(engine: .realtime, migrated: true)
    await realtimeStore.send(.task)
    #expect(realtimeStore.state.home?.sessionDetail?.voiceEngine == .realtime)

    let verifiedFingerprint = VoiceKeyFingerprint.make(key: "sk-test", model: VoiceEngine.gptLive.modelID)
    let grokStore = makeMigrationStore(
      engine: .grok,
      openAIKey: "sk-test",
      xaiKey: "xai-test",
      verifiedFingerprint: verifiedFingerprint,
      migrated: true
    )
    await grokStore.send(.task)
    #expect(grokStore.state.home?.sessionDetail?.voiceEngine == .grok)
  }

  @Test func migrationRunsOnlyOnce() async {
    defer { resetVoiceEngineState() }
    let store = makeMigrationStore(engine: .grok, openAIKey: "sk-test", xaiKey: "xai-test", verifiedFingerprint: nil)
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false

    await store.send(.task)
    #expect(store.state.home?.sessionDetail?.voiceEngine == .grok)
    #expect(migrated)

    let fingerprint = VoiceKeyFingerprint.make(key: "sk-test", model: VoiceEngine.gptLive.modelID)
    await store.send(.home(.settings(.verifiedVoiceKeyFingerprintChanged(fingerprint))))
    await store.send(.task)
    #expect(store.state.home?.sessionDetail?.voiceEngine == .grok)
  }

  @Test func laterManualChoiceSticks() async {
    defer { resetVoiceEngineState() }
    let store = makeMigrationStore(engine: .realtime, openAIKey: "sk-test")

    await store.send(.task) {
      $0.home?.sessionDetail?.$voiceEngine.withLock { $0 = .gptLive }
    }
    await store.send(.home(.settings(.voiceEngineChanged(.realtime)))) {
      $0.home?.sessionDetail?.$voiceEngine.withLock { $0 = .realtime }
    }
    await store.send(.task)
    #expect(store.state.home?.sessionDetail?.voiceEngine == .realtime)

    await store.send(.home(.settings(.voiceEngineChanged(.grok)))) {
      $0.home?.sessionDetail?.$voiceEngine.withLock { $0 = .grok }
    }
    await store.send(.task)
    #expect(store.state.home?.sessionDetail?.voiceEngine == .grok)

    // A manual choice before launch migration also marks migration complete.
    let prechosen = makeMigrationStore(engine: .gptLive, openAIKey: "sk-test", migrated: false)
    await prechosen.send(.home(.settings(.voiceEngineChanged(.realtime)))) {
      $0.home?.sessionDetail?.$voiceEngine.withLock { $0 = .realtime }
    }
    await prechosen.send(.task)
    #expect(prechosen.state.home?.sessionDetail?.voiceEngine == .realtime)
  }

  @Test func defaultsToGPTLiveAndPersistsSelectionAcrossCalls() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    @Shared(.voiceEngine) var voiceEngine
    $voiceEngine.withLock { $0 = .gptLive }
    #expect(voiceEngine == .gptLive)
    #expect(voiceEngine.title == "GPT-Live")
    #expect(voiceEngine.modelID == "gpt-live-1.1")

    let startedConfigs = LockIsolated<[RealtimeSessionConfig]>([])
    let verifiedModels = LockIsolated<[String]>([])
    let startedKeys = LockIsolated<[String]>([])
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.realtimePreflight.verify = { _, model in verifiedModels.withValue { $0.append(model) } }
      $0.voiceCall.start = { key, config in
        startedKeys.withValue { $0.append(key) }
        startedConfigs.withValue { $0.append(config) }
        return .finished()
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }

    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(verifiedModels.value == ["gpt-live-1.1"])
    #expect(startedConfigs.value.first?.engine == .gptLive)
    #expect(startedConfigs.value.first?.model == "gpt-live-1.1")
    #expect(startedConfigs.value.first?.tools.isEmpty == true)

    // Switching to Realtime persists and starts the next call with Realtime's model and tools.
    $voiceEngine.withLock { $0 = .realtime }
    #expect(voiceEngine == .realtime)
    #expect(voiceEngine.title == "Realtime")
    #expect(voiceEngine.modelID == "gpt-realtime-2.1")

    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(verifiedModels.value == ["gpt-live-1.1", "gpt-realtime-2.1"])
    #expect(startedConfigs.value.last?.engine == .realtime)
    #expect(startedConfigs.value.last?.model == "gpt-realtime-2.1")
    #expect(startedConfigs.value.last?.tools.map(\.name) == ["delegate", "end_voice_session"])

    // Grok Voice needs its own xAI key: the OpenAI one doesn't start it.
    #expect(startedKeys.value == ["sk-test", "sk-test"])
    $voiceEngine.withLock { $0 = .grok }
    #expect(voiceEngine.title == "Grok Voice")
    #expect(voiceEngine.provider == .xAI)
    await store.send(.start)
    #expect(store.state.phase == .failed("Add your xAI API key in Settings to use Voice."))
    #expect(startedKeys.value.count == 2)
    let availability = SessionFeature.State(server: server, session: session)
    availability.$voiceModeEnabled.withLock { $0 = true }
    defer { availability.$voiceModeEnabled.withLock { $0 = false } }
    #expect(!availability.isVoiceAvailable)

    store.state.$xaiAPIKey.withLock { $0 = "xai-test" }
    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(verifiedModels.value.last == "grok-voice-3.0")
    #expect(startedKeys.value == ["sk-test", "sk-test", "xai-test"])
    #expect(startedConfigs.value.last?.engine == .grok)
    #expect(startedConfigs.value.last?.model == "grok-voice-3.0")
    #expect(startedConfigs.value.last?.tools.map(\.name) == ["delegate", "end_voice_session"], "Grok delegates through tools, like Realtime")
    #expect(store.state.usesDelegator == false)
    store.state.$xaiAPIKey.withLock { $0 = nil }

    $voiceEngine.withLock { $0 = .gptLive }
  }
}

struct LiveRTCTests {
  @Test func sessionRequestLeavesTheAudioFormatToSDPAndPreNegotiatesTheEventChannel() throws {
    let config = LiveSessionConfig(instructions: "Be concise.", input: [LiveInputMessage(role: .user, text: "Hi")])
    let data = try LiveRTC.requestBody(config: config, sdp: "v=0\r\n")
    let json = try JSONDecoder().decode(RealtimeJSON.self, from: data)
    #expect(json["transport"]?["type"] == .string("webrtc"))
    #expect(json["transport"]?["sdp"] == .string("v=0\r\n"))
    #expect(json["transport"]?["dcid"] == .number(4))
    let session = try #require(json["session"])
    #expect(session["model"] == .string("gpt-live-1.1"))
    #expect(session["audio"]?["format"] == nil)
    #expect(session["audio"]?["output"]?["voice"] == .string("marin"))
    #expect(session["delegation"]?["type"] == .string("client"))
    #expect(session["input"] != nil)
    #expect(json["type"] == nil, "The HTTP request starts the session; no session.start")
  }

  /// One second later: `received` packets in, `lost` lost, `concealed` of
  /// 48 000 samples concealed.
  private func step(_ last: LiveRTCLinkSample, received: Double = 50, lost: Double = 0, concealed: Double = 0,
                    roundTrip: Double = 0.06, outboundLoss: Double = 0) -> LiveRTCLinkSample {
    LiveRTCLinkSample(
      path: "udp", roundTrip: roundTrip,
      packetsReceived: last.packetsReceived + received, packetsLost: last.packetsLost + lost,
      samplesReceived: last.samplesReceived + 48_000, samplesConcealed: last.samplesConcealed + concealed,
      jitter: 0.002, outboundLoss: outboundLoss
    )
  }

  @Test func aCleanLinkStaysHealthy() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    for _ in 0..<20 {
      sample = step(sample, lost: 1, concealed: 400)
      #expect(watch.add(sample) == nil)
    }
    #expect(!watch.isPoor)
    #expect(watch.summary()?.hasPrefix("WebRTC · udp") == true)
  }

  @Test func lossMakesItWeakAndThreeHealthySecondsRecoverIt() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    sample = step(sample, received: 40, lost: 10)
    #expect(watch.add(sample) == nil, "one lossy second is hidden by the jitter buffer")
    #expect(watch.summary()?.hasPrefix("⚠︎") == true, "but the log still notes it")
    sample = step(sample, received: 40, lost: 10)
    #expect(watch.add(sample) == true, "two make it weak")
    sample = step(sample, received: 40, lost: 10)
    #expect(watch.add(sample) == nil, "reported once")
    sample = step(sample)
    #expect(watch.add(sample) == nil)
    sample = step(sample)
    #expect(watch.add(sample) == nil)
    sample = step(sample)
    #expect(watch.add(sample) == false)
    #expect(!watch.isPoor)
  }

  @Test func concealmentAStalledDownlinkOursBeingLostOrALongRoundTripAreWeak() {
    for weaken in [
      { (s: LiveRTCLinkSample, t: LiveRTCLinkWatchTester) in t.step(s, concealed: 12_000) },
      { (s: LiveRTCLinkSample, t: LiveRTCLinkWatchTester) in t.step(s, outboundLoss: 0.2) },
      { (s: LiveRTCLinkSample, t: LiveRTCLinkWatchTester) in t.step(s, roundTrip: 1.2) },
    ] {
      var watch = LiveRTCLinkWatch()
      let tester = LiveRTCLinkWatchTester()
      var sample = LiveRTCLinkSample()
      _ = watch.add(sample)
      sample = weaken(sample, tester)
      #expect(watch.add(sample) == nil, "a lone bad second doesn't warn")
      sample = weaken(sample, tester)
      #expect(watch.add(sample) == true)
    }
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    sample = step(sample, received: 0)
    #expect(watch.add(sample) == nil, "one quiet second is fine")
    sample = step(sample, received: 0)
    #expect(watch.add(sample) == true, "two are a stalled downlink")
  }

  @Test func blipsDontWarnButTwoBadSecondsOfThreeDo() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    for _ in 0..<5 {
      sample = step(sample, roundTrip: 1.2)
      #expect(watch.add(sample) == nil)
      sample = step(sample)
      #expect(watch.add(sample) == nil)
      sample = step(sample)
      #expect(watch.add(sample) == nil, "a blip every few seconds never warns")
    }
    sample = step(sample, received: 40, lost: 10)
    #expect(watch.add(sample) == nil)
    sample = step(sample)
    #expect(watch.add(sample) == nil)
    sample = step(sample, concealed: 12_000)
    #expect(watch.add(sample) == true, "two bad seconds in three warn, whatever went wrong")
  }

  @Test func concealmentOverSilenceIsNotWeak() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    for _ in 0..<5 {
      let next = step(sample, concealed: 30_000)
      sample = LiveRTCLinkSample(
        path: next.path, roundTrip: next.roundTrip,
        packetsReceived: next.packetsReceived, packetsLost: next.packetsLost,
        samplesReceived: next.samplesReceived, samplesConcealed: next.samplesConcealed,
        silentConcealedSamples: sample.silentConcealedSamples + 30_000,
        jitter: next.jitter, outboundLoss: next.outboundLoss
      )
      #expect(watch.add(sample) == nil)
    }
    #expect(!watch.isPoor)
  }

  @Test func audibleConcealmentCountsWhenSomeIsOverSilence() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    for expected in [nil, true] as [Bool?] {
      let next = step(sample, concealed: 30_000)
      sample = LiveRTCLinkSample(
        path: next.path, roundTrip: next.roundTrip,
        packetsReceived: next.packetsReceived, packetsLost: next.packetsLost,
        samplesReceived: next.samplesReceived, samplesConcealed: next.samplesConcealed,
        silentConcealedSamples: sample.silentConcealedSamples + 10_000,
        jitter: next.jitter, outboundLoss: next.outboundLoss
      )
      #expect(watch.add(sample) == expected, "20,000 of 48,000 samples concealed over speech")
    }
  }

  @Test func aResetSilenceCounterDoesntLookLikeConcealment() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample(packetsReceived: 50, samplesReceived: 48_000, samplesConcealed: 40_000, silentConcealedSamples: 40_000)
    _ = watch.add(sample)
    for _ in 0..<3 {
      sample = LiveRTCLinkSample(
        packetsReceived: sample.packetsReceived + 50, samplesReceived: sample.samplesReceived + 48_000,
        samplesConcealed: sample.samplesConcealed, silentConcealedSamples: 0
      )
      #expect(watch.add(sample) == nil)
    }
    #expect(!watch.isPoor)
  }

  @Test func aQuietSecondDoesntCountTowardRecovery() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    sample = step(sample, received: 40, lost: 10)
    _ = watch.add(sample)
    sample = step(sample, received: 40, lost: 10)
    #expect(watch.add(sample) == true)
    for received in [50.0, 50, 0, 50, 50] {
      sample = step(sample, received: received)
      #expect(watch.add(sample) == nil, "recovery needs 3 seconds that heard speech")
    }
    sample = step(sample)
    #expect(watch.add(sample) == false)
  }

  @Test func aDroppedLinkOrABackedUpEventChannelIsWeak() {
    var watch = LiveRTCLinkWatch()
    var sample = LiveRTCLinkSample()
    _ = watch.add(sample)
    watch.transportDown = true
    sample = step(sample)
    #expect(watch.add(sample) == true)
    watch.transportDown = false
    for _ in 0..<2 {
      sample = step(sample)
      #expect(watch.add(sample) == nil)
    }
    sample = step(sample)
    #expect(watch.add(sample) == false, "3 healthy seconds after it reconnects")
    // Reconnected before the next sample: still weak until it has recovered.
    watch.transportLost()
    #expect(watch.isPoor)
    watch.transportDown = false
    for _ in 0..<2 {
      sample = step(sample)
      #expect(watch.add(sample) == nil)
    }
    sample = step(sample)
    #expect(watch.add(sample) == false)
    var other = LiveRTCLinkWatch()
    var second = LiveRTCLinkSample()
    _ = other.add(second)
    second = step(second)
    #expect(other.add(second, channelBacklog: 100_000) == true)
  }

  @Test func onlyAnotherInterfaceCountsAsANetworkChange() {
    var watch = LiveRTCNetworkWatch()
    #expect(watch.update("wifi en0") == false, "the first path is the session's")
    #expect(watch.update("wifi en0") == false)
    #expect(watch.update(nil) == false, "no network: WebRTC rides out short gaps")
    #expect(watch.update("wifi en0") == false)
    #expect(watch.update("cellular pdp_ip0") == true)
    #expect(watch.update("cellular pdp_ip0") == false)
  }

  @Test func aNetworkThatBlocksWebRTCUsesWebSocketsForTenMinutes() {
    let choice = LiveTransportChoice()
    #expect(choice.prefersWebRTC)
    choice.webRTCFailed(at: Date())
    #expect(!choice.prefersWebRTC)
    choice.webRTCConnected()
    #expect(choice.prefersWebRTC)
    choice.webRTCFailed(at: Date().addingTimeInterval(-LiveTransportChoice.webSocketFor - 1))
    #expect(choice.prefersWebRTC, "tries WebRTC again after a while")
  }
}

/// Lets the weak-link cases share `LiveRTCTests.step` without capturing the suite.
private struct LiveRTCLinkWatchTester {
  func step(_ last: LiveRTCLinkSample, concealed: Double = 0, roundTrip: Double = 0.06, outboundLoss: Double = 0) -> LiveRTCLinkSample {
    LiveRTCLinkSample(
      path: "udp", roundTrip: roundTrip,
      packetsReceived: last.packetsReceived + 50, packetsLost: last.packetsLost,
      samplesReceived: last.samplesReceived + 48_000, samplesConcealed: last.samplesConcealed + concealed,
      jitter: 0.002, outboundLoss: outboundLoss
    )
  }
}

struct RealtimeRTCTests {
  private let config = RealtimeSessionConfig(instructions: "Be brief.", tools: [])

  @Test func callRequestIsMultipartWithTheSessionAndPreNegotiatedChannel() throws {
    let request = try RealtimeRTC.request(apiKey: "sk-test", config: config, sdp: "v=0")
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/realtime/calls?dcid=4")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
    #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
    let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
    #expect(body.contains("name=\"sdp\"\r\n\r\nv=0\r\n"))
    #expect(body.contains("name=\"session\""))
    #expect(body.contains("\"model\":\"gpt-realtime-2.1\""))
    #expect(!body.contains("audio/pcm"), "WebRTC negotiates the format in SDP")
  }

  @Test func updatesOverWebRTCLeaveTheAudioFormatOut() {
    let rtc = config.sessionUpdate(includeAudioFormat: false)
    #expect(rtc["session"]?["audio"]?["input"]?["format"] == nil)
    #expect(rtc["session"]?["audio"]?["output"]?["format"] == nil)
    #expect(rtc["session"]?["audio"]?["output"]?["voice"] == .string("marin"))
    #expect(rtc["session"]?["audio"]?["input"]?["turn_detection"]?["type"] == .string("semantic_vad"))
    #expect(config.sessionUpdate["session"]?["audio"]?["input"]?["format"]?["type"] == .string("audio/pcm"))
  }

  private func event(_ json: String) -> Data { Data(json.utf8) }
  private let chunk = Data(count: 1_920) // 40 ms

  @Test func speechIsWhatTheServiceSaysItIsSendingTaggedWithItsResponseAndItem() {
    var speech = RealtimeRTCSpeech()
    #expect(speech.event(for: chunk) == nil, "silence before a reply is dropped")
    speech.observe(event(#"{"type":"response.created","response":{"id":"resp_1"}}"#))
    speech.observe(event(#"{"type":"response.output_item.added","item":{"id":"item_1","type":"message"}}"#))
    speech.observe(event(#"{"type":"output_audio_buffer.started","response_id":"resp_1"}"#))
    #expect(speech.event(for: chunk) == .outputAudio(responseID: "resp_1", itemID: "item_1", pcm: chunk))
    speech.observe(event(#"{"type":"output_audio_buffer.stopped","response_id":"resp_1"}"#))
    var tail = 0
    while speech.event(for: chunk) != nil { tail += 1 }
    #expect(tail == RealtimeRTCSpeech.tailMilliseconds / 40, "a short tail lets the last words through")
  }

  @Test func aClearedBufferStopsAtOnce() {
    var speech = RealtimeRTCSpeech()
    speech.observe(event(#"{"type":"output_audio_buffer.started","response_id":"resp_1"}"#))
    #expect(speech.event(for: chunk) != nil)
    speech.observe(event(#"{"type":"output_audio_buffer.cleared","response_id":"resp_1"}"#))
    #expect(speech.event(for: chunk) == nil)
  }
}

struct VoiceDelegatorRoundTests {
  /// Runs a request whose model asks for a wait every round until
  /// `answerOnLastRound` lets it answer, returning the outcome and every input.
  private func run(answerOnLastRound: Bool) async throws -> (VoiceDelegator.Outcome, [[VoiceDelegator.InputItem]]) {
    let inputs = LockIsolated<[[VoiceDelegator.InputItem]]>([])
    let client = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
      let round = inputs.withValue { $0.append(input); return $0.count }
      if answerOnLastRound, input.contains(.user(VoiceDelegator.lastRoundNote)) {
        return .init(id: "r\(round)", calls: [], text: "The build is still running.")
      }
      return .init(id: "r\(round)", calls: [.init(callID: "c\(round)", name: "wait_for_session", arguments: "{}")], text: "")
    }
    let tools = VoiceDelegatorTools(
      run: { _ in #"{"finished":false,"latest_reply":""}"# },
      sent: { [] },
      note: { _ in }
    )
    let outcome = try await client.run(apiKey: "key", request: "Wait for the build.", previousResponseID: nil, tools: tools)
    return (outcome, inputs.value)
  }

  /// Many waits on a long job fit, and the last round answers with where
  /// things stand rather than giving up.
  @Test func longWorkGetsManyRoundsAndTheLastOneAnswers() async throws {
    let (outcome, inputs) = try await run(answerOnLastRound: true)
    #expect(VoiceDelegator.maxRounds >= 30)
    #expect(inputs.count == VoiceDelegator.maxRounds)
    #expect(outcome.reply == "The build is still running.")
    #expect(outcome.responseID == "r\(VoiceDelegator.maxRounds)")
    // Only the last round is told to answer.
    #expect(inputs.dropLast().allSatisfy { !$0.contains(.user(VoiceDelegator.lastRoundNote)) })
    #expect(inputs.last?.first == .toolOutput(callID: "c\(VoiceDelegator.maxRounds - 1)", output: #"{"finished":false,"latest_reply":""}"#))
    #expect(inputs.last?.last == .user(VoiceDelegator.lastRoundNote))
  }

  @Test func aRunThatNeverAnswersStopsAtTheCapSayingWorkContinues() async throws {
    let (outcome, inputs) = try await run(answerOnLastRound: false)
    #expect(inputs.count == VoiceDelegator.maxRounds)
    #expect(outcome.reply == VoiceDelegator.outOfRoundsReply && outcome.responseID == nil, "Never chain onto unanswered calls")
  }
}
