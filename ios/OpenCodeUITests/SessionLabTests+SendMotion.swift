import XCTest

/// A send from the bottom flies the composer's text into its bubble as one
/// motion (docs/transcript.md, Sends and pending messages), followed frame by
/// frame from what's drawn: the flight's copy (`send_flight_trace` under
/// `-lab-promotion-trace`) and the sent row against the composer's top
/// (`sent-row-trace` under `-lab-sent-image-trace`).
extension SessionLabTests {
  /// One line and three, with the keyboard up and down, the reply waiting or
  /// arriving mid-flight, and with a photo: the copy and the bubble it lands
  /// on never jump, stall, or turn back, the photo rides with the words, and
  /// the row lands resting on the composer. The
  /// lab's sends open a new day, so each lands under a time stamp that
  /// starts its bubble below the composer's words.
  func testSendFliesIntoItsBubbleInOneMotion() async throws {
    let short = "Ship it"
    let long = "Before you ship it, check the retry delay on the upload path, the cache key for the thumbnails, and the copy on the empty state"
    var findings: [String] = []
    let cases = ProcessInfo.processInfo.environment["SEND_MOTION_CASES"].map { Set($0.split(separator: ",").map(String.init)) }
    let runs = [("up-short", short, true, 15000), ("up-long", long, true, 15000), ("down-long", long, false, 15000), ("up-reply", short, true, 250), ("down-reply", long, false, 250),
                ("up-photo", short, true, 15000)]
      .filter { cases?.contains($0.0) ?? true }
    for (name, text, keyboard, delay) in runs {
      let photo = name.hasSuffix("photo")
      try await startLab(
        "long",
        launchArguments: interfaceStyleArguments("dark") + ["-lab-promotion-trace", "-lab-sent-image-trace", "-lab-scroll-trace"]
          + (photo ? ["-lab-pasteboard-image"] : [])
      )
      let last = app.staticTexts["Detail 12"]
      XCTAssertTrue(last.waitForExistence(timeout: 10))
      try await waitUntil(timeout: 5) { last.isHittable && !self.button("Scroll to latest").exists }
      // The reply waits, so only the send moves the list.
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": delay])
      let message = answerField(named: "Message")
      tap(message)
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
      if photo {
        tap(attachmentMenuButton)
        let paste = app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        try await Task.sleep(for: .milliseconds(600))
        tap(paste)
        XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
        if !app.keyboards.firstMatch.exists { tap(message) }
      }
      message.typeText(text)
      try await Task.sleep(for: .seconds(1))
      if !keyboard {
        let composer = app.descendants(matching: .any)["session-composer"].frame
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: composer.midX, dy: composer.minY + 24))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 80)), withVelocity: .fast, thenHoldForDuration: 0)
        try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
        try await Task.sleep(for: .seconds(1.2))
      }
      let send = button("Send message")
      try await waitUntil(timeout: 3) { send.isEnabled }
      try await markSyncPoint()
      send.tap()
      // Untouched until the row's trace (1.4 s) and the flight have landed:
      // accessibility queries stall the frames being measured.
      try await Task.sleep(for: .seconds(2))
      if name == runs.last?.0 { try await markSyncEnd() }
      var flight: [[Double]] = []
      for _ in 0..<30 {
        flight = try await labMarks().last { $0.name == "send_flight_trace" }?.values["frames"] as? [[Double]] ?? []
        if !flight.isEmpty { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      let rowTrace = app.descendants(matching: .any)["sent-row-trace"].firstMatch
      let rowJSON = rowTrace.exists ? ((rowTrace.value as? String) ?? "[]") : "[]"
      let row = (try? JSONSerialization.jsonObject(with: Data(rowJSON.utf8))) as? [[Double]] ?? []
      let marks = try await labMarks().filter { !["transcript_snapshot", "send_flight_trace"].contains($0.name) }
        .map { "\($0.t) \($0.name)" }
      for (label, frames) in [("flight", flight), ("row", row)] {
        let body = frames.map { $0.map { String(format: "%.1f", $0) }.joined(separator: ",") }.joined(separator: "\n")
        print("SEND-MOTION \(name) \(label)\n\(body)\nSEND-MOTION-END")
        let attachment = XCTAttachment(string: body)
        attachment.name = "send-\(name)-\(label)"
        attachment.lifetime = .keepAlways
        add(attachment)
      }
      print("SEND-MOTION \(name) marks\n\(marks.suffix(40).joined(separator: "\n"))\nSEND-MOTION-END")
      findings += Self.sendMotionFindings(flight: flight, row: row, replyMovesOn: delay < 1000).map { "\(name): \($0)" }
      if photo { findings += (Self.flightFindings(flight) + Self.photoFindings(flight)).map { "\(name): \($0)" } }
      capture("send-motion-\(name)")
    }
    // The build before a fix shows what it fixes: logged, not failed.
    if !findings.isEmpty {
      if LabCompare.side == "before" { print("SEND-MOTION findings\n\(findings.joined(separator: "\n"))\nSEND-MOTION-END") }
      else { XCTFail(findings.joined(separator: "\n")) }
    }
  }

  /// The photo above the words (the flight's attachments, column 4) rides
  /// with them: never lower than it started, its speed never turning a
  /// corner in a frame.
  static func photoFindings(_ flight: [[Double]]) -> [String] {
    let tiles = flight.filter { $0.count > 4 && $0[4] >= 0 }.map { [$0[0], $0[4]] }
    guard tiles.count > 8 else { return ["the photo didn't fly (\(tiles.count) frames)"] }
    var findings: [String] = []
    let report = motionReport(tiles, column: 1)
    if report.corner > 4.5 { findings.append(String(format: "the photo's speed turned a corner of %.1f pt/frame in a frame (%@)", report.corner, report.detail)) }
    if report.reversal > 0.5 { findings.append(String(format: "the photo turned back %.1f pt (%@)", report.reversal, report.detail)) }
    let dip = (tiles.map { $0[1] }.max() ?? 0) - tiles[0][1]
    if dip > 0.5 { findings.append(String(format: "the photo dipped %.1f pt toward the composer before rising", dip)) }
    return findings
  }

  /// Flight columns `[ms, progress, copyY, copyAlpha, attachmentsY,
  /// attachmentsAlpha, bubbleY, lift]`; row columns `[ms, rowBottom, composerTop,
  /// composerHeight, targetComposerHeight, placedObstruction, insetBottom]`.
  /// With `replyMovesOn`, the reply carries the list on past the landing,
  /// so only the copy is judged.
  static func sendMotionFindings(flight: [[Double]], row: [[Double]], replyMovesOn: Bool = false) -> [String] {
    guard flight.count > 8 else { return ["the send didn't fly (\(flight.count) frames)"] }
    var findings: [String] = []
    // The copy: one smooth rise, never a frame that stands out, never back.
    // A reply that moves on speeds the list up under the copy as it lands
    // (and the trace ends mid-push), so there only its direction is judged.
    let copy = motionReport(flight, column: 2)
    if copy.jump > 3, !replyMovesOn { findings.append(String(format: "the flying copy changed speed by %.1f pt in a frame (%@)", copy.jump, copy.detail)) }
    if copy.reversal > 0.5 { findings.append(String(format: "the flying copy turned back %.1f pt (%@)", copy.reversal, copy.detail)) }
    // Its speed never turns a corner in a frame (held still, then off at
    // the list's pace). The spring and the list alone change it by up to
    // about 4 pt a frame.
    if copy.corner > 4.5, !replyMovesOn { findings.append(String(format: "the flying copy's speed turned a corner of %.1f pt/frame in a frame (%@)", copy.corner, copy.detail)) }
    // It never waits for the bubble: past the first frame, it is on its way
    // even while the bubble is still below where it left.
    let departure = flight[0][2]
    if let waiting = flight.dropFirst().first(where: { $0.count > 6 && $0[6] > departure + 0.5 && $0[1] <= 0 }) {
      findings.append(String(format: "the flying copy waited for its bubble (still at %.0f ms)", waiting[0]))
    }
    // It rises from the composer: no frame draws it lower than it left.
    let dip = (flight.map { $0[2] }.max() ?? 0) - flight[0][2]
    if dip > 0.5 { findings.append(String(format: "the flying copy dipped %.1f pt toward the composer before rising", dip)) }
    if replyMovesOn { return findings }
    // Landed in about half a second (the old wait for the bubble took 0.7 s).
    if let landed = flight.last?.first, landed > 650 { findings.append(String(format: "the flight took %.0f ms to land", landed)) }
    // The bubble it lands on, carried by the list: no step, no turn. The
    // follower's glide opens at up to 5 pt per frame per frame here.
    let bubble = motionReport(flight, column: 6)
    if bubble.jump > 6 { findings.append(String(format: "the bubble under the flight changed speed by %.1f pt in a frame (%@)", bubble.jump, bubble.detail)) }
    if bubble.reversal > 0.5 { findings.append(String(format: "the bubble under the flight turned back %.1f pt (%@)", bubble.reversal, bubble.detail)) }
    // Landed: the row rests on the composer's top, the resting gap apart.
    if let rest = row.last(where: { $0.count > 2 && $0[1] >= 0 && $0[2] >= 0 }) {
      let gap = rest[2] - rest[1]
      if gap < -1 || gap > 40 { findings.append(String(format: "the row came to rest %.1f pt from the composer", gap)) }
    } else {
      findings.append("no sent-row trace")
    }
    return findings
  }
}
