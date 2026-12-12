import Dependencies
import UIKit

/// A container can intentionally suspend a page (the drawer and Catch Up).
/// Report its settled top page without deriving intent from the disabled flag
/// itself: that flag is precisely what this check must catch being stranded.
@MainActor
protocol TranscriptTouchContainer: AnyObject {
  var settledTranscriptPage: UIView? { get }
  /// Flags and gesture states only, for a dead drag's log.
  var touchStateSummary: String { get }
}

extension SessionDrawerViewController: TranscriptTouchContainer {
  var settledTranscriptPage: UIView? {
    guard !isPresented, !isCardMoving, modeAnimator == nil, catchUp == nil, !isCovered else { return nil }
    return pageStack?.topView
  }

  var touchStateSummary: String {
    "presented=\(isPresented) moving=\(isCardMoving) inFlight=\(isPanInFlight) mode=\(modeAnimator != nil) catchUp=\(catchUp != nil) covered=\(isCovered) suspended=\(isContentSuspended) card=\(cardView.isUserInteractionEnabled) scrim=\(dimmingView.isUserInteractionEnabled) top=\(pageStack?.topView.isUserInteractionEnabled ?? false) pose=\(Int(drawnCardPose.m41)) drawerPan=\(panRecognizer.map { TouchProbeFormat.stateName($0.state) } ?? "nil") stack=[\(pageStack?.stateSummary ?? "nil")]"
  }
}

/// One cheap, always-on internal-build check, sharing Touch Probe's passive
/// window recognizers. No tree walk on successful transcript touches, no text,
/// no accessibility labels and no gesture decisions. Every build also keeps
/// each transcript's `TouchRecovery` watches, sampled only in armed windows.
@MainActor
final class TranscriptTouchSafety {
  private let controllers = NSHashTable<TranscriptListViewController>.weakObjects()
  private var throttle = TouchProbeThrottle(capacity: 3, perSecond: 0.2)
  var deadDragThrottle = TouchProbeThrottle(capacity: 3, perSecond: 0.2)
  var serial = 0
  private var recoveries: [ObjectIdentifier: [TouchRecovery]] = [:]
  /// The touch in a top page's viewport, until it ends (`+DeadDrag`).
  var drag: Drag?
  /// The invisible catcher the last dead drag hit; a second in a row releases it.
  weak var lastCatcher: UIView?
  /// Catchers a dead drag stopped taking touches, until the page moves on.
  var releasedCatchers: [ReleasedCatcher] = []
  let touchRecovery: TouchRecoveryClient

  init() {
    @Dependency(\.touchRecovery) var touchRecovery
    self.touchRecovery = touchRecovery
  }

  func register(_ controller: TranscriptListViewController) {
    controllers.add(controller)
    let live = Set(controllers.allObjects.map(ObjectIdentifier.init))
    recoveries = recoveries.filter { live.contains($0.key) }
    let id = ObjectIdentifier(controller)
    guard recoveries[id] == nil else { return }
    recoveries[id] = Self.recoveries(for: controller)
  }

  /// A mark hand-off that hasn't landed this long after it began is stuck:
  /// its longest supported hold and fade, plus a second, in real time
  /// however slow lab motion runs.
  static var handoffDeadline: TimeInterval {
    TranscriptMarkHandoff.maximumDuration + 1
  }

  /// The list's own flags, a hand-off that never lands, a disabled view
  /// between the list and its page, a recognizer left mid-gesture with no
  /// touches, and a presentation over the list nobody can see.
  static func recoveries(for controller: TranscriptListViewController) -> [TouchRecovery] {
    [
      TouchRecovery(owner: .transcript, inspect: { [weak controller] in
        guard let controller, Self.isTopPage(controller), let list = controller.collectionView else { return nil }
        if let handoff = controller.markHandoff, !handoff.isFinished {
          return .init(.transition, handoff, grace: .wall(Self.handoffDeadline), startedAt: handoff.startedAt)
        }
        if !list.isUserInteractionEnabled || !list.isScrollEnabled || !list.panGestureRecognizer.isEnabled {
          return .init(.disabled, list)
        }
        return Self.disabledHosts(of: controller).first.map { .init(.disabled, $0) }
      }, release: { [weak controller] in
        guard let controller, let list = controller.collectionView else { return }
        if let handoff = controller.markHandoff, !handoff.isFinished { handoff.cancel() }
        list.isUserInteractionEnabled = true
        list.isScrollEnabled = true
        list.panGestureRecognizer.isEnabled = true
        Self.disabledHosts(of: controller).forEach { $0.isUserInteractionEnabled = true }
      }),
      TouchRecovery(owner: .transcript, inspect: { [weak controller] in
        guard let controller, Self.isTopPage(controller) else { return nil }
        return Self.strandedRecognizers(of: controller).first.map { .init(.stranded, $0) }
      }, release: { [weak controller] in
        guard let controller else { return }
        // Disabling cancels the gesture and resets it to possible.
        for recognizer in Self.strandedRecognizers(of: controller) {
          recognizer.isEnabled = false
          recognizer.isEnabled = true
        }
      }),
      TouchRecovery(owner: .sheet, inspect: { [weak controller] in
        guard let controller, TouchRecovery.active(controller.viewIfLoaded),
              let sheet = Self.topPresentation(from: controller.view.window?.rootViewController),
              Self.isInvisiblePresentation(sheet) else { return nil }
        return .init(.invisible, sheet)
      }, release: { [weak controller] in
        guard let sheet = Self.topPresentation(from: controller?.view.window?.rootViewController),
              Self.isInvisiblePresentation(sheet) else { return }
        Self.dismiss(sheet)
      }),
    ]
  }

