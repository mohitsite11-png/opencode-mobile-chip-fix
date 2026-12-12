import XCTest

/// Responsiveness gauntlet: the real app against a fixture that moves on a
/// clock and can delay every byte. Start `python3 scripts/gauntlet-fixture.py serve`
/// first. Bounds here are coarse (XCUITest polls at 100ms); precise numbers
/// come from `python3 scripts/gauntlet-fixture.py report`, which pairs fixture
/// actions with the marks the DEBUG app posts back.
@MainActor
final class GauntletTests: GauntletUITestCase {
  /// Xcode exposes `TEST_RUNNER_GAUNTLET_PORT` here as `GAUNTLET_PORT`. The
  /// heavy-session benchmark always uses its own fixture on port 4122.
  override var serverURL: String {
    if name.contains("testMeasureHeavySessionOpen") { return "http://127.0.0.1:4122" }
    let environment = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }
  override var cachedHomeSnapshot: String { gauntletHomeSnapshot(sessionCount: 8, extraSessions: [heavySession]) }
  override var additionalLaunchArguments: [String] {
    interfaceStyleArguments(appearance) + ["-lab-reveal-trace", "-lab-lift-trace"] + (reducesMotion ? ["-lab-reduce-motion", "YES"] : [])
  }
  var appearance: String {
    appearanceOverride ?? (ProcessInfo.processInfo.environment["GAUNTLET_DARK"] == "1" ? "dark" : "light")
  }
  /// Set by tests that walk both appearances in one run.
  var appearanceOverride: String?
  var reducesMotion = false

  /// Older than every titled row, so it stays outside the newest-three prefetch
  /// set. Its even index files it under the app project.
  private var heavySession: [String: Any] {
    gauntletSessionEntry(id: heavyID, title: "Heavy session", index: 0, updated: Self.gauntletSnapshotBase - 60_000)
  }

  private let profiles = ["loopback", "tailscale", "cellular"]
  private let heavyID = "ses_gauntlet_heavy"

  private func link(_ profile: String, listExtra: Int = 0) async throws {
    try await act("latency", ["profile": profile, "listExtraMs": listExtra])
  }

  private func markBenchmarkPhase(_ phase: String) async throws {
    _ = try await fixture(path: "/lab/mark", body: ["name": "benchmark_phase:\(phase)"])
  }

  private func labMarkCount(_ name: String, sessionID: String) async throws -> Int {
    let object = try JSONSerialization.jsonObject(with: try await fixture(path: "/lab/state")) as? [String: Any]
    let current = object?["marks"] as? [[String: Any]] ?? []
    let archive = (object?["archive"] as? [String: Any])?["marks"] as? [[String: Any]] ?? []
    return (archive + current).filter { $0["name"] as? String == name && $0["sessionID"] as? String == sessionID }.count
  }

  private func waitForLabMark(_ name: String, sessionID: String, after count: Int, timeout: Duration) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if try await labMarkCount(name, sessionID: sessionID) > count { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Timed out waiting for \(name) for \(sessionID)")
  }

  private func openHeavySession() {
    let search = drawerSearchField()
    tap(search)
    search.typeText("Heavy session")
    let row = drawerRow(heavyID)
    XCTAssertTrue(row.waitForExistence(timeout: 3))
    tap(row)
  }

