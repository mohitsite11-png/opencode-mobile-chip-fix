import Foundation
import Synchronization

/// Where a synthesized cue's sound has its energy: RMS over a 5 ms window,
/// sampled every millisecond and normalized to the loudest window.
nonisolated struct VoiceCueEnvelope: Equatable, Sendable {
  static let step: Double = 0.001
  /// Below this (−30 dB of the peak) the cue is too quiet to shape a haptic.
  static let floor: Float = 0.0316

  let levels: [Float]
  /// The attack's half-peak point, where a transient lands with the sound.
  let onset: Double
  let peak: Double
  /// The last moment the cue is above `floor`.
  let end: Double

  init(samples: [Float], sampleRate: Double = PCM.sampleRate) {
    let hop = max(1, Int(sampleRate * Self.step)), half = max(1, Int(sampleRate * 0.0025))
    var energy = [Double](repeating: 0, count: samples.count + 1)
    for (index, sample) in samples.enumerated() { energy[index + 1] = energy[index] + Double(sample * sample) }
    var raw: [Float] = []
    var center = 0
    while center <= samples.count {
      let lo = max(0, center - half), hi = min(samples.count, center + half)
      raw.append(hi > lo ? Float(((energy[hi] - energy[lo]) / Double(hi - lo)).squareRoot()) : 0)
      center += hop
    }
    let top = raw.max() ?? 0
    levels = top > 0 ? raw.map { $0 / top } : raw
    let peakIndex = levels.firstIndex(of: 1) ?? 0
    peak = Double(peakIndex) * Self.step
    var onset = 0.0
    if let rise = levels[...peakIndex].firstIndex(where: { $0 >= 0.5 }), rise > 0 {
      let a = levels[rise - 1], b = levels[rise]
      onset = (Double(rise - 1) + Double((0.5 - a) / max(b - a, 1e-6))) * Self.step
    }
    self.onset = onset
    end = Double(levels.lastIndex(where: { $0 >= Self.floor }) ?? 0) * Self.step
  }

  /// The normalized level `time` seconds into the cue.
  func level(at time: Double) -> Float {
    guard !levels.isEmpty else { return 0 }
    let position = max(0, time / Self.step)
    let index = Int(position)
    guard index + 1 < levels.count else { return levels[levels.count - 1] }
    let fraction = Float(position - Double(index))
    return levels[index] * (1 - fraction) + levels[index + 1] * fraction
  }
}

/// A Core Haptics pattern described as plain values, so its timing can be
/// tested without hardware. Times are seconds from the pattern's anchor.
nonisolated struct VoiceHapticPattern: Equatable, Sendable {
  struct Event: Equatable, Sendable {
    var time: Double
    var intensity: Float
    var sharpness: Float
    /// Zero for a transient.
    var duration: Double = 0
    /// A continuous event fades out over this long instead of sustaining.
    var decay: Double?

    var isTransient: Bool { duration == 0 }
    var end: Double { time + duration }
  }

  struct Point: Equatable, Sendable {
    var time: Double
    var value: Float
  }

  /// Core Haptics accepts at most 16 control points per parameter curve.
  static let maxCurvePoints = 16

  /// Played as written.
  var events: [Event] = []
  /// Continuous events shaped by the curves below. Curves act on every event
  /// in a player, so these play on a player of their own.
  var shaped: [Event] = []
  /// Multiplies the shaped events' intensity (`0…1`).
  var intensity: [Point] = []
  /// Offsets the shaped events' sharpness (`−1…1`).
  var sharpness: [Point] = []

  var isEmpty: Bool { events.isEmpty && shaped.isEmpty }
  var duration: Double { (events + shaped).map(\.end).max() ?? 0 }
  var transients: [Double] { events.filter(\.isTransient).map(\.time) }

  /// The pattern as it plays when it starts `late` seconds after its anchor:
  /// what is still to come moves up, transients missed by more than a
  /// moment are dropped, and continuous events and curves are trimmed.
  func late(by late: Double) -> VoiceHapticPattern {
    guard late > 0 else { return self }
    let tolerance = 0.03
    func shift(_ events: [Event]) -> [Event] {
      events.compactMap { event in
        var event = event
        if event.isTransient {
          guard event.time - late >= -tolerance else { return nil }
          event.time = max(0, event.time - late)
          return event
        }
        guard event.end - late > 0.01 else { return nil }
        let start = event.time - late
        event.duration = event.end - late - max(0, start)
        event.time = max(0, start)
        return event
      }
    }
    func shift(_ points: [Point]) -> [Point] {
      guard let first = points.firstIndex(where: { $0.time - late >= 0 }) else {
        return points.last.map { [Point(time: 0, value: $0.value)] } ?? []
      }
      var shifted = points[first...].map { Point(time: $0.time - late, value: $0.value) }
      if first > 0, shifted[0].time > 0 {
        let a = points[first - 1], b = points[first]
        let fraction = Float((late - a.time) / max(b.time - a.time, 1e-6))
        shifted.insert(Point(time: 0, value: a.value + (b.value - a.value) * fraction), at: 0)
      }
      return shifted
    }
    return VoiceHapticPattern(
      events: shift(events), shaped: shift(shaped),
      intensity: shift(intensity), sharpness: shift(sharpness)
    )
  }
}

