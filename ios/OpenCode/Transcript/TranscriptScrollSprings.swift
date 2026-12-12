import Foundation
import QuartzCore

/// Jump to latest: one glide of a fixed length, however far the end is.
struct JumpGlide {
  static var duration: CFTimeInterval { TranscriptTunables.jumpDuration.value * slowmo }
#if DEBUG
  /// `-lab-jump-slowmo N` slows every jump N times, so a lab test can send
  /// during one.
  static let slowmo = max(1, UserDefaults.standard.double(forKey: "lab-jump-slowmo"))
#else
  static let slowmo = 1.0
#endif
  /// Ends within this many screens are glided to all the way from rest.
  static var reach: CGFloat { TranscriptTunables.jumpReach.value }
  /// Farther ends are cut to this many screens above, then glided to.
  static var lead: CGFloat { TranscriptTunables.jumpLead.value }
  /// How much longer an end that grows on the way may make the glide.
  static let maximumExtension: CFTimeInterval = 0.2

  /// Signed: where the glide set out for, from where it started.
  var distance: CGFloat
  var curve: Curve
  var duration: CFTimeInterval = Self.duration
  /// How far through `duration` the glide is.
  var progress: Double = 0
  var elapsed: CFTimeInterval = 0

  /// The share of `remaining` to cover this frame, or nil when the glide is done.
  mutating func step(dt: CFTimeInterval, remaining: CGFloat, pixel: CGFloat, expired: Bool) -> CGFloat? {
    // Within a pixel, or the end shrank behind the reader: settle there.
    elapsed += dt
    if abs(remaining) <= pixel || remaining * distance < 0 || expired { return nil }
    let planned = abs(distance) * (1 - curve.value(progress))
    if abs(remaining) > planned + 2 {
      let fraction = min(1, abs(remaining) / abs(distance))
      progress = min(progress, max(curve.progress(remaining: fraction), min(progress, curve.fastest)))
    }
    progress = max(progress, (elapsed - dt - Self.maximumExtension) / duration)
    let next = min(1, progress + dt / duration)
    let done = curve.value(progress)
    progress = next
    let share = next >= 1 || done >= 1 ? 1 : (curve.value(next) - done) / (1 - done)
    return share >= 1 ? nil : CGFloat(share)
  }

  enum Curve {
    /// The follower's critically damped spring, fitted to end at 1: the
    /// same feel as the keyboard and the old nearby jump.
    case fromRest
    /// Out of a cut: fastest at once, easing onto the end.
    case fastStart

    func value(_ t: Double) -> Double {
      guard t < 1 else { return 1 }
      switch self {
      case .fromRest:
        let k = Self.stiffness
        return (1 - (1 + k * t) * exp(-k * t)) / (1 - (1 + k) * exp(-k))
      case .fastStart:
        return 1 - pow(1 - t, 4)
      }
    }

    /// The spring's ω × `duration`.
    static let stiffness = 7.0

    /// Where the curve is fastest: rewinding before it would brake.
    var fastest: Double {
      switch self {
      case .fromRest: 1 / Self.stiffness
      case .fastStart: 0
      }
    }

    /// The progress at which `remaining` of the way is left.
    func progress(remaining: Double) -> Double {
      var low = 0.0, high = 1.0
      for _ in 0..<24 {
        let mid = (low + high) / 2
        if 1 - value(mid) > remaining { low = mid } else { high = mid }
      }
      return (low + high) / 2
    }
  }
}

/// The slide that brings what arrived while the reader was away into view:
/// as quiet as Jump to latest's glide, a little longer, and never farther
/// than a screen (it stops at the New divider).
enum NewMessagesReveal {
  /// Longer the farther it goes, but never long: a few lines take about
  /// 0.3 s, a screen about 0.55 s, and nothing more than 0.62 s.
  static func duration(for distance: CGFloat, screen: CGFloat) -> CFTimeInterval {
    let minD = TranscriptTunables.newMinDuration.value
    let maxD = max(minD, TranscriptTunables.newMaxDuration.value)
    let share = min(1, max(0, Double(distance / max(screen, 1)) / 1.25))
    return (minD + (maxD - minD) * share) * JumpGlide.slowmo
  }
}

struct BottomSpring {
  /// The keyboard and pills above the composer: about 0.4 s.
  static var jumpOmega: Double { TranscriptTunables.viewportOmega.value }
  /// Rows arriving at the bottom: about 0.35 s, easing in from rest so the
  /// first frame never jerks.
  static var arrivalOmega: Double { TranscriptTunables.arrivalOmega.value }
  /// Arrivals move at most 18 pt per 60 Hz frame, and accelerate from rest
  /// by at most `maximumFrameChange` per 60 Hz frame.
  static var arrivalSpeed: Double { TranscriptTunables.arrivalSpeedPointsPerSecond }
  static let maximumFrameChange = 1.8 * 60.0
  /// Arrivals within this many screens glide; farther, they land at once.
  static var arrivalReach: CGFloat { TranscriptTunables.arrivalReach.value }
  /// Lands on the bottom if the target stops moving and the spring has not.
  static let timeout: CFTimeInterval = 1.2
  /// A jump's glide ends on time by itself; this only bounds a stuck one.
  static var jumpTimeout: CFTimeInterval { max(timeout, JumpGlide.duration + JumpGlide.maximumExtension + 0.5) }
  static let openingSettle: CFTimeInterval = 0.75

