// test-tier: composer
import XCTest

/// Kit: “Trying to select text in the composer always actually brings it up
/// or down because of our swipe action. If you're selecting text, we have to
/// make sure it doesn't do the swipe action.” Dragging a selection's handle
/// or the loupe down a multi-line draft keeps the keyboard and the composer
/// where they are; a plain swipe down still puts the keyboard away.
@MainActor
final class ComposerTextSelectionLabTests: SessionLabUITestCase {
  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var selectionTrace: XCUIElement { app.descendants(matching: .any)["drawer-keyboard-trace"] }

  /// The first responder's selection (`DrawerKeyboardTrace`): its length and
  /// the middle of its end caret, in the window.
  private func selection() -> (length: Int, end: CGPoint) {
    let pairs = labValues(selectionTrace)
    return (Int(pairs["selection"] ?? 0), CGPoint(x: pairs["selectionEndX"] ?? 0, y: pairs["selectionEndY"] ?? 0))
  }

  private func at(_ point: CGPoint) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
  }

  private func attach(_ name: String) {
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  /// Focuses the composer with a draft of a few lines, under the cap.
  private func startWithDraft() async throws -> XCUIElement {
    try await start(
      mode: "long", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-keyboard-trace"]
    )
    let field = answerField(named: "Message")
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    tap(field)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    field.typeText("Selecting words in this draft should never put the keyboard away or pull the composer around")
    try await Task.sleep(for: .seconds(1))
    try await waitUntilStill([composer])
    XCTAssertGreaterThan(field.frame.height, 50, "The draft wraps onto several lines")
    return field
  }

  func testDraggingASelectionHandleDownKeepsTheKeyboard() async throws {
    let field = try await startWithDraft()
    let composerHeight = composer.frame.height

    // Select a word on the first line, then drag its end handle down a line.
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.2)).doubleTap()
    try await Task.sleep(for: .milliseconds(700))
    attach("a word selected")
    let selected = selection()
    XCTAssertGreaterThan(selected.length, 0, "The double tap selected a word")
    guard selected.length > 0 else { return }

    at(selected.end).press(
      forDuration: 0.05, thenDragTo: at(CGPoint(x: selected.end.x, y: selected.end.y + 60)),
      withVelocity: 400, thenHoldForDuration: 0.2
    )
    try await Task.sleep(for: .seconds(1))
    attach("after the handle drag")
    XCTAssertTrue(keyboard.exists, "Dragging the selection's handle down keeps the keyboard up")
    XCTAssertEqual(composer.frame.height, composerHeight, accuracy: 2, "The composer didn't collapse")
    XCTAssertGreaterThanOrEqual(selection().length, selected.length, "The handle's drag is the selection's")

    // A quick drag that starts on the selection is the selection's too.
    let onSelection = selection().end
    at(CGPoint(x: onSelection.x - 8, y: onSelection.y)).press(
      forDuration: 0.05, thenDragTo: at(CGPoint(x: onSelection.x - 8, y: onSelection.y + 80)),
      withVelocity: .fast, thenHoldForDuration: 0
    )
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(keyboard.exists, "A drag on the selection keeps the keyboard up")
  }

  func testDraggingTheLoupeDownKeepsTheKeyboard() async throws {
    let field = try await startWithDraft()
    let composerHeight = composer.frame.height

    // A long press brings up the loupe; dragging it down moves the caret.
    let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.2))
    start.press(forDuration: 0.8, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 70)), withVelocity: 300, thenHoldForDuration: 0.2)
    try await Task.sleep(for: .seconds(1))
    attach("after the loupe drag")
    XCTAssertTrue(keyboard.exists, "Dragging the loupe down keeps the keyboard up")
    XCTAssertEqual(composer.frame.height, composerHeight, accuracy: 2, "The composer didn't collapse")

    // With nothing selected, a quick swipe down still puts the keyboard away.
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.9)).tap()
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(selection().length, 0)
    let rect = composer.frame
    let swipe = at(CGPoint(x: rect.midX, y: rect.minY + 24))
    swipe.press(forDuration: 0.05, thenDragTo: swipe.withOffset(CGVector(dx: 0, dy: 80)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertFalse(keyboard.exists, "A plain swipe down on the composer still dismisses the keyboard")
  }
}
