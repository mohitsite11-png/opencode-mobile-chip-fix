import UIKit

/// A dead drag: a vertical drag that began in a top page's transcript
/// viewport, nothing visible took it, and the list never scrolled (it always
/// bounces, so a working pan moves it). Logged content-free as
/// `transcript_touch_dead_drag`, then every watch's standing fault is released
/// at once. An invisible UIKit leaf that caught two dead drags in a row stops
/// taking touches; anything that draws, and SwiftUI's views, are only logged.
extension TranscriptTouchSafety {
  struct Drag {
    struct Seen {
      weak var recognizer: UIGestureRecognizer?
      let name: String
      var furthest: UIGestureRecognizer.State
      /// Already mid-gesture at touch-down: it didn't take this drag.
      var stale = false
    }

    weak var controller: TranscriptListViewController?
    weak var list: UICollectionView?
    weak var hit: UIView?
    weak var window: UIWindow?
    let hitType: String
    let start: CGPoint
    var last: CGPoint
    let offset: CGFloat
    /// `CACurrentMediaTime()`, the clock `TouchRecovery` samples real time on.
    let beganWall: TimeInterval
    var panRecognized = false
    var seen: [Seen] = []
    /// The touch's recognizers already mid-gesture at touch-down.
    var stale: Set<ObjectIdentifier> = []
    /// Why the list wasn't a top page, for a touch that landed on a shown
    /// list anyway: logged if it ends dead, nothing released.
    var notTop: String?

    init(controller: TranscriptListViewController, list: UICollectionView, hit: UIView?, window: UIWindow, start: CGPoint, offset: CGFloat, notTop: String? = nil) {
      self.notTop = notTop
      self.controller = controller
      self.list = list
      self.hit = hit
      self.window = window
      hitType = hit.map { TouchProbeFormat.typeName(String(describing: type(of: $0))) } ?? "nil"
      self.start = start
      last = start
      self.offset = offset
      beganWall = CACurrentMediaTime()
    }
  }

  enum DeadDragKind: String { case handoff, disabled, stale, covered, recognizer }

  struct ReleasedCatcher {
    weak var view: UIView?
    weak var controller: TranscriptListViewController?
    let sessionID: String?
  }

  static let deadDragTravel: CGFloat = 40

  /// Returns whether the drag could still end dead. Once the list's pan or
  /// another recognizer has taken it, it can't: the drag is let go and the
  /// window's recognizer stops following the touch, so a normal scroll pays
  /// for its first few moves only, not every one until the finger lifts.
  @discardableResult
  func moved(to point: CGPoint, in window: UIWindow, recognizers: [UIGestureRecognizer]?) -> Bool {
    guard var drag, drag.window === window else { return false }
    drag.last = point
    let pan = drag.list?.panGestureRecognizer
    if let pan, pan.state == .began || pan.state == .changed { drag.panRecognized = true }
    for recognizer in recognizers ?? [] where recognizer !== pan {
      if let index = drag.seen.firstIndex(where: { $0.recognizer === recognizer }) {
        if Self.rank(recognizer.state) > Self.rank(drag.seen[index].furthest) { drag.seen[index].furthest = recognizer.state }
      } else if drag.seen.count < TouchProbeFormat.maximumRecognizers {
        drag.seen.append(.init(
          recognizer: recognizer, name: TouchProbeFormat.typeName(String(describing: type(of: recognizer))),
          furthest: recognizer.state, stale: drag.stale.contains(ObjectIdentifier(recognizer))
        ))
      }
    }
    if drag.panRecognized || drag.seen.contains(where: Self.tookDrag) {
      if !drag.panRecognized, let list = drag.list, Self.missesTranscript(drag.hit, list: list) { logTaken(drag, list: list) }
      // What `ended` does for a drag that turned out not dead.
      self.drag = nil
      lastCatcher = nil
      return false
    }
    self.drag = drag
    return true
  }

