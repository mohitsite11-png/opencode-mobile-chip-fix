import XCTest

/// A long paste becomes a Pasted Text card, in the composer and on the sent
/// message, and opens in the viewer; a long typed or pasted-inline message
/// folds and opens in place. Screenshots also go to `PASTE_CARD_OUTPUT`
/// (`TEST_RUNNER_PASTE_CARD_OUTPUT`) when it's set.
@MainActor
final class PasteCardLabTests: SessionLabUITestCase {
  private var output: String? {
    let environment = ProcessInfo.processInfo.environment
    return environment["PASTE_CARD_OUTPUT"] ?? environment["TEST_RUNNER_PASTE_CARD_OUTPUT"]
  }

  private func shoot(_ name: String) {
    capture(name)
    guard let output else { return }
    try? FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
    try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(output)/\(name).png"))
  }

  private func startLab(pasteboard: String, appearance: String) async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance) + ["-lab-pasteboard-text", pasteboard]
    )
    // The reply waits (past a slow run), so nothing streams under the checks.
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 60000])
  }

  /// Pastes from the field's edit menu, as a reader does.
  private func paste(into message: XCUIElement) {
    message.tap()
    message.tap()
    let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
    XCTAssertTrue(paste.waitForExistence(timeout: 5), "The focused field offers Paste")
    paste.tap()
  }

  func testLongPasteBecomesACardThatSendsAndOpens() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(pasteboard: "log", appearance: appearance)
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      paste(into: message)

      let remove = app.buttons["remove-pasted-text-0"]
      XCTAssertTrue(remove.waitForExistence(timeout: 5), "A 40-line paste is a card, not text")
      XCTAssertEqual(message.value as? String ?? "", "", "The field stays empty")
      let composerCard = app.buttons["pasted-text-card"]
      XCTAssertTrue(composerCard.exists)
      XCTAssertTrue((composerCard.value as? String ?? "").hasPrefix("40 lines"))
      message.typeText("Why does this loop?")
      try await Task.sleep(for: .milliseconds(500))
      shoot("composer-card-\(appearance)")

      tap(button("Send message"))
      let sent = app.staticTexts["Why does this loop?"]
      XCTAssertTrue(sent.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 5) { !remove.exists }
      let card = app.buttons["pasted-text-card"]
      XCTAssertTrue(card.waitForExistence(timeout: 5), "The sent message shows the card where its images go")
      try await waitUntilStill([card, sent])
      XCTAssertLessThan(card.frame.maxY, sent.frame.minY + 1, "The card sits above the bubble")
      XCTAssertGreaterThan(try app.inkFraction(in: card.frame), 0.005)
      try await waitForLab("the paste posted as a file") { state in
        (state["promptPosts"] as? [[String: Any]])?.contains { $0["fileCount"] as? Int == 1 && $0["text"] as? String == "Why does this loop?" } == true
      }
      shoot("sent-card-\(appearance)")

      tap(card)
      let viewer = app.descendants(matching: .any)["pasted-text-viewer"]
      XCTAssertTrue(viewer.waitForExistence(timeout: 5))
      XCTAssertTrue(text(containing: "Fatal error: Index out of range").waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["pasted-text-copy"].exists)
      try await Task.sleep(for: .milliseconds(800))
      shoot("viewer-\(appearance)")
      tap(app.buttons["pasted-text-done"])
      try await waitUntil(timeout: 5) { !viewer.exists }
      app.terminate()
    }
  }

  func testLongMessageFoldsAndOpensWithoutMoving() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(pasteboard: "paragraph", appearance: appearance)
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      paste(into: message)
      try await waitUntil(timeout: 5) { (message.value as? String ?? "").hasPrefix("When I pick three photos") }
      XCTAssertFalse(app.buttons["remove-pasted-text-0"].exists, "A shorter paste stays text")
      tap(button("Send message"))

      let showMore = app.buttons["user-bubble-show-more"]
      XCTAssertTrue(showMore.waitForExistence(timeout: 5), "A long message folds")
      // The text's own frame runs on under its fold (it's laid out whole and
      // cut), so its top is the measure; the control is what settles.
      let bubble = text(containing: "When I pick three photos")
      try await waitUntilStill([showMore])
      shoot("folded-\(appearance)")
      let top = bubble.frame.minY
      let foldedBottom = showMore.frame.maxY

      tap(showMore)
      let showLess = app.buttons["user-bubble-show-less"]
      XCTAssertTrue(showLess.waitForExistence(timeout: 3))
      try await waitUntilStill([showLess])
      XCTAssertEqual(bubble.frame.minY, top, accuracy: 1, "Opening holds the message where it was")
      XCTAssertGreaterThan(showLess.frame.maxY, foldedBottom + 40, "It opens downward")
      shoot("expanded-\(appearance)")

      // The opened message runs on below the composer and the keyboard. A
      // drag that starts in the transcript just above the composer reaches
      // the list (scrolling lowers the keyboard) and reads down to its end.
      // (XCUIElement.swipeUp on the full-height list doesn't scroll it.)
      let composer = app.descendants(matching: .any)["session-composer"]
      let opened = bubble.frame
      for _ in 0..<8 where !showLess.isHittable {
        let start = app.coordinate(withNormalizedOffset: .zero)
          .withOffset(CGVector(dx: app.frame.midX, dy: composer.frame.minY - 12))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.2)
        try await waitUntilStill([showLess])
      }
      XCTAssertNotEqual(bubble.frame, opened, "A drag from just above the composer reaches the transcript")
      XCTAssertTrue(showLess.isHittable)
      shoot("expanded-end-\(appearance)")
      showLess.tap()
      XCTAssertTrue(showMore.waitForExistence(timeout: 3))
      try await waitUntilStill([showMore])
      // Closing near the end settles onto the new end; the fold stays in view.
      XCTAssertTrue(showMore.isHittable, "Show More is back in view")
      shoot("closed-\(appearance)")
      app.terminate()
    }
  }

  /// 5 MB on one line, then 25,000 lines: typing beside the card stays
  /// quick (the card never rescans the paste), and the viewer opens it as
  /// plain text or numbered lines without stalling.
  func testTypingBesideABigCardStaysResponsive() async throws {
    for kind in ["big", "lines"] {
      try await startLab(pasteboard: kind, appearance: "dark")
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      paste(into: message)
      let remove = app.buttons["remove-pasted-text-0"]
      XCTAssertTrue(remove.waitForExistence(timeout: 10), "\(kind): the paste is a card")
      XCTAssertEqual(message.value as? String ?? "", "")

      let typed = "Why does this keep looping?"
      let started = Date()
      message.typeText(typed)
      let typing = Date().timeIntervalSince(started)
      XCTAssertEqual(message.value as? String, typed)
      XCTAssertLessThan(typing, 15, "\(kind): typing beside the card took \(typing) s")
      shoot("big-card-\(kind)")

      tap(app.buttons["pasted-text-card"])
      let viewer = app.descendants(matching: .any)["pasted-text-viewer"]
      XCTAssertTrue(viewer.waitForExistence(timeout: 5))
      let body = app.descendants(matching: .any)[kind == "big" ? "pasted-text-plain" : "agent-file-code"]
      XCTAssertTrue(body.waitForExistence(timeout: 10), "\(kind): the viewer shows the text")
      try await Task.sleep(for: .milliseconds(600))
      shoot("big-viewer-\(kind)")
      tap(app.buttons["pasted-text-done"])
      try await waitUntil(timeout: 5) { !viewer.exists }
      app.terminate()
    }
  }

  /// A waiting steering message keeps its long-press menu over its text,
  /// and its Show More still opens it.
  func testSteeringLongMessageOpensFromShowMore() async throws {
    try await startLab(pasteboard: "paragraph", appearance: "light")
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.typeText("Start on the upload queue")
    tap(button("Send message"))
    XCTAssertTrue(app.staticTexts["Start on the upload queue"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))

    // The field kept its focus: one tap at the caret shows the menu.
    message.tap()
    let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
    if !paste.waitForExistence(timeout: 2) { message.tap() }
    XCTAssertTrue(paste.waitForExistence(timeout: 5))
    paste.tap()
    try await waitUntil(timeout: 5) { (message.value as? String ?? "").hasPrefix("When I pick three photos") }
    tap(button("Send message"))
    let showMore = app.buttons["user-bubble-show-more"]
    XCTAssertTrue(showMore.waitForExistence(timeout: 5), "The steering message folds")
    XCTAssertTrue(app.staticTexts["Steering"].waitForExistence(timeout: 5), "It's still waiting")
    try await waitUntilStill([showMore])
    shoot("steering-folded")
    tap(showMore)
    XCTAssertTrue(app.buttons["user-bubble-show-less"].waitForExistence(timeout: 3), "Show More opens a waiting steering message")
    XCTAssertTrue(app.staticTexts["Steering"].exists)
    try await Task.sleep(for: .milliseconds(500))
    shoot("steering-expanded")
  }

  /// Choosing Select on a folded (>12-line) user message expands the cell
  /// through toggleDisclosure so it never spills over the rows below, selects
  /// the full message, and lets Show Less fold it back.
  func testSelectingFoldedLongMessageExpandsCellAndFoldsBack() async throws {
    try await startLab(pasteboard: "paragraph", appearance: "dark")
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    paste(into: message)
    try await waitUntil(timeout: 5) { (message.value as? String ?? "").hasPrefix("When I pick three photos") }
    tap(button("Send message"))

    let showMore = app.buttons["user-bubble-show-more"]
    XCTAssertTrue(showMore.waitForExistence(timeout: 5), "A long message folds")

    message.tap()
    message.typeText("Also check the second album.")
    tap(button("Send message"))
    let below = app.staticTexts["Also check the second album."]
    XCTAssertTrue(below.waitForExistence(timeout: 5))
    try await waitUntilStill([showMore, below])
    let foldedBottom = showMore.frame.maxY
    XCTAssertGreaterThan(below.frame.minY, foldedBottom - 1, "The next row starts below the folded bubble")

    let bubble = showMore.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: -60))
    try withoutSettling { bubble.press(forDuration: 1.0) }
    let select = app.buttons["Select"]
    XCTAssertTrue(select.waitForExistence(timeout: 3), "Long press on a folded bubble offers Select")
    try withoutSettling { tap(select) }

    let showLess = app.buttons["user-bubble-show-less"]
    let selection = app.textViews["user-bubble-selection"]
    XCTAssertTrue(showLess.waitForExistence(timeout: 3), "Select expands the folded bubble")
    XCTAssertTrue(selection.waitForExistence(timeout: 3), "Select enters bubble selection mode")
    try await waitUntil(timeout: 3) { selection.label.hasPrefix("When I pick three photos") }
    try await waitUntilStill([showLess])
    XCTAssertGreaterThan(showLess.frame.maxY, foldedBottom + 40, "The bubble expands downward")
    shoot("folded-select-expanded")

    let composer = app.descendants(matching: .any)["session-composer"]
    for _ in 0..<8 where !showLess.isHittable || !below.exists {
      let start = app.coordinate(withNormalizedOffset: .zero)
        .withOffset(CGVector(dx: app.frame.midX, dy: composer.frame.minY - 12))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.2)
      try await waitUntilStill([showLess])
    }
    XCTAssertTrue(showLess.isHittable)
    XCTAssertTrue(below.waitForExistence(timeout: 3), "The row below appears under the expanded bubble")
    try await waitUntilStill([showLess, below])
    XCTAssertGreaterThan(
      below.frame.minY,
      showLess.frame.maxY,
      "The cell resizes through toggleDisclosure so the expanded bubble never spills over the row below"
    )
    showLess.tap()
    XCTAssertTrue(showMore.waitForExistence(timeout: 3), "Show Less folds the bubble back")
    try await waitUntil(timeout: 3) { !selection.exists }
    shoot("folded-select-closed")
  }

  func testDraftSurvivesTerminationAndRelaunch() async throws {
    var firstEnv = launchEnvironment
    firstEnv["OPENCODE_LAB_PERSIST_COMPOSER"] = "1"
    firstEnv["OPENCODE_LAB_RESET_COMPOSER_PERSISTENCE"] = "1"
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-pasteboard-image"],
      environment: firstEnv
    )
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    try await markSyncPoint(.now)
    tap(app.buttons["attachment-menu-button"])
    let pasteButton = app.buttons["Paste"]
    XCTAssertTrue(pasteButton.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    tap(pasteButton)
    let attachment = app.descendants(matching: .any)["pending-attachment-0"]
    XCTAssertTrue(attachment.waitForExistence(timeout: 5), "Pasted image attachment appears in composer")

    message.tap()
    let draftText = "Draft survives background termination"
    message.typeText(draftText)
    XCTAssertEqual(message.value as? String, draftText)
    // Wait for the 500 ms debounced write to flush to Application Support.
    try await Task.sleep(for: .milliseconds(1200))
    shoot("before-terminate-dark")

    app.terminate()
    try await Task.sleep(for: .milliseconds(900))

    var relaunchEnv = launchEnvironment
    relaunchEnv["OPENCODE_LAB_PERSIST_COMPOSER"] = "1"
    relaunchEnv["OPENCODE_LAB_LAST_SESSION_ID"] = "ses_approval_root"
    launch(arguments: interfaceStyleArguments("dark"), environment: relaunchEnv)
    let restoredMessage = answerField(named: "Message")
    XCTAssertTrue(restoredMessage.waitForExistence(timeout: 10))
    let restoredAttachment = app.descendants(matching: .any)["pending-attachment-0"]
    XCTAssertTrue(restoredAttachment.waitForExistence(timeout: 5), "Attached image is restored after relaunch")
    try await waitUntil(timeout: 5) { (restoredMessage.value as? String) == draftText }
    XCTAssertEqual(restoredMessage.value as? String, draftText)
    try await Task.sleep(for: .milliseconds(1500))
    shoot("after-relaunch-dark")
    try await markSyncEnd()
  }
}
