import XCTest

/// The drawer's edges dialled in from the Mac while the drawer is open: rows
/// scrolled beneath the title, the tuning panel docked below, and the edge's
/// fade, blur and wash set through the tune server as `bun scripts/tune.ts set`
/// does, each landing on screen at once. Start the gauntlet fixture and a tune
/// server as `TuningPanelLabTests` says.
@MainActor
final class TuningDrawerEdgesLabTests: GauntletUITestCase {
  private var environment: [String: String] { ProcessInfo.processInfo.environment }
  override var serverURL: String { "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? "4187") }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments("dark") }

  private func set(_ values: [String: Any]) async throws {
    try await tune("/api/set", ["values": values])
  }

  private func value(_ key: String) -> String { tuningValue(key) }

  /// The title band, where rows pass beneath the edge.
  private func headerShot() -> UIImage {
    let image = app.screenshot().image
    let scale = image.scale
    let band = CGRect(x: 0, y: 100 * scale, width: 300 * scale, height: 90 * scale)
    return UIImage(cgImage: image.cgImage!.cropping(to: band)!)
  }

  /// The share of pixels that visibly changed.
  private func difference(_ a: UIImage, _ b: UIImage) -> Double {
    guard let da = a.cgImage?.dataProvider?.data as Data?, let db = b.cgImage?.dataProvider?.data as Data?, da.count == db.count else { return 1 }
    var changed = 0
    da.withUnsafeBytes { pa in
      db.withUnsafeBytes { pb in
        for i in stride(from: 0, to: da.count, by: 4) where abs(Int(pa[i]) - Int(pb[i])) > 24 { changed += 1 }
      }
    }
    return Double(changed) / Double(da.count / 4)
  }

  func testDrawerEdgeChangesFromTheMacLandLive() async throws {
    let state = try await tune("/api/state")
    let links = try XCTUnwrap(state["links"] as? [String: Any])
    let link = try XCTUnwrap(links["simulator"] as? String)
    var launch = launchEnvironment
    launch["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await connect(
      mode: "scenario", waitFor: "Investigate slow startup",
      launchArguments: ["-tuning-enabled", "NO", "-tuning-link", link, "-tuning-panel-dock", "bottom"], environment: launch
    )
    for index in 1...10 { _ = try await act("create", ["title": "Earlier session \(index)"]) }
    try await beat(1.5)

    // Three fingers double-tap the title (four held anywhere would do too;
    // XCUITest can only tap with several).
    summonTuning()
    // Paired with a Mac, it starts folded into its pill: unfold it here.
    let pill = app.descendants(matching: .any)["tuning-pill"]
    if pill.waitForExistence(timeout: 3) { tap(pill) }
    XCTAssertTrue(app.descendants(matching: .any)["tuning-panel"].waitForExistence(timeout: 5))

    // Rows scrolled up beneath the title.
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await beat(1)
    let status = app.descendants(matching: .any)["tuning-remote-status"]
    try await waitUntil(timeout: 10) { !status.label.contains("Connecting") && !status.label.contains("On this iPhone") }
    try await tune("/api/reset", [:])
    try await waitUntil(timeout: 5) { self.app.staticTexts["tuning-value-drawer.edge.blurRadius"].exists && self.value("drawer.edge.blurRadius") == "2.5" }
    try await beat(1.5)
    let shipped = headerShot()

    // No blur and no fade: a hard line under the title.
    try await set(["drawer.edge.blurRadius": 0, "drawer.edge.fade": 0, "drawer.edge.washOpacity": 1])
    try await waitUntil(timeout: 3) { self.value("drawer.edge.blurRadius") == "0.0" && self.value("drawer.edge.fade") == "0" }
    try await beat(2)
    let hard = headerShot()
    let firstChange = difference(shipped, hard)
    XCTAssertGreaterThan(firstChange, 0.005, "The edge changed on screen")
    print("tuning-edge-change", firstChange)

    // A deep, heavy blur that runs far below the title.
    try await set(["drawer.edge.blurRadius": 30, "drawer.edge.fade": 90, "drawer.edge.washOpacity": 0.3])
    try await waitUntil(timeout: 3) { self.value("drawer.edge.blurRadius") == "30.0" && self.value("drawer.edge.fade") == "90" }
    try await beat(2)
    let deep = headerShot()
    let secondChange = difference(hard, deep)
    XCTAssertGreaterThan(secondChange, 0.005, "The edge changed on screen again")
    print("tuning-edge-change", secondChange)

    // Stepped through the fade, as `tune.ts sweep` does.
    for fade in [60, 40, 20] {
      try await set(["drawer.edge.fade": fade])
      try await waitUntil(timeout: 3) { self.value("drawer.edge.fade") == "\(fade)" }
      try await beat(1.2)
    }

    // And back to what shipped.
    try await tune("/api/reset", [:])
    try await waitUntil(timeout: 3) { self.value("drawer.edge.blurRadius") == "2.5" && self.value("drawer.edge.fade") == "19" }
    try await beat(1.5)
  }
}
