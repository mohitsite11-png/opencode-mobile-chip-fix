import QuartzCore
import SwiftUI
import UIKit

/// Space held under the finger draining toward nothing on the keyboard's
/// critically damped spring (`BottomSpring.jumpOmega`), keeping its speed
/// when more is held on the way.
/// The keyboard's move of the content: the bottom obstruction (composer and
/// keyboard) from where it was drawn to where it will rest, and the shift
/// the keyboard's animation adds to the list's offset meanwhile.
@MainActor
struct KeyboardMove {
  var from: CGFloat
  var to: CGFloat
  var curve: KeyboardCurve
  var generation: Int
  /// Rising: the list stays laid out where it was and the animation alone
  /// moves it (`shift`, from 0) until it lands there. Falling: the list is
  /// already where it lands and the animation brings it from `shiftFrom`.
  var landsOnArrival: Bool
  /// The obstruction written into the inset meanwhile.
  var writes: CGFloat
  var shift: CGFloat
  var shiftFrom: CGFloat
  /// Composer shifts and obstruction changes added after the keyboard move
  /// began, each evaluated on its own clock (`start`).
  var extraShifts: [(start: CFTimeInterval, delta: CGFloat)] = []
  var extraObstructions: [(start: CFTimeInterval, delta: CGFloat)] = []
  /// A following reader lands on the live end.
  var follows: Bool

  var totalShift: CGFloat {
    shift + extraShifts.reduce(0) { $0 + $1.delta }
  }

  var totalShiftFrom: CGFloat {
    shiftFrom + extraShifts.reduce(0) { $0 + $1.delta }
  }

  func drawnObstruction(at time: CFTimeInterval) -> CGFloat {
    let base = from + (to - from) * curve.progress(at: time)
    let extra = extraObstructions.reduce(CGFloat(0)) { sum, item in
      sum + item.delta * curve.progress(elapsed: time - item.start)
    }
    return base + extra
  }

  /// What the animation adds to the offset at `time`.
  func drawnShift(at time: CFTimeInterval) -> CGFloat {
    let progress = curve.progress(at: time)
    let base = landsOnArrival ? shift * progress : shiftFrom * (1 - progress)
    let extra = extraShifts.reduce(CGFloat(0)) { sum, item in
      let p = curve.progress(elapsed: time - item.start)
      return sum + (landsOnArrival ? item.delta * p : item.delta * (1 - p))
    }
    return base + extra
  }
}

/// The keyboard's own animation curve. The keyboard notification's duration
/// and curve (UIKit's private keyboard curve included) drive a view
/// animation on a probe view; the animation UIKit builds for it is copied
/// onto the content (`animation(keyPath:from:to:)`) and evaluated where the
/// list needs to know where things are drawn (`progress(at:)`).
@MainActor
struct KeyboardCurve {
  private weak var probe: UIView?
  private let key: String?
  private let start: CFTimeInterval
  let duration: CFTimeInterval
  private let animation: CAAnimation?

  init(probe: UIView, duration: TimeInterval, curve: Int) {
    probe.layer.removeAllAnimations()
    UIView.performWithoutAnimation { probe.center.x = 0 }
    UIView.animate(
      withDuration: duration, delay: 0,
      options: [UIView.AnimationOptions(rawValue: UInt(curve) << 16), .allowUserInteraction]
    ) { probe.center.x = 1 }
    self.probe = probe
    start = AnimationTimeScale.shared.now()
    self.duration = duration
    key = probe.layer.animationKeys()?.first
    animation = key.flatMap { probe.layer.animation(forKey: $0) }
  }

  /// The keyboard's animation of `keyPath` on `layer`, additive, from `from`
  /// to `to`: begun with the keyboard's (at this transaction's commit, or
  /// when it was committed), so both are drawn at the same point of the
  /// same curve in every frame.
  func animation(keyPath: String, from: CGFloat, to: CGFloat, on layer: CALayer, commitsNow: Bool = false) -> CAAnimation? {
    guard let copy = animation?.copy() as? CABasicAnimation else { return nil }
    copy.keyPath = keyPath
    copy.fromValue = NSNumber(value: Double(from))
    copy.toValue = NSNumber(value: Double(to))
    copy.isAdditive = true
    copy.fillMode = .both
    copy.isRemovedOnCompletion = false
    copy.delegate = nil
    if !commitsNow, let key, let probe, let committed = probe.layer.animation(forKey: key), committed.beginTime > 0 {
      copy.beginTime = layer.convertTime(committed.beginTime, from: probe.layer)
    } else {
      copy.beginTime = 0
    }
    return copy
  }

