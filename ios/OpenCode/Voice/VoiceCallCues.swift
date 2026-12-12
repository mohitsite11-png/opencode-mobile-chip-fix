import AVFoundation
import Dependencies
import Foundation
import Sharing
import Synchronization

/// The call's sounds, ported from Wisp (`wisp-audio` cues, wisp b55d486):
/// each pack's cues are bundled as 24 kHz mono IMA4 CAFs in `Voice/Sounds`
/// (`call_<pack>_<cue>.caf`), rendered from Wisp's own synthesis (or, for
/// Crystal Glass and Warm Analog, its recorded stems) with their levels baked
/// in, so they play at the gain Wisp plays them.
nonisolated enum VoiceCallCue: String, CaseIterable, Sendable, Codable {
  /// A breathy rise as the call starts, over the connecting loop.
  case callStart = "call_start"
  /// The quiet bed while the call connects: exactly 1.5 s, zero at both ends, looped seamlessly.
  case connectingLoop = "connecting_loop"
  /// The call connected (the loop has let go).
  case connect
  /// The call ended.
  case hangUp = "hang_up"
  /// The agent looked at something: a session, the web.
  case toolLook = "tool_look"
  /// The agent opened something.
  case toolOpen = "tool_open"
  /// The agent messaged or steered another session.
  case toolSteer = "tool_steer"
  /// A shell, read or edit: whisper quiet.
  case toolStep = "tool_step"

  /// The cue for a tool the agent called, as Wisp picks it (`play_tool_cue`):
  /// by its name, or for a script by what its code calls. Others play nothing.
  static func tool(named name: String, code: String? = nil) -> VoiceCallCue? {
    let short = name.split(whereSeparator: { $0 == "." || $0 == "/" }).last.map(String.init) ?? name
    let code = code ?? ""
    func calls(_ names: [String]) -> Bool { names.contains { code.contains($0) } }
    if lookTools.contains(short) || calls(["wisp.look"]) { return .toolLook }
    if openTools.contains(short) || calls(["wisp.mac", "wisp.computer", "tools.browser"]) { return .toolOpen }
    if steerTools.contains(short) || calls(["wisp.sessions", "wisp.seer", "tools.seer", "tools.opencode", "tools.rooms"]) {
      return .toolSteer
    }
    if stepTools.contains(short) || ["shell", "read", "edit"].contains(where: { code.contains(".\($0)(") || code.contains("[\"\($0)\"](") }) {
      return .toolStep
    }
    return nil
  }

  /// `capture_app_screenshot` plays the shutter as it captures (`VoiceShutterSound`), not Look.
  private static let lookTools: Set = ["read_session", "search_sessions", "websearch", "webfetch"]
  private static let openTools: Set = ["open_session", "ios_voice_open_session", "create_session", "new_session_draft"]
  private static let steerTools: Set = [
    "send_message", "steer_queued", "interrupt_session", "wait_for_session", "pin_session", "unpin_session",
    "ios_voice_pin_session", "ios_voice_watch_session", "subagent", "task",
  ]
  private static let stepTools: Set = ["shell", "bash", "read", "edit", "write", "grep", "glob", "apply_patch"]
}

/// Wisp's sound packs (Settings › Voice › Call Sounds). Breath Ping is
/// Wisp's default.
nonisolated enum VoiceCallSoundPack: String, CaseIterable, Identifiable, Sendable, Codable {
  case breathPing = "breath_ping"
  case crystalGlass = "crystal_glass"
  case warmAnalog = "warm_analog"
  case auroraPulse = "aurora_pulse"
  case velvetBell = "velvet_bell"
  case silent

  static let `default`: Self = .breathPing

  var id: String { rawValue }

  var title: String {
    switch self {
    case .breathPing: "Breath Ping"
    case .crystalGlass: "Crystal Glass"
    case .warmAnalog: "Warm Analog"
    case .auroraPulse: "Aurora Pulse"
    case .velvetBell: "Velvet Bell"
    case .silent: "Silent"
    }
  }

  /// The pack's root note (Wisp's `PackSpec.root_hz`): connect strikes it,
  /// and the hang-up settles an octave under it. Haptics take their sharpness from it.
  var rootHz: Float {
    switch self {
    case .breathPing, .silent: 392
    case .crystalGlass: 440
    case .warmAnalog: 349.23
    case .auroraPulse, .velvetBell: 329.63
    }
  }
}

