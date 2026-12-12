import Foundation
import XCTest

/// Settings over a live session, against `scripts/session-lab.py`: opening
/// and closing it leaves the session's lifecycle alone (no call restart, no
/// refresh), VoiceOver's escape goes back one level at a time, a refused
/// password offers Edit Server…, and a switch from the server page plays out
/// on the connection card.
@MainActor
final class SettingsLifecycleTests: SessionLabUITestCase {
  private var settingsBar: XCUIElement { app.navigationBars["Settings"] }
  private var card: XCUIElement { app.descendants(matching: .any)["connection-card"] }
  private var cardStatus: String { card.value as? String ?? "" }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    return environment
  }

  private func startLab(_ arguments: [String] = [], environment extra: [String: String] = [:]) async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: arguments, environment: launchEnvironment.merging(extra) { $1 }
    )
  }

  /// How many marks named `name` the app has posted since the checkpoint.
  private func marks(_ name: String) async throws -> Int {
    let marks = try await fetchLabState()["windowMarks"] as? [[String: Any]] ?? []
    return marks.filter { $0["name"] as? String == name }.count
  }

  private func messageReads() async throws -> Int {
    let reads = try await fetchLabState()["reads"] as? [String: Any] ?? [:]
    return reads["/api/session/ses_approval_root/message"] as? Int ?? 0
  }

  private func openSettings() async throws {
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
  }

  private func edgeSwipeBack() {
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.55))
      .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.55)))
  }

  func testSettingsHierarchyInBothAppearances() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(interfaceStyleArguments(appearance) + ["-voice-call-uploads", "<true/>", "-tuning-enabled", "NO"])
      try await openSettings()
      capture("settings-root-\(appearance)")

      tap(app.buttons["settings-sessions"])
      XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.switches["settings-return-key-sends"].waitForExistence(timeout: 3))
      XCTAssertFalse(app.switches["settings-new-messages-divider"].exists, "The divider is always on")
      capture("settings-sessions-\(appearance)")
      tap(app.navigationBars["Sessions"].buttons.firstMatch)

      tap(button("Notifications"))
      XCTAssertTrue(app.navigationBars["Notifications"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.descendants(matching: .any)["experimental-in-app-notices"].waitForExistence(timeout: 3))
      tap(app.navigationBars["Notifications"].buttons.firstMatch)

      tap(app.buttons["settings-voice"])
      XCTAssertTrue(app.navigationBars["Voice"].waitForExistence(timeout: 5))
      let historyRow = app.buttons["diagnostics-history"]
      for _ in 0..<3 where !historyRow.isHittable { app.swipeUp() }
      tap(historyRow)
      let history = app.navigationBars["History"]
      XCTAssertTrue(history.waitForExistence(timeout: 5))
      tap(app.buttons["diagnostics-history-options"])
      XCTAssertTrue(app.buttons["Open on the Web"].waitForExistence(timeout: 3))
      XCTAssertTrue(app.buttons["Share Link"].exists)
      capture("settings-history-\(appearance)")
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6)).tap()
      tap(history.buttons.firstMatch)
      tap(app.navigationBars["Voice"].buttons.firstMatch)

      XCTAssertFalse(app.buttons["settings-advanced"].exists, "Advanced split into Experimental and Developer")
      tap(app.buttons["settings-experimental"])
      XCTAssertTrue(app.navigationBars["Experimental"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.switches["experimental-all"].exists, "All Experiments leads")
      XCTAssertFalse(app.switches["experimental-living-orb"].exists, "Living Orb is always on")
      XCTAssertFalse(app.buttons["experimental-call-style"].exists, "Call Style and Call Tray are gone")
      XCTAssertFalse(app.switches["experimental-call-tray"].exists)
      XCTAssertFalse(app.switches["experimental-one-picker"].exists, "One Picker is the model picker")
      XCTAssertFalse(app.buttons["experimental-model-picker"].exists, "Sheet and Grow from Composer are gone")
      XCTAssertFalse(app.switches["experimental-composer-autocomplete"].exists, "Autocomplete is always on")
      XCTAssertFalse(app.switches["experimental-project-icons"].exists, "Project Icons are always on")
      XCTAssertFalse(app.switches["experimental-welcome-preview"].exists, "Welcome Preview is in Playgrounds")
      XCTAssertFalse(app.switches["experimental-transcript-drag"].exists, "Drag from Transcript graduated")
      XCTAssertFalse(app.switches["experimental-new-messages-divider"].exists, "The divider is always on")
      XCTAssertFalse(app.switches["experimental-image-link-previews"].exists, "Image Link Previews are always on")
      XCTAssertFalse(app.switches["experimental-open-links-from-calls"].exists, "Open Links from Calls is always on")
      XCTAssertFalse(app.switches["experimental-audio-in-calls"].exists, "Audio in Calls is always on")
      XCTAssertFalse(app.switches["experimental-server-details"].exists, "Server Details is in Developer")
      XCTAssertFalse(app.switches["experimental-server-voice"].exists, "Calls through a server ship for everyone")
      capture("settings-experimental-\(appearance)")
      XCTAssertFalse(app.switches["experimental-edit-messages"].exists, "Edit Messages graduated")
      XCTAssertFalse(app.buttons["experimental-more"].exists, "Every group is open")
      let browser = app.switches["experimental-in-app-browser"]
      for _ in 0..<3 where !browser.isHittable { app.swipeUp() }
      XCTAssertTrue(browser.waitForExistence(timeout: 3))
      XCTAssertFalse(app.switches["experimental-warm-dictation-audio"].exists, "Smart Dictation Audio replaced it")
      XCTAssertFalse(app.switches["experimental-open-links-in-apps"].exists)
      XCTAssertFalse(app.switches["experimental-link-icons"].exists)
      XCTAssertFalse(app.switches["experimental-launch-bloom"].exists)
      XCTAssertFalse(app.switches["experimental-merged-server-sessions"].exists)
      XCTAssertFalse(app.switches["experimental-match-dictation-audio-format"].exists)
      XCTAssertFalse(app.buttons["settings-developer"].exists, "Developer tools live on their own page")
      capture("settings-experimental-\(appearance)")
      tap(app.navigationBars["Experimental"].buttons.firstMatch)
      XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))

      let developer = app.buttons["settings-developer"]
      for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
      tap(developer)
      XCTAssertTrue(app.navigationBars["Developer"].waitForExistence(timeout: 5))
      let recording = app.switches["Record diagnostics"]
      XCTAssertTrue(recording.waitForExistence(timeout: 5))
      XCTAssertFalse(recording.isEnabled, "Developer Mode keeps recording on")
      let demo = app.switches["diagnostics-demo"]
      for _ in 0..<3 where !demo.isHittable { app.swipeUp() }
      XCTAssertTrue(demo.exists)
      XCTAssertEqual(demo.value as? String, "0")
      XCTAssertTrue(app.descendants(matching: .any)["tuning-mac-status"].waitForExistence(timeout: 3))
      let pair = app.buttons["tuning-pair"]
      for _ in 0..<3 where !pair.exists { app.swipeUp() }
      XCTAssertTrue(pair.exists)
      let playgrounds = app.buttons["experimental-playgrounds"]
      for _ in 0..<3 where !playgrounds.isHittable { app.swipeUp() }
      XCTAssertTrue(playgrounds.exists)
      capture("settings-developer-\(appearance)")

      tap(playgrounds)
      XCTAssertTrue(app.buttons["tuning-open-transcript-playground"].waitForExistence(timeout: 3))
      XCTAssertTrue(app.buttons["tuning-open-sessionList-playground"].exists)
      XCTAssertTrue(app.buttons["tuning-open-composer-playground"].exists)
      XCTAssertTrue(app.buttons["experimental-open-onboarding-playground"].exists)
      tap(app.navigationBars["Playgrounds"].buttons.firstMatch)
    }
  }

  func testSettingsPreservesDeveloperModeAccessGates() async throws {
    try await startLab(["-voice-call-uploads", "<false/>", "-tuning-as-release", "YES", "-tuning-enabled", "NO"])
    try await openSettings()

    tap(app.buttons["settings-voice"])
    XCTAssertTrue(app.navigationBars["Voice"].waitForExistence(timeout: 5))
    let historyRow = app.buttons["diagnostics-history"]
    for _ in 0..<3 where !historyRow.isHittable { app.swipeUp() }
    tap(historyRow)
    XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 3))
    // Earlier call tests can leave local history: its delete action is still
    // available without granting access to uploaded history.
    if app.buttons["diagnostics-history-options"].exists {
      tap(app.buttons["diagnostics-history-options"])
      XCTAssertFalse(app.buttons["Open on the Web"].exists, "No uploaded history link without consent")
      XCTAssertFalse(app.buttons["Share Link"].exists)
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6)).tap()
    }
    tap(app.navigationBars["History"].buttons.firstMatch)
    tap(app.navigationBars["Voice"].buttons.firstMatch)

    let developerRow = app.buttons["settings-developer"]
    for _ in 0..<3 where !developerRow.isHittable { app.swipeUp() }
    tap(developerRow)
    XCTAssertTrue(app.navigationBars["Developer"].waitForExistence(timeout: 5))
    let recording = app.switches["Record diagnostics"]
    XCTAssertTrue(recording.waitForExistence(timeout: 5) && recording.isEnabled)
    XCTAssertFalse(app.buttons["tuning-pair"].exists)
    XCTAssertFalse(app.buttons["experimental-playgrounds"].exists)
    XCTAssertFalse(app.switches["diagnostics-motion-watch"].exists)
    XCTAssertFalse(app.switches["diagnostics-demo"].exists)

    let developer = app.switches["Developer Mode"]
    try await waitUntilStill([app.navigationBars["Developer"], developer])
    // XCTest's Switch is the full Form row; hit the actual trailing switch.
    developer.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    try await waitUntil { developer.value as? String == "1" && !recording.isEnabled }
    let playgrounds = app.buttons["experimental-playgrounds"]
    for _ in 0..<3 where !playgrounds.isHittable { app.swipeUp() }
    XCTAssertTrue(playgrounds.exists, "Developer Mode unlocks tuning, playgrounds, and recording tools")
    let demo = app.switches["diagnostics-demo"]
    for _ in 0..<3 where !demo.isHittable { app.swipeUp() }
    XCTAssertTrue(demo.exists)
  }

  func testExperimentalHasOnlyTuningForHeaderStyles() async throws {
    try await startLab(interfaceStyleArguments("dark") + [
      "-voice-call-uploads", "<true/>", "-tuning-enabled", "NO",
      "-session-header-preset", "G",
    ])
    try await openSettings()
    tap(app.buttons["settings-experimental"])
    XCTAssertTrue(app.navigationBars["Experimental"].waitForExistence(timeout: 5))
    for _ in 0..<4 { app.swipeUp() }
    XCTAssertFalse(app.staticTexts["Header Style"].exists)
    XCTAssertFalse(app.staticTexts["Appearance"].exists)
    XCTAssertFalse(app.switches["Force App Blur"].exists)
    tap(app.navigationBars["Experimental"].buttons.firstMatch)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    let developer = app.buttons["settings-developer"]
    for _ in 0..<4 where !developer.isHittable { app.swipeUp() }
    tap(developer)
    XCTAssertTrue(app.navigationBars["Developer"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.switches["Force App Blur"].exists)
    XCTAssertTrue(app.descendants(matching: .any)["tuning-mac-status"].waitForExistence(timeout: 3))
    capture("experimental-without-header-style")
  }

  private func postEscape() {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName("ai.opencode.lab.settings-escape" as CFString), nil, nil, true
    )
  }

  private func waitForCard(_ prefix: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if cardStatus.hasPrefix(prefix) { return }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTFail("The card never read \(prefix); it reads “\(cardStatus)”", file: file, line: line)
  }

  /// Settings pushed and popped (Back, then the swipe) over a live call: the
  /// call keeps running and is never started again.
  func testALiveCallSurvivesSettings() async throws {
    try await startLab(interfaceStyleArguments("dark"))
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(3))
    let starts = try await marks("voice_call_start")
    XCTAssertEqual(starts, 1)

    try await openSettings()
    capture("settings-over-call")
    tap(settingsBackButton)
    try await waitUntil { !self.settingsBar.exists }
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    edgeSwipeBack()
    try await waitUntil { !self.settingsBar.exists }
    try await Task.sleep(for: .seconds(2))

    let after = try await marks("voice_call_start")
    XCTAssertEqual(after, starts, "Closing Settings must not start the call again")
    // Back on the session (the open drawer keeps it out of accessibility).
    tap(drawerRow("ses_approval_root"))
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5), "The call is still live")
    endVoiceCall()
  }

  /// A failed call's fix opens Settings › Voice › Voice Provider; Back
  /// through Settings returns to the failure, not a second attempt.
  func testFailureFixThenBackDoesNotRetryTheCall() async throws {
    try await startLab(interfaceStyleArguments("dark"), environment: ["OPENCODE_LAB_VOICE_FAIL": "The lab refused the call"])
    startCallFromDrawer()
    let fix = app.buttons["voice-failure-fix"]
    XCTAssertTrue(fix.waitForExistence(timeout: 8))
    XCTAssertEqual(fix.label, "Choose Provider")
    let starts = try await marks("voice_call_start")
    XCTAssertEqual(starts, 1)
    tap(fix)
    let providerBar = app.navigationBars["Voice Provider"]
    XCTAssertTrue(providerBar.waitForExistence(timeout: 5), "Choose Provider opens Settings › Voice › Voice Provider")
    try await Task.sleep(for: .milliseconds(700))
    tap(providerBar.buttons.firstMatch)
    let voiceBar = app.navigationBars["Voice"]
    XCTAssertTrue(voiceBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    tap(voiceBar.buttons.firstMatch)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    tap(settingsBackButton)
    try await waitUntil { !self.settingsBar.exists }
    try await Task.sleep(for: .seconds(2))
    let after = try await marks("voice_call_start")
    XCTAssertEqual(after, starts, "Back from Settings must not try the call again")
    XCTAssertTrue(fix.exists, "The failure stays until it's closed")
  }

  /// The session behind the drawer isn't refreshed by Settings opening and
  /// closing over it.
  func testSettingsDoesNotRefreshTheSessionBehindIt() async throws {
    try await startLab()
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await openDrawer()
    try await Task.sleep(for: .seconds(2))
    let tasks = try await marks("session_task_started")
    let reads = try await messageReads()
    for _ in 0..<2 {
      tap(button("Settings"))
      XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(700))
      tap(settingsBackButton)
      try await waitUntil { !self.settingsBar.exists }
    }
    try await Task.sleep(for: .seconds(2))
    let tasksAfter = try await marks("session_task_started")
    let readsAfter = try await messageReads()
    XCTAssertEqual(tasksAfter, tasks, "The session's task doesn't run again")
    XCTAssertEqual(readsAfter, reads, "Its messages aren't read again")
  }

  /// VoiceOver's escape on a pushed page goes back to Settings; only escape
  /// at the root closes it. With and without Reduce Motion.
  func testEscapeGoesBackOneLevel() async throws {
    for reduceMotion in [false, true] {
      try await startLab(reduceMotion ? ["-lab-reduce-motion", "YES"] : [])
      try await openSettings()
      tap(app.buttons["settings-experimental"])
      let advanced = app.navigationBars["Experimental"]
      XCTAssertTrue(advanced.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(600))
      postEscape()
      try await waitUntil { !advanced.exists }
      try await Task.sleep(for: .milliseconds(600))
      XCTAssertTrue(settingsBar.exists, "Escape on a page goes back to Settings (reduce motion: \(reduceMotion))")
      postEscape()
      try await waitUntil { !self.settingsBar.exists }
    }
  }

  /// A refused password reads Sign-in failed on the card, which offers Edit
  /// Server… (never a Retry that can't help), and that opens the form.
  func testARefusedPasswordOffersEditServer() async throws {
    try await startLab(interfaceStyleArguments("dark"))
    try await openSettings()
    try await waitForCard("Connected")
    _ = try await fixture(path: "/lab/auth", body: ["reject": true])
    try await waitForCard("Sign-in failed", timeout: 20)
    XCTAssertTrue(cardStatus.contains("HTTP 401"), cardStatus)
    let edit = app.buttons["connection-card-edit-server"]
    XCTAssertTrue(edit.waitForExistence(timeout: 3) && edit.isHittable)
    XCTAssertFalse(app.buttons["connection-card-retry"].exists, "No Retry: the same password can't succeed")
    try await Task.sleep(for: .seconds(1))
    capture("connection-card-sign-in-failed-dark")
    tap(card)
    XCTAssertTrue(app.buttons["server-page-edit-server"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Retry"].exists)
    tap(app.navigationBars.firstMatch.buttons.firstMatch)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    tap(edit)
    XCTAssertTrue(app.navigationBars["Edit Server"].waitForExistence(timeout: 5), "Edit Server… opens the form")
    _ = try await fixture(path: "/lab/auth", body: ["reject": false])
  }

  /// Switching from the server page stays in Settings: the card reads
  /// Switching, then the new server's first beat names it, Connected.
  func testSwitchingFromTheServerPagePlaysOnTheCard() async throws {
    let other = serverURL.replacingOccurrences(of: "127.0.0.1", with: "localhost")
    try await startLab(interfaceStyleArguments("dark"), environment: ["OPENCODE_LAB_EXTRA_SERVERS": other])
    try await openSettings()
    try await waitForCard("Connected")
    let before = card.label
    XCTAssertEqual(before, "Server 1")
    tap(card)
    // The Servers section names rows by friendly name: localhost reads Localhost.
    let row = app.buttons["settings-server-Localhost"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    // A slow link, so the switch is long enough to read.
    _ = try await fixture(path: "/lab/latency", body: ["ms": 700])
    tap(row)
    try await waitForCard("Switching", timeout: 5)
    XCTAssertTrue(settingsBar.exists, "Settings stays open for the switch")
    capture("connection-card-switching-dark")
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await waitForCard("Connected", timeout: 15)
    XCTAssertEqual(card.label, "Localhost", "The card names the new server: \(card.label)")
    XCTAssertTrue(settingsBar.exists, "Settings is still open on the new server")
    try await Task.sleep(for: .seconds(1))
    capture("connection-card-switched-dark")
  }
}

@MainActor
final class ReportProblemLabTests: SessionLabUITestCase {
  private var title: XCUIElement { app.buttons["session-title"] }
  private var menu: XCUIElement { app.buttons["session-menu"] }

  private func startSession(developerMode: Bool, tuning: Bool = false) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "complete")
    launch(
      arguments: interfaceStyleArguments("dark") + ["-voice-call-uploads", developerMode ? "<true/>" : "<false/>"]
        + (tuning ? [] : ["-tuning-enabled", "NO"])
    )
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    XCTAssertTrue(menu.waitForExistence(timeout: 10))
  }

  func testReportProblemMenuItemRequiresDeveloperMode() async throws {
    try await startSession(developerMode: false)
    tap(menu)
    XCTAssertTrue(app.buttons["Session Info"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Report a Problem"].exists, "Report a Problem is hidden when Developer Mode is off")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6)).tap()

    try await startSession(developerMode: true)
    tap(menu)
    let reportItem = app.buttons["Report a Problem"]
    XCTAssertTrue(reportItem.waitForExistence(timeout: 5), "Report a Problem is visible when Developer Mode is on")
    tap(reportItem)

    let sheet = app.descendants(matching: .any)["problem-report-sheet"]
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    XCTAssertTrue(app.textViews["problem-report-note"].exists || app.textFields["problem-report-note"].exists)
    let screenshotToggle = app.switches["problem-report-include-screenshot"]
    XCTAssertTrue(screenshotToggle.exists)
    XCTAssertEqual(screenshotToggle.value as? String, "0")
    let summary = app.staticTexts["problem-report-summary"]
    XCTAssertTrue(summary.exists)
    XCTAssertEqual(summary.label, "App logs from the last 10 minutes, this session’s ID, app version and device model")
    XCTAssertTrue(app.buttons["problem-report-send"].exists)
    capture("report-problem-sheet-dark")
    tap(app.buttons["problem-report-cancel"])
    try await waitUntil { !sheet.exists }
  }

  /// The report also goes into the session as a queued message. Uploads to the
  /// real log server under the simulator's own owner key. Runs on a build
  /// without it too, for `scripts/lab-compare.sh`.
  func testASentReportReachesTheSession() async throws {
    try await startSession(developerMode: true, tuning: true)
    let reportItem = app.buttons["Report a Problem"]
    try await waitUntilStill([menu], timeout: 2)
    tap(menu)
    if !reportItem.waitForExistence(timeout: 3) {
      // On some simulators the menu's first tap after launch opens nothing;
      // it opens once the session sheet has been up.
      tap(title)
      let sessionSheet = app.descendants(matching: .any)["session-sheet"]
      XCTAssertTrue(sessionSheet.waitForExistence(timeout: 5))
      sessionSheet.swipeDown(velocity: .fast)
      app.swipeDown(velocity: .fast)
      try await waitUntil { !sessionSheet.exists }
      tap(menu)
    }
    XCTAssertTrue(reportItem.waitForExistence(timeout: 5))
    tap(reportItem)
    let sheet = app.descendants(matching: .any)["problem-report-sheet"]
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    let note = app.textViews["problem-report-note"].exists ? app.textViews["problem-report-note"] : app.textFields["problem-report-note"]
    tap(note)
    note.typeText("Composer jumped after sending")
    // No streamed reply, so the report's row stays the newest.
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 60_000])
    try await markSyncPoint()
    tap(app.buttons["problem-report-send"])

    let settled = app.descendants(matching: .any)["problem-report-sent"]
    let failed = app.descendants(matching: .any)["problem-report-error"]
    try await waitUntil(timeout: 45) { settled.exists || failed.exists }
    var report: String?
    var labState: [String: Any] = [:]
    if !LabCompare.isRecording {
      let deadline = Date().addingTimeInterval(30)
      while report == nil, Date() < deadline {
        let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
        labState = state ?? [:]
        let texts = (state?["promptPosts"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        report = texts.last { $0.hasPrefix("[problem report ") }
        if report == nil { try await Task.sleep(for: .milliseconds(250)) }
      }
      try await Task.sleep(for: .milliseconds(800))
    } else {
      try await Task.sleep(for: .seconds(1))
    }
    capture("report-problem-sent-to-session-dark")
    try await markSyncPoint()
    tap(app.buttons["problem-report-cancel"])
    try await waitUntil { !sheet.exists }
    // Down to the report's row at the end of the session.
    let latest = app.buttons["scroll-to-latest"]
    if latest.waitForExistence(timeout: 2), latest.isHittable { latest.tap() }
    // The queued message carries the report as a file chip.
    let chip = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "report-", "Open report-")).firstMatch
    let chipShown = chip.waitForExistence(timeout: 10)
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
    capture("report-problem-in-session-dark")
    guard !LabCompare.isRecording else { return }

    let sent = try XCTUnwrap(report, "The report reached the session")
    XCTAssertTrue(sent.contains("> Composer jumped after sending"))
    XCTAssertTrue(sent.contains("Trace (") || sent.contains("The trace upload failed"))
    // Short text; the full report is a file on the server's disk the agent reads with its tools.
    XCTAssertFalse(sent.contains("Recent timeline:"))
    XCTAssertTrue(sent.contains("read it with your file tools"))
    let reference = try XCTUnwrap(sent.split(separator: "\n").last.map(String.init))
    XCTAssertTrue(reference.hasPrefix("Attached file: `") && reference.hasSuffix(".md`"), reference)
    let uploads = labState["uploads"] as? [[String: Any]] ?? []
    XCTAssertTrue(uploads.contains { ($0["path"] as? String)?.contains("/uploads/") == true && ($0["path"] as? String)?.hasSuffix(".md") == true }, "\(uploads)")
    XCTAssertTrue(chipShown, "The session shows the report's file chip")
  }

  func testTeamFeedbackInviteTutorialAndDeveloperSettings() async throws {
    continueAfterFailure = false
    let inviteURL = "opencode://team/join?member=alex&name=Alex&t=pbcap_testtoken123456"

    // 1. Not Now leaves Developer Mode and enrollment untouched.
    app.terminate()
    try await reset(mode: "complete")
    launch(
      arguments: interfaceStyleArguments("dark") + [
        "-voice-call-uploads", "<false/>",
        "-tuning-enabled", "NO",
        "-lab-team-feedback-reset",
        "-lab-team-invite", inviteURL,
      ]
    )
    let sheet = app.descendants(matching: .any)["team-feedback-sheet"]
    XCTAssertTrue(sheet.waitForExistence(timeout: 20))
    XCTAssertTrue(app.descendants(matching: .any)["team-feedback-invite-member"].exists)
    XCTAssertTrue(app.descendants(matching: .any)["team-feedback-invite-collected"].exists)
    let inviteDestination = app.descendants(matching: .any)["team-feedback-invite-destination"]
    XCTAssertTrue(inviteDestination.exists)
    XCTAssertTrue(inviteDestination.label.contains("problems.kitlangton.com"), inviteDestination.label)
    tap(app.buttons["team-feedback-not-now"])
    try await waitUntil { !sheet.exists }

    // 2. Accept enrolls, turns on Developer Mode, walks the 3-step tutorial on the test lane,
    // and exposes status, Replay Tutorial, and Leave Team Feedback in Settings › Advanced › Developer.
    for appearance in ["dark", "light"] {
      app.terminate()
      try await reset(mode: "complete")
      launch(
        arguments: interfaceStyleArguments(appearance) + [
          "-voice-call-uploads", "<false/>",
          "-tuning-enabled", "NO",
          "-lab-team-feedback-reset",
          "-lab-team-invite", inviteURL,
        ]
      )
      XCTAssertTrue(sheet.waitForExistence(timeout: 20))
      XCTAssertTrue(app.buttons["team-feedback-accept"].waitForExistence(timeout: 5))
      capture("team-feedback-invite-\(appearance)")

      tap(app.buttons["team-feedback-accept"])
      let startPractice = app.buttons["team-feedback-practice-start"]
      XCTAssertTrue(startPractice.waitForExistence(timeout: 5))
      XCTAssertTrue(app.descendants(matching: .any)["team-feedback-step-1"].exists)
      XCTAssertTrue(app.descendants(matching: .any)["team-feedback-step-2"].exists)
      XCTAssertTrue(app.descendants(matching: .any)["team-feedback-step-3"].exists)
      capture("team-feedback-tutorial-step1-\(appearance)")

      tap(startPractice)
      let tapTarget = app.buttons["team-feedback-practice-tap-target"]
      XCTAssertTrue(tapTarget.waitForExistence(timeout: 5))
      tap(tapTarget)
      capture("team-feedback-tutorial-step2-\(appearance)")

      tap(app.buttons["team-feedback-step-next"])
      let sendPractice = app.buttons["team-feedback-practice-send"]
      XCTAssertTrue(sendPractice.waitForExistence(timeout: 5))
      tap(sendPractice)

      let practiceSent = app.descendants(matching: .any)["team-feedback-practice-sent"]
      XCTAssertTrue(practiceSent.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(350))
      capture("team-feedback-tutorial-sent-\(appearance)")

      tap(app.buttons["team-feedback-got-it"])
      try await waitUntil { !sheet.exists }

      try await openDrawer()
      tap(button("Settings"))
      XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
      let developer = app.buttons["settings-developer"]
      for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
      tap(developer)
      XCTAssertTrue(app.navigationBars["Developer"].waitForExistence(timeout: 5))

      let status = app.descendants(matching: .any)["team-feedback-status"]
      for _ in 0..<3 where !status.exists { app.swipeUp() }
      XCTAssertTrue(status.waitForExistence(timeout: 5))
      XCTAssertTrue(status.label.contains("Enrolled as Alex") || (status.value as? String)?.contains("Enrolled as Alex") == true)
      let destination = app.descendants(matching: .any)["team-feedback-destination"]
      XCTAssertTrue(destination.exists)
      XCTAssertTrue(
        destination.label.contains("problems.kitlangton.com")
          || (destination.value as? String)?.contains("problems.kitlangton.com") == true
      )
      let replay = app.buttons["team-feedback-replay-tutorial"]
      let leave = app.buttons["team-feedback-leave"]
      for _ in 0..<3 where !leave.isHittable { app.swipeUp() }
      XCTAssertTrue(replay.exists)
      XCTAssertTrue(leave.exists)
      capture("team-feedback-settings-enrolled-\(appearance)")

      tap(replay)
      XCTAssertTrue(sheet.waitForExistence(timeout: 5))
      tap(app.buttons["team-feedback-got-it"])
      try await waitUntil { !sheet.exists }

      tap(leave)
      try await waitUntil { !leave.exists }
      capture("team-feedback-settings-left-\(appearance)")
    }
  }
}
