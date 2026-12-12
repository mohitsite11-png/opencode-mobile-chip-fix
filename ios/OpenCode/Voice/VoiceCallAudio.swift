import AVFoundation
import Dependencies
import Foundation

/// Audio in Calls (experimental): music or a clip an agent plays on the call
/// (`ios_voice_play_audio`). It plays on the call's own engine, so it takes
/// the call's route and voice processing hears it as echo to cancel, and it
/// ducks while either side speaks.
nonisolated enum CallAudioTunables {
  static let volume = Tunable<Double>("call.audio.volume", "Music Volume", default: 0.8, in: 0.1...1, step: 0.05)
  static let duckLevel = Tunable<Double>("call.audio.duckLevel", "Music While Speaking", default: 0.2, in: 0...1, step: 0.05)
  static let attack = Tunable<Double>("call.audio.attack", "Duck Over (s)", default: 0.15, in: 0.03...1, step: 0.01)
  static let release = Tunable<Double>("call.audio.release", "Come Back Over (s)", default: 0.8, in: 0.1...3, step: 0.05)
  static let hold = Tunable<Double>("call.audio.hold", "Hold After Speech (s)", default: 0.6, in: 0...3, step: 0.05)
  static let agentLevel = Tunable<Double>("call.audio.agentLevel", "Voice Speaking Level", default: 0.2, in: 0.02...0.9, step: 0.02)
}

nonisolated struct CallAudioTrack: Equatable, Sendable {
  var id: UUID
  var title: String
  /// Seconds, when the file says.
  var duration: Double?
}

nonisolated enum CallAudioEvent: Equatable, Sendable {
  /// Someone started or stopped speaking over it.
  case ducked(Bool)
  /// The track played to its end.
  case finished(UUID)
}

nonisolated enum CallAudioFailure: Error, Equatable, Sendable {
  case noCall
  case download(String)
  case tooLarge
  case unsupported
  case engine

  var message: String {
    switch self {
    case .noCall: "Audio plays only during a live voice call in the OpenCode iOS app."
    case let .download(reason): "The phone couldn’t download the audio (\(reason))."
    case .tooLarge: "The audio is larger than \(CallAudioPlayer.maxBytes / 1_000_000) MB."
    case .unsupported: "The phone couldn’t read that audio. Use an MP3, M4A/AAC, WAV, AIFF or CAF file."
    case .engine: "The call’s audio couldn’t start playing it."
    }
  }
}

/// How loud the music is while people talk: down to `duckLevel` within
/// `attack` of anyone speaking, back up over `release` once both sides have
/// been quiet for `hold`. Exponential approach, reaching 95% in the ramp time.
nonisolated struct CallAudioDucker: Equatable, Sendable {
  struct Settings: Equatable, Sendable {
    var duckLevel: Double
    var attack: Double
    var release: Double
    var hold: Double
    var userLevel: Float
    var agentLevel: Float

    static var current: Self {
      Self(
        duckLevel: CallAudioTunables.duckLevel.value,
        attack: CallAudioTunables.attack.value,
        release: CallAudioTunables.release.value,
        hold: CallAudioTunables.hold.value,
        userLevel: Float(VoiceTurnTunables.micVoiceLevel.value),
        agentLevel: Float(CallAudioTunables.agentLevel.value)
      )
    }
  }

  var gain: Double = 1
  var isDucked = false
  private var lastSpeech: Double?

  /// Advances to `time` (seconds), `dt` after the last step.
  mutating func step(at time: Double, dt: Double, user: Float, assistant: Float, settings: Settings) -> Double {
    if user >= settings.userLevel || assistant >= settings.agentLevel { lastSpeech = time }
    isDucked = lastSpeech.map { time - $0 <= settings.hold } ?? false
    let target = isDucked ? settings.duckLevel : 1
    // ln(20) time constants: 95% of the way in the ramp's time.
    let ramp = target < gain ? settings.attack : settings.release
    let k = 1 - exp(-dt * 3 / max(ramp, 0.001))
    gain += (target - gain) * k
    if abs(target - gain) < 0.001 { gain = target }
    return gain
  }
}

