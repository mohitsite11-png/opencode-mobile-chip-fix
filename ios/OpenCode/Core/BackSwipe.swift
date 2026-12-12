import UIKit
import UIKit.UIGestureRecognizerSubclass

/// What every rightward "back" pan in the app shares: the drawer's pan on
/// the session, the back pan over a pushed subagent, and Settings' pan.
///
/// Two tiers:
/// - A touch that starts within `edgeWidth` of the leading edge is always
///   the back (or drawer) gesture. It beats horizontally scrolling content
///   and any hold: scroll views wait for it, and holds are cancelled once it
///   begins.
/// - Anywhere else, a rightward drag goes back only when nothing under the
///   finger claims it: content that can still scroll toward its leading
///   edge keeps its scroll, a control that tracks a drag (a slider, a
///   switch, the + menu, the held mic) keeps its touch, and a finger that
///   rested first (a text selection, the floating cursor, a pin's lift)
///   keeps doing what its hold began.
/// - A finger on a text selection's handle drags the handle, even at the
///   leading edge (`selectionHandleClaims`).
@MainActor
enum BackSwipeRules {
  /// How far from the leading edge a touch is always the back gesture.
  nonisolated static let edgeWidth: CGFloat = 28
  /// How long a finger can rest before its later sideways move belongs to
  /// whatever the hold started (UIKit's long press is 0.5 s).
  nonisolated static let holdThreshold: TimeInterval = 0.45
  /// Travel before the pan picks an axis.
  nonisolated static let decisionDistance: CGFloat = 8

  /// Whether `touch` began at the window's leading edge.
  static func startsAtLeadingEdge(_ touch: UITouch) -> Bool {
    guard let window = touch.window else { return false }
    let x = touch.location(in: window).x
    return window.effectiveUserInterfaceLayoutDirection == .rightToLeft
      ? x >= window.bounds.width - edgeWidth
      : x <= edgeWidth
  }

  struct ScrollerClaims: Equatable {
    /// A horizontal scroller under the finger can still move back toward its
    /// leading edge, so a rightward drag is its scroll.
    var rightward = false
    var leftward = false
  }

  /// What the horizontal scrollers between `hitView` and the window would do
  /// with a sideways drag.
  static func scrollerClaims(from hitView: UIView?) -> ScrollerClaims {
    var claims = ScrollerClaims()
    var candidate = hitView
    while let current = candidate {
      if let scroller = current as? UIScrollView,
         scroller.contentSize.width > scroller.bounds.width + 1 {
        if scroller.contentOffset.x > -scroller.adjustedContentInset.left + 0.5 {
          claims.rightward = true
        }
        let maximumOffset = scroller.contentSize.width - scroller.bounds.width + scroller.adjustedContentInset.right
        if scroller.contentOffset.x < maximumOffset - 0.5 {
          claims.leftward = true
        }
      }
      candidate = current.superview
    }
    return claims
  }

  /// A control that tracks a sideways drag of its own.
  static func controlClaims(_ hitView: UIView?) -> Bool {
    var candidate = hitView
    while let current = candidate {
      if current is UISlider || current is UISwitch { return true }
      candidate = current.superview
    }
    return false
  }

  /// How far around a selection handle's caret a touch takes the handle.
  nonisolated static let selectionHandleReach: CGFloat = 24

  /// Whether `touch` lands on a handle of the text selection being made
  /// (transcript text, the composer): the handle's drag is UIKit's, and
  /// carries no hold for `yieldsToHold` to see.
  static func selectionHandleClaims(_ touch: UITouch) -> Bool {
    // The selecting view: the first responder, or one whose gestures or
    // bounds the touch landed in (a reply's selection, which is never first
    // responder, or SwiftUI's selectable text elsewhere).
    var candidates: [UIView] = [UIResponder.current as? UIView].compactMap(\.self)
    candidates += (touch.gestureRecognizers ?? []).compactMap(\.view)
    var ancestor = touch.view
    while let current = ancestor, !(current is UIWindow) {
      candidates.append(current)
      ancestor = current.superview
    }
    var seen = Set<ObjectIdentifier>()
    return candidates.contains { view in
      guard seen.insert(ObjectIdentifier(view)).inserted, let input = view as? (UIView & UITextInput) else { return false }
      return touchIsOnHandle(touch, of: input)
    }
  }

  private static func touchIsOnHandle(_ touch: UITouch, of input: UIView & UITextInput) -> Bool {
    guard input.window === touch.window, let range = input.selectedTextRange, !range.isEmpty else { return false }
    let point = touch.location(in: input)
    let carets = input.selectionRects(for: range).flatMap { selection -> [CGRect] in
      let rect = selection.rect
      let leadingFirst = selection.writingDirection != .rightToLeft
      var edges: [CGRect] = []
      if selection.containsStart { edges.append(CGRect(x: leadingFirst ? rect.minX : rect.maxX, y: rect.minY, width: 0, height: rect.height)) }
      if selection.containsEnd { edges.append(CGRect(x: leadingFirst ? rect.maxX : rect.minX, y: rect.minY, width: 0, height: rect.height)) }
      return edges
    }
    return carets.contains { $0.insetBy(dx: -selectionHandleReach, dy: -selectionHandleReach).contains(point) }
  }

