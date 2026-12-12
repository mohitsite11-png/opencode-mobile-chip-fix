// test-tier: drawer
import XCTest

/// OC-528: opening the drawer with the composer's keyboard up keeps the
/// keyboard with the card (OC-244): the composer keeps its focus, the keys
/// slide with the card and rest beside the drawer under the card's edge,
/// never left over the drawer, and New Session and Settings stay at the
/// drawer's bottom. Opens the drawer two dozen times, by every way there is
/// (back from the home screen too), and checks every time. The traces keep the worst frame they saw (the
/// controls' highest, the keys' furthest from the card, the card's shortest),
/// so one bad frame fails too; and after each close the keyboard is still up
/// with the transcript at the bottom.
@MainActor
final class DrawerKeyboardStuckLabTests: SessionLabUITestCase {
  private enum Opening: CaseIterable {
    case button, fastSwipe, slowSwipe, midKeyboard, afterTyping, afterResume
  }

  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var message: XCUIElement { answerField(named: "Message") }
  private var closeCard: XCUIElement { app.buttons["Close session list"] }
  private var title: XCUIElement { app.descendants(matching: .any)["session-title"] }

  /// Taps the card beside the open drawer and waits for the session's title.
  private func closeDrawer(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    closeCard.tap()
    try await expect("\(what): the drawer closed onto the session", timeout: 4, file: file, line: line) {
      !self.closeCard.exists && self.title.exists
    }
  }
  private var newSession: XCUIElement { app.buttons["New Session"] }
  private var controls: XCUIElement { app.descendants(matching: .any)["drawer-controls-trace"] }
  private var keyboardTrace: XCUIElement { app.descendants(matching: .any)["drawer-keyboard-trace"] }

  /// `-lab-drawer-keyboard-trace`'s measurements, by name.
  private func trace() -> [String: CGFloat] { labValues(keyboardTrace) }

  /// How far the composer's top stands above the transcript's last row:
  /// the same after every close means the reader is still at the bottom.
  private func bottomGap() -> CGFloat {
    let rows = transcriptList.cells.allElementsBoundByIndex.filter { $0.frame.height > 0 && $0.frame.minY < message.frame.minY }
    return message.frame.minY - (rows.map(\.frame.maxY).max() ?? 0)
  }

  /// The composer has stopped moving (the keyboard finished coming back).
  private func waitForComposerToSettle() async throws {
    var last = message.frame.minY
    for _ in 0..<12 {
      try await Task.sleep(for: .milliseconds(150))
      let now = message.frame.minY
      if abs(now - last) < 0.5 { return }
      last = now
    }
  }

  /// Waits for `condition`, failing at the caller with what it waited for.
  private func expect(
    _ what: @autoclosure () -> String, timeout: TimeInterval = 5,
    file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline, !condition() { try await Task.sleep(for: .milliseconds(100)) }
    XCTAssertTrue(condition(), what(), file: file, line: line)
  }

