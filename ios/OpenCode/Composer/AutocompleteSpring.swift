import CoreGraphics
import Foundation

/// The autocomplete's springs, one axis each: the shared closed-form solver
/// (`SpringSolver`) with the autocomplete's own vocabulary — a target set by
/// `to(_:duration:bounce:lead:)`, where `lead` shortens the duration on the
/// axes that should arrive first. Keeping position and velocity across
/// retargets means interrupted opens, filter updates, and closes never jump.
nonisolated struct AutocompleteSpring: Equatable, Sendable {
  /// The drawn value.
  var x: CGFloat {
    get { solver.value }
    set { solver.value = newValue }
  }
  /// Its target.
  var t: CGFloat {
    get { solver.target }
    set { solver.target = newValue }
  }
  var duration: Double = 0.3
  var bounce: Double = 0
  var lead: CGFloat = 1
  private var solver: SpringSolver

  init(_ initial: CGFloat = 0) {
    // At rest; each `to` brings its role's duration and bounce.
    solver = SpringSolver(.layout, value: initial, target: initial)
  }

  mutating func to(_ target: CGFloat, duration: Double, bounce: Double, lead: CGFloat = 1) {
    self.t = target
    self.duration = duration
    self.bounce = bounce
    self.lead = lead
  }

  mutating func snap(_ value: CGFloat) {
    self.x = value
    self.t = value
    solver.velocity = 0
  }

  /// Within `eps` of its target, its speed within eight times that: a
  /// chip flight waits with a coarser `eps` than a panel settle.
  func isStill(eps: CGFloat = 0.002) -> Bool {
    abs(x - t) < eps && abs(solver.velocity) < eps * 8
  }

  mutating func step(dt: CGFloat) {
    let d = max(0.001, duration / Double(max(lead, 0.1)))
    if d <= 0.004 {
      x = t
      solver.velocity = 0
      return
    }
    let params = SpringSolver.parameters(duration: d, bounce: bounce)
    solver.step(toward: t, omega: params.omega, zeta: params.zeta, dt: dt)
  }
}
