import CoreFoundation
import Foundation
import notify
import XCTest

/// The in-app browser: open a page from a reply, read it, follow a link and
/// go back, ask about it, then return to the session and hold a link
/// (`--test BrowserCompareTests/testPushIn`). It does only what both builds
/// can: whichever controls the page has.
@MainActor
final class BrowserCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_BROWSER_LOOPBACK"] = "1"
    environment["OPENCODE_LAB_EXPERIMENTS"] = "in-app-browser"
    return environment
  }

  func testPushIn() async throws {
    try await start(mode: "browser", expectsReview: false, sessionTitle: "Session rendering lab")
    let link = app.links["Links that keep the conversation open"]
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    let page = app.webViews.firstMatch
    try await Task.sleep(for: .seconds(1))

    // Open the page.
    try await markSyncPoint()
    link.tap()
    XCTAssertTrue(page.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(2.2))

    // Read down, then back up.
    try await markSyncPoint()
    page.swipeUp(velocity: .slow)
    try await Task.sleep(for: .seconds(1.4))
    try await markSyncPoint()
    page.swipeDown(velocity: .slow)
    try await Task.sleep(for: .seconds(1.4))

    // Follow a link in the page, then go back with the edge swipe.
    let notes = page.links["page reader notes"]
    if notes.waitForExistence(timeout: 3) {
      try await markSyncPoint()
      notes.tap()
      try await Task.sleep(for: .seconds(1.8))
      try await markSyncPoint()
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
      try await Task.sleep(for: .seconds(1.8))
    }

    // Back to the session: the page's back button, or the old page's bar.
    try await markSyncPoint()
    if app.buttons["browser-pop"].exists {
      app.buttons["browser-pop"].tap()
    } else if app.buttons["browser-collapse"].exists {
      app.buttons["browser-collapse"].tap()
      if app.buttons["browser-bar-close"].waitForExistence(timeout: 3) {
        try await Task.sleep(for: .seconds(0.8))
        app.buttons["browser-bar-close"].tap()
      }
    }
    try await Task.sleep(for: .seconds(1.8))

    // Hold the link.
    XCTAssertTrue(link.waitForExistence(timeout: 5))
    try await markSyncPoint()
    link.press(forDuration: 1.2)
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    if app.buttons["Copy Link"].exists {
      app.buttons["Copy Link"].tap()
    } else {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    }
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncEnd()
  }
}
