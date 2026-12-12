import XCTest

/// The keyboard across the drawer in the session lab (OC-244): the composer
/// keeps its focus and place while the drawer opens (the real keys slide
/// with the card and rest beside the open drawer), closing it onto the same
/// session brings the keys straight back with nothing moving,
/// and a session chosen in the drawer opens with the keyboard down, its card
/// sliding in without a jump.
@MainActor
final class DrawerKeyboardLabTests: SessionLabUITestCase {
  private var reducesMotion = false
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private var message: XCUIElement { answerField(named: "Message") }
  private var title: XCUIElement { app.descendants(matching: .any)["session-title"] }

  private func point(_ x: CGFloat, _ y: CGFloat = 0.4) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
  }

  /// A long session on screen with the other lab sessions listed, and the
  /// composer holding the keyboard.
  func startWithTheKeyboardUp() async throws {
    let arguments = interfaceStyleArguments(LabCompare.appearance ?? "dark") + (reducesMotion ? ["-lab-reduce-motion", "YES"] : []) + ["-lab-drawer-keyboard-trace", "-lab-drawer-controls-trace"]
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The composer takes the keyboard")
    try await Task.sleep(for: .seconds(1))
  }

  /// The card's left edge dragged across: the drawer opens under the finger.
  func dragDrawerOpen(holding: TimeInterval = 0.4) async throws {
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.86, 0.42), withVelocity: 300, thenHoldForDuration: holding)
    try await waitUntil(timeout: 5) { self.drawerRow("ses_lab_other_login").isHittable }
  }

  /// What the card shows at the keyboard's edge: the composer's top and the
  /// lowest transcript row's bottom. The open drawer hides the card from
  /// accessibility, so these read only while it's shut.
  private func cardEdges() -> (composer: CGFloat, lastRow: CGFloat) {
    let rows = transcriptList.cells.allElementsBoundByIndex.filter { $0.frame.height > 0 && $0.frame.minY < message.frame.minY }
    return (message.frame.minY, rows.map(\.frame.maxY).max() ?? 0)
  }

  /// `-lab-drawer-keyboard-trace`'s measurements, by name; `none` where a
  /// measurement could not be taken.
  private func trace() -> [String: String] {
    let element = app.descendants(matching: .any)["drawer-keyboard-trace"]
    guard element.waitForExistence(timeout: 2), let value = element.value as? String else { return [:] }
    return Dictionary(value.split(separator: " ").compactMap { pair in
      let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
      return parts.count == 2 ? (parts[0], parts[1]) : nil
    }, uniquingKeysWith: { $1 })
  }

  private func traced(_ name: String, in trace: [String: String]) throws -> CGFloat {
    CGFloat(try XCTUnwrap(trace[name].flatMap(Double.init), "\(name) in \(trace)"))
  }

  private var composerHasFocus: Bool {
    message.value(forKey: "hasKeyboardFocus") as? Bool == true
  }

  /// The composer's top each time the card shows it, until the keyboard has
  /// come back up and rested.
  private func composerTopsAsTheKeysReturn() async throws -> [CGFloat] {
    var tops: [CGFloat] = []
    let deadline = Date().addingTimeInterval(1.6)
    while Date() < deadline {
      if message.exists, message.isHittable { tops.append(message.frame.minY) }
      try await Task.sleep(for: .milliseconds(50))
    }
    return tops
  }

  private func assertStill(_ tops: [CGFloat], at top: CGFloat, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(tops.isEmpty, file: file, line: line)
    for sample in tops {
      XCTAssertEqual(sample, top, accuracy: 1, "\(what): the composer moved \(tops)", file: file, line: line)
    }
  }

  func testOpeningTheDrawerKeepsTheComposerFocusedAndStill() async throws {
    try await keepsTheComposerFocusedAndStill()
  }

  func testOpeningTheDrawerUnderReduceMotionKeepsTheComposerFocusedAndStill() async throws {
    reducesMotion = true
    try await keepsTheComposerFocusedAndStill()
  }

  private func keepsTheComposerFocusedAndStill() async throws {
    try await startWithTheKeyboardUp()
    let before = cardEdges()

    // Resting open, the keys sit beside the open drawer, still up.
    try await dragDrawerOpen()
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(keyboard.exists, "The keys stay up beside the open drawer")
    let bottomTrace = app.descendants(matching: .any)["drawer-bottom-edge-trace"]
    XCTAssertTrue(bottomTrace.waitForExistence(timeout: 2))
    let bottomTraceValue = try XCTUnwrap(bottomTrace.value as? String)
    XCTAssertTrue(bottomTraceValue.contains("kbOn=true"), "The drawer knows the keyboard is on screen: \(bottomTraceValue)")
    XCTAssertTrue(bottomTraceValue.contains("bHid=true"), "The displaced system pocket is hidden while the keyboard is up: \(bottomTraceValue)")
    capture("drawer-open-keys-beside\(reducesMotion ? "-reduced-motion" : "")")

    // Closing onto the same session slides the keys back with the card, and
    // the card is exactly where it was.
    app.buttons["Close session list"].tap()
    try await expectBackAsBefore(before, "Closing the drawer")

    // A drag released short of halfway never touches the keyboard.
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.3, 0.42), withVelocity: 200, thenHoldForDuration: 0.3)
    assertStill(try await composerTopsAsTheKeysReturn(), at: before.composer, "A drag that falls back")
    XCTAssertTrue(keyboard.exists)
    XCTAssertTrue(composerHasFocus)

    // The drawer button opens it the same way.
    // Not `tap(_:)`: with the keys up its reveal may scroll the transcript,
    // which takes the keyboard down.
    button("Open sessions").tap()
    try await waitUntil(timeout: 5) { self.drawerRow("ses_lab_other_login").isHittable }
    XCTAssertTrue(keyboard.exists)
    app.buttons["Close session list"].tap()
    try await expectBackAsBefore(before, "Closing after the button")

    // Every frame the keys followed it, their left edge was the card's.
    let trace = trace()
    XCTAssertLessThanOrEqual(try traced("gap", in: trace), 1, "The keys strayed from the card's edge: \(trace)")
  }

  /// The keys are back up, the composer focused, and the card at rest
  /// exactly as before the drawer opened.
  private func expectBackAsBefore(_ before: (composer: CGFloat, lastRow: CGFloat), _ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    XCTAssertTrue(keyboard.waitForExistence(timeout: 3), "\(what): the keys come back", file: file, line: line)
    try await waitUntil(timeout: 3) { self.message.isHittable && abs(self.message.frame.minY - before.composer) < 1 }
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(composerHasFocus, file: file, line: line)
    let after = cardEdges()
    XCTAssertEqual(after.composer, before.composer, accuracy: 1, "\(what): the composer", file: file, line: line)
    XCTAssertEqual(after.lastRow, before.lastRow, accuracy: 1, "\(what): the transcript", file: file, line: line)
  }

  func testSwitchingSessionsFromTheDrawerLandsWithTheKeyboardDown() async throws {
    try await startWithTheKeyboardUp()
    try await dragDrawerOpen()
    try await Task.sleep(for: .milliseconds(600))

    tap(drawerRow("ses_lab_other_login"))
    // As the card slides back in, its composer only moves sideways.
    var tops: [CGFloat] = []
    let deadline = Date().addingTimeInterval(1.2)
    try await Task.sleep(for: .milliseconds(150))
    while Date() < deadline {
      if message.exists { tops.append(message.frame.minY) }
      try await Task.sleep(for: .milliseconds(60))
    }
    try await waitUntil(timeout: 5) { self.title.label.contains("Fix login flow") }
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertFalse(keyboard.exists, "Another session opens with the keyboard down")
    XCTAssertFalse(composerHasFocus)
    let resting = message.frame.minY
    XCTAssertFalse(tops.isEmpty)
    for top in tops {
      XCTAssertEqual(top, resting, accuracy: 1, "The returning card's composer jumped: \(tops)")
    }
    capture("switch-keyboard-down")

    // Frame by frame, from the tap until the keyboard had gone: the keys
    // were never drawn over the incoming card (past the screen's edge), the card
    // never laid out around the keyboard, and its composer never moved.
    let trace = trace()
    XCTAssertGreaterThan(try traced("frames", in: trace), 0, "\(trace)")
    if trace["keys"] != "none" {
      XCTAssertGreaterThanOrEqual(try traced("keys", in: trace), app.frame.width - 1, "The keys came into the incoming card: \(trace)")
    }
    XCTAssertLessThanOrEqual(try traced("inset", in: trace), try traced("rest", in: trace) + 0.5, "The incoming card laid out around the keyboard: \(trace)")
    XCTAssertNotEqual(trace["composer"], "none", "The composer was measured as the card closed: \(trace)")
    XCTAssertLessThanOrEqual(try traced("composer", in: trace), 1, "The incoming card's composer moved: \(trace)")

    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "A tap on the composer brings the keyboard")
  }

  func testDrawerSearchKeepsTheSessionCardAndComposerStill() async throws {
    let arguments = interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-drawer-keyboard-trace"]
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    let before = cardEdges()

    button("Open sessions").tap()
    try await waitUntil(timeout: 5) { self.drawerRow("ses_lab_other_login").isHittable }
    try await Task.sleep(for: .milliseconds(400))

    let search = app.buttons["drawer-search"]
    XCTAssertTrue(search.waitForExistence(timeout: 3))
    tap(search)
    let field = app.textFields["Search sessions"]
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Drawer search opens the keyboard")

    let cancel = app.buttons["drawer-search-cancel"]
    XCTAssertTrue(cancel.waitForExistence(timeout: 3))
    XCTAssertEqual(cancel.label, "Cancel Search")
    XCTAssertEqual(cancel.frame.width, 44, accuracy: 1.5, "The cancel button matches the 44 pt search circle")
    XCTAssertEqual(cancel.frame.height, 44, accuracy: 1.5, "The cancel button matches the 44 pt search circle")

    field.typeText("Fix")
    try await Task.sleep(for: .milliseconds(400))

    tap(cancel)
    try await waitUntil(timeout: 5) { !self.keyboard.exists && self.app.buttons["drawer-search"].exists }
    try await Task.sleep(for: .milliseconds(400))

    let trace = trace()
    XCTAssertLessThanOrEqual(try traced("searchCard", in: trace), 0.5, "The peeking session card's frame moved: \(trace)")
    XCTAssertLessThanOrEqual(try traced("searchInset", in: trace), try traced("searchRest", in: trace) + 0.5, "The peeking session card laid out for the drawer search keyboard: \(trace)")
    XCTAssertNotEqual(trace["searchComposer"], "none", "The peeking composer was sampled while resting open: \(trace)")
    XCTAssertLessThanOrEqual(try traced("searchComposer", in: trace), 0.5, "The peeking session card's composer moved during drawer search: \(trace)")
    XCTAssertNotEqual(trace["searchTranscript"], "none", "The peeking transcript was sampled while resting open: \(trace)")
    XCTAssertLessThanOrEqual(try traced("searchTranscript", in: trace), 0.5, "The peeking session card's transcript moved during drawer search: \(trace)")

    app.buttons["Close session list"].tap()
    try await waitUntil(timeout: 3) { self.message.isHittable }
    try await Task.sleep(for: .milliseconds(300))
    let after = cardEdges()
    XCTAssertEqual(after.composer, before.composer, accuracy: 1, "Closing the drawer leaves the composer where it was")
    XCTAssertEqual(after.lastRow, before.lastRow, accuracy: 1, "Closing the drawer leaves the transcript where it was")

    tap(message)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The session composer still opens its keyboard normally")
  }
}

