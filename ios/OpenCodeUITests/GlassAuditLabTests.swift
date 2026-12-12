import XCTest

/// Held presses for OC-515. Run unchanged on both builds with lab-compare;
/// the video, not a post-release screenshot, records the press deformation.
@MainActor
final class GlassAuditLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_DICTATION"] = "1"
    environment["OPENCODE_LAB_DICTATION_TEXT"] = "Glass audit"
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    return environment
  }

  private var pill: XCUIElement { app.descendants(matching: .any)["tuning-pill"] }
  private var panel: XCUIElement { app.descendants(matching: .any)["tuning-panel"] }
  private var tab: XCUIElement { app.descendants(matching: .any)["tuning-tab"] }

  private func openLabSession(_ checkpoint: String, launchArguments: [String]) async throws {
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: launchArguments)
  }

  func testGlassPressesAndTuningHitPadding() async throws {
    try await openLabSession("intro", launchArguments: [
      "-lab-interface-style", LabCompare.appearance ?? "dark",
      "-tuning-enabled", "NO",
    ])
    let plus = app.buttons["Add attachment"]
    XCTAssertTrue(plus.waitForExistence(timeout: 5))
    try await waitUntilStill([plus])
    try await markSyncPoint()
    plus.press(forDuration: 0.8)
    capture("glass-plus-released")
    // Close the attachment menu by tapping the transcript outside its surface.
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.35)).tap()

    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    try await markSyncPoint()
    mic.press(forDuration: 0.8)
    // This uses the scripted dictation client; no microphone or speaker.
    try await Task.sleep(for: .seconds(1))

    let field = answerField(named: "Message")
    tap(field)
    field.typeText("Glass audit")
    let model = app.buttons["composer-model"]
    XCTAssertTrue(model.waitForExistence(timeout: 5))
    try await markSyncPoint()
    model.press(forDuration: 0.8)
    capture("glass-model-released")
    // Reopen a clean session rather than depending on the picker variant.
    app.terminate()
    try await openLabSession("intro", launchArguments: [
      "-lab-interface-style", LabCompare.appearance ?? "dark",
      "-tuning-enabled", "NO",
    ])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Glass audit")
    let send = app.buttons["Send message"]
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    try await markSyncPoint()
    send.press(forDuration: 0.8)

    try await openDrawer()
    let search = app.buttons["drawer-search"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    try await markSyncPoint()
    search.press(forDuration: 0.8)
    let cancel = app.buttons["drawer-search-cancel"]
    // Search uses TapGesture: a held finger can expire without activating it.
    // Keep its held press in the recording, then use a tap to enter search.
    if !cancel.exists { tap(search) }
    XCTAssertTrue(cancel.waitForExistence(timeout: 5))
    try await markSyncPoint()
    cancel.press(forDuration: 0.8)
    if cancel.exists { tap(cancel) }

    // Use the drawer title, as in TuningPanelPiPLabTests: XCTest cannot
    // reliably fit three touch points inside the session-title button.
    let title = app.staticTexts["My Mac"].firstMatch
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    try await waitUntilStill([title])
    title.tap(withNumberOfTaps: 2, numberOfTouches: 3)
    try await waitUntil(timeout: 5) { self.panel.exists || self.pill.exists || self.tab.exists }
    if tab.exists { tap(tab) }
    if pill.exists { tap(pill) }
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    tap(app.buttons["Collapse"])
    XCTAssertTrue(pill.waitForExistence(timeout: 5))
    try await waitUntilStill([pill])
    capture("glass-tuning-pill-rest")

    let pillFrame = pill.frame
    // Twenty points above the centre: outside the 34 pt face, inside a 44 pt target.
    // The tuning window can consume touches before the injected app marker sees
    // them. Mark now on both builds, then perform the same coordinate press.
    try await markSyncPoint(.now)
    app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: pillFrame.midX, dy: pillFrame.midY - 20)).press(forDuration: 0.8)
    if LabCompare.side != "before" {
      XCTAssertTrue(panel.waitForExistence(timeout: 3), "Transparent padding takes the press")
    }
    if pill.exists { tap(pill) }
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    try await waitUntilStill([panel])
    let handle = app.descendants(matching: .any)["tuning-title"]
    let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.45)), withVelocity: .fast, thenHoldForDuration: 0)
    XCTAssertTrue(tab.waitForExistence(timeout: 5))
    try await waitUntilStill([tab])
    capture("glass-tuning-tab-rest")
    if LabCompare.side != "before" {
      XCTAssertGreaterThanOrEqual(tab.frame.intersection(app.frame).width, 44)
    }
    // Forty points in from the screen: the old tab target stops at 35.
    try await markSyncPoint(.now)
    app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: app.frame.maxX - 40, dy: tab.frame.midY)).press(forDuration: 0.8)
    if LabCompare.side != "before" {
      XCTAssertTrue(panel.waitForExistence(timeout: 3), "The tab has 44 pt of on-screen hit area")
    }
    capture("glass-tuning-tab-pressed")
    try await markSyncEnd()
  }
}
