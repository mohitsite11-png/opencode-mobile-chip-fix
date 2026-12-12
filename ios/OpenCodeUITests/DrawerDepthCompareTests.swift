import XCTest

/// The drawer's depth for `scripts/lab-compare.sh`, unchanged on both builds:
/// slow drags open and shut, a drag released short of halfway, and the
/// drawer button and the muted card, so the list behind the card shows its
/// scale and dim throughout each motion, not only at rest.
@MainActor
final class DrawerDepthCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private func point(_ x: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.55))
  }

  func testDrawerOpensAndClosesWithDepth() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    let open = button("Open sessions")
    XCTAssertTrue(open.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))

    for _ in 0..<2 {
      try await markSyncPoint()
      point(0.06).press(forDuration: 0.05, thenDragTo: point(0.86), withVelocity: 240, thenHoldForDuration: 0.15)
      try await Task.sleep(for: .seconds(1))
      XCTAssertTrue(app.buttons["Close session list"].exists, "The drag opened the drawer")
      XCTAssertFalse(open.exists)
      try await markSyncPoint()
      point(0.9).press(forDuration: 0.05, thenDragTo: point(0.1), withVelocity: 240, thenHoldForDuration: 0.15)
      XCTAssertTrue(open.waitForExistence(timeout: 5))
      try await Task.sleep(for: .seconds(1))
    }

    // Released short of halfway: it falls back shut.
    try await markSyncPoint()
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.3), withVelocity: 120, thenHoldForDuration: 0.4)
    XCTAssertTrue(open.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))

    // The button opens it; a tap on the muted card closes it.
    try await markSyncPoint()
    tap(open)
    let cover = app.buttons["Close session list"]
    XCTAssertTrue(cover.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(cover)
    XCTAssertTrue(open.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }
}
