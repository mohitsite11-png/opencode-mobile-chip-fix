import Foundation

/// What the call is doing, as the orb shows it.
nonisolated enum FloatingCallMood: String, Equatable, Sendable {
  case connecting, live, thinking, needsInput, ended
}

/// Playground scenes: they stand in for the call's voices and state.
nonisolated enum FloatingCallScene: String, CaseIterable, Sendable {
  case idle, listening, agentSpeaking, bothSpeaking, thinking, needsInput
}

/// The call button's spin (Lift and Spin Up, D-144), in closed form: the
/// phone glyph starts it on the press, it carries on while the call
/// connects and dies away on connect. Hanging up winds it down onto an
/// upright glyph. Radians and `AnimationTimeScale` seconds; the glyph is
/// upright at whole turns.
nonisolated struct LivingOrbSpin: Equatable, Sendable {
  enum Mode: Equatable, Sendable {
    /// The speed eases toward `rate` (rad/s) with time constant `tau`.
    case ramp(rate: Double, tau: Double)
    /// Critically damped onto `angle`, never turning back.
    case settle(angle: Double, omega: Double)
  }

  var time: Double
  var angle = 0.0
  var rate = 0.0
  var mode = Mode.ramp(rate: 0, tau: 1)

  func sample(at t: Double) -> (angle: Double, rate: Double) {
    let dt = max(0, t - time)
    switch mode {
    case let .ramp(target, tau):
      let tau = max(0.01, tau), fall = exp(-dt / tau)
      return (angle + target * dt + (rate - target) * tau * (1 - fall), target + (rate - target) * fall)
    case let .settle(goal, omega):
      let x = angle - goal, c = rate + omega * x, e = exp(-omega * dt)
      return (goal + (x + c * dt) * e, (c - omega * (x + c * dt)) * e)
    }
  }

  /// From where it is at `t`, its speed easing toward `rate`.
  func ramping(to rate: Double, tau: Double, at t: Double) -> LivingOrbSpin {
    let now = sample(at: t)
    return LivingOrbSpin(time: t, angle: now.angle, rate: now.rate, mode: .ramp(rate: rate, tau: tau))
  }

  /// From where it is at `t`, onto the next upright angle: spinning, the
  /// first one a critically damped spring at `omega` can stop on without
  /// passing it (it needs `rate / omega`), so it spins down; nearly still,
  /// at least `turn` on, so it turns into place. An upright further on than
  /// the spin would coast to pulls it forward, by no more than
  /// `acceleration` (rad/s²) so it never whips: the spring slows to suit.
  func settling(omega: Double, turn: Double, acceleration: Double = 600, at t: Double) -> LivingOrbSpin {
    let now = sample(at: t)
    let rate = max(0, now.rate)
    let ahead = now.angle + max(rate > 1 ? 0 : turn, rate / omega, 1e-6)
    let goal = (ahead / (2 * .pi)).rounded(.up) * 2 * .pi
    // Critically damped from `distance` behind at `rate`, it starts
    // speeding up at ω(ω·distance − 2·rate).
    let distance = goal - now.angle
    let gentle = (rate + (rate * rate + distance * acceleration).squareRoot()) / distance
    return LivingOrbSpin(time: t, angle: now.angle, rate: now.rate, mode: .settle(angle: goal, omega: min(omega, gentle)))
  }

  /// Settling, it's upright and still to well under a point at the glyph's edge.
  func isSettled(at t: Double) -> Bool {
    guard case let .settle(goal, _) = mode else { return false }
    let now = sample(at: t)
    return abs(now.angle - goal) < 0.005 && abs(now.rate) < 0.05
  }
}
