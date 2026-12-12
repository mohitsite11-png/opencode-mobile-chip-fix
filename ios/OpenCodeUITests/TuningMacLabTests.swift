import XCTest

/// The Mac's tune page drives the phone: once paired, the panel disappears
/// and the page does the tuning (presets, a slider, settling a
/// group), following what's on the phone's screen as it moves between the
/// drawer and a session. The page is clicked by a browser on the Mac (see
/// `docs/tuning.md`, In the lab); this side checks the phone takes each
/// change. Start the gauntlet fixture and a tune server first:
///
///     python3 scripts/gauntlet-fixture.py --port 4120 serve
///     bun scripts/tune-server.ts --port 4792 --no-tailnet
@MainActor
final class TuningMacLabTests: GauntletUITestCase {
  private var environment: [String: String] { ProcessInfo.processInfo.environment }
  override var serverURL: String {
    "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }
  override var tuneURL: String { environment["TUNE_URL"] ?? environment["TEST_RUNNER_TUNE_URL"] ?? "http://127.0.0.1:4792" }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments("dark") }

  private func tuneState() async throws -> [String: Any] {
    var request = URLRequest(url: try XCTUnwrap(URL(string: tuneURL + "/api/state")))
    request.timeoutInterval = 5
    let (data, _) = try await URLSession.shared.data(for: request)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func post(_ path: String, _ body: [String: Any]) async throws {
    var request = URLRequest(url: try XCTUnwrap(URL(string: tuneURL + path)))
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    _ = try await URLSession.shared.data(for: request)
  }

  /// The phone's context as the Mac last heard it.
  private func macContext() async throws -> String? {
    let phones = try await tuneState()["phones"] as? [[String: Any]]
    return (phones?.first?["context"] as? [String: Any])?["id"] as? String
  }

  /// Waits for the Mac to hear the phone is on `id`.
  private func waitForMac(_ id: String, timeout: TimeInterval = 8) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if try await macContext() == id { return }
      try await Task.sleep(for: .milliseconds(200))
    }
    XCTFail("The Mac never heard the phone was on \(id)")
  }

  func testTheMacPageDrivesThePhone() async throws {
    let state = try await tuneState()
    let links = try XCTUnwrap(state["links"] as? [String: Any])
    let link = try XCTUnwrap(links["simulator"] as? String)
    var launch = launchEnvironment
    launch["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await connect(
      mode: "scenario", waitFor: "Investigate slow startup",
      launchArguments: ["-tuning-enabled", "NO", "-tuning-link", link], environment: launch
    )
    try await beat(1.5)

    // Summoned, it pairs with the Mac and leaves the phone clear.
    summonTuning()
    let pill = app.descendants(matching: .any)["tuning-pill"]
    try await waitForMac("drawer")
    try await waitUntil(timeout: 5) {
      !pill.exists && !self.app.descendants(matching: .any)["tuning-panel"].exists
    }
    // From a clean start: the drawer's group listed, its spacing as shipped.
    try await post("/api/hide", ["group": "drawer", "hidden": false])
    try await post("/api/preset", ["key": "drawer.spacing", "index": 0])

    // The page applies Compact, then Airy, then drags the row height.
    let row = drawerRow(gauntletSessionID(8))
    try await waitUntil(timeout: 90) { abs(row.frame.height - 38) < 1.5 }
    try await waitUntil(timeout: 20) { abs(row.frame.height - 56) < 1.5 }
    try await waitUntil(timeout: 20) { abs(row.frame.height - 56) > 3 }
    try await beat(2)

    // Into the session: the page follows, then back to the drawer.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.25)).tap()
    try await waitForMac("session")
    try await beat(4)
    tap(button("Open sessions"))
    try await waitForMac("drawer")

    // The page settles the drawer's group, brings it back, and returns to Today.
    try await waitUntil(timeout: 40) { abs(row.frame.height - 44) < 1.5 }
    try await beat(2)
    XCTAssertFalse(pill.exists, "The phone kept its screen clean throughout")
  }
}
