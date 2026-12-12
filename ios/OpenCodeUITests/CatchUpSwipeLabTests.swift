import CoreFoundation
import Foundation
import notify
import XCTest

@MainActor
final class CatchUpSwipeLabTests: SessionLabUITestCase {
  /// Verifies with `-lab-catch-up-trace` that synthesized fast short flicks
  /// (both right and left) and slow long drags commit while short slow drags
  /// snap back, with 0 reversal frames across all post-release flights.
  func testCatchUpFastShortFlicksAndSlowDragsVerifyTrace() async throws {
    continueAfterFailure = false
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: ["-lab-catch-up-trace"])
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
    tap(catchUp)

    let remaining = app.staticTexts["catch-up-remaining"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    XCTAssertEqual(remaining.label, "2 Left")
    try await Task.sleep(for: .seconds(0.8))

    let trace = app.otherElements["catch-up-trace"]

    // 1. Short slow drag (~55 pt, held before release) -> snaps back with 0 reversals.
    let slowShortStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.45))
    let slowShortEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.46))
    slowShortStart.press(forDuration: 0.05, thenDragTo: slowShortEnd, withVelocity: XCUIGestureVelocity(160), thenHoldForDuration: 0.2)
    try await waitUntil(timeout: 3) {
      (trace.value as? String)?.contains("outcome=settleBack") == true
    }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(remaining.label, "2 Left", "Short slow drag snaps back without dismissing")
    XCTAssertTrue((trace.value as? String)?.contains("maxReversals=0") == true, "Trace: \(trace.value ?? "nil")")

    // 2. Fast short flick right (~75 pt < 105.6 pt commit distance, 1400 pt/s) -> commits Mark as Read via projected landing.
    let flickRightStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.45))
    let flickRightEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.59, dy: 0.45))
    flickRightStart.press(forDuration: 0.04, thenDragTo: flickRightEnd, withVelocity: XCUIGestureVelocity(1400), thenHoldForDuration: 0)
    try await waitUntil(timeout: 3) { remaining.label == "1 Left" }
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertTrue((trace.value as? String)?.contains("outcome=markRead") == true, "Trace: \(trace.value ?? "nil")")
    XCTAssertTrue((trace.value as? String)?.contains("maxReversals=0") == true, "Trace: \(trace.value ?? "nil")")

    // 3. Undo brings the card back to 2 Left.
    let undo = app.buttons["Undo"]
    XCTAssertTrue(undo.isHittable)
    tap(undo)
    try await waitUntil(timeout: 3) { remaining.label == "2 Left" }
    try await Task.sleep(for: .milliseconds(700))

    // 4. Fast short flick left (~75 pt, 1400 pt/s) -> commits Keep Unread via projected landing.
    let flickLeftStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.45))
    let flickLeftEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.41, dy: 0.45))
    flickLeftStart.press(forDuration: 0.04, thenDragTo: flickLeftEnd, withVelocity: XCUIGestureVelocity(1400), thenHoldForDuration: 0)
    try await waitUntil(timeout: 3) { remaining.label == "1 Left" }
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertTrue((trace.value as? String)?.contains("outcome=keepUnread") == true, "Trace: \(trace.value ?? "nil")")
    XCTAssertTrue((trace.value as? String)?.contains("maxReversals=0") == true, "Trace: \(trace.value ?? "nil")")

    // 5. Slow long drag right past commit threshold (stationary release) -> commits Mark as Read and finishes stack.
    let longDragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.45))
    let longDragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.46))
    longDragStart.press(forDuration: 0.06, thenDragTo: longDragEnd, withVelocity: XCUIGestureVelocity(220), thenHoldForDuration: 0.15)
    try await waitUntil(timeout: 5) { !remaining.exists }
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue((trace.value as? String)?.contains("outcome=markRead") == true, "Trace: \(trace.value ?? "nil")")
    XCTAssertTrue((trace.value as? String)?.contains("maxReversals=0") == true, "Trace: \(trace.value ?? "nil")")
  }

  /// OC-436: When Catch Up leaves the drawer, the first session row below it
  /// glides upward monotonically on the shortcut spring without a single-frame jump.
  func testCatchUpExitGlidesSessionRowsMonotonically() async throws {
    continueAfterFailure = false
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    defer { Task { try? await self.setLabTimeScale(1.0, force: true) } }
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 1])
    try await Task.sleep(for: .milliseconds(600))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    let firstRow = drawerRow("ses_lab_other_upload")
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    XCTAssertTrue(firstRow.waitForExistence(timeout: 5))
    try await waitUntilStill([catchUp, firstRow])
    let startY = firstRow.frame.minY

    try await setLabTimeScale(0.05, force: true) // a loaded simulator's ~1 s per query still samples the glide finely
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 0])
    var samples: [CGFloat] = [startY]
    var stableAtEnd = 0
    let deadline = Date().addingTimeInterval(20.0)
    while Date() < deadline {
      let y = firstRow.frame.minY
      if let last = samples.last, abs(y - last) > 0.1 {
        samples.append(y)
        stableAtEnd = 0
      } else if startY - y > 40, !catchUp.exists {
        stableAtEnd += 1
        if stableAtEnd >= 3 { break }
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    try await setLabTimeScale(1.0, force: true)

    let endY = try XCTUnwrap(samples.last)
    let totalTravel = startY - endY
    XCTAssertGreaterThan(totalTravel, 44, "First session row glides up by the full collapsed Catch Up row height: \(samples)")
    for idx in 1..<samples.count {
      XCTAssertLessThanOrEqual(
        samples[idx],
        samples[idx - 1] + 0.5,
        "First session row minY must move monotonically upward without reversing: \(samples)"
      )
      XCTAssertLessThan(
        samples[idx - 1] - samples[idx],
        24,
        "First session row minY must not jump in a single sample: \(samples)"
      )
    }
    let lowerHalfSamples = samples.filter { $0 < startY - 22 && $0 > endY + 2 }
    XCTAssertGreaterThanOrEqual(
      lowerHalfSamples.count,
      1,
      "First session row must glide through the lower half of the collapse instead of clamping at 28 pt: \(samples)"
    )
  }
}
