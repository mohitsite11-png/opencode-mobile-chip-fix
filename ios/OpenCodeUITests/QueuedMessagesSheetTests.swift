import XCTest

/// The queued messages sheet (D-59 option 3, Fitted Sheet · Rows): as tall as
/// the queue, numbered two-line rows with quiet Send Now and Cancel Message
/// icons, swipe left to cancel, swipe right to reveal Send Now, and a menu
/// on a hold. Captured in dark, light, and accessibility text sizes.
@MainActor
final class QueuedMessagesSheetTests: SessionLabUITestCase {
  static let long = "After that, look at how Catch Up treats muted sessions. A muted session that’s waiting on a permission still counts toward the number on the row, and I don’t think it should. Check needsCatchUp first and write a test for a muted waiting session before changing anything."

  func testFittedSheetListsTheQueueAndActsFromItsRows() async throws {
    try await startQueue(appearance: "dark")
    let pill = app.buttons["queued-messages"]
    let sheetBar = app.navigationBars["Queued Messages"]
    tap(pill)
    XCTAssertTrue(sheetBar.waitForExistence(timeout: 3))
    let rows = (1...4).map { app.descendants(matching: .any)["queued-message-\($0)"] }
    for row in rows { XCTAssertTrue(row.waitForExistence(timeout: 3)) }
    try await waitUntilStill([sheetBar, rows[3]])
    XCTAssertEqual(rows[0].value as? String, "Queued message 1 of 4")
    XCTAssertTrue(rows[2].label.contains("Pasted Text"), "The paste is named: \(rows[2].label)")
    // Fitted: four messages stand well short of the large detent, all in view.
    XCTAssertGreaterThan(sheetBar.frame.minY, app.frame.height * 0.3, "The sheet fits the queue")
    for row in rows { XCTAssertTrue(row.isHittable) }
    XCTAssertEqual(app.buttons.matching(identifier: "queued-messages-close").count, 1)
    // Each row has its own 44 pt Send Now and Cancel Message.
    let sendNow = app.buttons.matching(NSPredicate(format: "label == 'Send Now'"))
    XCTAssertEqual(sendNow.count, 4)
    // 44 pt targets; a sheet short of the large detent draws a little scaled down.
    XCTAssertGreaterThanOrEqual(sendNow.firstMatch.frame.height, 42)
    XCTAssertGreaterThanOrEqual(sendNow.firstMatch.frame.width, 42)
    XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Cancel Message'")).count, 4)
    XCTAssertGreaterThan(try app.inkFraction(in: rows[1].frame), 0.005)
    capture("queued-sheet-four-dark")

    // A tap on the long message reads the rest; the sheet grows for it.
    let folded = rows[1].frame.height
    let foldedTop = sheetBar.frame.minY
    tap(rows[1])
    try await waitUntil(timeout: 3) { rows[1].frame.height > folded + 20 }
    try await waitUntilStill([sheetBar])
    XCTAssertLessThan(sheetBar.frame.minY, foldedTop, "The sheet grows with the message")
    capture("queued-sheet-expanded-dark")
    tap(rows[1])
    try await waitUntil(timeout: 3) { abs(rows[1].frame.height - folded) < 2 }
    try await waitUntilStill([sheetBar])

    // Swiped right, Send Now shows, and even a full swipe doesn't send.
    let first = rows[0]
    first.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).press(
      forDuration: 0.05, thenDragTo: first.coordinate(withNormalizedOffset: CGVector(dx: 1.6, dy: 0.5)),
      withVelocity: .fast, thenHoldForDuration: 0.1
    )
    try await Task.sleep(for: .milliseconds(800))
    let stillQueued = try await queuedCount()
    XCTAssertEqual(stillQueued, 4, "A full swipe right never sends")
    capture("queued-sheet-swipe-send-dark")
    tap(sheetBar)
    try await Task.sleep(for: .milliseconds(500))

    // Swiped fully left, the last message is cancelled and the sheet shrinks.
    let barTop = sheetBar.frame.minY
    let last = rows[3]
    last.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(
      forDuration: 0.05, thenDragTo: last.coordinate(withNormalizedOffset: CGVector(dx: -0.6, dy: 0.5)),
      withVelocity: .fast, thenHoldForDuration: 0
    )
    try await waitForQueued(3)
    try await waitUntil(timeout: 3) { !last.exists }
    try await waitUntilStill([sheetBar])
    XCTAssertGreaterThan(sheetBar.frame.minY, barTop + 20, "The sheet shrinks with the queue")
    XCTAssertEqual(pill.label, "3 queued messages")

