import XCTest

/// D-133 Count to Check: reading the last card closes Catch Up itself, back
/// to the drawer, whose Catch Up row reads All Caught Up, rests, then folds
/// away (`OpenCode/Drawer/CatchUpFinish.swift`).
@MainActor
final class CatchUpFinishLabTests: SessionLabUITestCase {
  /// D-133: reading the last card closes Catch Up itself, back to the
  /// drawer, whose Catch Up row reads All Caught Up, rests, then folds away.
  func testFinishingCatchUpClosesItAndTheRowReadsAllCaughtUp() async throws {
    continueAfterFailure = false
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    // Two plainly unread sessions: nothing waits on a request once they're read.
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .seconds(1.5))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }
    try await waitUntilStill([catchUp])
    tap(catchUp)

    let remaining = app.staticTexts["catch-up-remaining"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    let markRead = app.buttons["Mark as Read"]
    XCTAssertTrue(markRead.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
    tap(markRead)
    try await waitUntil(timeout: 3) { remaining.label == "1 Left" }
    try await Task.sleep(for: .milliseconds(800))
    tap(markRead)

    // No All Caught Up page: Catch Up closes itself, back to the drawer.
    let leave = app.buttons["Leave Catch Up"]
    try await waitUntil(timeout: 3) { !leave.exists }
    XCTAssertFalse(app.buttons["catch-up-finished-done"].exists)
    let row = app.descendants(matching: .any).matching(identifier: "drawer-catch-up").firstMatch
    try await waitUntil(timeout: 3) { row.exists && row.label == "All Caught Up" }
    XCTAssertFalse(catchUp.exists, "the finished row isn't a button to open an empty Catch Up")
    try await Task.sleep(for: .seconds(1.5))
    capture("catch-up-all-caught-up-row")

    // It rests, then folds away like any shortcut.
    try await waitUntil(timeout: 8) { !row.exists }
  }
}

/// The finish for `scripts/lab-compare.sh`: builds from before D-133 end on
/// the All Caught Up page and its Done button.
///
///     ~/bin/mac-sim-lease -- scripts/lab-compare.sh anomaly/main . \
///       --test CatchUpFinishCompareTests/testCatchUpFinish
@MainActor
final class CatchUpFinishCompareTests: SessionLabUITestCase {
  /// D-133 Count to Check: the last card closes Catch Up itself (before:
  /// the All Caught Up page and its Done button), and the drawer's Catch Up
  /// row rolls 1→0, draws the check, reads All Caught Up, rests and folds.
  func testCatchUpFinish() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    // Two plainly unread sessions: nothing waits on a request once they're read.
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .seconds(1.5))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }
    try await waitUntilStill([catchUp])
    try await Task.sleep(for: .seconds(0.8))

    tap(catchUp)
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))

    let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.2))

    // Synced on the last swipe alone: the finish is what's compared, and a
    // busy recorder that drops one side's short flash breaks the cut.
    try await markSyncPoint()
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(6.5))
    try await markSyncEnd()
  }
}