extension SharedKey where Self == AppStorageKey<VoiceCallSoundPack>.Default {
  /// Settings › Voice › Call Sounds.
  nonisolated static var callSoundPack: Self {
    Self[.appStorage("call-sound-pack"), default: .default]
  }
}

/// Tuned on the phone (Settings → Diagnostics → Developer Mode → Tuning).
nonisolated enum CallSoundTunables {
  /// Added to every cue's level, which matches Wisp's at 0 dB.
  static let level = Tunable<Double>("callSound.level", "Call sounds level (dB)", default: 0, in: -20...6, step: 0.5)
}

/// The bundled cues, decoded once each to 24 kHz mono Float32.
nonisolated enum VoiceCallSoundBank {
  /// The pack chosen in Settings.
  static var pack: VoiceCallSoundPack {
    @Shared(.callSoundPack) var pack
    return pack
  }

  private static let cache = Mutex<[String: [Float]]>([:])

  static func resourceName(_ cue: VoiceCallCue, pack: VoiceCallSoundPack) -> String {
    "call_\(pack.rawValue)_\(cue.rawValue)"
  }

  /// The cue's samples at Wisp's level plus `CallSoundTunables.level`; none for Silent.
  static func samples(_ cue: VoiceCallCue, pack: VoiceCallSoundPack = pack) -> [Float] {
    let raw = rawSamples(cue, pack: pack)
    let db = CallSoundTunables.level.value
    guard db != 0 else { return raw }
    let gain = Float(pow(10, db / 20))
    return raw.map { max(-1, min(1, $0 * gain)) }
  }

  /// The bundled samples exactly as Wisp renders them.
  static func rawSamples(_ cue: VoiceCallCue, pack: VoiceCallSoundPack) -> [Float] {
    guard pack != .silent else { return [] }
    let name = resourceName(cue, pack: pack)
    if let hit = cache.withLock({ $0[name] }) { return hit }
    let decoded = decode(name) ?? []
    if decoded.isEmpty { AppLog.voice.error("Couldn’t load call cue \(name)") }
    cache.withLock { $0[name] = decoded }
    return decoded
  }

  /// The scanner's cues: connect and hang-up sound; its turnarounds don't
  /// (the connecting loop plays under them).
  static func samples(for cue: DotScopeSimulation.Cue) -> [Float] {
    switch cue {
    case .connected: samples(.connect)
    case .ended: samples(.hangUp)
    case .sweepRight, .sweepLeft: []
    }
  }

  private static func decode(_ name: String) -> [Float]? {
    guard let url = Bundle.main.url(forResource: name, withExtension: "caf"),
          let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
          file.processingFormat.sampleRate == PCM.sampleRate, file.processingFormat.channelCount == 1,
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buffer)) != nil,
          let channel = buffer.floatChannelData?[0]
    else { return nil }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }

  /// How long the hang-up tail plays before it's stopped: the whole cue plus
  /// a margin for output latency.
  static func endTailWait(for samples: [Float]) -> Double {
    Double(samples.count) / PCM.sampleRate + 0.08
  }

  static func wavData(from raw: [Float]) -> Data {
    let dataSize = raw.count * 2
    let rate = UInt32(PCM.sampleRate)
    var data = Data(capacity: 44 + dataSize)
    func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
    func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
    func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
    appendASCII("RIFF")
    appendU32(UInt32(36 + dataSize))
    appendASCII("WAVE")
    appendASCII("fmt ")
    appendU32(16)
    appendU16(1) // PCM
    appendU16(1) // mono
    appendU32(rate)
    appendU32(rate * 2)
    appendU16(2)
    appendU16(16)
    appendASCII("data")
    appendU32(UInt32(dataSize))
    for s in raw {
      var pcm = Int16(max(-1, min(1, s)) * Float(Int16.max)).littleEndian
      withUnsafeBytes(of: &pcm) { data.append(contentsOf: $0) }
    }
    return data
  }

  static func buffer(from raw: [Float]) -> AVAudioPCMBuffer? {
    guard !raw.isEmpty,
          let buffer = AVAudioPCMBuffer(pcmFormat: PCM.playbackFormat, frameCapacity: AVAudioFrameCount(raw.count)),
          let channel = buffer.floatChannelData?[0]
    else { return nil }
    for i in raw.indices { channel[i] = raw[i] }
    buffer.frameLength = AVAudioFrameCount(raw.count)
    return buffer
  }
}

