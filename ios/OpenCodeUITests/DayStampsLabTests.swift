import XCTest

/// Day and time stamps (D-45) in a session that ran over the last week:
/// the day over each day's first message, the time alone after an hour's
/// pause, and today's stamp arriving with the first message sent today.
/// `scripts/lab-compare.sh --test DayStampsLabTests/testScrollingAWeekAndSendingTodaysFirstMessage`
/// records it on both builds; the stamps' assertions hold only outside it.
@MainActor
final class DayStampsLabTests: SessionLabUITestCase {
  private var stamps: XCUIElementQuery {
    app.descendants(matching: .any).matching(identifier: "transcript-time-stamp")
  }

  private func stamp(_ label: String) -> XCUIElement {
    stamps.matching(NSPredicate(format: "label == %@", label)).firstMatch
  }

  private func stamp(beginningWith prefix: String) -> XCUIElement {
    stamps.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
  }

  /// A slow drag that holds before lifting, so the list doesn't coast.
  private func drag(by dy: CGFloat) {
    let window = app.windows.firstMatch
    let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy > 0 ? 0.3 : 0.7))
    let end = start.withOffset(CGVector(dx: 0, dy: dy))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(900), thenHoldForDuration: 0.15)
  }

  /// Every stamp paints, sits centred over the user message it dates, and
  /// reads as day, comma, time. A stamp a drag leaves just over the composer
  /// is still hittable but faded out under its scroll edge, so it's skipped.
  private func assertStampsOnScreen(file: StaticString = #filePath, line: UInt = #line) throws {
    let window = app.windows.firstMatch.frame
    let composer = app.descendants(matching: .any)["session-composer"]
    let clearBottom = composer.exists ? composer.frame.minY - 44 : window.maxY
    for element in stamps.allElementsBoundByIndex where element.isHittable && element.frame.maxY <= clearBottom {
      let frame = element.frame
      XCTAssertEqual(frame.midX, window.midX, accuracy: 24, "“\(element.label)” is centred", file: file, line: line)
      XCTAssertGreaterThan(try app.inkFraction(in: frame.insetBy(dx: max(0, (frame.width - 160) / 2), dy: 0)), 0.002,
                           "“\(element.label)” paints", file: file, line: line)
    }
  }

  func testAWeekLongSessionShowsItsDays() async throws {
    let appearance = ProcessInfo.processInfo.environment["DAY_STAMPS_APPEARANCE"] ?? "dark"
    try await start(mode: "days", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments(appearance))
    // Today's message came an hour after yesterday evening's: dated Today.
    let today = stamp(beginningWith: "Today, ")
    XCTAssertTrue(today.waitForExistence(timeout: 15), "Today's first message is dated")
    let yesterday = stamp(beginningWith: "Yesterday, 9:05")
    XCTAssertTrue(yesterday.waitForExistence(timeout: 5))
    let morning = app.staticTexts["Morning. Did the duplicate fix land?"]
    try await waitUntilStill([today, morning])
    XCTAssertLessThan(today.frame.maxY, morning.frame.minY, "The stamp sits above the message it dates")
    XCTAssertLessThan(morning.frame.minY - today.frame.maxY, 30, "and close over it")
    try assertStampsOnScreen()
    capture("day-stamps-\(appearance)-end")

    // Up the week: a weekday per day, the time alone after a pause, a date a week back.
    var seenPause = false, seenDate = false
    for _ in 0..<12 where !(seenPause && seenDate) {
      drag(by: 420)
      try await Task.sleep(for: .milliseconds(700))
      try assertStampsOnScreen()
      if stamp(beginningWith: "2:10").exists { seenPause = true }
      if stamps.allElementsBoundByIndex.contains(where: { $0.label.contains(",") && $0.label.split(separator: ",").count == 3 }) { seenDate = true }
    }
    XCTAssertTrue(seenPause, "A message sent after an hour's pause shows the time alone")
    XCTAssertTrue(seenDate, "A message a week back shows its date")
    capture("day-stamps-\(appearance)-history")
    // Messages sent the same morning get none.
    XCTAssertFalse(stamp(beginningWith: "8:31").exists)
  }

  func testScrollingAWeekAndSendingTodaysFirstMessage() async throws {
    try await start(mode: "days-yesterday", expectsReview: false, sessionTitle: "Session rendering lab")
    // Long enough to see the stamp land with the message before the reply.
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 12000])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))

    // Up through the week, then back to the end.
    for _ in 0..<4 {
      try await markSyncPoint()
      drag(by: 380)
      try await Task.sleep(for: .milliseconds(900))
    }
    for _ in 0..<4 {
      try await markSyncPoint()
      drag(by: -380)
      try await Task.sleep(for: .milliseconds(900))
    }
    let jump = button("Jump to latest")
    if jump.exists {
      try await markSyncPoint()
      tap(jump)
    } else {
      try await markSyncPoint(.now)
    }
    try await Task.sleep(for: .seconds(1.2))

    // The first message sent today brings its stamp with it.
    try await markSyncPoint()
    tap(message)
    try await Task.sleep(for: .milliseconds(700))
    message.typeText("Morning. Did the duplicate fix land?")
    let send = button("Send message")
    try await waitUntilStill([send])
    try await markSyncPoint(.now)
    try await Task.sleep(for: .milliseconds(300))
    tap(send)
    if !LabCompare.isRecording {
      let today = stamp(beginningWith: "Today, ")
      XCTAssertTrue(today.waitForExistence(timeout: 5), "Today's first message brings its stamp")
      // The sent bubble, whatever element type carries its words.
      let bubble = app.descendants(matching: .any).matching(NSPredicate(
        format: "label CONTAINS %@ AND elementType != %d", "Did the duplicate fix land", XCUIElement.ElementType.textView.rawValue
      )).firstMatch
      XCTAssertTrue(bubble.waitForExistence(timeout: 5))
      try await waitUntilStill([today, bubble])
      XCTAssertLessThan(today.frame.maxY, bubble.frame.minY)
      try assertStampsOnScreen()
      capture("day-stamps-sent")
    }
    XCTAssertTrue(text(containing: "Final streamed message").waitForExistence(timeout: 45), "The reply finished")
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }
}
