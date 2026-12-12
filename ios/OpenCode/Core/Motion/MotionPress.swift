import SwiftUI
import UIKit

/// The one press for custom, non-glass cards, tiles, chips and rows: down on
/// `Motion.press` to `Motion.pressScale`, back on `microIn`. Under Reduce
/// Motion it dims instead of shrinking. Interactive system glass
/// (`openCodeGlass(interactive: true)`, `openCodeGlassCircle`, the primary and
/// secondary buttons) keeps Apple's own press: never put this on it.
nonisolated enum MotionPress {
  /// What a pressed control dims to under Reduce Motion.
  static let reducedOpacity: CGFloat = 0.72

  /// A UIKit cell's or view's press. It owns the view's `transform` (and,
  /// under Reduce Motion, its `alpha`).
  @MainActor static func apply(isPressed: Bool, to view: UIView, reduceMotion: Bool) {
    let scale = Motion.pressScale.value
    Motion.press.animate(isPressed ? .enter : .exit, reduceMotion: reduceMotion) {
      if reduceMotion {
        view.transform = .identity
        view.alpha = isPressed ? reducedOpacity : 1
      } else {
        view.transform = isPressed ? CGAffineTransform(scaleX: scale, y: scale) : .identity
      }
    }
  }
}

/// `MotionPress` as a SwiftUI button style (`.openCodePressStyle()`).
struct MotionPressButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.motionPressEffect(configuration.isPressed)
  }
}

private struct MotionPressEffect: ViewModifier {
  let isPressed: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .scaleEffect(isPressed && !reduceMotion ? Motion.pressScale.value : 1)
      .opacity(isPressed && reduceMotion ? MotionPress.reducedOpacity : 1)
      .animation(Motion.press.animation(isPressed ? .enter : .exit, reduceMotion: reduceMotion), value: isPressed)
  }
}

extension View {
  /// The shared press for a custom, non-glass button (see `MotionPress`).
  func openCodePressStyle() -> some View {
    buttonStyle(MotionPressButtonStyle())
  }

  /// The shared press for a view whose gesture tracks the finger itself.
  func motionPressEffect(_ isPressed: Bool) -> some View {
    modifier(MotionPressEffect(isPressed: isPressed))
  }
}
