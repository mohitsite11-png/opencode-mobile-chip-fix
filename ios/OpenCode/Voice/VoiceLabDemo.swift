import AVFoundation
import Foundation
import Synchronization

/// Shared syllable-paced voice envelope and transcript script used by both
/// `OPENCODE_LAB_VOICE_DEMO` and the Composer Playground (with no microphone or
/// network access).
nonisolated enum VoiceScriptedDemo {
  static let loop = 14.0
  static let user = (1.4, 4.0), agent = (5.3, 11.2), cutIn = (7.6, 9.4)

  /// The agent's replies stream: the first in one fast burst (as transcript
  /// deltas often arrive), the second paced like speech.
  static let script: [(time: Double, event: VoiceCallEvent)] = (
    [
      (4.1, .userTranscript(itemID: "u1", text: "Can you check why the upload test is flaky?", final: true)),
      (9.5, .userTranscript(itemID: "u2", text: "Also check the retry test.", final: true)),
    ]
      + stream("a1", "Sure. The upload test races the progress callback, so the assertion can run before the last event lands.", from: 5.3, to: 5.6, done: 5.8)
      + stream("a2", "I’ll add an expectation, and run both again.", from: 9.8, to: 11.0, done: 11.2)
  ).sorted { $0.time < $1.time }

  static func stream(_ id: String, _ text: String, from start: Double, to end: Double, done: Double) -> [(time: Double, event: VoiceCallEvent)] {
    let words = text.split(separator: " ")
    var events: [(time: Double, event: VoiceCallEvent)] = []
    for (n, word) in words.enumerated() {
      let time = start + (end - start) * Double(n) / Double(words.count)
      let delta = (n == 0 ? "" : " ") + String(word)
      events.append((time, .assistantDelta(itemID: id, delta: delta)))
    }
    events.append((done, .assistantDone(itemID: id, text: text)))
    return events
  }

  /// Syllable-shaped loudness: a smooth phrase gate times a 4–5 Hz syllable train.
  static func levels(at t: Double) -> (user: Float, agent: Float) {
    func phrase(_ span: (Double, Double), rate: Double, seed: Double) -> Float {
      guard t > span.0, t < span.1 else { return 0 }
      let gate = min(1, (t - span.0) / 0.12) * min(1, (span.1 - t) / 0.2)
      let syllable = abs(sin((t - span.0) * .pi * rate + seed))
      let jitter = 0.75 + 0.25 * sin(t * 7.3 + seed * 3)
      return Float(gate * (0.25 + 0.65 * syllable * jitter))
    }
    return (max(phrase(user, rate: 4.4, seed: 0.3), phrase(cutIn, rate: 4.8, seed: 1.1)), phrase(agent, rate: 4.1, seed: 2.0))
  }

  /// Continuous syllable-shaped level for a single speaker (`user` or `agent`),
  /// used when holding a speaking state chip in the Composer Playground.
  static func continuousSpeechLevel(at t: Double, rate: Double = 4.5, seed: Double = 0.7) -> Float {
    let syllable = abs(sin(t * .pi * rate + seed))
    let jitter = 0.7 + 0.3 * sin(t * 6.8 + seed * 2.3)
    return Float(0.22 + 0.68 * syllable * jitter)
  }
}

