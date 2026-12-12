import Foundation
import QuartzCore

/// A row's height easing from where it was to its measured height: no faster
/// at the start or the end than `maximumFrameChange` allows, so what moves
/// with it eases in rather than jumping. A new target (another line, another
/// tool) bends the motion from its current height and speed.
struct RowGrowth {
  /// The most the row's movement per 60 Hz frame changes from one frame to
  /// the next.
  static var maximumFrameChange: CGFloat { TranscriptTunables.growthMaxFrameChange.value }
  static var minimumDuration: CFTimeInterval { TranscriptTunables.growthMinDuration.value }
  static var maximumDuration: CFTimeInterval { max(minimumDuration, TranscriptTunables.growthMaxDuration.value) }

  private(set) var height: CGFloat
  private(set) var target: CGFloat
  private var velocity: CGFloat = 0
  private var time: CFTimeInterval
  private var start: CFTimeInterval = 0
  private var from: CGFloat = 0
  private var startVelocity: CGFloat = 0
  private var duration: CFTimeInterval = 0
  private let capturedMaxFrameChange = Self.maximumFrameChange
  private let capturedMinDuration = Self.minimumDuration
  private let capturedMaxDuration = Self.maximumDuration
  let capturedSpeed = BottomSpring.arrivalSpeed
  /// The row's width when it started: at another width (rotation, a split
  /// view resize) its heights mean something else, so it lands.
  let width: CGFloat
  /// A row already drawn whose content changed (not one arriving): it
  /// grows even while a session's opening settles.
  var changedRow = false
  /// Image Previews' rows open to a bento's height on a critically damped
  /// spring of this ω (`Motion.layout`'s duration, bounce 0, so a row never
  /// grows past its content) rather than the arrivals' eased curve; no
  /// faster than arrivals glide, so a following view rides it all the way.
  private let springOmega: Double?
  private var omega: Double = 0

  init(from height: CGFloat, to target: CGFloat, at time: CFTimeInterval, width: CGFloat, springDuration: Double? = nil) {
    self.height = height
    self.target = target
    self.time = time
    self.width = width
    springOmega = springDuration.map { 2 * .pi / max(0.05, $0) }
    retarget(target)
  }

  /// A critically damped spring from `from` at `startVelocity`, `t` in.
  private func spring(at t: Double) -> (height: CGFloat, velocity: CGFloat) {
    let a = Double(from - target), b = Double(startVelocity) + omega * a
    let decay = exp(-omega * t)
    return (target + CGFloat((a + b * t) * decay), CGFloat((b - omega * (a + b * t)) * decay))
  }

  var isFinished: Bool { time >= start + duration }

  func continues(atWidth width: CGFloat) -> Bool { abs(width - self.width) < 0.5 }

  /// Absorbs a removed neighbour's height while keeping the current velocity.
  mutating func absorb(_ removed: CGFloat, to target: CGFloat) {
    height += removed
    retarget(target)
  }

  /// Starts a new curve from the current height and speed.
  mutating func retarget(_ target: CGFloat) {
    self.target = target
    from = height
    startVelocity = velocity
    start = time
    let distance = target - height
    if let springOmega {
      // A target behind the motion starts from rest, as below.
      if startVelocity * distance <= 0 { startVelocity = 0 }
      // A spring from rest peaks at distance·ω/e.
      omega = abs(distance) > 0.5 ? min(springOmega, exp(1) * capturedSpeed / Double(abs(distance))) : springOmega
      // Settled within a quarter point (cut short in `advance` once it is).
      duration = 14 / omega
      return
    }
    // A cubic ease from rest changes its per-frame movement by at most
    // 6·distance/frames² at either end.
    var duration = (1 / 60) * Double(sqrt(6 * abs(distance) / max(0.1, capturedMaxFrameChange)))
    duration = min(max(duration, capturedMinDuration), capturedMaxDuration)
    // A cubic ease peaks at 1.5 times its average speed: no faster than arrivals glide.
    duration = max(duration, 1.5 * Double(abs(distance)) / max(1, capturedSpeed))
    // Arriving already moving its way, a long curve would pass the target first.
    if startVelocity * distance > 0 { duration = min(duration, Double(3 * distance / startVelocity)) }
    self.duration = max(duration, 1 / 120)
    // A target behind the motion (content that shrank as it settled) starts
    // from rest: carrying the speed on would grow the row past its content
    // and back. Same way, the lead never exceeds what keeps the curve from
    // passing its target.
    if startVelocity * distance <= 0 {
      startVelocity = 0
    } else if abs(startVelocity) * CGFloat(self.duration) > 3 * abs(distance) {
      startVelocity = 3 * distance / CGFloat(self.duration)
    }
  }

  mutating func advance(by frame: CFTimeInterval, upTo time: CFTimeInterval) {
    self.time = max(self.time, min(time, self.time + frame))
    if springOmega != nil {
      let state = spring(at: self.time - start)
      height = max(0, state.height)
      velocity = state.velocity
      // Arriving fast, it lands rather than passing the target and coming back.
      let passed = (height - target) * (from - target) < 0
      if passed || abs(height - target) < 0.25 && (abs(velocity) < 15 || self.time >= start + duration) {
        height = target
        velocity = 0
        duration = self.time - start
      }
      return
    }
    let s = CGFloat(min(max((self.time - start) / duration, 0), 1))
    let span = target - from
    let lead = startVelocity * CGFloat(duration)
    height = from + lead * (s - 2 * s * s + s * s * s) + span * (3 * s * s - 2 * s * s * s)
    velocity = (lead * (1 - 4 * s + 3 * s * s) + span * 6 * (s - s * s)) / CGFloat(duration)
    if s >= 1 {
      height = target
      velocity = 0
    }
    height = max(0, height)
  }
}


/// How far the view rides rows growing at the end in one frame. At the end,
/// the view follows the growth so the rows below stay put on screen, but
/// never faster than arrivals glide; what that leaves behind is ridden on the
/// following frames, still at that speed, rather than starting over from rest.
struct GrowthRide {
  /// What the growth has put between the reader and the end, still to ride.
  private(set) var deficit: CGFloat = 0

  /// The offset for this frame, given the end before and after the growth.
  /// A reader past the end (settling onto it) absorbs growth before the view moves;
  /// a reader short of the end (the follower on its way) isn't moved.
  mutating func offset(from offset: CGFloat, endBefore: CGFloat, end: CGFloat, step: CGFloat) -> CGFloat {
    let riding = offset >= endBefore - 0.5 || deficit > 0.5
    let target = riding ? max(offset, end) : offset
    let next = min(target, offset + step)
    deficit = max(0, target - next)
    return next
  }

  mutating func reset() { deficit = 0 }
}
