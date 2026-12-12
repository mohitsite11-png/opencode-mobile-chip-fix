import XCTest

/// The New divider's lab cases (docs/transcript.md, Coming back to a session).
extension LabCompareTests {
  /// Kit's case: back in a session where all that's new (a tool call under
  /// Working, below his long message) fits on screen, so no New divider.
  func testReturnToNewThatFitsWhileWorking() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(1))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "working-tool"])
    try await Task.sleep(for: .seconds(1))
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true)
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncEnd()
  }

  /// The divider's three cases, one after another: a long reply while away
  /// shows it and lands on it, a short one that fits shows none, and a reply
  /// streaming in at the bottom never does.
  func testNewMessagesDividerCases() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    let divider = app.descendants(matching: .any)["transcript-new-messages"]
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(1))

    try await returnThroughTheDrawer(to: "ses_lab_other_upload", marked: true)
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "long"])
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true)
    XCTAssertTrue(divider.waitForExistence(timeout: 5), "A long reply gets the divider")
    XCTAssertTrue(app.windows.firstMatch.frame.contains(divider.frame), "Landed on it")
    try await Task.sleep(for: .seconds(1.5))
    tap(button("Scroll to latest"))
    try await waitUntil(timeout: 5) { !divider.exists }

    try await returnThroughTheDrawer(to: "ses_lab_other_upload", marked: true)
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "reply"])
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true)
    try await Task.sleep(for: .seconds(1))
    XCTAssertFalse(divider.exists, "A reply that fits gets none")

    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 300])
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    message.typeText("Run the upload tests once more")
    try await markSyncPoint()
    tap(button("Send message"))
    for _ in 0..<6 {
      try await Task.sleep(for: .seconds(0.5))
      XCTAssertFalse(divider.exists, "Streaming at the bottom gets none")
    }
    try await markSyncEnd()
  }

  /// At rest at the end with the divider on screen, it fades and its row
  /// closes with what's under it holding still. Decided with the keyboard up
  /// (left that way), the reply doesn't fit; with it down, it's a screen tall
  /// and the divider straddles the header's edge.
  func testNewMessagesDividerFadesAtTheEnd() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    let divider = app.descendants(matching: .any)["transcript-new-messages"]
    tap(answerField(named: "Message"))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1.5))
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "medium"])
    app.activate()
    XCTAssertTrue(divider.waitForExistence(timeout: 5), "With the keyboard up the reply doesn't fit")
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    // Slowed, so the fade and the row closing are sampled as they happen.
    try await setLabTimeScale(0.1)
    let last = text(containing: "I left the thumbnail cache alone")
    let drag = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
    drag.press(forDuration: 0.1, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await waitUntil(timeout: 30) { !self.app.keyboards.firstMatch.exists }
    let up = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
    // Without settling, or XCTest waits out the fade before handing back.
    try withoutSettling {
      up.press(forDuration: 0.1, thenDragTo: up.withOffset(CGVector(dx: 0, dy: -500)), withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    // The reply's last paragraph, sampled until the divider's row has closed.
    var before: CGFloat?
    var after: [CGFloat] = []
    let deadline = Date().addingTimeInterval(30)
    while Date() < deadline, after.count < 10 {
      let y = last.frame.minY
      if divider.exists { before = y; after = [] } else if before != nil { after.append(y) }
    }
    let held = try XCTUnwrap(before, "The divider faded on the last screen")
    XCTAssertFalse(after.isEmpty, "Its row closed")
    for y in after { XCTAssertEqual(y, held, accuracy: 1, "What's under the divider moved as its row closed") }
    try await setLabTimeScale(1)
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }

  /// The same, coming back to the app (left with the keyboard up).
  func testResumeToNewThatFitsWhileWorking() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    // Left with the keyboard up, as after a send.
    tap(answerField(named: "Message"))
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint(.now)
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1.5))
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "working-tool"])
    app.activate()
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }
}
