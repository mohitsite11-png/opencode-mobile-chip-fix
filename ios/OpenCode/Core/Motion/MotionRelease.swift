import CoreGraphics

/// Letting go of a dragged surface (`Motion.release`): one rule for whether
/// it commits, and the velocity to hand the spring.
///
///     let commits = MotionRelease.shouldCommit(progress: drag / width, velocity: velocityX)
///     let target: CGFloat = commits ? width : 0
///     let v = MotionRelease.relativeVelocity(velocityX, from: drag, to: target)
///     withAnimation(Motion.release.animation(initialVelocity: v, reduceMotion: reduceMotion)) { drag = target }
nonisolated enum MotionRelease {
  /// How far along a slow release has to be to commit.
  static let commitProgress: CGFloat = 0.5

  /// Whether a release commits. A flick toward the commit side (at least
  /// `Motion.flickVelocity`) always does; a flick back never does, however
  /// far it got; otherwise it commits past halfway. `progress` is `0` at
  /// rest and `1` committed; `velocity` is points per second toward commit.
  static func shouldCommit(progress: CGFloat, velocity: CGFloat, flickVelocity: CGFloat = Motion.flickVelocity.value) -> Bool {
    if velocity >= flickVelocity { return true }
    if velocity <= -flickVelocity { return false }
    return progress >= commitProgress
  }

  /// `shouldCommit(progress:velocity:)` for a drag of `translation` points
  /// out of `distance` toward commit.
  static func shouldCommit(translation: CGFloat, velocity: CGFloat, distance: CGFloat, flickVelocity: CGFloat = Motion.flickVelocity.value) -> Bool {
    shouldCommit(progress: distance > 0 ? translation / distance : 0, velocity: velocity, flickVelocity: flickVelocity)
  }

  /// A velocity in points per second as SwiftUI's, UIKit's and Core
  /// Animation's springs take it: relative to the distance left to travel.
  static func relativeVelocity(_ velocity: CGFloat, from value: CGFloat, to target: CGFloat) -> CGFloat {
    let distance = target - value
    guard abs(distance) > 0.5 else { return 0 }
    return velocity / distance
  }
}

/// UIKit's rubber band, past an end of a dragged surface: the further it
/// goes, the less it moves, never more than `dimension`. It has an exact
/// inverse, so a surface caught mid-return resumes from where it's drawn,
/// and a slope, so a release hands the spring the speed it's drawn moving.
nonisolated struct MotionRubberBand: Equatable, Sendable {
  var dimension: CGFloat
  var coefficient: CGFloat

  init(dimension: CGFloat, coefficient: CGFloat = 0.55) {
    self.dimension = max(dimension, 1)
    self.coefficient = max(coefficient, 0.01)
  }

  /// How far `excess` points past an end draws.
  func stretch(_ excess: CGFloat) -> CGFloat {
    let magnitude = (1 - 1 / (abs(excess) * coefficient / dimension + 1)) * dimension
    return excess < 0 ? -magnitude : magnitude
  }

  /// The excess that draws `stretch`: `stretch(excess(forStretch: s)) == s`.
  func excess(forStretch stretch: CGFloat) -> CGFloat {
    let drawn = min(abs(stretch), dimension - 0.01)
    let magnitude = drawn * dimension / (coefficient * (dimension - drawn))
    return stretch < 0 ? -magnitude : magnitude
  }

  /// `d stretch / d excess` at `excess`: multiply a finger's velocity by it
  /// for the drawn velocity.
  func slope(at excess: CGFloat) -> CGFloat {
    let base = abs(excess) * coefficient / dimension + 1
    return coefficient / (base * base)
  }

  /// Where an unbounded `value` draws, banded past `bounds`.
  func band(_ value: CGFloat, in bounds: ClosedRange<CGFloat>) -> CGFloat {
    if value < bounds.lowerBound { return bounds.lowerBound + stretch(value - bounds.lowerBound) }
    if value > bounds.upperBound { return bounds.upperBound + stretch(value - bounds.upperBound) }
    return value
  }

  /// The unbounded value that draws `position`: `band(unband(p)) == p`.
  func unband(_ position: CGFloat, in bounds: ClosedRange<CGFloat>) -> CGFloat {
    if position < bounds.lowerBound { return bounds.lowerBound + excess(forStretch: position - bounds.lowerBound) }
    if position > bounds.upperBound { return bounds.upperBound + excess(forStretch: position - bounds.upperBound) }
    return position
  }
}

/// An object flying to a new home (`Motion.flight`): its centre travels on
/// the spring's progress while its width leads its height, so it reads as
/// one shape reshaping rather than a box being stretched. Played backwards it
/// retraces the same path (height leads on the way back).
nonisolated enum MotionFlightGeometry {
  /// The frame `progress` (`0` at `from`, `1` at `to`) of the way there.
  static func rect(from: CGRect, to: CGRect, progress: CGFloat, lead: CGFloat = Motion.widthLead.value) -> CGRect {
    let widthProgress = leading(progress, by: lead)
    let width = from.width + (to.width - from.width) * widthProgress
    let height = from.height + (to.height - from.height) * progress
    let midX = from.midX + (to.midX - from.midX) * progress
    let midY = from.midY + (to.midY - from.midY) * progress
    return CGRect(x: midX - width / 2, y: midY - height / 2, width: width, height: height)
  }

  /// `progress` on a quicker curve: `1 - (1 - p)^lead`, which starts `lead`
  /// times as fast and lands with it. Continuous past both ends.
  static func leading(_ progress: CGFloat, by lead: CGFloat) -> CGFloat {
    let lead = max(lead, 1)
    if progress <= 0 { return progress * lead }
    if progress >= 1 { return 1 }
    return 1 - pow(1 - progress, lead)
  }
}
