import XCTest

/// Server Flow (OC-582): the drawer swaps servers at once with Title Leads'
/// motion, and goes back on its own from one that never answers. Saved: My
/// Mac (the lab), Localhost (the lab by another address) and Studio (a
/// tailnet name that never resolves). Studio comes last: today's build
/// leaves for the picker when it fails.
extension LabCompareTests {
  func testServerSwap() async throws {
    var env = launchEnvironment
    env["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    env["OPENCODE_LAB_EXTRA_SERVERS"] = [
      serverURL.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
      "http://studio.tail1234.ts.net:4096",
    ].joined(separator: ",")
    try await start(
      mode: "intro",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"),
      environment: env
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await openDrawer()
    let title = app.descendants(matching: .any)["drawer-title"]
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    try await waitUntilStill([title])
    try await Task.sleep(for: .milliseconds(600))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    func pick(_ server: String, settle: Double) async throws {
      tap(title)
      let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", server)).firstMatch
      XCTAssertTrue(item.waitForExistence(timeout: 3), "\(server) in the server menu")
      try await Task.sleep(for: .milliseconds(500))
      try await markSyncPoint()
      tap(item)
      try await Task.sleep(for: .seconds(settle / scale))
    }

    try await pick("Localhost", settle: 2.4)
    try await pick("My Mac", settle: 2.4)
    // It never answers: the drawer turns back after the timeout.
    try await pick("Studio", settle: 1.5)
    try await Task.sleep(for: .seconds(9))
    try await markSyncEnd()
  }

  /// Launch over a 0.5 s link (p485): Home starts out reconnecting until its
  /// first snapshot. Today's build flashes “Reconnecting…” and steps the
  /// transcript by the pill's height; the grace keeps it quiet.
  func testLaunchReconnectingPill() async throws {
    addTeardownBlock { @MainActor in
      _ = try? await self.fixture(path: "/lab/latency", body: ["ms": 0])
    }
    try await start(
      mode: "intro",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark")
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await waitUntilStill([transcriptList])
    _ = try await fixture(path: "/lab/latency", body: ["ms": 500])
    app.terminate()
    launch()
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(4))
    try await markSyncEnd()
  }

  /// A send into a session whose folder is gone (a removed worktree): marked
  /// at the send, at the failed line's menu (why it failed), and at its
  /// action, which moves the session to its project's folder and sends again
  /// where the build offers Move to, or retries where it offers only Retry.
  func testFolderGoneSend() async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "intro")
    _ = try await fixture(path: "/lab/folder-gone", body: ["directory": "/fixture/approval-playground/.worktrees/retry-path"])
    launch()
    let openSessions = button("Open sessions")
    XCTAssertTrue(openSessions.waitForExistence(timeout: 20))
    tap(openSessions)
    let session = app.buttons.matching(NSPredicate(
      format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "drawer-session-row-", "Session rendering lab"
    )).firstMatch
    XCTAssertTrue(session.waitForExistence(timeout: 15))
    tap(session)
    XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))

    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 8))
    tap(message)
    message.typeText("Check the retry path")
    // A fresh simulator's slide-to-type tip covers the keyboard and composer.
    if app.buttons["Continue"].waitForExistence(timeout: 1) { app.buttons["Continue"].tap() }
    let send = button("Send message")
    try await waitUntil(timeout: 4) { send.isEnabled }
    try await Task.sleep(for: .seconds(0.8))
    try await markSyncPoint()
    tap(send)

    let status = app.buttons["failed-send-status"]
    XCTAssertTrue(status.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    tap(status)
    XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2))
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    try await waitUntil(timeout: 5) { !self.app.buttons["Edit"].exists }
    try await Task.sleep(for: .seconds(1))

    let move = app.buttons["failed-send-move"]
    let action = move.exists ? move : app.buttons["failed-send-retry"]
    XCTAssertTrue(action.exists)
    try await markSyncPoint()
    tap(action)
    try await Task.sleep(for: .seconds(6))
    try await markSyncEnd()
  }
}
