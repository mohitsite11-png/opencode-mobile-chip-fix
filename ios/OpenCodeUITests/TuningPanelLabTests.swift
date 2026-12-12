import XCTest

/// The tuning panel against a running tune server, driven as the Mac would
/// drive it: the panel opens over the drawer and connects through the
/// server's simulator link, a slider moved on the phone reaches the server,
/// and values the server sets (as `bun scripts/tune.ts set` does) reach the
/// phone at once and change the drawer's motion live.
///
/// Start both on the simulator's host first:
///
///     python3 scripts/gauntlet-fixture.py --port 4187 serve
///     bun scripts/tune-server.ts --port 4792 --no-tailnet
///
/// `GAUNTLET_PORT` and `TUNE_URL` override the ports.
@MainActor
final class TuningPanelLabTests: GauntletUITestCase {
  private var environment: [String: String] { ProcessInfo.processInfo.environment }
  override var serverURL: String { "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? "4187") }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments("dark") }

  /// The phone's values as the server last heard them.
  private func serverValues() async throws -> [String: Any] {
    let phones = try await tune("/api/state")["phones"] as? [[String: Any]]
    return phones?.first?["values"] as? [String: Any] ?? [:]
  }

  private func value(_ key: String) -> String { tuningValue(key) }

  func testRemoteChangesReachThePhoneLive() async throws {
    let state = try await tune("/api/state")
    let links = try XCTUnwrap(state["links"] as? [String: Any])
    let link = try XCTUnwrap(links["simulator"] as? String)
    var launch = launchEnvironment
    launch["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await connect(
      mode: "scenario", waitFor: "Investigate slow startup",
      launchArguments: ["-tuning-enabled", "NO", "-tuning-link", link, "-tuning-panel-dock", "bottom"], environment: launch
    )

    // Tuning is off and nothing shows, until three fingers double-tap
    // anywhere: that turns tuning on and opens the panel, connected.
    let pill = app.descendants(matching: .any)["tuning-pill"]
    let panel = app.descendants(matching: .any)["tuning-panel"]
    try await beat()
    XCTAssertFalse(pill.exists)
    XCTAssertFalse(panel.exists)
    summonTuning()
    // The Mac hides the phone controls on connection; explicitly ask for
    // the panel here because this test exercises tuning from both screens.
    for _ in 0..<50 {
      let phones = try await tune("/api/state")["phones"] as? [[String: Any]]
      let status = phones?.first?["playgroundStatus"] as? [String: Any]
      if status?["controlsOnMac"] as? Bool == true { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    try await tune("/api/panel", ["shown": true])
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    let status = app.descendants(matching: .any)["tuning-remote-status"]
    try await waitUntil(timeout: 10) { !status.label.contains("Connecting") && !status.label.contains("On this iPhone") }
    XCTAssertFalse(status.label.contains("Wrong"), status.label)
    // Values persist across launches: start from the defaults.
    try await tune("/api/reset", [:])
    // The search glass grows on the shared panel spring (`Motion.panelOpen`).
    let duration = "motion.springs.panelOpen.duration"
    let bounce = "motion.springs.panelOpen.bounce"
    try await waitUntil(timeout: 5) { self.app.staticTexts["tuning-value-\(duration)"].exists && self.value(duration) == "0.40" }
    // The drawer is open: only its knobs.
    let title = app.descendants(matching: .any)["tuning-title"]
    XCTAssertEqual(title.label, "Drawer")
    try await beat()

    // A slider moved on the phone: the server hears what was stored.
    let rowHeight = "drawer.row.height"
    let slider = app.sliders["tuning-slider-\(rowHeight)"]
    XCTAssertTrue(slider.waitForExistence(timeout: 3))
    slider.adjust(toNormalizedSliderPosition: 0.7)
    try await waitUntil(timeout: 5) { self.value(rowHeight) != "44" }
    let moved = value(rowHeight)
    var heard = 0.0
    for _ in 0..<30 {
      heard = try await serverValues()[rowHeight] as? Double ?? 0
      if String(Int(heard)) == moved { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(String(Int(heard)), moved, "The server has the phone's value")
    try await tune("/api/reset", ["key": rowHeight])
    try await beat()

    // The Mac sets a slow, bouncy search morph: the panel shows it, and the
    // search glass takes it on the next tap.
    let set = try await tune("/api/set", ["values": [duration: 1.4, bounce: 0.5]])
    let results = try XCTUnwrap(set["results"] as? [[String: Any]])
    let stored = results.first { $0["key"] as? String == duration }?["stored"] as? [Double]
    XCTAssertEqual(stored, [1.4], "The phone echoed what it stored")
    try await waitUntil(timeout: 3) { self.value(duration) == "1.40" && self.value(bounce) == "0.50" }
    try await beat(0.8)
    let search = app.buttons["drawer-search"]
    tap(search)
    try await beat(2.2)
    tap(app.buttons["drawer-search-cancel"])
    try await beat(2.2)

    // Out of range is clamped by the phone, and reported as clamped.
    let clamped = try await tune("/api/set", ["key": duration, "value": 9])
    XCTAssertEqual(((clamped["results"] as? [[String: Any]])?.first?["stored"] as? [Double])?.first, 2)
    try await waitUntil(timeout: 3) { self.value(duration) == "2.00" }

    // The release spring the drawer card settles on, softened from the Mac,
    // then the drawer shut on it.
    try await tune("/api/set", ["key": "motion.springs.releaseOmega", "value": 14])
    try await waitUntil(timeout: 3) { self.app.staticTexts["tuning-value-motion.springs.releaseOmega"].label == "14.0" }
    try await beat(0.8)
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.3)).tap()
    try await beat(1.6)
    // In the session, the panel shows the session's own groups.
    try await waitUntil(timeout: 3) { title.label == "Session" && !self.app.buttons["tuning-group-drawer"].exists }
    try await waitUntil(timeout: 3) { self.value("session.header.blurRadius") == "4.5" }
    tap(self.button("Open sessions"))
    try await beat(1.6)
    try await waitUntil(timeout: 3) { title.label == "Drawer" }

    // Reset from the Mac: everything is back to its default.
    try await tune("/api/reset", [:])
    try await waitUntil(timeout: 3) { self.value(duration) == "0.30" }
    let values = try await serverValues()
    XCTAssertTrue(values.isEmpty, "Nothing left changed: \(values)")

    // Randomize from the Mac, read Copy Values, then Undo the roll.
    try await tune("/api/randomize", ["group": "drawer"])
    try await waitUntil(timeout: 5) { self.app.buttons["tuning-group-undo-drawer"].exists }
    let (valuesData, _) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: tuneURL + "/api/values?group=drawer")))
    let valuesText = String(decoding: valuesData, as: UTF8.self)
    XCTAssertTrue(valuesText.hasPrefix("# Tuning · Drawer ("), valuesText)
    XCTAssertTrue(valuesText.contains("drawer."), valuesText)
    try await tune("/api/undo", ["group": "drawer"])
    try await waitUntil(timeout: 5) { !self.app.buttons["tuning-group-undo-drawer"].exists }
    let undoneValues = try await serverValues()
    XCTAssertTrue(undoneValues.isEmpty, "Undo restored pre-roll defaults: \(undoneValues)")

    // Folded into its pill, then the gesture leaves nothing on screen.
    tap(app.buttons["Collapse"])
    try await waitUntil(timeout: 3) { !panel.exists && pill.exists }
    tap(pill)
    try await waitUntil(timeout: 3) { panel.exists }
    try await beat()
    summonTuning()
    try await waitUntil(timeout: 3) { !panel.exists && !pill.exists }
    try await beat()
  }
}