  /// A touch that rested before moving keeps doing what the hold began.
  nonisolated static func yieldsToHold(heldFor: TimeInterval, holdBegan: Bool) -> Bool {
    holdBegan || heldFor >= holdThreshold
  }

  static func hasBegunHold(_ touch: UITouch, except pan: UIGestureRecognizer) -> Bool {
    (touch.gestureRecognizers ?? []).contains { recognizer in
      guard recognizer !== pan, let hold = recognizer as? UILongPressGestureRecognizer else { return false }
      return hold.minimumPressDuration >= 0.2 && (hold.state == .began || hold.state == .changed)
    }
  }

  /// Once the drag is horizontal it is the only thing the finger does: a
  /// row's hold, a text view's selection, or a control's press tracking the
  /// same touch is cancelled (toggling a recognizer cancels it), and the
  /// views under it get touchesCancelled.
  static func isolate(_ touches: Set<UITouch>, except pan: UIGestureRecognizer) {
    for touch in touches {
      for recognizer in touch.gestureRecognizers ?? [] where recognizer !== pan && recognizer.isEnabled {
        guard recognizer.state == .possible || recognizer.state == .began || recognizer.state == .changed else { continue }
        recognizer.isEnabled = false
        recognizer.isEnabled = true
      }
    }
  }

  enum Decision: Equatable { case wait, begin, fail }

  /// The back pan's choice once the finger has moved `dx`, `dy`.
  nonisolated static func decision(
    dx: CGFloat,
    dy: CGFloat,
    atEdge: Bool,
    claimed: Bool,
    heldFor: TimeInterval,
    holdBegan: Bool
  ) -> Decision {
    guard dx * dx + dy * dy >= decisionDistance * decisionDistance else { return .wait }
    guard dx > 0, abs(dx) > abs(dy) else { return .fail }
    if atEdge { return .begin }
    if claimed || yieldsToHold(heldFor: heldFor, holdBegan: holdBegan) { return .fail }
    return .begin
  }
}

/// The back pan over a nested layer (a pushed subagent, Settings' root):
/// rightward, from anywhere, under `BackSwipeRules`. It follows the finger
/// from where it touched down; the owner settles it with `BackSwipeSpring`.
final class BackPanGestureRecognizer: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
  /// Whether there is a layer to go back from right now.
  var isActive: () -> Bool = { true }
  /// The view whose excluded controls (`excludedFromDrawerPan`) keep their
  /// touches: the layer on top.
  var exclusionRoot: () -> UIView? = { nil }
  private(set) var startedAtEdge = false
  private var initialLocation: CGPoint?
  private var touchDownTime: TimeInterval?
  private var claimed = false
  private var hasChosen = false

  override init(target: Any?, action: Selector?) {
    super.init(target: target, action: action)
    delegate = self
    maximumNumberOfTouches = 1
    delaysTouchesBegan = false
    cancelsTouchesInView = false
  }

  /// The finger's horizontal travel since it touched down, in the window
  /// (the layer under it may move with it), so the layer keeps the distance
  /// the pan's own start threshold would swallow.
  var fingerTranslation: CGFloat {
    guard let initialLocation else { return translation(in: nil).x }
    return location(in: nil).x - initialLocation.x
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    guard isActive(), let touch = touches.first, let view else {
      state = .failed
      return
    }
    if let root = exclusionRoot(), DrawerPanExclusionSpace.contains(touch, in: root) {
      state = .failed
      return
    }
    if BackSwipeRules.selectionHandleClaims(touch) {
      state = .failed
      return
    }
    let hitView = view.hitTest(touch.location(in: view), with: event)
    startedAtEdge = BackSwipeRules.startsAtLeadingEdge(touch)
    claimed = BackSwipeRules.scrollerClaims(from: hitView).rightward || BackSwipeRules.controlClaims(hitView)
    initialLocation = touch.location(in: nil)
    touchDownTime = touch.timestamp
    hasChosen = false
    super.touchesBegan(touches, with: event)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    if !hasChosen, let initialLocation, let touch = touches.first {
      let location = touch.location(in: nil)
      switch BackSwipeRules.decision(
        dx: location.x - initialLocation.x,
        dy: location.y - initialLocation.y,
        atEdge: startedAtEdge,
        claimed: claimed,
        heldFor: touch.timestamp - (touchDownTime ?? touch.timestamp),
        holdBegan: BackSwipeRules.hasBegunHold(touch, except: self)
      ) {
      case .wait:
        super.touchesMoved(touches, with: event)
        return
      case .fail:
        state = .failed
        return
      case .begin:
        hasChosen = true
        cancelsTouchesInView = true
        BackSwipeRules.isolate(touches, except: self)
      }
    }
    super.touchesMoved(touches, with: event)
  }

  override func reset() {
    initialLocation = nil
    touchDownTime = nil
    startedAtEdge = false
    claimed = false
    hasChosen = false
    cancelsTouchesInView = false
    super.reset()
  }

  // MARK: Arbitration, as the drawer's pan does it

  /// Scroll views wait for the back pan to choose its axis (8 pt), so an
  /// edge swipe beats a horizontal scroller and a vertical drag scrolls.
  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    otherGestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer.view is UIScrollView
  }

  /// Taps and holds run alongside until the pan begins (then `isolate`
  /// cancels them); other pans never run alongside it.
  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    !(otherGestureRecognizer is UIPanGestureRecognizer)
  }
}

