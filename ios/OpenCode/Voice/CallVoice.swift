import AVFoundation
import Dependencies
import Foundation

/// A built-in voice a call speaks with. GPT-Live offers every OpenAI case;
/// Realtime offers only the ten it shares; Grok Voice offers xAI's own. All
/// fix the voice when the call starts (Realtime once it has spoken), so a
/// change applies to the next call.
///
/// Sources: openai-node `LiveAPI.BuiltInVoice` (`resources/live/live.ts`) and
/// `RealtimeAudioConfigOutput.voice` (`resources/realtime/realtime.ts`); OpenAI's
/// Managing GPT-Live sessions and Realtime conversations guides; xAI's Text to
/// Speech voice table (docs.x.ai, the same roster as Speech to Speech).
nonisolated enum CallVoice: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
  case alloy, ash, ballad, beacon, bossa, cedar, cinder, coral, delta, echo, gleam
  case marin, meridian, quartz, ripple, sage, shimmer, stone, tempo, verse, vesper, willow
  case altair, ara, atlas, aurora, carina, castor, celeste, cosmo, eve, helios, helix, iris, kepler
  case leo, liora, lumen, luna, lux, naksh, orion, perseus, rex, rigel, sal, sirius, ursa, zagan, zenith

  static let `default` = Self.marin
  /// xAI's default voice.
  static let grokDefault = Self.eve

  var id: Self { self }

  var title: String { rawValue.capitalized }

  /// How the regional voices speak; nil for the rest.
  var accent: String? {
    switch self {
    case .quartz, .ripple, .rigel: "Australian English"
    case .vesper, .eve, .leo: "British English"
    case .willow, .stone: "Irish English"
    case .gleam, .meridian: "North American English"
    case .bossa, .tempo: "Brazilian Portuguese"
    case .beacon: "Filipino English"
    case .delta, .cinder: "Southern U.S. English"
    case .naksh: "Indian English"
    default: nil
    }
  }

  var provider: VoiceProvider { Self.grok.contains(self) ? .xAI : .openAI }

  func isSupported(by engine: VoiceEngine) -> Bool {
    switch engine {
    case .gptLive: provider == .openAI
    case .realtime: Self.realtime.contains(self)
    case .grok: provider == .xAI
    }
  }

  static func supported(by engine: VoiceEngine) -> [Self] {
    allCases.filter { $0.isSupported(by: engine) }
  }

  /// The voice a call on `engine` uses for this saved choice: the choice
  /// itself, or the engine's default when it doesn't offer it.
  func resolved(for engine: VoiceEngine) -> Self {
    isSupported(by: engine) ? self : Self.fallback(for: engine)
  }

  static func fallback(for engine: VoiceEngine) -> Self {
    engine == .grok ? grokDefault : .default
  }

  private static let realtime: Set<Self> = [.alloy, .ash, .ballad, .coral, .echo, .sage, .shimmer, .verse, .marin, .cedar]

  private static let grok: Set<Self> = [
    .altair, .ara, .atlas, .aurora, .carina, .castor, .celeste, .cosmo, .eve, .helios, .helix, .iris, .kepler,
    .leo, .liora, .lumen, .luna, .lux, .naksh, .orion, .perseus, .rex, .rigel, .sal, .sirius, .ursa, .zagan, .zenith,
  ]
}

nonisolated extension CallVoice {
  /// Short fixed sample spoken when previewing a voice in Settings › Voice.
  var previewPrompt: String {
    "Hi, I’m \(title). Ready when you are."
  }
}

nonisolated extension VoiceProvider: CaseIterable, Codable, Hashable, Identifiable {
  static var allCases: [Self] { [.openAI, .xAI] }

  /// The providers Settings offers models from. The App Store build calls only
  /// through a server, which runs OpenAI (and Gemini, as a provider of its own),
  /// so Grok, which needs this iPhone's xAI key, isn't offered.
#if APP_STORE
  static var callable: [Self] { [.openAI] }
#else
  static var callable: [Self] { allCases }
#endif

  var id: Self { self }

  var keyRowTitle: String { "\(name) Key" }

  var keyPlaceholder: String { "\(name) API key" }

  var engines: [VoiceEngine] {
    VoiceEngine.allCases.filter { $0.provider == self }
  }
}