  static func deadline(
    from current: CGFloat,
    to target: CGFloat,
    kind: TranscriptListViewController.SpringKind,
    now: CFTimeInterval,
    omega: Double = arrivalOmega,
    speed: Double = arrivalSpeed
  ) -> CFTimeInterval {
    let baseTimeout = max(timeout, 16.0 / max(1, omega), Double(abs(target - current)) / max(1, speed) + 0.8)
    if kind == .jump { return now + max(baseTimeout, jumpTimeout) }
    return now + baseTimeout
  }

  enum Step {
    case move(CGFloat)
    case settled
    case shrunkEnd(Bool)
  }

  var kind: TranscriptListViewController.SpringKind
  var omega: Double
  let speed: Double
  var velocity: Double = 0
  /// The clock starts on the first frame, so that frame moves one step.
  var time: CFTimeInterval = 0
  var target: CGFloat
  var deadline: CFTimeInterval

  init(kind: TranscriptListViewController.SpringKind, current: CGFloat, target: CGFloat, now: CFTimeInterval) {
    self.kind = kind
    let resolvedOmega = kind == .arrival ? Self.arrivalOmega : Self.jumpOmega
    let resolvedSpeed = Self.arrivalSpeed
    omega = resolvedOmega
    speed = resolvedSpeed
    self.target = target
    deadline = Self.deadline(from: current, to: target, kind: kind, now: now, omega: resolvedOmega, speed: resolvedSpeed)
  }

  /// Solve for the frame being prepared, not the one already shown; a hitch
  /// is not caught up in one leap.
  mutating func advanceClock(
    timestamp: CFTimeInterval,
    targetTimestamp: CFTimeInterval,
    maxFrames: Double = 1
  ) -> CFTimeInterval {
    let sample = AnimationTimeScale.shared.sample(
      timestamp: timestamp,
      targetTimestamp: targetTimestamp,
      previousTargetTimestamp: &time,
      maxFrames: maxFrames
    )
    return sample.dt
  }

  /// Exact critically damped step from the current offset, so any other
  /// offset change (a compensated row above) is carried, not undone.
  mutating func step(dt: CFTimeInterval, current: CGFloat, target: CGFloat, pixel: Double, now: CFTimeInterval) -> Step {
    if abs(target - self.target) > 0.01 {
      self.target = target
      deadline = Self.deadline(from: current, to: target, kind: kind, now: now, omega: omega, speed: speed)
    }
    let x0 = Double(current - target)
    // Arrivals only ever move content forward: if the end now lies behind
    // the reader (it shrank, or the follower carried them past it), the
    // shrunk end is settled like any other.
    if kind == .arrival, x0 >= 0 {
      return .shrunkEnd(x0 > 0.5)
    }
    let v0 = velocity
    let decay = exp(-omega * dt)
    var x = (x0 + (v0 + omega * x0) * dt) * decay
    var v = (v0 - omega * (v0 + omega * x0) * dt) * decay
    // Arrivals travel no faster than `speed`, accelerate from rest by
    // at most `maximumFrameChange` per frame, and never overshoot.
    if kind == .arrival || kind == .viewport || kind == .settle, dt > 0 {
      let maxStep = min(speed * dt, abs(v0) * dt + Self.maximumFrameChange * dt)
      if abs(x - x0) > maxStep {
        x = x0 + (x - x0 > 0 ? 1 : -1) * maxStep
        v = (x - x0) / dt
      }
    }
    // Never overshoot: content does not pass the end and come back.
    if x0 <= 0 && x > 0 || x0 >= 0 && x < 0 { (x, v) = (0, 0) }
    // The offset lands on whole pixels, so a smaller step is rounded away and
    // the tail would stall short of the end until the timeout: move at least
    // a pixel (scaled under slow motion), and land once within one.
    let minStep = pixel * min(1.0, AnimationTimeScale.shared.scale)
    if abs(x - x0) < minStep, dt > 0 {
      if abs(x0) <= pixel {
        (x, v) = (0, 0)
      } else {
        x = x0 + (x0 < 0 ? minStep : -minStep)
        v = (x - x0) / dt
      }
    }
    velocity = v
    // Within a pixel, the last step lands exactly on the end: stopping short
    // would leave a stray pixel for the next pin to snap.
    if abs(x) <= pixel && abs(v) < 20 || now > deadline { return .settled }
    return .move(target + CGFloat(x))
  }
}


struct HeldSpaceDrain {
  private var velocity: Double = 0
  private var time: CFTimeInterval = 0

  /// What remains held after this frame.
  mutating func step(_ held: CGFloat, timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval, pixel: CGFloat) -> CGFloat {
    let sample = AnimationTimeScale.shared.sample(
      timestamp: timestamp,
      targetTimestamp: targetTimestamp,
      previousTargetTimestamp: &time,
      maxFrames: 1
    )
    return step(held, dt: sample.dt, pixel: pixel)
  }

  mutating func step(_ held: CGFloat, dt: CFTimeInterval, pixel: CGFloat) -> CGFloat {
    let omega = BottomSpring.jumpOmega
    let x0 = Double(held)
    let decay = exp(-omega * dt)
    let x = (x0 + (velocity + omega * x0) * dt) * decay
    velocity = (velocity - omega * (velocity + omega * x0) * dt) * decay
    guard x > Double(pixel) else {
      velocity = 0
      return 0
    }
    return CGFloat(x)
  }
}
