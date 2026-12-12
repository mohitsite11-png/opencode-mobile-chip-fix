import XCTest

/// `scripts/perf-run.sh --smooth` (docs/performance.md, "Smoothness"): does the
/// app stay smooth while the load the baseline times happens? Each scenario
/// runs twice over. The frames pass launches with `OPENCODE_PERF_FRAMES=1`, so
/// the app posts its display-link gaps (`PerfFrameSampler`); the motion pass
/// launches with Motion Watch, so the app posts each `MotionAuditDetector`
/// finding. They never share a launch: the motion trace's layer walk costs
/// frames of its own. Phases are `benchmark_phase:<pass>.<scenario>:<condition>`,
/// one per iteration, and `benchmark_step:` marks say what the test was doing
/// when a stall landed. Opt-in: `PERF_SMOOTH=1`.
@MainActor
final class PerformanceSmoothnessTests: GauntletUITestCase {
  private enum Pass: String, CaseIterable {
    case frames = "smooth"
    case motion = "motion"
  }

  private var pass = Pass.frames
  private var photoReturn = false

  override var cachedHomeSnapshot: String { perfHomeSnapshot() }

  override var serverURL: String {
    let env = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (env["PERF_PORT"] ?? env["GAUNTLET_PORT"] ?? env["TEST_RUNNER_GAUNTLET_PORT"] ?? "4400")
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    switch pass {
    case .frames: environment["OPENCODE_PERF_FRAMES"] = "1"
    case .motion: environment["OPENCODE_MOTION_WATCH"] = "1"
    }
    return environment
  }

