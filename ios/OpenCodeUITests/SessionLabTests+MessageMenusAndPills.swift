import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  /// A user bubble's painted leading and trailing edges along its middle,
  /// below the Voice badge, in points.
  func paintedBubbleEdges(in frame: CGRect) throws -> ClosedRange<CGFloat>? {
    let pixels = try app.screenPixels()
    let y = frame.maxY - 20
    guard let background = pixels.rgb(at: CGPoint(x: 4, y: y)) else { return nil }
    let painted = stride(from: frame.minX - 12, through: frame.maxX + 4, by: 0.5).filter { x in
      guard let pixel = pixels.rgb(at: CGPoint(x: x, y: y)) else { return false }
      return max(abs(pixel.r - background.r), abs(pixel.g - background.g), abs(pixel.b - background.b)) > 3
    }
    guard let first = painted.first, let last = painted.last else { return nil }
    return first...last
  }

  /// Holding a waiting steering message offers Copy, Move to Queue, and
  /// Delete. Both work while its send is still in flight (the server hears
  /// once it's admitted) and once the server has it; Move to Queue takes it
  /// out of the transcript into the queued pill.
  func testSteeringMessageMenuMovesItToTheQueue() async throws {
    struct Inbox: Decodable {
      struct Input: Decodable { var id: String; var delivery: String; var payload: Payload }
      struct Payload: Decodable { var text: String }
      var data: [Input]
    }
    func inbox() async throws -> [Inbox.Input] {
      try JSONDecoder().decode(Inbox.self, from: await fixture(path: "/api/session/ses_approval_root/inbox")).data
    }
    func waitForInbox(_ description: String, _ check: ([Inbox.Input]) -> Bool) async throws {
      for _ in 0..<120 {
        if let inputs = try? await inbox(), check(inputs) { return }
        try await Task.sleep(for: .milliseconds(100))
      }
      let last = try? await inbox()
      XCTFail("Inbox never became \(description): \(String(describing: last))")
    }
    func steer(_ text: String) async throws -> XCUIElement {
      let field = answerField(named: "Message")
      tap(field)
      field.typeText(text)
      tap(button("Send message"))
      let row = app.staticTexts[text]
      XCTAssertTrue(row.waitForExistence(timeout: 8))
      try await waitUntilAboveComposer(row)
      return row
    }
    func choose(_ action: String, on row: XCUIElement) {
      row.press(forDuration: 1.0)
      let item = app.buttons[action]
      XCTAssertTrue(item.waitForExistence(timeout: 4), "The steering message's menu offers \(action)")
      XCTAssertTrue(app.buttons["Copy"].exists)
      Thread.sleep(forTimeInterval: 0.4)
      item.tap()
    }
    try await startLab("tool-running")
    let pill = app.buttons["queued-messages"]

    // In flight: the POST takes 10 s to be admitted, so the menu acts first
    // (holding the row and choosing take about 6 s under XCTest).
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 10000])
    let first = "Use the staging bucket"
    choose("Move to Queue", on: try await steer(first))
    XCTAssertTrue(pill.waitForExistence(timeout: 4), "It lands in the queued pill at once")
    XCTAssertEqual(pill.label, "1 queued message")
    try await waitUntil(timeout: 4) { !self.app.staticTexts[first].exists }
    let duringSend = try await inbox()
    XCTAssertTrue(duringSend.isEmpty, "The send is still in flight")
    capture("steering-moved-to-queue-in-flight")
    try await waitForInbox("the in-flight message queued") { $0.map(\.delivery) == ["queue"] }
    XCTAssertFalse(app.staticTexts[first].exists, "Admission doesn't bring it back")

    let second = "Never mind the bucket"
    choose("Delete", on: try await steer(second))
    try await waitUntil(timeout: 4) { !self.app.staticTexts[second].exists }
    // Admitted after 10 s, then cancelled: only the first message remains.
    try await Task.sleep(for: .seconds(10))
    try await waitForInbox("the deleted message cancelled") { $0.map(\.payload.text) == [first] }
    XCTAssertFalse(app.staticTexts[second].exists)
    XCTAssertFalse(app.buttons["failed-send-retry"].exists, "A deleted message's send isn't a failure")

    // Admitted: the server lists it as steering before the menu acts.
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let third = "Then check the share extension"
    let row = try await steer(third)
    try await waitForInbox("the third message steering") { $0.contains { $0.payload.text == third && $0.delivery == "steer" } }
    choose("Move to Queue", on: row)
    try await waitUntil(timeout: 4) { pill.exists && pill.label == "2 queued messages" }
    try await waitForInbox("both queued") { $0.map(\.delivery) == ["queue", "queue"] }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertFalse(app.staticTexts[third].exists, "A later inbox read keeps it in the pill")
    capture("steering-moved-to-queue-admitted")
  }

  /// Holding a sent user bubble lifts the bubble and offers Copy, placing the
  /// full message text on the pasteboard instead of selecting one word.
  func testSentUserMessageMenuCopiesItsText() async throws {
    func pasteIntoComposer(_ message: XCUIElement) {
      let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
      message.tap()
      if !paste.waitForExistence(timeout: 1.5) {
        message.tap()
      }
      XCTAssertTrue(paste.waitForExistence(timeout: 4), "The focused composer offers Paste")
      paste.tap()
    }

    try await startLab("intro", launchArguments: interfaceStyleArguments("dark"))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 120000])

    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    let copy = app.buttons["Copy"]

    let multiLinePrompt = "Help me improve the session screen. Show me what you find and explain the changes."
    let multiLine = text(containing: "Help me improve the session screen")
    XCTAssertTrue(multiLine.waitForExistence(timeout: 5))
    try await waitUntilStill([multiLine])

    try await markSyncPoint()
    holdForMenu(multiLine)
    if LabCompare.side == "before" {
      try await Task.sleep(for: .milliseconds(1600))
      try withoutSettling { app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap() }
      try await Task.sleep(for: .milliseconds(400))
      tap(message)
    } else {
      XCTAssertTrue(copy.waitForExistence(timeout: 3), "Holding a sent user message opens its Copy menu")
      try await Task.sleep(for: .milliseconds(800))
      capture("user-message-menu-multiline")
      try withoutSettling { tap(copy) }
      try await waitUntil(timeout: 3) { !copy.exists }
      pasteIntoComposer(message)
      try await waitUntil(timeout: 3) { (message.value as? String) == multiLinePrompt }
      if let current = message.value as? String, !current.isEmpty {
        message.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
      }
    }

    let singleLinePrompt = "Check the upload retry schedule."
    message.typeText(singleLinePrompt)
    tap(button("Send message"))
    let singleLine = app.staticTexts[singleLinePrompt]
    XCTAssertTrue(singleLine.waitForExistence(timeout: 5))
    try await waitUntilAboveComposer(singleLine)
    try await waitUntilStill([singleLine])

    try await markSyncPoint()
    holdForMenu(singleLine)
    if LabCompare.side == "before" {
      try await Task.sleep(for: .milliseconds(1600))
    } else {
      XCTAssertTrue(copy.waitForExistence(timeout: 3), "Holding a newly sent user message opens its Copy menu")
      try await Task.sleep(for: .milliseconds(800))
      capture("user-message-menu-singleline")
      try withoutSettling { tap(copy) }
      try await waitUntil(timeout: 3) { !copy.exists }
      pasteIntoComposer(message)
      try await waitUntil(timeout: 3) { (message.value as? String) == singleLinePrompt }
    }
    try await markSyncEnd()
  }

  /// Choosing Select from a sent user bubble's long-press menu selects the
  /// entire message with system handles without raising the keyboard, lets the
  /// handles narrow the selection, and clears selection when tapping elsewhere.
  func testSentUserMessageMenuSelectsText() async throws {
    try await startLab("intro", launchArguments: interfaceStyleArguments("dark"))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 120000])

    let multiLinePrompt = "Help me improve the session screen. Show me what you find and explain the changes."
    let multiLine = text(containing: "Help me improve the session screen")
    XCTAssertTrue(multiLine.waitForExistence(timeout: 5))
    try await waitUntilStill([multiLine])

    let copy = app.buttons["Copy"]
    let select = app.buttons["Select"]
    let selection = app.textViews["user-bubble-selection"]

    try await markSyncPoint()
    multiLine.press(forDuration: 1.0)
    if LabCompare.side == "before" {
      try await Task.sleep(for: .milliseconds(3200))
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
      try await Task.sleep(for: .milliseconds(600))
      try await markSyncEnd()
      return
    }

    XCTAssertTrue(copy.waitForExistence(timeout: 3), "Holding a sent user message shows Copy")
    XCTAssertTrue(select.waitForExistence(timeout: 3), "Holding a sent user message shows Select")
    capture("user-message-menu-select-item")
    tap(select)

    XCTAssertTrue(selection.waitForExistence(timeout: 3), "Select enters bubble selection mode")
    try await waitUntil(timeout: 3) { selection.label == multiLinePrompt }
    XCTAssertFalse(
      app.keyboards.firstMatch.exists,
      "Selecting a non-editable user bubble must not raise the software keyboard"
    )
    try await Task.sleep(for: .milliseconds(650))
    capture("user-message-selected-full")

    // Drag the leading selection handle inward to narrow the selected range.
    let handleStart = selection.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.12))
    let handleTarget = selection.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.12))
    handleStart.press(forDuration: 0.15, thenDragTo: handleTarget)
    try await Task.sleep(for: .milliseconds(500))
    let narrowed = selection.label
    XCTAssertFalse(narrowed.isEmpty, "Selection remains active after adjusting handle")
    XCTAssertNotEqual(narrowed, multiLinePrompt, "Dragging the handle narrows the selected range")
    XCTAssertTrue(multiLinePrompt.hasSuffix(narrowed), "Leading handle drag trims the start of the selection")
    capture("user-message-selected-adjusted")

    // Tap outside the bubble to clear selection and return the bubble to normal.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45)).tap()
    try await waitUntil(timeout: 3) { !selection.exists }
    XCTAssertTrue(multiLine.exists, "Bubble returns to its normal text view after tapping off")
    capture("user-message-selection-cleared")
    try await markSyncEnd()
  }

  func testQueuedMessageCanBeSentNowOrCancelled() async throws {
    struct Inbox: Decodable {
      struct Input: Decodable { var id: String; var delivery: String }
      var data: [Input]
    }
    func waitForInbox(_ description: String, _ check: (Inbox) -> Bool) async throws {
      for _ in 0..<40 {
        if let inbox = try? JSONDecoder().decode(Inbox.self, from: await fixture(path: "/api/session/ses_approval_root/inbox")),
           check(inbox) { return }
        try await Task.sleep(for: .milliseconds(100))
      }
      XCTFail("Inbox never became \(description)")
    }
    try await startLab("tool-running")
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true])
    let pill = app.buttons["queued-messages"]

    queueMessage("Hold this until the response ends")
    XCTAssertTrue(pill.waitForExistence(timeout: 4))
    try await waitForInbox("queued") { $0.data.first?.delivery == "queue" }
    tap(pill)
    XCTAssertTrue(app.navigationBars["Queued Messages"].waitForExistence(timeout: 3))
    capture("queued-message-row")
    // The row's own quiet ↑ sends it now.
    let sendNow = button("Send Now")
    XCTAssertTrue(sendNow.waitForExistence(timeout: 3))
    XCTAssertTrue(sendNow.isHittable)
    sendNow.tap()
    XCTAssertTrue(app.staticTexts["No Queued Messages"].waitForExistence(timeout: 3))
    try await waitForInbox("steering") { $0.data.first?.delivery == "steer" }
    tap(app.buttons["queued-messages-close"])
    try await Task.sleep(for: .milliseconds(600))
    capture("queued-message-sent-now")
    XCTAssertFalse(pill.exists, "Sent now, it leaves the pill")
    let steering = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Steering", "Steering")).firstMatch
    XCTAssertTrue(steering.waitForExistence(timeout: 3), "…and waits in the transcript as a steering row")

    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0])
    try await waitForInbox("delivered") { $0.data.isEmpty }
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true])

    queueMessage("Actually, never mind this one")
    XCTAssertTrue(pill.waitForExistence(timeout: 4))
    try await waitForInbox("queued again") { $0.data.first?.delivery == "queue" }
    tap(pill)
    let cancel = button("Cancel Message")
    XCTAssertTrue(cancel.waitForExistence(timeout: 3))
    cancel.tap()
    XCTAssertTrue(app.staticTexts["No Queued Messages"].waitForExistence(timeout: 3))
    try await waitForInbox("empty") { $0.data.isEmpty }
    tap(app.buttons["queued-messages-close"])
    XCTAssertFalse(pill.exists)
    XCTAssertFalse(app.staticTexts["Actually, never mind this one"].exists)
  }

  /// On device the hold never opened while a reply streamed: each update
  /// redrew the composer and dropped the context menu's press.
  func testHoldingSendWhileStreamingOffersQueue() async throws {
    try await startLab("long")
    XCTAssertTrue(text(containing: "Detail 12").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 30000])
    _ = try await fixture(path: "/lab/window-stream", body: ["durationMs": 20000, "intervalMs": 100])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Do this afterwards")
    let send = button("Send message")
    try await waitUntil(timeout: 3) { send.label == "Steer message" }
    send.press(forDuration: 0.8)
    let queue = button("Queue")
    XCTAssertTrue(queue.waitForExistence(timeout: 2), "One hold opens the delivery menu mid-stream")
    XCTAssertTrue(button("Steer").exists)
    capture("send-hold-menu-streaming")
    try await Task.sleep(for: .milliseconds(600))
    tap(queue)
    XCTAssertTrue(app.buttons["queued-messages"].waitForExistence(timeout: 6))
  }

  func testTableScrollsUnderFullWidthRules() async throws {
    let env = ProcessInfo.processInfo.environment
    let appearance = env["LAB_APPEARANCE"] ?? "dark"
    try await startLab("typography", launchArguments: interfaceStyleArguments(appearance))
    XCTAssertTrue(text(containing: "The Effect upgrade").waitForExistence(timeout: 10))
    let cell = text(containing: "Permission order")
    for _ in 0..<8 where !cell.isHittable { transcriptList.swipeUp(velocity: .slow) }
    XCTAssertTrue(cell.waitForExistence(timeout: 5))
    // Settle the table in the middle of the screen.
    for _ in 0..<3 where cell.frame.midY > 560 {
      transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).press(forDuration: 0.05, thenDragTo: transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)), withVelocity: 200, thenHoldForDuration: 0.3)
    }
    try await Task.sleep(for: .seconds(1.5))
    capture("table-\(appearance)")
    let from = cell.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 150, dy: 0))
    from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: -200, dy: 0)), withVelocity: 180, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(1.2))
    capture("table-\(appearance)-scrolled")
    from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: -200, dy: 0)), withVelocity: 180, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(1.2))
    capture("table-\(appearance)-end")
    from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 300, dy: 0)), withVelocity: 260, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(1.5))
  }

  func testDrawerButtonOverText() async throws {
    for appearance in ["dark", "light"] {
      try await startLab("typography", launchArguments: interfaceStyleArguments(appearance))
      let heading = text(containing: "The Effect upgrade, change by change")
      XCTAssertTrue(heading.waitForExistence(timeout: 10))
      // Text under the button, as when reading.
      for _ in 0..<3 where heading.frame.minY > 40 {
        transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).press(forDuration: 0.05, thenDragTo: transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)), withVelocity: 200, thenHoldForDuration: 0.3)
      }
      try await Task.sleep(for: .milliseconds(900))
      capture("drawer-icon-drawer-\(appearance)")
    }
  }

  func testLongFormMarkdownTypography() async throws {
    for appearance in ["dark", "light"] {
      try await startLab("typography", launchArguments: interfaceStyleArguments(appearance))
      let heading = text(containing: "The Effect upgrade, change by change")
      if !heading.waitForExistence(timeout: 3) {
        for _ in 0..<6 where !heading.exists { transcriptList.swipeDown() }
      }
      XCTAssertTrue(heading.waitForExistence(timeout: 10))
      // Start the capture at the top of the answer.
      for _ in 0..<3 where heading.frame.minY > 160 { transcriptList.swipeUp(velocity: .slow) }
      for _ in 0..<3 where heading.frame.minY < 100 { transcriptList.swipeDown(velocity: .slow) }
      try await Task.sleep(for: .milliseconds(700))
      capture("typography-\(appearance)")
      // A long code line fades at the card's edge; scrolled, the start fades too.
      let code = text(containing: "\"bash\": {")
      if code.exists {
        code.swipeLeft(velocity: .slow)
        try await Task.sleep(for: .milliseconds(700))
        capture("typography-\(appearance)-code-scrolled")
        code.swipeRight(velocity: .fast)
      }
      transcriptList.swipeUp(velocity: .slow)
      try await Task.sleep(for: .milliseconds(700))
      capture("typography-\(appearance)-2")
      // Tables share the code band: full width, scrolling to the screen edges.
      let cell = text(containing: "Permission order")
      for _ in 0..<6 where !cell.isHittable { transcriptList.swipeUp(velocity: .slow) }
      XCTAssertTrue(cell.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(700))
      capture("typography-\(appearance)-table")
      cell.swipeLeft(velocity: .slow)
      try await Task.sleep(for: .milliseconds(700))
      capture("typography-\(appearance)-table-scrolled")
    }
  }

  func testJumpToLatestSharesThePillRow() async throws {
    for appearance in ["light", "dark"] {
      // A long transcript that is still streaming, so a message can queue.
      try await startLab("long", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "Detail 12").waitForExistence(timeout: 10))
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 30000])
      _ = try await fixture(path: "/lab/window-stream", body: ["durationMs": 30000, "intervalMs": 1000])
      queueMessage("Hold this until the response ends")
      let pill = app.buttons["queued-messages"]
      XCTAssertTrue(pill.waitForExistence(timeout: 4))
      // The pill grows in; measure it alone, at rest.
      try await waitUntilStill([pill])
      // Accessibility can keep a moved pill's frame spanning where it was,
      // so measure its width alone at the row's end.
      let pillWidth = pill.frame.width
      let latest = app.buttons["Scroll to latest"]
      // A swipe that dismisses the keyboard and ends inside the space it
      // left settles back onto the end: swipe until one rests above it.
      for _ in 0..<4 {
        transcriptList.swipeDown()
        try await Task.sleep(for: .seconds(1.5))
        if latest.exists { break }
      }
      XCTAssertTrue(latest.waitForExistence(timeout: 5))
      // The jump button arrives with a transition; compare the row at rest.
      try await waitUntilStill([latest, pill])
      XCTAssertEqual(latest.frame.midY, pill.frame.midY, accuracy: 1, "One row, not a row of its own")
      XCTAssertGreaterThan(latest.frame.minX, pill.frame.minX + pillWidth, "The jump button trails the pill")
      XCTAssertGreaterThan(try app.inkFraction(in: latest.frame), 0.005)
      capture("jump-on-pill-row-\(appearance)")
      // The drag left the bottom: arriving content doesn't pull the reader back.
      try await Task.sleep(for: .milliseconds(1500))
      XCTAssertTrue(latest.exists, "Still browsing")
      latest.tap()
      try await waitUntil(timeout: 8) { !latest.exists }
      XCTAssertTrue(pill.exists)
    }
  }

  /// The pill row is part of the transcript's bottom inset: the run's
  /// Working line rests above the background-work capsule, both while
  /// following and after a jump to latest.
  func testWorkingRestsAboveThePillRow() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("background-work", launchArguments: interfaceStyleArguments(appearance))
      let capsule = app.buttons["background-activity"]
      XCTAssertTrue(capsule.waitForExistence(timeout: 10))
      // One streamed reply fills the screen, so the next run's end sits low.
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 0])
      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Fill the screen")
      tap(button("Send message"))
      XCTAssertTrue(app.staticTexts["Final streamed message"].waitForExistence(timeout: 10))
      try await waitUntil(timeout: 8) { !self.workingLine.exists }
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 30000])
      message.typeText("Check the layout")
      tap(button("Send message"))
      XCTAssertTrue(workingLine.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(900))
      assertWorkingClearsPills("following with the keyboard, \(appearance)")
      capture("working-above-pills-keyboard-\(appearance)")

      // The drag dismisses the keyboard (a swipe that ends inside the space
      // it left settles back onto the end); the jump returns to the end.
      let latest = button("Scroll to latest")
      for _ in 0..<3 {
        transcriptList.swipeDown()
        try await Task.sleep(for: .seconds(1.5))
        if latest.exists { break }
      }
      XCTAssertTrue(latest.waitForExistence(timeout: 5))
      XCTAssertEqual(latest.frame.midY, capsule.frame.midY, accuracy: 1, "The jump button shares the capsule's row")
      tap(latest)
      try await waitUntil(timeout: 8) { !latest.exists }
      try await Task.sleep(for: .milliseconds(600))
      XCTAssertTrue(workingLine.exists)
      assertWorkingClearsPills("after jump, \(appearance)")
      XCTAssertGreaterThan(try app.inkFraction(in: workingLine.frame), 0.005, "Working is painted, not just reported")
      capture("working-above-pills-\(appearance)")
    }
  }

  /// The capsule's row arriving while a finger holds the list at the end:
  /// on release the reader still follows and settles above the pill row,
  /// rather than browsing a row short of the end.
  func testPillRowArrivingUnderAFingerKeepsFollowing() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("background-work", launchArguments: interfaceStyleArguments(appearance) + ["-lab-scroll-trace"])
      let capsule = app.buttons["background-activity"]
      XCTAssertTrue(capsule.waitForExistence(timeout: 10))
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 0])
      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Fill the screen")
      tap(button("Send message"))
      let final = app.staticTexts["Final streamed message"]
      XCTAssertTrue(final.waitForExistence(timeout: 10))
      try await waitUntil(timeout: 8) { !self.workingLine.exists }
      // Keyboard down, back at the end.
      transcriptList.swipeDown()
      let latest = button("Scroll to latest")
      XCTAssertTrue(latest.waitForExistence(timeout: 5))
      tap(latest)
      try await waitUntil(timeout: 8) { !latest.exists }
      _ = try await fixture(path: "/lab/background-work", body: ["end": "now"])
      try await waitUntil(timeout: 5) { !capsule.exists }
      try await Task.sleep(for: .seconds(1))
      let without = try XCTUnwrap(composerInset())
      // Copy's frame is its touch target, which reaches 26 pt below the
      // glyph: measure where the end rests, not the target's reach.
      let replyEnd = { self.app.buttons.matching(identifier: "Copy reply").allElementsBoundByIndex.last?.frame ?? final.frame }
      let endWithout = replyEnd().maxY

      _ = try await fixture(path: "/lab/background-work", body: ["restartAfterMs": 1200])
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -24)), withVelocity: .slow, thenHoldForDuration: 2.5)
      XCTAssertTrue(capsule.waitForExistence(timeout: 3))
      try await Task.sleep(for: .seconds(1.5))
      capture("pill-row-under-finger-\(appearance)")
      let with = try XCTUnwrap(composerInset())
      XCTAssertGreaterThan(with, without, "The capsule's row is part of the inset")
      XCTAssertFalse(latest.exists, "The reader went nowhere, so still follows")
      // Still at the end: it rode up by the pill row's height.
      XCTAssertEqual(replyEnd().maxY, endWithout - CGFloat(with - without), accuracy: 1, "The end rests above the pill row")
    }
  }

  /// Rows that arrived while the app was away: a following reader watching
  /// the refresh land slides up to the new end in one bounded glide, rows
  /// already measured, rather than scrolling down through them as they size.
  func testReturningAfterACatchUpLandsAtTheEnd() async throws {
    try await startLab("long")
    try await waitUntilFollowing()
    // About two screens: within the follower's glide reach, where it crawled.
    _ = try await fixture(path: "/lab/catch-up", body: ["count": 16])
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))
    app.activate()
    let first = text(containing: "Catch-up question 000")
    let last = text(containing: "Catch-up answer 015, part 4")
    try await waitUntil(timeout: 10) { first.exists || last.exists }
    let shown = Date()
    let composer = app.descendants(matching: .any)["session-composer"]
    try await waitUntil(timeout: 5) { last.isHittable && last.frame.maxY <= composer.frame.minY + 1 }
    // The New slide lasts at most 0.62 s, plus 0.2 s if the end moves under
    // it; the rest is the queries' own time. Crawling the ~2 screens at the
    // arrival speed takes over 2 s.
    XCTAssertLessThan(Date().timeIntervalSince(shown), 1.6, "Slid to the end, not crawled")
    XCTAssertGreaterThan(last.frame.maxY, composer.frame.minY - 160, "At the end, not short of it")
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("catch-up-landed")
  }

  /// The same catch-up under a reader who scrolled up: they stay put, and
  /// the jump button offers the end.
  func testReturningWhileBrowsingKeepsThePlace() async throws {
    try await startLab("long")
    try await waitUntilFollowing()
    transcriptList.swipeDown()
    transcriptList.swipeDown()
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    let middle = transcriptList.frame.midY
    // A heading or prompt: their labels are unique in the transcript.
    let held = try XCTUnwrap(transcriptList.staticTexts.allElementsBoundByIndex
      .first { abs($0.frame.midY - middle) < 300 && ($0.label.hasPrefix("Detail ") || $0.label.hasPrefix("Review detail")) })
    let label = held.label
    let before = held.frame.minY
    _ = try await fixture(path: "/lab/catch-up", body: ["count": 40])
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))
    app.activate()
    // The refresh lands while the reader stays where they were.
    try await Task.sleep(for: .seconds(3))
    let same = transcriptList.staticTexts[label]
    XCTAssertTrue(same.exists)
    XCTAssertEqual(same.frame.minY, before, accuracy: 1, "The reader's place is kept")
    XCTAssertTrue(latest.exists)
    tap(latest)
    let last = text(containing: "Catch-up answer 039, part 4")
    try await waitUntil(timeout: 8) { !latest.exists && last.isHittable }
  }

  /// A lone jump button floats over the transcript: showing it moves no row.
  func testLoneJumpButtonKeepsInsets() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    let final = text(containing: "Detail 12")
    XCTAssertTrue(final.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { final.isHittable && !self.button("Scroll to latest").exists }
    try await Task.sleep(for: .milliseconds(600))
    let resting = try XCTUnwrap(composerInset())
    let restingEnd = final.frame.maxY
    transcriptList.swipeDown()
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertEqual(composerInset(), resting, "A lone jump button floats; the insets stay")
    tap(latest)
    try await waitUntil(timeout: 8) { !latest.exists }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(composerInset(), resting)
    XCTAssertEqual(final.frame.maxY, restingEnd, accuracy: 1, "The end rests where it did")
  }

  /// The composer's share of the list's bottom inset, from the
  /// `-lab-scroll-trace` value.
  private func composerInset() -> Int? {
    let value = transcriptList.value as? String ?? ""
    guard let range = value.range(of: "composer inset ") else { return nil }
    return Int(value[range.upperBound...].prefix { $0 == "-" || $0.isNumber })
  }

  var workingLine: XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Working")).firstMatch
  }

  private func assertWorkingClearsPills(_ context: String, file: StaticString = #filePath, line: UInt = #line) {
    let working = workingLine.frame
    let pills = ["background-activity", "queued-messages", "scroll-to-latest"]
      .map { app.buttons[$0] }.filter(\.exists).map(\.frame)
    XCTAssertFalse(pills.isEmpty, context, file: file, line: line)
    for pill in pills {
      XCTAssertFalse(working.intersects(pill), "\(context): Working \(working) under a pill \(pill)", file: file, line: line)
    }
    XCTAssertLessThanOrEqual(working.maxY, pills.map(\.minY).min() ?? 0, context, file: file, line: line)
  }
}