    // Held, a row offers Send Now, Copy and Cancel Message.
    rows[2].press(forDuration: 1.0)
    XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 4))
    XCTAssertTrue(app.buttons["Send Now"].exists)
    XCTAssertTrue(app.buttons["Cancel Message"].exists)
    try await Task.sleep(for: .milliseconds(400))
    capture("queued-sheet-menu-dark")
    tap(app.buttons["Copy"])
    try await Task.sleep(for: .milliseconds(500))

    // The row's ↑ sends the first message now; the row's trash cancels another.
    tap(app.buttons.matching(NSPredicate(format: "label == 'Send Now'")).firstMatch)
    try await waitForQueued(2)
    try await waitUntil(timeout: 3) { rows[2].exists == false }
    tap(app.buttons.matching(NSPredicate(format: "label == 'Cancel Message'")).firstMatch)
    try await waitForQueued(1)
    tap(app.buttons["queued-messages-close"])
    XCTAssertTrue(sheetBar.waitForNonExistence(timeout: 3))
    XCTAssertEqual(pill.label, "1 queued message")
  }

  /// Light and the accessibility sizes: the icons drop under the text and the
  /// sheet still fits, scrolling once the queue is taller than the screen.
  func testFittedSheetInLightAndLargerText() async throws {
    for (name, arguments) in [
      ("light", interfaceStyleArguments("light")),
      ("large-dark", interfaceStyleArguments("dark") + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]),
    ] {
      try await startQueue(appearance: nil, arguments: arguments)
      tap(app.buttons["queued-messages"])
      let sheetBar = app.navigationBars["Queued Messages"]
      XCTAssertTrue(sheetBar.waitForExistence(timeout: 3))
      let first = app.descendants(matching: .any)["queued-message-1"]
      XCTAssertTrue(first.waitForExistence(timeout: 3))
      try await waitUntilStill([sheetBar, first])
      XCTAssertTrue(first.isHittable)
      XCTAssertGreaterThan(try app.inkFraction(in: first.frame), 0.005)
      XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'Send Now'")).firstMatch.isHittable)
      capture("queued-sheet-four-\(name)")
      tap(app.buttons["queued-messages-close"])
      XCTAssertTrue(sheetBar.waitForNonExistence(timeout: 3))
    }
  }

  // MARK: Fixture

  private func startQueue(appearance: String?, arguments: [String] = []) async throws {
    try await start(
      mode: "tool-running", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: (appearance.map(interfaceStyleArguments) ?? []) + arguments
    )
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    try await queueFixtureMessages(self)
    let pill = app.buttons["queued-messages"]
    XCTAssertTrue(pill.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { pill.label == "4 queued messages" }
  }

  private func waitForQueued(_ count: Int) async throws {
    for _ in 0..<50 {
      if (try? await queuedCount()) == count { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("The inbox never held \(count) queued messages")
  }

  private func queuedCount() async throws -> Int {
    struct Inbox: Decodable {
      struct Input: Decodable { var delivery: String }
      var data: [Input]
    }
    let inbox = try JSONDecoder().decode(Inbox.self, from: await fixture(path: "/api/session/ses_approval_root/inbox"))
    return inbox.data.filter { $0.delivery == "queue" }.count
  }
}

/// The queued messages sheet for `scripts/lab-compare.sh`, unchanged on
/// both builds.
@MainActor
final class QueuedMessagesCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  /// The queue of four opened from the pill, the long message read in full,
  /// a swipe on the last, and the sheet closed again.
  func testQueuedMessagesSheet() async throws {
    try await start(mode: "tool-running", expectsReview: false, sessionTitle: "Session rendering lab")
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    try await queueFixtureMessages(self)
    let pill = app.buttons["queued-messages"]
    XCTAssertTrue(pill.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { pill.label == "4 queued messages" }
    try await beat(1.0)

    try await markSyncPoint()
    tap(pill)
    XCTAssertTrue(app.navigationBars["Queued Messages"].waitForExistence(timeout: 4))
    try await beat(2.5)

    func message(_ fragment: String) -> XCUIElement {
      app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", fragment)).firstMatch
    }
    try await markSyncPoint()
    tap(message("After that, look at how Catch Up"))
    try await beat(2.0)
    tap(message("After that, look at how Catch Up"))
    try await beat(1.5)

    let last = message("Then run the snapshot tests")
    try await markSyncPoint()
    last.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).press(
      forDuration: 0.05, thenDragTo: last.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 1.2
    )
    try await beat(2.0)
    try await markSyncEnd()
  }
}

/// Four queued messages someone might leave while the agent works: a short
/// one, a long one, a pasted crash log, and another short one. (Images stay
/// on the phone that sent them, so a fixture can't queue one.)
@MainActor
func queueFixtureMessages(_ test: FixtureUITestCase) async throws {
  let crash = (["Thread 0 Crashed:", "0  OpenCode  TranscriptListViewController.apply(_:animated:)"]
    + (2..<40).map { "\($0)  OpenCode  frame \($0)" }).joined(separator: "\n")
  let paste = Data(crash.utf8).base64EncodedString()
  let messages: [[String: Any]] = [
    ["id": "msg_lab_queued_spacing", "text": "Match the spacing in the composer. The queued pill sits too close to it."],
    ["id": "msg_lab_queued_long", "text": QueuedMessagesSheetTests.long],
    ["id": "msg_lab_queued_paste", "text": "Here’s the crash from build 336.",
     "files": [["uri": "data:text/plain;base64,\(paste)", "name": "Pasted Text", "mime": "text/plain"]]],
    ["id": "msg_lab_queued_short", "text": "Then run the snapshot tests."],
  ]
  for message in messages {
    var body = message
    body["delivery"] = "queue"
    _ = try await test.fixture(path: "/api/session/ses_approval_root/prompt", body: body)
  }
}
