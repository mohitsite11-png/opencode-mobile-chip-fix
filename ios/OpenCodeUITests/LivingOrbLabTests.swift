// test-tier: lab
import UIKit
import XCTest

/// Silent native experiment capture; each take uses the real feature flag,
/// not a standalone render or a forced floating call.
@MainActor
final class LivingOrbLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = voiceDemo(super.launchEnvironment)
    if name.contains("testRimSpinnerConnects") { environment["OPENCODE_LAB_VOICE_CONNECT_DELAY"] = "3" }
    if name.contains("testLiftAndSpinUp") { environment["OPENCODE_LAB_VOICE_CONNECT_DELAY"] = "1.4" }
    return environment
  }

  /// Connecting (Wisp's Connecting state), for a frame strip: the orb's own
  /// screenshots from the break-out, through a 3 s connect, into the live orb.
  func testRimSpinnerConnects() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    startCallFromDrawer()
    let orb = app.buttons["floating-call-orb"]
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    let started = Date()
    var shot = 0
    while Date().timeIntervalSince(started) < 5 {
      let attachment = XCTAttachment(screenshot: orb.screenshot())
      attachment.name = String(format: "rim-%02d-%.1fs", shot, Date().timeIntervalSince(started))
      attachment.lifetime = .keepAlways
      add(attachment)
      shot += 1
      try await Task.sleep(for: .seconds(0.15))
    }
    XCTAssertNotEqual(orb.value as? String, "Connecting…", "It connected")
  }

  /// Wisp's orb through the playground scenes, one still per state.
  func testStateColourTour() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-floating-scenes", "YES"])
    startCallFromDrawer()
    let orb = app.buttons["floating-call-orb"]
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    for status in ["Idle", "Listening", "Working", "Speaking", "Both speaking", "Needs your input"] {
      // lab-compare runs this unchanged on builds whose lab loop stops at Both speaking.
      let optional = status == "Needs your input"
      // A predicate expectation polls about once a second, late enough to
      // capture the next 2.5 s scene.
      let deadline = Date().addingTimeInterval(optional ? 5 : 18)
      while orb.value as? String != status, Date() < deadline { try await Task.sleep(for: .seconds(0.05)) }
      let reached = orb.value as? String == status
      if optional, !reached { break }
      XCTAssertTrue(reached, status)
      if status == "Idle" { try await markSyncPoint(.now) }
      try await Task.sleep(for: .seconds(0.9))
      capture("wisp-\(status)")
    }
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }

  /// The orb floats over Settings with both voices meeting in two colours.
  func testFloatsOverSettings() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-floating-scenes", "YES"])
    startCallFromDrawer()
    let orb = app.buttons["floating-call-orb"]
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    try await markSyncPoint(.now)
    try await waitForBoth(orb)
    capture("living-float-both-session")

    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(orb.isHittable, "The orb stays above Settings")
    capture("living-float-over-settings")
    try await markSyncEnd()
  }

  /// One Shape (D-138 option 2), for a clip: the orb tapped into the card,
  /// dragged up to the sheet, down to the card and down to the orb; then
  /// hung up from the sheet, the card and the orb. Targets are found while
  /// still and touched by point. `TEST_RUNNER_LAB_COMPARE_TIME_SCALE=0.25`
  /// plays the tour in slow motion.
  func testOneShapeStages() async throws {
    let appearance = LabCompare.appearance ?? "dark"
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance) + ["-lab-stage-trace"])
    let scale = max(0.1, LabCompare.configuredTimeScale)
    let beat: (Double) -> Duration = { .milliseconds(Int(($0 * 1000 / scale).rounded())) }
    tap(button("Open sessions"))
    let call = drawerCallButton
    XCTAssertTrue(call.waitForExistence(timeout: 8))
    try await waitUntilStill([call])
    let callAt = point(call.frame)
    let orb = app.buttons["floating-call-orb"]
    let status = app.descendants(matching: .any)["floating-call-status"]
    callAt.tap()
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    closeSessionDrawer()
    // You at 1.4 s, the agent from 5.3 s: the transcript has both.
    try await Task.sleep(for: .seconds(6))
    let orbAt = point(orb.frame)
    if scale != 1 { try await setLabTimeScale(scale, force: true) }

    try await markSyncPoint(.now)
    orbAt.tap()
    try await Task.sleep(for: beat(1.6))
    XCTAssertTrue(status.waitForExistence(timeout: 10))
    let cardStatus = point(status.frame)
    cardStatus.press(forDuration: 0.1, thenDragTo: cardStatus.withOffset(CGVector(dx: 0, dy: -330)), withVelocity: .slow, thenHoldForDuration: 0.15)
    try await Task.sleep(for: beat(2.4))
    let sheetStatus = point(status.frame)
    XCTAssertLessThan(sheetStatus.screenPoint.y, cardStatus.screenPoint.y - 200, "Dragged up, the card becomes the sheet")
    sheetStatus.press(forDuration: 0.1, thenDragTo: sheetStatus.withOffset(CGVector(dx: 0, dy: 280)), withVelocity: .slow, thenHoldForDuration: 0.15)
    try await Task.sleep(for: beat(1.6))
    let backStatus = point(status.frame)
    XCTAssertEqual(backStatus.screenPoint.y, cardStatus.screenPoint.y, accuracy: 4, "Dragged down, the sheet steps back to the card")
    backStatus.press(forDuration: 0.05, thenDragTo: backStatus.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: beat(1.6))
    XCTAssertFalse(status.exists, "Dragged down again, it's the orb")
    XCTAssertEqual(orb.frame.midY, orbAt.screenPoint.y, accuracy: 2)
    // Each step of the shape's motion so far, for reading hitches and jumps.
    let stageTrace = app.descendants(matching: .any)["floating-call-stage-trace"].firstMatch
    if stageTrace.exists, let value = stageTrace.value as? String {
      print("STAGE-TRACE \(value)")
      let attachment = XCTAttachment(string: value)
      attachment.name = "stage-trace-\(LabCompare.side ?? "test")"
      attachment.lifetime = .keepAlways
      add(attachment)
    }

    // Hang up from the sheet: with the drawer shut it fades where it is.
    orbAt.tap()
    try await Task.sleep(for: beat(1.4))
    let again = point(status.frame)
    again.press(forDuration: 0.05, thenDragTo: again.withOffset(CGVector(dx: 0, dy: -330)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: beat(1.8))
    point(button("End voice call").frame).tap()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))
    try await Task.sleep(for: beat(1.2))

    // Hang up from the card.
    tap(button("Open sessions"))
    try await waitUntilStill([call])
    callAt.tap()
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    closeSessionDrawer()
    try await Task.sleep(for: .seconds(2.5))
    point(orb.frame).tap()
    try await Task.sleep(for: beat(1.6))
    point(button("End voice call").frame).tap()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))
    try await Task.sleep(for: beat(1.2))

    // Hang up at rest, from outside the orb (the Live Activity's End).
    tap(button("Open sessions"))
    try await waitUntilStill([call])
    callAt.tap()
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    closeSessionDrawer()
    try await Task.sleep(for: .seconds(2.5))
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.voice-end" as CFString), nil, nil, true
    )
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))
    try await Task.sleep(for: beat(1.2))
    if scale != 1 { try await setLabTimeScale(1, force: true) }
    try await markSyncEnd()
  }

  /// Grown with the keyboard up, the keyboard goes, so the card's and the
  /// sheet's Mute and End stay in reach.
  func testOneShapeControlsClearTheKeyboard() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"))
    startCallFromDrawer()
    let orb = app.buttons["floating-call-orb"]
    XCTAssertTrue(orb.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(2))
    let composer = app.textViews["Message"]
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    composer.tap()
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The keyboard came up")
    try await Task.sleep(for: .seconds(1))

    point(orb.frame).tap()
    XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Growing into the card puts the keyboard away")
    try await Task.sleep(for: .seconds(1.2))
    let end = button("End voice call")
    let mute = button("Mute")
    XCTAssertTrue(end.waitForExistence(timeout: 3))
    XCTAssertTrue(end.isHittable && mute.isHittable)
    // The card stands at the screen's foot, its bottom margin its sides'.
    XCTAssertLessThan(end.frame.maxY, app.frame.maxY - 24)

    let status = app.descendants(matching: .any)["floating-call-status"]
    let cardStatus = point(status.frame)
    cardStatus.press(forDuration: 0.05, thenDragTo: cardStatus.withOffset(CGVector(dx: 0, dy: -330)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.6))
    XCTAssertLessThan(status.frame.midY, cardStatus.screenPoint.y - 200, "Dragged up, the card becomes the sheet")
    XCTAssertFalse(keyboard.exists)
    XCTAssertTrue(end.isHittable && mute.isHittable)
    XCTAssertLessThan(end.frame.maxY, app.frame.maxY)

    point(end.frame).tap()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 5))
  }

  /// Lift and Spin Up (D-144), from the app's own per-frame trace: the orb
  /// starts as the call button, lifts and spins up with no jump, and hangs
  /// up (at rest, then from the card) landing exactly in the button. The
  /// moments are marked for `scripts/record-moment.sh`.
  func testLiftAndSpinUp() async throws {
    // Reduce Motion fades the orb in place (no lift to trace); simlanes' slim
    // simulators turn it on.
    if UIAccessibility.isReduceMotionEnabled { throw XCTSkip("Measures the lift, which Reduce Motion replaces with a fade") }
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-stage-trace"])
    let scale = max(0.1, LabCompare.configuredTimeScale)
    // The drawer stays open: each call lifts out of its Call button and
    // each hang-up lands back in it.
    tap(self.button("Open sessions"))
    let call = drawerCallButton
    XCTAssertTrue(call.waitForExistence(timeout: 8))
    try await waitUntilStill([call])
    let callAt = point(call.frame)
    let button = call.frame
    let orb = app.buttons["floating-call-orb"]

    // No queries while the shape moves: each one snapshots the app's
    // accessibility tree on its main thread, a hitch no phone has.
    try await markMoment("lift", at: .nextTouch, pre: 0.15, post: 2.2 / scale)
    callAt.tap()
    try await Task.sleep(for: .seconds(3 / scale))
    XCTAssertTrue(orb.exists)
    XCTAssertFalse(try liftRuns(stageTrace()).isEmpty, "The lift was traced")

    try await markMoment("hang-up-at-rest", at: .now, pre: 0.15, post: 1.2 / scale)
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.voice-end" as CFString), nil, nil, true
    )
    try await Task.sleep(for: .seconds(1.5 / scale))
    XCTAssertTrue(orb.waitForNonExistence(timeout: 8))
    try await waitUntil(timeout: 5) { call.label == "Start Call" }

    callAt.tap()
    try await Task.sleep(for: .seconds(3 / scale))
    XCTAssertTrue(orb.exists)
    point(orb.frame).tap()
    let end = self.button("End voice call")
    XCTAssertTrue(end.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2 / scale))
    try await markMoment("hang-up-from-card", at: .nextTouch, pre: 0.15, post: 1.2 / scale)
    point(end.frame).tap()
    try await Task.sleep(for: .seconds(1.5 / scale))
    XCTAssertTrue(orb.waitForNonExistence(timeout: 8))

    // A third call's lift settling brings the trace of everything before.
    callAt.tap()
    try await Task.sleep(for: .seconds(3 / scale))
    XCTAssertTrue(orb.exists)
    let runs = try stageTrace()
    let attachment = XCTAttachment(string: try String(data: JSONSerialization.data(withJSONObject: runs), encoding: .utf8) ?? "")
    attachment.name = "lift-and-spin-up-trace"
    attachment.lifetime = .keepAlways
    add(attachment)

    continueAfterFailure = true
    let lifts = liftRuns(runs)
    XCTAssertGreaterThanOrEqual(lifts.count, 3, "Every call lifted out of the button")
    for lift in lifts {
      let first = lift[0]
      // On the Call button's glyph, at its leading side of the capsule.
      XCTAssertTrue((button.minX...button.midX).contains(first[3]), "It starts at the call button's glyph")
      XCTAssertEqual(first[4], button.midY, accuracy: 2, "It starts at the call button")
      XCTAssertLessThan(abs(first[5] - 34), 6, "It starts the call button's size")
      expectContinuous(lift, spin: true, frameTimes: true, "Lifting")
    }
    let landings = runs.filter { $0.first.map { $0.count >= 10 && $0[2] >= 0 } ?? false }
    XCTAssertGreaterThanOrEqual(landings.count, 2, "Both hang-ups landed")
    for landing in landings {
      expectContinuous(landing, spin: false, frameTimes: false, "Landing")
      let last = landing[landing.count - 1]
      XCTAssertEqual(last[3], last[7], accuracy: 0.05, "It lands exactly on the button")
      XCTAssertEqual(last[4], last[8], accuracy: 0.05, "It lands exactly on the button")
      XCTAssertEqual(last[5], last[9], accuracy: 0.05, "It lands exactly the button's size")
      XCTAssertEqual(last[4], button.midY, accuracy: 2, "Where the drawer's Call button is")
      // Never past it: each axis keeps to one side of the button.
      for (axis, target) in [(3, 7), (4, 8), (5, 9)] {
        let sides = Set(landing.dropFirst(12).compactMap { row -> Bool? in
          let away = row[axis] - row[target]
          return abs(away) > 0.01 ? away > 0 : nil
        })
        XCTAssertLessThanOrEqual(sides.count, 1, "It never passes the button")
      }
    }
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.voice-end" as CFString), nil, nil, true
    )
    XCTAssertTrue(orb.waitForNonExistence(timeout: 8))
    try await markSyncEnd()
  }

  /// Start, hang up and redial as fast as a thumb can, eight times: hung up
  /// mid-lift, mid-connect and live, and redialled the moment the call
  /// button is back, while the last orb is still landing or fading. Every
  /// call lifts out of the drawer's Call button, and every hang-up gives
  /// the button back.
  func testRedialLoop() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"))
    // The drawer stays open: each call lifts out of its Call button and
    // each hang-up lands back in it.
    tap(self.button("Open sessions"))
    let call = drawerCallButton
    XCTAssertTrue(call.waitForExistence(timeout: 8))
    try await waitUntilStill([call])
    let callAt = point(call.frame)
    let orb = app.buttons["floating-call-orb"]
    let holds: [Double] = [0.25, 0.9, 2.5, 0.5, 3, 0.15, 1.2, 2]
    for (cycle, hold) in holds.enumerated() {
      callAt.tap()
      // Out of the button: the orb is up and the button shows the call.
      let lifted = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in orb.exists && call.label == "Show Call" }, object: nil
      )
      XCTAssertEqual(XCTWaiter.wait(for: [lifted], timeout: 4), .completed, "Call \(cycle + 1) lifted out of the button")
      try await Task.sleep(for: .seconds(hold))
      CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.voice-end" as CFString), nil, nil, true
      )
      let back = Date()
      while call.label != "Start Call", Date().timeIntervalSince(back) < 5 {}
      XCTAssertEqual(call.label, "Start Call", "Hang-up \(cycle + 1) gave the call button back")
      print("REDIAL \(cycle + 1): button back after \(Int(Date().timeIntervalSince(back) * 1000)) ms")
    }
    callAt.tap()
    let lifted = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in orb.exists && call.label == "Show Call" }, object: nil
    )
    XCTAssertEqual(XCTWaiter.wait(for: [lifted], timeout: 4), .completed, "The last call lifted out of the button")
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab.voice-end" as CFString), nil, nil, true
    )
    XCTAssertTrue(orb.waitForNonExistence(timeout: 8))
    try await waitUntil(timeout: 5) { call.label == "Start Call" }
  }

  /// The runs in `-lab-stage-trace`: per step `[ms, ms since the last step,
  /// progress, midX, midY, width, height, …]`.
  private func stageTrace() throws -> [[[Double]]] {
    let trace = app.descendants(matching: .any)["floating-call-stage-trace"].firstMatch
    XCTAssertTrue(trace.waitForExistence(timeout: 5))
    let value = try XCTUnwrap(trace.value as? String)
    let runs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [[[Double]]])
    for run in runs where !run.isEmpty { print("STAGE-RUN \(run.count) steps, first \(run[0]), last \(run[run.count - 1])") }
    return runs
  }

  private func liftRuns(_ runs: [[[Double]]]) -> [[[Double]]] {
    runs.filter { ($0.first?.count ?? 0) >= 9 && $0.first?[2] == -1 }
  }

  /// No jump in place or size, and for a lift no jump in the spin's speed.
  /// `frameTimes` also fails any step longer than two frames; landings only
  /// print theirs (LONG-FRAMES): in this Debug simulator build the frame a
  /// call ends re-renders for it.
  private func expectContinuous(_ run: [[Double]], spin: Bool, frameTimes: Bool, _ what: String) {
    let long = run.filter { $0[1] >= 34 }.map { $0[1] }
    if !long.isEmpty { print("LONG-FRAMES \(what): \(long)") }
    if frameTimes, let first = run.first { XCTAssertLessThan(first[1], 34, "\(what): starts at once") }
    // A jump is a step faster than the motion itself goes: 3000 pt/s, or over
    // a long travel (the covering card, 560 pt tall, landing in the 34 pt
    // button) twice the peak speed of `Motion.flight`'s 0.38 s
    // critically damped spring over that travel, ω · travel / e.
    let travel = zip(run.prefix(1), run.suffix(1)).map { f, l in
      max(hypot(l[3] - f[3], l[4] - f[4]), abs(l[5] - f[5]), abs(l[6] - f[6]))
    }.first ?? 0
    let limit = max(3000, 2 * travel * (2 * .pi / 0.38) / M_E)
    for (a, b) in zip(run, run.dropFirst()) {
      let dt = max(0.001, (b[0] - a[0]) / 1000)
      let moved = max(hypot(b[3] - a[3], b[4] - a[4]), abs(b[5] - a[5]), abs(b[6] - a[6]))
      if frameTimes { XCTAssertLessThan(b[1], 34, "\(what): no hitch at \(b[0]) ms") }
      XCTAssertLessThan(moved / dt, limit, "\(what): no jump at \(b[0]) ms")
      if spin { XCTAssertLessThan(abs(b[7] - a[7]) / dt, 400, "\(what): the spin's speed carries on at \(b[0]) ms") }
    }
  }

  private func point(_ frame: CGRect) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
  }

  private func waitForBoth(_ orb: XCUIElement) async throws {
    let both = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Both speaking"), object: orb)
    XCTAssertEqual(XCTWaiter.wait(for: [both], timeout: 18), .completed)
    try await Task.sleep(for: .seconds(1.5))
  }
}
