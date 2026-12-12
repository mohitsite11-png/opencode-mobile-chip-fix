import XCTest

/// Where a UI test taps a control (OC-471, docs/architecture.md "Tap
/// targets"). Every control on `TapAudit.controls` is tapped at its centre
/// or one of its 0.1 / 0.9 inset corners, turn by turn, so ordinary UI tests
/// exercise the edges of each target as well as `TapTargetAuditTests` does.
/// A tap at a corner that misses fails the test that made it, not a later
/// release.
enum TapPoint: CaseIterable {
  case centre, topLeft, topRight, bottomLeft, bottomRight

  var offset: CGVector {
    switch self {
    case .centre: CGVector(dx: 0.5, dy: 0.5)
    case .topLeft: CGVector(dx: 0.1, dy: 0.1)
    case .topRight: CGVector(dx: 0.9, dy: 0.1)
    case .bottomLeft: CGVector(dx: 0.1, dy: 0.9)
    case .bottomRight: CGVector(dx: 0.9, dy: 0.9)
    }
  }
}

@MainActor
enum TapAudit {
  /// The controls `TapTargetAuditTests` audits, by accessibility identifier
  /// or label. Shared taps rotate through their corners.
  static let controls: Set<String> = [
    "session-title", "session-menu", "Open sessions",
    "drawer-call", "Dictate message", "Send message", "Steer message", "Stop",
    "composer-model", "attachment-menu-button",
    "request-deny", "request-allow-once", "request-always", "request-next", "request-send", "request-custom",
    "background-activity", "New Session", "drawer-search",
  ]
  static let prefixes = ["request-option-"]

  private static var turn = 0

  /// Each test starts on the centre, whatever ran before it.
  static func reset() { turn = 0 }

  static func covers(_ element: XCUIElement) -> Bool {
    guard element.exists else { return false }
    let names = [element.identifier, element.label]
    return names.contains(where: controls.contains)
      || names.contains { name in prefixes.contains(where: name.hasPrefix) }
  }

  /// The next point for an audited control: centre, then each corner.
  static func nextPoint(for element: XCUIElement) -> TapPoint {
    guard covers(element) else { return .centre }
    defer { turn += 1 }
    return TapPoint.allCases[turn % TapPoint.allCases.count]
  }
}

extension XCUIElement {
  /// Taps where the control is drawn, without XCTest's hittability check
  /// (which calls some controls under glass or the keyboard's accessory
  /// unhittable). An audited control takes its next centre-or-corner turn.
  @MainActor
  func tapDrawn(at point: TapPoint? = nil) {
    coordinate(withNormalizedOffset: (point ?? TapAudit.nextPoint(for: self)).offset).tap()
  }
}
