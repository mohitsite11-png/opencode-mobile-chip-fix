import AVFoundation
import CoreHaptics
import UIKit

/// Plays a voice call's Core Haptics patterns at instants on the call's
/// `ContinuousClock`, the clock its sounds and scanner run on.
///
/// The engine shares the app's audio session, whose
/// `allowHapticsAndSystemSoundsDuringRecording` lets it play while the
/// voice-processing engine records. It only plays haptics, idles itself
/// between cues, and stops in the background; after an interruption, a
/// reset, or the background, the next pattern starts it again. Devices
/// without haptics never create one.
@MainActor
protocol VoiceHapticPlaying: AnyObject {
  /// Between a call's clock starting and ending.
  var isCallActive: Bool { get }
  func prepare()
  @discardableResult
  func play(_ pattern: VoiceHapticPattern, at anchor: ContinuousClock.Instant, kind: VoiceHapticEngine.Kind) -> Bool
  func cancel(_ kind: VoiceHapticEngine.Kind)
  func endCall()
  func finish() async
}

extension VoiceHapticPlaying {
  @discardableResult
  func play(_ pattern: VoiceHapticPattern, at anchor: ContinuousClock.Instant) -> Bool {
    play(pattern, at: anchor, kind: .other)
  }
}

@MainActor
final class VoiceHapticEngine: VoiceHapticPlaying {
  enum Kind { case tick, other }

  static let isSupported = CHHapticEngine.capabilitiesForHardware().supportsHaptics

  private struct Scheduled {
    var kind: Kind
    var end: ContinuousClock.Instant
    var players: [any CHHapticPatternPlayer]
  }

  private var engine: CHHapticEngine?
  private var isRunning = false
  private(set) var isCallActive = false
  private var scheduled: [Scheduled] = []

  init() {
    _ = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.suspend() }
    }
  }

  /// Creates and starts the engine for a call. Call once the call's audio session is active.
  func prepare() {
    isCallActive = true
    guard Self.isSupported else { return }
    if engine == nil { engine = makeEngine() }
    guard let engine, !isRunning else { return }
    let began = ContinuousClock.now
    engine.start { [weak self] error in
      // A slow or refused start is what a session left in a bad state looks like.
      let took = (ContinuousClock.now - began).logSummary
      let sinceTap = VoiceCallSounds.shared.sinceCallStart.logSummary
      if let error {
        AppLog.voice.error("Couldn’t start call haptics (\((error as NSError).code)) after \(took), \(sinceTap) after the tap")
        return
      }
      AppLog.voice.notice("Call haptics started in \(took), \(sinceTap) after the tap")
      Task { @MainActor in self?.isRunning = true }
    }
  }

  /// Plays `pattern` with its time zero at `anchor`. A pattern whose anchor
  /// has passed plays what is left of it at once. Returns false when it
  /// couldn't play (no engine yet, interrupted, in the background).
  @discardableResult
  func play(_ pattern: VoiceHapticPattern, at anchor: ContinuousClock.Instant, kind: Kind) -> Bool {
    guard let engine, UIApplication.shared.applicationState == .active else { return false }
    if !isRunning {
      do {
        try engine.start()
        isRunning = true
      } catch {
        return false
      }
    }
    prune()
    let lead = ContinuousClock.now.duration(to: anchor).seconds
    let timed = lead >= 0 ? pattern : pattern.late(by: -lead)
    guard !timed.isEmpty else { return true }
    do {
      let players = try timed.corePatterns().map { try engine.makePlayer(with: $0) }
      let startTime = lead > 0 ? engine.currentTime + lead : CHHapticTimeImmediate
      for player in players { try player.start(atTime: startTime) }
      scheduled.append(Scheduled(kind: kind, end: anchor + .seconds(pattern.duration), players: players))
      return true
    } catch {
      isRunning = false
      return false
    }
  }

  /// Cancels patterns of `kind` that haven't started yet.
  func cancel(_ kind: Kind) {
    let now = ContinuousClock.now
    scheduled.removeAll { item in
      guard item.kind == kind, item.end > now else { return false }
      for player in item.players {
        try? player.stop(atTime: CHHapticTimeImmediate)
        try? player.cancel()
      }
      return true
    }
  }

  /// The call ended: a reset no longer restarts the engine for it.
  func endCall() {
    isCallActive = false
  }

  /// After a call: lets what's playing finish (briefly), then stops the
  /// engine unless another call has started, so the audio session can be
  /// deactivated.
  func finish() async {
    let deadline = ContinuousClock.now + .milliseconds(600)
    if let end = scheduled.map(\.end).max(), end > .now {
      try? await Task.sleep(until: min(end, deadline) + .milliseconds(20), clock: .continuous)
    }
    guard !isCallActive, let engine else { return }
    scheduled.removeAll()
    isRunning = false
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      engine.stop { _ in continuation.resume() }
    }
  }

  private func makeEngine() -> CHHapticEngine? {
    guard let engine = try? CHHapticEngine(audioSession: AVAudioSession.sharedInstance()) else { return nil }
    engine.playsHapticsOnly = true
    engine.isAutoShutdownEnabled = true
    // Both arrive off the main thread.
    engine.stoppedHandler = { [weak self] _ in
      Task { @MainActor in self?.stopped() }
    }
    engine.resetHandler = { [weak self] in
      Task { @MainActor in self?.reset() }
    }
    return engine
  }

  private func stopped() {
    isRunning = false
    scheduled.removeAll()
  }

  /// The haptic server restarted: players are gone, and a call in progress
  /// gets the engine back now rather than on its next cue.
  private func reset() {
    stopped()
    guard isCallActive, UIApplication.shared.applicationState == .active, let engine else { return }
    isRunning = (try? engine.start()) != nil
  }

  private func suspend() {
    for item in scheduled { for player in item.players { try? player.cancel() } }
    stopped()
    engine?.stop(completionHandler: nil)
  }

  private func prune() {
    let now = ContinuousClock.now
    scheduled.removeAll { $0.end < now }
  }
}

