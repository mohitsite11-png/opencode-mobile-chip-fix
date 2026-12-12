// test-tier: composer
import XCTest

/// Taps aimed at the text kept opening the model picker. With the composer
/// expanded and the keyboard down (a draft, a new session), a tap between
/// the text and the model chip focuses the text; the chip still opens the
/// picker across its whole 44 pt target, which sits from just above its
/// label to the glass's bottom edge.
@MainActor
final class ComposerTapZoneLabTests: SessionLabUITestCase {
  private var modelChip: XCUIElement { app.buttons["composer-model"] }
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }
  private var pickerList: XCUIElement { app.descendants(matching: .any)["model-list"] }
  private var modelSheet: XCUIElement { app.navigationBars["Model"] }
  private var pickerShown: Bool { pickerList.exists || modelSheet.exists }

  private func tap(at point: CGPoint) {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
  }

  private func environment(agents: Bool = false) -> [String: String] {
    var environment = launchEnvironment
    if agents { environment["OPENCODE_LAB_EXPERIMENTS"] = "agent-selection" }
    return environment
  }

  /// A drag on the transcript puts the keys away; a draft keeps it expanded.
  private func putKeyboardAway(_ field: XCUIElement) async throws {
    if keyboard.exists {
      if transcriptList.exists, transcriptList.frame.height > 200 {
        transcriptList.swipeDown(velocity: .fast)
      } else {
        // A new session's draft: a swipe down on the composer.
        let rect = composer.frame
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: rect.midX, dy: rect.minY + 18))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 110)), withVelocity: .fast, thenHoldForDuration: 0)
      }
      try await waitUntil(timeout: 4) { !self.keyboard.exists }
    }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(modelChip.waitForExistence(timeout: 3), "The expanded composer shows the model chip")
    try await waitUntilStill([field, modelChip])
  }

  private func closePicker() async throws {
    guard pickerShown else { return }
    if modelSheet.exists { app.swipeDown(velocity: .fast) } else { tap(at: CGPoint(x: app.frame.midX, y: 120)) }
    try await waitUntil(timeout: 4) { !self.pickerShown }
    try await Task.sleep(for: .milliseconds(600))
  }

  /// Between the text and `control` (the model chip unless given), at its
  /// middle and both its ends: each tap focuses the text. Then the
  /// control's own target acts at its top and at the glass's bottom edge.
  private func assertTapZones(
    field: XCUIElement, _ state: String, control: XCUIElement? = nil,
    opened: (() -> Bool)? = nil, close: (() async throws -> Void)? = nil
  ) async throws {
    let control = control ?? modelChip
    let opened = opened ?? { self.pickerShown }
    let close = close ?? { try await self.closePicker() }
    let text = field.frame, target = control.frame
    let glass = composer.frame
    XCTAssertGreaterThanOrEqual(target.height, 43.5, "\(state): the target is 44 pt (\(target))")
    XCTAssertGreaterThan(target.minY, text.maxY + 12, "\(state): the target starts below the row gap (\(target) under \(text))")
    XCTAssertLessThanOrEqual(target.maxY, glass.maxY + 0.5, "\(state): the target stays on the glass (\(target) in \(glass))")
    let model = modelChip.value as? String
    let gap = [text.maxY + 2, (text.maxY + target.minY) / 2, target.minY - 3]
    for y in gap {
      for x in [target.minX + 8, target.midX, target.maxX - 8] {
        try await putKeyboardAway(field)
        tap(at: CGPoint(x: x, y: y))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3), "\(state): a tap at \(Int(x)),\(Int(y)) (\(Int(y - text.maxY)) pt under the text) focuses it")
        XCTAssertFalse(opened(), "\(state): a tap at \(Int(x)),\(Int(y)) leaves the control shut")
        if opened() { try await close() }
      }
    }
    for y in [target.minY + 3, target.maxY - 3] {
      try await putKeyboardAway(field)
      tap(at: CGPoint(x: target.midX, y: y))
      try await waitUntil(timeout: 4) { opened() }
      XCTAssertTrue(opened(), "\(state): a tap \(Int(y - target.minY)) pt into the target opens it")
      try await close()
    }
    XCTAssertEqual(modelChip.value as? String, model, "\(state): the model is unchanged")
    capture("composer-tap-zones-\(state)")
  }

  /// + keeps its whole target on its face, the text's reach under it:
  /// a tap at its top corners opens the attachment menu.
  private func assertPlusTakesItsTop(field: XCUIElement, _ state: String) async throws {
    let plus = app.buttons["attachment-menu-button"]
    let menu = app.descendants(matching: .any)["attachment-menu"]
    for corner in [TapPoint.topLeft, .topRight] {
      try await putKeyboardAway(field)
      plus.tapDrawn(at: corner)
      XCTAssertTrue(menu.waitForExistence(timeout: 3), "\(state): + opens its menu from its \(corner) corner (\(plus.frame))")
      tap(at: CGPoint(x: app.frame.midX, y: 120))
      try await waitUntil(timeout: 4) { !menu.exists }
      try await Task.sleep(for: .milliseconds(600))
    }
  }

  private func typedDraft(agents: Bool = false) async throws -> XCUIElement {
    try await start(
      mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"), environment: environment(agents: agents)
    )
    let field = answerField(named: "Message")
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tapDrawn(at: .centre)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    field.typeText("Check the tap zones")
    try await putKeyboardAway(field)
    return field
  }

  func testTapsBetweenTextAndModelFocusTheDraft() async throws {
    let field = try await typedDraft()
    try await assertTapZones(field: field, "draft")
    try await assertPlusTakesItsTop(field: field, "draft")
  }

  /// A new session's empty composer rests expanded: the same zones.
  func testTapsBetweenTextAndModelFocusANewSession() async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"), environment: environment()
    )
    try await openDrawer()
    tap(button("New Session"))
    XCTAssertTrue(app.buttons["All Projects"].waitForExistence(timeout: 8), "A new session's draft opened")
    let field = answerField(named: "Message")
    XCTAssertTrue(field.waitForExistence(timeout: 8))
    try await putKeyboardAway(field)
    try await assertTapZones(field: field, "new-session")
  }

  /// Agent Selection's chip is a `Menu`: its lowered target opens the menu,
  /// and taps above it focus the text.
  func testTapsBetweenTextAndAgentFocusTheDraft() async throws {
    let field = try await typedDraft(agents: true)
    let agent = app.buttons["composer-agent"]
    XCTAssertTrue(agent.waitForExistence(timeout: 5))
    try await waitUntilStill([field, agent])
    let menu = app.descendants(matching: .any).matching(NSPredicate(
      format: "(elementType == %d OR elementType == %d) AND (label BEGINSWITH 'Build' OR label BEGINSWITH 'Plan') AND identifier != 'composer-agent'",
      XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.switch.rawValue
    )).firstMatch
    let loading = app.staticTexts["Loading Agents…"]
    try await assertTapZones(
      field: field, "agent", control: agent,
      opened: { menu.exists || loading.exists },
      close: {
        self.tap(at: CGPoint(x: self.app.frame.midX, y: 120))
        try await self.waitUntil(timeout: 4) { !menu.exists && !loading.exists }
        try await Task.sleep(for: .milliseconds(600))
      }
    )
  }
}
