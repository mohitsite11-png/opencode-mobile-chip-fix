import SwiftUI

// Floaty (D-147 option 3): the resting orb's place, what a touch on it was,
// the space it may rest in, and its drift after a throw.

/// Where the orb's centre rests: nil `x` is the trailing side, nil `y`
/// just above the composer, following it as the keyboard raises it.
struct FloatingCallPlace: Equatable {
  var x: CGFloat?
  var y: CGFloat?
}

/// Where the orb may be on one screen: where its centre may rest (inside
/// the side keep-outs and safe areas, below the header, above the composer
/// and what stands on it), and how far past that a throw may carry it with
/// the whole orb still on screen.
struct FloatingCallRestArea: Equatable {
  var screen: CGSize
  var safeArea: EdgeInsets
  /// The top of the composer and what stands above it, once laid out.
  var composerTop: CGFloat?
  /// The resting orb's (or capsule's) size.
  var size: CGSize
  /// The top of a keyboard the composer doesn't ride (the drawer's search,
  /// a sheet's field), in this screen's coordinates: the orb rests above it.
  var keyboardTop: CGFloat? = nil

  /// The bottom of the space the orb may rest in.
  var bottom: CGFloat {
    let composer = composerTop ?? (screen.height - 34 - ComposerTunables.barHeight.value)
    return keyboardTop.map { min(composer, $0) } ?? composer
  }

  var bounds: CGRect {
    let inset = FloatingCallTunables.sideInset.value
    let minX = max(inset, safeArea.leading) + size.width / 2
    let maxX = screen.width - max(inset, safeArea.trailing) - size.width / 2
    let minY = max(FloatingCallTunables.topLimit.value, safeArea.top) + size.height / 2
    let maxY = bottom - FloatingCallTunables.composerGap.value - size.height / 2
    return CGRect(x: minX, y: min(minY, maxY), width: max(0, maxX - minX), height: max(0, maxY - minY))
  }

  /// How far a session raises its transcript's end so the orb resting at
  /// `orb` covers none of it: from the orb's top down to the composer's
  /// (`size + composerGap` at its rest). None when the orb stands beside
  /// the composer's column (an iPad's wide pane) or well up over the
  /// transcript, dragged there, where it rests over the text by choice.
  static func clearance(orb: CGRect, composer: CGRect, gap: CGFloat) -> CGFloat {
    guard orb.width > 0, composer.width > 0,
      orb.maxX > composer.minX, orb.minX < composer.maxX,
      orb.maxY > composer.minY - gap - orb.height else { return 0 }
    return max(0, composer.minY - orb.minY)
  }

  var reach: CGRect {
    let over = FloatingCallTunables.overshoot.value
    let screenArea = CGRect(origin: .zero, size: screen).insetBy(dx: size.width / 2, dy: size.height / 2)
    return bounds.insetBy(dx: -over, dy: -over).intersection(screenArea)
  }

  func frame(at place: FloatingCallPlace) -> CGRect {
    let area = bounds
    let x = FloatingCallDrift.clamp(place.x ?? area.maxX, area.minX, area.maxX)
    let y = FloatingCallDrift.clamp(place.y ?? area.maxY, area.minY, area.maxY)
    return frame(centeredAt: CGPoint(x: x, y: y))
  }

  func frame(centeredAt point: CGPoint) -> CGRect {
    CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
  }
}

/// The floating call's screen, safe area and resting size, for working out
/// where its orb rests from outside its window.
struct FloatingCallOrbLayout: Equatable {
  var screen: CGSize
  var safeArea: EdgeInsets
  var size: CGSize
}

/// The floating call's screen and safe area as last laid out. A drift or a
/// lift outlives the layout pass that started it, so it reads its bounds
/// here every frame: a rotation or resize mid-flight moves them along.
@MainActor
final class FloatingCallLayout {
  var screen: CGSize
  var safeArea: EdgeInsets
  /// The scene's keyboard top, while one is up (`FloatingCallRestArea.keyboardTop`).
  var keyboardTop: CGFloat?