/// The call's music player. `VoiceAudioEngine` attaches its nodes before
/// voice processing starts and detaches them when the call stops; the
/// reducer reaches it only through `CallAudioClient`.
nonisolated final class CallAudioPlayer: @unchecked Sendable {
  fileprivate static let shared = CallAudioPlayer()
  static let maxBytes = 200_000_000
  private static let tick: Duration = .milliseconds(25)

  private struct Graph {
    let engine: AVAudioEngine
    let node: AVAudioPlayerNode
    let mixer: AVAudioMixerNode
  }

  /// Recursive: stopping a player node can call its completion on this thread.
  private let lock = NSRecursiveLock()
  private var graph: Graph?
  private var track: CallAudioTrack?
  private var file: URL?
  private var isPaused = false
  /// Bumped by every schedule and stop, so a replaced track's completion is ignored.
  private var generation = 0
  private var ducker = CallAudioDucker()
  private var ticker: Task<Void, Never>?
  private var leak = CallAudioLeakWindow()
  private var listeners: [UUID: AsyncStream<CallAudioEvent>.Continuation] = [:]

  /// Called by the engine while it builds the graph: the mixer joins the
  /// main mixer, so everything it plays is in voice processing's echo reference.
  static func attach(to engine: AVAudioEngine) throws {
    let node = AVAudioPlayerNode()
    let mixer = AVAudioMixerNode()
    engine.attach(node)
    engine.attach(mixer)
    try AudioEngineGuard.perform("Connecting call audio") {
      engine.connect(node, to: mixer, format: nil)
      engine.connect(mixer, to: engine.mainMixerNode, format: nil)
    }
    shared.stopPlayback(keepGraph: false)
    shared.withLock {
      $0.graph = Graph(engine: engine, node: node, mixer: mixer)
      $0.leak = CallAudioLeakWindow()
    }
  }

  /// The engine (re)started, after an interruption or a route change: a
  /// track that was playing carries on.
  static func engineStarted(for engine: AVAudioEngine) {
    shared.withLock { player in
      guard player.graph?.engine === engine, player.track != nil, !player.isPaused else { return }
      player.graph?.node.play()
    }
  }

  /// The call stopped: the music stops with it.
  static func detach(from engine: AVAudioEngine) {
    shared.stopPlayback(keepGraph: false, engine: engine)
  }

  /// The microphone while music plays, for the call log; nil without music.
  static func takeLeakWindow() -> String? {
    shared.withLock { player in
      defer { player.leak = CallAudioLeakWindow() }
      return player.leak.summary
    }
  }

  private func withLock<T>(_ body: (CallAudioPlayer) -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body(self)
  }

  func play(_ url: URL, title: String?) async -> Result<CallAudioTrack, CallAudioFailure> {
    guard withLock({ $0.graph != nil }) else { return .failure(.noCall) }
    let downloaded: URL
    do {
      downloaded = try await Self.download(url)
    } catch let failure as CallAudioFailure {
      return .failure(failure)
    } catch {
      return .failure(.download(Task.isCancelled ? "cancelled" : "network error"))
    }
    guard !Task.isCancelled else {
      Self.discard(downloaded)
      return .failure(.download("cancelled"))
    }
    guard let audio = try? AVAudioFile(forReading: downloaded), audio.length > 0 else {
      Self.discard(downloaded)
      return .failure(.unsupported)
    }
    let format = audio.processingFormat
    let track = CallAudioTrack(
      id: UUID(),
      title: Self.title(title, url: url),
      duration: format.sampleRate > 0 ? Double(audio.length) / format.sampleRate : nil
    )
    // Checked under the lock, so a request torn down mid-download never starts.
    let started: Bool? = withLock { player in
      guard !Task.isCancelled else { return nil }
      guard let graph = player.graph else { return false }
      player.generation += 1
      let generation = player.generation
      graph.node.stop()
      do {
        try AudioEngineGuard.perform("Playing call audio") {
          graph.engine.disconnectNodeOutput(graph.node)
          graph.engine.connect(graph.node, to: graph.mixer, format: format)
          graph.node.scheduleFile(audio, at: nil, completionCallbackType: .dataPlayedBack) { [weak player] _ in
            player?.finished(generation: generation)
          }
          graph.mixer.outputVolume = Float(CallAudioTunables.volume.value)
          graph.node.play()
        }
      } catch {
        return false
      }
      if let old = player.file { Self.discard(old) }
      player.file = downloaded
      player.track = track
      player.isPaused = false
      player.ducker = CallAudioDucker()
      player.startTicker()
      return true
    }
    guard let started else {
      Self.discard(downloaded)
      return .failure(.download("cancelled"))
    }
    guard started else {
      Self.discard(downloaded)
      return .failure(withLock { $0.graph == nil } ? .noCall : .engine)
    }
    AppLog.voice.info("Call audio started (\(Int(track.duration ?? 0)) s)")
    return .success(track)
  }

  func pause() {
    withLock { player in
      guard player.track != nil, !player.isPaused else { return }
      player.isPaused = true
      player.graph?.node.pause()
      player.ticker?.cancel()
      player.ticker = nil
    }
  }

  func resume() {
    withLock { player in
      guard player.track != nil, player.isPaused, let graph = player.graph else { return }
      player.isPaused = false
      graph.node.play()
      player.startTicker()
    }
  }

  func stop() { stopPlayback(keepGraph: true) }

  /// Stops `id` only if it's still what plays, never a newer track.
  func stop(track id: UUID) { stopPlayback(keepGraph: true, only: id) }

  func events() -> AsyncStream<CallAudioEvent> {
    let (stream, continuation) = AsyncStream<CallAudioEvent>.makeStream()
    let id = UUID()
    withLock { $0.listeners[id] = continuation }
    continuation.onTermination = { [weak self] _ in
      self?.withLock { $0.listeners[id] = nil }
    }
    return stream
  }

  private func stopPlayback(keepGraph: Bool, only id: UUID? = nil, engine: AVAudioEngine? = nil) {
    withLock { player in
      if let engine, player.graph?.engine !== engine { return }
      if let id, player.track?.id != id { return }
      player.generation += 1
      player.graph?.node.stop()
      if !keepGraph { player.graph = nil }
      player.ticker?.cancel()
      player.ticker = nil
      if let file = player.file { Self.discard(file) }
      player.file = nil
      player.track = nil
      player.isPaused = false
    }
  }

  private func finished(generation: Int) {
    let id: UUID? = withLock { player in
      guard player.generation == generation, let track = player.track else { return nil }
      player.ticker?.cancel()
      player.ticker = nil
      if let file = player.file { Self.discard(file) }
      player.file = nil
      player.track = nil
      return track.id
    }
    if let id { yield(.finished(id)) }
  }

  private func yield(_ event: CallAudioEvent) {
    for listener in withLock({ Array($0.listeners.values) }) { listener.yield(event) }
  }

  /// Runs while a track plays (under the lock): reads both voices' levels
  /// and moves the music's gain. Plain object, never reducer actions per tick.
  private func startTicker() {
    ticker?.cancel()
    ticker = Task { [weak self] in
      let clock = ContinuousClock()
      let start = clock.now
      var last = start
      var settings = CallAudioDucker.Settings.current
      var volume = CallAudioTunables.volume.value
      var ticks = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.tick)
        guard let self, !Task.isCancelled else { return }
        ticks += 1
        // Tunables move live, but a lock read 40 times a second isn't needed.
        if ticks % 20 == 0 {
          settings = .current
          volume = CallAudioTunables.volume.value
        }
        let now = clock.now
        let dt = Double((now - last) / .milliseconds(1)) / 1_000
        let time = Double((now - start) / .milliseconds(1)) / 1_000
        last = now
        let levels = VoiceAudioLevels.shared.snapshot()
        let change: Bool? = self.withLock { player in
          let wasDucked = player.ducker.isDucked
          let gain = player.ducker.step(at: time, dt: dt, user: levels.user, assistant: levels.assistant, settings: settings)
          player.graph?.mixer.outputVolume = Float(gain * volume)
          player.leak.add(user: levels.user, assistant: levels.assistant, ducked: player.ducker.isDucked, agentLevel: settings.agentLevel)
          return wasDucked == player.ducker.isDucked ? nil : player.ducker.isDucked
        }
        if let change { self.yield(.ducked(change)) }
      }
    }
  }

  private static func download(_ url: URL) async throws -> URL {
    var request = URLRequest(url: url)
    request.timeoutInterval = 30
    let (temporary, response) = try await URLSession.shared.download(for: request)
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      Self.discard(temporary)
      throw CallAudioFailure.download("HTTP \(http.statusCode)")
    }
    let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    guard size <= maxBytes else {
      Self.discard(temporary)
      throw CallAudioFailure.tooLarge
    }
    // AVAudioFile reads the type from the extension; keep the URL's or guess from the MIME type.
    let ext = url.pathExtension.isEmpty ? (response.mimeType.flatMap(Self.pathExtension(mime:)) ?? "mp3") : url.pathExtension
    let destination = FileManager.default.temporaryDirectory
      .appendingPathComponent("call-audio-\(UUID().uuidString)")
      .appendingPathExtension(ext)
    try FileManager.default.moveItem(at: temporary, to: destination)
    return destination
  }

  /// Deletes a downloaded file; a failure only logs (the temp folder is the OS's).
  private static func discard(_ file: URL) {
    do {
      try FileManager.default.removeItem(at: file)
    } catch {
      AppLog.voice.debug("Call audio file not removed (\((error as NSError).code))")
    }
  }

  static func pathExtension(mime: String) -> String? {
    switch mime.lowercased() {
    case "audio/mpeg", "audio/mp3": "mp3"
    case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac": "m4a"
    case "audio/wav", "audio/x-wav", "audio/wave": "wav"
    case "audio/aiff", "audio/x-aiff": "aiff"
    case "audio/x-caf": "caf"
    default: nil
    }
  }

  static func title(_ title: String?, url: URL) -> String {
    if let title, !title.isEmpty { return title }
    let name = url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? ""
    return name.isEmpty || name == "/" ? "Audio" : name
  }
}

