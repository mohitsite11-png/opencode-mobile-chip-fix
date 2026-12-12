import XCTest

/// Grouped steering runs promote in one motion, alone or back to back.
extension SessionLabTests {
  /// Steering messages in a row read as one run (D-44, Grouped Corners): one
  /// Steering label over the first, and every surface of the run, a sent
  /// image included, 4 pt from the next. The agent takes the first: it moves
  /// up past Working in one motion while the label stays over the rest, then
  /// takes the rest. `TEST_RUNNER_GROUPED_STEERING_CAPTURE_ONLY=1` only paces
  /// the run, so lab-compare can play it on a build from before runs.
  func testGroupedSteeringRunPromotesInOneMotion() async throws {
    try await groupedSteeringRun()
  }

  /// The same run taken 60 ms apart: each promotion overtakes the last
  /// mid-spring and starts from where its rows are drawn.
  func testGroupedSteeringRunBackToBack() async throws {
    try await groupedSteeringRun(backToBack: true)
  }

  private func groupedSteeringRun(backToBack: Bool = false) async throws {
    let captureOnly = ProcessInfo.processInfo.environment["GROUPED_STEERING_CAPTURE_ONLY"] == "1"
    let measures = !captureOnly
    try await startLab(
      "tool-running",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-promotion-trace", "-lab-pasteboard-image"]
    )
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 8))
    let send = button("Send message")
    let texts = ["Are there other ways of getting this onto my phone?", "Like this one, but on my phone.", "When I am not at my computer."]
    for (index, text) in texts.enumerated() {
      // A tap on the field while it has the keyboard opens the edit menu instead.
      if !app.keyboards.firstMatch.exists { tap(message) }
      if index == 1 {
        // The second carries an image, which joins the run's surfaces.
        tap(attachmentMenuButton)
        let paste = app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        try await Task.sleep(for: .milliseconds(600))
        tap(paste)
        XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
        if !app.keyboards.firstMatch.exists { tap(message) }
      }
      message.typeText(text)
      try await waitUntil(timeout: 4) { send.label == "Steer message" && send.isEnabled }
      try await markSyncPoint()
      tap(send)
      XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 4))
      try await Task.sleep(for: .milliseconds(900))
    }
    // Down with the keyboard, so the whole run shows.
    let composer = app.descendants(matching: .any)["session-composer"]
    let start = composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)))
    try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists }
    let rows = texts.map { app.staticTexts[$0] }
    try await waitUntilAboveComposer(rows[2])
    let steering = app.staticTexts.matching(NSPredicate(format: "label == %@", "Steering"))
    let image = app.buttons["Open attached image"]
    // Each promotion is measured from rest: the list has finished riding
    // down as the keyboard left.
    try await waitUntilStill(rows + [image])
    if !captureOnly { XCTAssertEqual(steering.count, 1, "One Steering label for the run") }
    if measures {
      XCTAssertTrue(image.exists)
      // A bubble's element is the bubble itself.
      XCTAssertEqual(image.frame.minY - rows[0].frame.maxY, 4, accuracy: 1, "The image sits 4 pt under the first bubble")
      XCTAssertEqual(rows[1].frame.minY - image.frame.maxY, 4, accuracy: 1, "The second bubble sits 4 pt under its image")
      XCTAssertEqual(rows[2].frame.minY - rows[1].frame.maxY, 4, accuracy: 1, "The third bubble sits 4 pt under the second")
    }
    capture("grouped-steering-standard-waiting")

    let tracesBefore = try await labMarks().filter { $0.name == "promotion_trace" }.count
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/queue-tail", body: [
      "count": 0, "promotionDelayMs": 0, "admissionDelayMs": 0, "promotionIntervalMs": backToBack ? Int(ProcessInfo.processInfo.environment["GROUPED_STEERING_INTERVAL_MS"] ?? "60") ?? 60 : 2_500,
    ])
    // Taken, the first leaves the run: the label moves on to the second.
    if !backToBack {
      try await waitUntil(timeout: 4) { steering.firstMatch.exists && steering.firstMatch.frame.minY > rows[0].frame.maxY }
      try await Task.sleep(for: .milliseconds(1_100))
    }
    if !captureOnly, !backToBack {
      // The label stayed with the run, now over its new first message.
      XCTAssertEqual(steering.count, 1, "The run keeps one Steering label")
      XCTAssertLessThan(steering.firstMatch.frame.maxY, image.frame.minY)
    }
    if measures, !backToBack {
      XCTAssertLessThan(rows[0].frame.maxY, workingLine.frame.minY, "The first message moved up past Working")
      XCTAssertGreaterThan(steering.firstMatch.frame.minY, workingLine.frame.maxY)
    }
    capture("grouped-steering-standard-first-taken")

    try await waitUntil(timeout: 6) { !steering.firstMatch.exists }
    try await Task.sleep(for: .milliseconds(1_200))
    if measures {
      // Delivered, the run keeps its 4 pt spacing above Working.
      XCTAssertEqual(image.frame.minY - rows[0].frame.maxY, 4, accuracy: 1)
      XCTAssertEqual(rows[1].frame.minY - image.frame.maxY, 4, accuracy: 1)
      XCTAssertEqual(rows[2].frame.minY - rows[1].frame.maxY, 4, accuracy: 1)
      XCTAssertLessThan(rows[2].frame.maxY, workingLine.frame.minY)
    }
    // Every promotion is one motion: the first leaving the waiting run, the
    // second and third joining the delivered run above Working.
    var traces: [[[Double]]] = []
    for _ in 0..<30 {
      traces = try await labMarks().filter { $0.name == "promotion_trace" }.dropFirst(tracesBefore)
        .map { $0.values["frames"] as? [[Double]] ?? [] }
      if traces.count >= 3 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let applies = try await labMarks().filter { ["snapshot_apply", "promotion_started", "promotion_trace"].contains($0.name) }
      .map { mark in "\(mark.t) \(mark.name) " + ["changed", "inserted", "removed"].map { "\($0)=\(mark.values[$0] ?? "-")" }.joined(separator: " ") }
    let appliesAttachment = XCTAttachment(string: applies.joined(separator: "\n"))
    appliesAttachment.name = "grouped-steering-applies"
    appliesAttachment.lifetime = .keepAlways
    add(appliesAttachment)
    for (index, trace) in traces.enumerated() {
      let attachment = XCTAttachment(string: trace.map { $0.map { String(format: "%.1f", $0) }.joined(separator: ",") }.joined(separator: "\n"))
      attachment.name = "grouped-steering-trace-\(index + 1)"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    // The motion of each promotion.
    if !captureOnly, !backToBack {
      XCTAssertEqual(traces.count, 3, "A trace of each promotion")
      for (index, trace) in traces.enumerated() {
        XCTAssertGreaterThan(trace.count, 20, "A trace of promotion \(index + 1)")
        let inContent = trace.map { frame -> [Double] in
          guard frame.count > 4 else { return frame }
          return [frame[0], frame[1] < 0 ? -1 : frame[1] + frame[4], frame[2], frame[3] < 0 ? -1 : frame[3] + frame[4], frame[4]]
        }
        // A snap (a row's change landing at once) shows as 10 to 60 pt in a
        // frame. Two rows changing their place in the runs at once (one
        // leaving the waiting run, the next taking its label) add a few points
        // of unevenness while the hosted rows' content catches up (3 to 7 pt
        // on the simulator); the one-message test keeps its 2 pt.
        let allowed: Double = 8
        for (name, column) in [("bubble", 1), ("Working", 3)] {
          let report = Self.motionReport(inContent, column: column)
          XCTAssertLessThanOrEqual(report.jump, allowed, "Promotion \(index + 1): the \(name) changed speed by \(report.jump) pt in a frame (\(report.detail))")
          XCTAssertLessThanOrEqual(report.reversal, 0.5, "Promotion \(index + 1): the \(name) turned back \(report.reversal) pt (\(report.detail))")
        }
      }
    }
    if !captureOnly {
      XCTAssertEqual(traces.count, 3, "A trace of each promotion")
      // Inside the row, per drawn frame: the content tracks the row (no
      // step of more than a few points against it), opacity never steps,
      // the content starts changing with the move, not after it, and each
      // promotion's leaving label is covered by the bubble rising under it.
      for (index, trace) in traces.enumerated() {
        // Overtaken, a promotion's trace ends early, its label maybe still
        // leaving.
        for finding in Self.inRowFindings(trace, expectsLeavingLabel: !backToBack) {
          XCTFail("Promotion \(index + 1): \(finding)")
        }
      }
      // The image's send flight: it lands with the bubble, drawn as the row
      // draws it, with no step at the end.
      let flights = try await labMarks().filter { $0.name == "send_flight_trace" }
        .map { $0.values["frames"] as? [[Double]] ?? [] }
        .filter { frames in frames.contains { $0.count > 5 && $0[5] >= 0 } }
      XCTAssertFalse(flights.isEmpty, "The image's send flight was traced")
      for frames in flights {
        for finding in Self.flightFindings(frames) { XCTFail("Image send flight: \(finding)") }
      }
    }
    capture("grouped-steering-standard-all-taken")
    try await markSyncEnd()
  }
}
