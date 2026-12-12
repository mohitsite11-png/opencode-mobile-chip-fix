import SwiftUI
import UIKit

/// The one Reduce Motion translation (`docs/motion.md`). Every role's timing
/// becomes `Motion.reduced` (a short ease-in-out cross-fade) inside
/// `MotionRole`; these helpers drop what a pose would move: travel, scale,
/// rotation and blur. Direct manipulation still follows the finger.
nonisolated enum MotionReduce {
  /// For UIKit and plain objects: the system setting, or the lab's
  /// `-lab-reduce-motion` in DEBUG UI tests. SwiftUI views read
  /// `@Environment(\.accessibilityReduceMotion)` instead.
  @MainActor static var isEnabled: Bool {
    #if DEBUG
    if OpenCodeLab.reducesMotion { return true }
    #endif
    return UIAccessibility.isReduceMotionEnabled
  }

  /// No travel: `0` under Reduce Motion.
  static func offset(_ value: CGFloat, reduceMotion: Bool) -> CGFloat {
    reduceMotion ? 0 : value
  }

  static func offset(_ value: CGSize, reduceMotion: Bool) -> CGSize {
    reduceMotion ? .zero : value
  }

  /// No scale: `1` under Reduce Motion.
  static func scale(_ value: CGFloat, reduceMotion: Bool) -> CGFloat {
    reduceMotion ? 1 : value
  }

  /// No blur: `0` under Reduce Motion.
  static func blur(_ value: CGFloat, reduceMotion: Bool) -> CGFloat {
    reduceMotion ? 0 : value
  }

  /// No rotation: zero under Reduce Motion.
  static func rotation(_ value: Angle, reduceMotion: Bool) -> Angle {
    reduceMotion ? .zero : value
  }
}

/// Where a view sits while it's hidden or on its way: opacity, scale, blur
/// and travel, from the role's tunables. `identity` is at rest.
nonisolated struct MotionPose: Equatable, Sendable {
  var opacity: Double = 1
  var scale: CGFloat = 1
  var blur: CGFloat = 0
  var offset: CGSize = .zero

  static let identity = MotionPose()

  /// Arriving small: `microIn`'s start (scale 0.85, subtle blur, clear).
  static var microIn: MotionPose {
    MotionPose(opacity: 0, scale: Motion.microInScale.value, blur: Motion.blurSubtle.value)
  }

  /// Leaving, and a swap's either side: half the travel of an entrance
  /// (scale 0.96, subtle blur, clear).
  static var swap: MotionPose {
    MotionPose(opacity: 0, scale: Motion.swapScale.value, blur: Motion.blurSubtle.value)
  }

  /// A label or number rolling `distance` points (negative is up) while it swaps.
  static func roll(_ distance: CGFloat) -> MotionPose {
    MotionPose(opacity: 0, scale: Motion.swapScale.value, blur: Motion.blurSubtle.value, offset: CGSize(width: 0, height: distance))
  }

  /// How something on `role` looks before it arrives.
  static func entering(_ role: MotionRole) -> MotionPose {
    switch role {
    case .microIn, .press: .microIn
    default: .swap
    }
  }

  /// How something on `role` looks once it has left.
  static func leaving(_ role: MotionRole) -> MotionPose { .swap }

  /// Opacity only under Reduce Motion.
  func reduced(_ reduceMotion: Bool) -> MotionPose {
    reduceMotion ? MotionPose(opacity: opacity) : self
  }

  /// Every channel `fraction` of the way from `identity` to this pose.
  func scaled(by fraction: CGFloat) -> MotionPose {
    MotionPose(
      opacity: 1 - (1 - opacity) * Double(fraction),
      scale: 1 - (1 - scale) * fraction,
      blur: blur * fraction,
      offset: CGSize(width: offset.width * fraction, height: offset.height * fraction)
    )
  }
}

/// Draws a `MotionPose` (its blur is 0 at rest).
struct MotionPoseModifier: ViewModifier {
  let pose: MotionPose

  func body(content: Content) -> some View {
    content
      .blur(radius: pose.blur)
      .scaleEffect(pose.scale)
      .offset(pose.offset)
      .opacity(pose.opacity)
  }
}

extension View {
  /// Draws `pose`, or only its opacity under Reduce Motion.
  func motionPose(_ pose: MotionPose, reduceMotion: Bool) -> some View {
    modifier(MotionPoseModifier(pose: pose.reduced(reduceMotion)))
  }
}