  init(screen: CGSize = .zero, safeArea: EdgeInsets = EdgeInsets()) {
    self.screen = screen
    self.safeArea = safeArea
  }
}

/// What a touch on the resting orb was, judged when the finger lifts: the
/// orb is under the finger from touch-down, so a drag always moves it, and
/// only a tap expands it. A tap on an orb still drifting only catches it.
enum FloatingCallTouch: Equatable {
  case tap, caught, drag

  init(
    travel: CGFloat, duration: TimeInterval, wasMoving: Bool,
    slop: CGFloat = FloatingCallTunables.tapSlop.value, time: CGFloat = FloatingCallTunables.tapTime.value
  ) {
    guard travel < slop, duration <= TimeInterval(time) else { self = .drag; return }
    self = wasMoving ? .caught : .tap
  }
}

/// Floaty (D-147 option 3): the orb glides on with a throw's speed and
/// slows with friction; outside `bounds` (where its centre may rest) a soft
/// spring eases it back in, carrying the speed it has rather than stopping
/// hard. It rests where it slows. A hard throw runs on past the keep-out no
/// further than `reach` (the screen's edge): heading out, it's held to the
/// speed the soft spring can stop within what's left.
struct FloatingCallDrift: Equatable {
  var position: CGPoint
  var velocity: CGVector = .zero
  var friction = FloatingCallTunables.friction.value
  var edgeDuration = CGFloat(Motion.layout.curve().duration)
  var edgeBounce = CGFloat(Motion.layout.curve().bounce)

  var speed: CGFloat { hypot(velocity.dx, velocity.dy) }

  /// Advances `dt` seconds in small fixed steps; true once it rests inside `bounds`.
  mutating func step(_ dt: CGFloat, in bounds: CGRect, reach: CGRect? = nil) -> Bool {
    let reach = reach.map { $0.union(bounds) } ?? .infinite
    var left = dt
    while left > 1e-6 {
      let h = min(1 / 480, left)
      left -= h
      substep(h, in: bounds, reach: reach)
    }
    let inside = abs(position.x - Self.clamp(position.x, bounds.minX, bounds.maxX)) < 0.05
      && abs(position.y - Self.clamp(position.y, bounds.minY, bounds.maxY)) < 0.05
    guard speed < 1.5, inside else { return false }
    velocity = .zero
    position = CGPoint(x: Self.clamp(position.x, bounds.minX, bounds.maxX), y: Self.clamp(position.y, bounds.minY, bounds.maxY))
    return true
  }

  private mutating func substep(_ dt: CGFloat, in bounds: CGRect, reach: CGRect) {
    let k = exp(-friction * dt)
    velocity.dx *= k
    velocity.dy *= k
    let omega = 2 * .pi / max(0.03, edgeDuration), zeta = 1 - edgeBounce
    let cx = Self.clamp(position.x, bounds.minX, bounds.maxX), cy = Self.clamp(position.y, bounds.minY, bounds.maxY)
    if cx != position.x { velocity.dx += (-omega * omega * (position.x - cx) - 2 * zeta * omega * velocity.dx) * dt }
    if cy != position.y { velocity.dy += (-omega * omega * (position.y - cy) - 2 * zeta * omega * velocity.dy) * dt }
    // A critically damped spring entering at v runs on v / (ω e) at most.
    let stoppable = omega * CGFloat(M_E)
    if velocity.dx < 0 { velocity.dx = max(velocity.dx, -max(0, position.x - reach.minX) * stoppable) }
    if velocity.dx > 0 { velocity.dx = min(velocity.dx, max(0, reach.maxX - position.x) * stoppable) }
    if velocity.dy < 0 { velocity.dy = max(velocity.dy, -max(0, position.y - reach.minY) * stoppable) }
    if velocity.dy > 0 { velocity.dy = min(velocity.dy, max(0, reach.maxY - position.y) * stoppable) }
    position.x += velocity.dx * dt
    position.y += velocity.dy * dt
  }