  /// SwiftUI sees its own sheet dismissed from UIKit: the binding (and a TCA
  /// `@Presents`) clears and `onDismiss` runs once, so the same sheet opens
  /// again (`TouchRecoveryTests`). Also telling the presentation's delegate
  /// would run `onDismiss` twice.
  static func dismiss(_ sheet: UIViewController) {
    sheet.dismiss(animated: false)
  }

  static func topPresentation(from root: UIViewController?) -> UIViewController? {
    guard let root else { return nil }
    if let presented = root.presentedViewController { return topPresentation(from: presented) ?? presented }
    for child in root.children.reversed() {
      if let presented = topPresentation(from: child) { return presented }
    }
    return nil
  }

  static func isInvisiblePresentation(_ sheet: UIViewController) -> Bool {
    // Media has its own flight/intent-aware recovery. Never interrupt an
    // interactive dismissal, a visible alert, or a sheet containing another.
    guard !(sheet is MediaViewerController), sheet.presentedViewController == nil,
          sheet.transitionCoordinator == nil, let view = sheet.viewIfLoaded,
          sheet.presentingViewController?.viewIfLoaded?.window != nil else { return false }
    return view.window == nil || TouchRecovery.invisible(view)
  }

  /// Returns whether the touch began in a top page's viewport: its moves and
  /// end then come to `moved` and `ended` to find a drag that didn't scroll.
  /// `recognizers` are the touch's at touch-down: any already mid-gesture
  /// didn't take this drag (p547).
  @discardableResult
  func began(at point: CGPoint, hit: UIView?, in window: UIWindow, time: TimeInterval, recognizers: [UIGestureRecognizer]? = nil) -> Bool {
    drag = nil
    defer { drag?.stale = Self.midGesture(recognizers) }
    // Before the drag's clock starts: a fault the idle sampler finds now
    // stood before the finger came down, so a dead drag can expedite it.
    touchRecovery.touched()
    revalidateCatchers()
    for controller in controllers.allObjects {
      let list = controller.collectionView!
      guard Self.isTopPage(controller), let listWindow = list.window,
            listWindow.windowScene === window.windowScene else { continue }
      // Convert between windows too: the Plus menu and floating call have
      // their own windows, so the hit chain needn't contain a session host.
      let local = list.convert(window.convert(point, to: listWindow), from: listWindow)
      guard Self.viewport(of: list).contains(local) else { continue }
      drag = Drag(controller: controller, list: list, hit: hit, window: window, start: point, offset: list.contentOffset.y)
      guard Self.missesTranscript(hit, list: list) || Self.disabledView(in: list) != nil,
            let dropped = throttle.take(now: time, unless: {
              Self.isVisibleControl(hit, at: window.convert(point, to: window.screen.coordinateSpace))
            }) else { return true }
      serial += 1
      Self.log("transcript_touch_blocked", detail: "id=\(serial) dropped=\(dropped) at=\(TouchProbeFormat.point(point)) hit=\(Self.chain(from: hit)) list=\(Self.chain(from: list))")
      return true
    }
    // The touch landed on a shown list that isn't a top page: whatever kept
    // it from counting also keeps every watch off it, so follow it to log.
    guard let hit, let list = Self.list(containing: hit), ViewVisibilityObserver.isShown(list),
          let controller = controllers.allObjects.first(where: { $0.collectionView === list }) else { return false }
    // A top page's touch outside its viewport (under the composer) isn't one.
    let reason = Self.notTopReason(controller)
    guard reason != "top" else { return false }
    drag = Drag(controller: controller, list: list, hit: hit, window: window, start: point, offset: list.contentOffset.y, notTop: reason)
    return true
  }

