import CoreFoundation
import Foundation
import notify
import XCTest

extension LabCompareTests {
  /// Catch Up: opening the stack, dragging cards with the Slack-style progress
  /// ring, promoting the next card without header/composer jumps, and finishing
  /// the stack over the Drift field dot-matrix backdrop.
  func testCatchUpDrift() async throws {
    try await openLabSession("intro")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 200])
    try await Task.sleep(for: .seconds(1.5))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }
    try await waitUntilStill([catchUp])
    try await Task.sleep(for: .seconds(0.8))

    try await markSyncPoint()
    tap(catchUp)
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.4))

    let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))

    try await markSyncPoint()
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.4))

    try await markSyncPoint()
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.8))

    try await markSyncPoint()
    // Builds before D-133 end on an All Caught Up page with Done.
    if app.buttons["catch-up-finished-done"].exists { tap(app.buttons["catch-up-finished-done"]) }
    try await Task.sleep(for: .seconds(1.4))
    try await markSyncEnd()
  }

  /// Synchronized before/after comparison of Catch Up swipe release decisions:
  /// a short slow drag snaps back on both builds; a fast short flick right and
  /// a fast short flick left jump back on `anomaly/main` (which checked only
  /// `abs(translation.x) >= 0.3 * width`) while committing smoothly via
  /// projected landing on `fix/catch-up-swipe`; and a slow long drag commits.
  func testCatchUpSwipePhysics() async throws {
    try await openLabSession("intro")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 200])
    try await Task.sleep(for: .seconds(1.5))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }
    try await waitUntilStill([catchUp])
    try await Task.sleep(for: .seconds(0.8))

    try await markSyncPoint()
    tap(catchUp)
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))

    // 1. Short slow drag (~60 pt, held before release): snaps back on both builds.
    let slowShortStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.45))
    let slowShortEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.46))
    try await markSyncPoint()
    slowShortStart.press(forDuration: 0.05, thenDragTo: slowShortEnd, withVelocity: XCUIGestureVelocity(180), thenHoldForDuration: 0.2)
    try await Task.sleep(for: .seconds(1.5))

    // 2. Fast short flick right (~75 pt < old 132 pt threshold, 1400 pt/s):
    // jumps back on `before`, commits Mark as Read on `after` (promoting card 2).
    let flickRightStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.45))
    let flickRightEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.59, dy: 0.45))
    try await markSyncPoint()
    flickRightStart.press(forDuration: 0.04, thenDragTo: flickRightEnd, withVelocity: XCUIGestureVelocity(1400), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.5))

    // 3. Slow long drag left past the commit threshold: commits Keep Unread on both
    // builds (`before` advances to `1 Left`, `after` finishes into "All Caught Up").
    let longDragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.45))
    let longDragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.46))
    try await markSyncPoint()
    longDragStart.press(forDuration: 0.06, thenDragTo: longDragEnd, withVelocity: XCUIGestureVelocity(260), thenHoldForDuration: 0.15)
    try await Task.sleep(for: .seconds(1.6))
    try await markSyncEnd()
  }

  /// Leaving Catch Up: Back from the stack, then (back in the drawer, which a
  /// build that lands on the session opens again first) Catch Up again,
  /// finished through both cards (and Done, on builds that still show it).
  func testCatchUpLeave() async throws {
    try await openLabSession("intro")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 200])
    try await Task.sleep(for: .seconds(1.5))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }
    try await waitUntilStill([catchUp])
    try await Task.sleep(for: .seconds(0.8))

    try await markSyncPoint()
    tap(catchUp)
    let leave = app.buttons["Leave Catch Up"]
    XCTAssertTrue(leave.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.4))

    try await markSyncPoint()
    tap(leave)
    try await Task.sleep(for: .seconds(1.6))
    if !catchUp.isHittable { try await openDrawer() }
    try await waitUntil(timeout: 5) { catchUp.isHittable }
    try await waitUntilStill([catchUp])
    try await Task.sleep(for: .seconds(0.6))

    try await markSyncPoint()
    tap(catchUp)
    XCTAssertTrue(leave.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.4))
    let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.2))
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.8))

    try await markSyncPoint()
    // Builds before D-133 end on an All Caught Up page with Done.
    if app.buttons["catch-up-finished-done"].exists { tap(app.buttons["catch-up-finished-done"]) }
    try await Task.sleep(for: .seconds(1.6))
    try await markSyncEnd()
  }

  /// Catch Up swipe, Leave Catch Up, and returning to the session from the drawer.
  func testCatchUpReturnToSession() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 200])
    try await Task.sleep(for: .seconds(1.2))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntilStill([catchUp])
    try await markSyncPoint()
    tap(catchUp)
    try await Task.sleep(for: .seconds(1.2))
    let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))
    swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.2))
    let leave = app.buttons["Leave Catch Up"]
    if leave.exists {
      try await markSyncPoint()
      tap(leave)
      try await Task.sleep(for: .seconds(1.2))
    }
    let row = drawerRow("ses_approval_root")
    try await waitUntil(timeout: 8) { row.exists && row.isHittable }
    try await markSyncPoint()
    tap(row)
    try await Task.sleep(for: .seconds(2.0))
    try await markSyncEnd()
  }
}
