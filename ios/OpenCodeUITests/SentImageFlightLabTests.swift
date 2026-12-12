import XCTest

/// Isolated send proof so photo-sheet/composer-morph work can evolve separately.
@MainActor
final class SentImageFlightLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    if let extra = ProcessInfo.processInfo.environment["SENT_FLIGHT_EXPERIMENTS"] {
      environment["OPENCODE_LAB_EXPERIMENTS"] = extra
    }
    return environment
  }

  func testSentPhotosLand() async throws {
    continueAfterFailure = false
    let variant = ProcessInfo.processInfo.environment["SENT_FLIGHT_CASE"] ?? "pair"
    let count = variant == "single" ? 1 : variant == "four" ? 4 : 2
    app.terminate()
    try await reset(mode: "markdown")
    launch(arguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + [
      "-lab-photo-fixture", "-lab-sent-image-trace", "-lab-expand-trace", "-voice-mode-enabled", "<false/>",
    ] + (variant == "reduced" ? ["-lab-reduce-motion", "YES"] : []))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    let title = app.buttons["session-title"]
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      let row = drawerRow("ses_approval_root")
      if !row.waitForExistence(timeout: 2) || !row.isHittable { try await openDrawer() }
      tap(row)
    }
    let composer = app.descendants(matching: .any)["session-composer"].firstMatch
    tap(answerField(named: "Message"))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    tap(app.buttons["attachment-menu-button"])
    let photos = app.buttons["Photos"]
    XCTAssertTrue(photos.waitForExistence(timeout: 5))
    tap(photos)
    let grid = app.descendants(matching: .any)["plus-photo-grid"].firstMatch
    XCTAssertTrue(grid.waitForExistence(timeout: 5))
    try await waitUntilStill([grid])
    for index in 0..<count {
      app.buttons["plus-photo-lab-photo-\(index)"].tapDrawn()
    }
    tap(app.buttons["plus-photo-add"])
    XCTAssertTrue(app.buttons["remove-pending-attachment-\(count - 1)"].waitForExistence(timeout: 10))
    try await waitUntilStill([composer])
    if variant == "text" { answerField(named: "Message").typeText("Photos") }
    if variant == "scrolled" { transcriptList.swipeDown(velocity: .slow) }
    let send = app.buttons["Send message"]
    XCTAssertTrue(send.isEnabled)
    try await markSyncPoint()
    tap(send)
    if variant == "keyboard" {
      // The field retains identity after Send: dismiss while the copy is moving.
      composer.swipeDown(velocity: .fast)
    }
    try await Task.sleep(for: .seconds((variant == "keyboard" ? 4 : 2) / LabCompare.configuredTimeScale))
    try await markSyncEnd()
    if variant == "keyboard" { XCTAssertFalse(app.keyboards.firstMatch.exists) }
    let trace = app.descendants(matching: .any)["sent-image-trace"].firstMatch
    if trace.exists, let value = trace.value as? String, value.count > 4 {
      let attachment = XCTAttachment(string: value)
      attachment.name = "sent-flight-\(variant)-\(LabCompare.side ?? "test")"
      attachment.lifetime = .keepAlways
      add(attachment)
      if LabCompare.side != "before" {
        let data = try XCTUnwrap(value.data(using: .utf8))
        let frames = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[Double]])
        XCTAssertEqual(Set(frames.map { $0[0] }).count, count)
        for index in 0..<count {
          let landing = try XCTUnwrap(frames.last { $0[0] == Double(index) })
          for component in 0..<4 {
            XCTAssertEqual(landing[2 + component], landing[6 + component], accuracy: 0.001, "Landing must meet the live slot")
            if landing.count >= 19 {
              XCTAssertEqual(landing[11 + component], landing[15 + component], accuracy: 0.001, "Presented copy must meet the presented slot on handoff")
            }
          }
        }
      }
    } else if LabCompare.side != "before" {
      XCTFail("No sent-photo frames recorded: \(trace.exists ? trace.value as? String ?? "nil" : "missing trace")")
    }
    let composerTrace = app.descendants(matching: .any)["composer-send-trace"].firstMatch
    if composerTrace.exists, let value = composerTrace.value as? String, value.count > 4 {
      let attachment = XCTAttachment(string: value)
      attachment.name = "composer-send-\(variant)-\(LabCompare.side ?? "test")"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    capture("sent-flight-\(variant)")
  }

  /// Kit's phone: 1 and 3 photos, sent with the keyboard up and down, each
  /// flies from its composer slot and lands on the sent message's image.
  func testSentPhotosLandWithKeyboardUpAndDown() async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: ProcessInfo.processInfo.environment["SENT_FLIGHT_MODE"] ?? "markdown")
    let switches = ProcessInfo.processInfo.environment["SENT_FLIGHT_SWITCH"] == "1"
    if switches { _ = try await fixture(path: "/lab/other-session", body: ["action": "add"]) }
    launch(arguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + [
      "-lab-photo-fixture", "-lab-sent-image-trace", "-lab-scroll-trace", "-voice-mode-enabled", "<false/>",
    ])
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    let title = app.buttons["session-title"]
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      let row = drawerRow("ses_approval_root")
      if !row.waitForExistence(timeout: 2) || !row.isHittable { try await openDrawer() }
      tap(row)
    }
    if switches {
      // Kit moves between sessions all day: send after leaving and coming back.
      try await openDrawer()
      tap(drawerRow("ses_lab_other_upload"))
      try await waitUntil(timeout: 10) { title.label.hasPrefix("Upload tests") }
      try await Task.sleep(for: .milliseconds(800))
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
      try await waitUntil(timeout: 10) { title.label.hasPrefix("Session rendering lab") }
      try await Task.sleep(for: .milliseconds(800))
    }
    let composer = app.descendants(matching: .any)["session-composer"].firstMatch
    let trace = app.descendants(matching: .any)["sent-image-trace"].firstMatch
    // Text-only sends first: where a sent row settles above the composer.
    let cases = [(0, true, true, false), (0, false, true, false),
                 (1, true, false, false), (1, false, false, false), (2, true, false, true), (1, true, true, false),
                 (3, true, false, false), (3, false, false, false), (3, false, true, false)]
    var refusedOnce = false
    var textGaps: [Bool: CGFloat] = [:]
    var report: [String] = []
    for (count, keyboard, text, viewed) in cases {
      let name = "\(count)-\(keyboard ? "keyboard" : "no-keyboard")\(text ? "-text" : "")\(viewed ? "-viewed" : "")"
      // Keyboard-down sends open + without ever raising the keyboard.
      if keyboard || text {
        // A long transcript's scroll-to-hittable recovery can't reach the field.
        press(answerField(named: "Message"))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), name)
      } else if app.keyboards.firstMatch.exists {
        transcriptList.swipeDown(velocity: .slow)
      }
      if count == 0 {
        answerField(named: "Message").typeText("Plain")
        if !keyboard {
          transcriptList.swipeDown(velocity: .slow)
          XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), name)
        }
        try await waitUntilStill([composer])
        press(app.buttons["Send message"])
        let gap = try await sentRowPath(above: composer, photos: false, name: name, report: &report)
        textGaps[keyboard] = gap
        try await waitForLab("idle", timeout: 40) { $0["running"] as? Bool == false && $0["promptRunning"] as? Bool != true }
        try await Task.sleep(for: .seconds(1))
        continue
      }
      press(app.buttons["attachment-menu-button"])
      let photos = app.buttons["Photos"]
      XCTAssertTrue(photos.waitForExistence(timeout: 5), name)
      press(photos)
      let grid = app.descendants(matching: .any)["plus-photo-grid"].firstMatch
      XCTAssertTrue(grid.waitForExistence(timeout: 5), name)
      try await waitUntilStill([grid])
      for index in 0..<count { app.buttons["plus-photo-lab-photo-\(index)"].tapDrawn() }
      press(app.buttons["plus-photo-add"])
      XCTAssertTrue(app.buttons["remove-pending-attachment-\(count - 1)"].waitForExistence(timeout: 10), name)
      if viewed, app.buttons["pending-attachment-0"].exists {
        // Looked at full screen first, then put away.
        try await waitUntilStill([composer])
        app.buttons["pending-attachment-0"].coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.6)).tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), name)
        try await Task.sleep(for: .seconds(1))
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5), name)
        try await Task.sleep(for: .seconds(1))
      }
      if keyboard || text {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), name)
      }
      if text { answerField(named: "Message").typeText("Photos") }
      if !keyboard, app.keyboards.firstMatch.exists {
        transcriptList.swipeDown(velocity: .slow)
        let gone = NSPredicate(format: "exists == false")
        let wait = XCTNSPredicateExpectation(predicate: gone, object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter().wait(for: [wait], timeout: 5), .completed, name)
      }
      try await waitUntilStill([composer])
      try await markSyncPoint()
      // One status button per failed row; its label isn't always exposed as a static text.
      let failedSends = app.buttons.matching(identifier: "failed-send-status")
      let failedBefore = failedSends.count
      press(app.buttons["Send message"])
      let gap = try await sentRowPath(above: composer, photos: true, name: name, report: &report)
      // The lab refuses prompts past its body cap (3 fixture photos): from then
      // on rows carry Retry or Waiting lines instead of Working beneath them.
      refusedOnce = refusedOnce || failedSends.count > failedBefore
      if LabCompare.side != "before", !refusedOnce, let text = textGaps[keyboard] {
        // No room left behind for the photos that just left the composer.
        XCTAssertEqual(gap, text, accuracy: 2, "\(name): the sent row settles where a text send does")
      }
      try await Task.sleep(for: .seconds(0.5 / LabCompare.configuredTimeScale))
      let value = trace.exists ? trace.value as? String ?? "" : ""
      let attachment = XCTAttachment(string: value)
      attachment.name = "sent-flight-\(name)-\(LabCompare.side ?? "test")"
      attachment.lifetime = .keepAlways
      add(attachment)
      if LabCompare.side != "before" {
        let frames = try XCTUnwrap(
          value.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[Double]] },
          "\(name): no sent-photo frames recorded"
        )
        XCTAssertEqual(Set(frames.map { $0[0] }).count, count, "\(name): every photo flies")
        for index in 0..<count {
          let path = frames.filter { $0[0] == Double(index) }
          XCTAssertGreaterThan(path.count, 8, "\(name): photo \(index) moves over several frames")
          let start = try XCTUnwrap(path.first), landing = try XCTUnwrap(path.last)
          XCTAssertLessThan(landing[3], start[3] - 40, "\(name): photo \(index) rises into the transcript")
          for component in 0..<4 {
            XCTAssertEqual(landing[2 + component], landing[6 + component], accuracy: 0.001, "\(name): photo \(index) meets its slot")
          }
        }
      }
      // The next send must land in the transcript, not steer a running reply.
      try await waitForLab("idle", timeout: 40) { $0["running"] as? Bool == false && $0["promptRunning"] as? Bool != true }
      try await Task.sleep(for: .seconds(1))
    }
    try await markSyncEnd()
    let summary = XCTAttachment(string: report.joined(separator: "\n"))
    summary.name = "sent-row-gaps-\(LabCompare.side ?? "test")"
    summary.lifetime = .keepAlways
    add(summary)
  }

  /// The sent row's drawn bottom against the composer's drawn top, every
  /// frame from Send (`sent-row-trace`): where it comes to rest, and how far
  /// past that it went on the way. Returns the resting gap.
  private func sentRowPath(above composer: XCUIElement, photos: Bool, name: String, report: inout [String]) async throws -> CGFloat {
    try await Task.sleep(for: .seconds(1.6 / LabCompare.configuredTimeScale))
    let trace = app.descendants(matching: .any)["sent-row-trace"].firstMatch
    let value = trace.exists ? trace.value as? String ?? "" : ""
    let frames = try XCTUnwrap(
      value.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[Double]] },
      "\(name): no sent-row frames"
    ).filter { $0[1] > 0 && $0[2] > 0 }
    let last = try XCTUnwrap(frames.last, "\(name): the sent row never drew")
    let gaps = frames.map { $0[2] - $0[1] }
    let settled = CGFloat(last[2] - last[1])
    let widest = CGFloat(gaps.max() ?? Double(settled))
    func at(_ ms: Double) -> String {
      guard let f = frames.first(where: { $0[0] >= ms }) else { return "-" }
      return "\(Int(ms))ms gap \(Int((f[2] - f[1]).rounded())) h \(Int(f[3].rounded()))/\(Int(f[4].rounded())) placed \(Int(f[5].rounded())) inset \(Int(f[6].rounded()))"
    }
    let line = "\(name): rests \(Int(settled.rounded())) pt above the composer, widest \(Int(widest.rounded())) pt "
      + "(overshoot \(Int((widest - settled).rounded())) pt); "
      + [0, 150, 300, 450, 600, 800, 1000, 1300].map(at).joined(separator: "; ")
    report.append(line)
    print("[sent-gap] \(line)")
    if LabCompare.side != "before" {
      XCTAssertLessThan(widest - settled, 3, "\(name): the sent row rises past its resting place")
    }
    return settled
  }

  /// Taps where `element` draws: some lab sessions report the composer's
  /// controls unhittable, and `tap(_:)`'s recovery scrolls instead.
  private func press(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(element.waitForExistence(timeout: 5), "\(element)", file: file, line: line)
    element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() // tap-target: ok the long lab session reports the composer unhittable; tap audits cover its targets
  }
}