  private var iterations: Int { Int(ProcessInfo.processInfo.environment["PERF_SMOOTH_ITERATIONS"] ?? "") ?? 3 }

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(ProcessInfo.processInfo.environment["PERF_SMOOTH"] == "1")
    continueAfterFailure = true
  }

  // MARK: Scenarios

  /// Report-only return capture: no assertions about appearance or motion.
  func testRecordPhotoReturn() async throws {
    photoReturn = true
    try await everyPass(scenario: "photo-return", condition: "loopback") {
      let message = self.answerField(named: "Message")
      message.tap()
      self.app.buttons["attachment-menu-button"].tap()
      try await Task.sleep(for: .milliseconds(500))
      self.app.buttons["Photos"].tap()
      try await Task.sleep(for: .seconds(1))
      for index in [0, 2, 4] { self.app.buttons["plus-photo-lab-photo-\(index)"].tap() }
    } action: {
      try await self.perfStep("add-return")
      self.app.buttons["plus-photo-add"].tap()
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// Fling back through the long session on cellular while its older pages
  /// load (about 3 s each), then fling back down.
  func testFlingWhileOlderPagesLoad() async throws {
    try await everyPass(scenario: "fling", condition: "cellular") {
      try await self.apply(.cellular)
      try await self.openLongSession()
    } action: {
      for index in 1...10 {
        try await self.perfStep("fling up \(index)")
        self.transcriptList.swipeDown(velocity: .fast)
      }
      for index in 1...4 {
        try await self.perfStep("fling down \(index)")
        self.transcriptList.swipeUp(velocity: .fast)
      }
    }
  }

  /// A long reply (reasoning, tool rows, Markdown with code) streams into
  /// the long session while it's scrolled to the bottom; hands off.
  func testStreamIntoTheLongSession() async throws {
    for condition in ["loopback", "cellular"] {
      try await everyPass(scenario: "stream", condition: condition) {
        if condition == "cellular" { try await self.apply(.cellular) }
        try await self.openLongSession()
      } action: {
        try await self.perfStep("streaming")
        try await self.streamReply()
        try await self.perfStep("settling")
        try await Task.sleep(for: .seconds(2))
      }
    }
  }

  /// Ten switches around three sessions, the long one among them, while
  /// every connection drops for 3 s in every 10.
  func testSwitchUnderFlapping() async throws {
    let cycle = [gauntletSessionID(2), longSessionID, gauntletSessionID(3)]
    try await everyPass(scenario: "switch", condition: "flapping") {
      for id in cycle { try await self.perfOpen(id, timeout: .seconds(60)) }
      try await self.apply(.flapping)
    } action: {
      for index in 0..<10 {
        let id = cycle[index % cycle.count]
        try await self.perfStep("switch \(index + 1) to \(id == self.longSessionID ? "long" : id)")
        let switched = try await self.perfOpen(id, timeout: .seconds(30))
        XCTAssertTrue(switched, "Switch \(index + 1) didn't complete under flapping")
      }
      try await self.clear(.flapping)
    }
  }

  /// The drawer and the model picker opened and closed while a reply streams
  /// into the long session.
  func testChromeWhileStreaming() async throws {
    try await everyPass(scenario: "chrome", condition: "loopback") {
      try await self.openLongSession()
    } action: {
      let before = try await self.perfMarks("fixture_stream_end").count
      try await self.perfStep("stream starts")
      try await self.act("stream", ["sessionID": self.longSessionID, "paceMs": 30])
      for round in 1...2 {
        try await self.perfStep("drawer open \(round)")
        try await self.openDrawer()
        try await Task.sleep(for: .milliseconds(700))
        try await self.perfStep("drawer close \(round)")
        self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        try await self.waitUntil(timeout: 5) { self.button("Open sessions").isHittable }
        try await Task.sleep(for: .milliseconds(700))
      }
      try await self.perfStep("composer expand")
      let message = self.answerField(named: "Message")
      if !self.app.buttons["Choose model"].exists, message.waitForExistence(timeout: 5) { message.tap() }
      let choose = self.app.buttons["Choose model"]
      XCTAssertTrue(choose.waitForExistence(timeout: 5), "The expanded composer shows the model")
      try await self.perfStep("model picker open")
      choose.tap()
      try await self.waitUntil(timeout: 5) {
        self.app.navigationBars["Model"].exists || self.app.descendants(matching: .any)["model-list"].exists
      }
      try await Task.sleep(for: .milliseconds(900))
      try await self.perfStep("model picker close")
      let cancel = self.app.buttons["Cancel"]
      if cancel.exists { cancel.tap() } else { self.app.swipeDown(velocity: .fast) }
      try await Task.sleep(for: .milliseconds(900))
      try await self.perfStep("streaming")
      let ended = try await self.waitForPerfMark("fixture_stream_end", after: before, timeout: .seconds(60))
      XCTAssertTrue(ended, "The reply didn't finish streaming")
      try await Task.sleep(for: .seconds(1))
    }
  }

  /// A 6 s outage with the long session scrolled back until the last turn's
  /// tool row sits under the header. History changes out of sight meanwhile:
  /// the answer above the screen and the one running below it each grow a
  /// paragraph, and two answers land after the last. Then the reconnect: the
  /// fresh snapshot must carry those rows, and what's on screen must not
  /// move. Posts how much of the transcript's pixels changed.
  func testReconnectMidHistory() async throws {
    try await everyPass(scenario: "reconnect", condition: "outage") {
      try await self.openLongSession()
      try await self.scrollBack(untilUnderHeader: "Used 25 tools")
      try await Task.sleep(for: .seconds(3))
    } action: {
      let before = try self.app.screenPixels()
      let fresh = try await self.perfMarks("perf_reconnect_fresh").count
      let applied = try await self.perfMarks("snapshot_apply", sessionID: self.longSessionID).count
      try await self.perfStep("outage")
      try await self.apply(.outage)
      try await Task.sleep(for: .seconds(1))
      try await self.perfStep("history rewritten")
      try await self.act("rewrite", ["sessionID": self.longSessionID, "fromEnd": Self.rewrittenFromEnd, "append": 2])
      try await Task.sleep(for: .seconds(5))
      try await self.perfStep("reconnecting")
      try await self.clear(.outage)
      let reconnected = try await self.waitForPerfMark("perf_reconnect_fresh", after: fresh, timeout: .seconds(60))
      XCTAssertTrue(reconnected, "No fresh snapshot after the outage")
      try await self.perfStep("fresh rows landed")
      try await Task.sleep(for: .seconds(2))
      let after = try self.app.screenPixels()
      let applies = try await self.perfMarks("snapshot_apply", sessionID: self.longSessionID).dropFirst(applied)
      let changed = applies.reduce(0) { $0 + ($1["changed"] as? Int ?? 0) }
      let inserted = applies.reduce(0) { $0 + ($1["inserted"] as? Int ?? 0) }
      XCTAssertGreaterThanOrEqual(inserted, 2, "The fresh snapshot didn't land the two answers added during the outage")
      XCTAssertGreaterThanOrEqual(changed, Self.rewrittenFromEnd.count, "The fresh snapshot didn't change the edited rows")
      let moved = Int((before.changedFraction(to: after, rows: 0.2...0.75) * 1_000).rounded())
      try await self.perfValue("screen_changed_permille", moved)
      XCTAssertLessThanOrEqual(moved, 5, "What's on screen moved when the fresh rows landed")
    }
  }

  /// The drawer at a heavy user's scale (about 60 sessions over 8 projects,
  /// `act crowd`), flung down and back up its list while four of them stream
  /// replies, so activity rings spin and rows reorder under the finger.
  /// Frames pass only: Motion Watch samples the transcript, which the open
  /// drawer covers, so a motion pass would have no evidence.
  func testDrawerScrollWhileStreaming() async throws {
    let streaming = [2, 5, 9, 14].map { String(format: "ses_gauntlet_crowd_%02d", $0) }
    try await everyPass(scenario: "drawer", condition: "loopback", passes: [.frames]) {
      // The crowd joins before a launch, so its first session list has it.
      try await self.act("crowd", ["count": 50, "projects": 6])
      try await self.relaunch(reset: false)
      try await self.openDrawer()
      try await self.waitUntil(timeout: 15) { self.drawerRow("ses_gauntlet_crowd_01").exists }
      try await Task.sleep(for: .seconds(1))
    } action: {
      try await self.perfStep("streams start")
      for id in streaming { try await self.act("stream", ["sessionID": id, "paceMs": 30]) }
      let list = self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
      for index in 1...6 {
        try await self.perfStep("fling down the list \(index)")
        list.press(forDuration: 0.01, thenDragTo: list.withOffset(CGVector(dx: 0, dy: -400)), withVelocity: .fast, thenHoldForDuration: 0)
        try await Task.sleep(for: .milliseconds(500))
      }
      for index in 1...6 {
        try await self.perfStep("fling back up \(index)")
        list.press(forDuration: 0.01, thenDragTo: list.withOffset(CGVector(dx: 0, dy: 400)), withVelocity: .fast, thenHoldForDuration: 0)
        try await Task.sleep(for: .milliseconds(500))
      }
    }
  }

  /// The drawer's list over the 50-session crowd, a launch per iteration.
  /// Two phases per launch: flings while four sessions stream
  /// (`drawer-fling`), then flings while ten sessions flip between Working
  /// and idle 20 times a second (`drawer-status`). The first phase also
  /// reports the list's first render and the memory it took
  /// (`DrawerListPerfProbe`), the second the app's footprint after it.
  func testDrawerFling() async throws {
    let streaming = [2, 5, 9, 14].map { String(format: "ses_gauntlet_crowd_%02d", $0) }
    let flipping = (1...10).map { String(format: "ses_gauntlet_crowd_%02d", $0 * 2 + 1) }
    pass = .frames
    for _ in 0..<iterations {
      try await relaunch()
      try await act("crowd", ["count": 50, "projects": 6])
      let probed = try await perfMarks("drawer_list_first_frame").count
      try await relaunch(reset: false)
      try await openDrawer()
      try await waitUntil(timeout: 15) { self.drawerRow("ses_gauntlet_crowd_01").exists }
      try await Task.sleep(for: .seconds(1))
      // The second launch's mark is the last; the first launch may not have posted one.
      let marks = try await perfMarks("drawer_list_first_frame")
      let first = marks.count > probed ? marks.last : nil
      XCTAssertNotNil(first, "The list marked no first frame")

      try await Task.sleep(for: .milliseconds(600))
      try await perfPhase("smooth.drawer-fling:loopback")
      if let first {
        try await perfValue("first_frame_ms", first["ms"] as? Int ?? 0)
        try await perfValue("mount_kb", first["deltaKB"] as? Int ?? 0)
      }
      try await Task.sleep(for: .milliseconds(600))
      for id in streaming { try await act("stream", ["sessionID": id, "paceMs": 30]) }
      try await flingDrawer(times: 4)
      try await Task.sleep(for: .milliseconds(600))
      try await perfPhase("idle")
      try await Task.sleep(for: .seconds(1))

      try await perfPhase("smooth.drawer-status:loopback")
      try await Task.sleep(for: .milliseconds(600))
      let churn = flipStatuses(flipping, perSecond: 20)
      try await flingDrawer(times: 4)
      churn.cancel()
      _ = await churn.result
      try await Task.sleep(for: .milliseconds(600))
      if let footprint = try await perfMarks("drawer_list_footprint").last?["footprintKB"] as? Int {
        try await perfValue("footprint_kb", footprint)
      }
      try await perfPhase("idle")
      for fault in PerfFault.allCases { try await clear(fault) }
    }
  }

  /// Flings the drawer list down `times` times, then back up as many.
  private func flingDrawer(times: Int) async throws {
    let list = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
    for (direction, dy) in [("down", -400.0), ("up", 400.0)] {
      for index in 1...times {
        try await perfStep("fling \(direction) \(index)")
        list.press(forDuration: 0.01, thenDragTo: list.withOffset(CGVector(dx: 0, dy: dy)), withVelocity: .fast, thenHoldForDuration: 0)
        try await Task.sleep(for: .milliseconds(500))
      }
    }
  }

  /// Starts and ends `sessions` in turn, `perSecond` changes a second, off
  /// the main actor so it keeps going while XCUITest holds it for a fling.
  private func flipStatuses(_ sessions: [String], perSecond: Int) -> Task<Void, Never> {
    let url = URL(string: serverURL + "/lab/act")!
    return Task.detached {
      let start = ContinuousClock.now
      var index = 0
      var running = Set<String>()
      while !Task.isCancelled {
        let id = sessions[index % sessions.count]
        let action = running.contains(id) ? "end" : "start"
        if action == "end" { running.remove(id) } else { running.insert(id) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 2
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["action": action, "sessionID": id])
        _ = try? await URLSession.shared.data(for: request)
        index += 1
        try? await Task.sleep(until: start.advanced(by: .milliseconds(index * 1_000 / perSecond)), clock: .continuous)
      }
    }
  }

  /// Typing into the composer over the long session: each keystroke's
  /// latency to the frame showing it (`perf_keystroke`, frames pass) and the
  /// hitches while the composer grows a line at a time.
  func testTypingInTheComposer() async throws {
    try await everyPass(scenario: "typing", condition: "loopback") {
      try await self.openLongSession()
      self.answerField(named: "Message").tap()
      XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5), "The keyboard came up")
      try await Task.sleep(for: .seconds(1))
    } action: {
      for (index, chunk) in Self.typedChunks.enumerated() {
        try await self.perfStep("typing \(index + 1)")
        self.app.typeText(chunk)
      }
      try await self.perfStep("settling")
      try await Task.sleep(for: .seconds(1))
    }
  }

  /// About 240 characters over four lines, in the chunks the test types.
  private static let typedChunks = [
    "Can you check why the drawer ", "stutters when four sessions ", "stream at once?\n",
    "Look at the row bodies and ", "the activity rings first, ", "then the header blur.\n",
    "Keep the fix small and add ", "a benchmark so we can track it ", "over time.",
  ]

  /// Send while browsing back through the long session as a reply streams
  /// into it (a steer, as Kit sends): the transcript glides to the end. The
  /// motion pass's findings catch a blank list or a jump on the way (OC-481).
  func testSendWhileBrowsing() async throws {
    try await everyPass(scenario: "send", condition: "loopback") {
      try await self.openLongSession()
      let middle = self.transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      for _ in 0..<3 {
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 300)), withVelocity: .slow, thenHoldForDuration: 0.3)
        try await Task.sleep(for: .milliseconds(300))
      }
      let message = self.answerField(named: "Message")
      message.tap()
      message.typeText("Also check the reconnect path")
      XCTAssertTrue(self.app.buttons["Send message"].waitForExistence(timeout: 5), "Send is ready")
    } action: {
      try await self.perfStep("stream starts")
      try await self.act("stream", ["sessionID": self.longSessionID, "paceMs": 30])
      try await Task.sleep(for: .seconds(2))
      try await self.perfStep("send")
      self.app.buttons["Send message"].tap()
      // The fixture answers the steer 1.5 s later, which ends the stream.
      try await Task.sleep(for: .seconds(4))
    }
  }

  /// Send from the end of the long session with the keyboard up, as most
  /// sends go: the composer's words fly into their bubble while the list
  /// glides up to it and a multiline composer shrinks back to one line. The
  /// measured send is the launch's second: the first pays one-time costs
  /// (view types and dependencies seen for the first time) no later send does.
  func testSendFromTheBottom() async throws {
    try await everyPass(scenario: "send_bottom", condition: "loopback") {
      try await self.openLongSession()
      let message = self.answerField(named: "Message")
      message.tap()
      XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5), "The keyboard came up")
      message.typeText("Warm up")
      XCTAssertTrue(self.app.buttons["Send message"].waitForExistence(timeout: 5), "Send is ready")
      self.app.buttons["Send message"].tap()
      // The fixture's reply finishes in about 2 s.
      try await Task.sleep(for: .seconds(4))
      message.typeText("Before you ship it, check the retry delay on the upload path, the cache key for the thumbnails, and the copy on the empty state")
      XCTAssertTrue(self.app.buttons["Send message"].waitForExistence(timeout: 5), "Send is ready")
      try await Task.sleep(for: .seconds(1))
    } action: {
      try await self.perfStep("send")
      self.app.buttons["Send message"].tap()
      try await Task.sleep(for: .seconds(1.5))
    }
  }

  /// The answers the outage edits, counted back from the newest message:
  /// the last, whose end is below the screen, and the table answer before
  /// the last prompt, wholly above it, at the far end of the 30 messages a
  /// reconnect reads.
  private static let rewrittenFromEnd = [2, 28]

  /// XCTest's own hitch metric over flings back through the long session on
  /// cellular, where the simulator records it.
  func testFlingHitchMetric() async throws {
    pass = .frames
    try await relaunch()
    try await apply(.cellular)
    try await openLongSession()
    let options = XCTMeasureOptions()
    options.iterationCount = 5
    measure(metrics: [XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollDecelerationMetric], options: options) {
      transcriptList.swipeDown(velocity: .fast)
    }
  }

  // MARK: Support

  /// Runs `scenario` for `iterations` launches in each pass: a fresh process
  /// on a reset fixture, `setup`, then `action` inside its phase, padded by
  /// a quiet 0.6 s on both sides so the half-second frame windows at its
  /// edges belong to it.
  private func everyPass(
    scenario: String, condition: String, passes: [Pass] = Pass.allCases,
    setup: () async throws -> Void, action: () async throws -> Void
  ) async throws {
    for pass in passes {
      self.pass = pass
      for _ in 0..<iterations {
        try await relaunch()
        try await setup()
        try await Task.sleep(for: .milliseconds(600))
        try await perfPhase("\(pass.rawValue).\(scenario):\(condition)")
        try await Task.sleep(for: .milliseconds(600))
        try await action()
        try await Task.sleep(for: .milliseconds(600))
        try await perfPhase("idle")
        for fault in PerfFault.allCases { try await clear(fault) }
      }
    }
  }

  /// A fresh process for this pass on a reset fixture (unless `reset` is
  /// false), settled on the remembered session.
  private func relaunch(reset: Bool = true) async throws {
    app.terminate()
    if reset { try await act("reset") }
    let before = try await perfMarks("perf_cold_first_timeline").count
    launch(arguments: photoReturn ? ["-lab-photo-fixture"] : [])
    let landed = try await waitForPerfMark("perf_cold_first_timeline", after: before, timeout: .seconds(30))
    XCTAssertTrue(landed, "The remembered session didn't load")
  }

  private func openLongSession() async throws {
    let opened = try await perfOpen(longSessionID, timeout: .seconds(60))
    XCTAssertTrue(opened, "The long session didn't open")
    try await Task.sleep(for: .seconds(1))
  }

  /// Streams the fixture's long reply into the long session and waits for its end.
  private func streamReply() async throws {
    let before = try await perfMarks("fixture_stream_end").count
    try await act("stream", ["sessionID": longSessionID, "paceMs": 30])
    let ended = try await waitForPerfMark("fixture_stream_end", after: before, timeout: .seconds(60))
    XCTAssertTrue(ended, "The reply didn't finish streaming")
  }

  /// Drags the transcript back, never flinging, until the newest row that
  /// starts with `text` sits just under the header: what's above it is out
  /// of sight.
  private func scrollBack(untilUnderHeader text: String) async throws {
    let header = button("Open sessions").frame.maxY
    let middle = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    for _ in 0..<15 {
      let rows = transcriptList.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", text)).allElementsBoundByIndex
      let top = rows.map(\.frame.minY).filter { $0 < app.frame.maxY }.max()
      if let top, top >= header + 8, top <= header + 80 { return }
      // Down drags reveal older rows and move this one down the screen.
      let distance = top.map { max(-300, min(300, header + 40 - $0)) } ?? 250
      middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: .slow, thenHoldForDuration: 0.3)
      try await Task.sleep(for: .milliseconds(400))
    }
    XCTFail("Couldn't bring “\(text)” under the header")
  }

  /// What the test does from here on, for the report's worst stalls.
  private func perfStep(_ step: String) async throws {
    _ = try await fixture(path: "/lab/mark", body: ["name": "benchmark_step:\(step)"])
  }

  /// A number the test measured itself, reported for the current phase.
  private func perfValue(_ metric: String, _ value: Int) async throws {
    _ = try await fixture(path: "/lab/mark", body: ["name": "benchmark_value", "metric": metric, "value": value])
  }
}

private extension ScreenPixels {
  /// The fraction of pixels in a band of rows (fractions of the height)
  /// that differ by more than 48 in any channel from `other`.
  func changedFraction(to other: ScreenPixels, rows: ClosedRange<Double>) -> Double {
    guard width == other.width, height == other.height else { return 1 }
    let first = Int(Double(height) * rows.lowerBound), last = Int(Double(height) * rows.upperBound)
    var changed = 0, total = 0
    for y in stride(from: first, to: last, by: 2) {
      for x in stride(from: 0, to: width, by: 2) {
        let offset = (y * width + x) * 4
        total += 1
        if (0..<3).contains(where: { abs(Int(rgba[offset + $0]) - Int(other.rgba[offset + $0])) > 48 }) { changed += 1 }
      }
    }
    return total == 0 ? 0 : Double(changed) / Double(total)
  }
}