/// The same flows for `scripts/lab-compare.sh`, unchanged on both builds.
@MainActor
final class DrawerKeyboardCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private func point(_ x: CGFloat, _ y: CGFloat = 0.4) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
  }

  func testDrawerWithTheKeyboardUp() async throws {
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))

    // A slow drag open, held mid-way, then back onto the same session.
    try await markSyncPoint()
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.5, 0.41), withVelocity: 160, thenHoldForDuration: 0.8)
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint()
    app.buttons["Close session list"].tap()
    try await Task.sleep(for: .seconds(1.5))

    // Released short of halfway: it falls back.
    try await markSyncPoint()
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.3, 0.41), withVelocity: 160, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(1.5))

    // Open, then another session.
    try await markSyncPoint()
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.86, 0.41), withVelocity: 300, thenHoldForDuration: 0.2)
    XCTAssertTrue(drawerRow("ses_lab_other_login").waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint()
    tap(drawerRow("ses_lab_other_login"))
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
  }

  /// Opens the drawer with a full list of sessions while the session's keyboard
  /// is up: mid-pan, resting open, closed back onto the session, reopened by
  /// button, and switching sessions.
  func testDrawerBottomEdgeWithTheKeyboardUp() async throws {
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    let titles = [
      "Review push notification plan",
      "Add cursor-paged history",
      "Profile transcript rendering",
      "Tidy attachment picker",
      "Design the new session card",
      "Audit SSE reconnect timing",
      "Polish the native feature tour",
      "Earlier session 1",
      "Earlier session 2",
      "Earlier session 3",
      "Earlier session 4",
      "Earlier session 5",
      "Earlier session 6",
      "Earlier session 7",
      "Earlier session 8",
      "Earlier session 9",
      "Earlier session 10",
      "Earlier session 11",
    ]
    for title in titles {
      let createdData = try await fixture(path: "/api/session", body: ["location": ["directory": "/fixture/opencode"]])
      if let created = try JSONSerialization.jsonObject(with: createdData) as? [String: Any],
         let data = created["data"] as? [String: Any],
         let id = data["id"] as? String {
        var req = URLRequest(url: try XCTUnwrap(URL(string: "\(serverURL)/api/session/\(id)")))
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["title": title])
        _ = try await URLSession.shared.data(for: req)
      }
    }
    try await Task.sleep(for: .seconds(1))

    // Scroll the drawer slightly so rows sit behind and below New Session and Settings.
    button("Open sessions").tap()
    XCTAssertTrue(app.buttons["New Session"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    let scrollStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
    scrollStart.press(forDuration: 0.05, thenDragTo: scrollStart.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .milliseconds(800))
    app.buttons["Close session list"].tap()

    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await Task.sleep(for: .milliseconds(800))
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))

    // Open by button with the session keyboard up.
    try await markSyncPoint()
    button("Open sessions").tapDrawn()
    XCTAssertTrue(app.buttons["New Session"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.4))

    // Close back onto the same session.
    try await markSyncPoint()
    app.buttons["Close session list"].tap()
    try await Task.sleep(for: .seconds(1.2))

    // Drag open and hold mid-pan, then open all the way.
    try await markSyncPoint()
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.52, 0.41), withVelocity: 160, thenHoldForDuration: 0.9)
    try await Task.sleep(for: .seconds(1.0))
    try await markSyncPoint()
    point(0.06).press(forDuration: 0.05, thenDragTo: point(0.86, 0.41), withVelocity: 300, thenHoldForDuration: 0.2)
    XCTAssertTrue(app.buttons["New Session"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.4))
    try await markSyncEnd()
  }

  /// Opens the drawer, taps search, types a query, and taps the cancel button.
  func testDrawerSearchGlassAndStationarySessionCard() async throws {
    var env = launchEnvironment
    env["OPENCODE_LAB_SERVER_NAME"] = "Kit’s MacBook Pro"
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab", environment: env)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 12])
    try await Task.sleep(for: .seconds(1))

    // Open the drawer.
    try await markSyncPoint()
    button("Open sessions").tapDrawn()
    let search = app.buttons["drawer-search"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))

    // Tap search: the pill stretches and the × droplet buds off while the session card stays still.
    try await markSyncPoint()
    search.tapDrawn()
    let field = app.textFields["Search sessions"]
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    field.typeText("check")
    try await Task.sleep(for: .seconds(1.0))

    // Tap Cancel (circular × button on after, blue Cancel text on before).
    let cancel = LabCompare.side == "before"
      ? app.buttons["Cancel"]
      : (app.buttons["drawer-search-cancel"].exists ? app.buttons["drawer-search-cancel"] : app.buttons["Cancel"])
    try await markSyncPoint()
    cancel.tapDrawn()
    try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists }
    try await Task.sleep(for: .seconds(1.4))
    try await markSyncEnd()
  }
}
