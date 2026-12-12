import Foundation
import XCTest

/// Experimental → In-App Notices against the session lab's other sessions
/// (`/lab/other-session`): the drawer button names "Upload tests" when it
/// asks for a permission and "Fix login flow" when its run finishes, then
/// folds back into its dot.
@MainActor
final class InAppNoticeLabTests: SessionLabUITestCase {
  private var mode: String?

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    if let mode { environment["OPENCODE_LAB_IN_APP_NOTICES"] = mode }
    return environment
  }

  private var notice: XCUIElement { app.buttons["drawer-notice"] }

  private func otherSession(_ action: String, ms: Int? = nil) async throws {
    var body: [String: Any] = ["action": action]
    if let ms { body["ms"] = ms }
    _ = try await fixture(path: "/lab/other-session", body: body)
  }

  /// The lab session on screen, with the other two sessions listed and read.
  private func startLab(mode: String?, appearance: String = "dark", uploadTitle: String? = nil) async throws {
    self.mode = mode
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments(appearance))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    var add: [String: Any] = ["action": "add"]
    if let uploadTitle { add["title"] = uploadTitle }
    _ = try await fixture(path: "/lab/other-session", body: add)
    // Listed, then back to the lab session, with the drawer shut.
    try await openDrawer()
    XCTAssertTrue(drawerRow("ses_lab_other_login").waitForExistence(timeout: 10))
    XCTAssertTrue(drawerRow("ses_lab_other_upload").exists)
    tap(drawerRow("ses_approval_root"))
    try await waitUntil(timeout: 5) { !self.drawerRow("ses_approval_root").isHittable }
    try await Task.sleep(for: .seconds(1))
  }

  func testAllUpdatesNamesARequestThenAFinishedRun() async throws {
    try await startLab(mode: "all")
    let resting = button("Open sessions").frame

    try await otherSession("input")
    XCTAssertTrue(notice.waitForExistence(timeout: 8))
    XCTAssertEqual(notice.label, "Upload tests, Needs your input")
    try await waitUntilStill([notice])
    XCTAssertGreaterThan(notice.frame.width, 150, "The button grew into a label")
    assertNoticeOnScreen(buttonAt: resting)
    capture("needs-input")
    try await waitUntil(timeout: 9) { !self.notice.exists || !self.notice.isHittable }
    XCTAssertEqual(button("Open sessions").value as? String, "A session needs your input", "It folds back into its dot")

    try await otherSession("done", ms: 800)
    XCTAssertTrue(notice.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 3) { self.notice.label == "Fix login flow, Done" }
    capture("done")

    // Tapping it opens that session.
    tap(notice)
    XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == 'session-title' AND label CONTAINS 'Fix login flow'")).firstMatch
      .waitForExistence(timeout: 8))
  }

  /// A long session name truncates inside the capsule, which stays where the
  /// button was and stops short of the … menu.
  func testLongSessionNameTruncatesOnScreen() async throws {
    let title = "Refactor the authentication middleware so expired refresh tokens retry exactly once"
    try await startLab(mode: "needs-input", uploadTitle: title)
    let drawer = button("Open sessions")
    let resting = drawer.frame

    try await otherSession("input")
    XCTAssertTrue(notice.waitForExistence(timeout: 8))
    XCTAssertEqual(notice.label, "\(title), Needs your input")
    // Sampled while it grows, then once it has settled.
    for _ in 0..<6 {
      assertNoticeOnScreen(buttonAt: resting)
      try await Task.sleep(for: .milliseconds(80))
    }
    try await waitUntilStill([notice])
    assertNoticeOnScreen(buttonAt: resting)
    capture("long-name")
  }

  /// The capsule grows rightwards from the drawer button, fully on screen, and
  /// stops short of the header's trailing controls (Kit, 544: it slid off the left edge).
  /// `resting` is the drawer button's frame before the notice arrived.
  private func assertNoticeOnScreen(buttonAt resting: CGRect, file: StaticString = #filePath, line: UInt = #line) {
    let screen = app.windows.firstMatch.frame
    let drawer = button("Open sessions").frame
    let label = notice.frame
    XCTAssertGreaterThanOrEqual(resting.minX, screen.minX, "The button rests on screen", file: file, line: line)
    XCTAssertEqual(drawer.minX, resting.minX, accuracy: 1, "The capsule starts where the button was", file: file, line: line)
    XCTAssertEqual(label.minX, resting.maxX, accuracy: 1, "The label follows the glyph", file: file, line: line)
    XCTAssertLessThanOrEqual(label.maxX, screen.maxX, "The label stays on screen", file: file, line: line)
    let menu = app.buttons["session-menu"]
    if menu.exists {
      XCTAssertLessThanOrEqual(label.maxX, menu.frame.minX, "The label stops short of the … menu", file: file, line: line)
    }
  }

  func testNeedsYourInputOnlyStaysQuietWhenARunFinishes() async throws {
    try await startLab(mode: "needs-input")
    try await otherSession("done", ms: 500)
    try await Task.sleep(for: .seconds(3))
    XCTAssertFalse(notice.exists, "Done is quiet in this mode")
    XCTAssertEqual(button("Open sessions").value as? String, "Unread sessions")

    try await otherSession("input")
    XCTAssertTrue(notice.waitForExistence(timeout: 8))
    XCTAssertEqual(notice.label, "Upload tests, Needs your input")
  }

  func testOffShowsOnlyTheDot() async throws {
    try await startLab(mode: nil)
    try await otherSession("input")
    try await waitUntil(timeout: 8) { self.button("Open sessions").value as? String == "A session needs your input" }
    XCTAssertFalse(notice.exists)
  }
}

extension LabCompareTests {
  /// In-App Notices: another session asks for input, then another finishes.
  /// Run with `--env OPENCODE_LAB_IN_APP_NOTICES=needs-input|all` against a
  /// build with it off.
  func testInAppNotices() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(3))
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    try await Task.sleep(for: .seconds(8))
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 1000])
    try await Task.sleep(for: .seconds(7))
    try await markSyncEnd()
  }
}