  var description: String {
    switch animation {
    case let spring as CASpringAnimation:
      "spring mass=\(spring.mass) stiffness=\(spring.stiffness) damping=\(spring.damping) v0=\(spring.initialVelocity) duration=\(spring.duration) speed=\(spring.speed)"
    case let basic as CABasicAnimation:
      "basic \(basic.timingFunction.map { "\($0)" } ?? "linear") duration=\(basic.duration)"
    default:
      "none"
    }
  }

  /// Exact `(omega, zeta)` of UIKit's keyboard `CASpringAnimation` when present,
  /// so `SpringSolver`-driven surfaces step in lockstep with the keyboard.
  var springParameters: (omega: CGFloat, zeta: CGFloat)? {
    guard let spring = animation as? CASpringAnimation,
          spring.stiffness > 0, spring.mass > 0 else { return nil }
    let mass = max(CGFloat(spring.mass), 0.0001)
    let stiffness = CGFloat(spring.stiffness)
    let damping = CGFloat(spring.damping)
    let speed = CGFloat(max(spring.speed, 0.01))
    let omega = (stiffness / mass).squareRoot() * speed
    let zeta = min(1, damping / (2 * (stiffness * mass).squareRoot()))
    return (max(omega, 1), max(zeta, 0.05))
  }

  /// The SwiftUI `Animation` matching the `CAAnimation` UIKit built for the
  /// keyboard, so SwiftUI's composer height changes commit on the identical curve.
  var swiftUIAnimation: Animation {
    switch animation {
    case let spring as CASpringAnimation:
      return .interpolatingSpring(
        mass: Double(spring.mass),
        stiffness: Double(spring.stiffness),
        damping: Double(spring.damping),
        initialVelocity: Double(spring.initialVelocity)
      ).speed(Double(spring.speed))
    case let basic as CABasicAnimation:
      let function = basic.timingFunction ?? CAMediaTimingFunction(name: .default)
      var p1: [Float] = [0, 0], p2: [Float] = [0, 0]
      function.getControlPoint(at: 1, values: &p1)
      function.getControlPoint(at: 2, values: &p2)
      return .timingCurve(
        Double(p1[0]), Double(p1[1]), Double(p2[0]), Double(p2[1]),
        duration: duration / Double(max(basic.speed, 0.001))
      )
    default:
      return .easeInOut(duration: duration)
    }
  }

  /// From 0 (where the keyboard was) to 1 (where it rests), at `time`.
  func progress(at time: CFTimeInterval) -> CGFloat {
    let elapsed = time - start
    guard duration > 0, elapsed < duration else { return 1 }
    guard elapsed > 0 else { return 0 }
    if let key, let probe, probe.layer.animation(forKey: key) != nil,
       let drawn = probe.layer.presentation()?.position.x {
      return min(max(drawn, 0), 1)
    }
    return progress(elapsed: elapsed)
  }

  func progress(elapsed: CFTimeInterval) -> CGFloat {
    guard duration > 0, elapsed < duration else { return 1 }
    guard elapsed > 0 else { return 0 }
    switch animation {
    case let spring as CASpringAnimation:
      return CGFloat(Self.spring(spring, at: elapsed))
    case let basic as CABasicAnimation:
      let function = basic.timingFunction ?? CAMediaTimingFunction(name: .default)
      return CGFloat(Self.bezier(function, at: elapsed / duration))
    default:
      return CGFloat(Self.bezier(CAMediaTimingFunction(name: .easeInEaseOut), at: elapsed / duration))
    }
  }

