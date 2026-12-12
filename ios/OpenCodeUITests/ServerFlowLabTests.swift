// test-tier: drawer
import XCTest

/// Server Flow (OC-582) against
/// `scripts/gauntlet-fixture.py`: the drawer swaps to the server picked at
/// once and goes back on its own from one that never answers; a session
/// whose server drops shows a pill above the composer.
///
/// The saved servers: My Mac (the fixture), Localhost (the fixture again, by
/// another address) and Studio (a tailnet name that never resolves).
@MainActor
class ServerFlowLabTests: GauntletUITestCase {
  override var serverURL: String {
    let environment = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }

  override var additionalLaunchArguments: [String] {
    interfaceStyleArguments(ProcessInfo.processInfo.environment["SERVER_FLOW_APPEARANCE"] ?? "dark")
  }

  var title: XCUIElement { app.descendants(matching: .any)["drawer-title"] }

  func connectWithServers() async throws {
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    environment["OPENCODE_LAB_EXTRA_SERVERS"] = [
      serverURL.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
      "http://studio.tail1234.ts.net:4096",
    ].joined(separator: ",")
    try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
  }

  /// Opens the title's menu and picks a server by name.
  func pick(_ server: String) {
    tap(title)
    let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", server)).firstMatch
    XCTAssertTrue(item.waitForExistence(timeout: 3), "\(server) in the server menu")
    tap(item)
  }

  func testSwapsAtOnceAndSwitchesBackFromAServerThatNeverAnswers() async throws {
    try await connectWithServers()
    XCTAssertEqual(title.label, "My Mac")

    // The title names the server picked at once, and its rows arrive.
    pick("Localhost")
    try await waitUntil(timeout: 1) { self.title.label == "Localhost" }
    XCTAssertTrue(drawerRow(id(1)).waitForExistence(timeout: 10))
    try await waitUntil(timeout: 10) { (self.title.value as? String) != "Connecting" }

    // Studio's name never resolves: the drawer shows it at once (often too
    // briefly for XCTest to see), then goes back with a note.
    pick("Studio")
    let note = app.descendants(matching: .any)["drawer-server-note"]
    XCTAssertTrue(note.waitForExistence(timeout: 15), "a note once it went back")
    XCTAssertEqual(title.label, "Localhost")
    XCTAssertTrue(text(containing: "Switched back to Localhost").exists)
    XCTAssertTrue(app.buttons["drawer-server-note-action"].exists)
    XCTAssertTrue(drawerRow(id(1)).exists, "the Home it left, sessions and all")
    try await beat(0.8)
    keepScreenshot("server-flow-note")

    // The menu marks Studio.
    tap(title)
    let studio = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio")).firstMatch
    XCTAssertTrue(studio.waitForExistence(timeout: 3))
    XCTAssertTrue(studio.label.contains("Unreachable"), studio.label)
    try await beat(0.8)
    keepScreenshot("server-flow-menu")
  }

  func testThePillRetriesWhileTheServerIsAway() async throws {
    try await connectWithServers()
    try await act("start", ["sessionID": id(1)])
    tap(drawerRow(id(1)))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))

    try await act("outage", ["enabled": true])
    let pill = app.buttons["server-connection-pill"]
    XCTAssertTrue(pill.waitForExistence(timeout: 45), "the pill once the server drops")
    try await waitUntil(timeout: 45) { self.pill.label.hasPrefix("Couldn’t connect to My Mac") }
    keepScreenshot("server-flow-pill")

    // Tapped while the server is still away, so the stream's own retry
    // can't win the race: Try Again shows its reconnect at once.
    tap(pill)
    try await waitUntil(timeout: 5) { self.pill.label.hasPrefix("Reconnecting to My Mac") }
    try await act("outage", ["enabled": false])
    try await waitUntil(timeout: 20) { !self.pill.exists }
  }

  /// A name too long for the drawer truncates between its edge and the search
  /// button, with the menu's chevron or without it (one server), rather than
  /// pushing past both.
  func testALongNameTruncatesBesideTheSearchButton() async throws {
    for extraServers in ["http://studio.tail1234.ts.net:4096", ""] {
      var environment = launchEnvironment
      environment["OPENCODE_LAB_SERVER_NAME"] = "Aidens Extremely Long Macbook Pro Name"
      environment["OPENCODE_LAB_EXTRA_SERVERS"] = extraServers
      try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
      XCTAssertTrue(title.waitForExistence(timeout: 5))
      XCTAssertEqual(title.label, "Aidens Extremely Long Macbook Pro Name", "VoiceOver reads the whole name")
      let search = app.buttons["drawer-search"]
      XCTAssertTrue(search.waitForExistence(timeout: 5))
      try await beat(0.8)
      let drawer = CGRect(x: 0, y: 0, width: app.frame.width * 0.75, height: app.frame.height)
      XCTAssertGreaterThanOrEqual(title.frame.minX, 0, "the title starts inside the drawer")
      XCTAssertLessThanOrEqual(title.frame.maxX, search.frame.minX, "the title ends before the search button")
      XCTAssertTrue(drawer.contains(search.frame), "the search button stays in the drawer: \(search.frame)")
      keepScreenshot(extraServers.isEmpty ? "server-flow-long-name-one-server" : "server-flow-long-name")
    }
  }

  private var pill: XCUIElement { app.buttons["server-connection-pill"] }

  private func keepScreenshot(_ name: String) {
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