  static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }
}

/// The orb off its rest: held under a finger, or drifting after a throw.
/// A plain object stepping at the display's rate; it tells the surface where
/// the orb came to rest and lets go.
@MainActor
@Observable
final class FloatingCallFloatMotion {
  /// The orb's centre while it's held or drifting; nil at rest.
  private(set) var position: CGPoint?
  private(set) var isHeld = false
  @ObservationIgnored private var drift = FloatingCallDrift(position: .zero)
  @ObservationIgnored private var bounds: (@MainActor () -> (rest: CGRect, reach: CGRect))?
  @ObservationIgnored private var rested: (@MainActor (CGPoint) -> Void)?
  @ObservationIgnored private var link: MotionDisplayLink?

  /// How fast it drifts now, in points per second.
  var velocity: CGVector { position == nil || isHeld ? .zero : drift.velocity }

  /// A finger took it, at rest or mid-drift: it stops under the finger.
  func hold(at point: CGPoint) {
    link?.stop()
    drift.velocity = .zero
    drift.position = point
    isHeld = true
    setPosition(point)
  }

  func move(to point: CGPoint) {
    guard isHeld else { return }
    drift.position = point
    setPosition(point)
  }

  /// Let go with the throw's `velocity`: it drifts on until it rests inside
  /// `bounds` (read every frame, so a keyboard moving the composer moves the
  /// keep-out along), then `rested` places it there.
  func release(
    velocity: CGVector, bounds: @escaping @MainActor () -> (rest: CGRect, reach: CGRect),
    reduceMotion: Bool, rested: @escaping @MainActor (CGPoint) -> Void
  ) {
    guard isHeld else { return }
    isHeld = false
    self.bounds = bounds
    self.rested = rested
    drift = FloatingCallDrift(position: drift.position, velocity: velocity)
    if reduceMotion {
      // No travel: it rests where it was let go, inside the keep-outs.
      let area = bounds().rest
      settle(at: CGPoint(x: FloatingCallDrift.clamp(drift.position.x, area.minX, area.maxX), y: FloatingCallDrift.clamp(drift.position.y, area.minY, area.maxY)))
      return
    }
    if link == nil {
      link = MotionDisplayLink(surface: "floating-call-float") { [weak self] tick in
        self?.step(tick.dt) ?? .stop
      }
    }
    link?.start()
  }

  /// The screen changed under it (a rotation, a resize): drifting, it
  /// carries on from inside `area`, never from off the screen it's on now.
  func clamp(into area: CGRect) {
    guard position != nil, !isHeld, !area.isNull else { return }
    let point = CGPoint(
      x: FloatingCallDrift.clamp(drift.position.x, area.minX, area.maxX),
      y: FloatingCallDrift.clamp(drift.position.y, area.minY, area.maxY)
    )
    guard point != drift.position else { return }
    drift.position = point
    setPosition(point)
  }

  /// Stops it where it is now (a stage change, a hang-up, the screen going):
  /// where it was, or nil at rest.
  @discardableResult
  func stop() -> CGPoint? {
    link?.stop()
    let point = position
    isHeld = false
    rested = nil
    bounds = nil
    setPosition(nil)
    return point
  }

  func step(_ dt: CGFloat) -> MotionDisplayLink.Action {
    guard position != nil, !isHeld, let bounds else { return .stop }
    let area = bounds()
    let resting = drift.step(dt, in: area.rest, reach: area.reach)
    if resting {
      settle(at: drift.position)
      return .stop
    }
    setPosition(drift.position)
    return .continue
  }

  private func settle(at point: CGPoint) {
    let rested = rested
    self.rested = nil
    bounds = nil
    rested?(point)
    setPosition(nil)
  }

  private func setPosition(_ point: CGPoint?) {
    if position != point { position = point }
  }
}
