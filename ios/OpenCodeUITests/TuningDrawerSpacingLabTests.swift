import XCTest

/// The drawer's spacing dialled in from the tuning panel on the phone: the
/// numbered Spacing presets reshape the whole drawer at once, a slider moves
/// one knob live, and a drag still uncovers the times. Needs only the
/// gauntlet fixture:
///
///     python3 scripts/gauntlet-fixture.py --port 4120 serve
@MainActor
final class TuningDrawerSpacingLabTests: GauntletUITestCase {
  private var environment: [String: String] { ProcessInfo.processInfo.environment }
  /// Xcode exposes `TEST_RUNNER_GAUNTLET_PORT` here as `GAUNTLET_PORT`.
  override var serverURL: String {
    "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments("dark") }

  private func preset(_ number: Int) -> XCUIElement { app.buttons["tuning-preset-drawer.spacing-\(number)"] }

  /// Where the drawer's title starts: the one leading edge. Ink, not
  /// frames: rows and headers report their whole cell.
  private func titleEdge() throws -> CGFloat? {
    let title = app.descendants(matching: .any)["drawer-title"]
    let strip = CGRect(x: 0, y: title.frame.midY - 6, width: 80, height: 12)
    let pixels = try app.rgba(in: strip)
    let scale = CGFloat(XCUIScreen.main.screenshot().image.cgImage?.width ?? 1) / app.frame.width
    let width = Int((strip.maxX * scale).rounded(.up)), height = pixels.count / 4 / max(width, 1)
    let background = pixels[0..<3].map(Int.init)
    let column = (0..<width).first { x in
      (0..<height).contains { y in
        let offset = (y * width + x) * 4
        return zip(background, pixels[offset..<offset + 3]).contains { abs($0 - Int($1)) > 48 }
      }
    }
    return column.map { CGFloat($0) / scale }
  }

  /// Picks a preset and waits for the rows to take its height (a row's
  /// button is the row alone; its gap sits outside it) and the title its edge.
  /// Scrolls the panel back to a preset card (after the slider it's scrolled
  /// past them) with short drags inside the panel, never across the drawer
  /// behind it.
  private func showPreset(_ number: Int) async throws {
    let panel = app.descendants(matching: .any)["tuning-panel"]
    for _ in 0..<12 where !preset(number).isHittable {
      panel.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).press(
        forDuration: 0.05,
        thenDragTo: panel.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.75)),
        withVelocity: .slow,
        thenHoldForDuration: 0.3
      )
      try await beat(0.3)
    }
  }

  private func choose(_ number: Int, height: CGFloat, edge: CGFloat) async throws {
    try await showPreset(number)
    tap(preset(number))
    if !preset(number).waitForSelection() { tap(preset(number)) }
    let row = drawerRow(id(8))
    try await waitUntil(timeout: 4) { abs(row.frame.height - height) < 1.5 && self.preset(number).isSelected }
    try await waitUntilStill([row, drawerRow(id(6))])
    XCTAssertEqual(try XCTUnwrap(try titleEdge()), edge, accuracy: 2.5, "Preset \(number): the one leading edge")
  }

  func testSpacingPresetsAndSlidersReshapeTheDrawerLive() async throws {
    var launch = launchEnvironment
    launch["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await connect(
      mode: "scenario", waitFor: "Investigate slow startup",
      // Whatever an earlier test left: the panel opens unfolded, with no tweaks.
      launchArguments: [
        "-tuning-enabled", "YES", "-tuning-panel-dock", "bottom", "-tuning-panel-collapsed", "NO",
        "-tuning-overrides", "<7b7d>", "-lab-reveal-trace",
      ],
      environment: launch
    )
    try await act("end", ["sessionID": id(4)])
    try await waitUntil(timeout: 5) { self.app.buttons["drawer-catch-up"].exists }

    // Three fingers double-tap the title: the panel opens on the drawer's knobs.
    summonTuning()
    XCTAssertTrue(app.descendants(matching: .any)["tuning-panel"].waitForExistence(timeout: 5))
    XCTAssertTrue(preset(1).waitForExistence(timeout: 5), "The drawer's Spacing presets are listed")
    try await showPreset(1)
    tap(preset(1))
    try await waitUntil(timeout: 4) { self.preset(1).isSelected }

    // 1 is what shipped. The first Recents rows stay clear of the panel.
    let row = drawerRow(id(8))
    try await waitUntilStill([row])
    XCTAssertEqual(row.frame.height, 44, accuracy: 1)
    let shippedEdge = try XCTUnwrap(try titleEdge())
    XCTAssertEqual(shippedEdge, 20, accuracy: 2.5)
    try await beat(1.5)
    capture("spacing-1-today")
    let todayRecents = app.staticTexts["Recents"].frame.minY

    try await choose(2, height: 38, edge: shippedEdge - 4)
    try await beat(1.5)
    capture("spacing-2-compact")
    XCTAssertLessThan(app.staticTexts["Recents"].frame.minY, todayRecents, "Compact pulls Recents up")

    // Comfortable: 48 pt rows 2 pt apart.
    try await choose(3, height: 48, edge: shippedEdge + 2)
    try await beat(1.5)
    capture("spacing-3-comfortable")

    try await choose(4, height: 52, edge: shippedEdge + 8)
    try await beat(1.5)
    capture("spacing-4-airy")
    XCTAssertGreaterThan(app.staticTexts["Recents"].frame.minY, todayRecents, "Airy pushes Recents down")

    // A drag toward the card still uncovers the times and springs back.
    let resting = row.frame
    let trace = app.descendants(matching: .any)["drawer-time-reveal"]
    row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(
      forDuration: 0.05,
      thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)),
      withVelocity: .slow,
      thenHoldForDuration: 0.8
    )
    try await waitUntil(timeout: 3) { (trace.value as? String)?.hasSuffix("offset=0") == true }
    XCTAssertTrue((trace.value as? String)?.contains("progress=1.00") == true, "The times showed: \(trace.value ?? "")")
    try await beat(0.6)
    XCTAssertEqual(row.frame, resting, "The rows spring back")

    // One knob on its own: row height by its slider, live.
    let slider = app.sliders["tuning-slider-drawer.row.height"]
    XCTAssertTrue(slider.waitForExistence(timeout: 3))
    // The drawer's preset cards come first; scroll the panel to the slider so
    // the drag lands on it, not on the session behind the drawer.
    let panel = app.descendants(matching: .any)["tuning-panel"]
    for _ in 0..<12 where !slider.isHittable {
      // Short drags: a swipe flings past the slider.
      panel.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.75)).press(
        forDuration: 0.05,
        thenDragTo: panel.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)),
        withVelocity: .slow,
        thenHoldForDuration: 0.3
      )
      try await beat(0.3)
    }
    XCTAssertTrue(slider.isHittable)
    slider.adjust(toNormalizedSliderPosition: 0.1)
    try await waitUntil(timeout: 3) { row.frame.height < 40 }
    XCTAssertFalse(preset(4).isSelected, "A tweak matches no preset")
    try await beat(1.2)
    capture("spacing-slider-short")
    slider.adjust(toNormalizedSliderPosition: 0.7)
    try await waitUntil(timeout: 3) { row.frame.height > 55 }
    try await beat(1.2)
    capture("spacing-slider-tall")

    // And back to what shipped.
    try await choose(1, height: 44, edge: shippedEdge)
    try await beat(1.5)
    capture("spacing-1-today-again")
    XCTAssertEqual(app.staticTexts["Recents"].frame.minY, todayRecents, accuracy: 1)
  }
}

private extension XCUIElement {
  /// Whether it shows as selected within a second.
  func waitForSelection() -> Bool {
    let deadline = Date().addingTimeInterval(1)
    while Date() < deadline {
      if isSelected { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return isSelected
  }
}
