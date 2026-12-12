import Foundation
import XCTest

/// Settings › Developer › Server Details (OC-513, D-125
/// Overview Tiles) as a recorded tour for `scripts/lab-compare.sh`: the
/// failed server's full error, Retry from its banner, the MCP tray with
/// Connect and a server that needs sign-in, then the searchable skills.
/// A build without the row taps the Developer title instead, so every mark
/// lands on both sides.
@MainActor
final class ServerDetailsLabTests: SessionLabUITestCase {
  private var settingsBar: XCUIElement { app.navigationBars["Settings"] }
  private var developerBar: XCUIElement { app.navigationBars["Developer"] }

  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

  func testServerDetailsTour() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: ["-tuning-enabled", "NO"])
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    tap(app.buttons["settings-developer"])
    XCTAssertTrue(developerBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))

    let row = app.buttons["settings-server-details"]
    for _ in 0..<3 where row.exists && !row.isHittable { app.swipeUp() }
    try await markSyncPoint()
    guard row.exists else {
      // Main: each mark still needs a touch to flash on, so tap the title.
      let title = developerBar.staticTexts["Developer"]
      tap(title)
      for _ in 0..<4 {
        try await Task.sleep(for: .seconds(2))
        try await markSyncPoint()
        tap(title)
      }
      try await Task.sleep(for: .seconds(2))
      try await markSyncEnd()
      return
    }
    tap(row)
    let sentry = element("server-details-banner-sentry")
    XCTAssertTrue(sentry.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(3))

    // The failed server's full error, in its tray.
    try await markSyncPoint()
    tap(sentry)
    XCTAssertTrue(element("server-details-error").waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(3))
    tap(element("server-details-tray-close"))
    try await waitUntil(timeout: 5) { !self.element("server-details-error").exists }
    try await Task.sleep(for: .seconds(1))

    // Retry from the banner: it leaves and the ring connects.
    try await markSyncPoint()
    tap(element("server-details-banner-action-sentry"))
    try await waitUntil(timeout: 8) { !self.element("server-details-banner-sentry").exists }
    try await Task.sleep(for: .seconds(2.5))

    // The MCP tray: Connect playwright, then the server that needs sign-in.
    try await markSyncPoint()
    tap(element("server-details-mcp"))
    let connect = element("server-details-row-action-playwright")
    XCTAssertTrue(connect.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))
    tap(connect)
    try await Task.sleep(for: .seconds(3))
    tap(element("server-details-row-linear"))
    XCTAssertTrue(element("server-details-action").waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2.5))
    tap(element("server-details-tray-close"))
    try await waitUntil(timeout: 5) { !self.element("server-details-action").exists }
    try await Task.sleep(for: .seconds(1))

    // Skills, searched.
    try await markSyncPoint()
    tap(element("server-details-skills"))
    let search = app.searchFields.firstMatch
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))
    tap(search)
    search.typeText("motion")
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncEnd()
  }
}
