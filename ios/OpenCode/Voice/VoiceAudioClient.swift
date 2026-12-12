import AVFoundation
import Dependencies
import Foundation
import Sharing
import Synchronization

/// Live audio levels for the two-party waveform, kept outside TCA so 60 fps
/// meter reads never send high-frequency actions into the store.
nonisolated final class VoiceAudioLevels: Sendable {
  static let shared = VoiceAudioLevels()

  private struct State {
    var user: Float = 0
    var assistant: Float = 0
    /// How bright each voice sounds, 0 dull to 1 bright (`tone`). Held
    /// through silence so the orb doesn't drop back between words.
    var userTone: Float = 0.4
    var assistantTone: Float = 0.4
    var isMuted = false
    var echo = VoiceEchoWindow()
  }

  private let state = Mutex(State())

  var isMuted: Bool {
    get { state.withLock { $0.isMuted } }
    set {
      state.withLock {
        $0.isMuted = newValue
        if newValue { $0.user = 0 }
      }
    }
  }

  func snapshot() -> (user: Float, assistant: Float) {
    state.withLock { ($0.user, $0.assistant) }
  }

  /// Each voice's brightness (`tone`), for the Living Orb.
  func tones() -> (user: Float, assistant: Float) {
    state.withLock { ($0.userTone, $0.assistantTone) }
  }

  func updateUser(pcm16: Data) {
    let level = Self.rmsLevel(pcm16: pcm16)
    let tone = level > Self.toneGate ? Self.tone(pcm16: pcm16) : nil
    state.withLock {
      $0.user = level
      if let tone { $0.userTone = tone }
      $0.echo.add(user: level, assistant: $0.assistant)
    }
  }

  /// The microphone's level while the agent plays against while it's quiet,
  /// for the call log, and resets the window. Nil before both were heard.
  func takeEchoWindow() -> String? {
    state.withLock { s in
      defer { s.echo = VoiceEchoWindow() }
      return s.echo.summary
    }
  }

  /// Fed from a tap on the player, so the level follows what is audible now
  /// rather than audio that has only arrived from the network.
  func updateAssistant(playing buffer: AVAudioPCMBuffer) {
    guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
    let frames = Int(buffer.frameLength)
    var sumSquares: Float = 0
    for index in 0..<frames { sumSquares += channel[index] * channel[index] }
    let level = Self.level(rms: sqrt(sumSquares / Float(frames)))
    let tone = level > Self.toneGate ? Self.tone(count: frames) { channel[$0] } : nil
    state.withLock {
      $0.assistant = level
      if let tone { $0.assistantTone = tone }
    }
  }

  /// Sets both levels directly, for the lab's scripted call.
  func setLevels(user: Float, assistant: Float) {
    state.withLock {
      $0.user = $0.isMuted ? 0 : user
      $0.assistant = assistant
    }
  }

  func clearAssistant() {
    state.withLock { $0.assistant = 0 }
  }

  func reset() {
    state.withLock { $0 = State() }
  }

  static func rmsLevel(pcm16: Data) -> Float {
    let frames = pcm16.count / 2
    guard frames > 0 else { return 0 }
    var sumSquares: Float = 0
    pcm16.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      let step = max(1, frames / 256)
      var count = 0
      var index = 0
      while index < frames {
        let normalized = Float(Int16(littleEndian: samples[index])) / Float(Int16.max)
        sumSquares += normalized * normalized
        count += 1
        index += step
      }
      if count > 0 { sumSquares /= Float(count) }
    }
    return level(rms: sqrt(sumSquares))
  }

  /// Below this level a chunk is too quiet to say how bright the voice is.
  static let toneGate: Float = 0.12

  /// How bright a voice sounds, from its zero-crossing rate: about 0 for a
  /// low hum, 1 for hiss. Cheap enough for the audio thread; no FFT.
  static func tone(count: Int, sample: (Int) -> Float) -> Float {
    guard count > 1 else { return 0.4 }
    var crossings = 0
    var previous = sample(0) >= 0
    for index in 1..<count {
      let positive = sample(index) >= 0
      if positive != previous { crossings += 1 }
      previous = positive
    }
    let rate = Float(crossings) / Float(count - 1)
    return min(1, max(0, (rate - 0.02) / 0.16))
  }

  static func tone(pcm16: Data) -> Float {
    pcm16.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      return tone(count: samples.count) { Float(Int16(littleEndian: samples[$0])) }
    }
  }

  private static func level(rms: Float) -> Float {
    let db = 20 * log10(rms + 1e-6)
    return min(1, max(0, (db + 48) / 36))
  }
}

