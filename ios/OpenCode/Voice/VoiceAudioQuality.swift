import AVFoundation
import Foundation
import Synchronization

/// Measures what makes a call sound like a bad connection, in 5-second
/// windows, and writes them to the open call log (uploaded with Developer
/// Mode): assistant audio arriving late enough that playback runs dry
/// mid-reply, uneven arrival, microphone chunks dropped or produced off
/// pace, and the audio route (Bluetooth hands-free is narrowband and sounds
/// like a phone line).
nonisolated final class VoiceAudioQuality: Sendable {
  static let window: Duration = .seconds(5)

  private struct State {
    var windowStart = ContinuousClock.now
    // Assistant audio
    var received = 0
    var receivedMilliseconds = 0.0
    var lastArrival: ContinuousClock.Instant?
    var arrivalGaps: [Double] = []
    /// Runs the player's timeline shows starved mid-speech (`PlaybackScheduler`).
    var dropouts = 0
    var dropoutMilliseconds = 0.0
    var queuedMilliseconds = 0.0
    var prerollMilliseconds: Double?
    // Microphone
    var captured = 0
    var captureDropped = 0
    var lastCapture: ContinuousClock.Instant?
    var captureGaps: [Double] = []
    var sendMilliseconds: [Double] = []
    // Totals for the call
    var totalDropouts = 0
    var totalCaptureDropped = 0
  }

  private let state = Mutex(State())

  /// One assistant chunk arrived and was scheduled with `queued` already waiting.
  func assistantArrived(milliseconds: Double, queuedBefore: Double) {
    let now = ContinuousClock.now
    state.withLock { s in
      if let last = s.lastArrival { s.arrivalGaps.append(Self.ms(now - last)) }
      s.lastArrival = now
      s.received += 1
      s.receivedMilliseconds += milliseconds
      s.queuedMilliseconds = queuedBefore + milliseconds
    }
  }

  /// The player ran dry mid-speech for `silentMilliseconds` before this
  /// audio arrived, and the next runs start `prerollMilliseconds` behind.
  /// The only dropout: playback that drains after a reply or a pause, and
  /// resumes behind the pre-roll, is not one.
  func assistantStarved(silentMilliseconds: Double, prerollMilliseconds: Double) {
    state.withLock { s in
      s.dropouts += 1
      s.totalDropouts += 1
      s.dropoutMilliseconds += silentMilliseconds
      s.prerollMilliseconds = prerollMilliseconds
    }
  }

  /// The pre-roll each run of playback starts behind.
  func setPreroll(milliseconds: Double) {
    state.withLock { $0.prerollMilliseconds = milliseconds }
  }

  /// Playback was stopped on purpose (barge-in, interruption).
  func assistantFlushed() {
    state.withLock { s in s.lastArrival = nil }
  }

  func captured(dropped: Bool) {
    let now = ContinuousClock.now
    state.withLock { s in
      if let last = s.lastCapture { s.captureGaps.append(Self.ms(now - last)) }
      s.lastCapture = now
      s.captured += 1
      if dropped { s.captureDropped += 1; s.totalCaptureDropped += 1 }
    }
  }

  /// How long one microphone chunk took to hand to the socket.
  func sent(after duration: Duration) {
    state.withLock { s in s.sendMilliseconds.append(Self.ms(duration)) }
  }

  /// The window's summary (flagged when it heard a problem), or nil when
  /// nothing happened in it; resets the window.
  func takeWindow() -> (text: String, problem: Bool)? {
    state.withLock { s in
      defer {
        let totals = (s.totalDropouts, s.totalCaptureDropped, s.lastArrival, s.lastCapture, s.prerollMilliseconds)
        s = State()
        (s.totalDropouts, s.totalCaptureDropped, s.lastArrival, s.lastCapture, s.prerollMilliseconds) = totals
      }
      guard s.received > 0 || s.captured > 0 else { return nil }
      var parts: [String] = []
      if s.received > 0 {
        parts.append("voice in: \(s.received) chunks (\(Int(s.receivedMilliseconds)) ms audio)")
        parts.append("arrival gap p50/p95/max \(Self.pct(s.arrivalGaps, 0.5))/\(Self.pct(s.arrivalGaps, 0.95))/\(Self.pct(s.arrivalGaps, 1)) ms")
      }
      parts.append("dropouts \(s.dropouts)\(s.dropouts > 0 ? " (\(Int(s.dropoutMilliseconds)) ms silent)" : "")")
      if s.received > 0, let preroll = s.prerollMilliseconds {
        parts.append("pre-roll \(Int(preroll)) ms")
      }
      if s.captured > 0 {
        let expected = Int(Self.ms(ContinuousClock.now - s.windowStart) / 100)
        parts.append("mic out: \(s.captured)/\(expected) chunks, dropped \(s.captureDropped), gap p95/max \(Self.pct(s.captureGaps, 0.95))/\(Self.pct(s.captureGaps, 1)) ms")
      }
      if !s.sendMilliseconds.isEmpty {
        parts.append("send p95/max \(Self.pct(s.sendMilliseconds, 0.95))/\(Self.pct(s.sendMilliseconds, 1)) ms")
      }
      let late = Self.pct(s.arrivalGaps, 0.95) > 250
      return (parts.joined(separator: " · "), s.dropouts > 0 || s.captureDropped > 0 || late)
    }
  }

#if DEBUG
  var hasProblems: Bool { state.withLock { $0.totalDropouts > 0 || $0.totalCaptureDropped > 0 } }
#endif

  /// The audio route: ports, rates, and buffer sizes.
  static func route() -> String {
    let session = AVAudioSession.sharedInstance()
    let input = session.currentRoute.inputs.map { "\($0.portType.rawValue)\(($0.portName).isEmpty ? "" : " (\($0.portName))")" }.joined(separator: ", ")
    let output = session.currentRoute.outputs.map { "\($0.portType.rawValue)\(($0.portName).isEmpty ? "" : " (\($0.portName))")" }.joined(separator: ", ")
    let hfp = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP } || session.currentRoute.outputs.contains { $0.portType == .bluetoothHFP }
    return [
      "route in: \(input.isEmpty ? "none" : input)",
      "out: \(output.isEmpty ? "none" : output)",
      "hw \(Int(session.sampleRate)) Hz",
      "io buffer \(Int(session.ioBufferDuration * 1000)) ms",
      "latency in/out \(Int(session.inputLatency * 1000))/\(Int(session.outputLatency * 1000)) ms",
      "mode \(session.mode.rawValue)",
      hfp ? "Bluetooth hands-free (narrowband)" : nil,
    ].compactMap(\.self).joined(separator: " · ")
  }

  private static func ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
  }

  private static func pct(_ values: [Double], _ p: Double) -> Int {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return Int(sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))].rounded())
  }
}