#if DEBUG
/// `OPENCODE_LAB_VOICE_DEMO=1`: a scripted call for the simulator lab. You
/// speak, the agent replies, and you cut in mid-reply, so the call bar's
/// visual and captions can be checked without an OpenAI key or a microphone.
/// `OPENCODE_LAB_VOICE_SCRIPT=<path>` plays a recorded conversation instead
/// (see `Script`), once, for demo recordings.
nonisolated enum VoiceLabDemo {
  static var isEnabled: Bool { ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_DEMO"] != nil }
  /// `OPENCODE_LAB_REALTIME_URL=ws://…`: the real call path against the lab's
  /// stand-in Realtime server (`scripts/realtime-lab.ts`), which can expire
  /// sessions in seconds and drop sockets on demand.
  static var realtimeURL: URL? {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_REALTIME_URL"].flatMap(URL.init(string:))
  }
  /// `OPENCODE_LAB_LIVE_URL=ws://…`: the real call path against the lab's
  /// stand-in GPT-Live server (`scripts/live-lab.ts` or `scripts/realtime-lab.ts`).
  static var liveURL: URL? {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_LIVE_URL"].flatMap(URL.init(string:))
  }
  static var hasStandInServer: Bool { realtimeURL != nil || liveURL != nil }
  /// `OPENCODE_LAB_OPENAI_KEY=…`: real calls from an unsigned simulator
  /// build, which can't keep a key in the keychain.
  static var labAPIKey: String? {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_OPENAI_KEY"].flatMap { $0.isEmpty ? nil : $0 }
  }
  /// `OPENCODE_LAB_LIVE_RTC_URL=http://…`: where GPT-Live WebRTC sessions are created.
  static var liveRTCURL: URL? {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_LIVE_RTC_URL"].flatMap(URL.init(string:))
  }
  /// `OPENCODE_LAB_VOICE_PREROLL_MS=<ms>`: the assistant's playback pre-roll,
  /// to compare with scheduling audio as it arrives (`0`).
  static var playbackPreroll: Int64? {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_PREROLL_MS"].flatMap(Int64.init).map { $0 * 24 }
  }
  /// Optional lab engine override (`OPENCODE_LAB_VOICE_ENGINE=gpt-live|realtime`),
  /// or inferred when only one engine's stand-in URL is set.
  static var overrideEngine: VoiceEngine? {
    if let raw = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_ENGINE"],
       let engine = VoiceEngine(rawValue: raw) {
      return engine
    }
    if liveURL != nil, realtimeURL == nil { return .gptLive }
    if realtimeURL != nil, liveURL == nil { return .realtime }
    return nil
  }

  static let preflight = RealtimePreflightClient(verify: { _, _ in })

  /// A recorded conversation: per-clip loudness at 100 Hz and its words.
  struct Script: Decodable {
    struct Clip: Decodable {
      /// "user" or "agent".
      var who: String
      /// Seconds after the call connects.
      var start: Double
      var envelope: [Float]
      var text: String
      var duration: Double { Double(envelope.count) / 100 }
    }
    var clips: [Clip]

    static func load() -> Script? {
      guard let path = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_SCRIPT"],
            let data = FileManager.default.contents(atPath: path)
      else { return nil }
      return try? JSONDecoder().decode(Script.self, from: data)
    }

    func levels(at t: Double) -> (user: Float, agent: Float) {
      var user: Float = 0, agent: Float = 0
      for clip in clips where t >= clip.start && t < clip.start + clip.duration {
        let index = min(clip.envelope.count - 1, Int((t - clip.start) * 100))
        if clip.who == "user" { user = max(user, clip.envelope[index]) } else { agent = max(agent, clip.envelope[index]) }
      }
      return (user, agent)
    }

    /// The user's words land when they finish speaking; the agent's stream word by word.
    var events: [(time: Double, event: VoiceCallEvent)] {
      var events: [(Double, VoiceCallEvent)] = []
      for (index, clip) in clips.enumerated() {
        let id = "\(clip.who)-\(index)"
        if clip.who == "user" {
          events.append((clip.start + clip.duration, .userTranscript(itemID: id, text: clip.text, final: true)))
        } else {
          let words = clip.text.split(separator: " ")
          for (n, word) in words.enumerated() {
            let at = clip.start + clip.duration * Double(n) / Double(words.count)
            events.append((at, .assistantDelta(itemID: id, delta: (n == 0 ? "" : " ") + word)))
          }
          events.append((clip.start + clip.duration, .assistantDone(itemID: id, text: clip.text)))
          events.append((clip.start + clip.duration + 0.1, .assistantPlaybackFinished))
        }
      }
      return events.sorted { $0.0 < $1.0 }
    }
  }

  private static let nextCallIndex = Mutex(0)

  private static func nextConnectDelay() -> Double {
    let index = nextCallIndex.withLock { value -> Int in
      defer { value += 1 }
      return value
    }
    if let list = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_CONNECT_DELAYS"] {
      let values = list.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
      if !values.isEmpty {
        return values[min(index, values.count - 1)]
      }
    }
    return ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_CONNECT_DELAY"].flatMap(Double.init) ?? 0.5
  }

  /// `OPENCODE_LAB_VOICE_FAIL=<message>`: every call fails at once with
  /// it, to see the failure card.
  struct LabFailure: LocalizedError {
    var errorDescription: String?
  }

  static let call = VoiceCallClient(
    start: { _, _ in
      if let message = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_FAIL"] {
        return AsyncThrowingStream { $0.finish(throwing: LabFailure(errorDescription: message)) }
      }
      return AsyncThrowingStream { continuation in
        let recorded = Script.load()
        let callID = UUID()
        let labOutput = LabCuePlayer()
        // Stands in for the voice-processing engine's startup on device.
        let engineDelay = ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_ENGINE_DELAY"].flatMap(Double.init) ?? 0
        if engineDelay <= 0 { labOutput.start(id: callID) }
        let connectDelay = nextConnectDelay()
        let task = Task {
          if engineDelay > 0 {
            try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: engineDelay)))
            guard !Task.isCancelled else { return }
            labOutput.start(id: callID)
          }
          try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: connectDelay)))
          guard !Task.isCancelled else { return }
          VoiceCallSounds.shared.noteConnected(id: callID)
          continuation.yield(.connected)
          let start = ContinuousClock.now
          var script = recorded?.events ?? VoiceScriptedDemo.script
          // `OPENCODE_LAB_VOICE_POOR_AT=<s>` (and `…_POOR_UNTIL=<s>`): the
          // connection backs up then, to see the call bar's warning.
          let env = ProcessInfo.processInfo.environment
          if let poorAt = env["OPENCODE_LAB_VOICE_POOR_AT"].flatMap(Double.init) {
            script.append((poorAt, .connectionPoor(true)))
            if let until = env["OPENCODE_LAB_VOICE_POOR_UNTIL"].flatMap(Double.init) {
              script.append((until, .connectionPoor(false)))
            }
            script.sort { $0.time < $1.time }
          }
          // `OPENCODE_LAB_VOICE_RECONNECT_AT=<s>` (and `…_RECONNECT_UNTIL=<s>`):
          // the connection drops then and the call moves to a new one, to
          // see the orb's reconnecting ring.
          if let dropAt = env["OPENCODE_LAB_VOICE_RECONNECT_AT"].flatMap(Double.init) {
            script.append((dropAt, .reconnecting))
            if let until = env["OPENCODE_LAB_VOICE_RECONNECT_UNTIL"].flatMap(Double.init) {
              script.append((until, .reconnected))
            }
            script.sort { $0.time < $1.time }
          }
          // `OPENCODE_LAB_VOICE_DROP_AT=<s>`: the call is lost for good then
          // (every reconnect failed), to see the composer's “Call failed”.
          let dropAt = env["OPENCODE_LAB_VOICE_DROP_AT"].flatMap(Double.init)
          // `OPENCODE_LAB_VOICE_LINK=<pattern>`: one character per second
          // from connecting, `.` healthy and `x` degraded (a 1 s round trip),
          // fed through the WebRTC link watch, so the bar shows what it decides.
          if let pattern = env["OPENCODE_LAB_VOICE_LINK"] {
            var watch = LiveRTCLinkWatch()
            _ = watch.add(LiveRTCLinkSample(roundTrip: 0.05))
            for (second, mark) in pattern.enumerated() {
              let sample = LiveRTCLinkSample(
                roundTrip: mark == "x" ? 1.0 : 0.05, packetsReceived: Double(second + 1) * 50,
                samplesReceived: Double(second + 1) * 48_000
              )
              if let poor = watch.add(sample) { script.append((Double(second), .connectionPoor(poor))) }
            }
            script.sort { $0.time < $1.time }
          }
          while !Task.isCancelled {
            let elapsed = (ContinuousClock.now - start).seconds * AnimationTimeScale.shared.scale
            let levels: (user: Float, agent: Float)
            if env["OPENCODE_LAB_VOICE_CONTINUOUS"] == "1" {
              levels = (
                VoiceScriptedDemo.continuousSpeechLevel(at: elapsed),
                VoiceScriptedDemo.continuousSpeechLevel(at: elapsed, rate: 3.2, seed: 1.9)
              )
            } else {
              levels = recorded?.levels(at: elapsed) ?? VoiceScriptedDemo.levels(at: elapsed.truncatingRemainder(dividingBy: VoiceScriptedDemo.loop))
            }
            VoiceAudioLevels.shared.setLevels(user: levels.user, assistant: levels.agent)
            while let next = script.first, next.time <= elapsed {
              continuation.yield(next.event)
              script.removeFirst()
            }
            if let dropAt, elapsed >= dropAt {
              VoiceAudioLevels.shared.reset()
              continuation.finish(throwing: RealtimeClientError.dropped)
              return
            }
            try? await Task.sleep(for: .milliseconds(10))
          }
        }
        continuation.onTermination = { _ in
          task.cancel()
          VoiceAudioLevels.shared.reset()
          labOutput.finish(id: callID)
        }
      }
    },
    completeFunction: { _, _ in },
    setMuted: { _ in },
    updateInstructions: { _, _ in },
    end: {}
  )

  /// Output-only cue player used strictly when `VoiceLabDemo.isEnabled` (which
  /// runs without `VoiceAudioEngine` so no microphone permission prompt appears).
  nonisolated private final class LabCuePlayer: @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let mixer = AVAudioMixerNode()
    private var started = false
    private var hasTap = false

    /// Like the call's engine, output is running before the call clock
    /// starts, so no cue waits on its startup.
    func start(id: UUID) {
      guard VoiceLabDemo.isEnabled else { return }
      lock.lock()
      startEngine()
      lock.unlock()
      VoiceCallSounds.shared.startCallClock(id: id) { [weak self] raw in
        self?.play(raw)
      }
    }

    func play(_ raw: [Float]) {
      guard VoiceLabDemo.isEnabled, let buffer = VoiceCallSoundBank.buffer(from: raw) else { return }
      lock.lock()
      defer { lock.unlock() }
      startEngine()
      if !engine.isRunning { try? engine.start() }
      if !player.isPlaying { player.play() }
      player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }

    /// Called with `lock` held.
    private func startEngine() {
      if !started {
        engine.attach(player)
        engine.attach(mixer)
        engine.connect(player, to: mixer, format: PCM.playbackFormat)
        engine.connect(mixer, to: engine.mainMixerNode, format: PCM.playbackFormat)
        if VoiceCallSounds.shared.isTelemetryEnabled {
          hasTap = true
          mixer.installTap(onBus: 0, bufferSize: 1024, format: PCM.playbackFormat) { buf, _ in
            VoiceCallSounds.shared.recordMixerBuffer(buf)
          }
        }
        if ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] != nil {
          engine.mainMixerNode.outputVolume = 0
        }
        engine.prepare()
        try? engine.start()
        player.play()
        started = true
      }
    }

    func finish(id: UUID) {
      let endSamples = VoiceCallSounds.shared.endCallClock(id: id, playEndCue: true)
      if let endSamples { play(endSamples) }
      Task {
        try? await Task.sleep(for: .milliseconds(260))
        self.stopNow()
      }
    }

    private func stopNow() {
      lock.lock()
      defer { lock.unlock() }
      guard started else { return }
      started = false
      if hasTap {
        mixer.removeTap(onBus: 0)
        hasTap = false
      }
      player.stop()
      engine.stop()
      VoiceCallSounds.shared.flushDebugLogAsync()
    }
  }
}