/// Whether the agent's playback leaks into the microphone's level (and so
/// into the orb's "you"): the user level sorted by whether the agent was
/// audible at the time. Levels only, never audio.
nonisolated struct VoiceEchoWindow: Equatable {
  /// Agent levels above this count as playing; below `quiet`, as quiet.
  static let playing: Float = 0.25
  static let quiet: Float = 0.05
  static let capacity = 200

  private(set) var whilePlaying: [Float] = []
  private(set) var whileQuiet: [Float] = []

  mutating func add(user: Float, assistant: Float) {
    if assistant > Self.playing, whilePlaying.count < Self.capacity { whilePlaying.append(user) }
    if assistant < Self.quiet, whileQuiet.count < Self.capacity { whileQuiet.append(user) }
  }

  var summary: String? {
    guard !whilePlaying.isEmpty else { return nil }
    func pct(_ values: [Float], _ p: Double) -> String {
      guard !values.isEmpty else { return "–" }
      let sorted = values.sorted()
      return String(format: "%.2f", sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))])
    }
    return "mic level while agent plays p50/p90 \(pct(whilePlaying, 0.5))/\(pct(whilePlaying, 0.9)) (\(whilePlaying.count))"
      + " · agent quiet p50/p90 \(pct(whileQuiet, 0.5))/\(pct(whileQuiet, 0.9)) (\(whileQuiet.count))"
  }
}

/// Full-duplex microphone and speaker for a voice call. Capture is delivered
/// as PCM16 mono 24 kHz chunks; playback accepts the same. Everything here is
/// audio-thread or actor work; reducers only see semantic events.
nonisolated struct VoiceAudioSession: Sendable {
  /// ~100 ms PCM16 24 kHz chunks ready for `input_audio_buffer.append`.
  var capture: AsyncStream<Data>
  var events: AsyncStream<VoiceAudioEvent>
  var enqueue: @Sendable (_ pcm: Data, _ itemID: String?) async -> Void
  /// Stops playback immediately and reports how much of the current response
  /// was heard, in milliseconds, for `conversation.item.truncate`.
  var flush: @Sendable () async -> Int
  var setMuted: @Sendable (Bool) async -> Void
  /// Raise to Talk: play from the earpiece while the phone is at the ear,
  /// from the speaker otherwise. Headphones and Bluetooth keep their route.
  var setAtEar: @Sendable (Bool) async -> Void = { _ in }
  /// Marks the call connected for the first time: stops the connecting ring
  /// cadence and plays the connect chord once.
  var noteConnected: @Sendable () async -> Void = {}
  var stop: @Sendable () async -> Void
  /// Ends shared activation independently of a possibly stuck engine stop.
  var cancel: @Sendable () -> Void = {}
  /// Call audio quality, for the call log.
  var quality: VoiceAudioQuality? = nil
}

nonisolated enum VoiceAudioEvent: Equatable, Sendable {
  /// Playback drained naturally.
  case playbackDrained
  case interrupted
  case resumed
  case routeChanged
  case mediaServicesReset
}