  /// A damped spring from 0 to 1, as Core Animation solves it (Core Animation
  /// clamps damping at critical damping `zeta <= 1`).
  static func spring(_ spring: CASpringAnimation, at time: Double) -> Double {
    let mass = max(Double(spring.mass), 0.0001)
    let stiffness = Double(spring.stiffness)
    let damping = Double(spring.damping)
    let omega = (stiffness / mass).squareRoot()
    let zeta = min(1, damping / (2 * (stiffness * mass).squareRoot()))
    // Displacement from the target, starting at 1 and moving toward it.
    let x0 = 1.0
    let v0 = -Double(spring.initialVelocity)
    let x: Double
    if zeta < 1 {
      let omegaD = omega * (1 - zeta * zeta).squareRoot()
      x = exp(-zeta * omega * time) * (x0 * cos(omegaD * time) + (v0 + zeta * omega * x0) / omegaD * sin(omegaD * time))
    } else {
      x = exp(-omega * time) * (x0 + (v0 + omega * x0) * time)
    }
    return 1 - x
  }

  /// A timing function's value at `fraction` of its duration.
  static func bezier(_ function: CAMediaTimingFunction, at fraction: Double) -> Double {
    var p1: [Float] = [0, 0], p2: [Float] = [0, 0]
    function.getControlPoint(at: 1, values: &p1)
    function.getControlPoint(at: 2, values: &p2)
    let (x1, y1, x2, y2) = (Double(p1[0]), Double(p1[1]), Double(p2[0]), Double(p2[1]))
    func curve(_ t: Double, _ a: Double, _ b: Double) -> Double {
      3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t
    }
    let target = min(max(fraction, 0), 1)
    var low = 0.0, high = 1.0, t = target
    for _ in 0..<32 {
      let x = curve(t, x1, x2)
      if abs(x - target) < 1e-6 { break }
      if x < target { low = t } else { high = t }
      t = (low + high) / 2
    }
    return curve(t, y1, y2)
  }
}

/// The docked keyboard's last frame on screen, for a list that appears
/// while the keyboard is already up, and the SwiftUI animation matching
/// UIKit's keyboard curve.
@MainActor
enum DockedKeyboard {
  private(set) static var frameInScreen: CGRect?
  static var animation: Animation = .interpolatingSpring(mass: 1.0, stiffness: 555.0265, damping: 47.118, initialVelocity: 0)
  private static var observer: NSObjectProtocol?

  static var focusAnimation: Animation? {
#if DEBUG
    if OpenCodeLab.reducesMotion { return nil }
#endif
    guard !UIAccessibility.isReduceMotionEnabled, !DrawerKeyboardHold.excludesKeyboard else { return nil }
    return animation
  }

  /// How much less of `window` a docked keyboard covers after a change UIKit
  /// doesn't animate (a menu hiding the predictive bar, and showing it
  /// again): the keys snap, and the composer and the list glide there
  /// instead (`ComposerKeyboardStep`). Nil for animated changes, shows and
  /// hides, and for a window the keyboard doesn't cover (Stage Manager), whose
  /// safe area doesn't change.
  static func unanimatedStep(_ notification: Notification, in window: UIWindow?) -> CGFloat? {
    guard focusAnimation != nil, UIApplication.shared.applicationState == .active,
          let window, let info = notification.userInfo,
          (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0) <= 0,
          let begin = info[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect,
          let end = info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
    else { return nil }
    let screen = window.screen.coordinateSpace
    return unanimatedStep(
      from: begin, to: end, over: window.convert(window.bounds, to: screen), screenMaxY: screen.bounds.maxY
    )
  }

  /// `unanimatedStep`'s geometry, all in screen points: what the keyboard
  /// covers of `window` before less what it covers after.
  nonisolated static func unanimatedStep(from begin: CGRect, to end: CGRect, over window: CGRect, screenMaxY: CGFloat) -> CGFloat? {
    guard begin.height > 0, end.height > 0, abs(begin.maxY - end.maxY) < 1, abs(begin.width - end.width) < 1,
          end.maxY >= screenMaxY - 1 else { return nil }
    func covered(_ keyboard: CGRect) -> CGFloat {
      let overlap = keyboard.intersection(window)
      return overlap.isNull ? 0 : overlap.height
    }
    let step = covered(begin) - covered(end)
    return abs(step) > 0.5 && abs(step) <= 80 ? step : nil
  }

  static func observe() {
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(
      forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
    ) { notification in
      let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
      MainActor.assumeIsolated {
        frameInScreen = DrawerKeyboardHold.excludesKeyboard ? nil : frame
      }
    }
  }
}
