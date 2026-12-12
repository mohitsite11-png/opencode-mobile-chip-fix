// test-tier: drawer
import XCTest

/// A tester on build 525: dragging a text selection's handle in the
/// transcript "almost always" opened the drawer instead. The handle's drag
/// carries no hold, so the drawer's pan took it; now a touch on a handle is
/// the handle's, even at the leading edge.
@MainActor
final class DrawerTextSelectionLabTests: SessionLabUITestCase {
  private var closeCard: XCUIElement { app.buttons["Close session list"] }
  private var keyboardTrace: XCUIElement { app.descendants(matching: .any)["drawer-keyboard-trace"] }

  private func trace() -> [String: CGFloat] { labValues(keyboardTrace) }

  private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
  }

  func testDraggingASelectionHandleGrowsTheSelectionAndLeavesTheDrawerShut() async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-keyboard-trace"]
    )
    // A paragraph of agent prose starting at the reading margin, so its start
    // handle sits inside the drawer's edge zone.
    let line = app.staticTexts["The fixture controls the conversation. You are looking at the actual native renderer."]
    XCTAssertTrue(line.waitForExistence(timeout: 10))
    try await waitUntilStill([line])
    let window = app.frame
    let opensBefore = trace()["opens"] ?? 0

    for round in 0..<2 {
      line.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.3)).press(forDuration: 1.0)
      try await Task.sleep(for: .milliseconds(500))
      let pressed = XCTAttachment(screenshot: app.screenshot())
      pressed.name = "after the long press on \(line.label.prefix(40))"
      pressed.lifetime = .keepAlways
      add(pressed)
      var selected = trace()
      let first = selected["selection"] ?? 0
      XCTAssertGreaterThan(first, 0, "Round \(round + 1): the long press selected text: \(selected)")
      guard first > 0 else { return }

      // The end handle, dragged rightward along its line.
      let end = CGPoint(x: selected["selectionEndX"] ?? 0, y: selected["selectionEndY"] ?? 0)
      // Along its line, or onto the next where the line has no room left.
      let target = end.x < window.width - 80 ? at(min(end.x + 140, window.width - 12), end.y) : at(window.width * 0.4, end.y + 24)
      at(end.x, end.y).press(forDuration: 0.05, thenDragTo: target, withVelocity: 400, thenHoldForDuration: 0.2)
      try await Task.sleep(for: .milliseconds(500))
      selected = trace()
      XCTAssertGreaterThan(selected["selection"] ?? 0, first, "Round \(round + 1): dragging the end handle grew the selection: \(selected)")
      XCTAssertFalse(closeCard.exists, "Round \(round + 1): the drawer stayed shut")
      XCTAssertEqual(selected["opens"] ?? 0, opensBefore, "Round \(round + 1): the drawer never moved: \(selected)")

      // Tap away to clear it before the next round.
      at(window.width * 0.5, window.height * 0.15).tap()
      let deadline = Date().addingTimeInterval(3)
      while Date() < deadline, (trace()["selection"] ?? 0) > 0 { try await Task.sleep(for: .milliseconds(200)) }
    }
  }
}