/// `OPENCODE_LAB_RTC_RELAY=127.0.0.1:<port>`: WebRTC media goes through the
/// lab's UDP relay (`scripts/rtc-relay.py`), which can lose, delay, and
/// cut packets, so a simulator call can be put on a bad network. The relay
/// learns the real address on `<port + 1>`. `OPENCODE_LAB_RTC_ONLY=tcp`
/// drops the service's UDP candidates instead, as a network blocking UDP would.
nonisolated enum LiveRTCLabRelay {
  static func route(_ sdp: String) async -> String {
    let env = ProcessInfo.processInfo.environment
    var lines = sdp.components(separatedBy: "\r\n")
    if env["OPENCODE_LAB_RTC_ONLY"] == "tcp" {
      lines.removeAll { $0.hasPrefix("a=candidate:") && $0.contains(" udp ") }
    }
    guard let relay = env["OPENCODE_LAB_RTC_RELAY"],
          let colon = relay.lastIndex(of: ":"),
          let port = Int(relay[relay.index(after: colon)...])
    else { return lines.joined(separator: "\r\n") }
    let host = String(relay[..<colon])
    // `a=candidate:<f> 1 udp <prio> <ip> <port> typ host …`
    guard let index = lines.firstIndex(where: { $0.hasPrefix("a=candidate:") && $0.contains(" udp ") }) else { return sdp }
    let fields = lines[index].split(separator: " ")
    guard fields.count > 5 else { return sdp }
    var control = URLComponents(string: "http://\(host):\(port + 1)/target")!
    control.queryItems = [URLQueryItem(name: "ip", value: String(fields[4])), URLQueryItem(name: "port", value: String(fields[5]))]
    var request = URLRequest(url: control.url!)
    request.httpMethod = "POST"
    _ = try? await URLSession.shared.data(for: request)
    let relayed = "a=candidate:1 1 udp 2130706431 \(host) \(port) typ host"
    lines.removeAll { $0.hasPrefix("a=candidate:") }
    lines.insert(relayed, at: min(index, lines.count))
    return lines.joined(separator: "\r\n")
  }
}

