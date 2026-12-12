import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

nonisolated enum RequestCollapseTunables {
  static let threshold = Tunable<CGFloat>("requests.collapse.threshold", "Collapse past", default: 0.3, in: 0.1...0.8, step: 0.05)
  static let flick = Tunable<CGFloat>("requests.collapse.flick", "Flick speed", default: 700, in: 200...2000, step: 50)
}

/// A docked question dragged down to its bar (0 open, 1 down to the bar),
/// as pure arithmetic for the dock and its tests.
nonisolated enum RequestCollapse {
  /// Where a drag that started at `start` and has moved `translation`
  /// points (down is positive) holds the fold, over `travel` points.
  static func progress(start: CGFloat, translation: CGFloat, travel: CGFloat) -> CGFloat {
    guard travel > 1 else { return start }
    return min(max(start + translation / travel, 0), 1)
  }

  /// The finger has gone far enough that letting go there changes it.
  static func isPast(_ progress: CGFloat, startedCollapsed: Bool, threshold: CGFloat) -> Bool {
    startedCollapsed ? progress < 1 - threshold : progress > threshold
  }

  /// Where a let-go settles: a flick goes its way; otherwise past the
  /// threshold changes it and short of it snaps back.
  static func settlesCollapsed(
    progress: CGFloat,
    velocity: CGFloat,
    startedCollapsed: Bool,
    threshold: CGFloat,
    flick: CGFloat
  ) -> Bool {
    if velocity > flick { return true }
    if velocity < -flick { return false }
    return isPast(progress, startedCollapsed: startedCollapsed, threshold: threshold) != startedCollapsed
  }

  /// A settle's spring carrying on at the finger's speed, as a fraction of
  /// the distance left per second (`interpolatingSpring`'s units). The same
  /// value moves the panel and its glass, so they stay together.
  static func settleVelocity(_ velocity: CGFloat, from progress: CGFloat, to target: CGFloat, travel: CGFloat) -> Double {
    let distance = (target - progress) * travel
    guard abs(distance) > 1 else { return 0 }
    return Double(min(max(velocity / distance, -12), 12))
  }

  /// "2 questions left": the active fields without an answer.
  @MainActor static func remaining(_ form: OpenCodeFormRequest, answers: [String: OpenCodeFormValue]) -> Int {
    form.activeFields(answers: answers).filter { !RequestDockAnswer.hasAnswer(answers[$0.key]) }.count
  }
}

/// What the dock's fold tells the session's glass, kept without being
/// observed: while the finger holds the panel, and while it springs to rest
/// after, the panel's height moves frame by frame and the glass follows it
/// frame by frame, so the two never ride separate curves.
/// Nonisolated so the layout, which runs on the main thread but isn't
/// isolated to it, can write to it.
nonisolated final class RequestPanelGesture {
  /// A finger holds the panel. Cleared by `reset()` too, should the
  /// drag's end never arrive (its panel went mid-drag).
  var isTracking = false
  /// The fold as last drawn (mid-spring too), so a finger catching it takes
  /// it from where it shows.
  var presented: CGFloat = 0
  /// The points from open to the bar.
  var travel: CGFloat = 0
  /// The panel's height as last laid out (`RequestPanelCap`), nil while it
  /// isn't mounted. Its geometry callbacks can land a pass late, an earlier
  /// height after a later one, and a callback skipped while the request
  /// wasn't docked never comes again: the glass reads the height here.
  var laidOut: CGFloat?
  private var settle: (target: CGFloat, until: Date, reached: Bool)?

  /// The fold is springing to neither end: a finger may catch it either way.
  var isMidway: Bool { presented > 0.01 && presented < 0.99 }

  /// The docked request changed or went: no drag or settle carries over.
  func reset() {
    isTracking = false
    settle = nil
  }

  /// The fold is springing to `target`; a deadline ends it should the last
  /// frame never come.
  func settling(to target: CGFloat) {
    settle = (target, Date().addingTimeInterval(1.2), false)
  }

  /// The layout drew the fold at `progress`.
  func drew(_ progress: CGFloat) {
    if progress == settle?.target { settle?.reached = true }
  }

  /// The glass follows the panel's height as it is, without easing: the
  /// fold is moving it. The settle's last frame is followed too, then a
  /// plain change eases as before.
  func takeFollows() -> Bool {
    if isTracking { return true }
    guard let current = settle else { return false }
    if current.reached || current.until < Date() { settle = nil }
    return current.until >= Date()
  }
}

/// Lays the panel out whole and reports a height between it and its bar's
/// (`progress` 0 to 1), the panel top-aligned under the bar so its header
/// stays in place as it folds. Animatable, so a settle lays it out frame by
/// frame and the session's glass, following each height, keeps its top
/// edge on the panel's.
///
/// The open panel is measured against `cap`, never the height it's offered:
/// its parent offers back the folded height, and the panel, whose parts
/// scroll, would shrink to it, taking the fold's travel with it.
struct RequestCollapseLayout: Layout, Animatable {
  var progress: CGFloat
  var cap: CGFloat?
  var gesture: RequestPanelGesture

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  private func heights(width: CGFloat?, _ subviews: Subviews) -> (full: CGFloat, bar: CGFloat) {
    let limit = cap.map { max($0, 0) } ?? .infinity
    let full = min(subviews[0].sizeThatFits(ProposedViewSize(width: width, height: limit)).height, limit)
    let bar = subviews.count > 1 ? subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height : full
    return (full, bar)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let first = subviews.first else { return .zero }
    let (full, bar) = heights(width: proposal.width, subviews)
    let width = proposal.width ?? first.sizeThatFits(proposal).width
    return CGSize(width: width, height: max(full - min(max(progress, 0), 1) * (full - bar), 0))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let (full, bar) = heights(width: bounds.width, subviews)
    gesture.travel = max(full - bar, 0)
    gesture.drew(progress)
    for (index, subview) in subviews.enumerated() {
      subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: index == 0 ? full : nil))
    }
  }
}

