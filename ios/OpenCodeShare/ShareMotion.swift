import SwiftUI

/// The share sheet's motion on the app's roles (`docs/motion.md`). `Motion`
/// doesn't compile in this extension (see `ShareComposition.Roles`), so these
/// build the same curves and poses from that copy of the roles' defaults.
/// Under Reduce Motion every role is `reduced`, and callers drop travel,
/// scale and blur.
enum ShareMotion {
  private typealias Roles = ShareComposition.Roles

  enum Phase {
    case enter, exit
  }

  /// `Motion.reduced`.
  static var reduced: Animation {
    .easeInOut(duration: Roles.reducedDuration)  // motion-allow: bare-system-curve -- the extension's copy of Motion.reduced
  }

  /// `Motion.layout`: a resize or reflow.
  static func layout(reduceMotion: Bool) -> Animation {
    reduceMotion ? reduced : animation(Roles.layout)
  }

  /// `Motion.microOut`: something small leaving.
  static func microOut(reduceMotion: Bool) -> Animation {
    reduceMotion ? reduced : animation(Roles.microOut)
  }

  /// `Motion.swap`: a state changing in place, out quicker than in.
  static func swap(_ phase: Phase, reduceMotion: Bool) -> Animation {
    guard !reduceMotion else { return reduced }
    // motion-allow: bare-system-curve -- the extension's copy of Motion.swap
    return .easeOut(duration: phase == .enter ? Roles.swapInDuration : Roles.swapOutDuration)
  }

  /// `Motion.press` going down: a quick ease out.
  static var pressDown: Animation {
    .easeOut(duration: Roles.pressDuration)  // motion-allow: bare-system-curve -- the extension's copy of Motion.press
  }

  /// `Motion.microIn`'s spring, which a press lets go on.
  static var microInSpring: Spring {
    Spring(duration: Roles.microIn.duration, bounce: Roles.microIn.bounce)  // motion-allow: raw-spring -- the extension's copy of Motion.microIn
  }

  /// A press letting go, on `microIn`.
  static var pressUp: Animation {
    .spring(microInSpring)  // motion-allow: raw-spring -- the extension's copy of Motion.microIn
  }

  /// One turn of a small spinner: half the ambient sweep.
  static var spinnerPeriod: Double { Roles.sweepPeriod / 2 }

  /// `AnyTransition.motionSwap`: the old one leaves on the frame the new one
  /// arrives, both through `swapScale` and a subtle blur; a cross-fade under
  /// Reduce Motion.
  static func swapTransition(reduceMotion: Bool) -> AnyTransition {
    guard !reduceMotion else { return AnyTransition.opacity.animation(reduced) }
    let pose = AnyTransition.modifier(active: SwapPose(isAway: true), identity: SwapPose(isAway: false))
    return .asymmetric(
      insertion: pose.animation(swap(.enter, reduceMotion: false)),
      removal: pose.animation(swap(.exit, reduceMotion: false))
    )
  }

  private static func animation(_ spring: Roles.RoleSpring) -> Animation {
    .spring(duration: spring.duration, bounce: spring.bounce)  // motion-allow: raw-spring -- the extension's copy of the roles
  }

  private struct SwapPose: ViewModifier {
    let isAway: Bool

    func body(content: Content) -> some View {
      content
        .blur(radius: isAway ? Roles.blurSubtle : 0)
        .scaleEffect(isAway ? Roles.swapScale : 1)
        .opacity(isAway ? 0 : 1) // tap-target: ok a transition's pose, drawn only while its view is inserted or removed
    }
  }

  /// `.openCodePressStyle()`: down on `press` to `pressScale`, back on
  /// `microIn`; under Reduce Motion it dims instead of shrinking.
  struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
      let pressed = configuration.isPressed
      configuration.label
        .scaleEffect(pressed && !reduceMotion ? Roles.pressScale : 1)
        .opacity(pressed && reduceMotion ? Roles.pressReducedOpacity : 1)
        .animation(reduceMotion ? reduced : pressed ? pressDown : pressUp, value: pressed)
    }
  }
}