/// `OPENCODE_LAB_VOICE_INPUT=<wav>`: the call hears this recording (PCM16
/// mono 24 kHz) instead of the microphone, starting
/// `OPENCODE_LAB_VOICE_INPUT_DELAY` seconds (default 1) after the session
/// starts, then silence; real time, in the capture's 100 ms chunks.
nonisolated enum VoiceLabInput {
  static var path: String? {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_INPUT"].flatMap { $0.isEmpty ? nil : $0 }
  }
  static var isEnabled: Bool { path != nil }
  static var delay: Double {
    ProcessInfo.processInfo.environment["OPENCODE_LAB_VOICE_INPUT_DELAY"].flatMap(Double.init) ?? 1
  }

  /// The recording's samples, without the WAV header.
  static func samples() -> Data {
    guard let path, let data = FileManager.default.contents(atPath: path), data.count > 44 else { return Data() }
    // Find the `data` chunk rather than assume a 44-byte header.
    var offset = 12
    while offset + 8 <= data.count {
      let id = String(decoding: data[offset..<offset + 4], as: UTF8.self)
      let size = data[offset + 4..<offset + 8].withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
      if id == "data" { return data[(offset + 8)..<min(data.count, offset + 8 + size)] }
      offset += 8 + size
    }
    return Data()
  }
}
#endif