nonisolated struct VoiceAudioClient: Sendable {
  var start: @Sendable () async throws -> VoiceAudioSession
  var startAtEar: (@Sendable (_ atEar: Bool) async throws -> VoiceAudioSession)? = nil
  /// Starts the call's audio at the tap, while the call is still being set
  /// up, so the scanner's pings are heard from its first turnaround; the
  /// next `start` adopts it. Returns a token for `discardPrepared`.
  var prepare: @Sendable (_ atEar: Bool) async -> Int = { _ in 0 }
  /// Stops audio `prepare` started if no `start` adopted it (the call failed
  /// or was hung up first). A newer `prepare` keeps its own.
  var discardPrepared: @Sendable (_ token: Int) async -> Void = { _ in }

  init(
    start: @escaping @Sendable () async throws -> VoiceAudioSession,
    startAtEar: (@Sendable (_ atEar: Bool) async throws -> VoiceAudioSession)? = nil,
    prepare: @escaping @Sendable (_ atEar: Bool) async -> Int = { _ in 0 },
    discardPrepared: @escaping @Sendable (_ token: Int) async -> Void = { _ in }
  ) {
    self.start = start
    self.startAtEar = startAtEar
    self.prepare = prepare
    self.discardPrepared = discardPrepared
  }

  /// Audio started by `prepare`, adopted by the next `start`.
  init(prestart: VoiceAudioPrestart) {
    self.init(
      start: { try await prestart.start(atEar: false) },
      startAtEar: { atEar in try await prestart.start(atEar: atEar) },
      prepare: { atEar in prestart.prepare(atEar: atEar) },
      discardPrepared: { token in prestart.discard(token: token) }
    )
  }

  func start(atEar: Bool) async throws -> VoiceAudioSession {
    if let startAtEar {
      return try await startAtEar(atEar)
    }
    let session = try await start()
    if atEar {
      await session.setAtEar(true)
    }
    return session
  }
}

nonisolated extension VoiceAudioClient: DependencyKey {
  static let liveValue: Self = {
#if DEBUG
    // The lab's scripted call has no audio engine to adopt one.
    if VoiceLabDemo.isEnabled {
      return Self(
        start: { try await VoiceAudioEngine(atEar: false).start() },
        startAtEar: { atEar in try await VoiceAudioEngine(atEar: atEar).start() }
      )
    }
#endif
    return Self(prestart: VoiceAudioPrestart { atEar in
      try await VoiceAudioEngine(atEar: atEar).start()
    })
  }()

  static let testValue = Self(start: {
    VoiceAudioSession(
      capture: .finished, events: .finished,
      enqueue: { _, _ in }, flush: { 0 }, setMuted: { _ in }, stop: {}
    )
  })
}

nonisolated extension DependencyValues {
  var voiceAudio: VoiceAudioClient {
    get { self[VoiceAudioClient.self] }
    set { self[VoiceAudioClient.self] = newValue }
  }
}

/// Holds call audio started at the tap until the call's coordinator adopts
/// it. The session, mode, and engine take a few hundred milliseconds (more
/// when AirPods switch to hands-free); begun only once the call was set up,
/// after the preflight, the session's context, and the server's answer, they
/// left the scanner's first pings silent (Kit's call, 2026-10-21: audio was
/// up 1.8 s after the tap).
///
/// A start never waits for an earlier engine to stop: each engine takes its
/// own holder from `AudioSessionOwner`, so an older one's late teardown can't
/// touch the newer call's session. Replaced or discarded starts are stopped
/// in the background, and nothing here keeps them once that's begun.
nonisolated final class VoiceAudioPrestart: Sendable {
  private struct Pending {
    var token: Int
    var task: Task<VoiceAudioSession, any Error>
  }

  private struct State {
    var lastToken = 0
    var pending: Pending?
  }

  private let begin: @Sendable (_ atEar: Bool) async throws -> VoiceAudioSession
  private let state = Mutex(State())

  init(begin: @escaping @Sendable (_ atEar: Bool) async throws -> VoiceAudioSession) {
    self.begin = begin
  }

  func prepare(atEar: Bool) -> Int {
    let begin = begin
    let task = Task {
      try Task.checkCancellation()
      return try await begin(atEar)
    }
    let (token, replaced) = state.withLock {
      $0.lastToken += 1
      let replaced = $0.pending
      $0.pending = Pending(token: $0.lastToken, task: task)
      return ($0.lastToken, replaced)
    }
    if let replaced { Self.stopUnadopted(replaced.task) }
    return token
  }

  func discard(token: Int) {
    let task: Task<VoiceAudioSession, any Error>? = state.withLock {
      guard let pending = $0.pending, pending.token == token else { return nil }
      $0.pending = nil
      return pending.task
    }
    if let task { Self.stopUnadopted(task) }
  }

  /// Adopts the prepared audio, or starts it now when none was prepared.
  func start(atEar: Bool) async throws -> VoiceAudioSession {
    let prepared = state.withLock {
      let task = $0.pending?.task
      $0.pending = nil
      return task
    }
    guard let prepared else { return try await begin(atEar) }
    let session = try await withTaskCancellationHandler {
      try await prepared.value
    } onCancel: {
      prepared.cancel()
    }
    guard !Task.isCancelled else {
      Self.stopInBackground(session)
      throw CancellationError()
    }
    // Raised or lowered since the tap.
    await session.setAtEar(atEar)
    return session
  }

  /// A start that failed released its own session (`VoiceAudioEngine.start`);
  /// one that succeeded is stopped here.
  private static func stopUnadopted(_ task: Task<VoiceAudioSession, any Error>) {
    task.cancel()
    Task {
      if let session = try? await task.value { stopInBackground(session) }
    }
  }

  private static func stopInBackground(_ session: VoiceAudioSession) {
    session.cancel()
    // Keep only the stop operation, not the completed task and its entire
    // result (capture stream, quality and the other session closures).
    let stop = session.stop
    Task { await stop() }
  }
}