  func ended(at point: CGPoint?, in window: UIWindow, cancelled: Bool, time: TimeInterval) {
    guard let drag, drag.window === window else { return }
    self.drag = nil
    guard !cancelled, let controller = drag.controller, let list = drag.list else { return }
    if let reason = drag.notTop {
      endedOffTop(drag, reason: reason, controller: controller, list: list, end: point ?? drag.last, time: time)
      return
    }
    guard Self.isTopPage(controller) else { return }
    let end = point ?? drag.last
    let dx = end.x - drag.start.x, dy = end.y - drag.start.y
    guard abs(dy) >= Self.deadDragTravel, abs(dy) > 1.5 * abs(dx) else { return }
    let misses = Self.missesTranscript(drag.hit, list: list)
    guard !drag.panRecognized, abs(list.contentOffset.y - drag.offset) < 1,
          !drag.seen.contains(where: Self.tookDrag),
          !controller.replySelection.hasSelection, !Self.selectsText(from: drag.hit),
          !(misses && Self.isVisibleControl(drag.hit, at: window.convert(drag.start, to: window.screen.coordinateSpace))) else {
      lastCatcher = nil
      return
    }
    let (kind, holder) = Self.classify(drag, controller: controller, list: list, misses: misses)
    if let dropped = deadDragThrottle.take(now: time) {
      serial += 1
      let seen = Self.seenSummary(drag)
      Self.log("transcript_touch_dead_drag", detail: "id=\(serial) dropped=\(dropped) kind=\(kind.rawValue) holder=\(holder) container=[\(Self.container(of: controller)?.touchStateSummary ?? "none")] pan=\(list.panGestureRecognizer.isEnabled ? "on" : "off") travel=\(Int(dx)),\(Int(dy)) recognizers=[\(seen)] hit=\(Self.chain(from: drag.hit)) list=\(Self.chain(from: list))")
    }
    touchRecovery.expedite(drag.beganWall)
    releaseCatcher(drag, kind: kind, list: list)
  }

  /// A drag in a top page's viewport that missed the list and something else
  /// recognized: who took it, from which view, and where the list stood
  /// (p547: an invisible SwiftUI region over the transcript after the
  /// background work panel closed).
  private func logTaken(_ drag: Drag, list: UIScrollView) {
    guard let dropped = deadDragThrottle.take(now: CACurrentMediaTime()) else { return }
    serial += 1
    let takers = drag.seen.filter(Self.tookDrag).map { seen in
      "\(seen.name):\(Self.name(seen.furthest))@\(seen.recognizer?.view.map { TouchProbeFormat.typeName(String(describing: type(of: $0))) } ?? "nil")"
    }.joined(separator: ",")
    Self.log("transcript_touch_taken", detail: "id=\(serial) dropped=\(dropped) by=[\(takers)] hit=\(drag.hitType) offset=\(Int(list.contentOffset.y)) content=\(Int(list.contentSize.height)) bounds=\(Int(list.bounds.height)) tracking=\(list.isTracking)")
  }

  /// A drag on a shown list the safety net didn't count as a top page, so
  /// its watches skip it: it only logs what held the touch, and why the
  /// page wasn't top (p547).
  private func endedOffTop(_ drag: Drag, reason: String, controller: TranscriptListViewController, list: UICollectionView, end: CGPoint, time: TimeInterval) {
    let dx = end.x - drag.start.x, dy = end.y - drag.start.y
    guard abs(dy) >= Self.deadDragTravel, abs(dy) > 1.5 * abs(dx), !drag.panRecognized,
          abs(list.contentOffset.y - drag.offset) < 1,
          !drag.seen.contains(where: Self.tookDrag),
          !controller.replySelection.hasSelection, !Self.selectsText(from: drag.hit),
          let dropped = deadDragThrottle.take(now: time) else { return }
    serial += 1
    let seen = Self.seenSummary(drag)
    let pan = list.panGestureRecognizer
    let container = Self.container(of: controller)?.touchStateSummary ?? "none"
    Self.log("transcript_touch_dead_drag", detail: "id=\(serial) dropped=\(dropped) kind=not_top reason=\(reason) container=[\(container)] pan=\(pan.isEnabled ? "on" : "off"):\(Self.name(pan.state)) tracking=\(list.isTracking) travel=\(Int(dx)),\(Int(dy)) recognizers=[\(seen)] hit=\(Self.chain(from: drag.hit)) list=\(Self.chain(from: list))")
  }

  private func releaseCatcher(_ drag: Drag, kind: DeadDragKind, list: UIView) {
    guard kind == .covered, let hit = drag.hit, Self.isReleasableCatcher(hit, over: list) else {
      lastCatcher = nil
      return
    }
    guard lastCatcher === hit else {
      lastCatcher = hit
      return
    }
    lastCatcher = nil
    hit.isUserInteractionEnabled = false
    releasedCatchers.append(.init(view: hit, controller: drag.controller, sessionID: drag.controller?.configuration.sessionID))
    AppLog.app.error("transcript_touch_recovered owner=transcript reason=invisible holder=\(drag.hitType) trigger=dead_drag")
  }

  /// A catcher released on one page or session takes touches again once the
  /// transcript moves on: it was only ever judged over the page it blocked.
  func restoreCatchers(reason: String) {
    let views = releasedCatchers.compactMap(\.view)
    releasedCatchers = []
    guard !views.isEmpty else { return }
    views.forEach { $0.isUserInteractionEnabled = true }
    AppLog.app.notice("transcript_touch_catchers_restored owner=transcript reason=\(reason) count=\(views.count)")
  }

