import UIKit

/// Rules for a downward swipe on the focused composer dismissing the keyboard,
/// and an upward swipe on the unfocused composer pulling it up.
nonisolated enum ComposerSwipeDown {
  static let minimumDistance: CGFloat = 18
  static let predictedDistance: CGFloat = 60
  static let minimumFlingDistance: CGFloat = 10
  static let verticalRatio: CGFloat = 1.3

  static func shouldDismissKeyboard(
    translation: CGSize,
    predictedEndTranslation: CGSize = .zero,
    isFocused: Bool,
    isHoldingMic: Bool = false,
    isScrollingUp: Bool = false
  ) -> Bool {
    guard isFocused, !isHoldingMic, !isScrollingUp else { return false }
    let dy = translation.height
    let dx = translation.width
    guard dy > 0, abs(dy) > abs(dx) * verticalRatio else { return false }
    return dy >= minimumDistance || (dy >= minimumFlingDistance && predictedEndTranslation.height >= predictedDistance)
  }

  static func shouldFocusKeyboard(
    translation: CGSize,
    predictedEndTranslation: CGSize = .zero,
    velocityY: CGFloat? = nil,
    isFocused: Bool,
    isHoldingMic: Bool = false,
    isScrollingDown: Bool = false,
    minimumDistance: CGFloat = ComposerTunables.swipeUpDistance.value,
    minimumFlickVelocity: CGFloat = ComposerTunables.swipeUpVelocity.value
  ) -> Bool {
    guard !isFocused, !isHoldingMic, !isScrollingDown else { return false }
    let dy = translation.height
    let dx = translation.width
    guard dy < 0, abs(dy) > abs(dx) * verticalRatio else { return false }
    let distance = -dy
    if distance >= minimumDistance { return true }
    guard distance >= minimumFlingDistance else { return false }
    if let velocityY { return -velocityY >= minimumFlickVelocity }
    let predictedExtra = max(0, -(predictedEndTranslation.height - dy))
    return predictedExtra >= minimumFlickVelocity * 0.15 || -predictedEndTranslation.height >= max(predictedDistance, minimumDistance)
  }

  /// Whether a drag on the text belongs to the text view, so no swipe acts
  /// on it: it started on or near the selection (its handles sit at its
  /// edges), the finger rested before moving (the loupe, a selection's
  /// lift), or one of the text view's own gestures took it (a handle, the
  /// loupe, a double-tap drag).
  static func textOwnsDrag(startsOnSelection: Bool, heldFor: TimeInterval, holdBegan: Bool, textGestureBegan: Bool) -> Bool {
    startsOnSelection || textGestureBegan || BackSwipeRules.yieldsToHold(heldFor: heldFor, holdBegan: holdBegan)
  }

  /// Whether `point` is on or near one of a selection's rects.
  static func selectionClaims(_ point: CGPoint, selectionRects: [CGRect], reach: CGFloat = BackSwipeRules.selectionHandleReach) -> Bool {
    selectionRects.contains { rect in
      !rect.isNull && !rect.isInfinite && rect.insetBy(dx: -reach, dy: -reach).contains(point)
    }
  }
}

/// Whether a drag over the composer belongs to a control inside it (the
/// level, +, a held mic, an open panel). Decided once, as the drag first
/// reports, and kept through its last callback: the control's own gesture
/// can end first, and the drag must not pass to the keyboard's dismissal.
@MainActor
final class ComposerSwipeOwnership {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var start: CGPoint?
  private var focusedStart: CGPoint?
  private var yields = false
  private var focusedAtStart = false

  /// `yieldsNow` is read only for a drag not seen before. Once the text
  /// view claims the drag (`textClaims`, a selection's handle or the
  /// loupe), it stays yielded through its last callback.
  func yields(startLocation: CGPoint, isFocused: Bool = false, textClaims: Bool = false, yieldsNow: @autoclosure () -> Bool) -> Bool {
    if start != startLocation {
      start = startLocation
      focusedStart = startLocation
      focusedAtStart = isFocused
      yields = yieldsNow()
    }
    if textClaims { yields = true }
    return yields
  }

  func beganFocused(startLocation: CGPoint, isFocused: Bool) -> Bool {
    if focusedStart != startLocation {
      focusedStart = startLocation
      focusedAtStart = isFocused
    }
    return focusedAtStart
  }

  /// The drag ended: the next one decides afresh.
  func ended() {
    start = nil
    focusedStart = nil
    yields = false
    focusedAtStart = false
  }
}
