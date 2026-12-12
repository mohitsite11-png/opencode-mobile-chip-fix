import XCTest

/// The tuning panel as picture-in-picture: only for Debug builds or with
/// Developer Mode on; it lists only what's on screen (the drawer's groups
/// over the drawer, the session's in a session); it folds into a pill, is
/// thrown to either side, tucks into a tab past an edge and pulls back out;
/// a group settles out of it; and values and where it sits survive a
/// relaunch. Needs only the gauntlet fixture:
///
///     python3 scripts/gauntlet-fixture.py --port 4120 serve
@MainActor
final class TuningPanelPiPLabTests: GauntletUITestCase {
  private var environment: [String: String] { ProcessInfo.processInfo.environment }
  /// Xcode exposes `TEST_RUNNER_GAUNTLET_PORT` here as `GAUNTLET_PORT`.
  override var serverURL: String {
    "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments("dark") }

  private var panel: XCUIElement { app.descendants(matching: .any)["tuning-panel"] }
  private var pill: XCUIElement { app.descendants(matching: .any)["tuning-pill"] }
  private var tab: XCUIElement { app.descendants(matching: .any)["tuning-tab"] }
  private var title: XCUIElement { app.descendants(matching: .any)["tuning-title"] }
  private func group(_ name: String) -> XCUIElement { app.buttons["tuning-group-\(name)"] }
  private func preset(_ number: Int) -> XCUIElement { app.buttons["tuning-preset-drawer.spacing-\(number)"] }

  private func launchDrawer(_ arguments: [String]) async throws {
    var launch = launchEnvironment
    launch["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await connect(mode: "scenario", waitFor: "Investigate slow startup", launchArguments: arguments, environment: launch)
  }

  /// Opens the panel, unfolded and out from any edge.
  private func showPanel() async throws {
    summonTuning()
    try await waitUntil(timeout: 5) { self.panel.exists || self.pill.exists || self.tab.exists }
    if tab.exists { tap(tab) }
    try await waitUntil(timeout: 3) { self.panel.exists || self.pill.exists }
    if pill.exists { tap(pill) }
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    try await waitUntilStill([panel])
  }

  private func menu(_ element: XCUIElement, choose item: String) async throws {
    tap(element)
    let button = app.buttons[item]
    XCTAssertTrue(button.waitForExistence(timeout: 3), "\(item) is in the menu")
    tap(button)
    try await beat(0.6)
  }

  func testReleaseBuildsNeedDeveloperMode() async throws {
    // A release build without Developer Mode: the gesture does nothing,
    // and a saved switch doesn't turn tuning on.
    try await launchDrawer(["-tuning-as-release", "YES", "-voice-call-uploads", "<false/>", "-tuning-enabled", "YES"])
    summonTuning()
    try await beat(2)
    XCTAssertFalse(panel.exists || pill.exists || tab.exists, "No tuning in a release build without Developer Mode")
    // With Developer Mode on, the gesture opens it.
    try await launchDrawer(["-tuning-as-release", "YES", "-voice-call-uploads", "<true/>", "-tuning-enabled", "NO"])
    try await showPanel()
  }

  func testThePanelFloatsTucksAndKeepsItsValues() async throws {
    try await launchDrawer(["-tuning-enabled", "NO"])
    try await beat(1.5)
    try await markSyncPoint()
    try await showPanel()
    // Start clean: nothing changed, nothing settled.
    if !group("drawer").exists {
      try await menu(app.buttons["tuning-more"], choose: "Show Drawer")
    }
    XCTAssertTrue(group("drawer").waitForExistence(timeout: 3))
    tap(preset(1))
    try await beat(1)

    // Only the drawer's knobs over the drawer, in a small panel.
    XCTAssertEqual(title.label, "Drawer")
    XCTAssertFalse(group("session").exists)
    XCTAssertLessThanOrEqual(panel.frame.width, 302)
    XCTAssertLessThanOrEqual(panel.frame.height, app.frame.height * 0.42)
    capture("pip-1-drawer")

    // A preset, then one knob, live.
    tap(preset(2))
    try await waitUntil(timeout: 3) { self.preset(2).isSelected }
    try await beat(1.2)
    capture("pip-2-compact")

    // In the session: the session's groups, not the drawer's.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.25)).tap()
    try await waitUntil(timeout: 4) { self.title.label == "Session" }
    XCTAssertFalse(group("drawer").exists)
    try await beat(1.2)
    capture("pip-3-session")
    // All stacks every group.
    tap(app.buttons["tuning-all"])
    try await waitUntil(timeout: 3) { self.group("drawer").exists && self.title.label == "All" }
    try await beat(1)
    tap(app.buttons["tuning-all"])
    try await waitUntil(timeout: 3) { !self.group("drawer").exists }
    tap(button("Open sessions"))
    try await waitUntil(timeout: 4) { self.title.label == "Drawer" && self.group("drawer").exists }
    try await beat(1)

    // Folded into a pill, then thrown to the other side.
    tap(app.buttons["Collapse"])
    XCTAssertTrue(pill.waitForExistence(timeout: 3))
    XCTAssertFalse(panel.exists)
    try await waitUntilStill([pill])
    let resting = pill.frame
    capture("pip-4-pill")
    let side = resting.midX > app.frame.midX
    let from = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: side ? 0.42 : 0.58, dy: 0.35)), withVelocity: XCUIGestureVelocity(400), thenHoldForDuration: 0)
    try await beat(1)
    try await waitUntilStill([pill])
    XCTAssertNotEqual(pill.frame.midX > app.frame.midX, side, "Thrown to the other side")
    XCTAssertLessThan(min(pill.frame.minX, app.frame.width - pill.frame.maxX), 16, "against the edge")
    capture("pip-5-thrown")