/// The microphone's level while music plays and neither voice is speaking,
/// for the call log: a high floor there means the music leaks past echo
/// cancellation (docs/voice.md, Audio in Calls). Levels only, never audio.
nonisolated struct CallAudioLeakWindow: Equatable, Sendable {
  private var quiet: [Float] = []
  private var ticks = 0
  private var duckedTicks = 0

  mutating func add(user: Float, assistant: Float, ducked: Bool, agentLevel: Float) {
    ticks += 1
    if ducked { duckedTicks += 1 }
    if assistant < agentLevel / 2 { quiet.append(user) }
  }

  var summary: String? {
    guard ticks > 0 else { return nil }
    var line = "Music: ducked \(duckedTicks * 100 / ticks)% of window"
    if !quiet.isEmpty {
      let sorted = quiet.sorted()
      let p50 = sorted[sorted.count / 2]
      let p90 = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
      line += String(format: " · mic while agent quiet p50 %.2f p90 %.2f", p50, p90)
    }
    return line
  }
}

/// Plays audio on the live call (`CallAudioPlayer`).
nonisolated struct CallAudioClient: Sendable {
  /// Downloads and starts it, replacing what plays; returns once it's playing.
  var play: @Sendable (_ url: URL, _ title: String?) async -> Result<CallAudioTrack, CallAudioFailure>
  var pause: @Sendable () async -> Void
  var resume: @Sendable () async -> Void
  var stop: @Sendable () async -> Void
  /// Stops that track only if it's still the one playing.
  var stopTrack: @Sendable (UUID) async -> Void
  var events: @Sendable () -> AsyncStream<CallAudioEvent>
}