/// Crossfades the open panel and its bar over the middle of the fold, the
/// two always summing to one so the header they share never dims. The open
/// panel's records the fold as drawn. The bar's count comes in later, once
/// the page label (“1 of 2”) it replaces has nearly gone.
struct RequestCollapseFade: ViewModifier, Animatable {
  var progress: CGFloat
  var isBar: Bool
  var window: ClosedRange<CGFloat> = 0.2...0.8
  var gesture: RequestPanelGesture?

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  nonisolated static func opacity(progress: CGFloat, isBar: Bool, window: ClosedRange<CGFloat> = 0.2...0.8) -> Double {
    let clamped = min(max(progress, 0), 1)
    let span = max(window.upperBound - window.lowerBound, 0.01)
    let bar = Double(min(max((clamped - window.lowerBound) / span, 0), 1))
    return isBar ? bar : 1 - bar
  }

  func body(content: Content) -> some View {
    gesture?.presented = progress
    return content.opacity(Self.opacity(progress: progress, isBar: isBar, window: window))
  }
}

/// Clips top and bottom, and the sides only at the glass's edges, where the
/// panel's × and its scrolling bands reach. No wider: VoiceOver's frame for
/// the panel is the clip's.
nonisolated struct RequestCollapseClip: Shape {
  /// The panel's inset in its glass (`RequestDockView.edge`).
  var overhang: CGFloat

  func path(in rect: CGRect) -> Path {
    Path(rect.insetBy(dx: -overhang, dy: 0))
  }
}

/// A vertical drag on the panel: down (open) to fold it to its bar, up (on
/// the bar) to bring it back. Any other first movement, or a downward one
/// in a list that isn't at its top, fails it, and the list scrolls; lists
/// wait only that long to start.
final class RequestCollapsePanRecognizer: UIPanGestureRecognizer {
  var isCollapsed = false
  /// Read as the drag starts: a fold mid-spring is caught either way.
  var isMidway: () -> Bool = { false }
  private var start: CGPoint?
  private weak var touchedView: UIView?

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if start == nil, let touch = touches.first {
      start = touch.location(in: nil)
      touchedView = touch.view
    }
    super.touchesBegan(touches, with: event)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    if state == .possible, let start, let point = touches.first?.location(in: nil) {
      let dx = point.x - start.x
      let dy = point.y - start.y
      if hypot(dx, dy) > 4 {
        let vertical = abs(dy) > abs(dx) * 1.2
        let claims = isMidway() ? vertical
          : isCollapsed ? vertical && dy < 0
          : vertical && dy > 0 && listUnderTouchIsAtTop
        if !claims {
          state = .failed
          return
        }
      }
    }
    super.touchesMoved(touches, with: event)
  }

  /// A list under the finger scrolled down takes a downward drag back up
  /// its content first, whichever of the nested lists up to the panel it is.
  private var listUnderTouchIsAtTop: Bool {
    var candidate = touchedView
    while let current = candidate, current !== view {
      if let scroll = current as? UIScrollView, scroll.contentSize.height > scroll.bounds.height + 1,
         scroll.contentOffset.y > -scroll.adjustedContentInset.top + 0.5 {
        return false
      }
      candidate = current.superview
    }
    return true
  }

  override func reset() {
    super.reset()
    start = nil
    touchedView = nil
  }

  override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
    other is UIPanGestureRecognizer && other.view is UIScrollView
  }
}

enum RequestCollapsePhase: Equatable { case changed, ended, cancelled }

struct RequestCollapseGesture: UIGestureRecognizerRepresentable {
  var isCollapsed: Bool
  var gesture: RequestPanelGesture
  /// The phase, the translation (down positive) and the velocity, in points.
  var onChange: (RequestCollapsePhase, CGFloat, CGFloat) -> Void

  final class Coordinator {
    var onChange: (RequestCollapsePhase, CGFloat, CGFloat) -> Void
    init(onChange: @escaping (RequestCollapsePhase, CGFloat, CGFloat) -> Void) { self.onChange = onChange }
  }

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(onChange: onChange) }

  func makeUIGestureRecognizer(context: Context) -> RequestCollapsePanRecognizer {
    let recognizer = RequestCollapsePanRecognizer(target: nil, action: nil)
    recognizer.isCollapsed = isCollapsed
    recognizer.isMidway = { [gesture] in gesture.isMidway }
    return recognizer
  }

  func updateUIGestureRecognizer(_ recognizer: RequestCollapsePanRecognizer, context: Context) {
    context.coordinator.onChange = onChange
    recognizer.isCollapsed = isCollapsed
    recognizer.isMidway = { [gesture] in gesture.isMidway }
  }

  func handleUIGestureRecognizerAction(_ recognizer: RequestCollapsePanRecognizer, context: Context) {
    let translation = recognizer.translation(in: recognizer.view).y
    let velocity = recognizer.velocity(in: recognizer.view).y
    switch recognizer.state {
    case .began, .changed: context.coordinator.onChange(.changed, translation, velocity)
    case .ended: context.coordinator.onChange(.ended, translation, velocity)
    case .cancelled, .failed: context.coordinator.onChange(.cancelled, translation, velocity)
    default: break
    }
  }
}
