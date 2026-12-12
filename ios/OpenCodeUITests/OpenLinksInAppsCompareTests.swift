import CoreFoundation
import Foundation
import notify
import XCTest

/// Open Links in Apps with the In-App Browser on
/// (`--test OpenLinksInAppsCompareTests/testTapThenHold`): tap a reply's link,
/// then hold it and choose Open in App Browser where offered (Copy Link where
/// not). The lab stands in for an installed app: by default one claims every
/// link; `--env LAB_COMPARE_UNIVERSAL_LINKS=none` records the fallback.
@MainActor
final class OpenLinksInAppsCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_BROWSER_LOOPBACK"] = "1"
    environment["OPENCODE_LAB_EXPERIMENTS"] = "in-app-browser,open-links-in-apps"
    environment["OPENCODE_LAB_UNIVERSAL_LINKS"] = ProcessInfo.processInfo.environment["LAB_COMPARE_UNIVERSAL_LINKS"] ?? "all"
    return environment
  }

  func testTapThenHold() async throws {
    try await start(mode: "browser", expectsReview: false, sessionTitle: "Session rendering lab")
    let link = app.links["Links that keep the conversation open"]
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))

    // Tap: an app takes it, or the page opens here.
    try await markSyncPoint()
    link.tap()
    try await Task.sleep(for: .seconds(2.2))
    try await markSyncPoint()
    if app.buttons["browser-pop"].exists { app.buttons["browser-pop"].tap() }
    try await Task.sleep(for: .seconds(1.6))

    // Hold: the menu, then the in-app browser where it's offered.
    XCTAssertTrue(link.waitForExistence(timeout: 5))
    try await markSyncPoint()
    link.press(forDuration: 1.2)
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    if app.buttons["Open in App Browser"].exists {
      app.buttons["Open in App Browser"].tap()
    } else if app.buttons["Copy Link"].exists {
      app.buttons["Copy Link"].tap()
    }
    try await Task.sleep(for: .seconds(2.4))
    try await markSyncEnd()
  }
}