/// Settles a back swipe (or a programmatic push or pop) on the drawer's
/// spring (`DrawerSpring`, on `Motion.release`), stepped by the shared
/// display link: the same feel as the drawer, landing in about 0.25–0.3 s
/// and never passing its edges.
@MainActor
final class BackSwipeSpring {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var spring: DrawerSpring?
  private var link: MotionDisplayLink?
  private var onStep: (CGFloat) -> Void = { _ in }
  private var onSettle: () -> Void = {}

  var isRunning: Bool { spring != nil }
  var position: CGFloat? { spring?.position }

  /// Runs from `position` toward `target` (both within `bounds`), calling
  /// `step` every frame and `settled` once at rest.
  func run(
    from position: CGFloat,
    to target: CGFloat,
    velocity: CGFloat,
    bounds: ClosedRange<CGFloat>,
    step: @escaping (CGFloat) -> Void,
    settled: @escaping () -> Void
  ) {
    stop()
    spring = DrawerSpring(position: position, velocity: velocity, target: target, bounds: bounds)
    onStep = step
    onSettle = settled
    // On the wall clock (slowed with `AnimationTimeScale`), catching up
    // after a hitch rather than lagging.
    let link = MotionDisplayLink(surface: "back-swipe", maxFrames: .infinity) { [weak self] tick in
      self?.tick(tick.dt) ?? .stop
    }
    self.link = link
    link.start()
  }

  /// Stops where it is, without settling; returns that position.
  @discardableResult
  func stop() -> CGFloat? {
    let position = spring?.position
    link?.stop()
    link = nil
    spring = nil
    return position
  }

  private func tick(_ dt: CGFloat) -> MotionDisplayLink.Action {
    guard var spring else { return .stop }
    let events = spring.step(dt)
    self.spring = spring
    onStep(spring.position)
    if events.contains(.settled) {
      let settle = onSettle
      stop()
      settle()
      return .stop
    }
    return .continue
  }

  /// The release rule every back swipe shares (`MotionRelease.shouldCommit`):
  /// a flick decides, otherwise the halfway mark.
  nonisolated static func goesBack(offset: CGFloat, width: CGFloat, velocity: CGFloat) -> Bool {
    MotionRelease.shouldCommit(translation: offset, velocity: velocity, distance: width)
  }
}

/// Holds UIKit's own back swipes (a SwiftUI navigation stack's full-width
/// one, which owns its transitions) to `BackSwipeRules`: anywhere but the
/// leading edge, it waits for content that claims the drag and for a
/// resting finger's hold. Everything else is UIKit's original delegate.
final class SystemBackSwipeGate: NSObject, UIGestureRecognizerDelegate {
  /// UIKit asks `responds(to:)` from its own gesture machinery, on the main
  /// thread; the reference is only ever written at install.
  nonisolated(unsafe) private weak var original: UIGestureRecognizerDelegate?
  private var start: (time: TimeInterval, atEdge: Bool, claimed: Bool)?

  private init(original: UIGestureRecognizerDelegate?) {
    self.original = original
  }

  /// Gates `recognizer`, once; returns the gate to keep alive.
  @discardableResult
  static func install(on recognizer: UIGestureRecognizer?) -> SystemBackSwipeGate? {
    guard let recognizer else { return nil }
    if let gate = recognizer.delegate as? SystemBackSwipeGate { return gate }
    let gate = SystemBackSwipeGate(original: recognizer.delegate)
    recognizer.delegate = gate
    return gate
  }

  nonisolated override func responds(to selector: Selector!) -> Bool {
    super.responds(to: selector) || original?.responds(to: selector) == true
  }

  nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
    original?.responds(to: selector) == true ? original : nil
  }

  func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    if original?.gestureRecognizer?(recognizer, shouldReceive: touch) == false { return false }
    guard let view = recognizer.view else { return true }
    if DrawerPanExclusionSpace.contains(touch, in: view) { return false }
    if BackSwipeRules.selectionHandleClaims(touch) { return false }
    let hitView = view.hitTest(touch.location(in: view), with: nil)
    start = (
      touch.timestamp,
      BackSwipeRules.startsAtLeadingEdge(touch),
      BackSwipeRules.scrollerClaims(from: hitView).rightward || BackSwipeRules.controlClaims(hitView)
    )
    return true
  }

  func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
    if original?.gestureRecognizerShouldBegin?(recognizer) == false { return false }
    guard let start else { return true }
    if start.atEdge { return true }
    if start.claimed { return false }
    return !BackSwipeRules.yieldsToHold(heldFor: ProcessInfo.processInfo.systemUptime - start.time, holdBegan: false)
  }
}
