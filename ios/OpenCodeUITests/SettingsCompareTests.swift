import Foundation
import XCTest

/// Settings and its connection card for `scripts/lab-compare.sh`, unchanged
/// on both builds: each touch is marked, so both recordings line up on it.
/// Where a build lacks something (main has no server page), the same touch
/// lands somewhere harmless, so every mark lands on both sides.
@MainActor
final class SettingsCompareTests: SessionLabUITestCase {
  private var settingsBar: XCUIElement { app.navigationBars["Settings"] }
  private var card: XCUIElement { app.descendants(matching: .any)["connection-card"] }

  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  /// A second saved server (the same lab under another name) for the switch.
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_EXTRA_SERVERS"] = serverURL.replacingOccurrences(of: "127.0.0.1", with: "localhost")
    return environment
  }

  /// Synchronized dark before/after across Settings, Advanced (Experimental),
  /// and Developer (with Developer Mode on).
  func testSettingsHierarchy() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: ["-voice-call-uploads", "<true/>", "-tuning-enabled", "NO"])
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))

    let advancedOrExperimental = app.buttons["settings-advanced"].exists
      ? app.buttons["settings-advanced"]
      : app.buttons["settings-experimental"]
    try await markSyncPoint()
    tap(advancedOrExperimental)
    try await waitUntil {
      self.app.navigationBars["Advanced"].exists || self.app.navigationBars["Experimental"].exists
    }
    try await Task.sleep(for: .seconds(2.5))

    if app.navigationBars["Experimental"].exists {
      tap(app.navigationBars["Experimental"].buttons.firstMatch)
      XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    } else {
      let developer = app.buttons["settings-developer"]
      for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
      try await waitUntilStill([developer])
    }
    let developerOrDiagnostics = app.buttons["settings-developer"].exists
      ? app.buttons["settings-developer"]
      : button("Diagnostics")
    try await markSyncPoint()
    tap(developerOrDiagnostics)
    try await waitUntil {
      self.app.navigationBars["Developer"].exists || self.app.navigationBars["Diagnostics"].exists
    }
    try await Task.sleep(for: .seconds(3.0))
    try await markSyncEnd()
  }

  /// Settings › Experimental (Advanced on main) from the top: All Experiments
  /// switched on (p217), then scrolled to its end.
  func testExperimentalSettings() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: ["-tuning-enabled", "NO"])
    // Not `openDrawer()`: an earlier run may have left Inbox Sidebar's rows.
    tap(button("Open sessions"))
    XCTAssertTrue(button("Settings").waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    // Both sides share a simulator: start with All Experiments off, whatever an earlier run left.
    try await turnAllExperimentsOff()
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(experimentsRow)
    XCTAssertTrue(experimentsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2.5))

    // All Experiments (p217); main has none, so it stays as it was.
    try await markSyncPoint()
    let all = app.switches["experimental-all"]
    // tap-target: ok a List toggle row takes its tap on the switch at its trailing edge
    if all.exists { all.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap() }
    try await Task.sleep(for: .seconds(2.5))

    try await markSyncPoint()
    app.swipeUp(velocity: .slow)
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncPoint()
    app.swipeUp(velocity: .slow)
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncEnd()
  }

  /// From Settings' root: opens Experimental, switches All Experiments off if
  /// it's on, and comes back.
  private func turnAllExperimentsOff() async throws {
    tap(experimentsRow)
    XCTAssertTrue(experimentsBar.waitForExistence(timeout: 5))
    let all = app.switches["experimental-all"]
    if all.waitForExistence(timeout: 2), all.value as? String == "1" {
      all.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
      try await waitUntil(timeout: 3) { all.value as? String == "0" }
    }
    tap(experimentsBar.buttons.firstMatch)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
  }

  /// Advanced on main, Experimental since D-145.
  private var experimentsRow: XCUIElement {
    app.buttons["settings-advanced"].exists ? app.buttons["settings-advanced"] : app.buttons["settings-experimental"]
  }

  private var experimentsBar: XCUIElement {
    app.navigationBars["Advanced"].exists ? app.navigationBars["Advanced"] : app.navigationBars["Experimental"]
  }

  func testRemoveHeaderStyleSetting() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: ["-voice-call-uploads", "<true/>", "-tuning-enabled", "NO"])
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    if app.buttons["settings-advanced"].exists {
      tap(app.buttons["settings-advanced"])
      XCTAssertTrue(app.navigationBars["Advanced"].waitForExistence(timeout: 5))
    }
    let developer = app.buttons["settings-developer"]
    for _ in 0..<4 where !developer.isHittable { app.swipeUp() }
    try await waitUntilStill([developer])
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(4))
    try await markSyncEnd()
  }

  private func point(_ p: CGPoint) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y))
  }

  private func openLab() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    try await openDrawer()
    let settings = button("Settings")
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    try await waitUntilStill([settings, firstDrawerRow])
  }

  /// Settings from the drawer, then back: the push's edge swipe after, the
  /// sheet's swipe down before.
  func testSettingsFromTheDrawer() async throws {
    try await openLab()
    let cog = button("Settings").frame
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    point(CGPoint(x: cog.midX, y: cog.midY)).tap()
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2.5))
    let bar = settingsBar.frame
    let screen = app.frame
    try await markSyncPoint()
    if bar.minY < 80 {
      point(CGPoint(x: 4, y: screen.height * 0.55))
        .press(forDuration: 0.05, thenDragTo: point(CGPoint(x: screen.width * 0.9, y: screen.height * 0.55)),
               withVelocity: XCUIGestureVelocity(700), thenHoldForDuration: 0)
    } else {
      point(CGPoint(x: screen.midX, y: bar.minY + 4))
        .press(forDuration: 0.05, thenDragTo: point(CGPoint(x: screen.midX, y: screen.height * 0.95)),
               withVelocity: XCUIGestureVelocity(700), thenHoldForDuration: 0)
    }
    try await waitUntil(timeout: 5) { !self.settingsBar.exists }
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }

  /// The card at rest (green while connected after), then the server page
  /// and a switch: back on the card, the old trace sweeps clear and the new
  /// server's first beat names it. A slow link makes the switch readable.
  func testConnectionCardSwitch() async throws {
    try await openLab()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(4))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(3))
    let title = settingsBar.frame
    try await markSyncPoint()
    if card.exists {
      point(CGPoint(x: card.frame.midX, y: card.frame.midY)).tap()
    } else {
      point(CGPoint(x: title.midX, y: title.midY)).tap()
    }
    try await Task.sleep(for: .seconds(2))
    let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'localhost'")).firstMatch
    let target = row.exists ? row.frame : title
    _ = try await fixture(path: "/lab/latency", body: ["ms": 700])
    try await markSyncPoint()
    point(CGPoint(x: target.midX, y: target.midY)).tap()
    try await Task.sleep(for: .seconds(3))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    // Long enough for the slow link's beats to age out: Connected, green.
    try await Task.sleep(for: .seconds(9))
    try await markSyncEnd()
  }

  /// Settings › Sessions › Return Key Sends: toggle off, return to the
  /// session, and press Return in the composer to insert a new line instead of
  /// sending.
  func testReturnKeySends() async throws {
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: ["-return-key-sends", "<true/>", "-tuning-enabled", "NO"]
    )
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))

    // Sessions on this build, Composer on main.
    let pageRow = app.buttons["settings-sessions"].exists ? app.buttons["settings-sessions"] : app.buttons["settings-composer"]
    let pageBar = app.buttons["settings-sessions"].exists ? app.navigationBars["Sessions"] : app.navigationBars["Composer"]
    if pageRow.exists {
      try await markSyncPoint()
      tap(pageRow)
      XCTAssertTrue(pageBar.waitForExistence(timeout: 5))
    } else {
      let toggle = app.switches["settings-return-key-sends"]
      try await markSyncPoint()
      point(CGPoint(x: toggle.frame.minX + 24, y: toggle.frame.midY)).tap()
    }
    try await Task.sleep(for: .seconds(1.5))

    let toggle = app.switches["settings-return-key-sends"]
    try await markSyncPoint()
    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    try await Task.sleep(for: .seconds(1.2))

    if pageBar.exists {
      tap(pageBar.buttons.firstMatch)
      XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    }
    tap(settingsBackButton)
    let row = drawerRow("ses_approval_root")
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    tap(row)

    let composer = app.textViews["Message"]
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    try await markSyncPoint()
    composer.tap()
    try await Task.sleep(for: .milliseconds(700))

    composer.typeText("First line\nSecond line")
    try await Task.sleep(for: .seconds(1.6))
    let send = app.buttons["Send"]
    if send.exists && send.isHittable {
      send.tap()
    }
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncEnd()
  }

  private func markSustainedSyncPoint() async throws {
    try await markSyncPoint(.now)
    for _ in 0..<2 {
      try await Task.sleep(for: .milliseconds(30))
      CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFNotificationName("ai.opencode.lab-sync.now" as CFString),
        nil, nil, true
      )
    }
  }

  private func markSustainedSyncEnd() async throws {
    for _ in 0..<2 {
      CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFNotificationName("ai.opencode.lab-sync.end" as CFString),
        nil, nil, true
      )
      try await Task.sleep(for: .milliseconds(30))
    }
    try await markSyncEnd()
    try await Task.sleep(for: .milliseconds(600))
  }
  /// Settings › Voice redesign: Model + provider key row (OpenAI Verified ->
  /// Grok Missing -> OpenAI Verified), then Voice picker with TTS preview playback.
  func testVoiceSettingsRedesign() async throws {
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: [
        "-voice-mode-enabled", "<true/>",
        "-voice-engine", "gpt-live",
        "-voice-call-voice", "cedar",
        "-tuning-enabled", "NO",
      ],
      environment: launchEnvironment.merging([
        "OPENCODE_LAB_VOICE_DEMO": "1",
        "OPENCODE_LAB_VOICE_MUTE_OUTPUT": "1",
        "OPENCODE_LAB_OPENAI_KEY": "lab-voice-preview-key",
        "OPENCODE_LAB_XAI_KEY": "NONE",
        "OPENCODE_LAB_RAISE_TO_TALK_SUPPORTED": "1",
      ]) { $1 }
    )
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    let settingsVoice = app.buttons["settings-voice"]
    XCTAssertTrue(settingsVoice.waitForExistence(timeout: 5))
    tap(settingsVoice)
    XCTAssertTrue(app.navigationBars["Voice"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.8))

    try await markSustainedSyncPoint()
    try await Task.sleep(for: .seconds(2.0))

    let enginePicker = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier == 'voice-model-picker' OR label BEGINSWITH 'Voice Model' OR label BEGINSWITH 'Model'")
    ).firstMatch
    XCTAssertTrue(enginePicker.waitForExistence(timeout: 5))
    let enginePickerFrame = enginePicker.frame
    point(CGPoint(x: enginePickerFrame.midX, y: enginePickerFrame.midY)).tap()
    let grokOption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Grok Voice")).firstMatch
    XCTAssertTrue(grokOption.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    point(CGPoint(x: grokOption.frame.midX, y: grokOption.frame.midY)).tap()
    try await Task.sleep(for: .seconds(2.0))

    point(CGPoint(x: enginePickerFrame.midX, y: enginePickerFrame.midY)).tap()
    let gptLiveOption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "GPT-Live")).firstMatch
    XCTAssertTrue(gptLiveOption.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    point(CGPoint(x: gptLiveOption.frame.midX, y: gptLiveOption.frame.midY)).tap()
    try await Task.sleep(for: .seconds(1.6))

    let voiceRow = app.buttons["voice-picker-row"]
    XCTAssertTrue(voiceRow.waitForExistence(timeout: 5))
    let voiceRowFrame = voiceRow.frame
    try await markSustainedSyncPoint()
    point(CGPoint(x: voiceRowFrame.midX, y: voiceRowFrame.midY)).tap()
    let cedarRow = app.buttons["call-voice-cedar"]
    XCTAssertTrue(cedarRow.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))

    if app.buttons["voice-preview-cedar"].exists {
      let previewFrame = app.buttons["voice-preview-cedar"].frame
      point(CGPoint(x: previewFrame.midX, y: previewFrame.midY)).tap()
    }
    try await Task.sleep(for: .seconds(2.2))
    try await markSustainedSyncEnd()
  }

  /// Synchronized dark before/after across ConnectionCard name, ServerPage
  /// title and Add Server row alignment, scanner fallback Title Case, pairing
  /// alert backticks, Name field prompt, and Connect keyboard dismissal.
  func testOnboardingAndServerAuditFixes() async throws {
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: ["-lab-connection-state", "connected", "-voice-call-uploads", "<true/>", "-tuning-enabled", "NO"]
    )
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    XCTAssertTrue(card.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2.5))
    capture("audit-connection-card-dark")

    // Mark 1: tap ConnectionCard -> ServerPage ("My Mac" title + aligned "Add Server").
    try await markSyncPoint()
    point(CGPoint(x: card.frame.midX, y: card.frame.midY)).tap()
    let addServer = app.buttons["settings-add-server"]
    XCTAssertTrue(addServer.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2.0))
    capture("audit-server-page-dark")

    point(CGPoint(x: addServer.frame.minX + 60, y: addServer.frame.midY)).tap()
    let scanItem = app.buttons["Scan Pairing Code"]
    XCTAssertTrue(scanItem.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    let scanFrame = scanItem.frame
    // Mark 2: tap Scan Pairing Code -> Scanner fallback ("No Camera Available").
    try await markSyncPoint()
    point(CGPoint(x: scanFrame.midX, y: scanFrame.midY)).tap()
    let scannerBar = app.navigationBars["Scan Pairing Code"]
    XCTAssertTrue(scannerBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2.0))
    capture("audit-scanner-fallback-dark")

    let cancelBtn = scannerBar.buttons["Cancel"]
    point(CGPoint(x: cancelBtn.frame.midX, y: cancelBtn.frame.midY)).tap()
    XCTAssertTrue(addServer.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))

    point(CGPoint(x: addServer.frame.minX + 60, y: addServer.frame.midY)).tap()
    let enterAddress = app.buttons["Enter Address"]
    XCTAssertTrue(enterAddress.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    let enterFrame = enterAddress.frame
    // Mark 3: tap Enter Address -> manual form ("My Mac" Name prompt).
    try await markSyncPoint()
    point(CGPoint(x: enterFrame.midX, y: enterFrame.midY)).tap()
    let addrField = app.textFields["Server address"]
    XCTAssertTrue(addrField.waitForExistence(timeout: 5))
    point(CGPoint(x: addrField.frame.midX, y: addrField.frame.midY)).tap()
    addrField.typeText("http://127.0.0.1:1")
    try await Task.sleep(for: .seconds(1.2))
    capture("audit-manual-form-dark")

    // Scroll up above the keyboard so Connect is directly tappable while focused.
    point(CGPoint(x: app.frame.midX, y: 440))
      .press(forDuration: 0.05, thenDragTo: point(CGPoint(x: app.frame.midX, y: 220)))
    try await Task.sleep(for: .milliseconds(800))

    let connectBtn = app.buttons["Connect"]
    XCTAssertTrue(connectBtn.waitForExistence(timeout: 5))
    let connectFrame = connectBtn.frame
    // Mark 4: tap Connect -> keyboard dismisses on after as error card appears.
    try await markSyncPoint()
    point(CGPoint(x: connectFrame.midX, y: connectFrame.midY)).tap()
    XCTAssertTrue(text(containing: "Phase:").waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(2.0))
    capture("audit-connect-keyboard-dismissed-dark")

    if let invalidURL = URL(string: "opencode://pair?invalid=1") {
      app.open(invalidURL)
      let alert = app.alerts.firstMatch
      XCTAssertTrue(alert.waitForExistence(timeout: 5))
      try await Task.sleep(for: .seconds(2.2))
      capture("audit-pair-alert-dark")
      let okFrame = alert.buttons["OK"].frame
      // Mark 5: dismiss pairing alert (shown for 2.2s prior to this tap).
      try await markSyncPoint()
      point(CGPoint(x: okFrame.midX, y: okFrame.midY)).tap()
      try await Task.sleep(for: .milliseconds(800))
    }
    try await markSyncEnd()
  }
}