/// The voice call's haptics, designed to its sound cues and scanner timeline.
///
/// Each cue's events are placed by measuring the bundled sound itself
/// (`VoiceCueEnvelope` of the chosen pack's cue), offset by how long a buffer
/// scheduled now takes to be heard (`audioDelay`). Events tied to the picture
/// (a turnaround, a wavefront reaching a button) come from the scanner's own
/// geometry, offset by `displayDelay`.
nonisolated enum VoiceHapticDesign {
  /// From a stage change to the scanner showing it: the next frame, then presentation.
  static let displayDelay: Double = 0.025
  /// Transients closer than this blur into one.
  static let minimumGap: Double = 0.06

  private static let envelopes = Mutex<[VoiceCallSoundPack: [VoiceCallCue: VoiceCueEnvelope]]>([:])

  /// The envelope of `cue` in `pack` at Wisp's level, measured once.
  static func envelope(for cue: VoiceCallCue, pack: VoiceCallSoundPack = VoiceCallSoundBank.pack) -> VoiceCueEnvelope {
    if let hit = envelopes.withLock({ $0[pack]?[cue] }) { return hit }
    let measured = VoiceCueEnvelope(samples: VoiceCallSoundBank.rawSamples(cue, pack: pack))
    envelopes.withLock { $0[pack, default: [:]][cue] = measured }
    return measured
  }

  /// The turnaround ticks keep the old pings' notes: G4 on the right, D5 on the left.
  static func pitch(for cue: DotScopeSimulation.Cue) -> Float {
    switch cue {
    case .sweepRight: 392
    case .sweepLeft: 587.33
    case .connected: VoiceCallSoundBank.pack.rootHz
    case .ended: VoiceCallSoundBank.pack.rootHz * 2
    }
  }

  /// Higher notes feel crisper: 250 Hz is dull, an octave above C5 is crisp.
  static func sharpness(forPitch pitch: Float) -> Float {
    let low: Float = 250, high: Float = 1_046.5
    let t = log2(max(low, min(high, pitch)) / low) / log2(high / low)
    return 0.15 + 0.75 * t
  }

  /// A crisp tick as the connecting beam turns around (under the connecting
  /// loop, at the moment a cue scheduled then is heard), crisper on the left.
  static func tick(_ cue: DotScopeSimulation.Cue, audioDelay: Double) -> VoiceHapticPattern {
    VoiceHapticPattern(events: [
      .init(time: audioDelay, intensity: 0.5, sharpness: sharpness(forPitch: pitch(for: cue))),
    ])
  }

  /// The connect bloom: a strike with the connect cue, a swell that follows the
  /// cue's envelope and brightens as the wavefronts spread, and a tap as
  /// each front reaches Mute and End. `origin` is where the connecting beam
  /// was (`0…1` across its span, plus `overshoot` points toward End while it
  /// launches out of the call button) and `width` the bar's width in points.
  static func connect(audioDelay: Double, origin: Float, overshoot: Float = 0, width: Float) -> VoiceHapticPattern {
    let envelope = envelope(for: .connect)
    let start = audioDelay + envelope.onset, end = audioDelay + envelope.end
    var pattern = VoiceHapticPattern()
    pattern.events.append(.init(time: start, intensity: 0.6, sharpness: sharpness(forPitch: pitch(for: .connected))))
    pattern.shaped.append(.init(time: start, intensity: 0.75, sharpness: 0.35, duration: end - start))
    // Perceived strength follows amplitude more gently than linearly.
    let steps = VoiceHapticPattern.maxCurvePoints - 2
    pattern.intensity = (0...steps).map { index in
      let time = start + (end - start) * Double(index) / Double(steps)
      return .init(time: time, value: envelope.level(at: time - audioDelay).squareRoot())
    }
    pattern.intensity.append(.init(time: end + 0.01, value: 0))
    let bloom = Double(DotScopeSimulation.Scan.bloomDuration)
    pattern.sharpness = (0...6).map { index in
      let progress = Float(index) / 6
      return .init(
        time: displayDelay + bloom * Double(progress),
        value: -0.2 + 0.45 * DotScopeSimulation.Scan.passPosition(progress)
      )
    }

    let arrivals = DotScopeSimulation.Scan.bloomArrivals(origin: origin, overshoot: overshoot, width: width)
    // A front that starts near its button arrives with the strike itself.
    let taps = [Double(arrivals.mute), Double(arrivals.end)]
      .map { displayDelay + $0 }
      .filter { $0 > start + minimumGap }
      .sorted()
    if taps.count == 2, taps[1] - taps[0] < minimumGap {
      pattern.events.append(.init(time: (taps[0] + taps[1]) / 2, intensity: 0.7, sharpness: 0.8))
    } else {
      for tap in taps { pattern.events.append(.init(time: tap, intensity: 0.55, sharpness: 0.8)) }
    }
    return pattern
  }

  /// The hang-up landing: a soft pulse that decays as the ending sweep
  /// reaches End. `drawn` is false when the call never connected and only
  /// the connecting beam (at `origin` and `overshoot`) sweeps out.
  static func hangUp(drawn: Bool, origin: Float, overshoot: Float = 0, width: Float) -> VoiceHapticPattern {
    let arrival = displayDelay + Double(DotScopeSimulation.Scan.endingArrival(drawn: drawn, origin: origin, overshoot: overshoot, width: width))
    return VoiceHapticPattern(events: [
      .init(time: arrival, intensity: 0.6, sharpness: 0.2),
      .init(time: arrival, intensity: 0.45, sharpness: 0.1, duration: 0.16, decay: 0.14),
    ])
  }

  /// A soft rumble under the hang-up cue that fades with it and dulls as it
  /// falls, from an octave over the pack's root to its thump under it.
  static func glide(audioDelay: Double) -> VoiceHapticPattern {
    let envelope = envelope(for: .hangUp)
    let start = audioDelay + envelope.onset, end = audioDelay + envelope.end
    let glideStart = pitch(for: .ended), glideEnd = VoiceCallSoundBank.pack.rootHz * 0.41
    let top = sharpness(forPitch: glideStart)
    let length = max(0.01, end - start)
    let ratio = glideEnd / glideStart
    var pattern = VoiceHapticPattern(shaped: [.init(time: start, intensity: 0.5, sharpness: 0.4, duration: end - start)])
    let steps = 10
    for index in 0...steps {
      let time = start + (end - start) * Double(index) / Double(steps)
      let soundTime = time - audioDelay
      pattern.intensity.append(.init(time: time, value: envelope.level(at: soundTime).squareRoot()))
      let pitch = glideStart * pow(ratio, Float(min(1, max(0, soundTime - envelope.onset) / length)))
      pattern.sharpness.append(.init(time: time, value: 0.6 * (sharpness(forPitch: pitch) - top)))
    }
    pattern.intensity.append(.init(time: end + 0.01, value: 0))
    return pattern
  }

  /// Mute closes softly; unmute opens crisply; starting a call is a firm press.
  static func control(_ haptic: VoiceCallHaptic) -> VoiceHapticPattern? {
    switch haptic {
    case .muted: VoiceHapticPattern(events: [.init(time: 0, intensity: 0.6, sharpness: 0.15)])
    case .unmuted: VoiceHapticPattern(events: [.init(time: 0, intensity: 0.65, sharpness: 0.65)])
    case .callStarted: VoiceHapticPattern(events: [.init(time: 0, intensity: 0.75, sharpness: 0.5)])
    case .sweepPass, .connected, .ended: nil
    }
  }
}
