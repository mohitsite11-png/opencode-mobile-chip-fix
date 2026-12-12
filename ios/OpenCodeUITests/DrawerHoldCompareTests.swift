import XCTest

/// Holding a drawer row for `scripts/lab-compare.sh`, unchanged on both
/// builds: a recent row, then a pinned one, each held until its menu opens
/// and closed with a tap beside the drawer. Run against
/// `scripts/gauntlet-fixture.py` (`--env GAUNTLET_PORT=4120`).
@MainActor
final class DrawerHoldCompareTests: GauntletUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }
  override var serverURL: String {
    "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["GAUNTLET_PORT"] ?? "4120")
  }

  /// Touches go through SpringBoard, so XCUITest waits for it to idle rather
  /// than for the app, which never reports idle while a pin's menu is up.
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
  private func screen(_ point: CGPoint) -> XCUICoordinate {
    springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
  }
  private var away: XCUICoordinate {
    let window = app.windows.firstMatch.frame
    return screen(CGPoint(x: window.width * 0.97, y: window.height * 0.96))
  }

  func testHoldRecentAndPinnedRows() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    if !status(id(6)).contains("Pinned") {
      drawerRow(id(6)).press(forDuration: 0.8)
      tap(app.buttons["Pin"])
      try await waitUntil(timeout: 2) { self.status(self.id(6)).contains("Pinned") }
    }
    try await Task.sleep(for: .seconds(1.5))

    for session in [id(3), id(6)] {
      let row = drawerRow(session)
      try await waitUntilStill([row])
      try await markSyncPoint()
      screen(CGPoint(x: row.frame.midX, y: row.frame.midY)).press(forDuration: 1.0)
      XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 3))
      try await Task.sleep(for: .seconds(2))
      try await markSyncPoint()
      away.tap()
      try await waitUntil(timeout: 3) { !self.app.buttons["Delete"].exists }
      try await Task.sleep(for: .seconds(1.2))
    }
    try await markSyncEnd()
  }
}
