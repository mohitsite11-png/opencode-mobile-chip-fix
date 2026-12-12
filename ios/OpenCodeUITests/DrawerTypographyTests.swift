import XCTest

/// The session list's type (D-51's Quiet Hierarchy, in D-66's Sidebar Grey):
/// Pinned and Recents are secondary headers, unread and waiting rows medium weight in full
/// primary, read rows dimmed to 86%, and Catch Up's count at 15 pt. Measured
/// in pixels: the brightest ink in each title's strip (past the project
/// tile), against the drawer's background.
@MainActor
final class DrawerTypographyTests: SessionLabUITestCase {
  func testHeadersAndReadRowsStepBackFromUnreadRows() async throws {
    for appearance in ["dark", "light"] {
      try await openDrawerWithMixedRows(arguments: interfaceStyleArguments(appearance))
      let unread = row(titled: "Fix login flow")
      let read = row(titled: "Background check 4")
      let header = app.staticTexts["Recents"]
      XCTAssertTrue(header.exists)
      XCTAssertEqual(unread.frame.height, 44, accuracy: 1, "Rows keep their height")
      let headerInk = try peakInk(in: header.frame)
      let unreadInk = try peakInk(in: titleStrip(unread))
      let readInk = try peakInk(in: titleStrip(read))
      XCTAssertLessThan(headerInk, unreadInk - 40, "\(appearance): the header is secondary (\(headerInk) vs \(unreadInk))")
      XCTAssertLessThan(readInk, unreadInk - 8, "\(appearance): a read row dims (\(readInk) vs \(unreadInk))")
      XCTAssertGreaterThan(readInk, headerInk, "\(appearance): a read row still reads above the header")
      capture("drawer-quiet-hierarchy-\(appearance)")
    }
  }

  func testQuietHierarchyAtAccessibilitySizes() async throws {
    try await openDrawerWithMixedRows(arguments: interfaceStyleArguments("dark") + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
    let unread = row(titled: "Fix login flow")
    XCTAssertTrue(unread.isHittable)
    XCTAssertGreaterThan(try peakInk(in: titleStrip(unread)), try peakInk(in: titleStrip(row(titled: "Background check 4"))), "A read row still dims")
    XCTAssertTrue(app.staticTexts["Recents"].exists)
    capture("drawer-quiet-hierarchy-large-dark")
  }

  // MARK: Fixture

  /// Three unread sessions and four read ones above the lab's own session,
  /// with Catch Up counting the unread.
  private func openDrawerWithMixedRows(arguments: [String]) async throws {
    try await connect(mode: "intro", waitFor: "Session rendering lab", launchArguments: arguments)
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 7])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 3])
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 8))
    // Three of them, and the lab's own session unless an earlier test on
    // this simulator opened it.
    try await waitUntil(timeout: 8) { ["3 sessions", "4 sessions"].contains(catchUp.value as? String) }
    try await waitUntil(timeout: 8) { self.row(titled: "Background check 4").exists }
    try await waitUntilStill([catchUp, row(titled: "Background check 4")])
    try await Task.sleep(for: .milliseconds(400))
  }

  private func row(titled title: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", title)).firstMatch
  }

  /// The title's part of a row: clear of the project tile at its leading end
  /// (10 pt in, 20–24 pt wide, its white letter and lit edge as bright as an
  /// unread title; the title starts 9 pt after it) and of the status dot at
  /// its trailing end.
  private func titleStrip(_ row: XCUIElement) -> CGRect {
    let leading: CGFloat = 36
    return CGRect(x: row.frame.minX + leading, y: row.frame.minY + 8, width: row.frame.width * 0.55 - leading, height: row.frame.height - 16)
  }

  /// The largest per-channel difference from the strip's first pixel.
  private func peakInk(in frame: CGRect) throws -> Int {
    let pixels = try app.rgba(in: frame)
    guard pixels.count >= 4 else { return 0 }
    let background = pixels[0..<3].map(Int.init)
    var peak = 0
    for offset in stride(from: 0, to: pixels.count - 3, by: 4) {
      let difference = zip(background, pixels[offset..<offset + 3]).map { abs($0 - Int($1)) }.max() ?? 0
      peak = max(peak, difference)
    }
    return peak
  }
}

/// The session list's typography for `scripts/lab-compare.sh`, unchanged on
/// both builds.
@MainActor
final class DrawerTypographyCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  /// OC-578: the drawer at rest with project icons, letter
  /// tiles and image icons together, to compare the tiles' lighting.
  func testProjectIconsAtRest() async throws {
    let environment = launchEnvironment
    try await start(
      mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"), environment: environment
    )
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 7])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 3])
    try await openDrawer()
    let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-'")).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    try await waitUntilStill([row])
    try await beat(1.5)
    try await markSyncPoint(.now)
    try await beat(2.0)
    try await markSyncEnd()
  }

  /// The drawer with unread, read and pinned rows: headers, row weights and
  /// tones, and Catch Up's count, at rest and after a pin.
  func testSessionListTypography() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 7])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 3])
    try await beat(1.0)
    try await markSyncPoint()
    tap(button("Open sessions"))
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 8))
    try await beat(2.5)

    let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", "Background check 5")).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await markSyncPoint()
    row.press(forDuration: 1.0)
    let pin = app.buttons["Pin"]
    XCTAssertTrue(pin.waitForExistence(timeout: 4))
    try await beat(0.6)
    tap(pin)
    XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: 4))
    try await beat(3.0)
    try await markSyncEnd()
  }

  /// Long titles beside running, unread and idle statuses (the title fade),
  /// with project icons, at rest, then in a slow time
  /// reveal and a fast flick (the card-edge fade).
  func testLongTitleFade() async throws {
    let environment = launchEnvironment
    try await start(
      mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"), environment: environment
    )
    _ = try await fixture(path: "/lab/other-session", body: ["action": "long-titles"])
    try await openDrawer()
    let row = drawerRow("ses_lab_long_1")
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    try await waitUntilStill([row])
    try await beat(0.6)
    try await markSyncPoint(.now)
    try await beat(3.0)
    let (from, to): (CGFloat, CGFloat) = (0.3, 0.7)
    row.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5)).press(
      forDuration: 0.05,
      thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5)),
      withVelocity: .slow,
      thenHoldForDuration: 1.5
    )
    try await beat(2.0)
    row.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5)).press(
      forDuration: 0.01,
      thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    try await beat(2.0)
    try await markSyncEnd()
  }

  /// The time reveal with project icons: a slow drag held
  /// mid-way, then further, so the times stand in the gutter left of the
  /// rows, clear of the icons and titles.
  func testTimeRevealWithProjectIcons() async throws {
    let environment = launchEnvironment
    try await start(
      mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"), environment: environment
    )
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 3])
    try await openDrawer()
    let row = firstDrawerRow
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await waitUntilStill([row])
    try await beat(1.0)
    for reach in [0.5, 0.85] {
      try await markSyncPoint()
      row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(
        forDuration: 0.05,
        thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: reach, dy: 0.5)),
        withVelocity: .slow,
        thenHoldForDuration: 2.0
      )
      try await beat(1.0)
    }
    try await markSyncEnd()
  }
}
