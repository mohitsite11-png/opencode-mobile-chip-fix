import CoreGraphics
import Foundation

/// One axis of an analytical spring, stepped in closed form for any frame
/// interval (`dt`) without numerical drift or overshoot instability.
///
/// The one spring in the app: the photo flights, the autocomplete's rows and
/// the morphs all step this.
/// Parameterized either in SwiftUI's `(duration, bounce)` vocabulary (or a
/// `TunableSpring`) or directly in `(omega, zeta)`. Moving `target` via
/// `retarget(to:preservingVelocity:)` keeps both position and velocity
/// $C^1$ continuous across mid-flight reversals.
nonisolated struct SpringSolver: Equatable, Sendable {
  struct Step: Equatable, Sendable {
    var value: CGFloat
    var velocity: CGFloat
    var isSettled: Bool
  }

  var value: CGFloat
  var velocity: CGFloat
  var target: CGFloat
  var omega: CGFloat
  var zeta: CGFloat
  var positionEpsilon: CGFloat
  var velocityEpsilon: CGFloat

  init(
    value: CGFloat = 0,
    velocity: CGFloat = 0,
    target: CGFloat? = nil,
    duration: Double,
    bounce: Double = 0,
    positionEpsilon: CGFloat = 0.25,
    velocityEpsilon: CGFloat = 4.0
  ) {
    let params = Self.parameters(duration: duration, bounce: bounce)
    self.value = value
    self.velocity = velocity
    self.target = target ?? value
    self.omega = params.omega
    self.zeta = params.zeta
    self.positionEpsilon = positionEpsilon
    self.velocityEpsilon = velocityEpsilon
  }

  init(
    _ spring: TunableSpring,
    value: CGFloat = 0,
    velocity: CGFloat = 0,
    target: CGFloat? = nil,
    positionEpsilon: CGFloat = 0.25,
    velocityEpsilon: CGFloat = 4.0
  ) {
    self.init(
      value: value,
      velocity: velocity,
      target: target,
      duration: spring.duration.value,
      bounce: spring.bounce.value,
      positionEpsilon: positionEpsilon,
      velocityEpsilon: velocityEpsilon
    )
  }

  init(
    omega: CGFloat,
    zeta: CGFloat = 1,
    value: CGFloat = 0,
    velocity: CGFloat = 0,
    target: CGFloat? = nil,
    positionEpsilon: CGFloat = 0.25,
    velocityEpsilon: CGFloat = 4.0
  ) {
    self.value = value
    self.velocity = velocity
    self.target = target ?? value
    self.omega = max(omega, 0.01)
    self.zeta = max(zeta, 0.01)
    self.positionEpsilon = positionEpsilon
    self.velocityEpsilon = velocityEpsilon
  }

  /// SwiftUI's `Spring(duration:bounce:)` mapping:
  /// $\omega = 2\pi / \text{duration}$, $\zeta = 1 - \text{bounce}$
  /// (or $1 / (1 + \text{bounce})$ for negative bounce).
  static func parameters(duration: Double, bounce: Double) -> (omega: CGFloat, zeta: CGFloat) {
    let omega = 2 * .pi / max(duration, 0.01)
    let zeta = bounce >= 0 ? 1 - bounce : 1 / (1 + bounce)
    return (CGFloat(omega), CGFloat(max(zeta, 0.01)))
  }

  var isSettled: Bool {
    abs(value - target) <= positionEpsilon && abs(velocity) <= velocityEpsilon
  }

  /// Retargets the spring while preserving its current in-flight velocity
  /// (or seeding a gesture velocity when provided).
  mutating func retarget(
    to newTarget: CGFloat,
    preservingVelocity newVelocity: CGFloat? = nil,
    duration: Double? = nil,
    bounce: Double? = nil
  ) {
    target = newTarget
    if let newVelocity {
      velocity = newVelocity
    }
    if let duration {
      let params = Self.parameters(duration: duration, bounce: bounce ?? 0)
      omega = params.omega
      zeta = params.zeta
    }
  }

  /// Retargets the spring using a `TunableSpring`'s current `(duration, bounce)`.
  mutating func retarget(
    to newTarget: CGFloat,
    spring: TunableSpring,
    preservingVelocity newVelocity: CGFloat? = nil
  ) {
    retarget(
      to: newTarget,
      preservingVelocity: newVelocity,
      duration: spring.duration.value,
      bounce: spring.bounce.value
    )
  }

  /// Steps the spring forward by `dt` seconds toward `target`.
  @discardableResult
  mutating func step(dt: CGFloat, snapWhenSettled: Bool = true) -> Step {
    step(toward: target, omega: omega, zeta: zeta, dt: dt, snapWhenSettled: snapWhenSettled)
  }

  /// Steps the spring forward by `dt` seconds toward an explicit `target` and `(omega, zeta)`.
  @discardableResult
  mutating func step(
    toward target: CGFloat,
    omega: CGFloat,
    zeta: CGFloat,
    dt: CGFloat,
    snapWhenSettled: Bool = false
  ) -> Step {
    self.target = target
    self.omega = omega
    self.zeta = zeta
    let evaluated = Self.evaluate(
      from: value,
      to: target,
      initialVelocity: velocity,
      omega: omega,
      zeta: zeta,
      elapsed: dt
    )
    value = evaluated.value
    velocity = evaluated.velocity
    let settled = isSettled
    if snapWhenSettled, settled {
      value = target
      velocity = 0
    }
    return Step(value: value, velocity: velocity, isSettled: settled)
  }

  /// Closed-form analytical solution at `elapsed` seconds from `(from, initialVelocity)`
  /// toward `target` for critically damped ($\zeta = 1$), underdamped ($\zeta < 1$),
  /// and overdamped ($\zeta > 1$) springs.
  static func evaluate(
    from startValue: CGFloat,
    to target: CGFloat,
    initialVelocity v0: CGFloat = 0,
    omega: CGFloat,
    zeta: CGFloat = 1,
    elapsed dt: CGFloat
  ) -> (value: CGFloat, velocity: CGFloat) {
    guard dt > 0 else { return (startValue, v0) }
    let x0 = startValue - target
    if abs(zeta - 1) < 1e-4 {
      let decay = exp(-omega * dt)
      let a = v0 + omega * x0
      let nextValue = target + (x0 + a * dt) * decay
      let nextVelocity = (v0 - omega * a * dt) * decay
      return (nextValue, nextVelocity)
    } else if zeta < 1 {
      let wd = omega * sqrt(1 - zeta * zeta)
      let decay = exp(-zeta * omega * dt)
      let c = cos(wd * dt), s = sin(wd * dt)
      let nextValue = target + decay * (x0 * c + (v0 + zeta * omega * x0) / wd * s)
      let nextVelocity = decay * (v0 * c - (zeta * omega * v0 + omega * omega * x0) / wd * s)
      return (nextValue, nextVelocity)
    } else {
      let root = sqrt(zeta * zeta - 1)
      let r1 = -omega * (zeta - root), r2 = -omega * (zeta + root)
      let c1 = (v0 - r2 * x0) / (r1 - r2), c2 = x0 - c1
      let e1 = exp(r1 * dt), e2 = exp(r2 * dt)
      let nextValue = target + c1 * e1 + c2 * e2
      let nextVelocity = c1 * r1 * e1 + c2 * r2 * e2
      return (nextValue, nextVelocity)
    }
  }

  /// Double-precision closed-form evaluation parameterized by `(duration, bounce)`.
  static func evaluate(
    from startValue: Double,
    to target: Double,
    initialVelocity v0: Double = 0,
    duration: TimeInterval,
    bounce: Double = 0,
    elapsed dt: TimeInterval
  ) -> (value: Double, velocity: Double) {
    let params = parameters(duration: duration, bounce: bounce)
    let result = evaluate(
      from: CGFloat(startValue),
      to: CGFloat(target),
      initialVelocity: CGFloat(v0),
      omega: params.omega,
      zeta: params.zeta,
      elapsed: CGFloat(dt)
    )
    return (Double(result.value), Double(result.velocity))
  }
}