nonisolated enum VoiceAudioError: Error, LocalizedError {
  case microphoneDenied
  case formatUnavailable
  /// AVFAudio raised an Objective-C exception (`AudioEngineGuard`).
  case engineRejected(operation: String, reason: String)

  var errorDescription: String? {
    switch self {
    case .microphoneDenied: "Allow microphone access in Settings to talk to your session."
    case .formatUnavailable: "The audio hardware format is not supported."
    case .engineRejected: "Couldn’t start call audio. Try again in a moment."
    }
  }
}

/// AVFAudio reports some invalid engine states (a 0 Hz or 0-channel I/O
/// format mid route change) by raising an Objective-C exception, which Swift
/// can't catch and which aborted the app (#34). Each guarded call turns one
/// into `VoiceAudioError.engineRejected` and names it in the call log.
nonisolated enum AudioEngineGuard {
  static func perform<T>(_ operation: String, _ body: () throws -> T) throws -> T {
    var result: Result<T, any Error>?
    if let exception = OCCatchException({ result = Result { try body() } }) {
      let reason = exception.reason ?? "no reason given"
      @Dependency(\.voiceCallLog) var voiceCallLog
      voiceCallLog.noteCurrent(.audio, "⚠︎ \(operation) raised \(exception.name.rawValue): \(reason)")
      throw VoiceAudioError.engineRejected(operation: operation, reason: reason)
    }
    guard let result else { throw VoiceAudioError.engineRejected(operation: operation, reason: "no result") }
    return try result.get()
  }
}

/// Whether the audio hardware can carry a call. Right after another audio
/// session lets go (a file viewer's player), the I/O nodes can report 0 Hz
/// or 0 channels for a moment, and enabling voice processing on them raises.
nonisolated enum VoiceAudioHardware {
  struct Format: Equatable {
    var sampleRate: Double
    var channels: UInt32

    init(sampleRate: Double, channels: UInt32) {
      self.sampleRate = sampleRate
      self.channels = channels
    }

    init(_ format: AVAudioFormat) {
      self.init(sampleRate: format.sampleRate, channels: format.channelCount)
    }

    var isUsable: Bool { sampleRate > 0 && channels > 0 }
    var text: String { "\(Int(sampleRate)) Hz × \(channels) ch" }
  }

  /// What keeps the hardware from carrying a call, or nil when it can.
  static func problem(inputAvailable: Bool, input: Format, output: Format) -> String? {
    var problems: [String] = []
    if !inputAvailable { problems.append("no audio input available") }
    if !input.isUsable { problems.append("input \(input.text)") }
    if !output.isUsable { problems.append("output \(output.text)") }
    return problems.isEmpty ? nil : problems.joined(separator: " · ")
  }
}