  private static func list(containing hit: UIView) -> UICollectionView? {
    var view: UIView? = hit
    while let current = view {
      if let list = current as? TranscriptCollectionView { return list }
      view = current.superview
    }
    return nil
  }

  /// The first of `isTopPage`'s guards that fails.
  static func notTopReason(_ controller: TranscriptListViewController) -> String {
    guard controller.isViewLoaded else { return "unloaded" }
    if controller.isListHidden { return "list_hidden" }
    if controller.isSceneInBackground { return "scene_background" }
    guard let window = controller.view.window else { return "no_window" }
    if window.windowScene?.activationState != .foregroundActive { return "scene_\(window.windowScene?.activationState.rawValue ?? -9)" }
    if controller.traitCollection.isScreenCovered { return "screen_covered" }
    if !ViewVisibilityObserver.isShown(controller.view) { return "view_hidden" }
    if window.rootViewController?.presentedViewController != nil { return "presented" }
    var responder: UIResponder? = controller
    while let current = responder {
      if let container = current as? TranscriptTouchContainer {
        guard let page = container.settledTranscriptPage else { return "unsettled" }
        if !controller.view.isDescendant(of: page) { return "not_top_page" }
      }
      responder = current.next
    }
    return "top"
  }

  /// The nearest container that can suspend this transcript's page.
  static func container(of controller: TranscriptListViewController) -> TranscriptTouchContainer? {
    var responder: UIResponder? = controller.next
    while let current = responder {
      if let container = current as? TranscriptTouchContainer { return container }
      responder = current.next
    }
    return nil
  }

  /// Disabled views between the list and its settled page (or the window
  /// with no container). Nothing disables these on purpose; the page itself
  /// and anything above it belong to the drawer's and Catch Up's watches.
  static func disabledHosts(of controller: TranscriptListViewController) -> [UIView] {
    pageViews(of: controller).dropFirst().filter { !$0.isUserInteractionEnabled }
  }

  /// Recognizers on the list, a view between it and its page, or the page
  /// itself, still mid-gesture with no finger down. Hover and trackpad
  /// scrolls track without touches; the card's and the window's belong to
  /// others. Never while a drag and drop session is over the list: its
  /// autoscroll tracks with no touches on the list.
  static func strandedRecognizers(of controller: TranscriptListViewController) -> [UIGestureRecognizer] {
    guard let list = controller.collectionView, !list.hasActiveDrag, !list.hasActiveDrop else { return [] }
    return pageViews(of: controller, includingPage: true).flatMap { ($0.gestureRecognizers ?? []).filter(isStranded) }
  }

  /// The list, then its ancestors up to its settled page (the page too when
  /// `includingPage`: its container disables it on purpose, but nothing
  /// strands its recognizers on purpose), or the window when no container
  /// hosts it.
  private static func pageViews(of controller: TranscriptListViewController, includingPage: Bool = false) -> [UIView] {
    guard let list = controller.collectionView else { return [] }
    var top: UIView?
    if let container = container(of: controller) {
      guard let page = container.settledTranscriptPage, list.isDescendant(of: page) else { return [] }
      top = page
    }
    var views: [UIView] = []
    var view: UIView? = list
    while let current = view, current !== top, !(current is UIWindow) {
      views.append(current)
      view = current.superview
    }
    if includingPage, let top { views.append(top) }
    return views
  }

  static func isStranded(_ recognizer: UIGestureRecognizer) -> Bool {
    guard recognizer.isEnabled, recognizer.state == .began || recognizer.state == .changed,
          recognizer.numberOfTouches == 0, !(recognizer is UIHoverGestureRecognizer) else { return false }
    if let pan = recognizer as? UIPanGestureRecognizer, !pan.allowedScrollTypesMask.isEmpty { return false }
    return !tracksDragSession(recognizer)
  }

  private static var dragSessionTypes: [ObjectIdentifier: Bool] = [:]

  /// Drag and drop's recognizers (lift, autoscroll) track a drag session,
  /// not touches, and may sit mid-gesture while it lasts. Named once per
  /// class, not on every sample.
  static func tracksDragSession(_ recognizer: UIGestureRecognizer) -> Bool {
    let kind: AnyClass = type(of: recognizer)
    let id = ObjectIdentifier(kind)
    if let known = dragSessionTypes[id] { return known }
    let name = NSStringFromClass(kind)
    let tracks = name.contains("Drag") || name.contains("Drop")
    dragSessionTypes[id] = tracks
    return tracks
  }

  static func viewport(of list: UIScrollView) -> CGRect {
    list.bounds.inset(by: list.adjustedContentInset)
  }

