import XCTest

/// A paced, capture-friendly walkthrough of the real app. The shell driver
/// records the simulator; this test owns only native UI choreography.
@MainActor
final class TourTests: GauntletUITestCase {
  private var tourSession: String { gauntletSessionID(9) }

  override var serverURL: String {
    "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["TOUR_PORT"] ?? "4121")
  }
  override var cachedHomeSnapshot: String { gauntletHomeSnapshot(sessionCount: 9, activeSessionIDs: [tourSession]) }
  override var rememberedSessionID: String { tourSession }
  override var additionalLaunchArguments: [String] {
    interfaceStyleArguments(ProcessInfo.processInfo.environment["TOUR_DARK"] == "1" ? "dark" : "light")
  }

  func testFeatureTour() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["TOUR"] == "1")
    continueAfterFailure = false
    app.terminate()
    try await act("reset")
    try await act("tour-start", ["sessionID": tourSession])
    launch()

    // Cold restore lands directly in a real conversation, already streaming.
    let streamingAnswer = text(containing: "I’m tracing the transcript")
    XCTAssertTrue(scrollTranscript(to: streamingAnswer, toward: .earlier, attempts: 15))
    let toolGroup = button("Used 1 tool")
    XCTAssertTrue(scrollTranscript(to: toolGroup, toward: .earlier))
    tap(toolGroup)
    let shell = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "FeatureTour")).firstMatch
    if scrollTranscript(to: shell, toward: .later, attempts: 3) { tap(shell) }
    try await beat(1.1)

    // The held tool and partial answer complete in place.
    try await act("tour-finish", ["sessionID": tourSession])
    XCTAssertTrue(scrollTranscript(to: text(containing: "Tour ready"), toward: .later))
    try await beat(1.2)

    // A permission docks in the composer's place, answered once.
    try await act("ask", ["sessionID": tourSession])
    try await waitForRequestDock()
    XCTAssertTrue(button("request-allow-once").waitForExistence(timeout: 8))
    try await beat(0.9)
    tap(button("request-allow-once"))
    try await waitUntil(timeout: 8) { !self.requestDock.exists }

    // A question docks too, answered with a choice.
    try await act("question", ["sessionID": tourSession])
    try await waitForRequestDock()
    XCTAssertTrue(button("Session drawer").waitForExistence(timeout: 8))
    tap(button("Session drawer"))
    try await beat(0.9)
    tap(button("request-send"))
    try await waitUntil(timeout: 8) { !self.requestDock.exists }

    // Context boundary, history browsing, and explicit return to the bottom.
    let compaction = app.descendants(matching: .any)["transcript-compaction"]
    XCTAssertTrue(scrollTranscript(to: compaction, toward: .earlier))
    try await beat(0.9)
    transcriptList.swipeDown(velocity: .slow)
    let latest = button("Scroll to latest")
    if latest.waitForExistence(timeout: 4) { tap(latest) }
    try await beat(0.9)

    // Expand a delegated task, visit its child session, then return.
    let subagents = button("Used 1 tool")
    XCTAssertTrue(scrollTranscript(to: subagents, toward: .later))
    tap(subagents)
    try await beat(0.9)
    let subagentTask = app.buttons["subagent-task"]
    XCTAssertTrue(scrollTranscript(to: subagentTask, toward: .later))
    tap(subagentTask)
    XCTAssertTrue(app.buttons["subagent-back"].waitForExistence(timeout: 8))
    try await beat(1.1)
    tap(app.buttons["subagent-back"])
    XCTAssertTrue(scrollTranscript(to: subagents, toward: .later))
    try await beat(0.9)

    // Sending with the keyboard up flies the bubble into the transcript while
    // the fixture fills one streamed reply below it.
    try await act("tour-finish", ["sessionID": tourSession])
    try await act("reply-delay", ["ms": 4_000])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Show me the send choreography")
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    try await beat(0.7)
    let menu = button("Open sessions")
    tap(button("Send message"))
    let sent = app.staticTexts["Show me the send choreography"]
    XCTAssertTrue(sent.waitForExistence(timeout: 1))
    XCTAssertGreaterThanOrEqual(sent.frame.minY, menu.frame.maxY - 4)
    XCTAssertLessThanOrEqual(sent.frame.maxY, message.frame.minY)
    try await beat(0.8)
    let streamedReply = text(containing: "The reply streams in beneath the anchored bubble")
    XCTAssertTrue(streamedReply.waitForExistence(timeout: 5))
    XCTAssertTrue(streamedReply.isHittable)
    try await beat(1.0)

    // Drawer sections: pin two rows, reorder them with native drag, then delete one.
    try await openDrawer()
    for session in [2, 4] where !(row(session).value as? String ?? "").contains("Pinned") {
      contextAction(session: session, action: "Pin")
    }
    XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: 5))
    row(4).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.6,
      thenDragTo: row(2).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)),
      withVelocity: .slow,
      thenHoldForDuration: 0
    )
    try await beat(0.9)
    contextAction(session: 8, action: "Delete")
    XCTAssertTrue(text(containing: "removes the session from the server for all clients").waitForExistence(timeout: 3))
    try await beat(0.7)
    tap(app.buttons.matching(identifier: "Delete").allElementsBoundByIndex.last ?? app.buttons["Delete"])
    try await waitUntil(timeout: 3) { !self.row(8).exists }

    // Filter, select a result, reopen, then close with a real drag gesture.
    let search = drawerSearchField()
    tap(search)
    search.typeText("composer")
    XCTAssertTrue(row(2).waitForExistence(timeout: 5))
    try await beat(1.1)
    search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8))
    let keyboard = app.keyboards.firstMatch
    if keyboard.exists {
      search.typeText("\n")
      if keyboard.exists { keyboard.swipeDown() }
      try await waitUntil(timeout: 3) { !keyboard.exists }
    }
    tap(row(2))
    XCTAssertTrue(scrollTranscript(to: text(containing: "Done. The composer stays reachable"), toward: .later))
    try await beat(0.9)
    try await openDrawer()
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
    start.press(
      forDuration: 0.08,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    try await waitUntil(timeout: 5) { !self.firstDrawerRow.isHittable }
    try await beat(0.9)

    // A new session lists its recent projects above the composer.
    try await openDrawer()
    tap(button("New Session"))
    XCTAssertTrue(app.buttons["All Projects"].waitForExistence(timeout: 5))
    try await beat(1.2)
    try await openDrawer()
    tap(row(3))
    XCTAssertTrue(scrollTranscript(to: text(containing: "Done. The composer stays reachable"), toward: .later))

    // Finish on the open drawer with an orange needs-input row.
    try await act("ask", ["sessionID": gauntletSessionID(5)])
    try await openDrawer()
    try await waitUntil(timeout: 8) { (self.row(5).value as? String)?.contains("Needs your input") == true }
    try await beat(1.4)
  }

  private func row(_ index: Int) -> XCUIElement {
    drawerRow(gauntletSessionID(index))
  }

  private enum TranscriptDirection { case earlier, later }

  /// UICollectionView only exposes visible cells to accessibility. Move in the
  /// expected chronological direction until XCTest can safely hit the target.
  private func scrollTranscript(
    to element: XCUIElement,
    toward direction: TranscriptDirection,
    attempts: Int = 10
  ) -> Bool {
    guard transcriptList.waitForExistence(timeout: 8) else { return false }
    for _ in 0..<attempts {
      if element.exists, element.isHittable { return true }
      if element.exists, element.frame.midY < transcriptList.frame.midY {
        transcriptList.swipeDown(velocity: .slow)
      } else if element.exists {
        transcriptList.swipeUp(velocity: .slow)
      } else if direction == .earlier {
        transcriptList.swipeDown(velocity: .slow)
      } else {
        transcriptList.swipeUp(velocity: .slow)
      }
    }
    return element.exists && element.isHittable
  }

  private func contextAction(session: Int, action: String) {
    let target = row(session)
    reveal(target)
    target.press(forDuration: 0.8)
    let menuAction = app.buttons[action]
    XCTAssertTrue(menuAction.waitForExistence(timeout: 3))
    XCTAssertTrue(menuAction.isEnabled)
    menuAction.tap()
  }
}
