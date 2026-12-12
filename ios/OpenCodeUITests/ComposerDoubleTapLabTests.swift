// test-tier: composer
import XCTest

/// Kit (build 702): double-tapping a word in the composer opened the model
/// picker instead of selecting it. A finger's second tap lands a little
/// lower than its first, and the model chip's 44 pt target starts under
/// the text's last line. A double tap that starts on the text selects
/// a word wherever its second tap lands, and never reaches the model chip.
@MainActor
final class ComposerDoubleTapLabTests: SessionLabUITestCase {
  private var modelChip: XCUIElement { app.buttons["composer-model"] }
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var selectionTrace: XCUIElement { app.descendants(matching: .any)["drawer-keyboard-trace"] }
  private var pickerList: XCUIElement { app.descendants(matching: .any)["model-list"] }
  private var modelSheet: XCUIElement { app.navigationBars["Model"] }
  private let draft = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike"

  /// The first responder's selected length (`DrawerKeyboardTrace`).
  private func selectionLength() -> Int {
    guard selectionTrace.waitForExistence(timeout: 2), let value = selectionTrace.value as? String else { return 0 }
    let pair = value.split(separator: " ").first { $0.hasPrefix("selection=") }
    return pair.flatMap { Double($0.dropFirst("selection=".count)) }.map(Int.init) ?? 0
  }

  private func at(_ point: CGPoint) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
  }

  private func start(typing text: String? = nil) async throws -> XCUIElement {
    try await start(
      mode: "long", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-keyboard-trace"],
      environment: launchEnvironment
    )
    let field = answerField(named: "Message")
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tapDrawn(at: .centre)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    field.typeText(text ?? draft)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(modelChip.waitForExistence(timeout: 5))
    try await waitUntilStill([field, modelChip])
    if text == nil { XCTAssertGreaterThan(field.frame.height, 50, "The draft wraps onto two lines") }
    return field
  }

  /// Double taps on the draft's last line, the second tap landing as far
  /// down as `drift` (into the row gap, the text's reach above the chip,
  /// and the chip's target).
  private func doubleTapsSelectWords(field: XCUIElement) async throws {
    let model = modelChip.value as? String
    let frame = field.frame, chip = modelChip.frame
    XCTAssertLessThanOrEqual(frame.maxY, chip.minY, "The chip's target starts below the text")
    let lastLine = frame.maxY - 12
    let points: [(x: CGFloat, drift: CGFloat)] = [
      (frame.minX + 24, 0),
      (chip.midX, 0),
      // In the row gap and just above the chip's lowered target: the
      // composer's own tap takes the second tap.
      (chip.midX, frame.maxY + 5 - lastLine),
      (chip.minX + 12, chip.minY - 3 - lastLine),
      // Near the chip's edge: the second tap lands inside its target.
      (chip.minX + 12, chip.minY + 6 - lastLine),
      (chip.midX, chip.minY + 10 - lastLine),
      (chip.maxX - 8, chip.minY + 4 - lastLine),
    ]
    for (index, point) in points.enumerated() {
      let first = CGPoint(x: point.x, y: lastLine)
      let second = CGPoint(x: point.x, y: lastLine + point.drift)
      // The second tap 0.2 s after the first, drifted down.
      TouchPath.taps([(at(first), 0), (at(second), 0.2)])
      try await Task.sleep(for: .milliseconds(900))
      let shot = XCTAttachment(screenshot: app.screenshot())
      shot.name = "double tap \(index)"
      shot.lifetime = .keepAlways
      add(shot)
      XCTAssertFalse(pickerList.exists || modelSheet.exists, "Double tap \(index) didn't open the model picker")
      XCTAssertGreaterThan(selectionLength(), 0, "Double tap \(index) selected a word")
      XCTAssertEqual(modelChip.value as? String, model, "Double tap \(index) left the model alone")
      XCTAssertEqual(field.value as? String, draft, "Double tap \(index) left the draft alone")
      if pickerList.exists || modelSheet.exists { app.swipeDown(); try await Task.sleep(for: .seconds(1)) }
    }
  }

  func testDoubleTapSelectsAWordNotTheModel() async throws {
    let field = try await start()
    try await doubleTapsSelectWords(field: field)
  }

  /// A tap that places the caret, then a deliberate tap on the chip well
  /// across from it, is two taps: the chip opens the picker.
  func testCaretTapThenAFarChipTapOpensThePicker() async throws {
    let field = try await start()
    let frame = field.frame, chip = modelChip.frame
    let caret = CGPoint(x: frame.maxX - 30, y: frame.maxY - 12)
    TouchPath.taps([(at(caret), 0), (at(CGPoint(x: chip.midX, y: chip.midY)), 0.2)])
    XCTAssertTrue(
      pickerList.waitForExistence(timeout: 3) || modelSheet.waitForExistence(timeout: 2),
      "The chip tap opened the model picker"
    )
  }

  /// A tap on an inline autocomplete chip isn't a tap on the text: a model
  /// chip tap right after it, just below it, still opens the picker.
  func testTappingAnAutocompleteChipThenTheModelOpensThePicker() async throws {
    let field = try await start(typing: "/rev")
    let row = app.buttons["autocomplete-row-command:review"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    tap(row)
    let token = app.descendants(matching: .any)["composer-chip-command:review"]
    XCTAssertTrue(token.waitForExistence(timeout: 3))
    try await waitUntilStill([field, modelChip, token])
    let chip = modelChip.frame
    let x = min(max(token.frame.midX, chip.minX + 12), chip.maxX - 12)
    TouchPath.taps([(at(CGPoint(x: token.frame.midX, y: token.frame.midY)), 0), (at(CGPoint(x: x, y: chip.minY + 6)), 0.2)])
    XCTAssertTrue(
      pickerList.waitForExistence(timeout: 3) || modelSheet.waitForExistence(timeout: 2),
      "The model tap opened the picker"
    )
  }
}
