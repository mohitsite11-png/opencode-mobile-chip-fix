import XCTest

extension LabCompareTests {
  /// Kit's Scrawl (Oct 21): tapping the mic and × folds the composer into
  /// the dictation bar and back, keyboard down once, then keyboard up twice,
  /// without the card jumping or a clipped field showing mid-fold. Under
  /// `-lab-expand-trace` each fold and unfold is traced frame by frame
  /// (`ms,top,height,bottom,inputY,inputAlpha,barY,barAlpha,capsuleTop,capsuleHeight`).
  func testDictationFoldKeyboard() async throws {
    dictates = true
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-expand-trace"])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    let dismissReport = app.buttons["Dismiss report banner"]
    if dismissReport.exists { dismissReport.tapDrawn() }
    let mic = app.buttons["Dictate message"]
    let cancel = button("Cancel dictation")
    let composer = app.descendants(matching: .any)["session-composer"]
    let trace = app.descendants(matching: .any)["composer-expand-trace"]
    let origin = app.coordinate(withNormalizedOffset: .zero)
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    try await waitUntilStill([mic])
    // Warm the scope's Metal pipeline before the marks.
    origin.withOffset(CGVector(dx: mic.frame.midX, dy: mic.frame.midY)).tap()
    XCTAssertTrue(cancel.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(400))
    cancel.tapDrawn()
    try await waitUntil(timeout: 3) { !cancel.exists }
    try await Task.sleep(for: .seconds(1))
    let scale = max(0.1, LabCompare.configuredTimeScale)
    var traces: [String] = []
    func record(_ label: String) {
      let value = trace.value as? String ?? ""
      for phase in value.split(separator: "|") where phase.hasPrefix("fold:") || phase.hasPrefix("unfold:") {
        traces.append("\(label) \(phase)")
      }
    }
    for (index, keyboardUp) in [false, true, true].enumerated() {
      if keyboardUp, !app.keyboards.firstMatch.exists {
        tap(message)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        try await waitUntilStill([composer])
        try await Task.sleep(for: .milliseconds(500))
      }
      try await waitUntilStill([mic])
      let micPoint = origin.withOffset(CGVector(dx: mic.frame.midX, dy: mic.frame.midY))
      let label = "\(index)-\(keyboardUp ? "keyboard" : "no-keyboard")"
      try await markSyncPoint()
      micPoint.tap()
      XCTAssertTrue(cancel.waitForExistence(timeout: 3))
      try await Task.sleep(for: .seconds(max(1.2, 1.1 / scale)))
      record(label)
      let cancelPoint = origin.withOffset(CGVector(dx: cancel.frame.midX, dy: cancel.frame.midY))
      try await markSyncPoint()
      cancelPoint.tap()
      try await Task.sleep(for: .seconds(max(1.2, 1.1 / scale)))
      record(label)
    }
    try await markSyncEnd()
    let text = traces.joined(separator: "\n")
    print("DICTATION-FOLD-TRACE-BEGIN\n\(text)\nDICTATION-FOLD-TRACE-END")
    let attachment = XCTAttachment(string: text)
    attachment.name = "dictation-fold-trace"
    attachment.lifetime = .keepAlways
    add(attachment)
    // The card (the capsule's laid-out frame: its glass, and what stacks
    // above it) and the composer inside it are one shape every frame, and
    // it moves at most 4 pt per 120 Hz frame. Frames the simulator drops
    // (gaps over 20 ms of animation time) aren't layout jumps. Only the
    // build under test traces; older builds record video alone.
    guard LabCompare.side != "before" else { return }
    XCTAssertFalse(traces.isEmpty, "The fold trace is empty")
    for line in traces {
      let rows = line.split(separator: " ").dropFirst(2).map { $0.split(separator: ",").compactMap { Double($0) } }
      for row in rows where row.count == 10 && row[8] > 0 {
        XCTAssertEqual(row[8], row[1], accuracy: 1, "\(line.prefix(24)): the card left the composer at \(row[0]) ms")
      }
      for (a, b) in zip(rows, rows.dropFirst()) where a.count == 10 && b.count == 10 && a[8] > 0 && b[8] > 0 && b[0] - a[0] <= 20 {
        let frames = max((b[0] - a[0]) / (1000 / 120), 1)
        for (index, name) in [(1, "composer top"), (3, "composer bottom"), (8, "card top")] {
          XCTAssertLessThanOrEqual(abs(b[index] - a[index]) / frames, 4.5,
            "\(line.prefix(24)): \(name) jumped \(b[index] - a[index]) pt at \(b[0]) ms")
        }
      }
    }
  }
}