  /// Tap a row and wait for its final assistant message.
  func open(_ session: String, timeout: TimeInterval = 10) {
    tap(drawerRow(session))
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: timeout))
  }

  override func openDrawer(timeout: TimeInterval = 10) async throws {
    let openSessions = button("Open sessions")
    XCTAssertTrue(openSessions.waitForExistence(timeout: timeout))
    let deadline = Date().addingTimeInterval(min(timeout, 2.0))
    while Date() < deadline, !(openSessions.isHittable && openSessions.isEnabled) {
      try await Task.sleep(for: .milliseconds(50))
    }
    if !openSessions.isHittable {
      // Workaround for XCTest on iOS 27 reporting isHittable == false on the
      // navigation-bar glass button at rest after a session-switch transition
      // while the button is enabled, on screen, and the drawer is closed.
      try await waitUntilStill([openSessions], timeout: min(timeout, 2.0))
      XCTAssertTrue(openSessions.exists)
      XCTAssertTrue(openSessions.isEnabled)
      XCTAssertTrue(app.frame.contains(openSessions.frame))
      XCTAssertFalse(firstDrawerRow.isHittable)
      if !openSessions.isHittable {
        openSessions.tapDrawn()
      } else {
        tap(openSessions)
      }
    } else {
      tap(openSessions)
    }
    try await waitUntil(timeout: timeout) { self.firstDrawerRow.isHittable }
  }

  private let measuredRTTs = [0, 180, 500]
  private let measuredRuns = 7

  private func launchSavedSession(
    transcriptDiskCacheEnabled: Bool = false,
    resetTranscriptDiskCache: Bool = false,
    diagnosticsEnabled: Bool = false,
    launchArguments: [String] = []
  ) async throws {
    var arguments = launchArguments
    if diagnosticsEnabled { arguments.append("-diagnostics-enabled") }
    var environment = launchEnvironment
    if transcriptDiskCacheEnabled {
      environment["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = nil
    }
    if resetTranscriptDiskCache {
      environment["OPENCODE_LAB_RESET_TRANSCRIPT_CACHE"] = "1"
    }
    if diagnosticsEnabled { environment["OPENCODE_DIAGNOSTICS_ENABLED"] = "1" }
    launch(arguments: arguments, environment: environment)
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
  }

  private func launchHeavyHost(
    transcriptDiskCacheEnabled: Bool = false,
    resetTranscriptDiskCache: Bool = false
  ) async throws {
    var environment = launchEnvironment
    if transcriptDiskCacheEnabled { environment["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = nil }
    if resetTranscriptDiskCache { environment["OPENCODE_LAB_RESET_TRANSCRIPT_CACHE"] = "1" }
    launch(environment: environment)
    XCTAssertTrue(app.buttons["Open sessions"].waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(1))
  }

  private func launchSavedDraft() {
    var environment = launchEnvironment
    environment["OPENCODE_LAB_LAST_SESSION_ID"] = "-"
    launch(environment: environment)
    XCTAssertTrue(app.buttons["All Projects"].waitForExistence(timeout: 15))
  }

  /// Confirms the injected saved state, then removes setup marks so the report
  /// contains only cold process launches from the production restore path.
  private func prepareColdMeasurements() async throws {
    try await connectDrawer()
    app.terminate()
    try await act("clear-evidence")
  }

  func testDiagnosticsShowsFreshnessAndRequestTransferMetadata() async throws {
    try await reset(mode: "scenario")
    try await launchSavedSession(diagnosticsEnabled: true)

    try await openDrawer()
    open(id(2))
    try await openDrawer()
    tap(app.buttons["Settings"])
    let developer = app.buttons["settings-developer"]
    for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
    tap(developer)

    let reopenedToggle = app.switches["Record diagnostics"]
    XCTAssertTrue(reopenedToggle.waitForExistence(timeout: 5))
    tap(app.buttons["diagnostics-troubleshooting"])
    XCTAssertTrue(app.staticTexts["Summary"].waitForExistence(timeout: 3))
    let freshness = app.descendants(matching: .any)["diagnostics-first-fresh-content"]
    XCTAssertTrue(freshness.waitForExistence(timeout: 5))
    XCTAssertFalse(freshness.label.contains("Pending"))
    let request = app.descendants(matching: .any)["diagnostics-request-row"].firstMatch
    for _ in 0..<5 where !request.exists { app.swipeUp() }
    XCTAssertTrue(request.waitForExistence(timeout: 5))
    XCTAssertTrue(text(containing: "decoded").waitForExistence(timeout: 5))
  }

  // MARK: First content measurements

  func testMeasureColdLaunchRememberedSessionAtPhoneRTTs() async throws {
    try await prepareColdMeasurements()
    for rtt in measuredRTTs {
      for _ in 0..<measuredRuns {
        app.terminate()
        try await act("reset")
        try await act("latency", ["rttMs": rtt, "jitterMs": 0])
        try await launchSavedSession()
      }
    }
  }

  func testMeasureColdLaunchDraftAtPhoneRTTs() async throws {
    for rtt in measuredRTTs {
      for _ in 0..<measuredRuns {
        app.terminate()
        try await act("reset")
        try await act("latency", ["rttMs": rtt, "jitterMs": 0])
        launchSavedDraft()
      }
    }
  }

  private func measureNonPrefetchedSessionOpen(rtt: Int) async throws {
    try await prepareColdMeasurements()
    for _ in 0..<measuredRuns {
      app.terminate()
      try await act("reset")
      try await act("latency", ["rttMs": rtt, "jitterMs": 0])
      try await launchSavedSession()
      try await openDrawer()
      tap(drawerRow(id(1)))
      XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
    }
  }

  func testMeasureNonPrefetchedSessionOpenAtRTT0() async throws {
    try await measureNonPrefetchedSessionOpen(rtt: 0)
  }

  func testMeasureNonPrefetchedSessionOpenAtRTT180() async throws {
    try await measureNonPrefetchedSessionOpen(rtt: 180)
  }

  func testMeasureNonPrefetchedSessionOpenAtRTT500() async throws {
    try await measureNonPrefetchedSessionOpen(rtt: 500)
  }

  func testMeasurePersistedSessionOpenAtPhoneRTTs() async throws {
    app.terminate()
    try await act("reset")
    try await launchSavedSession(transcriptDiskCacheEnabled: true, resetTranscriptDiskCache: true)
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(1))
    app.terminate()
    try await act("clear-evidence")

    for rtt in measuredRTTs {
      for _ in 0..<measuredRuns {
        app.terminate()
        try await act("reset")
        try await act("latency", ["rttMs": rtt, "jitterMs": 0])
        try await launchSavedSession(transcriptDiskCacheEnabled: true)
        XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 5))
      }
    }
  }

  func testMeasureForegroundResumeRunningSessionAtPhoneRTTs() async throws {
    let runs = 5
    try await prepareColdMeasurements()
    for rtt in measuredRTTs {
      for _ in 0..<runs {
        app.terminate()
        try await act("reset")
        try await act("latency", ["rttMs": rtt, "jitterMs": 0])
        try await launchSavedSession(transcriptDiskCacheEnabled: true)

        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .milliseconds(500))
        let workingMarks = try await labMarkCount("session_working_visible", sessionID: id(1))
        let dataMarks = try await labMarkCount("session_data", sessionID: id(1))
        try await act("start", ["sessionID": id(1)])
        app.activate()

        try await waitForLabMark("session_working_visible", sessionID: id(1), after: workingMarks, timeout: .seconds(15))
        try await waitForLabMark("session_data", sessionID: id(1), after: dataMarks, timeout: .seconds(15))
      }
    }
  }

  func testForegroundResumeShowsSyncingTitle() async throws {
    for appearance in ["light", "dark"] {
      try await prepareColdMeasurements()
      try await act("reset")
      // Keep the cue observable through XCUITest's activation/idle handoff.
      try await act("latency", ["rttMs": 1_500, "jitterMs": 0])
      try await launchSavedSession(
        transcriptDiskCacheEnabled: true,
        launchArguments: interfaceStyleArguments(appearance)
      )

      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .milliseconds(500))
      try await act("start", ["sessionID": id(1)])
      app.activate()

      let title = app.buttons["session-title"]
      XCTAssertTrue(title.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 5) { (title.value as? String)?.contains("Syncing") == true }
      capture("resume-slow-syncing-\(appearance)")
      try await waitUntil(timeout: 5) { (title.value as? String)?.contains("Syncing") != true }
      app.terminate()
    }
  }

  func testMeasureHeavySessionOpen() async throws {
    let heavyProfiles = ["wifi-tailnet", "cellular"]
    let runs = 5

    try await prepareColdMeasurements()
    try await markBenchmarkPhase("uncached")
    for profile in heavyProfiles {
      for _ in 0..<runs {
        app.terminate()
        try await act("reset")
        try await link(profile)
        try await launchHeavyHost()
        try await openDrawer()
        let layouts = try await labMarkCount("session_layout_done", sessionID: heavyID)
        openHeavySession()
        try await waitForLabMark("session_layout_done", sessionID: heavyID, after: layouts, timeout: .seconds(30))
      }
    }

    // Seed the production disk snapshot once, then measure process-cold opens.
    try await markBenchmarkPhase("seed")
    app.terminate()
    try await act("reset")
    try await link("loopback")
    try await launchHeavyHost(transcriptDiskCacheEnabled: true, resetTranscriptDiskCache: true)
    try await openDrawer()
    let seedLayouts = try await labMarkCount("session_layout_done", sessionID: heavyID)
    openHeavySession()
    try await waitForLabMark("session_layout_done", sessionID: heavyID, after: seedLayouts, timeout: .seconds(30))
    try await Task.sleep(for: .seconds(1))
    app.terminate()
    try await markBenchmarkPhase("cached")

    for profile in heavyProfiles {
      for _ in 0..<runs {
        app.terminate()
        try await act("reset")
        try await link(profile)
        try await launchHeavyHost(transcriptDiskCacheEnabled: true)
        try await openDrawer()
        let layouts = try await labMarkCount("session_layout_done", sessionID: heavyID)
        openHeavySession()
        try await waitForLabMark("session_layout_done", sessionID: heavyID, after: layouts, timeout: .seconds(10))
      }
    }
  }

  // MARK: Drawer status

  func testDrawerIndicatorsFollowChoreographyAcrossLinks() async throws {
    try await connectDrawer()
    for profile in profiles {
      try await link(profile)
      let bound: TimeInterval = profile == "cellular" ? 3 : 2
      try await act("start", ["sessionID": id(3)])
      try await waitUntil(timeout: bound) { self.status(self.id(3)).contains("Working") }
      try await act("ask", ["sessionID": id(5)])
      try await waitUntil(timeout: bound + 1) { self.status(self.id(5)).contains("Needs your input") }
      capture("gauntlet-drawer-\(profile)")
      try await act("resolve", ["sessionID": id(5)])
      try await act("end", ["sessionID": id(5)])
      try await act("end", ["sessionID": id(3)])
      try await waitUntil(timeout: bound + 1) {
        !self.status(self.id(5)).contains("Needs your input") && !self.status(self.id(3)).contains("Working")
      }
    }
  }

  func testMarkReadClearsDrawerIndicatorImmediately() async throws {
    try await connectDrawer()
    let row = drawerRow(id(8))
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    XCTAssertTrue(status(id(8)).contains("Unread"))
    row.press(forDuration: 0.8)
    tap(app.buttons["Mark as Read"])
    try await waitUntil(timeout: 1) { !self.status(self.id(8)).contains("Unread") }
  }

  func testDrawerButtonBadgesSessionsElsewhere() async throws {
    try await connectDrawer()
    tap(drawerRow(id(1)))
    let drawer = button("Open sessions")
    try await waitUntil(timeout: 5) { drawer.exists && self.app.frame.contains(drawer.frame) && !self.firstDrawerRow.isHittable }
    // Another session is unread: blue.
    try await waitUntil(timeout: 3) { (drawer.value as? String) == "Unread sessions" }
    try await Task.sleep(for: .milliseconds(600))
    capture("drawer-badge-unread")
    // Another needs input: orange wins.
    try await act("ask", ["sessionID": id(5)])
    try await waitUntil(timeout: 4) { (drawer.value as? String) == "A session needs your input" }
    try await Task.sleep(for: .milliseconds(600))
    capture("drawer-badge-attention")
    try await act("resolve", ["sessionID": id(5)])
    try await act("end", ["sessionID": id(5)])
  }

  func left() -> Int {
    Int(app.staticTexts["catch-up-remaining"].label.split(separator: " ").first ?? "") ?? -1
  }

  var title: XCUIElement { app.descendants(matching: .any)["session-title"] }

  /// `TEST_RUNNER_CATCH_UP_DEMO=1` slows the walkthrough to a watchable pace.
  private var isDemo: Bool { ProcessInfo.processInfo.environment["CATCH_UP_DEMO"] == "1" }

  private func demoPause(_ seconds: TimeInterval = 1.4) {
    if isDemo { Thread.sleep(forTimeInterval: seconds) }
  }

  private func swipeCard(toRight: Bool) {
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: toRight ? 0.2 : 0.8, dy: 0.45))
    let end = app.coordinate(withNormalizedOffset: CGVector(dx: toRight ? 0.95 : 0.05, dy: 0.47))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: isDemo ? XCUIGestureVelocity(900) : .fast, thenHoldForDuration: 0)
  }

  func testCatchUpStacksWaitingAndUnreadSessions() async throws {
    try await connectDrawer()
    try await act("ask", ["sessionID": id(5)])
    let row = app.buttons["drawer-catch-up"]
    try await waitUntil(timeout: 5) { (row.value as? String)?.hasSuffix("sessions") == true }
    capture("catch-up-drawer-row")
    demoPause()
    tap(row)

    // The fixture's clock keeps finishing runs, which join the back of the
    // stack; count relative to what the header shows.
    let remaining = app.staticTexts["catch-up-remaining"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    XCTAssertTrue(title.label.contains(Self.gauntletTitles[4]), "waiting sessions come first")
    XCTAssertFalse(button("Open sessions").exists, "the card hides the drawer button")
    XCTAssertFalse(app.buttons["catch-up-done"].exists, "the duplicate header checkmark is removed")
    // What was already waiting docks in the card's composer place, so the
    // stack stays in view; no sheet opens over it.
    XCTAssertTrue(requestDock.waitForExistence(timeout: 5))
    XCTAssertFalse(button("request-review-close").waitForExistence(timeout: 1))
    capture("catch-up-waiting-card")
    demoPause()

    // A drag short of the threshold uncovers the next card, then settles back.
    let peekStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45))
    let peekEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.47))
    peekStart.press(forDuration: 0.05, thenDragTo: peekEnd, withVelocity: isDemo ? XCUIGestureVelocity(300) : .default, thenHoldForDuration: isDemo ? 1.2 : 0.3)
    try await waitUntil(timeout: 2) { self.title.label.contains(Self.gauntletTitles[4]) }
    demoPause(0.8)

    let before = left()
    // The card uncovered under a swipe is a preview; its title must already
    // match the live card's, chevron included, so the handoff has no seam.
    try await captureDuring("catch-up-swipe-preview", after: [.milliseconds(120), .milliseconds(220)]) {
      swipeCard(toRight: true)
    }
    try await waitUntil(timeout: 3) { self.title.label.contains(Self.gauntletTitles[8]) }
    XCTAssertLessThanOrEqual(left(), before, "only a newly finished run can refill the stack")
    // The live transcript must land at the same bottom alignment as its
    // preview. A refresh removing the cached history row used to move the
    // tail under the composer during the handoff.
    let tail = button("Used 1 tool")
    XCTAssertTrue(tail.waitForExistence(timeout: 3))
    XCTAssertLessThanOrEqual(tail.frame.maxY, answerField(named: "Message").frame.minY)
    XCTAssertGreaterThan(try app.inkFraction(in: tail.frame), 0.005, "The incoming card's tail must be painted above the composer")
    demoPause()

    // Hold a real composer card in both directions for rendered-frame review,
    // then cancel. Neither the header nor the composer may resize or grow a
    // false safe area when the card rotates.
    let restingHeader = title.frame
    let restingComposer = answerField(named: "Message").frame
    for direction in [-1.0, 1.0] {
      let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.44))
      let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5 + direction * 0.22, dy: 0.46))
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 1.2)
      XCTAssertEqual(title.frame.height, restingHeader.height, accuracy: 1)
      XCTAssertEqual(title.frame.minY, restingHeader.minY, accuracy: 1)
      XCTAssertEqual(answerField(named: "Message").frame.height, restingComposer.height, accuracy: 1)
      XCTAssertEqual(answerField(named: "Message").frame.minY, restingComposer.minY, accuracy: 1)
      XCTAssertTrue(title.label.contains(Self.gauntletTitles[8]))
    }

    swipeCard(toRight: false)
    try await waitUntil(timeout: 3) { self.title.label.contains(Self.gauntletTitles[7]) }
    demoPause()

    tap(app.buttons["Undo"])
    try await waitUntil(timeout: 3) { self.title.label.contains(Self.gauntletTitles[8]) }
    demoPause()

    // Hold before dragging past the threshold: the Slack-style ring fills,
    // ticks at 132 pt, and commits on release.
    let holdStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let holdEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.47))
    holdStart.press(forDuration: 0.55, thenDragTo: holdEnd, withVelocity: isDemo ? XCUIGestureVelocity(600) : .fast, thenHoldForDuration: 0)
    try await waitUntil(timeout: 3) { self.title.label.contains(Self.gauntletTitles[7]) }
    capture("catch-up-unread-card")
    demoPause()

    tap(app.buttons["Mark as Read"])
    try await waitUntil(timeout: 3) { self.title.label.contains(Self.gauntletTitles[6]) }
    capture("catch-up-next-card")
    demoPause()

    // Replying inside a card keeps it on top until the reader moves it along.
    let beforeReply = left()
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Ship it once the tests pass")
    demoPause(0.6)
    tap(app.buttons["Send message"])
    XCTAssertTrue(text(containing: "Reply to: Ship it once the tests pass").waitForExistence(timeout: 8))
    XCTAssertTrue(title.label.contains(Self.gauntletTitles[6]), "a reply does not advance the stack")
    XCTAssertEqual(left(), beforeReply)
    capture("catch-up-replied-card")
    demoPause(2)
    swipeCard(toRight: true)
    try await waitUntil(timeout: 3) { self.title.label.contains(Self.gauntletTitles[5]) }
    demoPause()

    // Back to the drawer it was opened from, on the session it was on.
    tap(app.buttons["Leave Catch Up"])
    try await waitUntil(timeout: 5) { row.isHittable }
    XCTAssertTrue(drawerRow(id(1)).isSelected)
    XCTAssertFalse(status(id(9)).contains("Unread"), "kept unread, undone, then checked off")
    XCTAssertFalse(status(id(8)).contains("Unread"), "marked read")
    XCTAssertTrue(status(id(6)).contains("Unread"), "shown but never moved along")
    XCTAssertTrue(status(id(5)).contains("Needs your input"))
    demoPause(2)
  }

  /// Back from Catch Up returns to the drawer it was opened from, as it was:
  /// open, its rows where they stood, the session it was on still selected.
  /// Finishing the stack closes it the same way.
  func testLeavingCatchUpReturnsToTheDrawerAsItWas() async throws {
    try await connectDrawer()
    try await act("ask", ["sessionID": id(5)])
    let row = app.buttons["drawer-catch-up"]
    try await waitUntil(timeout: 5) { (row.value as? String)?.hasSuffix("sessions") == true }
    // Session rows may reorder as the fixture's runs finish; these don't.
    let fixed = [row, app.buttons["New Session"].firstMatch, button("Settings")]
    try await waitUntilStill(fixed)
    let frames = fixed.map(\.frame)
    XCTAssertTrue(drawerRow(id(1)).isSelected)

    tap(row)
    let leave = app.buttons["Leave Catch Up"]
    XCTAssertTrue(leave.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    tap(leave)
    try await waitUntil(timeout: 3) { !leave.exists && row.isHittable }
    try await waitUntilStill(fixed)
    XCTAssertEqual(fixed.map(\.frame), frames, "the drawer comes back exactly as it was")
    XCTAssertTrue(drawerRow(id(1)).isSelected)
    XCTAssertFalse(button("Open sessions").exists, "the session waits under the open drawer")
    capture("catch-up-left-to-drawer")

    tap(row)
    XCTAssertTrue(leave.waitForExistence(timeout: 5))
    // Kept unread, the last card still closes Catch Up, without the
    // All Caught Up row: the sessions are still there to catch up on.
    for _ in 0..<12 where leave.exists {
      tap(app.buttons["Keep Unread"])
      try await Task.sleep(for: .milliseconds(700))
    }
    try await waitUntil(timeout: 3) { !leave.exists && row.isHittable }
    XCTAssertEqual(row.label, "Catch Up")
    try await waitUntilStill(fixed)
    XCTAssertEqual(fixed.map(\.frame), frames)
    XCTAssertTrue(drawerRow(id(1)).isSelected)

    // Straight back in while the drawer is still returning: Catch Up takes
    // the card again, and the drawer it leaves to is still the drawer.
    tap(row)
    XCTAssertTrue(leave.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    leave.tap()
    row.tap()
    XCTAssertTrue(leave.waitForExistence(timeout: 5), "Catch Up opened again mid-return")
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].exists)
    XCTAssertFalse(button("Open sessions").isHittable, "the card is the stack's, not a session under the drawer")
    try await Task.sleep(for: .milliseconds(600))
    tap(leave)
    try await waitUntil(timeout: 3) { !leave.exists && row.isHittable }
    try await waitUntilStill(fixed)
    XCTAssertEqual(fixed.map(\.frame), frames)
    XCTAssertTrue(drawerRow(id(1)).isSelected)
  }

  func testCatchUpRowMarksAllAsReadAndCardTitleOpensTheSession() async throws {
    try await connectDrawer()
    try await act("ask", ["sessionID": id(5)])
    let row = app.buttons["drawer-catch-up"]
    try await waitUntil(timeout: 5) { (row.value as? String)?.hasSuffix("sessions") == true }
    XCTAssertTrue(status(id(8)).contains("Unread"))

    row.press(forDuration: 0.8)
    let markAll = app.buttons["Mark All as Read"]
    XCTAssertTrue(markAll.waitForExistence(timeout: 3))
    capture("catch-up-row-menu")
    tap(markAll)

    // The waiting session keeps its request, and with it the row.
    try await waitUntil(timeout: 5) { row.value as? String == "1 session" }
    try await waitUntil(timeout: 5) { !self.status(self.id(8)).contains("Unread") }
    XCTAssertFalse(status(id(6)).contains("Unread"))
    XCTAssertTrue(status(id(5)).contains("Needs your input"))

    tap(row)
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 5))
    XCTAssertTrue(title.label.contains(Self.gauntletTitles[4]))
    XCTAssertEqual(title.elementType, .button, "the card's title opens its session")
    capture("catch-up-card-title")

    tap(title)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5), "back in the session, with the drawer button")
    XCTAssertFalse(app.buttons["Leave Catch Up"].exists)
    XCTAssertTrue(title.label.contains(Self.gauntletTitles[4]))
    capture("catch-up-opened-session")

    // Answered, then finished while open on screen: it reads as it lands,
    // so nothing is left to catch up on.
    try await act("resolve", ["sessionID": id(5)])
    try await act("end", ["sessionID": id(5)])
    try await openDrawer()
    try await waitUntil(timeout: 5) { !self.status(self.id(5)).contains("Needs your input") }
    try await waitUntil(timeout: 5) { !row.exists }
    XCTAssertFalse(status(id(5)).contains("Unread"))
  }

  func testPinnedRowsReorderByLongPressDragAndKeepContextMenu() async throws {
    try await connectDrawer()
    for session in [id(5), id(6), id(7)] where status(session).contains("Pinned") {
      try await unpin(session)
    }
    for session in [id(5), id(6), id(7)] {
      drawerRow(session).press(forDuration: 0.8)
      tap(app.buttons["Pin"])
      try await waitUntil(timeout: 2) { self.status(session).contains("Pinned") }
    }
    let first = drawerRow(id(5)), second = drawerRow(id(6)), third = drawerRow(id(7))
    XCTAssertLessThan(first.frame.minY, second.frame.minY, "Pins append in order")
    XCTAssertLessThan(second.frame.minY, third.frame.minY, "Pins append in order")
    let pinSlots = [first.frame, second.frame, third.frame]
    let topSlot = app.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(dx: pinSlots[0].midX, dy: pinSlots[0].minY + pinSlots[0].height * 0.2)
    )
    let middleSlot = app.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(dx: pinSlots[1].midX, dy: pinSlots[1].midY)
    )

    // The reorder is live: while the finger is still down over the top pin,
    // the lifted row floats there and the others have already moved down.
    capture("pins-before-drag-\(appearance)")
    try await captureDuring("pins-mid-drag-\(appearance)", after: [.milliseconds(1700), .milliseconds(2400), .milliseconds(3000)]) {
      third.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
        forDuration: 1.2,
        thenDragTo: first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
        withVelocity: .slow,
        thenHoldForDuration: 2.2
      )
    }
    try await waitUntil(timeout: 3) { third.frame.minY < first.frame.minY }
    XCTAssertEqual(third.frame.minY, pinSlots[0].minY, accuracy: 1, "The dragged pin lands in the top slot")
    XCTAssertEqual(first.frame.minY, pinSlots[1].minY, accuracy: 1, "The other pins shift down one slot")
    XCTAssertEqual(second.frame.minY, pinSlots[2].minY, accuracy: 1, "The other pins shift down one slot")
    XCTAssertGreaterThan(try app.inkFraction(in: third.frame), 0.005, "The dropped row paints again")
    try await waitUntilStill([third, first, second])
    capture("pins-after-drag-\(appearance)")

    // Repeat from the opposite row after the first drag has settled:
    // an in-bounds reorder restores id(5) above id(7) and keeps the drawer open.
    middleSlot.press(
      forDuration: 1.2,
      thenDragTo: topSlot,
      withVelocity: .slow,
      thenHoldForDuration: 0.2
    )
    try await waitUntil(timeout: 3) { first.frame.minY < third.frame.minY && third.frame.minY < second.frame.minY }
    XCTAssertFalse(button("Open sessions").exists, "The drawer stayed open")

    // Both sections use the same hold-to-open menu; no trailing dots.
    XCTAssertFalse(app.buttons["drawer-session-actions-\(id(6))"].exists)
    second.press(forDuration: 0.8)
    XCTAssertTrue(app.buttons["Unpin"].waitForExistence(timeout: 3))
    XCTAssertFalse(app.buttons["Move Down"].exists)
    XCTAssertFalse(app.buttons["Move Up"].exists)
    capture("pin-long-press-menu-\(appearance)")
    tap(app.buttons["Unpin"])
    try await waitUntil(timeout: 2) { !self.status(self.id(6)).contains("Pinned") }
  }

  func testDraggingUnpinnedRowPinsItAndDraggingPinnedRowDownUnpinsIt() async throws {
    try await connectDrawer()
    for session in (1...8).map(id) where status(session).contains("Pinned") {
      try await unpin(session)
    }
    XCTAssertFalse(app.staticTexts["Pinned"].exists, "Starts with no pinned sessions")

    let recentsHeader = app.staticTexts["Recents"]
    XCTAssertTrue(recentsHeader.waitForExistence(timeout: 3))
    let row6 = drawerRow(id(6))
    let row7 = drawerRow(id(7))
    try await waitUntilStill([recentsHeader, row6, row7])

    // 1. Empty-pins case: drag an unpinned row upward into the top drop zone to pin it.
    let emptyDropTarget = app.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(dx: row6.frame.midX, dy: recentsHeader.frame.minY + 18)
    )
    row6.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.5,
      thenDragTo: emptyDropTarget,
      withVelocity: .slow,
      thenHoldForDuration: 0.55
    )
    try await waitUntil(timeout: 3) { self.status(self.id(6)).contains("Pinned") }
    XCTAssertTrue(app.staticTexts["Pinned"].exists, "Dropping into the empty drop zone creates the Pinned section")

    let trace = app.descendants(matching: .any)["drawer-pin-drag-trace"]
    XCTAssertTrue(trace.exists)
    let emptyTraceMetrics = Self.parseTraceMetrics(trace.value as? String ?? "")
    XCTAssertGreaterThan(emptyTraceMetrics["frames"] ?? 0, 5)
    XCTAssertLessThanOrEqual(emptyTraceMetrics["maxJump"] ?? 99, 1.5, "No row jumps > 1.5 pt when pinning into empty Pinned section: \(trace.value ?? "")")

    try await waitUntilStill([row6, row7])
    try await Task.sleep(for: .milliseconds(450))

    // 2. Existing-pins case: drag another unpinned row up to the top of Pinned (index 0).
    let topPinTarget = app.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(dx: row6.frame.midX, dy: row6.frame.minY + 8)
    )
    row7.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.5,
      thenDragTo: topPinTarget,
      withVelocity: .slow,
      thenHoldForDuration: 0.55
    )
    try await waitUntil(timeout: 3) { self.status(self.id(7)).contains("Pinned") }
    XCTAssertLessThan(row7.frame.minY, row6.frame.minY, "Dragging an unpinned row to the top slot pins it before existing pins")

    let pinTraceMetrics = Self.parseTraceMetrics(trace.value as? String ?? "")
    XCTAssertGreaterThan(pinTraceMetrics["maxDisplacement"] ?? 0, 20, "Other rows glided apart to open the gap")
    XCTAssertGreaterThan(pinTraceMetrics["maxSingleFrameDelta"] ?? 0, 1.5, "Springs run at their natural speed without per-frame clamping")
    XCTAssertLessThanOrEqual(pinTraceMetrics["maxJump"] ?? 99, 1.5, "No row jumps > 1.5 pt when dragging an unpinned row into Pinned: \(trace.value ?? "")")

    try await waitUntilStill([row7, row6])
    try await Task.sleep(for: .milliseconds(450))

    // 3. Dragging a pinned row down into Recents unpins it.
    let unpinTarget = app.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(dx: row7.frame.midX, dy: recentsHeader.frame.maxY + 80)
    )
    row7.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.5,
      thenDragTo: unpinTarget,
      withVelocity: .slow,
      thenHoldForDuration: 0.55
    )
    for _ in 0..<30 where status(id(7)).contains("Pinned") {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertFalse(status(id(7)).contains("Pinned"), "Expected row7 unpinned; status=\(status(id(7))) trace=\(trace.value ?? "") row7Frame=\(row7.frame) recentsFrame=\(recentsHeader.frame)")
    XCTAssertTrue(status(id(6)).contains("Pinned"), "The remaining pin stays pinned")
    XCTAssertGreaterThan(row7.frame.minY, recentsHeader.frame.maxY, "The unpinned row returns to Recents")
    let unpinTraceMetrics = Self.parseTraceMetrics(trace.value as? String ?? "")
    XCTAssertLessThanOrEqual(unpinTraceMetrics["maxJump"] ?? 99, 1.5, "No row jumps > 1.5 pt when dragging a pinned row out to unpin: \(trace.value ?? "")")
  }

  private static func parseTraceMetrics(_ summary: String) -> [String: Double] {
    var metrics: [String: Double] = [:]
    for part in summary.split(separator: " ") {
      let kv = part.split(separator: "=", maxSplits: 1)
      if kv.count == 2, let value = Double(kv[1]) {
        metrics[String(kv[0])] = value
      }
    }
    return metrics
  }

  private func unpin(_ session: String) async throws {
    let row = drawerRow(session)
    try await waitUntilStill([row], timeout: 2)
    tap(row)
    let menu = app.buttons["session-menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    try await waitUntilStill([menu], timeout: 2)
    tap(menu)
    let unpin = app.buttons["Unpin"]
    XCTAssertTrue(unpin.waitForExistence(timeout: 3))
    for _ in 0..<3 where unpin.exists {
      try await waitUntilStill([unpin], timeout: 2)
      if unpin.exists { unpin.tap() }
      let deadline = Date().addingTimeInterval(0.8)
      while Date() < deadline, unpin.exists {
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    XCTAssertFalse(unpin.exists)
    try await openDrawer()
    try await waitUntil(timeout: 2) { !self.status(session).contains("Pinned") }
  }

  /// For `scripts/lab-compare.sh`: sessions running in both projects, one
  /// only through a subagent that started while it was open, while the reader
  /// switches sessions and that subagent's lookup fails. Asserts nothing, so
  /// it runs the same on the before build.
  func testCompareDrawerRunningRows() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    func press(_ element: XCUIElement) {
      _ = element.waitForExistence(timeout: 5)
      element.tap()
    }
    let openSessions = button("Open sessions")
    try await connectDrawer()
    try await act("start", ["sessionID": id(3)])
    try await act("start", ["sessionID": id(4)])
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    press(drawerRow(id(9)))
    _ = answerField(named: "Message").waitForExistence(timeout: 5)
    try await Task.sleep(for: .seconds(1))
    try await act("tour-child-start", ["sessionID": id(9)])
    try await act("child-lookup-failure", ["enabled": true])
    try await Task.sleep(for: .seconds(2))
    for target in [id(2), id(5)] {
      try await markSyncPoint()
      press(openSessions)
      try await Task.sleep(for: .seconds(2))
      try await markSyncPoint()
      press(drawerRow(target))
      try await Task.sleep(for: .seconds(1.5))
    }
    try await markSyncPoint()
    press(openSessions)
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }

  /// For `scripts/lab-compare.sh`: the drawer open while its server goes
  /// offline (opening the title's menu there) and comes back, with several
  /// servers saved. Asserts nothing, so it runs the same on the before build.
  func testCompareDrawerTitleOffline() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    environment["OPENCODE_LAB_EXTRA_SERVERS"] = "http://studio.tail1234.ts.net:4096,http://kits-mini.local:4096"
    try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
    let title = app.descendants(matching: .any)["drawer-title"]
    _ = title.waitForExistence(timeout: 5)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint(.now)
    try await act("outage", ["enabled": true])
    try await waitUntil(timeout: 15) { title.value as? String == "Offline" }
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    title.tap()
    _ = app.buttons["Try Again"].waitForExistence(timeout: 3)
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint(.now)
    try await act("outage", ["enabled": false])
    try await waitUntil(timeout: 20) { (title.value as? String ?? "").isEmpty }
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
  }

  func testWorkingSubagentKeepsIdleParentBusyAndOpensFromComposer() async throws {
    try await connectDrawer()
    try await act("tour-child-start", ["sessionID": id(9)])
    try await waitUntil(timeout: 6) { self.status(self.id(9)).contains("Working") }
    capture("subagent-parent-busy-\(appearance)")
    tap(drawerRow(id(9)))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 5))
    XCTAssertEqual(capsule.label, "1 subagent")
    XCTAssertGreaterThanOrEqual(capsule.frame.height, 44)
    XCTAssertLessThanOrEqual(capsule.frame.maxY, answerField(named: "Message").frame.minY)
    XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005)
    capture("subagent-capsule-\(appearance)")
    tap(capsule)
    let panel = app.descendants(matching: .any)["background-work-panel"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    assertFullWidth(panel)
    tap(app.buttons["background-subagent-ses_gauntlet_tour_child"])
    XCTAssertTrue(app.buttons["subagent-back"].waitForExistence(timeout: 5))
    XCTAssertTrue(text(containing: "Pinned sessions, search, and the close gesture").waitForExistence(timeout: 5))
    tap(app.buttons["subagent-back"])
    XCTAssertTrue(capsule.waitForExistence(timeout: 5))
    // Keyboard layout must keep the capsule and input reachable together.
    tap(answerField(named: "Message"))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    XCTAssertLessThanOrEqual(capsule.frame.maxY, answerField(named: "Message").frame.minY)
    capture("subagent-capsule-keyboard-\(appearance)")
    try await act("tour-child-end", ["sessionID": id(9)])
    try await waitUntil(timeout: 5) { !capsule.exists }
    try await openDrawer()
    XCTAssertFalse(status(id(9)).contains("Working"))
  }

  /// Sessions running in both projects, one only through a subagent that
  /// started while it was open. Switching sessions (each view is a
  /// `session.viewed`) and a refresh whose subagent lookup fails while events
  /// still flow leave every row Working.
  func testRunningRowsSurviveSessionSwitchesAndAFailedLookup() async throws {
    try await connectDrawer()
    try await act("start", ["sessionID": id(3)])
    try await act("start", ["sessionID": id(4)])
    tap(drawerRow(id(9)))
    let capsule = app.buttons["background-activity"]
    try await act("tour-child-start", ["sessionID": id(9)])
    try await waitUntil(timeout: 5) { capsule.exists && capsule.label == "1 subagent" }
    try await act("child-lookup-failure", ["enabled": true])
    let working = [id(3), id(4), id(9)]
    try await openDrawer()
    for target in [id(2), id(5)] {
      tap(drawerRow(target))
      XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
      try await openDrawer()
      try await Task.sleep(for: .seconds(2))
      for id in working {
        XCTAssertTrue(status(id).contains("Working"), "\(id) after opening \(target): \(status(id))")
      }
      XCTAssertFalse(status(target).contains("Working"))
    }
    // A finished run settles its own row; the others keep running.
    try await act("end", ["sessionID": id(3)])
    try await waitUntil(timeout: 5) { !self.status(self.id(3)).contains("Working") }
    XCTAssertTrue(status(id(9)).contains("Working"))
    try await act("tour-child-end", ["sessionID": id(9)])
    try await waitUntil(timeout: 5) { !self.status(self.id(9)).contains("Working") }
    XCTAssertTrue(status(id(4)).contains("Working"))
  }

  func testBackgroundShellsJoinSubagentsInTheActivityCapsule() async throws {
    try await connectDrawer()
    // Started before the session opens, so the app learns it from the list.
    _ = try await act("shell-start", ["sessionID": id(9), "text": "bun dev --port 3000\n# keeps serving"])
    tap(drawerRow(id(9)))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { capsule.label == "1 shell" }

    try await act("tour-child-start", ["sessionID": id(9)])
    try await waitUntil(timeout: 5) { capsule.label == "1 subagent · 1 shell" }
    XCTAssertGreaterThanOrEqual(capsule.frame.height, 44)
    XCTAssertLessThanOrEqual(capsule.frame.maxY, answerField(named: "Message").frame.minY)
    XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005)
    capture("background-activity-\(appearance)")

    let pill = capsule.frame
    tap(capsule)
    let panel = app.descendants(matching: .any)["background-work-panel"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    // The capsule's glass became the panel's: the panel stands in its place.
    XCTAssertFalse(capsule.exists)
    assertFullWidth(panel)
    let subagent = app.buttons["background-subagent-ses_gauntlet_tour_child"]
    let shell = app.buttons["background-shell-sh_gauntlet_1"]
    XCTAssertEqual(subagent.label, "Review the drawer choreography")
    XCTAssertEqual(shell.label, "bun dev --port 3000", "Only a command's first line is listed")
    // Full-width rows keep each title on one line.
    XCTAssertLessThan(subagent.frame.height, 60)
    XCTAssertLessThan(shell.frame.height, 60)
    XCTAssertEqual(panel.frame.maxY, pill.maxY - 5, accuracy: 1, "The panel grows up out of the capsule")
    XCTAssertGreaterThan(try app.inkFraction(in: subagent.frame), 0.005)
    capture("background-activity-panel-\(appearance)")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
    try await waitUntil(timeout: 3) { !panel.exists }
    XCTAssertEqual(capsule.value as? String, "Collapsed")

    // Dragging the panel down dismisses it too.
    tap(capsule)
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
      .press(forDuration: 0.05, thenDragTo: panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6)))
    try await waitUntil(timeout: 3) { !panel.exists }

    // Observed live while the session is open.
    _ = try await act("shell-start", ["sessionID": id(9), "text": "tail -f build.log"])
    try await waitUntil(timeout: 5) { capsule.label == "1 subagent · 2 shells" }
    _ = try await act("shell-end", ["sessionID": id(9)])
    try await waitUntil(timeout: 5) { capsule.label == "1 subagent" }
    _ = try await act("tour-child-end", ["sessionID": id(9)])
    try await waitUntil(timeout: 5) { !capsule.exists }
  }

  func testSessionSwitchRestoresBackgroundWorkInFirstFrame() async throws {
    try await connectDrawer()
    try await act("tour-child-start", ["sessionID": id(9)])
    try await act("shell-start", ["sessionID": id(9), "text": "bun run preview"])
    try await act("shell-start", ["sessionID": id(8), "text": "tail -f build.log"])
    let capsule = app.buttons["background-activity"]
    // Visit all four before measuring returns, then make revalidation slow
    // enough that XCTest cannot mistake its arrival for cached paint.
    for index in [9, 8, 7, 6] {
      tap(drawerRow(id(index)))
      XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
      if index >= 8 {
        try await waitUntil(timeout: 8) { capsule.exists && capsule.label == (index == 9 ? "1 subagent · 1 shell" : "1 shell") }
      }
      try await openDrawer()
    }
    try await act("latency", ["rttMs": 1600, "jitterMs": 0])
    let baseline = ProcessInfo.processInfo.environment["SWITCH_BASELINE"] == "1"
    for round in 1...2 {
      for index in [9, 8, 7, 6] {
        let start = Date()
        tap(drawerRow(id(index)))
        // Until the drawer's spring closes, UIKit hides the whole session
        // from accessibility (see `testSessionSwitchChromeTiming`). Read
        // the capsule from that boundary, still well inside the 1.6 s round
        // trip; the first-frame marks below cover the paint itself.
        try await waitUntil(timeout: 2) { self.button("Open sessions").exists }
        if index >= 8, !baseline {
          try await waitUntil(timeout: 0.4) { capsule.exists }
        }
        let immediate = capsule.exists
        let firstCheck = Int(Date().timeIntervalSince(start) * 1000)
        capture("switch-\(baseline ? "before" : "after")-\(round)-\(index)-first")
        if index >= 8 {
          if !baseline { XCTAssertTrue(immediate, "Known background work must be present before revalidation") }
          XCTAssertTrue(capsule.waitForExistence(timeout: 15))
          try await waitUntil(timeout: 15) { capsule.label == (index == 9 ? "1 subagent · 1 shell" : "1 shell") }
          XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005)
        } else { XCTAssertFalse(immediate) }
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        let measurement = "session=\(index) round=\(round) firstCheckMs=\(firstCheck) backgroundImmediate=\(immediate) settledCheckMs=\(elapsed) capsuleFrame=\(capsule.exists ? capsule.frame.debugDescription : "absent")"
        let attachment = XCTAttachment(string: measurement)
        attachment.name = "switch-measurement-\(round)-\(index)"
        attachment.lifetime = .keepAlways
        add(attachment)
        try await openDrawer()
      }
    }
    let evidence = try await fixture(path: "/lab/state")
    if !baseline {
      let object = try XCTUnwrap(JSONSerialization.jsonObject(with: evidence) as? [String: Any])
      let marks = try XCTUnwrap(object["marks"] as? [[String: Any]])
      for index in [9, 8] {
        let frames = marks.filter {
          ($0["sessionID"] as? String) == id(index)
            && ($0["name"] as? String)?.hasPrefix("session_chrome_first_frame:") == true
        }.suffix(2)
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(frames.allSatisfy { ($0["name"] as? String)?.contains("background=true") == true }, "Both warm visits must have work at the renderer’s first-frame callback")
      }
    }
    let attachment = XCTAttachment(data: evidence, uniformTypeIdentifier: "public.json")
    attachment.name = "session-switch-marks"
    attachment.lifetime = .keepAlways
    add(attachment)
    if !baseline {
      drawerRow(id(8)).press(forDuration: 0.8)
      tap(app.buttons["Mark as Unread"])
      tap(app.buttons["drawer-catch-up"])
      // The same boundary for the card: its header shows once the drawer closes.
      XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 2))
      XCTAssertTrue(title.label.contains(Self.gauntletTitles[7]))
      XCTAssertTrue(capsule.exists, "Catch Up uses the same first-frame seed")
      XCTAssertEqual(capsule.label, "1 shell")
      capture("switch-after-catch-up-first")
      swipeCard(toRight: false)
      tap(app.buttons["Undo"])
      try await waitUntil(timeout: 2) { self.title.label.contains(Self.gauntletTitles[7]) }
      XCTAssertTrue(capsule.exists, "Undo restores known work too")
      XCTAssertEqual(capsule.label, "1 shell")
      tap(app.buttons["Leave Catch Up"])
    }
  }

  func testSessionSwitchChromeTiming() async throws {
    try await connectDrawer()
    try await act("tour-child-start", ["sessionID": id(9)])
    try await act("shell-start", ["sessionID": id(9)])
    try await act("switch-chrome", ["sessionID": id(8)])
    try await act("shell-tool-start", ["sessionID": id(7), "elapsedMs": 5000])
    try await act("ask", ["sessionID": id(1)])
    let baseline = ProcessInfo.processInfo.environment["SWITCH_BASELINE"] == "1"
    func ready(_ index: Int) -> Bool {
      switch index {
      case 9: return app.buttons["background-activity"].exists && app.buttons["background-activity"].label == "1 subagent · 1 shell"
      case 8: return app.buttons["queued-messages"].exists && (app.buttons["session-menu"].value as? String ?? "").contains("80%")
      case 7: return app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Working")).firstMatch.exists
      default: return requestDock.exists
      }
    }
    for index in [9, 8, 7, 1] {
      tap(drawerRow(id(index)))
      try await waitUntil(timeout: 10) { ready(index) }
      if index == 7 { try await Task.sleep(for: .seconds(3.5)) }
      try await openDrawer()
    }
    try await act("latency", ["rttMs": 1600, "jitterMs": 0])
    let timedStart = Int(Date().timeIntervalSince1970 * 1000)
    for round in 1...2 {
      for index in [9, 8, 7, 1] {
        let start = Date()
        tap(drawerRow(id(index)))
        // The drawer's display-link spring outlives XCTest's tap. Until it
        // closes, UIKit hides the entire session from accessibility. Wait
        // for that boundary, not for the chrome we're testing to arrive.
        try await waitUntil(timeout: 2) { self.button("Open sessions").exists }
        if !baseline {
          try await waitUntil(timeout: 0.4) { ready(index) }
        }
        let immediate = ready(index)
        let firstMs = Int(Date().timeIntervalSince(start) * 1000)
        capture("chrome-\(baseline ? "before" : "after")-\(round)-\(index)-first")
        if !baseline { XCTAssertTrue(immediate, "Known session chrome must precede revalidation") }
        try await waitUntil(timeout: 15) { ready(index) }
        let settledMs = Int(Date().timeIntervalSince(start) * 1000)
        let move = app.buttons["move-to-background"].exists
        if index == 7 { XCTAssertFalse(move, "Hidden while MoveToBackground.showsManualAction is off") }
        let report = "session=\(index) round=\(round) readyImmediate=\(immediate) firstMs=\(firstMs) settledMs=\(settledMs) move=\(move) title=\(title.label) titleFrame=\(title.frame)"
        let attachment = XCTAttachment(string: report)
        attachment.name = "chrome-measurement-\(round)-\(index)"
        attachment.lifetime = .keepAlways
        add(attachment)
        try await openDrawer()
      }
    }
    let evidence = try await fixture(path: "/lab/state")
    let attachment = XCTAttachment(data: evidence, uniformTypeIdentifier: "public.json")
    attachment.name = "chrome-marks"
    attachment.lifetime = .keepAlways
    add(attachment)
    if !baseline {
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: evidence) as? [String: Any])
      let marks = try XCTUnwrap(state["marks"] as? [[String: Any]])
        .filter { ($0["t"] as? Int ?? 0) >= timedStart }
      let expected = [9: ["background=true"], 8: ["context=true", "queued=1"],
                      7: ["working=true"], 1: ["requests=1"]]
      for index in [9, 8, 7, 1] {
        let sessionMarks = marks.filter { $0["sessionID"] as? String == id(index) }
        let taps = sessionMarks.filter { $0["name"] as? String == "session_tap" }
          .compactMap { $0["t"] as? Int }.sorted()
        let frames = sessionMarks.filter { ($0["name"] as? String ?? "").hasPrefix("session_chrome_first_frame:") }
          .sorted { ($0["t"] as? Int ?? 0) < ($1["t"] as? Int ?? 0) }
        XCTAssertEqual(taps.count, 2, "Both timed visits must open session \(index)")
        XCTAssertEqual(frames.count, 2, "Both timed visits must paint session \(index)")
        for (tap, frame) in zip(taps, frames) {
          let time = try XCTUnwrap(frame["t"] as? Int)
          let name = try XCTUnwrap(frame["name"] as? String)
          XCTAssertGreaterThanOrEqual(time, tap)
          XCTAssertLessThan(time - tap, 1600, "The first frame must precede the fixture's round trip")
          for field in expected[index]! {
            XCTAssertTrue(name.contains(field), "Session \(index) must seed \(field) in its first frame: \(name)")
          }
        }
      }
    }
  }

  /// The panel spans the composer's width (20 pt margins), not a menu's.
  private func assertFullWidth(_ panel: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    let screen = app.windows.firstMatch.frame
    XCTAssertEqual(panel.frame.minX, screen.minX + 20, accuracy: 2, file: file, line: line)
    XCTAssertEqual(panel.frame.maxX, screen.maxX - 20, accuracy: 2, file: file, line: line)
  }

  private func openShellOutput(_ shellID: String, capsule: XCUIElement) -> XCUIElement {
    tap(capsule)
    tap(app.buttons["background-shell-\(shellID)"])
    let output = app.textViews["shell-output-text"]
    XCTAssertTrue(output.waitForExistence(timeout: 5))
    return output
  }

  func testShellOutputTailsLiveAndStopsAfterConfirming() async throws {
    try await connectDrawer()
    _ = try await act("shell-start", ["sessionID": id(9), "text": "bun dev --port 3000", "bytes": 3_000])
    tap(drawerRow(id(9)))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 5))
    let output = openShellOutput("sh_gauntlet_1", capsule: capsule)
    let status = app.descendants(matching: .any)["shell-output-status"]
    XCTAssertTrue(status.label.hasPrefix("Running"), status.label)
    let first = (output.value as? String)?.count ?? 0
    XCTAssertGreaterThan(first, 2_000, "Opens on the capture's existing output")
    try await waitUntil(timeout: 5) { ((output.value as? String)?.count ?? 0) > first }
    XCTAssertGreaterThan(try app.inkFraction(in: output.frame), 0.01)
    capture("shell-output-running-\(appearance)")

    // Scrolling up stops following; the jump button returns to the tail.
    let jump = app.buttons["shell-output-scroll-to-latest"]
    XCTAssertFalse(jump.exists, "Follows the bottom while tailing")
    output.swipeDown(velocity: .slow)
    XCTAssertTrue(jump.waitForExistence(timeout: 3))
    tap(jump)
    try await waitUntil(timeout: 3) { !jump.exists }

    tap(app.buttons["shell-output-stop"])
    let confirm = app.buttons["shell-output-stop-confirm"].firstMatch
    XCTAssertTrue(confirm.waitForExistence(timeout: 3))
    capture("shell-output-stop-confirm-\(appearance)")
    tap(confirm)
    try await waitUntil(timeout: 5) { status.label.hasPrefix("Interrupted") }
    XCTAssertFalse(app.buttons["shell-output-stop"].exists)
    XCTAssertGreaterThan((output.value as? String)?.count ?? 0, first, "Output stays after stopping")
    let state = try JSONSerialization.jsonObject(with: try await fixture(path: "/lab/state")) as? [String: Any]
    let posts = state?["posts"] as? [[String: Any]] ?? []
    XCTAssertTrue(posts.contains { $0["method"] as? String == "DELETE" && $0["path"] as? String == "/api/shell/sh_gauntlet_1" })
    capture("shell-output-stopped-\(appearance)")
    tap(app.buttons["shell-output-close"])
    try await waitUntil(timeout: 5) { !capsule.exists }
  }

  func testShellOutputShowsTheExitStatus() async throws {
    try await connectDrawer()
    _ = try await act("shell-start", ["sessionID": id(9), "text": "bun test --watch"])
    tap(drawerRow(id(9)))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 5))
    let output = openShellOutput("sh_gauntlet_1", capsule: capsule)
    try await waitUntil(timeout: 5) { (output.value as? String ?? "").contains("Compiled") }
    _ = try await act("shell-end", ["sessionID": id(9), "exit": 1])
    let status = app.descendants(matching: .any)["shell-output-status"]
    try await waitUntil(timeout: 5) { status.label.hasPrefix("Exited with code 1") }
    XCTAssertTrue((output.value as? String ?? "").hasSuffix("Process exited with code 1\n"), "The last bytes arrive after the exit")
    XCTAssertFalse(app.buttons["shell-output-stop"].exists)
    capture("shell-output-exited-\(appearance)")
  }

  func testMoveToBackgroundIsNotOfferedForABlockingShell() async throws {
    try await connectDrawer()
    tap(drawerRow(id(9)))
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
    _ = try await act("shell-tool-start", ["sessionID": id(9), "text": "bun run build --watch"])
    try await Task.sleep(for: .seconds(4))
    XCTAssertFalse(app.descendants(matching: .any)["move-to-background"].exists, "Hidden: steering moves the work instead")
    XCTAssertFalse(app.buttons["background-activity"].exists, "Foreground work is not background work")
    capture("no-move-to-background-\(appearance)")
    _ = try await act("shell-end", ["sessionID": id(9)])
  }

  func testOpeningUnreadSessionClearsDrawerIndicatorWithoutFixtureAction() async throws {
    try await connectDrawer()
    let sessionID = id(8)
    XCTAssertTrue(drawerRow(sessionID).waitForExistence(timeout: 5))
    XCTAssertTrue(status(sessionID).contains("Unread"))

    tap(drawerRow(sessionID))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
    try await openDrawer()

    XCTAssertTrue(drawerRow(sessionID).waitForExistence(timeout: 3))
    XCTAssertFalse(status(sessionID).contains("Unread"))
  }

  func testDrawerReopensPromptlyWithOneHundredRows() async throws {
    try await connectDrawer()
    for index in 1...91 {
      try await act("create", ["title": "Scale session \(index)"])
    }
    let newest = drawerRow("ses_gauntlet_new_91")
    XCTAssertTrue(newest.waitForExistence(timeout: 5))
    tap(newest)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))

    let started = ContinuousClock.now
    tap(button("Open sessions"))
    try await waitUntil(timeout: 2) { newest.isHittable }
    XCTAssertLessThan(started.duration(to: .now), .seconds(2), "A hundred rows must keep drawer reopening prompt")
  }

  func testRunStartedWhileInsideAnotherSessionShowsOnReturn() async throws {
    try await connectDrawer()
    try await link("cellular")
    open(id(1))
    try await act("start", ["sessionID": id(2)])
    try await Task.sleep(for: .milliseconds(400))
    try await openDrawer()
    try await waitUntil(timeout: 1) { self.status(self.id(2)).contains("Working") }
    capture("gauntlet-back-running")
    try await act("end", ["sessionID": id(2)])
  }

  /// A run that starts while the snapshot request is already in flight must
  /// survive the snapshot landing: the event is newer than the read.
  func testSnapshotRefreshDoesNotEraseRunStartedMidFlight() async throws {
    try await connectDrawer()
    try await act("latency", ["rttMs": 200, "jitterMs": 0, "listExtraMs": 800])
    // session.created → app debounces 250ms → /api/session/active is read at
    // ~+450ms while the heavier session list lands at ~+1350ms.
    let snapshot = try await act("create")
    let created = try XCTUnwrap(
      ((try JSONSerialization.jsonObject(with: snapshot) as? [String: Any])?["sessions"] as? [[String: Any]])?
        .compactMap { $0["id"] as? String }
        .first { $0.hasPrefix("ses_gauntlet_new_") },
      "The fixture reports the session it created"
    )
    try await Task.sleep(for: .milliseconds(650))
    try await act("start", ["sessionID": id(4)])
    try await waitUntil(timeout: 1.5) { self.status(self.id(4)).contains("Working") }
    try await Task.sleep(for: .milliseconds(1500))
    XCTAssertTrue(status(id(4)).contains("Working"), "Snapshot applied after the run started must not erase it")
    XCTAssertTrue(drawerRow(created).waitForExistence(timeout: 5))
    try await act("end", ["sessionID": id(4)])
  }

  // MARK: Open latency

  func testOpenSessionsColdAndWarmAcrossLinks() async throws {
    try await connectDrawer()
    for (index, profile) in profiles.enumerated() {
      try await link(profile)
      for session in [id(index * 2 + 1), id(index * 2 + 2)] {
        open(session)
        if session == id(1) { capture("gauntlet-open-\(profile)") }
        try await openDrawer()
      }
      // Warm reopen: the transcript cache should render without a spinner.
      open(id(index * 2 + 1), timeout: 3)
      XCTAssertEqual(app.activityIndicators.count, 0)
      try await openDrawer()
    }
  }

  // MARK: Loading state

  func testAgentMarkdownImageOpensTheNativeViewer() async throws {
    try await connectDrawer()
    tap(drawerRow(id(9)))
    let image = app.buttons["Open Agent image preview"]
    XCTAssertTrue(image.waitForExistence(timeout: 10))
    capture("gauntlet-agent-image-inline")
    tap(image)
    let close = app.buttons["Close"]
    let viewerImage = app.images["Agent image preview"]
    XCTAssertTrue(viewerImage.waitForExistence(timeout: 5))
    capture("gauntlet-agent-image-viewer")
    viewerImage.tap()
    try await waitUntil(timeout: 3) { close.isHittable }
    close.tap()
    XCTAssertTrue(image.waitForExistence(timeout: 3))

    let code = text(containing: "struct TourBeat")
    for _ in 0..<6 where !code.isHittable { transcriptList.swipeUp() }
    XCTAssertTrue(code.isHittable)
    let menu = button("Open sessions")
    let restingX = menu.frame.minX
    // The accessibility frame belongs to the full wide Text and extends past
    // the viewport, so use visible screen coordinates at the code row's Y.
    let codeY = (code.frame.midY - app.frame.minY) / app.frame.height
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: codeY)).press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: codeY)),
      withVelocity: .slow,
      thenHoldForDuration: 0
    )
    XCTAssertEqual(menu.frame.minX, restingX, accuracy: 1)
    capture("gauntlet-code-scrolled-horizontally")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: codeY)).press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: codeY)),
      withVelocity: .slow,
      thenHoldForDuration: 0
    )
    XCTAssertEqual(menu.frame.minX, restingX, accuracy: 1, "Returning code to its leading edge must not open the drawer")
    XCTAssertFalse(drawerRow(id(9)).isHittable)
  }

  /// The drawer must open from a swipe while a slow uncached transcript is
  /// still loading, without adding a loading indicator to the transcript.
  func testDrawerOpensWhileTranscriptStillLoading() async throws {
    try await connectDrawer()
    try await act("latency", ["rttMs": 2500, "jitterMs": 0])
    // The oldest row (ses_01) is outside the newest-three prefetch window.
    tap(drawerRow(id(1)))
    XCTAssertEqual(app.activityIndicators.count, 0)
    XCTAssertFalse(app.buttons["request-load-error"].exists, "A deferred request load must not show a failure banner while it is in flight")
    capture("gauntlet-open-loading")
    app.swipeRight()
    XCTAssertTrue(drawerRow(id(1)).waitForExistence(timeout: 2), "Swipe must open the drawer while the transcript is still loading")
    try await waitUntil(timeout: 2) { self.drawerRow(self.id(1)).isHittable }
    capture("gauntlet-drawer-while-loading")
    tap(drawerRow(id(2)))
    try await act("latency", ["profile": "loopback"])
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
  }

  func testDrawerGestureArbitratesWithTranscriptScrolling() async throws {
    try await connectDrawer()
    open(id(1))
    let menu = button("Open sessions")
    let restingX = menu.frame.minX

    // This long vertical movement must be awarded to the transcript scroll,
    // without a simultaneous horizontal drawer translation.
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.72))
    start.press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.25)),
      withVelocity: .slow,
      thenHoldForDuration: 0.5
    )
    XCTAssertEqual(menu.frame.minX, restingX, accuracy: 1)
    capture("gauntlet-drawer-vertical-scroll-stays-closed")

    // The horizontal component wins despite a small vertical component.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.65)).press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.56)),
      withVelocity: .default,
      thenHoldForDuration: 0
    )
    try await waitUntil(timeout: 3) { self.drawerRow(self.id(1)).isHittable }
    capture("gauntlet-drawer-diagonal-horizontal-open")

    app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    XCTAssertTrue(menu.waitForExistence(timeout: 3))
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.55)).press(
      forDuration: 0.02,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.54)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    try await waitUntil(timeout: 3) { self.drawerRow(self.id(1)).isHittable }
    capture("gauntlet-drawer-short-flick-open")
  }

  /// Switching sessions lays the new session out while the drawer holds the
  /// card aside; once it closes, a sideways drag from + still belongs to the
  /// menu, and a drag elsewhere still opens the drawer.
  func testAttachmentButtonKeepsItsSidewaysDragAfterSwitchingSessions() async throws {
    try await connectDrawer()
    open(id(1))
    try await openDrawer()
    open(id(2))
    try await waitUntil(timeout: 3) { !self.drawerRow(self.id(1)).isHittable }
    try await dragSidewaysFromAttachmentButton()

    app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.6)).press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.56)),
      withVelocity: .default,
      thenHoldForDuration: 0
    )
    try await waitUntil(timeout: 3) { self.drawerRow(self.id(1)).isHittable }
  }

  private func dragSidewaysFromAttachmentButton() async throws {
    try await Task.sleep(for: .milliseconds(600))
    let plus = app.buttons["attachment-menu-button"]
    XCTAssertTrue(plus.waitForExistence(timeout: 5))
    let anchor = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: plus.frame.midX, dy: plus.frame.midY))
    anchor.press(forDuration: 0.05, thenDragTo: anchor.withOffset(CGVector(dx: 260, dy: 0)), withVelocity: 900, thenHoldForDuration: 0.2)
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertFalse(drawerRow(id(1)).isHittable, "A drag from + leaves the drawer closed")
    XCTAssertTrue(app.buttons["Photos"].isHittable, "It opened the menu instead")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
    try await waitUntil { !self.app.buttons["Photos"].exists }
  }

  /// The card behind the front Catch Up card is inert: where its + sits
  /// (under the front card's request dock), a swipe still moves the stack.
  func testCatchUpSwipeStartingWhereThePreviewsAttachmentButtonSits() async throws {
    try await connectDrawer()
    try await act("ask", ["sessionID": id(5)])
    let row = app.buttons["drawer-catch-up"]
    try await waitUntil(timeout: 5) { (row.value as? String)?.hasSuffix("sessions") == true }
    tap(row)
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 5))
    XCTAssertTrue(title.label.contains(Self.gauntletTitles[4]))
    let banner = requestDock
    XCTAssertTrue(banner.waitForExistence(timeout: 5))
    // The composer's row became the request's: its reason field and Deny.
    // (XCTest still lists the hidden +, kept for dictation's ×; the drag
    // below proves a touch there isn't the +'s.)
    XCTAssertTrue(app.buttons["request-deny"].waitForExistence(timeout: 3), "The waiting card shows its request dock, not a composer")
    XCTAssertTrue(requestBarField.exists)
    try await Task.sleep(for: .milliseconds(600))

    // The unread card behind has its composer, + at the dock's leading end.
    let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: banner.frame.minX + 28, dy: banner.frame.maxY - 28))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 300, dy: 4)), withVelocity: .fast, thenHoldForDuration: 0)
    try await waitUntil(timeout: 3) { !self.title.label.contains(Self.gauntletTitles[4]) }
  }

  func testExposedSessionCardClosesDrawerWithoutActivatingComposer() async throws {
    try await connectDrawer()
    open(id(1))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))

    try await openDrawer()
    let cover = app.buttons["Close session list"]
    XCTAssertTrue(cover.waitForExistence(timeout: 3))
    XCTAssertTrue(cover.isHittable)
    capture("gauntlet-drawer-dimmed-card-\(appearance)")

    // Tap near the composer to prove the cover consumes the touch instead of
    // focusing the text field underneath it.
    cover.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.9)).tap()
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 3))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    XCTAssertFalse(drawerRow(id(1)).isHittable)

    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Session content becomes interactive after closing")
  }

  func testDrawerBottomRowsClearFloatingControls() async throws {
    try await connectDrawer()
    let list = app.collectionViews.firstMatch
    for _ in 0..<4 { list.swipeUp() }
    let last = (1...8).reversed().map { drawerRow(id($0)) }.first { $0.exists }
    XCTAssertNotNil(last)
    guard let last else { return }
    XCTAssertLessThan(last.frame.maxY, button("New Session").frame.minY, "The final drawer row must clear the floating controls")
    capture("gauntlet-drawer-bottom-clear")
  }

  func testClosedDrawerKeyboardHasNoBleedOrComposerGap() async throws {
    try await connectDrawer()
    open(id(2))
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    XCTAssertFalse(app.buttons["request-load-error"].exists)
    capture("gauntlet-closed-drawer-keyboard-\(appearance)")
  }

  // MARK: Send

  func testSendShowsBubbleImmediatelyAndReplyArrivesOnce() async throws {
    try await connectDrawer()
    try await link("cellular")
    try await act("reply-delay", ["ms": 1200])
    open(id(6))
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Ping from the gauntlet")
    tap(app.buttons["Send message"])
    try await waitUntil(timeout: 0.8) { self.app.staticTexts["Ping from the gauntlet"].exists }
    XCTAssertTrue(text(containing: "Reply to: Ping from the gauntlet").waitForExistence(timeout: 8))
    XCTAssertEqual(app.staticTexts.matching(identifier: "Ping from the gauntlet").count, 1, "Optimistic bubble must be retired by the server copy")
    capture("gauntlet-send-reply")
  }

  // MARK: New session

  func testNewSessionCardConfiguresFolderAndModelThenSends() async throws {
    try await connectDrawer()
    try await link("tailscale")
    tap(button("New Session"))
    let api = app.buttons["Gauntlet api"]
    XCTAssertTrue(api.waitForExistence(timeout: 5), "A new session lists its recent projects above the composer")
    XCTAssertTrue(app.buttons["All Projects"].exists)
    XCTAssertFalse(app.staticTexts["No messages yet"].exists)
    capture("gauntlet-new-session-card")

    tap(api)
    try await waitUntil(timeout: 5) { api.isSelected }
    // The model is in the composer, which shows its control row on a draft.
    tap(app.buttons["Choose model"])
    XCTAssertTrue(app.descendants(matching: .any)["model-list"].waitForExistence(timeout: 5))
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: 120)).tap()
    let message = answerField(named: "Message")
    tap(message)
    try await waitUntil(timeout: 3) { let all = self.app.buttons["All Projects"]; return !(all.exists && all.isHittable) }
    XCTAssertTrue(api.exists && api.isSelected)
    message.typeText("First message")
    tap(app.buttons["Send message"])
    XCTAssertTrue(app.staticTexts["First message"].waitForExistence(timeout: 3))
    XCTAssertTrue(text(containing: "Reply to: First message").waitForExistence(timeout: 10))
    XCTAssertFalse(api.exists, "The recent projects belong to the draft only")
    XCTAssertFalse(app.buttons["All Projects"].exists)
    capture("gauntlet-new-session-sent")
  }

  // MARK: Transcript layout

  func testConsecutiveUserBubblesCluster() async throws {
    try await connectDrawer()
    tap(drawerRow(id(1)))
    let first = app.staticTexts["Keep the earlier messages readable."]
    let second = app.staticTexts["And leave the composer accessible."]
    XCTAssertTrue(second.waitForExistence(timeout: 10))
    // The trailing-fraction bubble layout exposes the padded bubble frame to
    // accessibility, so this is the actual visual gap: a run of user
    // messages stacks `UserMessageRun.spacing` (4 pt) apart (D-44).
    let gap = second.frame.minY - first.frame.maxY
    XCTAssertEqual(gap, 4, accuracy: 1, "Consecutive user bubbles stack as one run")
    capture("gauntlet-user-cluster")
  }

  // MARK: Composer

  func testAttachmentMenuAndSecondaryMic() async throws {
    try await connectDrawer()
    tap(drawerRow(id(2)))
    let message = answerField(named: "Message")
    tap(message)
    tap(app.buttons["Add attachment"])
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["Files"].exists)
    XCTAssertTrue(app.keyboards.firstMatch.exists, "Opening the menu keeps the keyboard (OC-310)")
    capture("gauntlet-attachment-menu")
    tap(app.buttons["Photos"])
    XCTAssertTrue(app.buttons["plus-photo-back"].waitForExistence(timeout: 5))
    capture("gauntlet-inline-photo-picker")
    tap(app.buttons["Back"])
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Back"].exists)
    // Outside the menu closes it and returns to the field it came from.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Closing the menu returns focus")
    XCTAssertFalse(app.buttons["Photos"].isHittable)

    // Typed text turns the trailing control into Send; dictation moves beside it.
    message.typeText("Dictate after this")
    XCTAssertTrue(app.buttons["Send message"].waitForExistence(timeout: 3))
    XCTAssertTrue(app.buttons["Dictate message"].exists, "Mic should stay available once Send takes the trailing slot")
    capture("gauntlet-composer-send-and-mic")
  }

  /// Picks attach as they're tapped; deselecting removes the attachment,
  /// and removing the attachment deselects the photo.
  func testInlinePhotoPickerAttachesAndDeselects() async throws {
    try await connectDrawer()
    tap(drawerRow(id(2)))
    let message = answerField(named: "Message")
    tap(message)
    openInlinePhotoPicker()
    XCTAssertTrue(app.keyboards.firstMatch.exists, "Photos keep the keyboard")

    tapPickerItem(1)
    let first = app.descendants(matching: .any)["pending-attachment-0"]
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    try await waitUntil { self.selectedPickerItemCount == 1 }
    tapPickerItem(2)
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-1"].waitForExistence(timeout: 8))
    XCTAssertTrue(inlinePhotoPicker.isHittable, "The picker stays open for more picks")
    capture("gauntlet-inline-photo-picker-picked")

    // Deselecting in the picker removes its attachment.
    tapPickerItem(2)
    try await waitUntil { !self.app.descendants(matching: .any)["pending-attachment-1"].exists }

    // Removing the chip deselects the photo.
    tap(app.buttons["Remove image attachment 1"])
    try await waitUntil { !first.exists && self.selectedPickerItemCount == 0 }

    // Outside the card closes it and the field takes focus back.
    tapPickerItem(4)
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 6, dy: inlinePhotoPicker.frame.midY)).tap()  // beside the tall card
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "The message field regains focus")
    XCTAssertFalse(inlinePhotoPicker.exists)
    XCTAssertTrue(first.exists)
    capture("gauntlet-inline-photo-attached")
  }

  // MARK: Showcase

  /// Capture-only review evidence for Pinned and Recents. Xcode exposes
  /// `TEST_RUNNER_GAUNTLET_SHOWCASE` here as `GAUNTLET_SHOWCASE`.
  func testCaptureDrawerShowcase() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["GAUNTLET_SHOWCASE"] == "1")
    try await connectDrawer()
    for index in [2, 4] {
      // Pins persist on the simulator between runs; do not open and dismiss a
      // context menu for an already-pinned row (that makes XCTest wait for a
      // context-menu animation that no longer has any work to do).
      if !status(id(index)).contains("Pinned") {
        drawerRow(id(index)).press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 2))
        tap(app.buttons["Pin"])
      }
    }
    XCTAssertTrue(app.staticTexts["Pinned"].exists)
    XCTAssertTrue(app.staticTexts["Recents"].exists)
    capture("drawer-pinned-recents-search-\(appearance)")

    let settings = button("Settings")
    XCTAssertTrue(settings.waitForExistence(timeout: 3))
    settings.tapDrawn()
    XCTAssertTrue(app.descendants(matching: .any)["connection-card"].waitForExistence(timeout: 3))
    capture("settings-\(appearance)")
    tap(settingsBackButton)
  }
}