  static func missesTranscript(_ hit: UIView?, list: UIScrollView) -> Bool {
    guard let hit else { return true }
    return hit !== list && !hit.isDescendant(of: list)
  }

  static func disabledView(in list: UIScrollView) -> UIView? {
    var view: UIView? = list
    while let current = view {
      if !current.isUserInteractionEnabled { return current }
      if let scroll = current as? UIScrollView,
         !scroll.isScrollEnabled || !scroll.panGestureRecognizer.isEnabled { return current }
      view = current.superview
    }
    return nil
  }

  static func chain(from view: UIView?) -> String {
    var current = view
    var parts: [String] = []
    while let view = current, parts.count < 32 {
      let name = TouchProbeFormat.typeName(String(describing: type(of: view)))
      let frame = view.convert(view.bounds, to: view.window)
      let alpha = String(format: "%.3f", view.alpha)
      let drawn = String(format: "%.3f", view.layer.presentation()?.opacity ?? view.layer.opacity)
      let scroll = (view as? UIScrollView).map { " scroll=\($0.isScrollEnabled) pan=\($0.panGestureRecognizer.isEnabled)" } ?? ""
      parts.append("\(name)\(TouchProbeFormat.frame(frame)) alpha=\(alpha) drawn=\(drawn) hidden=\(view.isHidden) interaction=\(view.isUserInteractionEnabled)\(scroll)")
      current = view.superview
    }
    if current != nil { parts.append("…") }
    return parts.isEmpty ? "nil" : parts.joined(separator: ">")
  }

  /// Unified-log strings have a per-entry budget; preserve the whole ancestor
  /// chain in numbered chunks rather than silently losing the window end.
  static func log(_ marker: String, detail: String) {
    // The unified log keeps minutes; the journal keeps what a report needs.
    DiagnosticsRecorder.shared.recordTouchFault(marker, detail: String(detail.prefix(8_000)))
    var remainder = detail[...]
    var part = 0
    while !remainder.isEmpty {
      part += 1
      let chunk = remainder.prefix(800)
      AppLog.app.error("\(marker) part=\(part) \(chunk)")
      remainder = remainder.dropFirst(chunk.count)
    }
  }

  /// UIKit controls and SwiftUI's virtual accessibility controls. Only inspect
  /// the hit branch, with a bounded budget, and never read a label or value.
  static func isVisibleControl(_ hit: UIView?, at screenPoint: CGPoint) -> Bool {
    var current = hit
    var budget = 48
    while let view = current, !(view is UIWindow), budget > 0 {
      guard ViewVisibilityObserver.isShown(view),
            (view.layer.presentation()?.opacity ?? view.layer.opacity) > 0.01 else { return false }
      if view is UIControl { return true }
      if controlElement(view, at: screenPoint, budget: &budget, depth: 0) { return true }
      current = view.superview
    }
    return false
  }

  private static func controlElement(_ object: NSObject, at point: CGPoint, budget: inout Int, depth: Int) -> Bool {
    guard budget > 0, depth < 8, !object.accessibilityElementsHidden else { return false }
    budget -= 1
    if let view = object as? UIView, !ViewVisibilityObserver.isShown(view) { return false }
    if object.isAccessibilityElement,
       !object.accessibilityTraits.intersection([.button, .link, .adjustable, .keyboardKey]).isEmpty,
       object.accessibilityFrame.contains(point) { return true }
    guard budget > 0 else { return false }
    if let elements = object.accessibilityElements {
      for case let child as NSObject in elements.prefix(48) {
        guard budget > 0 else { break }
        if controlElement(child, at: point, budget: &budget, depth: depth + 1) { return true }
      }
    } else {
      let count = object.accessibilityElementCount()
      if count != NSNotFound, count > 0 {
        for index in 0..<min(count, 48) {
          guard budget > 0 else { break }
          if let child = object.accessibilityElement(at: index) as? NSObject,
             controlElement(child, at: point, budget: &budget, depth: depth + 1) { return true }
        }
      }
    }
    return false
  }

  static func isTopPage(_ controller: TranscriptListViewController) -> Bool {
    guard controller.isViewLoaded, !controller.isListHidden, !controller.isSceneInBackground,
          let window = controller.view.window, window.windowScene?.activationState == .foregroundActive,
          !controller.traitCollection.isScreenCovered, ViewVisibilityObserver.isShown(controller.view),
          window.rootViewController?.presentedViewController == nil else { return false }
    var responder: UIResponder? = controller
    while let current = responder {
      if let container = current as? TranscriptTouchContainer {
        guard let page = container.settledTranscriptPage,
              controller.view.isDescendant(of: page) else { return false }
      }
      responder = current.next
    }
    return true
  }

}
