import QuartzCore
import UIKit

/// Internal builds: what each drawer row hold did, for the Troubleshooting
/// export. A hold that opens its menu but never drags logs
/// `drawer_hold_no_drag`: whether UIKit asked for the row's items and lifted
/// it, any drag session still open, the list's drag state, and the trail of
/// drag events since the last drag began, however long ago that was. UIKit
/// asking to add to a session already under way logs `drawer_drag_add`; a
/// drag that began but that the drawer isn't drawing logs
/// `drawer_drag_unmounted`. Lines carry session IDs, counts and timings,
/// never titles. Open sessions are this list's; `drawer_drag_add` with none
/// open points at a session from elsewhere (the transcript, another window).
@MainActor
final class DrawerDragDiagnostics {
  struct Hold: Equatable {
    var sessionID: String
    var menuShown = false
    var itemsAsked = false
    var addAsked = false
    var previewFailed = false
    /// How the lift animation ended: `end`, `cancel`, or `none` yet.
    var lift = "none"
  }

  static let trailLimit = 24

  private(set) var hold: Hold?
  /// Sessions this list began that UIKit hasn't ended.
  private(set) var openSessions = 0
  /// Drag events since the last drag began (that one first), oldest first.
  private(set) var trail: [String] = []
  private var lastBegan: CFTimeInterval?
  private let isEnabled: Bool
  private let now: () -> CFTimeInterval
  private let log: (_ line: String, _ isError: Bool) -> Void

  init(
    isEnabled: Bool = InternalBuild.isEnabled,
    now: @escaping () -> CFTimeInterval = CACurrentMediaTime,
    log: @escaping (_ line: String, _ isError: Bool) -> Void = { line, isError in
      if isError { AppLog.app.error(line) } else { AppLog.app.notice(line) }
    }
  ) {
    self.isEnabled = isEnabled
    self.now = now
    self.log = log
  }

  /// A new finger on a row; a second finger on the same hold isn't one.
  func touchBegan(_ sessionID: String, first: Bool) {
    guard isEnabled, first else { return }
    hold = Hold(sessionID: sessionID)
  }

  func itemsAsked(_ sessionID: String) {
    guard isEnabled else { return }
    ensureHold(sessionID)
    hold?.itemsAsked = true
  }

  /// The row couldn't give UIKit a preview to lift, which stops the lift.
  func liftPreviewFailed(_ sessionID: String) {
    guard isEnabled else { return }
    ensureHold(sessionID)
    hold?.previewFailed = true
    record("no lift preview \(sessionID)")
  }

  func liftEnded(_ sessionID: String, position: UIViewAnimatingPosition) {
    guard isEnabled, hold?.sessionID == sessionID else { return }
    hold?.lift = position == .end ? "end" : "cancel"
  }

  func menuShown(_ sessionID: String) {
    guard isEnabled else { return }
    ensureHold(sessionID)
    hold?.menuShown = true
    record("menu \(sessionID)")
  }

  /// UIKit only asks to add to a session it thinks is still under way.
  func addAsked(_ sessionID: String, sessions: Int) {
    guard isEnabled else { return }
    ensureHold(sessionID)
    hold?.addAsked = true
    record("add \(sessionID) sessions=\(sessions)")
    log("drawer_drag_add session=\(sessionID) sessions=\(sessions) open=\(openSessions) sinceDrag=\(sinceDrag)", true)
  }

  func began(_ sessionID: String) {
    guard isEnabled else { return }
    openSessions += 1
    hold = nil
    lastBegan = now()
    // An earlier session that never ended keeps its trail.
    if openSessions == 1 { trail = [] }
    record("begin \(sessionID) open=\(openSessions)")
  }

  /// The drag began, but the drawer isn't drawing the row on the finger.
  func beganUnmounted(_ sessionID: String, listState: String) {
    guard isEnabled else { return }
    record("unmounted \(sessionID)")
    log("drawer_drag_unmounted session=\(sessionID) open=\(openSessions) list=[\(listState)] trail=[\(trailText)]", true)
  }

  func ended(_ operation: UIDropOperation) {
    guard isEnabled else { return }
    openSessions = max(openSessions - 1, 0)
    record("end op=\(operation.rawValue) open=\(openSessions)")
  }

  func record(_ event: String) {
    guard isEnabled else { return }
    let at = lastBegan.map { String(format: "+%.1fs", now() - $0) } ?? "+?"
    trail.append("\(at) \(event)")
    if trail.count > Self.trailLimit { trail.removeFirst(trail.count - Self.trailLimit) }
  }

  /// `sessionID`'s menu has closed. A hold that showed it and never dragged
  /// logs what UIKit did; it's an error when the lift couldn't have
  /// started: no items asked (a healthy hold always asks), no preview, the
  /// row's drag off, or a session UIKit still thinks is under way.
  func menuEnded(_ sessionID: String, dragEnabled: Bool, listState: String) {
    guard isEnabled, let hold, hold.sessionID == sessionID, hold.menuShown else { return }
    self.hold = nil
    let suspect = !hold.itemsAsked || hold.addAsked || hold.previewFailed || !dragEnabled || openSessions > 0
    log(
      "drawer_hold_no_drag session=\(sessionID) items=\(flag(hold.itemsAsked)) lift=\(hold.lift) preview=\(flag(!hold.previewFailed))"
        + " add=\(flag(hold.addAsked)) drag=\(flag(dragEnabled)) open=\(openSessions) sinceDrag=\(sinceDrag)"
        + " list=[\(listState)] trail=[\(trailText)]",
      suspect
    )
  }

  private func ensureHold(_ sessionID: String) {
    if hold?.sessionID != sessionID { hold = Hold(sessionID: sessionID) }
  }

  private func flag(_ value: Bool) -> Int { value ? 1 : 0 }

  private var trailText: String { trail.joined(separator: "; ") }

  private var sinceDrag: String {
    lastBegan.map { String(format: "%.0fs", now() - $0) } ?? "never"
  }
}

extension DrawerPinDrag {
  /// The list's drag state for `DrawerDragDiagnostics`, as flags and counts.
  var diagnosticState: String {
    func flag(_ value: Bool) -> Int { value ? 1 : 0 }
    return "active=\(flag(activeSessionID != nil)) link=\(flag(isDisplayLinkRunning)) committed=\(flag(hasCommittedDrop))"
      + " landing=\(flag(isLandingPlatter)) lifted=\(flag(drawsLiftedRow)) onLifted=\(flag(onSetLifted != nil))"
      + " springs=\(cellSprings.count) inWindow=\(flag(activeCollectionView?.window != nil))"
  }
}
