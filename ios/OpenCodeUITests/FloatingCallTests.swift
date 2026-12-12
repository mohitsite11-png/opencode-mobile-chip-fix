import XCTest

/// Floating Call (OC-316): the drawer's Call button breaks out into an orb
/// over the screen, which stays through the drawer and a
/// session switch while the composer stays a composer. Runs the scripted lab
/// call (`OPENCODE_LAB_VOICE_DEMO`).
@MainActor
final class FloatingCallTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] { voiceDemo(super.launchEnvironment) }

  private var orb: XCUIElement { app.buttons["floating-call-orb"] }

  /// For `scripts/lab-compare.sh`: start a call, open its controls, close
  /// them, open the drawer and switch sessions, then end it. Written against
  /// what both builds offer (the labels Voice call and End voice call).
  /// The call starts from the drawer's Call button, which closes back onto
  /// the session.
  func testFloatingCallCompare() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    tap(button("Open sessions"))
    XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 8))
    try await waitUntilStill([drawerCallButton])
    try await Task.sleep(for: .seconds(1))

    try await markSyncPoint()
    startCallFromDrawer()
    let voice = app.buttons["Voice call"]
    XCTAssertTrue(voice.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(4.5))

    try await markSyncPoint()
    tap(voice)
    try await Task.sleep(for: .seconds(3.5))

    // The chevron folds it back (a tap on the session beside the card
    // reaches the session; only the sheet's dimmed session steps back).
    try await markSyncPoint()
    tap(button("Minimize"))
    try await Task.sleep(for: .seconds(1.5))

    try await markSyncPoint()
    tap(button("Open sessions"))
    try await Task.sleep(for: .seconds(1.8))

    let other = drawerRow("ses_lab_other_upload")
    XCTAssertTrue(other.waitForExistence(timeout: 5))
    try await markSyncPoint()
    tap(other)
    try await Task.sleep(for: .seconds(3))

    // Carried to the leading side, the orb rests there (today's bar
    // ignores a leftward drag).
    let grip = voice.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let edge = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 6, dy: app.frame.height * 0.55))
    try await markSyncPoint()
    grip.press(forDuration: 0.12, thenDragTo: edge, withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(2.5))

    // Today the bar opens its transcript (End stays on the bar); the orb opens its panel.
    try await markSyncPoint()
    tap(voice)
    try await Task.sleep(for: .seconds(1.5))
    let end = button("End voice call")
    try await markSyncPoint()
    tap(end)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }

  /// The orb's states in both appearances: resting over the composer while
  /// the composer still takes typing, its card and sheet, a session
  /// switch through the drawer, and the capsule with End.
  func testFloatingCallStills() async throws {
    for appearance in ["dark", "light"] {
      try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments(appearance))
      _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
      tap(button("Open sessions"))
      XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 8))
      try await waitUntilStill([drawerCallButton])
      let callFrame = drawerCallButton.frame
      startCallFromDrawer(closesDrawer: false)
      try await Task.sleep(for: .milliseconds(180))
      capture("floating-call-breakout-\(appearance)")
      XCTAssertTrue(orb.waitForExistence(timeout: 5))
      try await waitUntilStill([orb])
      capture("floating-call-drawer-orb-\(appearance)")
      XCTAssertLessThan(orb.frame.minY, callFrame.minY, "It moved up out of the drawer's Call button")
      XCTAssertEqual(drawerCallButton.label, "Show Call", "The drawer's button shows the live call")
      closeSessionDrawer()
      try await waitUntilStill([orb])
      capture("floating-call-orb-\(appearance)")
      let composer = app.descendants(matching: .any)["session-composer"]
      XCTAssertLessThan(orb.frame.maxY, composer.frame.minY + 1, "The orb rests above the composer")
      XCTAssertGreaterThan(orb.frame.midX, app.frame.width * 0.75, "The orb rests at the bottom right")
      XCTAssertGreaterThanOrEqual(orb.frame.width, 44)
      XCTAssertFalse(app.buttons["Start voice call"].exists, "The session screen offers no call")
      XCTAssertFalse(button("Mute").exists, "The composer stays a composer during the call")
      let message = app.textViews.firstMatch
      XCTAssertTrue(message.isHittable, "The composer still takes typing")

      tap(orb)
      let end = button("End voice call")
      XCTAssertTrue(end.waitForExistence(timeout: 3))
      try await waitUntilStill([end])
      XCTAssertTrue(app.staticTexts["Talking in"].exists, "The panel names the session it's talking to")
      // The controls are one row of equal circles on one line.
      let controls = ["Mute", "Pause", "Camera", "Add", "End voice call"].map { button($0) }
      for control in controls { XCTAssertTrue(control.exists, control.label) }
      let rows = Set(controls.map { Int($0.frame.midY.rounded()) })
      XCTAssertLessThanOrEqual((rows.max() ?? 0) - (rows.min() ?? 0), 1, "The panel's controls share one baseline")
      let widths = Set(controls.map { Int($0.frame.width.rounded()) })
      XCTAssertLessThanOrEqual((widths.max() ?? 0) - (widths.min() ?? 0), 1, "The panel's controls are the same size")
      for control in controls { XCTAssertGreaterThanOrEqual(control.frame.height, 44) }
      XCTAssertFalse(app.staticTexts["Camera"].exists, "The controls carry no text labels")
      capture("floating-call-panel-\(appearance)")
      // Dragged up by its status, the card grows into the sheet.
      let status = app.descendants(matching: .any)["floating-call-status"]
      let from = point(status.frame)
      from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -360)), withVelocity: .fast, thenHoldForDuration: 0)
      try await Task.sleep(for: .seconds(3))
      XCTAssertLessThan(status.frame.minY, app.frame.height * 0.45, "Dragged up, the card becomes the sheet")
      capture("floating-call-sheet-\(appearance)")
      tap(button("Minimize"))
      try await waitUntilStill([orb])

      tap(button("Open sessions"))
      try await Task.sleep(for: .seconds(0.8))
      XCTAssertTrue(orb.isHittable, "The orb stays over the open drawer")
      capture("floating-call-drawer-\(appearance)")
      tap(drawerRow("ses_lab_other_upload"))
      try await Task.sleep(for: .seconds(0.6))
      capture("floating-call-switched-\(appearance)")
      XCTAssertTrue(orb.exists, "The call follows the session switch")
      try await Task.sleep(for: .seconds(2))
      tap(orb)
      XCTAssertTrue(end.waitForExistence(timeout: 3))
      tap(end)
      XCTAssertTrue(orb.waitForNonExistence(timeout: 5), "End takes the orb away")
      tap(button("Open sessions"))
      XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 5) { self.drawerCallButton.label == "Start Call" }
      closeSessionDrawer()
    }

    // The capsule keeps End one tap away.
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark") + ["-lab-floating-call-style", "capsule"])
    startCallFromDrawer()
    XCTAssertTrue(orb.waitForExistence(timeout: 5))
    let end = button("End voice call")
    XCTAssertTrue(end.waitForExistence(timeout: 3))
    try await waitUntilStill([orb, end])
    capture("floating-call-capsule-dark")
    tap(end)
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))

    // Reduce Motion: it appears in place.
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark") + ["-lab-reduce-motion", "YES"])
    startCallFromDrawer(closesDrawer: false)
    XCTAssertTrue(orb.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(120))
    capture("floating-call-reduce-motion-dark")
  }

  /// Dragged across to the leading side, the orb eases back off the edge and rests there.
  func testFloatingCallDraggedToLeadingSide() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    startCallFromDrawer()
    XCTAssertTrue(orb.waitForExistence(timeout: 5))
    try await waitUntilStill([orb])
    let from = orb.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let to = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 8, dy: orb.frame.midY - 160))
    from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(1.2))
    capture("floating-call-dragged-side")
    XCTAssertEqual(orb.frame.minX, 16, accuracy: 3, "Dragged to the leading edge, the orb rests clear of it")
    XCTAssertLessThan(orb.frame.midY, app.frame.height * 0.75, "It stays where it was dropped")
    try await Task.sleep(for: .seconds(1.5))
  }

  /// The floating call's motion passes in one run, for motion lint
  /// (`find-jumps.py`) and `scripts/lab-compare.sh`: the break-out, the
  /// scripted call's voices, the card, the sheet and back, a drag to the
  /// leading side and back, the keyboard up and down, mute, and End.
  /// Accessibility queries stall the app's main thread, so every target is
  /// found while the screen is still and tapped by its point, and the test
  /// keeps out of the way while anything moves.
  func testFloatingCallMotionTour() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    let message = point(app.textViews.firstMatch.frame)
    tap(button("Open sessions"))
    XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 8))
    try await waitUntilStill([drawerCallButton])
    let callAt = point(drawerCallButton.frame)
    let card = app.buttons["Close session list"]
    XCTAssertTrue(card.exists)
    let cardAt = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
    try await Task.sleep(for: .seconds(1))

    // Break-out: the drawer's Call button lifts into the orb.
    try await markSyncPoint()
    callAt.tap()
    try await Task.sleep(for: .seconds(2))
    // Back to the session under the orb. You at 1.4 s, the agent from 5.3 s.
    cardAt.tap()
    try await Task.sleep(for: .seconds(4.5))
    XCTAssertTrue(orb.waitForExistence(timeout: 5))
    let orbFrame = orb.frame

    // Into the card, up to the sheet, back down to the card, then the orb.
    try await markSyncPoint()
    point(orbFrame).tap()
    try await Task.sleep(for: .seconds(1.5))
    let status = app.descendants(matching: .any)["floating-call-status"]
    XCTAssertTrue(status.waitForExistence(timeout: 3))
    let statusAt = point(status.frame)
    try await markSyncPoint()
    statusAt.press(forDuration: 0.05, thenDragTo: statusAt.withOffset(CGVector(dx: 0, dy: -360)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.6))
    let raisedStatus = point(status.frame)
    try await markSyncPoint()
    raisedStatus.press(forDuration: 0.05, thenDragTo: raisedStatus.withOffset(CGVector(dx: 0, dy: 300)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.4))
    let minimizeAt = point(button("Minimize").frame)
    try await markSyncPoint()
    minimizeAt.tap()
    try await Task.sleep(for: .seconds(1.6))

    // Over to the leading side, then picked up and set back down. Let go
    // past the keep-outs, it eases back in.
    try await markSyncPoint()
    let edge = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 8, dy: orbFrame.midY - 120))
    point(orbFrame).press(forDuration: 0.1, thenDragTo: edge, withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(1.8))
    let docked = orb.frame
    XCTAssertEqual(docked.minX, 16, accuracy: 3, "Dropped at the leading edge, it rests clear of it")
    try await markSyncPoint()
    let back = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width - 60, dy: orbFrame.midY + 30))
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: docked.maxX - docked.width * 0.4, dy: docked.midY))
      .press(forDuration: 0.1, thenDragTo: back, withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(1.8))
    let restFrame = orb.frame

    // The keyboard raises the composer; the orb rides above it, then back.
    try await markSyncPoint()
    message.tap()
    try await Task.sleep(for: .seconds(1.6))
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    let raised = orb.frame
    XCTAssertLessThan(raised.midY, restFrame.midY - 100, "The orb rides above the keyboard")
    try await markSyncPoint()
    let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
    top.press(forDuration: 0.1, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(1.8))
    let lowered = orb.frame
    XCTAssertEqual(lowered.midY, restFrame.midY, accuracy: 2, "With the keyboard gone it settles back")

    // Mute from the panel: the badge springs onto the orb.
    try await markSyncPoint()
    point(lowered).tap()
    try await Task.sleep(for: .seconds(1.2))
    let muteAt = point(button("Mute").frame)
    let foldAt = point(button("Minimize").frame)
    try await markSyncPoint()
    muteAt.tap()
    try await Task.sleep(for: .seconds(0.9))
    try await markSyncPoint()
    foldAt.tap()
    try await Task.sleep(for: .seconds(1.6))

    // End from the panel: it shrinks away and the composer offers a call again.
    let orbAt = point(orb.frame)
    try await markSyncPoint()
    orbAt.tap()
    try await Task.sleep(for: .seconds(1.2))
    let end = button("End voice call")
    XCTAssertTrue(end.exists)
    let endAt = point(end.frame)
    try await markSyncPoint()
    endAt.tap()
    try await Task.sleep(for: .seconds(2))
    XCTAssertFalse(orb.exists, "End takes the orb away")
    try await markSyncEnd()
  }

  /// Floaty (D-147): a drag on the orb, however it goes, moves it and never
  /// opens the card; a throw drifts on and rests on screen, clear of the
  /// header and the composer; a tap still opens the card; and the capsule's
  /// End still ends the call under the orb's drag.
  func testOrbDragNeverExpands() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    startCallFromDrawer()
    XCTAssertTrue(orb.waitForExistence(timeout: 5))
    try await waitUntilStill([orb])
    let rested = orb.frame
    let composerTop = app.descendants(matching: .any)["session-composer"].frame.minY
    let status = app.descendants(matching: .any)["floating-call-status"]

    // Straight up and quick, like the drag that used to grow the card.
    point(rested).press(forDuration: 0.05, thenDragTo: point(rested).withOffset(CGVector(dx: 0, dy: -220)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(2.5))
    XCTAssertFalse(status.exists, "A drag up moves the orb, it doesn't open the card")
    XCTAssertFalse(button("End voice call").exists)
    let moved = orb.frame
    XCTAssertLessThan(moved.midY, rested.midY - 150, "The orb went where it was dragged")

    // Thrown hard past the top leading corner: it rests on screen, clear of
    // the edge and the header.
    point(moved).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 30, dy: 40)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(3))
    XCTAssertFalse(status.exists, "A throw doesn't open the card")
    let thrown = orb.frame
    XCTAssertEqual(thrown.minX, 16, accuracy: 3, "It rests clear of the leading edge")
    XCTAssertEqual(thrown.minY, 124, accuracy: 3, "It rests below the header")

    // Thrown down: it rests above the composer.
    point(thrown).press(forDuration: 0.05, thenDragTo: point(thrown).withOffset(CGVector(dx: 120, dy: 600)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(3))
    let low = orb.frame
    XCTAssertLessThanOrEqual(low.maxY, composerTop - 11, "It rests clear of the composer")
    XCTAssertGreaterThanOrEqual(low.minX, 15)
    XCTAssertLessThanOrEqual(low.maxX, app.frame.width - 15)

    // Only a tap opens the card, grown from where it rests.
    point(low).tap()
    XCTAssertTrue(button("End voice call").waitForExistence(timeout: 3), "A tap opens the card")
    try await waitUntilStill([button("End voice call")])
    tap(button("End voice call"))
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))

    // The capsule's End takes the touch under the orb's drag.
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark") + ["-lab-floating-call-style", "capsule"])
    startCallFromDrawer()
    let end = button("End voice call")
    XCTAssertTrue(end.waitForExistence(timeout: 5))
    try await waitUntilStill([orb, end])
    point(end.frame).tap()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5), "The capsule's End ends the call")
  }

  private func point(_ frame: CGRect) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
  }
}
