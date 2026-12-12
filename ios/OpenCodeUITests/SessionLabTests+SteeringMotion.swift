import XCTest

/// Steering, frame by frame (`-lab-motion-trace`): sending while the agent
/// is Working, the steering message promoting past Working, a queued
/// message, a run of steering messages, deleting or moving one to the
/// queue, the keyboard leaving and coming back while one waits, the New
/// divider on screen, and a reply streaming through a promotion. Each case
/// fails on what `MotionAuditDetector` calls an error, on a row whose
/// opacity drops and comes back while it holds still (a flash), and on a
/// row that leaves the screen for a few frames and comes back where it was
/// (a blank frame). `STEERING_MOTION_CASES=steer,run` runs some;
/// `STEERING_MOTION_OUT` keeps each case's frames.
extension SessionLabTests {
  func testSteeringIsSmooth() async throws {
    let all = ["steer", "keyboard-down", "keyboard-moves", "run", "queued", "delete", "move-to-queue", "divider", "reply-mid-promotion"]
    let picked = ProcessInfo.processInfo.environment["STEERING_MOTION_CASES"]?.split(separator: ",").map(String.init) ?? all
    var failures: [String] = []
    // One case's setup failing still leaves the others' findings
    // (`startLab` turns this off; each case turns it back on).
    for name in all where picked.contains(name) {
      var started = Date()
      print("STEERING-CASE \(name) start \(Int(started.timeIntervalSince1970 * 1000))")
      do {
        // The lab's launch and the session opening aren't steering.
        started = try await steeringCase(name)
      } catch {
        failures.append("\(name): \(error)")
      }
      try await Task.sleep(for: .milliseconds(1_200))
      print("STEERING-CASE \(name) end \(Int(Date().timeIntervalSince1970 * 1000))")
      let (frames, raw) = try await steeringFrames(since: started)
      if let directory = ProcessInfo.processInfo.environment["STEERING_MOTION_OUT"], !directory.isEmpty {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: raw).write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).json"))
      }
      let findings = Self.steeringFindings(in: frames, removedByMenu: ["delete", "move-to-queue"].contains(name))
      let report = MotionAuditDetector.report(scenario: name, frames: frames, findings: MotionAuditDetector.findings(in: frames))
      let attachment = XCTAttachment(string: report + "\n" + findings.joined(separator: "\n"))
      attachment.name = "steering-motion-\(name)"
      attachment.lifetime = .keepAlways
      add(attachment)
      if frames.count < 30 { failures.append("\(name): \(frames.count) frames traced") }
      failures += findings.map { "\(name): \($0)" }
      print("STEERING-CASE \(name) findings \(findings.count)")
      findings.forEach { print("STEERING-FINDING \(name): \($0)") }
    }
    if !failures.isEmpty { XCTFail("Steering motion:\n" + failures.joined(separator: "\n")) }
  }

  // MARK: Cases

  /// Sets up and plays one case; returns when its steering began.
  private func steeringCase(_ name: String) async throws -> Date {
    let arguments = interfaceStyleArguments("dark") + ["-lab-motion-trace", "-lab-promotion-trace"]
      + (name == "run" ? ["-return-key-sends", "<true/>"] : [])
    let holding: [String: Any] = ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0]
    let release: [String: Any] = ["count": 0, "promotionDelayMs": 0, "admissionDelayMs": 0]
    let message = answerField(named: "Message")
    let send = button("Send message")
    func type(_ text: String) async throws {
      if !app.keyboards.firstMatch.exists { tap(message) }
      message.typeText(text)
      try await waitUntil(timeout: 4) { send.label == "Steer message" && send.isEnabled }
    }
    func steer(_ text: String) async throws {
      try await type(text)
      tap(send)
      XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 4), "\(name): \(text) shows")
      try await waitUntilAboveComposer(app.staticTexts[text])
    }
    func promote(after: Double = 2.5, spacedMs: Int = 0) async throws {
      _ = try await fixture(path: "/lab/queue-tail", body: release.merging(["promotionIntervalMs": spacedMs]) { $1 })
      try await waitUntil(timeout: 5) { !self.app.staticTexts["Steering"].exists }
      try await Task.sleep(for: .seconds(after))
    }
    func dismissKeyboard() async throws {
      let composer = app.descendants(matching: .any)["session-composer"]
      let start = composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)))
      try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists }
    }
    func hold(_ text: String, choose action: String) async throws {
      let bubble = app.staticTexts[text]
      bubble.press(forDuration: 0.8)
      let choice = app.buttons[action]
      XCTAssertTrue(choice.waitForExistence(timeout: 3), "\(name): \(action) offered")
      try await Task.sleep(for: .milliseconds(600))
      choice.tap()
    }

    /// Away in another session while a long reply arrives, then back through
    /// the drawer: leaving seeds what was seen, so it lands on New.
    func returnToNew() async throws {
      _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
      try await Task.sleep(for: .seconds(1))
      for (session, arrives) in [("ses_lab_other_upload", true), ("ses_approval_root", false)] {
        tap(button("Open sessions"))
        let row = drawerRow(session)
        try await waitUntil(timeout: 8) { row.exists && row.isHittable }
        try await waitUntilStill([row])
        row.tapDrawn()
        try await Task.sleep(for: .seconds(1.5))
        if arrives { _ = try await fixture(path: "/lab/catch-up", body: ["shape": "long"]) }
      }
      let shows = app.descendants(matching: .any)["transcript-new-messages"].waitForExistence(timeout: 8)
      // MotionAuditTests' divider returns miss it the same way in the lab.
      XCTExpectFailure("The lab's long return lands without New", strict: false) {
        XCTAssertTrue(shows, "the New divider shows")
      }
      try await Task.sleep(for: .seconds(1.5))
    }

    switch name {
    case "divider", "reply-mid-promotion":
      // Steering needs a run: the long session streams a reply for one.
      try await startLab("long", launchArguments: arguments)
      continueAfterFailure = true
      XCTAssertTrue(text(containing: "Detail 12").waitForExistence(timeout: 10))
      if name == "divider" { try await returnToNew() }
      try await Task.sleep(for: .milliseconds(800))
      let steering = Date()
      _ = try await fixture(path: "/lab/queue-tail", body: holding)
      _ = try await fixture(path: "/lab/window-stream", body: ["durationMs": 12_000, "intervalMs": name == "divider" ? 1_000 : 150])
      try await Task.sleep(for: .milliseconds(500))
      try await steer("Steer this past the stream")
      try await Task.sleep(for: .milliseconds(800))
      try await promote()
      return steering
    default:
      try await startLab("tool-running", launchArguments: arguments)
      continueAfterFailure = true
      _ = try await fixture(path: "/lab/queue-tail", body: holding)
      XCTAssertTrue(message.waitForExistence(timeout: 8))
      try await Task.sleep(for: .milliseconds(800))
      let steering = Date()
      switch name {
      case "steer":
        try await steer("Steer with the keyboard up")
        try await Task.sleep(for: .milliseconds(800))
        try await promote()
      case "keyboard-down":
        try await type("Steer with the keyboard down")
        try await dismissKeyboard()
        try await Task.sleep(for: .milliseconds(500))
        tap(send)
        XCTAssertTrue(app.staticTexts["Steer with the keyboard down"].waitForExistence(timeout: 4))
        try await Task.sleep(for: .milliseconds(1_200))
        try await promote()
      case "keyboard-moves":
        try await steer("Wait while the keyboard moves")
        try await Task.sleep(for: .milliseconds(600))
        try await dismissKeyboard()
        try await Task.sleep(for: .milliseconds(800))
        tap(message)
        try await waitUntil(timeout: 5) { self.app.keyboards.firstMatch.exists }
        try await Task.sleep(for: .milliseconds(800))
        try await dismissKeyboard()
        try await Task.sleep(for: .milliseconds(800))
        try await promote()
      case "run":
        // Return sends: each one leaves as it's typed.
        tap(message)
        for text in ["First steer of three", "Second steer", "Third steer, right behind"] {
          message.typeText(text + "\n")
          try await Task.sleep(for: .milliseconds(350))
        }
        XCTAssertTrue(app.staticTexts["Third steer, right behind"].waitForExistence(timeout: 4))
        try await Task.sleep(for: .milliseconds(1_200))
        _ = try await fixture(path: "/lab/queue-tail", body: release.merging(["promotionIntervalMs": 400]) { $1 })
        try await waitUntil(timeout: 6) { !self.app.staticTexts["Steering"].exists }
        try await Task.sleep(for: .seconds(2.5))
      case "queued":
        try await type("Queue this one for later")
        send.press(forDuration: 0.8)
        if !button("Queue").waitForExistence(timeout: 2) { send.press(forDuration: 1.0) }
        XCTAssertTrue(button("Queue").waitForExistence(timeout: 3))
        try await Task.sleep(for: .milliseconds(600))
        tap(button("Queue"))
        XCTAssertTrue(app.buttons["queued-messages"].waitForExistence(timeout: 4))
        try await Task.sleep(for: .milliseconds(1_200))
        try await steer("And steer this one now")
        try await Task.sleep(for: .milliseconds(800))
        // The queued message lands first; the promotion starts while its
        // rows are still growing in.
        try await promote(spacedMs: 150)
      case "delete":
        try await steer("Delete this steer")
        try await dismissKeyboard()
        try await Task.sleep(for: .milliseconds(800))
        try await hold("Delete this steer", choose: "Delete")
        try await waitUntil(timeout: 4) { !self.app.staticTexts["Delete this steer"].exists }
        try await Task.sleep(for: .seconds(1.5))
      case "move-to-queue":
        try await steer("Move this steer to the queue")
        try await dismissKeyboard()
        try await Task.sleep(for: .milliseconds(800))
        try await hold("Move this steer to the queue", choose: "Move to Queue")
        XCTAssertTrue(app.buttons["queued-messages"].waitForExistence(timeout: 4))
        try await Task.sleep(for: .seconds(1.5))
      default:
        XCTFail("No steering case \(name)")
      }
      return steering
    }
  }

  // MARK: Trace

  private func steeringFrames(since start: Date) async throws -> ([MotionFrame], [[String: Any]]) {
    // Every frame drawn has reached the lab: the trace posts in chunks.
    try await Task.sleep(for: .milliseconds(900))
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let since = Int(start.timeIntervalSince1970 * 1000)
    let raw = (state?["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
      .filter { ($0["w"] as? Int ?? 0) >= since }
    let frames = raw.compactMap(MotionFrame.init).sorted { ($0.wall, $0.index) < ($1.wall, $1.index) }
    return (frames, raw)
  }

  /// What a reader would see as a flash or a jump in `frames`. A row Delete
  /// or Move to Queue removes leaves in one frame under what the trace
  /// can't see: the menu's preview fading away, or its copy shrinking into
  /// the queued pill.
  static func steeringFindings(in frames: [MotionFrame], removedByMenu: Bool = false) -> [String] {
    var findings = MotionAuditDetector.findings(in: frames)
      .filter { $0.kind.isError && !(removedByMenu && $0.kind == .popOut && $0.detail.hasPrefix("pending ")) }
      .map(\.description)
    findings += steeringFlashes(in: frames)
    findings += sentRowsDrawnBeforeFlight(in: frames)
    findings += steeringLeaps(in: frames)
    return findings
  }

  /// A sent message's row drawn on screen in the frame it arrives, then
  /// hidden for its flight from the composer: for that frame its words show
  /// twice, in the row and still in the composer. Only above the composer:
  /// the flight snapshots its bubble visible (`beginLanding`), and the trace
  /// can sample that commit, with the row still under the composer.
  static func sentRowsDrawnBeforeFlight(in frames: [MotionFrame]) -> [String] {
    var findings: [String] = []
    for (index, frame) in frames.enumerated().dropFirst() where frame.motions.contains("flight") {
      let previous = frames[index - 1]
      guard previous.session == frame.session, previous.launch == frame.launch else { continue }
      for row in frame.rows where previous.row(row.id) == nil && (row.kind == "pending" || row.kind == "user")
        && row.alpha >= 0.2 && row.h > 4 && row.bottom > frame.visibleTop && row.y < frame.visibleBottom - 1 {
        let next = frames[(index + 1)..<min(index + 4, frames.count)]
        guard next.contains(where: { ($0.row(row.id)?.alpha ?? 1) < 0.05 }) else { continue }
        findings.append(String(format: "%@ (%@) drawn at alpha %.2f, y %.0f before its flight hid it (t %d ms)",
                               row.id, row.kind, row.alpha, row.y, frame.wall - (frames.first?.wall ?? 0)))
      }
    }
    return findings
  }

  /// A row on screen moving or resizing more in one frame than any of the
  /// list's motions do, under the animations `MotionAuditDetector` leaves
  /// alone (a promotion's spring, the list's animated updates). The
  /// keyboard, a jump, the drawer and the first second of a launch ride
  /// their own curves.
  static func steeringLeaps(in frames: [MotionFrame]) -> [String] {
    var findings: [String] = []
    var openedAt: [String: Int] = [:]
    let ownCurves = ["jump", "keyboard", "reveal", "drawer", "viewport"]
    for (index, frame) in frames.enumerated().dropFirst() {
      let previous = frames[index - 1]
      let opened = openedAt["\(frame.launch)-\(frame.session)"] ?? frame.wall
      openedAt["\(frame.launch)-\(frame.session)"] = opened
      // Animations run on the render server's clock: a late callback sees
      // more of them. In 60 Hz frames, as `leapThreshold` is.
      let callbacks = max(1, Double(frame.wall - previous.wall) / (1_000.0 / 60.0))
      guard previous.session == frame.session, previous.launch == frame.launch, frame.wall - opened > 1_000,
            callbacks <= 3, !frame.gesture, !previous.gesture, frame.phase != "opening",
            frame.cardX < 1, previous.cardX < 1, abs(frame.insetBottom - previous.insetBottom) < 0.5,
            !ownCurves.contains(where: { frame.motions.contains($0) || previous.motions.contains($0) }) else { continue }
      // Rows gone this frame or the one before (an exit's row goes first).
      let left = frames[max(0, index - 2)..<index].flatMap(\.rows).filter { frame.row($0.id) == nil }
      for row in frame.rows {
        guard let old = previous.row(row.id), row.alpha > 0.3, old.alpha > 0.3, row.h > 4,
              row.bottom > frame.visibleTop, row.y < frame.visibleBottom,
              old.bottom > previous.visibleTop, old.y < previous.visibleBottom else { continue }
        let step = row.y - old.y, grew = row.h - old.h
        // A row holding still that takes over the space of one that just
        // left (Working at a run's end) and closes it: nothing drawn moves.
        if abs(step) < 1, left.contains(where: { abs($0.h - grew) < 2 }) { continue }
        guard max(abs(step), abs(grew)) / callbacks > MotionAuditDetector.leapThreshold else { continue }
        findings.append(String(format: "%@ (%@) leapt %+.0f pt and grew %+.0f pt in one frame during %@ (t %d ms)",
                               row.id, row.kind, step, grew, frame.motions.joined(separator: "+"),
                               frame.wall - (frames.first?.wall ?? 0)))
      }
    }
    return findings
  }

  /// A row holding still whose opacity drops by 0.8 or more and comes back
  /// within 15 frames, or that leaves the screen for under 15 frames and
  /// comes back where it was.
  static func steeringFlashes(in frames: [MotionFrame]) -> [String] {
    var findings: [String] = []
    var seenAt: [String: (index: Int, row: MotionFrame.Row)] = [:]
    for (index, frame) in frames.enumerated() {
      let top = frame.visibleTop, bottom = frame.visibleBottom
      for row in frame.rows where row.h > 4 && row.bottom > top + 2 && row.y < bottom - 2 {
        defer { if row.alpha > 0.8 { seenAt[row.id] = (index, row) } }
        guard let last = seenAt[row.id], index - last.index > 1, index - last.index <= 15, row.alpha > 0.8,
              abs(row.y - last.row.y) < 2, abs(row.h - last.row.h) < 2 else { continue }
        let between = frames[(last.index + 1)..<index]
        // Gone from the frames between, or drawn there at under 0.2.
        let dropped = between.allSatisfy { other in
          guard let drawn = other.row(row.id) else { return other.session == frame.session && other.cardX < 1 }
          return drawn.alpha < 0.2
        }
        if dropped {
          findings.append(String(format: "%@ (%@) flashed out for %d frames at y %.0f (t %d ms)",
                                 row.id, row.kind, index - last.index - 1, row.y, frame.wall - (frames.first?.wall ?? 0)))
        }
      }
    }
    return findings
  }
}