/// Wisp's spacing for tool cues: none within 450 ms of the last, and a step
/// (shell, read, edit) none within 1.2 s, so a burst of tools is one sound.
nonisolated struct VoiceToolCueThrottle: Equatable, Sendable {
  static let gap: Double = 0.45
  static let stepGap: Double = 1.2
  private(set) var last: Double?

  mutating func admit(_ cue: VoiceCallCue, at now: Double) -> Bool {
    if let last {
      let since = now - last
      if since < Self.gap || (cue == .toolStep && since < Self.stepGap) { return false }
    }
    last = now
    return true
  }
}

/// Plays a tool cue on the live call when the agent calls a tool.
nonisolated struct VoiceCallCueClient: Sendable {
  var toolCalled: @Sendable (_ name: String, _ code: String?) -> Void = { _, _ in }
  /// The app captured its own screen: whether a call owns the audio, in which
  /// case the shutter played (or stayed quiet) on the call's own engine.
  var shutter: @Sendable () -> Bool = { false }
}

nonisolated extension VoiceCallCueClient: DependencyKey {
  static let liveValue = Self(
    toolCalled: { VoiceCallSounds.shared.toolCalled(name: $0, code: $1) },
    shutter: { VoiceCallSounds.shared.shutter() }
  )
  static let testValue = Self()
}

/// The call's screenshot shutter: two soft clicks, the blades opening and
/// closing, at a tool cue's level. Synthesized rather than bundled (Wisp has
/// no shutter); it plays on the call's engine so echo cancellation keeps it
/// out of the microphone.
nonisolated enum VoiceShutterSound {
  static let peak: Float = 0.05
  static let length = 0.14
  /// Each click's start (s) and relative strength.
  static let clicks: [(at: Double, gain: Float)] = [(0.004, 1), (0.068, 0.7)]

  static let raw: [Float] = render()

  /// The shutter at `CallSoundTunables.level`; none for Silent.
  static func samples(pack: VoiceCallSoundPack = VoiceCallSoundBank.pack) -> [Float] {
    guard pack != .silent else { return [] }
    let db = CallSoundTunables.level.value
    guard db != 0 else { return raw }
    let gain = Float(pow(10, db / 20))
    return raw.map { max(-1, min(1, $0 * gain)) }
  }

  private static func render() -> [Float] {
    let rate = PCM.sampleRate
    var out = [Float](repeating: 0, count: Int(length * rate))
    var seed: UInt32 = 0x5EED_1108
    func noise() -> Float {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      return Float(seed >> 8) / Float(1 << 23) - 1
    }
    for click in clicks {
      let start = Int(click.at * rate)
      var previousIn: Float = 0, previousOut: Float = 0
      for n in 0..<min(Int(0.03 * rate), out.count - start) {
        let t = Double(n) / rate
        // A 0.4 ms rise so it doesn't pop, then a 4 ms decay.
        let envelope = Float((1 - exp(-t / 0.0004)) * exp(-t / 0.004))
        let x = noise()
        // One-pole high-pass: the click's air, without a thump.
        let high = x - previousIn + 0.92 * previousOut
        previousIn = x
        previousOut = high
        let body = Float(sin(2 * .pi * 1_900 * t) * exp(-t / 0.006))
        out[start + n] += click.gain * envelope * (0.7 * high + 0.5 * body)
      }
    }
    let loudest = out.map(abs).max() ?? 1
    return out.map { $0 / loudest * peak }
  }
}

nonisolated extension DependencyValues {
  var voiceCallCues: VoiceCallCueClient {
    get { self[VoiceCallCueClient.self] }
    set { self[VoiceCallCueClient.self] = newValue }
  }
}
