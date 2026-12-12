import XCTest

/// The drawer's list scrolls on beneath its title and its New Session and
/// Settings controls, against `scripts/gauntlet-fixture.py`: Pinned and
/// Recents scroll away with their rows rather than sticking, rows are laid
/// out under the title (no hard edge where the list used to stop), the last
/// row scrolls clear of the controls, and search still opens with its
/// keyboard. `TEST_RUNNER_DRAWER_EDGES_APPEARANCE` picks dark (default) or
/// light. Simulators under-render the system's scroll edge effect, so judge
/// the blur and fade themselves on a phone.
@MainActor
final class DrawerEdgesTests: GauntletUITestCase {
  override var serverURL: String {
    "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["GAUNTLET_PORT"] ?? "4120")
  }
  private var appearance: String { ProcessInfo.processInfo.environment["DRAWER_EDGES_APPEARANCE"] ?? "dark" }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments(appearance) }

  private var rows: [XCUIElement] {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "drawer-session-row-")).allElementsBoundByIndex
  }

  /// Pins live in the app's documents and outlive the test, which pushed
  /// later suites' rows (DrawerKeyboardTests' id(2)) under the keyboard.
  /// Each pin this test makes is put back by a teardown registered first.
  private func pinForThisTest(_ sessions: [String]) async throws {
    let unpinned = sessions.filter { !status($0).contains("Pinned") }
    guard !unpinned.isEmpty else { return }
    addTeardownBlock { @MainActor in try await self.unpinAfterTest(unpinned) }
    for session in unpinned {
      holdForMenu(drawerRow(session), duration: 0.8)
      try withoutSettling { tap(app.buttons["Pin"]) }
      try await waitUntil(timeout: 2) { self.status(session).contains("Pinned") }
    }
  }

  /// From a fresh launch, whatever state the test left the drawer in, and
  /// through the Session sheet's Pin tile: a pinned row's hold menu keeps
  /// XCTest waiting a minute for the app to idle.
  private func unpinAfterTest(_ sessions: [String]) async throws {
    for session in sessions {
      try await connect(mode: "scenario", waitFor: "Investigate slow startup")
      guard status(session).contains("Pinned") else { continue }
      tap(drawerRow(session))
      tap(app.buttons["session-title"])
      let pin = app.buttons["session-sheet-pin"]
      tap(pin)
      try await waitUntil(timeout: 3) { pin.value as? String == "Off" }
    }
  }

  /// A slow drag up the list's middle, so it scrolls without flicking far.
  private func scrollUp(_ distance: CGFloat) async throws {
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .milliseconds(900))
  }

  func testRowsScrollBeneathTheHeaderAndFooter() async throws {
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
    // Recorded against the old drawer too, whose edges fail these checks:
    // every step still runs, so both recordings mark the same sync points.
    continueAfterFailure = LabCompare.isRecording
    try await pinForThisTest([id(1), id(6)])
    // Enough sessions that the list scrolls well past a screen.
    for index in 1...14 {
      _ = try await act("create", ["title": "Earlier session \(index)"])
    }
    let newest = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Earlier session 14")).firstMatch
    try await waitUntil(timeout: 10) { newest.exists }
    try await Task.sleep(for: .seconds(1.5))
    let search = app.buttons["drawer-search"]
    let newSession = app.buttons["New Session"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    XCTAssertTrue(newSession.exists)
    let headerBottom = search.frame.maxY
    XCTAssertTrue(
      rows.contains { $0.frame.maxY > newSession.frame.minY + 8 },
      "Rows are laid out beneath New Session and Settings, not stopped above them"
    )
    capture("drawer-edges-top-\(appearance)")

    // Scrolled a little: Pinned goes on up beneath the title with its rows.
    try await markSyncPoint()
    try await scrollUp(220)
    capture("drawer-edges-pinned-under-title-\(appearance)")
    let beneath = rows.contains { $0.frame.minY < headerBottom - 8 && $0.frame.maxY > search.frame.minY }
    XCTAssertTrue(beneath, "Rows are laid out beneath the title, not stopped at a hard edge under it")

    // Scrolled past Recents: it isn't held at the top of the list.
    try await markSyncPoint()
    try await scrollUp(520)
    let recents = app.staticTexts["Recents"]
    XCTAssertFalse(recents.exists && recents.isHittable, "Recents scrolls away with its rows; it never sticks")
    capture("drawer-edges-mid-\(appearance)")

    // At the end: the last row scrolls clear of New Session and Settings.
    try await markSyncPoint()
    for _ in 0..<3 { try await scrollUp(700) }
    // The oldest session ends Recents.
    let last = drawerRow("ses_gauntlet_heavy")
    XCTAssertTrue(last.isHittable, "The last row can be reached")
    XCTAssertLessThanOrEqual(last.frame.maxY, newSession.frame.minY + 1, "and sits above the controls")
    capture("drawer-edges-end-\(appearance)")

    // Search still opens with its keyboard over the list.
    try await markSyncPoint()
    tap(search)
    let field = app.textFields["Search sessions"]
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "Search opens focused")
    field.typeText("Earlier")
    try await waitUntil(timeout: 5) { !self.drawerRow(self.id(2)).exists }
    try await Task.sleep(for: .milliseconds(800))
    capture("drawer-edges-search-\(appearance)")
    try await markSyncPoint()
    let cancel = app.buttons["drawer-search-cancel"].exists ? app.buttons["drawer-search-cancel"] : app.buttons["Cancel"]
    tap(cancel)
    try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists }
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }

  /// Pinned is a heading row, not a section header: scrolled a little, while
  /// its pinned rows still show, it has gone on up beneath the title instead
  /// of holding at the top of the list.
  func testPinnedHeadingScrollsAway() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    try await pinForThisTest([id(1), id(6)])
    // Enough sessions that the list scrolls.
    for index in 1...14 {
      _ = try await act("create", ["title": "Earlier session \(index)"])
    }
    let newest = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Earlier session 14")).firstMatch
    try await waitUntil(timeout: 10) { newest.exists }
    try await Task.sleep(for: .seconds(1))
    let pinned = app.staticTexts["Pinned"]
    let search = app.buttons["drawer-search"]
    XCTAssertTrue(pinned.waitForExistence(timeout: 5))
    XCTAssertTrue(search.exists)
    let headerBottom = search.frame.maxY
    let restingTop = pinned.frame.minY
    XCTAssertGreaterThanOrEqual(restingTop, headerBottom - 1, "At rest Pinned starts below the title")
    // Far enough that a sticky header would be holding under the title, and
    // not so far that the pinned rows have gone.
    try await scrollUp(restingTop - headerBottom + 60)
    XCTAssertTrue(drawerRow(id(6)).isHittable, "A pinned row still shows")
    let pinnedTop = pinned.exists ? pinned.frame.minY : -.infinity
    XCTAssertLessThan(pinnedTop, headerBottom - 20, "Pinned went on up beneath the title (rested at \(restingTop), title ends at \(headerBottom))")
    // A row beneath the title is never tapped through it.
    try await scrollUp(40)
    let beneath = drawerRow(id(1)).frame
    let point = CGPoint(x: beneath.midX, y: beneath.minY + 3)
    XCTAssertLessThan(point.y, headerBottom, "The pinned row has gone up under the title band (\(beneath), band ends at \(headerBottom))")
    let underTitle = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
    underTitle.tap()
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(drawerRow(id(6)).isHittable, "The drawer stays open: the title band kept the tap")

    // Rows lie beneath New Session: a tap in the leading margin beside it is
    // swallowed (never opens the row beneath it), and a tap on New Session's
    // upper edge opens a new session draft rather than the row beneath it.
    let newSession = app.buttons["New Session"]
    XCTAssertTrue(
      rows.contains { $0.frame.minY < newSession.frame.minY + 4 && $0.frame.maxY > newSession.frame.minY + 4 },
      "A row lies beneath New Session's top edge"
    )
    let marginPoint = CGPoint(x: max(newSession.frame.minX / 2, 4), y: newSession.frame.midY)
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marginPoint.x, dy: marginPoint.y)).tap()
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(newSession.isHittable, "The drawer stays open: a tap beside New Session never opens the row beneath it")

    newSession.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    try await waitUntil(timeout: 5) { self.button("Open sessions").isHittable }
    XCTAssertTrue(
      app.buttons["All Projects"].waitForExistence(timeout: 5),
      "New Session's upper half opened a new session, not the row beneath it"
    )
  }

  /// Settings rises above its bar too, over the rows: a tap on its upper
  /// half opens Settings, never the row beneath it. (A drawer that closes
  /// proves nothing here: opening that row closes it as well.)
  func testSettingsUpperHalfOpensSettings() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    // Enough sessions that rows lie beneath the buttons.
    for index in 1...14 {
      _ = try await act("create", ["title": "Earlier session \(index)"])
    }
    let newest = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Earlier session 14")).firstMatch
    try await waitUntil(timeout: 10) { newest.exists }
    try await Task.sleep(for: .seconds(1))
    let settings = app.buttons["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    XCTAssertTrue(
      rows.contains { $0.frame.minY < settings.frame.minY + 4 && $0.frame.maxY > settings.frame.minY + 4 },
      "A row lies beneath Settings' top edge"
    )
    settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "Settings opened, not the row beneath it")

    // Also verify light appearance (default system bottom) and the opt-in
    // custom bottom mode (drawer.edge.bottom.mode = custom, plus .hard edge).
    let customBottomHex = Data(#"{"drawer.edge.bottom.mode":"custom"}"#.utf8)
      .map { String(format: "%02x", $0) }.joined()
    let customTunedHex = Data(#"{"drawer.edge.bottom.mode":"custom","drawer.edge.controlsReach":0.35,"drawer.edge.bottomGap":25}"#.utf8)
      .map { String(format: "%02x", $0) }.joined()
    let hardValuesHex = Data(#"{"drawer.edge.bottom.mode":"custom","drawer.edge.bottomEdge":"hard"}"#.utf8)
      .map { String(format: "%02x", $0) }.joined()
    let newSession = app.buttons["New Session"]
    for (style, hex, checkCustomBottom, checkSteps, tag) in [
      ("light", "", false, false, "light-system-default"),
      ("dark", customBottomHex, true, true, "dark-custom-bottom"),
      ("light", customBottomHex, true, true, "light-custom-bottom"),
      ("dark", customTunedHex, true, true, "dark-custom-tuned"),
      ("dark", hardValuesHex, true, false, "dark-custom-hard"),
    ] {
      app.terminate()
      var args = interfaceStyleArguments(style)
      if !hex.isEmpty {
        args += ["-tuning-enabled", "YES", "-tuning-overrides", "<\(hex)>"]
      }
      launch(arguments: args, environment: launchEnvironment)
      let openSessions = button("Open sessions")
      XCTAssertTrue(openSessions.waitForExistence(timeout: 20))
      tap(openSessions)
      XCTAssertTrue(newSession.waitForExistence(timeout: 10))
      try await Task.sleep(for: .milliseconds(800))
      try await scrollUp(200)
      capture("drawer-edges-\(tag)")
      if checkCustomBottom {
        try assertBottomEdgeCoversToScreenBottom(
          newSession: newSession, settings: settings,
          isLight: style == "light", checksSmoothStep: checkSteps, label: tag
        )
      }
    }
  }

  /// Checks that the bottom edge treatment covers all the way through the
  /// home-indicator safe area to the screen's bottom edge, with no hard
  /// horizontal luminance step below the controls and no sharp row or status
  /// dot left visible at the bottom of the screen.
  private func assertBottomEdgeCoversToScreenBottom(
    newSession: XCUIElement,
    settings: XCUIElement,
    isLight: Bool? = nil,
    checksSmoothStep: Bool = true,
    label: String
  ) throws {
    let light = isLight ?? (appearance == "light")
    let screen = try app.screenPixels()
    let screenHeight = app.frame.height
    let minX = max(Int(newSession.frame.minX.rounded(.up)) + 4, 16)
    let maxX = max(Int(settings.frame.maxX.rounded(.down)) - 4, minX + 20)
    let belowControlsStart = Int(newSession.frame.maxY.rounded(.up)) + 2
    // Stop above the system home-indicator bar at the screen's centre, and also
    // sample the left/right drawer columns outside the home-indicator bar all
    // the way to 2 pt from the bottom edge.
    let aboveHomeIndicatorEnd = Int(screenHeight.rounded(.down)) - 14
    let screenEdgeEnd = Int(screenHeight.rounded(.down)) - 2
    guard aboveHomeIndicatorEnd > belowControlsStart + 4 else { return }

    if checksSmoothStep {
      var rowMeans: [Double] = []
      for y in belowControlsStart...aboveHomeIndicatorEnd {
        var sum = 0.0
        var count = 0
        for x in stride(from: minX, through: maxX, by: 2) {
          if let rgb = screen.rgb(at: CGPoint(x: CGFloat(x), y: CGFloat(y))) {
            sum += Double(rgb.r + rgb.g + rgb.b) / 3.0
            count += 1
          }
        }
        if count > 0 { rowMeans.append(sum / Double(count)) }
      }
      var worstStep = 0.0
      for index in 1..<rowMeans.count {
        worstStep = max(worstStep, abs(rowMeans[index] - rowMeans[index - 1]))
      }
      XCTAssertLessThanOrEqual(
        worstStep, 10.0,
        "\(label): no hard horizontal luminance step below the controls (worstStep=\(worstStep))"
      )
    }

    let expectedBg = light ? 255 : 0
    let bottomStart = max(screenEdgeEnd - 18, belowControlsStart)
    let homeIndicatorHalfWidth: CGFloat = 85
    let screenMidX = app.frame.midX
    var maxDeviation = 0
    for y in bottomStart...screenEdgeEnd {
      for x in stride(from: minX, through: maxX, by: 2) {
        if y > aboveHomeIndicatorEnd, abs(CGFloat(x) - screenMidX) <= homeIndicatorHalfWidth {
          continue
        }
        if let rgb = screen.rgb(at: CGPoint(x: CGFloat(x), y: CGFloat(y))) {
          let dev = max(abs(rgb.r - expectedBg), abs(rgb.g - expectedBg), abs(rgb.b - expectedBg))
          maxDeviation = max(maxDeviation, dev)
        }
      }
    }
    XCTAssertLessThanOrEqual(
      maxDeviation, 6,
      "\(label): rows below the controls fade completely to the screen's bottom edge (maxDeviation=\(maxDeviation))"
    )
  }

  /// Checks that session rows in the keyboard-top band (`y ≈ 640..<controlsTop`)
  /// stay crisp rather than being blurred or faded out by a displaced pocket.
  private func assertMidListRowsStaySharpAboveControls(
    newSession: XCUIElement,
    isLight: Bool? = nil,
    label: String
  ) throws {
    let light = isLight ?? (appearance == "light")
    let expectedBg = light ? 255 : 0
    let screen = try app.screenPixels()
    let bandTop: CGFloat = 640
    let bandBottom = newSession.frame.minY - 6
    let bandRows = rows.filter { $0.exists && $0.frame.minY >= bandTop && $0.frame.maxY <= bandBottom }
    XCTAssertGreaterThanOrEqual(bandRows.count, 2, "\(label): at least two rows lie in the mid-list band above the controls")
    for row in bandRows {
      let minY = max(Int(row.frame.minY.rounded(.up)) + 4, 0)
      let maxY = Int(row.frame.maxY.rounded(.down)) - 4
      guard maxY > minY else { continue }
      var peakContrast = 0
      for y in minY...maxY {
        for x in stride(from: 20, through: 250, by: 2) {
          if let rgb = screen.rgb(at: CGPoint(x: CGFloat(x), y: CGFloat(y))) {
            let dev = max(abs(rgb.r - expectedBg), abs(rgb.g - expectedBg), abs(rgb.b - expectedBg))
            peakContrast = max(peakContrast, dev)
          }
        }
      }
      XCTAssertGreaterThanOrEqual(
        peakContrast, 180,
        "\(label): row '\(row.label)' at y=\(Int(row.frame.minY))...\(Int(row.frame.maxY)) stays sharp mid-list (peakContrast=\(peakContrast))"
      )
    }
  }

  /// With the session's keyboard up, opening the drawer keeps the bottom edge
  /// anchored at the drawer's bottom (covering rows below New Session and
  /// Settings) while rows mid-list at the keyboard's top edge stay sharp, in
  /// both dark and light appearances and both system and custom bottom modes.
  func testBottomEdgeStaysAtTheDrawerBottomWithTheSessionKeyboardUp() async throws {
    let customBottomHex = Data(#"{"drawer.edge.bottom.mode":"custom"}"#.utf8)
      .map { String(format: "%02x", $0) }.joined()
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"

    try await connect(
      mode: "scenario",
      waitFor: "Investigate slow startup",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-controls-trace"],
      environment: environment
    )
    for index in 1...14 {
      _ = try await act("create", ["title": "Earlier session \(index)"])
    }
    let newest = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Earlier session 14")).firstMatch
    try await waitUntil(timeout: 10) { newest.exists }
    try await Task.sleep(for: .seconds(1))

    let newSession = app.buttons["New Session"]
    let settings = app.buttons["Settings"]
    let bottomTrace = app.descendants(matching: .any)["drawer-bottom-edge-trace"]

    for (index, config) in [
      (style: "dark", hex: "", tag: "dark-system-kb"),
      (style: "light", hex: "", tag: "light-system-kb"),
      (style: "dark", hex: customBottomHex, tag: "dark-custom-kb"),
    ].enumerated() {
      if index > 0 {
        app.terminate()
        var args = interfaceStyleArguments(config.style) + ["-lab-drawer-controls-trace"]
        if !config.hex.isEmpty {
          args += ["-tuning-enabled", "YES", "-tuning-overrides", "<\(config.hex)>"]
        }
        launch(arguments: args, environment: environment)
        let openSessions = button("Open sessions")
        XCTAssertTrue(openSessions.waitForExistence(timeout: 20))
        tap(openSessions)
      }
      XCTAssertTrue(newSession.waitForExistence(timeout: 10))
      XCTAssertTrue(bottomTrace.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(800))
      try await scrollUp(200)

      let isLight = config.style == "light"
      let noKbTrace = (bottomTrace.value as? String) ?? ""
      XCTAssertTrue(noKbTrace.contains("kbOn=false"), "\(config.tag) before keyboard: \(noKbTrace)")
      if config.hex.isEmpty {
        XCTAssertTrue(noKbTrace.contains("bHid=false"), "\(config.tag) uses system bottom edge when no keyboard is up: \(noKbTrace)")
      }
      try assertMidListRowsStaySharpAboveControls(newSession: newSession, isLight: isLight, label: "\(config.tag)-no-kb")

      // Close the drawer onto the session and bring up the composer's keyboard.
      app.buttons["Close session list"].tap()
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      try await Task.sleep(for: .milliseconds(600))
      tap(message)
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(700))

      // Open the drawer by button with the session's keyboard up.
      button("Open sessions").tapDrawn()
      XCTAssertTrue(newSession.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(700))
      capture("drawer-edges-\(config.tag)-button")

      let kbTrace = (bottomTrace.value as? String) ?? ""
      XCTAssertTrue(kbTrace.contains("kbOn=true"), "\(config.tag) with keyboard up: \(kbTrace)")
      XCTAssertTrue(kbTrace.contains("bHid=true"), "\(config.tag) hides the displaced system pocket when keyboard is up: \(kbTrace)")
      try assertBottomEdgeCoversToScreenBottom(
        newSession: newSession, settings: settings,
        isLight: isLight, checksSmoothStep: true, label: "\(config.tag)-button"
      )
      try assertMidListRowsStaySharpAboveControls(newSession: newSession, isLight: isLight, label: "\(config.tag)-button")

      if index == 0 {
        // Also verify dragging the drawer open with the session's keyboard up.
        app.buttons["Close session list"].tap()
        try await waitUntil(timeout: 3) { message.isHittable }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.4))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.42))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 300, thenHoldForDuration: 0.3)
        XCTAssertTrue(newSession.waitForExistence(timeout: 5))
        try await Task.sleep(for: .milliseconds(600))
        capture("drawer-edges-\(config.tag)-drag")
        try assertBottomEdgeCoversToScreenBottom(
          newSession: newSession, settings: settings,
          isLight: isLight, checksSmoothStep: true, label: "\(config.tag)-drag"
        )
        try assertMidListRowsStaySharpAboveControls(newSession: newSession, isLight: isLight, label: "\(config.tag)-drag")

        // Switching sessions dismisses the keyboard in the same process; reopening
        // the drawer restores the default system bottom pocket (`kbOn=false`, `bHid=false`).
        drawerRow(id(6)).tap()
        try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists }
        try await Task.sleep(for: .milliseconds(500))
        button("Open sessions").tap()
        XCTAssertTrue(newSession.waitForExistence(timeout: 5))
        try await Task.sleep(for: .milliseconds(500))
        let restoredTrace = try XCTUnwrap(bottomTrace.value as? String)
        XCTAssertTrue(restoredTrace.contains("kbOn=false"), "\(config.tag) after keyboard dismisses: \(restoredTrace)")
        XCTAssertTrue(restoredTrace.contains("bHid=false"), "\(config.tag) restores system bottom pocket after keyboard dismisses: \(restoredTrace)")
      }
    }
  }
}
