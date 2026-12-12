import XCTest

/// Stills of each Sidebar Style (`drawer.list.presets`) in the Session List
/// Playground, light and dark, for the decision round. Applied the way the
/// Mac page does, over a tune socket. Captures only:
///
///     TEST_RUNNER_DRAWER_STYLE_STILLS=1 … -only-testing:OpenCodeUITests/DrawerStyleStillsTests
///
/// The stills are the result bundle's attachments (`1-today-dark`…).
@MainActor
final class DrawerStyleStillsTests: FixtureUITestCase {
  private var appearance = "dark"
  override var additionalLaunchArguments: [String] { interfaceStyleArguments(appearance) }

  override func setUp() async throws {
    guard ProcessInfo.processInfo.environment["DRAWER_STYLE_STILLS"] == "1" else {
      throw XCTSkip("Captures for the Sidebar Style decision")
    }
    try await super.setUp()
  }

  func testEachSidebarStyleInLightAndDark() async throws {
    let server = try InProcessTuneSocketServer()
    defer { server.stop() }
    let port = try await server.start()
    let link = "opencode://tune?u=ws://127.0.0.1:\(port)/phone&c=\(server.code)"
    let names = ["today", "quiet-hierarchy", "compact", "airy", "editorial", "mail", "sidebar"]
    for style in ["dark", "light"] {
      appearance = style
      let before = server.receivedMessages().count
      launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", "session-list", "-tuning-link", link], environment: launchEnvironment)
      try await waitUntil(timeout: 10) {
        server.receivedMessages().dropFirst(before).contains { $0["type"] as? String == "hello" }
          && server.status["controlsOnMac"] as? Bool == true
      }
      try server.send(["type": "playgroundCommand", "command": ["action": "environment", "key": "appearance", "value": style]])
      try await waitUntil(timeout: 5) { server.status["appearance"] as? String == style }
      XCTAssertTrue(app.descendants(matching: .any)["playground-host-sessionList"].firstMatch.waitForExistence(timeout: 8))
      for (index, name) in names.enumerated() {
        try server.send(["type": "preset", "key": "drawer.list.presets", "index": index])
        try await Task.sleep(for: .milliseconds(900))
        save("\(index + 1)-\(name)-\(style)")
      }
      try server.send(["type": "preset", "key": "drawer.list.presets", "index": 0])
      app.terminate()
    }
  }

  private func save(_ name: String) {
    let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}

/// The session list at rest with tuning off, for `scripts/lab-compare.sh`'s
/// two builds: each side's result bundle keeps a still (`shipped-<appearance>`),
/// so the shipped build and this one can be compared pixel for pixel. The
/// baseline is D-66's Sidebar Grey: a change that isn't a new sidebar look
/// leaves this still identical to the base build's.
@MainActor
final class DrawerStyleCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  func testShippedListAtRest() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 7])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 3])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    try await markSyncPoint()
    tap(button("Open sessions"))
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 8))
    let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", "Background check 5")).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    // Pinned as well as Recents.
    row.press(forDuration: 1.0)
    let pin = app.buttons["Pin"]
    XCTAssertTrue(pin.waitForExistence(timeout: 4))
    tap(pin)
    XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: 4))
    try await waitUntilStill([catchUp, row])
    try await Task.sleep(for: .seconds(1.5))
    // Each side's result bundle keeps its own still.
    let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
    attachment.name = "shipped-\(LabCompare.appearance ?? "dark")"
    attachment.lifetime = .keepAlways
    add(attachment)
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }
}