  private func point(_ x: CGFloat, _ y: CGFloat = 0.4) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
  }

  /// `-lab-drawer-controls-trace`: where the controls' top is, and the
  /// highest it has ever been.
  private func controlsPosition() -> (top: CGFloat, highest: CGFloat) {
    let values = ((controls.value as? String) ?? "").split(separator: " ").compactMap {
      $0.split(separator: "=").last.flatMap { Double($0) }
    }
    return values.count == 2 ? (CGFloat(values[0]), CGFloat(values[1])) : (0, 0)
  }

  private func open(_ opening: Opening) {
    switch opening {
    case .button:
      // Not `tap(_:)`: with the keys up its reveal may scroll the transcript.
      button("Open sessions").tap()
    case .fastSwipe, .midKeyboard, .afterTyping, .afterResume:
      point(0.06).press(forDuration: 0.02, thenDragTo: point(0.55, 0.42), withVelocity: .fast, thenHoldForDuration: 0)
    case .slowSwipe:
      point(0.06).press(forDuration: 0.05, thenDragTo: point(0.86, 0.42), withVelocity: 160, thenHoldForDuration: 0.4)
    }
  }

  func testOpeningTheDrawerWithTheKeyboardUpKeepsItWithTheCard() async throws {
    try await openingWithTheKeyboardUpKeepsItWithTheCard(experiments: nil)
  }

  /// With the experiments Kit runs, where this broke on build 542.
  func testOpeningTheDrawerWithTheKeyboardUpKeepsItWithTheCardWithKitsExperiments() async throws {
    try await openingWithTheKeyboardUpKeepsItWithTheCard(experiments: Self.kitsExperiments)
  }

  private func openingWithTheKeyboardUpKeepsItWithTheCard(experiments: String?) async throws {
    var environment = launchEnvironment
    if let experiments { environment["OPENCODE_LAB_EXPERIMENTS"] = experiments }
    try await start(
      mode: "long", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-controls-trace", "-lab-drawer-keyboard-trace"],
      environment: environment
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))

    // Where the controls rest, with no keyboard anywhere.
    button("Open sessions").tap()
    XCTAssertTrue(newSession.waitForExistence(timeout: 5))
    XCTAssertTrue(controls.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    let rest = controlsPosition().top
    // Where the card rests, with no keyboard anywhere.
    let restingCardShort = trace()["cardShort"] ?? 0
    let restingNewSession = newSession.frame
    // On screen, as drawn: the controls trace measures in the drawer's own space.
    XCTAssertGreaterThan(restingNewSession.maxY, app.frame.height * 0.85, "The controls rest at the drawer's bottom")
    closeCard.tap()
    try await expect("the drawer closed onto the session", timeout: 3) { !self.closeCard.exists && self.message.exists }

    // At the bottom with the keyboard up.
    message.tapDrawn()
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await waitForComposerToSettle()
    let restingGap = bottomGap()
    let opensBefore = trace()["opens"] ?? 0

    let cycles = 24
    for cycle in 0..<cycles {
      let opening = Opening.allCases[cycle % Opening.allCases.count]
      let what = "Cycle \(cycle + 1) (\(opening))"
      switch opening {
      case .midKeyboard:
        // Opened while the keyboard is still rising: the composer tapped (or
        // the keyboard coming back from the last close) and swiped at once.
        if !keyboard.exists { message.tapDrawn() }
      case .afterTyping:
        if !keyboard.exists { message.tapDrawn() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "\(what): the composer takes the keyboard")
        message.typeText("a")
      case .afterResume:
        // Back to the app to find the keyboard still up, as Kit does.
        if !keyboard.exists { message.tapDrawn() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "\(what): the composer takes the keyboard")
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .milliseconds(700))
        app.activate()
        try await expect("back in the app", timeout: 5) { self.message.exists }
        _ = keyboard.waitForExistence(timeout: 2)
      default:
        if !keyboard.exists { message.tapDrawn() }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "\(what): the composer takes the keyboard")
        try await Task.sleep(for: .milliseconds(350))
      }

      open(opening)
      try await expect("\(what): the drawer opened", timeout: 5) { self.drawerRow("ses_lab_other_login").isHittable }
      try await Task.sleep(for: .milliseconds(500))
      if cycle == 0 {
        let still = XCTAttachment(screenshot: app.screenshot())
        still.name = "drawer-open-keyboard-up"
        still.lifetime = .keepAlways
        add(still)
      }
      // The composer keeps its focus and its keys, which rest with the card.
      XCTAssertTrue(keyboard.exists, "\(what): the keyboard stays up with the card")
      let (top, highest) = controlsPosition()
      XCTAssertEqual(top, rest, accuracy: 1, "\(what): the controls sit at the drawer's bottom")
      XCTAssertGreaterThanOrEqual(highest, rest - 1, "\(what): the controls never rose above their rest (highest \(highest))")
      XCTAssertEqual(newSession.frame.minY, restingNewSession.minY, accuracy: 1, "\(what): New Session sits at the bottom safe area")
      let measured = trace()
      XCTAssertEqual(measured["opens"] ?? 0, opensBefore + CGFloat(cycle + 1), "\(what): the opening was traced: \(measured)")
      XCTAssertLessThanOrEqual(measured["keysStray"] ?? .infinity, 2, "\(what): resting open, the keys were drawn away from the card, over the drawer: \(measured)")
      XCTAssertLessThanOrEqual(measured["cardShort"] ?? .infinity, restingCardShort + 1, "\(what): the card shrank above the keys: \(measured)")
      XCTAssertLessThanOrEqual(measured["openGap"] ?? .infinity, 6, "\(what): the transcript moved against the composer as the drawer opened: \(measured)")

      closeCard.tap()
      try await expect("\(what): the drawer closed onto the session", timeout: 3) { !self.closeCard.exists && self.message.exists }
      XCTAssertTrue(keyboard.waitForExistence(timeout: 3), "\(what): the keyboard is still up after closing")
      try await waitForComposerToSettle()
      XCTAssertEqual(bottomGap(), restingGap, accuracy: 2, "\(what): still at the bottom after closing")
    }
  }

  /// Kit's experiments on build 542, where reopening after a switch snapped.
  private static let kitsExperiments = "in-app-browser,background-call-intent"

  /// After a session chosen in the drawer, the drawer swiped open again
  /// follows the finger and then the spring, never snapping open: at once
  /// (reversing the close), a moment later, and once the session has settled;
  /// from the card's edge and from mid-screen.
  func testReopeningTheDrawerAfterASwitchFollowsTheFinger() async throws {
    try await reopeningAfterASwitchFollowsTheFinger(experiments: nil)
  }

  func testReopeningTheDrawerAfterASwitchFollowsTheFingerWithKitsExperiments() async throws {
    try await reopeningAfterASwitchFollowsTheFinger(experiments: Self.kitsExperiments)
  }

  private func reopeningAfterASwitchFollowsTheFinger(experiments: String?) async throws {
    var environment = launchEnvironment
    if let experiments { environment["OPENCODE_LAB_EXPERIMENTS"] = experiments }
    try await start(
      mode: "long", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-keyboard-trace"], environment: environment
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 6])
    try await Task.sleep(for: .seconds(1))
    button("Open sessions").tap()
    let rows = ["ses_lab_other_login", "ses_lab_other_upload", "ses_lab_other_3", "ses_lab_other_4", "ses_lab_other_5", "ses_lab_other_6"]
    let delays: [Duration] = [.zero, .milliseconds(150), .milliseconds(400), .seconds(1.2)]
    var drags = trace()["drags"] ?? 0
    for cycle in 0..<12 {
      let row = drawerRow(rows[cycle % rows.count])
      try await expect("waited for: row.isHittable", timeout: 5) { row.isHittable }
      try await Task.sleep(for: .milliseconds(300))
      let settles = trace()["settles"] ?? 0
      row.tap()
      if cycle % delays.count == delays.count - 1 {
        // Let the close finish: it slid shut rather than snapping.
        try await Task.sleep(for: .milliseconds(600))
        let closed = trace()
        XCTAssertEqual(closed["settles"] ?? 0, settles + 1, "Cycle \(cycle + 1): the row closed the drawer: \(closed)")
        XCTAssertGreaterThanOrEqual(closed["settleFrames"] ?? 0, 6, "Cycle \(cycle + 1): the drawer snapped shut: \(closed)")
      }
      let delay = delays[cycle % delays.count]
      if delay > .zero { try await Task.sleep(for: delay) }
      let fromEdge = cycle % 2 == 0
      let what = "Cycle \(cycle + 1) (\(delay) after the switch, from \(fromEdge ? "the edge" : "mid-screen"))"
      // Slowly, then held: the card should be under the finger the whole way.
      let start = point(fromEdge ? 0.06 : 0.4, 0.45)
      start.press(forDuration: 0.03, thenDragTo: point(fromEdge ? 0.55 : 0.85, 0.46), withVelocity: 220, thenHoldForDuration: 0.3)
      try await expect("waited for: self.closeCard.exists", timeout: 5) { self.closeCard.exists }
      try await Task.sleep(for: .milliseconds(500))
      let measured = trace()
      XCTAssertEqual(measured["drags"] ?? 0, drags + 1, "\(what): the swipe moved the drawer as a drag: \(measured)")
      drags = measured["drags"] ?? drags
      XCTAssertLessThan(measured["dragJump"] ?? .infinity, 40, "\(what): the card jumped as the drag began: \(measured)")
      XCTAssertLessThan(measured["dragStep"] ?? .infinity, 80, "\(what): the card snapped rather than following the finger: \(measured)")
      XCTAssertGreaterThanOrEqual(measured["dragFrames"] ?? 0, 10, "\(what): the card got there in too few frames to have followed the finger: \(measured)")
    }

    // The drawer's button slides it shut and open too.
    try await closeDrawer("After the cycles")
    try await Task.sleep(for: .milliseconds(400))
    let settles = trace()["settles"] ?? 0
    button("Open sessions").tap()
    try await expect("waited for: self.closeCard.exists", timeout: 5) { self.closeCard.exists }
    try await Task.sleep(for: .seconds(1))
    let opened = trace()
    XCTAssertEqual(opened["settles"] ?? 0, settles + 1, "The button opened the drawer: \(opened)")
    XCTAssertGreaterThanOrEqual(opened["settleFrames"] ?? 0, 6, "The drawer snapped open from its button: \(opened)")
    try await closeDrawer("After the button")
  }
}
