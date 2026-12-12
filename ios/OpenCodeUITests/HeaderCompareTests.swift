import XCTest

/// The session header's title capsule for `scripts/lab-compare.sh`, unchanged
/// on both builds: the lab session's title, renamed to a long title that
/// truncates and then a short one, through the Session sheet the title opens.
@MainActor
final class HeaderCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private var title: XCUIElement { app.buttons["session-title"] }

  private var sheet: XCUIElement { app.descendants(matching: .any)["session-sheet"] }

  /// Through the Session sheet, which the title opens: the header's menu
  /// sometimes drops the tap on its items.
  private func rename(to newTitle: String) async throws {
    try await markSyncPoint()
    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    let sheetTitle = app.buttons["session-sheet-title"]
    try await waitUntil(timeout: 5) { sheetTitle.isHittable }
    try await Task.sleep(for: .milliseconds(800))
    try await markSyncPoint()
    tap(sheetTitle)
    let alert = app.alerts["Rename Session"]
    let field = alert.textFields.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    // The trailing end first, so the deletes clear the whole title.
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
    let current = field.value as? String ?? ""
    field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + newTitle)
    let confirm = alert.buttons["Rename"]
    try await waitUntil(timeout: 5) { confirm.isHittable }
    try await markSyncPoint()
    tap(confirm)
    try await waitUntil(timeout: 5) { self.title.label.hasPrefix(newTitle) }
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    sheet.swipeDown(velocity: .fast)
    try await waitUntil(timeout: 5) { !self.sheet.exists }
    try await Task.sleep(for: .seconds(1.5))
  }

  func testTitleCapsule() async throws {
    try await start(mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab")
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await waitUntilStill([title])
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1.5))

    try await rename(to: "Fix the flaky upload test when three photos are picked at once")
    try await rename(to: "Login")

    try await markSyncEnd()
  }
}
