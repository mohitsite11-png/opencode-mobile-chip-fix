import UIKit

/// The row a drag lifts, drawn by the drawer itself (OC-600). UIKit's drag
/// platter is drawn out of process: nothing in the app can measure it,
/// keep it above the drawer's header or spring it from the finger's
/// velocity, and it trailed the finger and stopped short of the header.
/// The system platter stays invisible while this window-level view sits
/// above every part of the drawer, centred each frame on the finger plus
/// where the row was grabbed. The drag session still carries the drop and
/// an iPad drag out to a new window.
@MainActor
final class DrawerLiftedRow {
  let id: String
  let view: DrawerLiftedRowView
  /// The row's centre minus where the finger first touched it, in window
  /// points: the row rides the finger at this offset.
  let grab: CGPoint
  private(set) var isLanding = false
  /// Runs once the row has landed in its slot.
  var onLanded: (() -> Void)?
  private var x: SpringSolver
  private var y: SpringSolver
  private var lift: SpringSolver
  private var samples: [(time: CFTimeInterval, point: CGPoint)] = []
  private let reducedMotion: Bool

  init(id: String, image: UIImage, raised: Bool, frame: CGRect, finger: CGPoint, grab: CGPoint, window: UIWindow, reducedMotion: Bool) {
    self.id = id
    self.reducedMotion = reducedMotion
    self.grab = grab
    // UIKit begins the drag only once the finger has moved, far after the
    // context menu, and its platter has already followed the finger: the
    // row takes over where the platter is, on the finger, so the hand-over
    // never shows.
    let center = CGPoint(x: finger.x + grab.x, y: finger.y + grab.y)
    view = DrawerLiftedRowView(image: image, raised: raised)
    view.bounds = CGRect(origin: .zero, size: frame.size)
    view.center = center
    x = SpringSolver(.release, value: center.x)
    y = SpringSolver(.release, value: center.y)
    // It lifts out on `Motion.microIn`; under Reduce Motion it's lifted at
    // once, as the system's platter it takes over from is.
    lift = reducedMotion
      ? SpringSolver(.microIn, value: 1, target: 1)
      : SpringSolver(.microIn, value: 0, target: 1, positionEpsilon: 0.002, velocityEpsilon: 0.02)
    window.addSubview(view)
    view.apply(lift: lift.value)
  }

  /// The finger moved: the row goes exactly there, no spring.
  func follow(_ finger: CGPoint, at time: CFTimeInterval) {
    guard !isLanding else { return }
    let center = CGPoint(x: finger.x + grab.x, y: finger.y + grab.y)
    if view.center != center { view.center = center }
    x.value = center.x
    y.value = center.y
    samples.append((time, finger))
    samples.removeAll { time - $0.time > 0.1 }
  }

  /// The finger let go: the row springs from where it is, at the finger's
  /// speed, into `target` (window points), on `Motion.release`, and settles
  /// down on `microOut`.
  func beginLanding(toward target: CGPoint) {
    guard !isLanding else { return }
    isLanding = true
    let velocity = releaseVelocity
    x = SpringSolver(.release, value: view.center.x, velocity: velocity.dx, target: target.x, reduceMotion: reducedMotion, positionEpsilon: 0.3, velocityEpsilon: 12)
    y = SpringSolver(.release, value: view.center.y, velocity: velocity.dy, target: target.y, reduceMotion: reducedMotion, positionEpsilon: 0.3, velocityEpsilon: 12)
    lift.retarget(to: 0, role: .microIn, .exit, reduceMotion: reducedMotion)
  }

  /// One display frame. While landing, `target` is the slot's live place
  /// (rows are still moving); returns `true` once the row is in it.
  func step(dt: CGFloat, target: CGPoint?) -> Bool {
    lift.step(dt: dt)
    view.apply(lift: lift.value)
    guard isLanding else { return false }
    if let target {
      x.retarget(to: target.x)
      y.retarget(to: target.y)
    }
    x.step(dt: dt)
    y.step(dt: dt)
    view.center = CGPoint(x: x.value, y: y.value)
    return x.isSettled && y.isSettled
  }

  func remove() {
    view.removeFromSuperview()
  }

  /// The finger's speed over its last 100 ms, points per second.
  private var releaseVelocity: CGVector {
    guard let first = samples.first, let last = samples.last, last.time - first.time > 0.008 else { return .zero }
    let dt = last.time - first.time
    let limit: CGFloat = 4000
    return CGVector(
      dx: min(max((last.point.x - first.point.x) / dt, -limit), limit),
      dy: min(max((last.point.y - first.point.y) / dt, -limit), limit)
    )
  }
}

/// A lifted row's frozen bitmap over its raised surface, with the lift's
/// grow and shadow.
final class DrawerLiftedRowView: UIView {
  let row: DrawerLiftView

  init(image: UIImage, raised: Bool) {
    row = DrawerLiftView(image: image, raised: raised)
    super.init(frame: CGRect(origin: .zero, size: image.size))
    isUserInteractionEnabled = false
    row.frame = bounds
    row.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    addSubview(row)
    layer.shadowColor = UIColor.black.cgColor
    layer.shadowOpacity = 0
    if DrawerPinDrag.isTraced {
      isAccessibilityElement = true
      accessibilityIdentifier = "drawer-lifted-row"
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: DrawerMetrics.rowCornerRadius).cgPath
  }

  /// 0 at rest in the list, 1 fully lifted.
  func apply(lift: CGFloat) {
    let scale = 1 + (DrawerTunables.pinLiftScale.value - 1) * lift
    transform = CGAffineTransform(scaleX: scale, y: scale)
    layer.shadowOpacity = Float(max(lift, 0) * DrawerTunables.pinLiftShadow.value)
    let offset = CGSize(width: 0, height: DrawerTunables.pinLiftShadowY.value)
    if layer.shadowOffset != offset { layer.shadowOffset = offset }
    let radius = DrawerTunables.pinLiftShadowRadius.value
    if layer.shadowRadius != radius { layer.shadowRadius = radius }
  }
}
