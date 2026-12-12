import XCTest

/// A failed run's quiet line (D-41 2): plain words in the Working line's
/// place with one way forward, Edit's undo and Redo through V2's revert, and
/// only the quiet record once the reader prompts again.
/// `scripts/lab-compare.sh --test RunErrorLabTests/testContentFilterLineEditRedoAndPromptAgain`
/// records it on both builds; the line's assertions hold only outside it.
@MainActor
final class RunErrorLabTests: SessionLabUITestCase {
  private var asserting: Bool { !LabCompare.isRecording }

  private func errorLine(_ label: String) -> XCUIElement {
    app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier == 'transcript-run-error' AND label == %@", label)).firstMatch
  }

  /// `TEST_RUNNER_RUN_ERROR_SHOTS=<dir>` also writes each capture there.
  private func shot(_ name: String) {
    capture(name)
    guard let dir = ProcessInfo.processInfo.environment["RUN_ERROR_SHOTS"] else { return }
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
  }

  private func open(_ checkpoint: String, arguments: [String] = []) async throws {
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    XCTAssertTrue(text(containing: "Tighten the drawer").waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(2))
  }

  func testContentFilterLineEditRedoAndPromptAgain() async throws {
    try await open("run-error-content-filter")
    let line = errorLine("Safety filter blocked the reply")
    if asserting {
      XCTAssertTrue(line.waitForExistence(timeout: 5), "The run's error reads in plain words")
      XCTAssertFalse(text(containing: "provider.content-filter").exists, "The raw type waits for Details")
      XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "transcript-run-error").count, 1,
                     "The idle message's repeat of the error shows no second line")
      XCTAssertGreaterThan(try app.inkFraction(in: line.frame), 0.004, "The line paints")
    }
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1.5))
    shot("content-filter")

    // Holding the line shows the raw error and every way forward.
    try await markSyncPoint(.now)
    if line.exists {
      line.press(forDuration: 0.8)
      XCTAssertTrue(app.buttons["Copy Error"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["Edit Last Message"].exists)
      XCTAssertTrue(app.buttons["Switch Model"].exists)
      try await Task.sleep(for: .seconds(1.2))
      shot("content-filter-menu")
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    }
    try await Task.sleep(for: .seconds(1.2))

    // Edit: the message and what followed are undone, its words back in the composer.
    let edit = app.buttons["run-error-action"]
    try await markSyncPoint(.now)
    if edit.exists {
      tap(edit)
      try await waitForLab("the undo staged") { ($0["revert"] as? String) == "msg_re_prompt" }
      let undone = app.descendants(matching: .any)["transcript-undone"]
      XCTAssertTrue(undone.waitForExistence(timeout: 5), "One row stands for what was undone")
      XCTAssertFalse(text(containing: "I'll tighten the drawer").exists, "The undone turn is hidden")
      let message = answerField(named: "Message")
      XCTAssertEqual(message.value as? String, "Tighten the drawer's settle velocity and run the drawer tests.")
    }
    try await Task.sleep(for: .seconds(1.5))
    shot("content-filter-edit")

    // Redo brings the turn back.
    let redo = app.buttons["undone-redo"]
    try await markSyncPoint(.now)
    if redo.exists {
      tap(redo)
      try await waitForLab("the undo cleared") { $0["revert"] is NSNull || $0["revert"] == nil }
      XCTAssertTrue(line.waitForExistence(timeout: 5))
      let left = answerField(named: "Message").value as? String ?? ""
      XCTAssertTrue(left.isEmpty || left == "Message", "Untouched words leave with the turn back: \(left)")
    }
    try await Task.sleep(for: .seconds(1.5))

    // Prompting again leaves only the quiet record.
    let message = answerField(named: "Message")
    try await markSyncPoint(.nextTouch)
    tap(message)
    message.typeText("Skip the tests for now and just commit it")
    try await markSyncPoint(.now)
    try await Task.sleep(for: .milliseconds(300))
    tap(button("Send message"))
    XCTAssertTrue(text(containing: "Final streamed message").waitForExistence(timeout: 30), "The new prompt runs")
    try await Task.sleep(for: .seconds(2))
    shot("content-filter-after-prompt")
    if asserting {
      XCTAssertFalse(app.buttons["run-error-action"].exists, "Its action goes once there's something newer")
      try await assertRecordStays(line)
    }
    try await markSyncEnd()
  }

  /// The reply that followed may have carried the line off screen: it's
  /// there, above it.
  private func assertRecordStays(_ line: XCUIElement) async throws {
    for _ in 0..<3 where !line.exists {
      app.swipeDown()
      try await Task.sleep(for: .milliseconds(600))
    }
    XCTAssertTrue(line.exists, "The failure stays as a record")
    XCTAssertFalse(app.buttons["run-error-action"].exists)
  }

  /// A stop reads “Interrupted” with the raised hand (D-112).
  /// `scripts/lab-compare.sh --test RunErrorLabTests/testStoppedLineShowsTheHand` records it.
  func testStoppedLineShowsTheHand() async throws {
    try await open("run-error-stopped")
    let line = errorLine("Interrupted")
    XCTAssertTrue(line.waitForExistence(timeout: 5))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1.5))
    shot("stopped-hand")
    if asserting { XCTAssertGreaterThan(try app.inkFraction(in: line.frame), 0.004) }
    try await markSyncEnd()
  }

  /// Every kind in light and dark, the retry countdown, and AX L, for review.
  func testRunErrorKindsRender() async throws {
    let kinds: [(checkpoint: String, line: String, action: String?)] = [
      ("run-error-content-filter", "Safety filter blocked the reply", "Edit"),
      ("run-error-rate-limit", "Rate limit reached", "Try Again"),
      ("run-error-network", "Connection to the model dropped", "Try Again"),
      ("run-error-context", "Session too long for this model", "Compact"),
      ("run-error-no-route", "This model isn’t available", "Switch Model"),
      ("run-error-stopped", "Interrupted", nil),
    ]
    for appearance in ["light", "dark"] {
      for kind in kinds {
        try await open(kind.checkpoint, arguments: interfaceStyleArguments(appearance))
        let line = errorLine(kind.line)
        XCTAssertTrue(line.waitForExistence(timeout: 5), "\(kind.checkpoint): \(kind.line)")
        XCTAssertGreaterThan(try app.inkFraction(in: line.frame), 0.004, "\(kind.checkpoint) paints")
        if let action = kind.action {
          XCTAssertEqual(app.buttons["run-error-action"].label, action, kind.checkpoint)
        } else {
          XCTAssertFalse(app.buttons["run-error-action"].exists, "A stop offers nothing")
        }
        shot("\(kind.checkpoint)-\(appearance)")
      }
      try await start(mode: "run-retry", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "Rate limit reached · retrying in").waitForExistence(timeout: 15), "The Working line counts down")
      shot("run-retry-\(appearance)")
    }
    try await open("run-error-content-filter", arguments: interfaceStyleArguments("light") + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
    // At AX L the opening can rest above the end; the line is the end.
    let jump = app.buttons["Scroll to latest"]
    if jump.exists { tap(jump); try await Task.sleep(for: .seconds(1.5)) }
    shot("run-error-content-filter-axl")
    XCTAssertTrue(errorLine("Safety filter blocked the reply").waitForExistence(timeout: 10), "AX L: \(app.debugDescription.prefix(4000))")
    XCTAssertTrue(app.buttons["run-error-action"].isHittable, "The action stays reachable at AX L")
  }

  /// Try Again sends “Continue”, and a failure before any reply shows up.
  func testTryAgainContinuesAndANoReplyFailureShows() async throws {
    try await open("run-error-no-route")
    XCTAssertTrue(errorLine("This model isn’t available").waitForExistence(timeout: 5), "A run that failed before replying shows")

    try await open("run-error-rate-limit")
    let action = app.buttons["run-error-action"]
    XCTAssertEqual(action.label, "Try Again")
    tap(action)
    try await waitForLab("the continue prompt") { state in
      (state["promptPosts"] as? [[String: Any]])?.contains { $0["text"] as? String == "Continue" } == true
    }
    XCTAssertTrue(text(containing: "Final streamed message").waitForExistence(timeout: 30))
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(app.buttons["run-error-action"].exists)
    try await assertRecordStays(errorLine("Rate limit reached"))
  }

  /// Sustains a sync-marker flash across ~300 ms so sparse VFR intervals in
  /// `simctl recordVideo` while the screen is static never miss the rising edge.
  private func syncNow() async throws {
    try await markSyncPoint(.now)
    guard LabCompare.isRecording else { return }
    for _ in 0..<4 {
      try await Task.sleep(for: .milliseconds(50))
      CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFNotificationName("ai.opencode.lab-sync.now" as CFString),
        nil, nil, true
      )
    }
    try await Task.sleep(for: .milliseconds(150))
  }

  private func syncEnd() async throws {
    if LabCompare.isRecording {
      CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFNotificationName("ai.opencode.lab-sync.end" as CFString),
        nil, nil, true
      )
      try await Task.sleep(for: .milliseconds(50))
    }
    try await markSyncEnd()
    try await Task.sleep(for: .milliseconds(300))
  }

  /// Synced before/after (`scripts/lab-compare.sh --test RunErrorLabTests/testEditMessagesCompare`)
  /// comparing the user-bubble hold menu, then exercising Revert to Here →
  /// draft → Undo.
  func testEditMessagesCompare() async throws {
    let isBefore = ProcessInfo.processInfo.environment["LAB_COMPARE_SIDE"] == "before"
    try await start(
      mode: "run-error-stopped",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark")
    )
    let firstBubble = text(containing: "Help me improve the session screen")
    let secondBubble = text(containing: "Tighten the drawer")
    let messageField = answerField(named: "Message")
    XCTAssertTrue(firstBubble.waitForExistence(timeout: 15))
    XCTAssertTrue(secondBubble.waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(1.0))

    // 1. Empty composer: hold second user message -> Revert to Here -> text in composer -> Undo.
    try await syncNow()
    secondBubble.press(forDuration: 0.8)
    XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Edit & Resend"].exists)
    XCTAssertFalse(app.buttons["Edit"].exists)
    try await Task.sleep(for: .milliseconds(900))
    shot("edit-messages-menu")

    let revertButton = app.buttons["Revert to Here"]
    if revertButton.exists {
      tap(revertButton)
      try await waitForLab("revert to here staged") { ($0["revert"] as? String) == "msg_re_prompt" }
      let undone = app.descendants(matching: .any)["transcript-undone"]
      XCTAssertTrue(undone.waitForExistence(timeout: 5))
      XCTAssertTrue(text(containing: "Reverted from here").exists)
      XCTAssertEqual(messageField.value as? String, "Tighten the drawer's settle velocity and run the drawer tests.")
    } else {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
      try await Task.sleep(for: .milliseconds(1800))
    }
    try await Task.sleep(for: .seconds(1.0))
    shot("revert-to-here")

    let undoButton = app.buttons["undone-redo"]
    if undoButton.exists {
      tap(undoButton)
      try await waitForLab("revert cleared") { $0["revert"] is NSNull || $0["revert"] == nil }
      XCTAssertTrue(secondBubble.waitForExistence(timeout: 5))
      let left = messageField.value as? String ?? ""
      XCTAssertTrue(left.isEmpty || left == "Message")
    } else {
      try await Task.sleep(for: .milliseconds(1500))
    }
    try await Task.sleep(for: .milliseconds(800))

    // 2. Existing draft: type draft -> hold second user message -> Revert to Here appends after blank line -> Undo restores draft.
    if isBefore { tap(messageField) }
    messageField.typeText("Keep the header pinned.")
    try await Task.sleep(for: .milliseconds(600))

    try await syncNow()
    secondBubble.press(forDuration: 0.8)
    XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))

    if revertButton.exists {
      tap(revertButton)
      try await waitForLab("revert to here staged with draft") { ($0["revert"] as? String) == "msg_re_prompt" }
      XCTAssertEqual(
        messageField.value as? String,
        "Keep the header pinned.\n\nTighten the drawer's settle velocity and run the drawer tests."
      )
    } else {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
      try await Task.sleep(for: .milliseconds(1800))
    }
    try await Task.sleep(for: .seconds(1.1))
    shot("revert-to-here-with-draft")

    if undoButton.exists {
      tap(undoButton)
      try await waitForLab("revert cleared restoring draft") { $0["revert"] is NSNull || $0["revert"] == nil }
      XCTAssertTrue(secondBubble.waitForExistence(timeout: 5))
      XCTAssertEqual(messageField.value as? String, "Keep the header pinned.")
    } else {
      try await Task.sleep(for: .milliseconds(1500))
    }
    try await Task.sleep(for: .seconds(1.0))
    shot("revert-undone")
    try await syncEnd()
  }

  /// Moment clip for Revert to Here → draft → Undo (`scripts/record-moment.sh RunErrorLabTests/testRevertToHereAndUndoMoment`).
  func testRevertToHereAndUndoMoment() async throws {
    try await start(
      mode: "run-error-stopped",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark")
    )
    let firstBubble = text(containing: "Help me improve the session screen")
    let secondBubble = text(containing: "Tighten the drawer")
    let messageField = answerField(named: "Message")
    XCTAssertTrue(firstBubble.waitForExistence(timeout: 15))
    XCTAssertTrue(secondBubble.waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(1.0))
    try await syncNow()

    secondBubble.press(forDuration: 0.8)
    let revertToHere = app.buttons["Revert to Here"]
    XCTAssertTrue(revertToHere.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Edit & Resend"].exists)
    XCTAssertFalse(app.buttons["Edit"].exists)
    try await Task.sleep(for: .milliseconds(700))

    tap(revertToHere)
    try await waitForLab("revert to here staged") { ($0["revert"] as? String) == "msg_re_prompt" }
    let undone = app.descendants(matching: .any)["transcript-undone"]
    XCTAssertTrue(undone.waitForExistence(timeout: 5))
    XCTAssertEqual(messageField.value as? String, "Tighten the drawer's settle velocity and run the drawer tests.")
    try await Task.sleep(for: .seconds(1.0))

    let undoButton = app.buttons["undone-redo"]
    tap(undoButton)
    try await waitForLab("revert cleared") { $0["revert"] is NSNull || $0["revert"] == nil }
    XCTAssertTrue(secondBubble.waitForExistence(timeout: 5))
    let left = messageField.value as? String ?? ""
    XCTAssertTrue(left.isEmpty || left == "Message")
    try await Task.sleep(for: .milliseconds(700))

    tap(messageField)
    messageField.typeText("Keep the header pinned.")
    try await Task.sleep(for: .milliseconds(500))

    secondBubble.press(forDuration: 0.8)
    XCTAssertTrue(revertToHere.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))

    tap(revertToHere)
    try await waitForLab("revert to here staged with draft") { ($0["revert"] as? String) == "msg_re_prompt" }
    XCTAssertEqual(
      messageField.value as? String,
      "Keep the header pinned.\n\nTighten the drawer's settle velocity and run the drawer tests."
    )
    try await Task.sleep(for: .seconds(1.0))

    tap(undoButton)
    try await waitForLab("revert cleared restoring draft") { $0["revert"] is NSNull || $0["revert"] == nil }
    XCTAssertTrue(secondBubble.waitForExistence(timeout: 5))
    XCTAssertEqual(messageField.value as? String, "Keep the header pinned.")
    try await Task.sleep(for: .seconds(1.0))
    shot("revert-to-here-and-undo")
    try await syncEnd()
  }
}
