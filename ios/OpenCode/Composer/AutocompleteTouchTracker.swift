import CoreGraphics

/// Tells a tap on an autocomplete row from a drag that scrolls the list
/// (OC-474). A touch is a tap until it moves past `tapSlop`; from then on it
/// only scrolls, and lifting it picks nothing.
nonisolated struct AutocompleteTouchTracker: Equatable, Sendable {
  /// UIKit's tap allowance (`UITapGestureRecognizer`'s allowable movement).
  static let tapSlop: CGFloat = 10

  private(set) var start: CGPoint?
  private(set) var isScrolling = false
  private var lastY: CGFloat = 0

  /// Follows the finger; returns how far to scroll once the touch is a drag.
  /// Scrolling starts where the touch crossed the slop, so content never jumps.
  mutating func move(start touchStart: CGPoint, to location: CGPoint) -> CGFloat? {
    if start != touchStart {
      self = Self()
      start = touchStart
    }
    guard isScrolling else {
      guard Self.distance(touchStart, location) > Self.tapSlop else { return nil }
      isScrolling = true
      lastY = location.y
      return nil
    }
    let dy = location.y - lastY
    lastY = location.y
    return dy == 0 ? nil : dy
  }

  /// Ends the touch; returns where it lifted when it was a tap.
  mutating func end(start touchStart: CGPoint, at location: CGPoint) -> CGPoint? {
    let wasScrolling = isScrolling && start == touchStart
    self = Self()
    guard !wasScrolling, Self.distance(touchStart, location) <= Self.tapSlop else { return nil }
    return location
  }

  /// The selectable, settled row under `point` (list-local coordinates).
  static func selectableRow(at point: CGPoint, in rows: [AutocompleteSimulation.DrawnRow]) -> String? {
    rows.last { row in
      row.item.isSelectable && !row.isLeaving && row.alpha > 0.5 && row.rect.contains(point)
    }?.id
  }

  private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
    hypot(b.x - a.x, b.y - a.y)
  }
}