nonisolated enum PCM {
  static let sampleRate: Double = 24_000
  static let chunkFrames = 2_400 // 100 ms

  static let transportFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true
  )!
  static let playbackFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
  )!

  /// Int16 little-endian bytes → Float32 buffer at the transport rate. The
  /// mixer performs the rate conversion to hardware; we never resample output.
  static func playbackBuffer(from pcm16: Data) -> AVAudioPCMBuffer? {
    let frames = pcm16.count / 2
    guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(frames)),
          let channel = buffer.floatChannelData?[0]
    else { return nil }
    pcm16.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      for index in 0..<frames {
        channel[index] = Float(Int16(littleEndian: samples[index])) / Float(Int16.max)
      }
    }
    buffer.frameLength = AVAudioFrameCount(frames)
    return buffer
  }

  /// GPT-Live streams 100 ms PCM16 frames continuously, with near-zero samples
  /// (`<= 24` out of 32,767) during silence. Tiny test buffers (`2..<64` bytes)
  /// pass through.
  static func hasSpeechEnergy(_ pcm: Data) -> Bool {
    guard pcm.count >= 2 else { return false }
    if pcm.count < 64 { return true }
    return pcm.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      let step = max(1, samples.count / 128)
      var index = 0
      while index < samples.count {
        let sample = Int(Int16(littleEndian: samples[index]))
        if abs(sample) > 24 { return true }
        index += step
      }
      return false
    }
  }

  static func data(from buffer: AVAudioPCMBuffer) -> Data {
    guard let channel = buffer.int16ChannelData?[0] else { return Data() }
    return Data(bytes: channel, count: Int(buffer.frameLength) * 2)
  }
}

/// Converts the player's cumulative sample timeline into playback for only
/// the current Realtime item. Truncation must never borrow time from an item
/// that already drained or was queued before this one.
nonisolated struct PlayedAudioTracker: Equatable, Sendable {
  private var itemID: String?
  private var scheduledFrames: Int64 = 0
  private var itemStartFrame: Int64 = 0
  private var isTracking = false

  mutating func enqueue(itemID: String?, frames: Int64, playerSampleTime: Int64) {
    guard frames > 0 else { return }
    if !isTracking || itemID != self.itemID {
      self.itemID = itemID
      itemStartFrame = max(playerSampleTime, isTracking ? itemStartFrame + scheduledFrames : playerSampleTime)
      scheduledFrames = 0
      isTracking = true
    }
    scheduledFrames += frames
  }

  func playedMilliseconds(playerSampleTime: Int64, sampleRate: Double, outputLatency: TimeInterval) -> Int {
    guard isTracking, sampleRate > 0 else { return 0 }
    let renderedFrames = max(0, playerSampleTime - itemStartFrame)
    let playedFrames = min(renderedFrames, scheduledFrames)
    let seconds = Double(playedFrames) / sampleRate - outputLatency
    let enqueuedMilliseconds = Int(Double(scheduledFrames) / sampleRate * 1_000)
    return min(enqueuedMilliseconds, max(0, Int(seconds * 1_000)))
  }

  mutating func reset() {
    self = Self()
  }
}

