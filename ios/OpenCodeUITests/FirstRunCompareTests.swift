// test-tier: settings
import Foundation
import XCTest

/// The 2026-10-21 first-run audit's screens for `scripts/lab-compare.sh`, run unchanged on
/// both builds from a fresh install (no saved servers). Where a build lacks a control, the
/// same touch lands somewhere harmless so every mark lands on both sides.
@MainActor
final class FirstRunCompareTests: FixtureUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
    continueAfterFailure = true
  }

  private func launchFresh() {
    launch(arguments: ["-tuning-enabled", "NO"], environment: ["OPENCODE_PASSWORD": "", "OPENCODE_LAB_FRESH_INSTALL": "1"])
  }

  /// Finding 4 (and the welcome copy): the welcome as a new user sees it.
  func testWelcome() async throws {
    launchFresh()
    XCTAssertTrue(app.buttons["Scan Pairing Code"].waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(4))
    try await markSyncEnd()
  }

  /// Finding 9: Paste with an empty clipboard.
  func testWelcomePasteEmptyClipboard() async throws {
    launchFresh()
    let paste = app.buttons.matching(NSPredicate(format: "label == 'Paste'")).firstMatch
    XCTAssertTrue(paste.waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    paste.tap()
    // If something is on the simulator's clipboard, decline it: the app then reads nothing.
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let decline = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
    if decline.waitForExistence(timeout: 1.5) { decline.tap() }
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }
}
