// test-tier: transcript
import XCTest

/// Selecting text in an assistant reply works like iOS text: one selection
/// across the whole reply (headings, lists, code, quotes), and a handle held
/// near the top or bottom of the visible list scrolls it, finger still or not.
@MainActor
final class TranscriptSelectionLabTests: SessionLabUITestCase {
  private var keyboardTrace: XCUIElement { app.descendants(matching: .any)["drawer-keyboard-trace"] }
  private var copyItem: XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch }
  private var quoteItem: XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Quote")).firstMatch }

  private func trace() -> [String: CGFloat] { labValues(keyboardTrace) }

  private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
  }

  private func selectionLength() -> CGFloat { trace()["selection"] ?? 0 }

  /// Waits (up to `timeout`) until the selection settles, returning its length.
  private func settledSelection(timeout: TimeInterval = 2) async throws -> CGFloat {
    var last = selectionLength()
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      try await Task.sleep(for: .milliseconds(250))
      let now = selectionLength()
      if now == last { return now }
      last = now
    }
    return last
  }

  private func startMarkdown(_ appearance: String = "dark") async throws -> XCUIElement {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance) + ["-lab-drawer-keyboard-trace"]
    )
    let item = text(containing: "Keep the composer reachable")
    XCTAssertTrue(item.waitForExistence(timeout: 10))
    try await waitUntilStill([item])
    return item
  }

  /// A hold selects a word; its end handle drags on through the list, the
  /// divider, a heading and a code block into the closing quote as one
  /// selection, which Copy copies. With the keyboard up (selecting neither
  /// raises nor dismisses it), Select All and Quote hand the whole reply to
  /// the composer, code in its fence.
  func testOneSelectionRunsAcrossBlocksAndCopiesAndQuotes() async throws {
    let item = try await startMarkdown()
    let quote = text(containing: "The fixture controls the conversation")
    XCTAssertTrue(quote.waitForExistence(timeout: 5))

    item.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(forDuration: 1.0)
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "A hold on reply text selects it and shows the menu")
    XCTAssertTrue(quoteItem.exists, "Quote sits beside Copy")
    let word = try await settledSelection()
    XCTAssertGreaterThan(word, 0, "The hold selected a word: \(trace())")
    XCTAssertFalse(app.keyboards.firstMatch.exists, "Selecting never raises the keyboard")

    // The end handle, down onto the closing quote's last line.
    var selected = trace()
    let end = CGPoint(x: selected["selectionEndX"] ?? 0, y: selected["selectionEndY"] ?? 0)
    XCTAssertGreaterThan(end.y, 0, "The end handle shows: \(selected)")
    at(end.x, end.y).press(forDuration: 0.1, thenDragTo: at(quote.frame.maxX - 4, quote.frame.maxY - 8), withVelocity: 600, thenHoldForDuration: 0.3)
    let grown = try await settledSelection()
    selected = trace()
    XCTAssertGreaterThan(grown, 250, "The selection ran on across the list, heading, code and quote: \(selected)")
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "The menu returns when the handle lets go")
    capture("reply-selection-across-blocks")
    tap(copyItem)
    try await waitUntil(timeout: 3) { !self.copyItem.exists }
    XCTAssertEqual(selectionLength(), grown, "Copy keeps the selection")

    // A tap away lets it go, and the reader follows the end again.
    at(app.frame.width * 0.5, app.frame.height * 0.5).tap()
    try await waitUntil(timeout: 3) { self.selectionLength() == 0 }
    try await waitUntil(timeout: 3) { !self.app.buttons["scroll-to-latest"].exists }
    try await waitUntilStill([quote])

    // Paste into the composer: the copy keeps list numbers, blank lines
    // between blocks, and code without its fence.
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
    message.press(forDuration: 1.0)
    let paste = menuItem("Paste")
    XCTAssertTrue(paste.waitForExistence(timeout: 4), "The composer offers Paste")
    tap(paste)
    // Thirteen lines: the composer holds them as a Pasted Text card. The
    // copy's exact shape is `TranscriptSelectionTests`'.
    XCTAssertTrue(text(containing: "13 lines").waitForExistence(timeout: 4), "Copy put the selection's 13 lines on the pasteboard")

    // With the keyboard up: a hold on the quote above the composer, Select All, Quote.
    try await waitUntilStill([quote])
    quote.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.3)).press(forDuration: 1.0)
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "Selecting with the keyboard up shows the menu")
    XCTAssertTrue(app.keyboards.firstMatch.exists, "Selecting never dismisses the keyboard")
    let selectAll = menuItem("Select All")
    XCTAssertTrue(selectAll.exists, "Select All is offered for part of the reply")
    tap(selectAll)
    try await waitUntil(timeout: 3) { self.selectionLength() > grown }
    XCTAssertTrue(quoteItem.waitForExistence(timeout: 4), "The menu returns after Select All")
    capture("reply-selection-keyboard-up")
    tap(quoteItem)
    try await waitUntil(timeout: 3) { ((message.value as? String) ?? "").contains("```swift") }
    let draft = (message.value as? String) ?? ""
    XCTAssertTrue(draft.hasPrefix("> "), "The quote is a blockquote: \(draft.debugDescription)")
    XCTAssertTrue(draft.contains("> I found the layout issue"), "Select All took the reply from its start: \(draft.debugDescription)")
    XCTAssertTrue(draft.contains("> ```swift\n> struct SessionSummary"), "Code keeps its fence inside the quote: \(draft.debugDescription)")
    XCTAssertTrue(draft.contains("> The fixture controls the conversation"), "The quote reaches the reply's end: \(draft.debugDescription)")
    XCTAssertEqual(selectionLength(), 0, "Quote lets the selection go")
  }

  private func menuItem(_ label: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
  }

  /// A double tap selects a word, in prose and in code; a tap elsewhere lets it go.
  func testDoubleTapSelectsAWordAndATapAwayLetsGo() async throws {
    let item = try await startMarkdown("light")
    item.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).doubleTap()
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "A double tap selects and shows the menu")
    let word = try await settledSelection()
    XCTAssertGreaterThan(word, 0)
    XCTAssertLessThan(word, 20, "Just the word")
    // Room above it: the menu sits above the word, as over a text view.
    let caretY = trace()["selectionStartY"] ?? 0
    XCTAssertLessThan(copyItem.frame.maxY, caretY - 4, "The menu opens above a short selection (menu \(copyItem.frame), caret y \(caretY))")
    capture("reply-double-tap-light")

    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)).tap()
    try await waitUntil(timeout: 3) { self.selectionLength() == 0 }
    // Back to following the end, as before the selection.
    try await waitUntil(timeout: 3) { !self.app.buttons["scroll-to-latest"].exists }
    capture("reply-selection-tapped-away")

    // In code: a word on the long line, then the band scrolled sideways a
    // little, keeping the highlight on its word in view.
    let code = text(containing: "struct SessionSummary")
    XCTAssertTrue(code.waitForExistence(timeout: 5))
    let line = code.frame.minY + code.frame.height * 0.7
    at(app.frame.width * 0.62, line).doubleTap()
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "A double tap selects in code")
    let codeWord = try await settledSelection()
    XCTAssertGreaterThan(codeWord, 0)
    let before = trace()["selectionStartX"] ?? 0
    // On the closing brace's line, clear of the menu above the word.
    at(app.frame.width * 0.85, line + 18).press(forDuration: 0.05, thenDragTo: at(app.frame.width * 0.55, line + 18), withVelocity: 300, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .milliseconds(1_000))
    XCTAssertEqual(selectionLength(), codeWord, "Scrolling the code keeps the selection")
    let after = trace()["selectionStartX"] ?? 0
    XCTAssertLessThan(after, before - 20, "The highlight moved with the code (start \(before) → \(after))")
    XCTAssertGreaterThan(after, 20, "The highlight is still in view")
    capture("reply-selection-code-scrolled")
  }

  private func startFar() async throws {
    try await start(
      mode: "far", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-keyboard-trace"]
    )
    let end = text(containing: "Far reply 14 ends here")
    XCTAssertTrue(end.waitForExistence(timeout: 10))
    try await waitUntilStill([end])
  }

  /// The first visible prose line at least `minY` down the screen.
  private func proseLine(below minY: CGFloat, above maxY: CGFloat) -> XCUIElement? {
    app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "I found the layout issue")).allElementsBoundByIndex
      .first { $0.frame.minY > minY && $0.frame.maxY < maxY }
  }

  /// From the end of a long reply, the start handle held under the header
  /// scrolls the list up and the selection grows with it, the finger still;
  /// letting go leaves the reader there, browsing.
  func testHoldingTheStartHandleUnderTheHeaderScrollsUp() async throws {
    try await startFar()
    // The session may open at its New divider, the last reply's top: go to its end.
    let heading = text(containing: "Far part 14")
    let transcript = app.collectionViews.firstMatch
    for _ in 0..<4 where heading.exists && heading.frame.minY > app.buttons["session-title"].frame.maxY - 30 {
      transcript.swipeUp(velocity: .fast)
      try await Task.sleep(for: .milliseconds(1_200))
    }
    XCTAssertFalse(heading.exists && heading.frame.minY > app.buttons["session-title"].frame.maxY - 30, "The reply's start is above the screen")
    let composer = app.descendants(matching: .any)["session-composer"]
    let title = app.buttons["session-title"]
    let paragraph = try XCTUnwrap(proseLine(below: app.frame.height * 0.45, above: composer.frame.minY - 40), "A paragraph above the composer")
    paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.15)).press(forDuration: 1.0)
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4))
    let word = try await settledSelection()
    XCTAssertGreaterThan(word, 0)
    let selected = trace()
    let start = CGPoint(x: selected["selectionStartX"] ?? 0, y: selected["selectionStartY"] ?? 0)
    XCTAssertGreaterThan(start.y, 0, "The start handle shows: \(selected)")

    // Into the top edge zone, at the header's foot, then held still.
    let edge = title.frame.maxY
    at(start.x, start.y).press(forDuration: 0.1, thenDragTo: at(start.x + 30, edge), withVelocity: 800, thenHoldForDuration: 2.0)
    let grown = try await settledSelection()
    XCTAssertGreaterThan(grown, word + 800, "Held still at the top edge, the list scrolled and the selection grew: \(trace())")
    capture("reply-selection-autoscroll-up")
    XCTAssertTrue(heading.exists && heading.frame.minY > title.frame.maxY - 30, "The list scrolled up to the reply's start")
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertTrue(app.buttons["scroll-to-latest"].waitForExistence(timeout: 6), "Letting go leaves the reader browsing, not snapped back to the end")

    // Scrolled under the header, the selection blurs with the text it
    // covers: no sharp tint or handle shows above the header's foot.
    let headingTop = heading.frame.minY
    at(app.frame.width * 0.5, app.frame.height * 0.7)
      .press(forDuration: 0.05, thenDragTo: at(app.frame.width * 0.5, app.frame.height * 0.55), withVelocity: 300, thenHoldForDuration: 0.5)
    try await Task.sleep(for: .milliseconds(900))
    XCTAssertGreaterThan(selectionLength(), word, "Scrolling keeps the selection")
    XCTAssertLessThan(heading.frame.minY, headingTop - 60, "The selected heading went up under the header")
    capture("reply-selection-under-header")
    let band = CGRect(x: 0, y: 0, width: app.frame.width, height: title.frame.minY - 4)
    let pixels = try app.rgba(in: band)
    var vivid = 0
    for i in stride(from: 0, to: pixels.count, by: 4) where Int(pixels[i + 2]) > 200 && Int(pixels[i]) < 70 && Int(pixels[i + 1]) < 170 { vivid += 1 }
    XCTAssertLessThan(vivid, 40, "No sharp selection tint or handle over the status bar (\(vivid) vivid blue pixels)")
  }

  /// Above the composer the end handle, held still, scrolls the list down.
  func testHoldingTheEndHandleAboveTheComposerScrollsDown() async throws {
    try await startFar()
    let transcript = app.collectionViews.firstMatch
    for _ in 0..<3 { transcript.swipeDown(velocity: .fast) }
    try await Task.sleep(for: .milliseconds(1_200))
    let composer = app.descendants(matching: .any)["session-composer"]
    let paragraph = try XCTUnwrap(proseLine(below: app.frame.height * 0.25, above: app.frame.height * 0.6), "A paragraph mid-screen")
    paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).press(forDuration: 1.0)
    XCTAssertTrue(copyItem.waitForExistence(timeout: 4))
    let word = try await settledSelection()
    let selected = trace()
    let end = CGPoint(x: selected["selectionEndX"] ?? 0, y: selected["selectionEndY"] ?? 0)
    XCTAssertGreaterThan(end.y, 0, "The end handle shows: \(selected)")

    let edge = composer.frame.minY - 30
    at(end.x, end.y).press(forDuration: 0.1, thenDragTo: at(end.x, edge), withVelocity: 800, thenHoldForDuration: 2.0)
    let grown = try await settledSelection()
    XCTAssertGreaterThan(grown, word + 600, "Held still above the composer, the list scrolled and the selection grew: \(trace())")
    capture("reply-selection-autoscroll-down")
  }
}