/// Places the assistant's audio on the player's timeline. GPT-Live streams
/// its voice in real time, 100 ms frames whose arrival jitters by up to a few
/// hundred milliseconds (`scripts/live-audio-pacing.ts`), so audio scheduled
/// as it arrives runs dry whenever a frame is late, and the gap is heard as
/// a chop. Each run of playback (the first audio, or audio after the player
/// ran dry) therefore starts `preroll` behind its arrival, and a run that
/// starves mid-speech lengthens the pre-roll for the rest of the call.
nonisolated struct PlaybackScheduler: Equatable, Sendable {
  enum Placement: Equatable, Sendable {
    /// Straight after what's queued.
    case queued
    /// A new run, at this player sample time.
    case start(atFrame: Int64)
  }

  struct Decision: Equatable, Sendable {
    var placement: Placement
    /// Audio already queued ahead of this buffer when it arrived.
    var aheadFrames: Int64
    /// The player ran dry mid-speech for this long before the buffer arrived.
    var underrunFrames: Int64?
  }

  static let initialPreroll: Int64 = 4_800 // 200 ms at 24 kHz
  static let prerollStep: Int64 = 2_400
  static let maximumPreroll: Int64 = 12_000
  /// Longer silences are a stalled or cut-off stream, not jitter.
  static let maximumGap: Int64 = 24_000

  private(set) var preroll: Int64
  /// Where the queued audio runs out, in player samples; nil when idle.
  private var endFrame: Int64?
  private var lastFrame: Int64 = 0
  private var lastItemID: String?
  private var lastHadSpeech = false

  init(preroll: Int64 = initialPreroll) {
    self.preroll = preroll
  }

  /// Places `frames` of audio arriving at player sample time `now`.
  mutating func schedule(frames: Int64, itemID: String?, hasSpeech: Bool, now: Int64) -> Decision {
    // The player's timeline restarted (stopped, or the engine reconfigured).
    if now < lastFrame { endFrame = nil }
    lastFrame = now
    defer {
      lastItemID = itemID
      lastHadSpeech = hasSpeech
    }
    if let end = endFrame, now < end {
      // Speech after a pause the stream only partly sent as silence (the
      // coordinator drops it after a hangover): queued straight after, the
      // pause would come out short and the sentence start with little
      // cushion. Below half the pre-roll, start a new run instead, so the
      // pause plays at its real length.
      let ahead = end - now
      guard hasSpeech, !lastHadSpeech, ahead < preroll / 2 else {
        endFrame = end + frames
        return Decision(placement: .queued, aheadFrames: ahead)
      }
      let start = now + preroll
      endFrame = start + frames
      return Decision(placement: .start(atFrame: start), aheadFrames: ahead)
    }
    var underrun: Int64?
    // Ran dry between two frames of the same reply's speech: not a pause, a late frame.
    if let end = endFrame, hasSpeech, lastHadSpeech, itemID == lastItemID, now - end < Self.maximumGap {
      underrun = now - end
      if preroll > 0 { preroll = min(Self.maximumPreroll, preroll + Self.prerollStep) }
    }
    let start = now + preroll
    endFrame = start + frames
    return Decision(placement: .start(atFrame: start), aheadFrames: 0, underrunFrames: underrun)
  }

  /// Playback was cut (a flush or an interruption); the pre-roll learned so far stays.
  mutating func stop() {
    endFrame = nil
    lastItemID = nil
    lastHadSpeech = false
  }
}

#if DEBUG
/// Counts silences inside speech in what the player rendered: a starved
/// player renders exact zeros. Real voices have digital silence of their own,
/// so this is for the lab's synthesized speech, which never does.
nonisolated struct RenderedGapCounter: Equatable, Sendable {
  /// Shorter runs are a waveform's own zero crossings.
  static let minimumGap = 48 // 2 ms at 24 kHz
  /// Longer silences are pauses between turns.
  static let maximumGap = 7_200 // 300 ms

  private(set) var gaps = 0
  private(set) var gapSamples = 0
  private var zeroRun = 0
  private var inSpeech = false

  mutating func add(_ samples: UnsafeBufferPointer<Float>) {
    for sample in samples {
      if sample == 0 {
        zeroRun += 1
        if zeroRun > Self.maximumGap { inSpeech = false }
        continue
      }
      if inSpeech, zeroRun >= Self.minimumGap {
        gaps += 1
        gapSamples += zeroRun
      }
      zeroRun = 0
      inSpeech = true
    }
  }
}

/// The lab's `RenderedGapCounter`, fed from the player's tap; off unless enabled.
nonisolated final class RenderedGapMeter: Sendable {
  private let state = Mutex<RenderedGapCounter?>(nil)

  var counter: RenderedGapCounter? { state.withLock { $0 } }

  func enable() { state.withLock { $0 = RenderedGapCounter() } }

  func add(_ buffer: AVAudioPCMBuffer) {
    guard let channel = buffer.floatChannelData?[0] else { return }
    state.withLock { counter in
      counter?.add(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
  }
}
#endif