  /// Backs up the page hooks (`TouchProbe.transcriptPageChanged`): a
  /// catcher whose transcript is gone or shows another session takes
  /// touches again.
  func revalidateCatchers() {
    releasedCatchers.removeAll { $0.view == nil }
    guard releasedCatchers.contains(where: { entry in
      entry.controller.map { $0.configuration.sessionID != entry.sessionID } ?? true
    }) else { return }
    restoreCatchers(reason: "page_changed")
  }

  private static func classify(_ drag: Drag, controller: TranscriptListViewController, list: UIScrollView, misses: Bool) -> (DeadDragKind, String) {
    if let handoff = controller.markHandoff, !handoff.isFinished {
      return (.handoff, TouchProbeFormat.typeName(String(describing: type(of: handoff))))
    }
    if let view = disabledView(in: list) { return (.disabled, TouchProbeFormat.typeName(String(describing: type(of: view)))) }
    let stale = drag.seen.filter(\.stale).map(\.name)
    if !stale.isEmpty { return (.stale, stale.joined(separator: ",")) }
    if misses { return (.covered, drag.hitType) }
    let waiting = drag.seen.filter { $0.furthest == .possible }.map(\.name)
    return (.recognizer, waiting.isEmpty ? "none" : waiting.joined(separator: ","))
  }

  /// A leaf UIKit view in the list's window that draws nothing, isn't a
  /// control, a scroll view, a controller's root or one of SwiftUI's views,
  /// and doesn't contain the list or sit inside it.
  static func isReleasableCatcher(_ view: UIView, over list: UIView) -> Bool {
    guard view.isUserInteractionEnabled, let window = view.window, window === list.window,
          view !== list, !view.isDescendant(of: list), !list.isDescendant(of: view), view.subviews.isEmpty,
          !(view is UIControl), !(view is UIWindow), !(view is UIScrollView), !(view.next is UIViewController) else { return false }
    let name = String(reflecting: type(of: view))
    guard !name.hasPrefix("SwiftUI."), !name.contains("Hosting") else { return false }
    return drawnOpacity(of: view) <= 0.01 || drawsNothing(view)
  }

  static func drawnOpacity(of view: UIView) -> Float {
    var opacity: Float = 1
    var current: UIView? = view
    while let layer = current?.layer {
      opacity *= layer.presentation()?.opacity ?? layer.opacity
      current = current?.superview
    }
    return opacity
  }

  /// Only a plain layer: shape, gradient, Metal and player layers draw
  /// without contents or sublayers.
  static func drawsNothing(_ view: UIView) -> Bool {
    let layer = view.layer
    return type(of: layer) == CALayer.self && layer.contents == nil && (layer.sublayers ?? []).isEmpty && layer.borderWidth == 0
      && layer.shadowOpacity == 0 && (layer.backgroundColor?.alpha ?? 0) <= 0.01
  }

  /// A drag that extends a text selection isn't meant to scroll.
  static func selectsText(from hit: UIView?) -> Bool {
    var current = hit
    var depth = 0
    while let view = current, depth < 32 {
      if let input = view as? UITextInput, let range = input.selectedTextRange, !range.isEmpty { return true }
      current = view.superview
      depth += 1
    }
    return false
  }

  private static func recognized(_ state: UIGestureRecognizer.State) -> Bool {
    state == .began || state == .changed || state == .ended
  }

  /// A recognizer took the drag if it recognized during it; one already
  /// mid-gesture when the finger came down (wedged, p547) didn't.
  private static func tookDrag(_ seen: Drag.Seen) -> Bool {
    !seen.stale && recognized(seen.furthest)
  }

  static func midGesture(_ recognizers: [UIGestureRecognizer]?) -> Set<ObjectIdentifier> {
    Set((recognizers ?? []).filter { $0.isEnabled && ($0.state == .began || $0.state == .changed) }.map(ObjectIdentifier.init))
  }

  private static func seenSummary(_ drag: Drag) -> String {
    drag.seen.map { "\($0.name):\(name($0.furthest))\($0.stale ? ":stale" : "")" }.joined(separator: ",")
  }

  private static func rank(_ state: UIGestureRecognizer.State) -> Int {
    switch state {
    case .possible: 0
    case .failed: 1
    case .cancelled: 2
    case .began: 3
    case .changed: 4
    case .ended: 5
    @unknown default: 0
    }
  }

  private static func name(_ state: UIGestureRecognizer.State) -> String {
    switch state {
    case .possible: "possible"
    case .began: "began"
    case .changed: "changed"
    case .ended: "ended"
    case .cancelled: "cancelled"
    case .failed: "failed"
    @unknown default: "unknown"
    }
  }
}