nonisolated extension CallAudioClient: DependencyKey {
  static var liveValue: Self {
#if DEBUG
    // The lab's scripted call has no engine graph: tracks start silently.
    if VoiceLabDemo.isEnabled { return labValue }
#endif
    return playerValue
  }

#if DEBUG
  static let labValue = Self(
    play: { url, title in
      try? await Task.sleep(for: .milliseconds(300))
      return .success(CallAudioTrack(id: UUID(), title: CallAudioPlayer.title(title, url: url), duration: 192))
    },
    pause: {},
    resume: {},
    stop: {},
    stopTrack: { _ in },
    events: { AsyncStream { _ in } }
  )
#endif

  private static let playerValue = Self(
    play: { url, title in await CallAudioPlayer.shared.play(url, title: title) },
    pause: { CallAudioPlayer.shared.pause() },
    resume: { CallAudioPlayer.shared.resume() },
    stop: { CallAudioPlayer.shared.stop() },
    stopTrack: { CallAudioPlayer.shared.stop(track: $0) },
    events: { CallAudioPlayer.shared.events() }
  )

  static let testValue = Self(
    play: { _, _ in .failure(.noCall) },
    pause: {},
    resume: {},
    stop: {},
    stopTrack: { _ in },
    events: { AsyncStream { $0.finish() } }
  )
}

nonisolated extension DependencyValues {
  var callAudio: CallAudioClient {
    get { self[CallAudioClient.self] }
    set { self[CallAudioClient.self] = newValue }
  }
}
