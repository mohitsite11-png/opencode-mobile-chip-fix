import Foundation
import XCTest

/// The drawer’s What’s New row, the page it pushes, a feature’s page and Try
/// It, and the Settings rows, against `scripts/session-lab.py`. Launches start
/// with every entry unseen.
@MainActor
final class WhatsNewTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_WHATS_NEW"] = "unseen"
    return environment
  }

  private var whatsNewButton: XCUIElement { app.buttons["drawer-whats-new"] }
  private var list: XCUIElement { app.descendants(matching: .any)["whats-new-list"] }
  private var showInDrawer: XCUIElement { app.buttons["Show in Drawer"] }
  private var settingsRow: XCUIElement { app.buttons["settings-whats-new"] }

  private func startLab(appearance: String) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "complete")
    launch(arguments: interfaceStyleArguments(appearance))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    try await openDrawer()
  }

  /// Settings pushes full screen over the drawer.
  private func openSettings(captureMedium name: String? = nil) async throws {
    tap(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    if let name {
      try await Task.sleep(for: .milliseconds(600))
      capture(name)
    }
    XCTAssertTrue(settingsRow.waitForExistence(timeout: 5))
  }

  /// Shortcut rows stack as 44 pt rows whose symbols start on the drawer's
  /// one leading edge (where its title starts), with nothing before them and
  /// their accessories inside the row's trailing inset, like the session
  /// rows' status below them. A row can report its whole
  /// list cell as its frame, so edges are read from ink.
  private func assertShortcutRows(_ rows: [XCUIElement], file: StaticString = #filePath, line: UInt = #line) throws {
    // The drawer's title sets the edge.
    let title = app.descendants(matching: .any)["drawer-title"].frame
    let edge = try XCTUnwrap(app.inkColumns(in: CGRect(x: 0, y: title.midY - 8, width: title.maxX, height: 16)), "The title paints", file: file, line: line).lowerBound
    // The drawer is 75% of the screen; rows stand 12 pt in from its side
    // (`DrawerMetrics.rowEdge`) and pad their content 12 pt inside that.
    let contentMaxX = app.frame.width * 0.75 - 24
    var top = title.maxY
    for row in rows + [drawerRow("ses_approval_root")] {
      let frame = row.frame
      let isSession = row.identifier.hasPrefix("drawer-session-row-")
      let text = { (minX: CGFloat, maxX: CGFloat) in CGRect(x: minX, y: frame.maxY - 30, width: maxX - minX, height: 16) }
      let titleInk = try XCTUnwrap(app.inkColumns(in: text(edge - 2, edge + 12)), "\(row.identifier) has text by the edge", file: file, line: line)
      XCTAssertEqual(titleInk.lowerBound, edge, accuracy: 2, "\(row.identifier) text starts on the edge", file: file, line: line)
      if !isSession {
        XCTAssertEqual(frame.height, 44, accuracy: 4, "\(row.identifier) is one row tall", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.minY, top - 1, "\(row.identifier) sits below the row above it", file: file, line: line)
        top = frame.maxY
        XCTAssertNil(try app.inkColumns(in: text(2, edge - 2)), "\(row.identifier) has nothing before its symbol", file: file, line: line)
        let accessory = try XCTUnwrap(app.inkColumns(in: text(contentMaxX - 40, contentMaxX + 20)), "\(row.identifier) has an accessory", file: file, line: line)
        XCTAssertLessThanOrEqual(accessory.upperBound, contentMaxX + 1, "\(row.identifier) accessory stays inside the row's trailing inset", file: file, line: line)
        XCTAssertGreaterThan(accessory.upperBound, contentMaxX - 30, "\(row.identifier) accessory sits at the row's trailing edge", file: file, line: line)
      }
    }
  }

  private var whatsNewBar: XCUIElement { app.navigationBars["What’s New"] }
  private func entry(_ id: String) -> XCUIElement { app.buttons["whats-new-entry-\(id)"] }
  private func detail(_ id: String) -> XCUIElement { app.descendants(matching: .any)["whats-new-detail-\(id)"] }
  private var tryIt: XCUIElement { app.buttons["whats-new-try"] }

  /// The list is lazy: an entry below the fold isn't there until it scrolls
  /// in. Scrolls down to it, or back up if it's above.
  private func scrollTo(_ element: XCUIElement, in scroller: XCUIElement? = nil, maxSwipes: Int = 12, file: StaticString = #filePath, line: UInt = #line) async throws {
    let scroller = scroller ?? list
    XCTAssertTrue(scroller.waitForExistence(timeout: 5), file: file, line: line)
    let visible = { element.exists && element.isHittable && scroller.frame.contains(element.frame) }
    for _ in 0..<maxSwipes where !visible() { scroller.swipeUp(velocity: .slow) }
    for _ in 0..<maxSwipes where !visible() { scroller.swipeDown(velocity: .slow) }
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(visible(), "\(element.description) scrolls into view", file: file, line: line)
  }

  private func edgeSwipeBack() {
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.55))
      .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.55)))
  }

  /// VoiceOver's escape, which XCTest can't perform (`SettingsLabTrigger`).
  private func postEscape() {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName("ai.opencode.lab.settings-escape" as CFString), nil, nil, true
    )
  }

  private func promptPosts() async throws -> Int {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any] ?? [:]
    return (state["promptPosts"] as? [Any])?.count ?? 0
  }

  /// The drawer’s row pushes the page over the drawer like Settings; a
  /// feature opens its page, Smaller Changes its list, and back on the
  /// drawer the row has gone.
  func testTheDrawerRowPushesThePageAndLeavesOnTheWayBack() async throws {
    for appearance in ["dark", "light"] {
      try await startLab(appearance: appearance)
      XCTAssertTrue(whatsNewButton.waitForExistence(timeout: 5))
      let row = drawerRow("ses_approval_root")
      let catchUp = app.buttons["drawer-catch-up"]
      try await waitUntilStill([whatsNewButton, row])
      capture("drawer-row-\(appearance)")
      try assertShortcutRows(catchUp.exists ? [catchUp, whatsNewButton] : [whatsNewButton])

      tap(whatsNewButton)
      XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5), "What’s New pushes a page")
      try await scrollTo(entry("share-sheet-sends"))
      XCTAssertEqual(entry("share-sheet-sends").value as? String, "New", "Unseen features carry the dot")
      XCTAssertFalse(app.buttons["Done"].exists, "No sheet")
      try await Task.sleep(for: .milliseconds(700))
      capture("list-\(appearance)")
      XCTAssertTrue(row.exists, "The drawer waits beneath the page")

      try await scrollTo(entry("model-list-and-level-meter"))
      tap(entry("model-list-and-level-meter"))
      XCTAssertTrue(detail("model-list-and-level-meter").waitForExistence(timeout: 5))
      XCTAssertTrue(app.staticTexts["New Model Picker"].exists)
      XCTAssertTrue(tryIt.waitForExistence(timeout: 3))
      try await Task.sleep(for: .milliseconds(700))
      capture("detail-\(appearance)")
      tap(app.navigationBars.buttons.firstMatch)
      XCTAssertTrue(entry("model-list-and-level-meter").waitForExistence(timeout: 5))
      try await scrollTo(entry("share-sheet-sends"))
      XCTAssertEqual(entry("share-sheet-sends").value as? String, "New", "Dots stay while reading")

      let smaller = app.buttons["whats-new-smaller-changes"]
      for _ in 0..<12 where !(smaller.exists && smaller.isHittable) { list.swipeUp() }
      tap(smaller)
      XCTAssertTrue(app.navigationBars["Smaller Changes"].waitForExistence(timeout: 5))
      // This older entry moves farther down whenever we ship another fix.
      // Allow one swipe per entry rather than assuming twelve screens of notes.
      try await scrollTo(app.descendants(matching: .any)["whats-new-smaller-transcript-keyboard-space"], in: app, maxSwipes: WhatsNewEntry.smallerChanges.count)
      try await Task.sleep(for: .milliseconds(600))
      capture("smaller-\(appearance)")
      tap(app.navigationBars["Smaller Changes"].buttons.firstMatch)
      XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))

      tap(app.navigationBars["What’s New"].buttons["BackButton"])
      try await waitUntil { !self.whatsNewBar.exists }
      XCTAssertTrue(row.isHittable, "Back returns to the open drawer")
      try await waitUntil(timeout: 5) { !self.whatsNewButton.exists }
      capture("drawer-after-\(appearance)")
      app.terminate()
    }
  }

  /// The back swipe and VoiceOver's escape go back one level at a time, as
  /// in Settings.
  func testBackSwipeAndEscapeGoBackOneLevel() async throws {
    try await startLab(appearance: "dark")
    tap(whatsNewButton)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))
    tap(entry("share-sheet-sends"))
    XCTAssertTrue(detail("share-sheet-sends").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))

    postEscape()
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5), "Escape pops the feature's page")
    try await waitUntil { !self.detail("share-sheet-sends").exists }
    try await Task.sleep(for: .milliseconds(600))
    postEscape()
    try await waitUntil { !self.whatsNewBar.exists }
    XCTAssertTrue(drawerRow("ses_approval_root").isHittable, "Escape at the root returns to the drawer")

    // Hidden for this launch now it's been read: Settings opens the page instead.
    tap(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    tap(settingsRow)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5), "Settings pushes the same page")
    tap(entry("call-voice"))
    XCTAssertTrue(detail("call-voice").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    edgeSwipeBack()
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5), "The swipe pops the feature's page")
    try await waitUntil { !self.detail("call-voice").exists }
    try await Task.sleep(for: .milliseconds(700))
    edgeSwipeBack()
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "Then back to Settings")
  }

  /// Try It leaves What’s New and the drawer for a new session with the
  /// prompt typed in, and sends nothing.
  func testTryItNavigatesWithoutSending() async throws {
    try await startLab(appearance: "dark")
    let posts = try await promptPosts()
    tap(whatsNewButton)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))
    let math = entry("math-and-diagrams")
    for _ in 0..<6 where !(math.exists && math.isHittable) { list.swipeUp() }
    tap(math)
    XCTAssertTrue(detail("math-and-diagrams").waitForExistence(timeout: 5))
    for _ in 0..<3 where !tryIt.isHittable { detail("math-and-diagrams").swipeUp() }
    XCTAssertEqual(tryIt.label, "Try It")
    tap(tryIt)
    try await waitUntil { !self.whatsNewBar.exists }
    let composer = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Draw a flowchart")).firstMatch
    XCTAssertTrue(composer.waitForExistence(timeout: 5), "The prompt waits in the new session's composer")
    try await waitUntil(timeout: 5) { composer.isHittable }
    XCTAssertTrue(app.buttons["draft-title"].label.hasPrefix("New Session"), "A new session")
    try await Task.sleep(for: .seconds(1.5))
    capture("try-it-prompt")
    let after = try await promptPosts()
    XCTAssertEqual(after, posts, "Try It sends nothing")
  }

  /// The button sits in the page's foot, in reach without scrolling.
  private func assertInFoot(_ button: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(button.waitForExistence(timeout: 3), file: file, line: line)
    XCTAssertTrue(button.isHittable, "The action is in reach without scrolling", file: file, line: line)
    XCTAssertGreaterThan(button.frame.minY, app.frame.height * 0.75, "The action sits in the page's foot", file: file, line: line)
  }

  /// Rows carry no action. An entry’s action is one button in its page’s
  /// foot: Open pushes its Settings page over the page; an entry without one
  /// has no button; a smaller change with one gets a page for it.
  func testActionsLiveOnTheEntrysPage() async throws {
    try await startLab(appearance: "dark")
    tap(whatsNewButton)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))
    // New features push historical entries below the lazy list's first screen.
    try await scrollTo(entry("session-id-links"))
    let rowActions = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "whats-new-action-"))
    XCTAssertEqual(rowActions.count, 0, "No row carries an action")
    try await Task.sleep(for: .milliseconds(700))
    capture("list-no-actions-dark")

    try await scrollTo(entry("themes"))
    XCTAssertEqual(rowActions.count, 0, "No row carries an action")
    tap(entry("themes"))
    XCTAssertTrue(detail("themes").waitForExistence(timeout: 5), "The row opens the entry’s page")
    assertInFoot(tryIt)
    XCTAssertEqual(tryIt.label, "Open Themes")
    try await Task.sleep(for: .milliseconds(700))
    capture("detail-action-themes-dark")
    tap(tryIt)
    XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5), "Open pushes Themes over the page")
    tap(app.navigationBars["Themes"].buttons.firstMatch)
    XCTAssertTrue(detail("themes").waitForExistence(timeout: 5), "Back returns to the entry’s page")
    tap(app.navigationBars.buttons.firstMatch)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))

    try await scrollTo(entry("session-id-links"))
    tap(entry("session-id-links"))
    XCTAssertTrue(detail("session-id-links").waitForExistence(timeout: 5))
    assertInFoot(tryIt)
    XCTAssertEqual(tryIt.label, "Try It")
    try await Task.sleep(for: .milliseconds(700))
    capture("detail-action-try-it-dark")
    tap(app.navigationBars.buttons.firstMatch)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))

    try await scrollTo(entry("ipad-multiple-windows"))
    tap(entry("ipad-multiple-windows"))
    XCTAssertTrue(detail("ipad-multiple-windows").waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertFalse(tryIt.exists, "An entry without an action has no button")
    tap(app.navigationBars.buttons.firstMatch)
    XCTAssertTrue(whatsNewBar.waitForExistence(timeout: 5))

    let smaller = app.buttons["whats-new-smaller-changes"]
    for _ in 0..<12 where !(smaller.exists && smaller.isHittable) { list.swipeUp() }
    tap(smaller)
    XCTAssertTrue(app.navigationBars["Smaller Changes"].waitForExistence(timeout: 5))
    XCTAssertEqual(rowActions.count, 0, "No smaller change carries an action")
    let experiments = app.buttons["whats-new-smaller-experimental-groups"]
    try await scrollTo(experiments, in: app, maxSwipes: WhatsNewEntry.smallerChanges.count)
    tap(experiments)
    XCTAssertTrue(detail("experimental-groups").waitForExistence(timeout: 5), "A smaller change with an action opens a page")
    assertInFoot(tryIt)
    XCTAssertEqual(tryIt.label, "Open Experimental")
    tap(tryIt)
    XCTAssertTrue(app.navigationBars["Experimental"].waitForExistence(timeout: 5), "Open pushes Experimental over the page")
  }

  func testHideFromTheDrawerAndBringBackInSettings() async throws {
    try await startLab(appearance: "light")
    XCTAssertTrue(whatsNewButton.waitForExistence(timeout: 5))

    whatsNewButton.press(forDuration: 1.0)
    let hide = app.buttons["Hide"]
    XCTAssertTrue(hide.waitForExistence(timeout: 5))
    capture("drawer-rows-menu-light")
    hide.tap()
    try await waitUntil { !self.whatsNewButton.exists }

    try await openSettings()
    tap(settingsRow)
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    for expected in [false, true, false] {
      tap(app.buttons["What’s New options"])
      XCTAssertTrue(showInDrawer.waitForExistence(timeout: 5))
      XCTAssertEqual(showInDrawer.isSelected, expected, expected ? "Show in Drawer turns it on" : "Hide turns the setting off")
      showInDrawer.tap()
      try await waitUntil { !self.showInDrawer.exists }
    }
  }
}

private extension XCUIApplication {
  /// The leftmost and rightmost columns (points) with ink inside `frame`.
  func inkColumns(in frame: CGRect) throws -> ClosedRange<CGFloat>? {
    let pixels = try rgba(in: frame)
    let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    let scale = CGFloat(image.width) / self.frame.width
    // `rgba(in:)` crops to the integral pixel rect.
    let width = Int((frame.maxX * scale).rounded(.up) - (frame.minX * scale).rounded(.down))
    let height = pixels.count / 4 / max(width, 1)
    let background = pixels[0..<3].map(Int.init)
    var columns: [Int] = []
    for x in 0..<width {
      for y in 0..<height {
        let offset = (y * width + x) * 4
        if zip(background, pixels[offset..<offset + 3]).contains(where: { abs($0 - Int($1)) > 48 }) {
          columns.append(x)
          break
        }
      }
    }
    guard let first = columns.first, let last = columns.last else { return nil }
    return (frame.minX + CGFloat(first) / scale)...(frame.minX + CGFloat(last + 1) / scale)
  }
}