nonisolated extension VoiceHapticPattern {
  /// The plain events on one pattern; the shaped events and their curves on another.
  func corePatterns() throws -> [CHHapticPattern] {
    var patterns: [CHHapticPattern] = []
    if !events.isEmpty {
      patterns.append(try CHHapticPattern(events: events.map(\.coreEvent), parameters: []))
    }
    if !shaped.isEmpty {
      var curves: [CHHapticParameterCurve] = []
      if !intensity.isEmpty { curves.append(Self.curve(.hapticIntensityControl, intensity)) }
      if !sharpness.isEmpty { curves.append(Self.curve(.hapticSharpnessControl, sharpness)) }
      patterns.append(try CHHapticPattern(events: shaped.map(\.coreEvent), parameterCurves: curves))
    }
    return patterns
  }

  private static func curve(_ id: CHHapticDynamicParameter.ID, _ points: [Point]) -> CHHapticParameterCurve {
    CHHapticParameterCurve(
      parameterID: id,
      controlPoints: points.prefix(maxCurvePoints).map {
        CHHapticParameterCurve.ControlPoint(relativeTime: $0.time, value: $0.value)
      },
      relativeTime: 0
    )
  }
}

nonisolated private extension VoiceHapticPattern.Event {
  var coreEvent: CHHapticEvent {
    var parameters = [
      CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
      CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
    ]
    guard !isTransient else {
      return CHHapticEvent(eventType: .hapticTransient, parameters: parameters, relativeTime: time)
    }
    if let decay {
      parameters.append(CHHapticEventParameter(parameterID: .sustained, value: 0))
      parameters.append(CHHapticEventParameter(parameterID: .decayTime, value: Float(decay)))
    }
    return CHHapticEvent(eventType: .hapticContinuous, parameters: parameters, relativeTime: time, duration: duration)
  }
}
