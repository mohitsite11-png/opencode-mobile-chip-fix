import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct CallVoiceTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  @Test func defaultsToMarinAndPersists() {
    @Shared(.callVoice) var callVoice
    $callVoice.withLock { $0 = .default }
    #expect(callVoice == .marin)

    $callVoice.withLock { $0 = .cedar }
    @Shared(.callVoice) var reread
    #expect(reread == .cedar, "Another reader of the key sees the choice")

    $callVoice.withLock { $0 = .default }
  }

  @Test func eachEngineOffersItsDocumentedVoices() {
    #expect(CallVoice.supported(by: .realtime).map(\.rawValue) == [
      "alloy", "ash", "ballad", "cedar", "coral", "echo", "marin", "sage", "shimmer", "verse",
    ])
    #expect(CallVoice.supported(by: .gptLive).count == 22)
    #expect(CallVoice.supported(by: .grok).map(\.rawValue) == [
      "altair", "ara", "atlas", "aurora", "carina", "castor", "celeste", "cosmo", "eve", "helios", "helix", "iris", "kepler",
      "leo", "liora", "lumen", "luna", "lux", "naksh", "orion", "perseus", "rex", "rigel", "sal", "sirius", "ursa", "zagan", "zenith",
    ])
    #expect(CallVoice.allCases.count == 50, "Every voice belongs to OpenAI or xAI, never both")
    for voice in CallVoice.allCases {
      #expect(voice.isSupported(by: .gptLive) != voice.isSupported(by: .grok), "\(voice)")
      #expect(voice.isSupported(by: voice.provider == .xAI ? .grok : .gptLive), "\(voice)")
    }
    for voice in [CallVoice.quartz, .ripple, .vesper, .willow, .stone, .gleam, .meridian, .bossa, .tempo, .beacon, .delta, .cinder] {
      #expect(!voice.isSupported(by: .realtime), "\(voice) is GPT-Live only")
      #expect(voice.accent != nil)
    }
    #expect(CallVoice.marin.accent == nil)
  }

  @Test func anUnsupportedChoiceFallsBackToTheDefault() {
    #expect(CallVoice.quartz.resolved(for: .gptLive) == .quartz)
    #expect(CallVoice.quartz.resolved(for: .realtime) == .marin)
    #expect(CallVoice.cedar.resolved(for: .realtime) == .cedar)
    #expect(CallVoicePicker.rowValue(.cedar, engine: .realtime) == "Cedar")
    #expect(CallVoicePicker.rowValue(.quartz, engine: .gptLive) == "Quartz")
    #expect(CallVoicePicker.rowValue(.quartz, engine: .realtime) == "Marin · Quartz unavailable")
    // Grok Voice falls back to xAI's own default, and OpenAI's to theirs.
    #expect(CallVoice.marin.resolved(for: .grok) == .eve)
    #expect(CallVoice.rex.resolved(for: .grok) == .rex)
    #expect(CallVoice.rex.resolved(for: .gptLive) == .marin)
    #expect(CallVoicePicker.rowValue(.marin, engine: .grok) == "Eve", "Another provider's voice goes unmentioned")
    #expect(CallVoicePicker.rowValue(.rex, engine: .realtime) == "Marin")
  }

  @Test func startConfigsCarryTheVoice() throws {
    let live = LiveSessionConfig(voice: .quartz, instructions: "Be concise.")
    let start = try JSONDecoder().decode(RealtimeJSON.self, from: LiveCommand.sessionStart(live).encoded())
    #expect(start["session"]?["audio"]?["output"]?["voice"] == .string("quartz"))
    #expect(live.sessionPayload(includeAudioFormat: false)["audio"]?["output"]?["voice"] == .string("quartz"))

    let realtime = RealtimeSessionConfig(voice: .cedar, instructions: "Be brief.", tools: [])
    #expect(realtime.sessionUpdate["session"]?["audio"]?["output"]?["voice"] == .string("cedar"))
    #expect(realtime.sessionUpdate(includeAudioFormat: false)["session"]?["audio"]?["output"]?["voice"] == .string("cedar"))
    #expect(realtime.liveSessionConfig().voice == .cedar, "GPT-Live's start is built from the same config")

    #expect(LiveSessionConfig(instructions: "").voice == .marin)
    #expect(RealtimeSessionConfig(instructions: "", tools: []).voice == .marin)
  }

  @Test func callsStartWithTheChosenVoiceForTheirEngine() async {
    @Shared(.voiceEngine) var voiceEngine
    @Shared(.callVoice) var callVoice
    let started = LockIsolated<[RealtimeSessionConfig]>([])
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.realtimePreflight.verify = { _, _ in }
      $0.voiceCall.start = { _, config in
        started.withValue { $0.append(config) }
        return .finished()
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }

    // GPT-Live speaks with its own regional voice.
    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .quartz }
    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(started.value.last?.engine == .gptLive)
    #expect(started.value.last?.voice == .quartz)
    #expect(started.value.last?.liveSessionConfig().sessionStart()["session"]?["audio"]?["output"]?["voice"] == .string("quartz"))
    #expect(store.state.activeVoice == .quartz)

    // Realtime doesn't offer it: the call uses the default, and the choice stays saved.
    $voiceEngine.withLock { $0 = .realtime }
    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(started.value.last?.engine == .realtime)
    #expect(started.value.last?.voice == .marin)
    #expect(callVoice == .quartz)

    // A voice Realtime offers goes into its session update.
    $callVoice.withLock { $0 = .cedar }
    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(started.value.last?.voice == .cedar)
    #expect(started.value.last?.sessionUpdate["session"]?["audio"]?["output"]?["voice"] == .string("cedar"))

    // Grok Voice uses xAI's default for an OpenAI choice, and its own voice at the top of the update.
    $voiceEngine.withLock { $0 = .grok }
    store.state.$xaiAPIKey.withLock { $0 = "xai-test" }
    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(started.value.last?.engine == .grok)
    #expect(started.value.last?.voice == .eve)
    $callVoice.withLock { $0 = .rex }
    await store.send(.start)
    await store.receive(\.callEnded)
    #expect(started.value.last?.sessionUpdate["session"]?["voice"] == .string("rex"))
    store.state.$xaiAPIKey.withLock { $0 = nil }

    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .default }
  }

  @Test func theCallLogNamesTheVoice() async throws {
    @Shared(.voiceEngine) var voiceEngine
    @Shared(.callVoice) var callVoice
    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .cedar }
    let directory = FileManager.default.temporaryDirectory.appending(component: "call-voice-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    let id = UUID()
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.uuid = .constant(id)
      $0.realtimePreflight.verify = { _, _ in }
      $0.voiceCall.start = { _, _ in .finished() }
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }

    await store.send(.start)
    await store.receive(\.callEnded)
    let log = try #require(recorder.list().first { $0.id == id })
    #expect(log.notes.contains { $0.kind == .marker && $0.text == "Voice: cedar" })

    let client = VoiceCallLogClient(recorder: recorder)
    #expect(client.list().map(\.id) == [id])
    client.delete(id)
    #expect(client.list().isEmpty)

    $callVoice.withLock { $0 = .default }
  }

  @Test func keyRowSwitchesWithProviderAndReflectsMissingSavedVerifiedAndServerKey() async {
    let clock = TestClock()
    @Shared(.voiceEngineMigratedToGPTLive) var migrated = false
    $migrated.withLock { $0 = true }
    // Gemini Live, below, runs on the server calls start from.
    let state = VoiceSettingsFeature.State(server: server)
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$voiceEngine.withLock { $0 = .gptLive }
    state.$openAIAPIKey.withLock { $0 = nil }
    state.$xaiAPIKey.withLock { $0 = nil }
    state.$verifiedKeyFingerprint.withLock { $0 = nil }
    // This iPhone's key rows; the Voice Provider row names the provider.
    state.$voiceServer.withLock { $0 = .phone }
    defer { state.$voiceServer.withLock { $0 = .automatic } }

    let store = TestStore(initialState: state) {
      VoiceSettingsFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.realtimePreflight.verify = { _, _ in }
    }

    #expect(store.state.modelRowValue == "GPT-Live")
    #expect(store.state.keyRowTitle == "OpenAI Key")
    #expect(store.state.keyStatus == .missing)
    #expect(store.state.keyBadgeTitle == "Missing")

    // Tap the key row to edit OpenAI's key; before verification finishes it shows Saved.
    await store.send(.keyRowTapped) {
      $0.isEditingKey = true
    }
    await store.send(.apiKeyEdited("sk-openai-123")) {
      $0.$openAIAPIKey.withLock { $0 = "sk-openai-123" }
    }
    #expect(store.state.keyRowTitle == "OpenAI Key")
    #expect(store.state.keyStatus == .saved)
    #expect(store.state.keyBadgeTitle == "Saved")

    // Switching to Grok Voice switches the key row to xAI Key, which is still Missing.
    await store.send(.voiceEngineChanged(.grok)) {
      $0.$voiceEngine.withLock { $0 = .grok }
    }
    #expect(store.state.modelRowValue == "xAI · Grok Voice")
    #expect(store.state.keyRowTitle == "xAI Key")
    #expect(store.state.keyStatus == .missing)
    #expect(store.state.keyBadgeTitle == "Missing")

    // Enter and verify an xAI key; it becomes Verified for Grok Voice.
    await store.send(.apiKeyEdited("xai-key-456")) {
      $0.$xaiAPIKey.withLock { $0 = "xai-key-456" }
    }
    #expect(store.state.keyStatus == .saved)
    let xaiFingerprint = VoiceKeyFingerprint.make(key: "xai-key-456", model: VoiceEngine.grok.modelID)
    await clock.advance(by: .milliseconds(800))
    await store.receive(.keyVerificationFinished(key: "xai-key-456", model: VoiceEngine.grok.modelID, .success(xaiFingerprint))) {
      $0.$verifiedKeyFingerprint.withLock { $0 = xaiFingerprint }
    }
    #expect(store.state.keyStatus == .verified)
    #expect(store.state.keyBadgeTitle == "Verified")

    // Switching back to GPT-Live shows OpenAI Key (Saved, then Verified after preflight).
    await store.send(.voiceEngineChanged(.gptLive)) {
      $0.$voiceEngine.withLock { $0 = .gptLive }
    }
    #expect(store.state.keyRowTitle == "OpenAI Key")
    #expect(store.state.keyStatus == .saved)
    let openAIFingerprint = VoiceKeyFingerprint.make(key: "sk-openai-123", model: VoiceEngine.gptLive.modelID)
    await clock.advance(by: .milliseconds(800))
    await store.receive(.keyVerificationFinished(key: "sk-openai-123", model: VoiceEngine.gptLive.modelID, .success(openAIFingerprint))) {
      $0.$verifiedKeyFingerprint.withLock { $0 = openAIFingerprint }
    }
    #expect(store.state.keyStatus == .verified)

    // With the server holding the key, the row becomes "Key on Your Server".
    store.state.$voiceServer.withLock { $0 = .automatic }
    store.state.$serverVoiceProvider.withLock { $0 = .geminiLive }
    defer {
      store.state.$serverVoiceProvider.withLock { $0 = .openAI }
    }
    await store.send(.routeChanged) {
      $0.isEditingKey = false
    }
    #expect(store.state.keyRowTitle == "Key on Your Server")
    #expect(store.state.keyBadgeTitle == "Gemini Live")
    await store.send(.keyRowTapped)
    await store.finish()

    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    $voiceModeEnabled.withLock { $0 = false }
    $voiceEngine.withLock { $0 = .gptLive }
    $openAIAPIKey.withLock { $0 = nil }
    $xaiAPIKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
  }

  @Test func previewRequiresAKeyPlaysOneAtATimeAndStopsOnTapOrDisappear() async {
    let clock = TestClock()
    let played = LockIsolated<[(CallVoice, VoiceProvider, String)]>([])
    let stopCount = LockIsolated(0)

    let state = VoiceSettingsFeature.State()
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$voiceEngine.withLock { $0 = .gptLive }
    state.$openAIAPIKey.withLock { $0 = nil }
    state.$xaiAPIKey.withLock { $0 = nil }
    state.$verifiedKeyFingerprint.withLock { $0 = nil }

    let store = TestStore(initialState: state) {
      VoiceSettingsFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.realtimePreflight.verify = { _, _ in }
      $0.voicePreview = VoicePreviewClient(
        play: { voice, provider, apiKey in
          played.withValue { $0.append((voice, provider, apiKey)) }
          if voice == .coral {
            throw VoicePreviewError.failed
          }
          try await clock.sleep(for: .seconds(10))
        },
        stop: {
          stopCount.withValue { $0 += 1 }
        }
      )
    }

    // No key: preview is disabled with a hint and tapping is a no-op.
    #expect(!store.state.canPreviewVoices)
    #expect(store.state.previewDisabledHint == "Add your OpenAI key to preview voices")
    await store.send(.previewVoiceTapped(.marin))
    #expect(played.value.isEmpty)

    // Save an OpenAI key: previewing Marin starts playback.
    let previewKeyFingerprint = VoiceKeyFingerprint.make(key: "sk-preview", model: VoiceEngine.gptLive.modelID)
    await store.send(.apiKeyEdited("sk-preview")) {
      $0.$openAIAPIKey.withLock { $0 = "sk-preview" }
    }
    await clock.advance(by: .milliseconds(800))
    await store.receive(.keyVerificationFinished(key: "sk-preview", model: VoiceEngine.gptLive.modelID, .success(previewKeyFingerprint))) {
      $0.$verifiedKeyFingerprint.withLock { $0 = previewKeyFingerprint }
    }
    #expect(store.state.canPreviewVoices)
    #expect(store.state.previewDisabledHint == nil)

    await store.send(.previewVoiceTapped(.marin)) {
      $0.previewingVoice = .marin
    }
    // Starting Cedar while Marin plays cancels Marin and plays only Cedar.
    await store.send(.previewVoiceTapped(.cedar)) {
      $0.previewingVoice = .cedar
    }
    #expect(played.value.map(\.0) == [.marin, .cedar])
    #expect(played.value.first?.1 == .openAI)
    #expect(played.value.first?.2 == "sk-preview")

    // Tapping Cedar again while it plays stops it immediately.
    await store.send(.previewVoiceTapped(.cedar)) {
      $0.previewingVoice = nil
    }
    #expect(stopCount.value == 1)

    // Starting a preview and leaving the page stops playback.
    await store.send(.previewVoiceTapped(.ash)) {
      $0.previewingVoice = .ash
    }
    await store.send(.voicePickerDisappeared) {
      $0.previewingVoice = nil
    }
    #expect(stopCount.value == 2)

    // A failed preview shows "Couldn’t play preview".
    await store.send(.previewVoiceTapped(.coral)) {
      $0.previewingVoice = .coral
    }
    await store.receive(.voicePreviewFailed(.coral)) {
      $0.previewingVoice = nil
      $0.previewError = "Couldn’t play preview"
    }
    await store.finish()

    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    $voiceModeEnabled.withLock { $0 = false }
    $openAIAPIKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
  }

  @Test func previewSynthesizesWithProviderTTSRetriesAndCachesPerProviderAndVoiceOnDisk() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: "voice-previews-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = VoicePreviewCache(directory: directory)
    let requests = LockIsolated<[URLRequest]>([])
    let playedBytes = LockIsolated<[Data]>([])
    let failFirst = LockIsolated(true)

    let client = VoicePreviewClient.makeLive(
      cache: cache,
      send: { request in
        requests.withValue { $0.append(request) }
        if failFirst.withValue({ let was = $0; $0 = false; return was }) {
          throw URLError(.cannotConnectToHost)
        }
        let tag = request.url?.host ?? "unknown"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data("mp3-\(tag)".utf8), response)
      },
      playAudio: { data in
        playedBytes.withValue { $0.append(data) }
      }
    )

    let retryPolicy = RetryPolicy(maxAttempts: 2, baseDelay: .zero, maxDelay: .zero, retryWindow: .seconds(5), waitsForNetwork: false)
    try await NetworkRetry.$policy.withValue(retryPolicy) {
      try await client.play(.marin, .openAI, "sk-openai")
    }
    // First attempt failed with cannotConnectToHost (.notSent); second succeeded via NetworkRetry and cached to disk.
    #expect(requests.value.count == 2)
    let openAIRequest = try #require(requests.value.last)
    #expect(openAIRequest.url?.absoluteString == "https://api.openai.com/v1/audio/speech")
    #expect(openAIRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-openai")
    let openAIBody = try JSONDecoder().decode(
      VoicePreviewRequest.OpenAIPayload.self,
      from: #require(openAIRequest.httpBody)
    )
    #expect(openAIBody == VoicePreviewRequest.OpenAIPayload(
      model: "gpt-4o-mini-tts",
      voice: "marin",
      input: "Hi, I’m Marin. Ready when you are.",
      response_format: "mp3"
    ))
    #expect(cache.load(voice: .marin, provider: .openAI) == Data("mp3-api.openai.com".utf8))
    #expect(playedBytes.value == [Data("mp3-api.openai.com".utf8)])

    // Playing Marin on OpenAI a second time uses the on-disk cache without hitting the network.
    try await client.play(.marin, .openAI, "sk-openai")
    #expect(requests.value.count == 2, "Cached clip is reused without another network request")
    #expect(playedBytes.value.count == 2)

    // Playing Eve on xAI hits https://api.x.ai/v1/tts and caches separately by provider and voice.
    try await client.play(.eve, .xAI, "xai-key")
    #expect(requests.value.count == 3)
    let xaiRequest = try #require(requests.value.last)
    #expect(xaiRequest.url?.absoluteString == "https://api.x.ai/v1/tts")
    #expect(xaiRequest.value(forHTTPHeaderField: "Authorization") == "Bearer xai-key")
    let xaiBody = try JSONDecoder().decode(
      VoicePreviewRequest.XAIPayload.self,
      from: #require(xaiRequest.httpBody)
    )
    #expect(xaiBody == VoicePreviewRequest.XAIPayload(
      text: "Hi, I’m Eve. Ready when you are.",
      voice_id: "eve",
      language: "en"
    ))
    #expect(cache.load(voice: .eve, provider: .xAI) == Data("mp3-api.x.ai".utf8))

    // Ambiguous mid-flight failures (networkConnectionLost) must not retry a non-idempotent TTS POST.
    let interruptedClient = VoicePreviewClient.makeLive(
      cache: cache,
      send: { request in
        requests.withValue { $0.append(request) }
        throw URLError(.networkConnectionLost)
      },
      playAudio: { _ in }
    )
    await #expect(throws: VoicePreviewError.failed) {
      try await NetworkRetry.$policy.withValue(retryPolicy) {
        try await interruptedClient.play(.cedar, .openAI, "sk-openai")
      }
    }
    #expect(requests.value.count == 4, "Ambiguous mid-flight failure is sent once and not retried")
  }
}