    // Unfolded where it landed; then thrown past the right edge, it tucks.
    tap(pill)
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    try await waitUntilStill([panel])
    let handle = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    handle.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.45)), withVelocity: .fast, thenHoldForDuration: 0)
    XCTAssertTrue(tab.waitForExistence(timeout: 3), "Tucked into a tab")
    XCTAssertFalse(panel.exists)
    try await waitUntilStill([tab])
    XCTAssertGreaterThan(tab.frame.maxX, app.frame.width - 6)
    try await beat(1)
    capture("pip-6-tucked")
    // The page beneath works around it: the drawer still scrolls.
    let list = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
    list.press(forDuration: 0.05, thenDragTo: list.withOffset(CGVector(dx: 0, dy: -80)), withVelocity: .slow, thenHoldForDuration: 0.2)
    try await beat(0.6)
    // Pulled back out.
    tap(tab)
    XCTAssertTrue(panel.waitForExistence(timeout: 3))
    try await waitUntilStill([panel])
    XCTAssertGreaterThan(panel.frame.midX, app.frame.midX)
    capture("pip-7-pulled-out")

    // Settled: the drawer's group leaves the panel, its values stay.
    try await menu(app.buttons["tuning-group-menu-drawer"], choose: "Hide Group")
    try await waitUntil(timeout: 3) { !self.group("drawer").exists }
    XCTAssertTrue(app.staticTexts["Nothing to tune here"].exists)
    capture("pip-8-settled")
    try await beat(1)
    try await menu(app.buttons["tuning-more"], choose: "Show Drawer")
    XCTAssertTrue(group("drawer").waitForExistence(timeout: 3))
    let placed = panel.frame
    try await beat(1)

    // Relaunched: the preset and where it sits are kept.
    app.terminate()
    try await launchDrawer(["-tuning-enabled", "NO"])
    summonTuning()
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    try await waitUntilStill([panel])
    XCTAssertTrue(preset(2).isSelected, "The values survived the relaunch")
    XCTAssertEqual(panel.frame.midX, placed.midX, accuracy: 4, "and so did where it sits")
    try await beat(1.2)
    capture("pip-9-relaunched")
    tap(preset(1))
    try await waitUntil(timeout: 3) { self.preset(1).isSelected }
    try await beat(1)
  }

  func testDiceUndoHeaderPresetsAndCopyValues() async throws {
    try await launchDrawer(["-tuning-enabled", "NO"])
    try await beat(1.0)

    try await markSyncPoint()
    try await showPanel()
    if !group("drawer").exists {
      try await menu(app.buttons["tuning-more"], choose: "Show Drawer")
    }
    XCTAssertTrue(group("drawer").waitForExistence(timeout: 3))
    tap(preset(1))
    try await waitUntil(timeout: 3) { self.preset(1).isSelected }
    let drawerDice = app.buttons["tuning-group-dice-drawer"]
    if !LabCompare.isRecording {
      XCTAssertTrue(drawerDice.exists, "Every group has a dice button")
    }
    try await beat(0.8)
    capture("dice-1-drawer")

    // Roll the drawer's spacing, then undo the roll back to Today.
    try await markSyncPoint()
    if drawerDice.exists {
      tap(drawerDice)
      let drawerUndo = app.buttons["tuning-group-undo-drawer"]
      XCTAssertTrue(drawerUndo.waitForExistence(timeout: 3), "Rolling shows Undo")
      try await beat(1.0)
      capture("dice-2-drawer-rolled")
      tap(drawerUndo)
      try await waitUntil(timeout: 3) { !drawerUndo.exists && self.preset(1).isSelected }
    } else {
      tap(preset(2))
      try await beat(1.0)
      tap(preset(1))
    }
    try await beat(0.8)

    // In the session: pick a Header Style preset, then roll the session knobs.
    try await markSyncPoint()
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.25)).tap()
    try await waitUntil(timeout: 4) { self.title.label == "Session" }
    let headerPreset1 = app.buttons["tuning-preset-session.headerStyle-1"]
    let headerPreset4 = app.buttons["tuning-preset-session.headerStyle-4"]
    let sessionDice = app.buttons["tuning-group-dice-session"]
    if !LabCompare.isRecording {
      XCTAssertTrue(headerPreset1.waitForExistence(timeout: 3), "Header Style presets are listed")
      XCTAssertTrue(headerPreset4.exists)
      XCTAssertTrue(app.buttons["tuning-preset-session.headerStyle-5"].exists)
      XCTAssertTrue(sessionDice.exists)
    }
    if headerPreset4.exists {
      tap(headerPreset4)
      try await waitUntil(timeout: 3) { headerPreset4.isSelected }
      try await beat(0.8)
      capture("dice-3-header-preset-f")
      tap(sessionDice)
      let sessionUndo = app.buttons["tuning-group-undo-session"]
      XCTAssertTrue(sessionUndo.waitForExistence(timeout: 3))
      try await beat(1.0)
      capture("dice-4-session-rolled")
    } else {
      let slider = app.sliders["tuning-slider-session.header.blurRadius"]
      if slider.waitForExistence(timeout: 3) { slider.adjust(toNormalizedSliderPosition: 0.75) }
      try await beat(1.2)
    }

    // Copy the rolled values, then undo back to preset 4 (F · Recommended) and reset.
    try await markSyncPoint()
    tap(app.buttons["tuning-group-menu-session"])
    let copyValues = app.buttons["Copy Values"]
    if copyValues.waitForExistence(timeout: 2) {
      tap(copyValues)
      if !LabCompare.isRecording {
        try await waitUntil(timeout: 3) {
          let copied = self.title.value as? String ?? ""
          return copied.hasPrefix("# Tuning · Session (") && copied.contains("session.header.")
        }
      }
      try await beat(0.6)
      let sessionUndo = app.buttons["tuning-group-undo-session"]
      XCTAssertTrue(sessionUndo.exists)
      tap(sessionUndo)
      try await waitUntil(timeout: 3) { !sessionUndo.exists && headerPreset4.isSelected }
      tap(headerPreset1)
      try await waitUntil(timeout: 3) { headerPreset1.isSelected }
    } else {
      let copySwift = app.buttons["Copy as Swift"]
      if copySwift.waitForExistence(timeout: 2) { tap(copySwift) }
      try await beat(0.8)
    }
    try await beat(0.8)
    try await markSyncEnd()
  }
}