nonisolated extension VoiceEngine {
  /// Provider and model shown on the Settings › Voice Model row.
  var providerModelTitle: String { "\(provider.name) · \(title)" }
}

nonisolated enum VoicePreviewError: Error, Equatable, LocalizedError, Sendable {
  case missingAPIKey
  case failed

  var errorDescription: String? {
    "Couldn’t play preview"
  }
}

/// Builds the TTS synthesis request for each voice provider:
/// - OpenAI: `POST https://api.openai.com/v1/audio/speech` (`gpt-4o-mini-tts`, MP3)
/// - xAI: `POST https://api.x.ai/v1/tts` (`voice_id`, `language: "en"`, MP3)
nonisolated enum VoicePreviewRequest {
  static let openAISpeechURL = URL(string: "https://api.openai.com/v1/audio/speech")!
  static let xaiTTSURL = URL(string: "https://api.x.ai/v1/tts")!
  static let openAITTSModel = "gpt-4o-mini-tts"

  struct OpenAIPayload: Codable, Equatable, Sendable {
    var model = VoicePreviewRequest.openAITTSModel
    var voice: String
    var input: String
    var response_format = "mp3"
  }

  struct XAIPayload: Codable, Equatable, Sendable {
    var text: String
    var voice_id: String
    var language = "en"
  }

  static func make(voice: CallVoice, provider: VoiceProvider, apiKey: String) throws -> URLRequest {
    let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty else { throw VoicePreviewError.missingAPIKey }
    let url: URL
    let body: Data
    switch provider {
    case .openAI:
      url = openAISpeechURL
      body = try JSONEncoder().encode(OpenAIPayload(voice: voice.rawValue, input: voice.previewPrompt))
    case .xAI:
      url = xaiTTSURL
      body = try JSONEncoder().encode(XAIPayload(text: voice.previewPrompt, voice_id: voice.rawValue))
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.timeoutInterval = 15
    request.httpBody = body
    return request
  }
}

/// On-disk cache for synthesized voice preview clips, keyed by provider and voice.
nonisolated struct VoicePreviewCache: Sendable {
  let directory: URL

  static let defaultDirectory = URL.cachesDirectory
    .appending(component: "OpenCode", directoryHint: .isDirectory)
    .appending(component: "voice-previews", directoryHint: .isDirectory)

  init(directory: URL = Self.defaultDirectory) {
    self.directory = directory
  }

  func fileURL(for voice: CallVoice, provider: VoiceProvider) -> URL {
    directory.appending(component: "\(provider.rawValue)-\(voice.rawValue).mp3")
  }

  func load(voice: CallVoice, provider: VoiceProvider) -> Data? {
    let url = fileURL(for: voice, provider: provider)
    guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
    return data
  }

  func save(_ data: Data, voice: CallVoice, provider: VoiceProvider) {
    guard !data.isEmpty else { return }
    let url = fileURL(for: voice, provider: provider)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
}

/// Plays a short fixed voice preview sample, caching the synthesized audio clip
/// per provider and voice on disk and ensuring at most one preview plays at a time.
nonisolated struct VoicePreviewClient: Sendable {
  var play: @Sendable (_ voice: CallVoice, _ provider: VoiceProvider, _ apiKey: String) async throws -> Void
  var stop: @Sendable () async -> Void
}

nonisolated extension VoicePreviewClient: DependencyKey {
  static let liveValue: Self = makeLive()

  static let testValue = Self(
    play: { _, _, _ in },
    stop: {}
  )

  static func makeLive(
    cache: VoicePreviewCache = VoicePreviewCache(),
    send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
      try await URLSession.shared.data(for: $0)
    },
    playAudio: (@Sendable (Data) async throws -> Void)? = nil
  ) -> Self {
    let defaultPlayAudio: @Sendable (Data) async throws -> Void = { data in
      try await VoicePreviewAudioPlayer.shared.play(data: data)
    }
    let defaultStopAudio: @Sendable () async -> Void = {
      await VoicePreviewAudioPlayer.shared.stop()
    }
    let noOpStopAudio: @Sendable () async -> Void = {}
    let coordinator = VoicePreviewCoordinator(
      cache: cache,
      send: send,
      playAudio: playAudio ?? defaultPlayAudio,
      stopAudio: playAudio == nil ? defaultStopAudio : noOpStopAudio
    )
    return Self(
      play: { voice, provider, apiKey in
        try await coordinator.play(voice: voice, provider: provider, apiKey: apiKey)
      },
      stop: {
        await coordinator.stop()
      }
    )
  }

  /// Fetches the TTS clip using `NetworkRetry.run(idempotency: .unsafe)`.
  static func synthesize(
    voice: CallVoice,
    provider: VoiceProvider,
    apiKey: String,
    send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
  ) async throws -> Data {
    let request = try VoicePreviewRequest.make(voice: voice, provider: provider, apiKey: apiKey)
    let label = provider == .xAI ? "POST https://api.x.ai/v1/tts" : "POST https://api.openai.com/v1/audio/speech"
    do {
      return try await NetworkRetry.run(idempotency: .unsafe, label: label) { _ throws(OpenCodeClientError) in
        let data: Data
        let response: URLResponse
        do {
          (data, response) = try await send(request)
        } catch is CancellationError {
          throw OpenCodeClientError(message: VoicePreviewError.failed.localizedDescription)
        } catch {
          if let urlError = error as? URLError, urlError.code == .cancelled {
            throw OpenCodeClientError(message: VoicePreviewError.failed.localizedDescription)
          }
          throw OpenCodeClientError(
            message: VoicePreviewError.failed.localizedDescription,
            transport: TransportFailure(error)
          )
        }
        guard let http = response as? HTTPURLResponse else {
          throw OpenCodeClientError(message: VoicePreviewError.failed.localizedDescription)
        }
        guard (200..<300).contains(http.statusCode), !data.isEmpty else {
          let retryAfter = OpenCodeClientError.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
          throw OpenCodeClientError(
            message: VoicePreviewError.failed.localizedDescription,
            statusCode: http.statusCode,
            retryAfter: retryAfter
          )
        }
        return data
      }
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw VoicePreviewError.failed
    }
  }
}

nonisolated extension DependencyValues {
  var voicePreview: VoicePreviewClient {
    get { self[VoicePreviewClient.self] }
    set { self[VoicePreviewClient.self] = newValue }
  }
}

actor VoicePreviewCoordinator {
  private let cache: VoicePreviewCache
  private let send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
  private let playAudio: @Sendable (Data) async throws -> Void
  private let stopAudio: @Sendable () async -> Void
  private var activeID: UUID?

  init(
    cache: VoicePreviewCache,
    send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
    playAudio: @escaping @Sendable (Data) async throws -> Void,
    stopAudio: @escaping @Sendable () async -> Void
  ) {
    self.cache = cache
    self.send = send
    self.playAudio = playAudio
    self.stopAudio = stopAudio
  }

  func play(voice: CallVoice, provider: VoiceProvider, apiKey: String) async throws {
    let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty else { throw VoicePreviewError.missingAPIKey }
    let id = UUID()
    activeID = id
    await stopAudio()

    return try await withTaskCancellationHandler {
      let clip: Data
      if let cached = cache.load(voice: voice, provider: provider) {
        clip = cached
      } else {
        let fetched = try await fetchClip(voice: voice, provider: provider, apiKey: trimmedKey)
        try Task.checkCancellation()
        guard activeID == id else { throw CancellationError() }
        cache.save(fetched, voice: voice, provider: provider)
        clip = fetched
      }
      try Task.checkCancellation()
      guard activeID == id else { throw CancellationError() }
      do {
        try await playAudio(clip)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        if Task.isCancelled || activeID != id { throw CancellationError() }
        throw VoicePreviewError.failed
      }
      guard activeID == id else { throw CancellationError() }
      activeID = nil
    } onCancel: {
      Task { await self.cancel(id: id) }
    }
  }

  func stop() async {
    activeID = nil
    await stopAudio()
  }

  private func cancel(id: UUID) async {
    guard activeID == id else { return }
    activeID = nil
    await stopAudio()
  }

  private func fetchClip(voice: CallVoice, provider: VoiceProvider, apiKey: String) async throws -> Data {
#if DEBUG
    if VoiceLabDemo.isEnabled, apiKey == VoiceLabDemo.previewDemoKey {
      try await Task.sleep(for: .milliseconds(120))
      return VoicePreviewAudioPlayer.makeDemoWAV(duration: 1.4, frequency: voice == .marin ? 220 : 260)
    }
#endif
    return try await VoicePreviewClient.synthesize(
      voice: voice,
      provider: provider,
      apiKey: apiKey,
      send: send
    )
  }
}

@MainActor
private final class VoicePreviewAudioPlayer: NSObject, AVAudioPlayerDelegate {
  fileprivate static let shared = VoicePreviewAudioPlayer()

  private var player: AVAudioPlayer?
  private var continuation: CheckedContinuation<Void, any Error>?

  func play(data: Data) async throws {
    stop()
#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] == "1" {
      try await Task.sleep(for: .milliseconds(1400))
      return
    }
#endif
    let audioPlayer: AVAudioPlayer
    do {
      audioPlayer = try AVAudioPlayer(data: data)
    } catch {
      throw VoicePreviewError.failed
    }
    audioPlayer.delegate = self
    audioPlayer.prepareToPlay()
    guard audioPlayer.play() else {
#if DEBUG
      if VoiceLabDemo.isEnabled {
        try await Task.sleep(for: .milliseconds(1400))
        return
      }
#endif
      throw VoicePreviewError.failed
    }
    player = audioPlayer
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        self.continuation = continuation
      }
    } onCancel: {
      Task { @MainActor in
        self.stop()
      }
    }
  }

  func stop() {
    player?.stop()
    player?.delegate = nil
    player = nil
    if let continuation {
      self.continuation = nil
      continuation.resume(throwing: CancellationError())
    }
  }

  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor in
      guard self.player === player else { return }
      self.player = nil
      if let continuation = self.continuation {
        self.continuation = nil
        if flag {
          continuation.resume()
        } else {
          continuation.resume(throwing: VoicePreviewError.failed)
        }
      }
    }
  }

  nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error _: (any Error)?) {
    audioPlayerDidFinishPlaying(player, successfully: false)
  }

#if DEBUG
  /// Generates a short syllable-shaped PCM16 WAV clip for simulator lab demos.
  nonisolated static func makeDemoWAV(duration: Double, frequency: Double) -> Data {
    let sampleRate = PCM.sampleRate
    let frameCount = max(1, Int(duration * sampleRate))
    var samples = [Float](repeating: 0, count: frameCount)
    for i in 0..<frameCount {
      let t = Double(i) / sampleRate
      let envelope = sin(.pi * min(1, t / 0.08)) * sin(.pi * min(1, (duration - t) / 0.12))
      let syllable = 0.35 + 0.65 * abs(sin(t * .pi * 4.2))
      samples[i] = Float(sin(2 * .pi * frequency * t) * envelope * syllable * 0.25)
    }
    return VoiceCallSoundBank.wavData(from: samples)
  }
#endif
}

#if DEBUG
nonisolated extension VoiceLabDemo {
  static let previewDemoKey = "lab-voice-preview-key"
}
#endif
