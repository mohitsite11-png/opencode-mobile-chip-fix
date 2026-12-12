import XCTest

/// Opt-in simulator baselines. Run against the gauntlet on a private port.
/// Clock includes XCTest readiness polling; fixture marks isolate first paint.
@MainActor
final class PerformanceLabTests: GauntletUITestCase {
  override var cachedHomeSnapshot: String {
    gauntletHomeSnapshot(sessionCount: 8, extraSessions: [
      gauntletSessionEntry(id: "ses_gauntlet_heavy", title: "Heavy session", index: 0, updated: Self.gauntletSnapshotBase - 60_000)
    ])
  }

  override var serverURL: String {
    let env = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (env["PERF_PORT"] ?? env["GAUNTLET_PORT"] ?? env["TEST_RUNNER_GAUNTLET_PORT"] ?? "4400")
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = nil
    return environment
  }

  override func setUpWithError() throws {
    try super.setUpWithError()
    let env = ProcessInfo.processInfo.environment
    try XCTSkipUnless(env["NATIVE_PERF"] == "1" || env["SWITCH_PERF"] == "1")
    continueAfterFailure = false
  }

  func testRememberedLaunch() async throws {
    try await act("reset")
    launch()
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(2))
    app.terminate()
    let options = XCTMeasureOptions()
    options.iterationCount = 7
    measure(metrics: [XCTClockMetric(), XCTApplicationLaunchMetric()], options: options) {
      launch()
      XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
      app.terminate()
    }
  }

  func testSwitchSessions() async throws {
    try await act("reset")
    launch()
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
    let options = XCTMeasureOptions()
    options.iterationCount = 7
    var index = 2
    measure(metrics: [XCTClockMetric(), XCTMemoryMetric(application: app)], options: options) {
      tap(button("Open sessions"))
      tap(drawerRow(gauntletSessionID(index)))
      XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
      index = index == 2 ? 3 : 2
    }
    capture("perf-switch")
  }

  func testHeavySessionOpen() async throws {
    try await act("reset")
    var environment = launchEnvironment
    environment["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = "1"
    launch(environment: environment)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 15))
    let options = XCTMeasureOptions()
    options.iterationCount = 7
    measure(metrics: [XCTClockMetric()], options: options) {
      tap(button("Open sessions"))
      let search = drawerSearchField()
      tap(search)
      search.typeText("Heavy session")
      tap(drawerRow("ses_gauntlet_heavy"))
      XCTAssertTrue(transcriptList.cells.firstMatch.waitForExistence(timeout: 30))
      // Relaunch restores the remembered root from the injected home snapshot.
      app.terminate()
      launch(environment: environment)
      XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 15))
    }
    capture("perf-heavy")
  }

  private func markPhase(_ phase: String) async throws {
    _ = try await fixture(path: "/lab/mark", body: ["name": "benchmark_phase:\(phase)"])
  }

  private func markCount(_ name: String, sessionID: String? = nil) async throws -> Int {
    var components = try XCTUnwrap(URLComponents(string: serverURL))
    components.path = "/lab/marks"
    components.queryItems = [URLQueryItem(name: "name", value: name)]
    let (data, _) = try await URLSession.shared.data(from: try XCTUnwrap(components.url))
    let marks = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["marks"] as? [[String: Any]] ?? []
    return marks.filter { sessionID == nil || ($0["sessionID"] as? String) == sessionID }.count
  }

  private func waitForMark(_ name: String, sessionID: String? = nil, after count: Int, timeout: Duration = .seconds(15)) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if try await markCount(name, sessionID: sessionID) > count { return }
      try await Task.sleep(for: .milliseconds(80))
    }
    XCTFail("Timed out waiting for \(name) (\(sessionID ?? "*"))")
  }

  private func summarizeSwitchingMetrics(prefix: String) async throws {
    let rawState = try await fixture(path: "/lab/state")
    let attachment = XCTAttachment(data: rawState, uniformTypeIdentifier: "public.json")
    attachment.name = "\(prefix)-state"
    attachment.lifetime = .keepAlways
    add(attachment)

    let stateObj = try XCTUnwrap(JSONSerialization.jsonObject(with: rawState) as? [String: Any])
    let archive = stateObj["archive"] as? [String: Any] ?? [:]
    let marks = ((archive["marks"] as? [[String: Any]] ?? []) + (stateObj["marks"] as? [[String: Any]] ?? []))
      .sorted { ($0["t"] as? Int ?? 0) < ($1["t"] as? Int ?? 0) }
    let reads = (archive["reads"] as? [[String: Any]] ?? []) + (stateObj["reads"] as? [[String: Any]] ?? [])

    let phases = marks.filter { ($0["name"] as? String ?? "").hasPrefix("benchmark_phase:") }
    func phaseAt(_ t: Int) -> String {
      phases.last { ($0["t"] as? Int ?? 0) <= t }
        .flatMap { ($0["name"] as? String)?.split(separator: ":", maxSplits: 1).last.map(String.init) } ?? "setup"
    }
    func stats(_ values: [Int]) -> (p50: Int, p95: Int, max: Int) {
      let s = values.sorted()
      guard !s.isEmpty else { return (0, 0, 0) }
      return (s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s[s.count - 1])
    }

    var opensByPhase: [String: [Int]] = [:]
    var preFrameReqsByPhase: [String: [Int]] = [:]
    var closeDropsByPhase: [String: [Int]] = [:]
    var closeMaxStepByPhase: [String: [Int]] = [:]

    let taps = marks.filter { ($0["name"] as? String) == "session_tap" }
    for (idx, tap) in taps.enumerated() {
      guard let tapT = tap["t"] as? Int, let sid = tap["sessionID"] as? String else { continue }
      let nextTapT = idx + 1 < taps.count ? (taps[idx + 1]["t"] as? Int ?? Int.max) : Int.max
      let phase = phaseAt(tapT)
      guard phase != "setup" else { continue }
      if let frame = marks.first(where: {
        ($0["name"] as? String) == "session_first_frame"
          && ($0["sessionID"] as? String) == sid
          && (($0["t"] as? Int ?? 0) >= tapT)
          && (($0["t"] as? Int ?? 0) <= nextTapT)
      }), let frameT = frame["t"] as? Int {
        opensByPhase[phase, default: []].append(frameT - tapT)
        let reqCount = reads.filter {
          let start = $0["start"] as? Int ?? 0
          return start >= tapT && start <= frameT
        }.count
        preFrameReqsByPhase[phase, default: []].append(reqCount)
      }
      if let spring = marks.first(where: {
        ($0["name"] as? String) == "drawer_spring_settled"
          && ($0["open"] as? Int) == 0
          && (($0["t"] as? Int ?? 0) >= tapT)
          && (($0["t"] as? Int ?? 0) <= nextTapT)
      }) {
        if let dropped = spring["dropped"] as? Int { closeDropsByPhase[phase, default: []].append(dropped) }
        if let maxStep = spring["maxStepMs"] as? Int { closeMaxStepByPhase[phase, default: []].append(maxStep) }
      }
    }

    for (phase, values) in opensByPhase.sorted(by: { $0.key < $1.key }) {
      let s = stats(values)
      print("METRIC \(phase)_first_frame_p50_ms=\(s.p50) p95=\(s.p95) max=\(s.max) n=\(values.count)")
      if let reqs = preFrameReqsByPhase[phase], !reqs.isEmpty {
        let rs = stats(reqs)
        print("METRIC \(phase)_pre_frame_requests_p50=\(rs.p50) max=\(rs.max)")
      }
      if let drops = closeDropsByPhase[phase], !drops.isEmpty {
        let ds = stats(drops)
        let ms = stats(closeMaxStepByPhase[phase] ?? [])
        print("METRIC \(phase)_drawer_close_dropped_p50=\(ds.p50) max=\(ds.max) max_step_p50_ms=\(ms.p50) max_step_p95_ms=\(ms.p95)")
      }
    }

    let launches = marks.filter { ($0["name"] as? String) == "app_launch" }
    var coldByPhase: [String: [Int]] = [:]
    for launch in launches {
      guard let launchT = launch["t"] as? Int else { continue }
      let phase = phaseAt(launchT)
      guard phase.hasPrefix("cold_launch_") else { continue }
      if let frame = marks.first(where: {
        ($0["name"] as? String) == "session_first_frame" && (($0["t"] as? Int ?? 0) >= launchT)
      }), let frameT = frame["t"] as? Int {
        coldByPhase[phase, default: []].append(frameT - launchT)
      }
    }
    for (phase, values) in coldByPhase.sorted(by: { $0.key < $1.key }) {
      let s = stats(values)
      print("METRIC \(phase)_p50_ms=\(s.p50) p95=\(s.p95) max=\(s.max) n=\(values.count)")
    }

    let resumes = marks.filter { ($0["name"] as? String) == "session_resume" }
    var resumeDataByPhase: [String: [Int]] = [:]
    for resume in resumes {
      guard let resumeT = resume["t"] as? Int, let sid = resume["sessionID"] as? String else { continue }
      let phase = phaseAt(resumeT)
      guard phase.hasPrefix("resume_") else { continue }
      if let data = marks.first(where: {
        ($0["name"] as? String) == "session_data" && ($0["sessionID"] as? String) == sid && (($0["t"] as? Int ?? 0) >= resumeT)
      }), let dataT = data["t"] as? Int {
        resumeDataByPhase[phase, default: []].append(dataT - resumeT)
      }
    }
    for (phase, values) in resumeDataByPhase.sorted(by: { $0.key < $1.key }) {
      let s = stats(values)
      print("METRIC \(phase)_data_p50_ms=\(s.p50) p95=\(s.p95) max=\(s.max) n=\(values.count)")
    }

    let subagentFrames = marks.filter {
      ($0["name"] as? String) == "session_first_frame"
        && ($0["sessionID"] as? String) == "ses_gauntlet_tour_child"
        && phaseAt($0["t"] as? Int ?? 0) == "subagent_push_pop"
    }
    if !subagentFrames.isEmpty {
      print("METRIC subagent_push_frames_count=\(subagentFrames.count)")
    }

    let memoryMarks = marks.filter {
      ($0["name"] as? String) == "session_first_frame" && phaseAt($0["t"] as? Int ?? 0) == "memory_9_sessions"
    }
    let footprints = memoryMarks.compactMap { $0["footprintKB"] as? Int }.filter { $0 > 0 }
    if !footprints.isEmpty {
      let ms = stats(footprints)
      let growth = max(0, footprints.last! - footprints.first!)
      print("METRIC memory_9_sessions_footprint_p50_kb=\(ms.p50) max_kb=\(ms.max) first_kb=\(footprints.first!) last_kb=\(footprints.last!) n=\(footprints.count)")
      print("METRIC memory_9_sessions_growth_kb=\(growth) n=\(footprints.count)")
    }
  }

  func testMeasureCachedAndSubagentSwitches() async throws {
    let rtts = [0, 180, 500]
    try await act("reset")
    try await act("clear-evidence")
    try await act("latency", ["rttMs": 0, "jitterMs": 0])
    var warmEnv = launchEnvironment
    warmEnv["OPENCODE_LAB_SERVER_NAME"] = "Kit’s MacBook Pro"
    warmEnv["OPENCODE_LAB_RESET_TRANSCRIPT_CACHE"] = "1"
    launch(environment: warmEnv)
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
    for idx in [8, 7, 6, 5] {
      try await openDrawer()
      tap(drawerRow(gauntletSessionID(idx)))
      try await waitUntil(timeout: 5) { self.button("Open sessions").exists }
      XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 10))
    }
    let switchSequence = [8, 7, 6, 5]
    for rtt in rtts {
      try await act("latency", ["rttMs": rtt, "jitterMs": 0])
      try await markPhase("cached_switch_rtt\(rtt)")
      for idx in switchSequence {
        let targetID = gauntletSessionID(idx)
        let before = try await markCount("session_first_frame", sessionID: targetID)
        try await openDrawer()
        tap(drawerRow(targetID))
        try await waitForMark("session_first_frame", sessionID: targetID, after: before)
        try await waitUntil(timeout: 5) { self.button("Open sessions").exists }
      }
    }

    // Subagent push & pop cycles on session 9.
    try await act("latency", ["rttMs": 0, "jitterMs": 0])
    try await act("tour-child-start", ["sessionID": gauntletSessionID(9)])
    try await openDrawer()
    tap(drawerRow(gauntletSessionID(9)))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await markPhase("subagent_push_pop")
    for _ in 0..<5 {
      let childID = "ses_gauntlet_tour_child"
      let before = try await markCount("session_first_frame", sessionID: childID)
      tap(capsule)
      let childButton = app.buttons["background-subagent-\(childID)"]
      XCTAssertTrue(childButton.waitForExistence(timeout: 5))
      tap(childButton)
      try await waitForMark("session_first_frame", sessionID: childID, after: before)
      let back = app.buttons["subagent-back"]
      XCTAssertTrue(back.waitForExistence(timeout: 5))
      tap(back)
      XCTAssertTrue(capsule.waitForExistence(timeout: 5))
    }
    try await act("tour-child-end", ["sessionID": gauntletSessionID(9)])

    // Memory across all 9 sessions in one process.
    try await markPhase("memory_9_sessions")
    for idx in (1...8).reversed() {
      let targetID = gauntletSessionID(idx)
      let before = try await markCount("session_first_frame", sessionID: targetID)
      try await openDrawer()
      let row = drawerRow(targetID)
      if !row.isHittable { app.swipeUp() }
      tap(row)
      try await waitForMark("session_first_frame", sessionID: targetID, after: before)
      try await waitUntil(timeout: 5) { self.button("Open sessions").exists }
    }

    try await summarizeSwitchingMetrics(prefix: "cached-and-subagent")
  }

  func testMeasureColdUncachedAndResumeSwitches() async throws {
    let rtts = [0, 180, 500]
    try await act("reset")
    try await act("clear-evidence")
    try await act("latency", ["rttMs": 0, "jitterMs": 0])
    var seedEnv = launchEnvironment
    seedEnv["OPENCODE_LAB_RESET_TRANSCRIPT_CACHE"] = "1"
    launch(environment: seedEnv)
    XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
    try await Task.sleep(for: .milliseconds(800))
    app.terminate()

    for rtt in rtts {
      try await markPhase("cold_launch_rtt\(rtt)")
      for _ in 0..<5 {
        app.terminate()
        try await act("reset")
        try await act("latency", ["rttMs": rtt, "jitterMs": 0])
        let before = try await markCount("session_first_frame")
        launch(environment: launchEnvironment)
        try await waitForMark("session_first_frame", sessionID: gauntletSessionID(1), after: before)
      }
    }

    // Foreground resume of running session at 0 / 180 / 500 ms RTT.
    for rtt in rtts {
      try await act("latency", ["rttMs": rtt, "jitterMs": 0])
      try await markPhase("resume_rtt\(rtt)")
      for _ in 0..<5 {
        let currentID = gauntletSessionID(1)
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .milliseconds(400))
        let dataBefore = try await markCount("session_data", sessionID: currentID)
        try await act("start", ["sessionID": currentID])
        app.activate()
        try await waitForMark("session_data", sessionID: currentID, after: dataBefore, timeout: .seconds(15))
        try await act("end", ["sessionID": currentID])
        try await Task.sleep(for: .milliseconds(250))
      }
    }

    // Uncached session switches at 0 / 180 / 500 ms RTT.
    for rtt in rtts {
      try await markPhase("uncached_switch_rtt\(rtt)")
      for _ in 0..<5 {
        app.terminate()
        try await act("reset")
        try await act("latency", ["rttMs": rtt, "jitterMs": 0])
        var uncachedEnv = launchEnvironment
        uncachedEnv["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = "1"
        uncachedEnv["OPENCODE_LAB_LAST_SESSION_ID"] = gauntletSessionID(8)
        launch(environment: uncachedEnv)
        XCTAssertTrue(text(containing: "Done. The composer stays reachable").waitForExistence(timeout: 15))
        let targetID = gauntletSessionID(2)
        let before = try await markCount("session_first_frame", sessionID: targetID)
        try await openDrawer()
        tap(drawerRow(targetID))
        try await waitForMark("session_first_frame", sessionID: targetID, after: before, timeout: .seconds(15))
      }
    }

    try await summarizeSwitchingMetrics(prefix: "cold-uncached-resume")
  }
}

@MainActor
final class PerformanceVoiceLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    super.launchEnvironment.merging([
      "OPENCODE_LAB_VOICE_DEMO": "1",
      "OPENCODE_LAB_VOICE_MUTE_OUTPUT": "1",
      "OPENCODE_LAB_VOICE_SCRIPT": ProcessInfo.processInfo.environment["PERF_VOICE_SCRIPT"] ?? "",
    ]) { $1 }
  }

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(ProcessInfo.processInfo.environment["NATIVE_PERF"] == "1")
    continueAfterFailure = false
  }

  func testIdleTranscript() async throws {
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab")
    measureSteadyState()
  }

  func testQuietVoiceCall() async throws {
    try await startCall()
    try await mute()
    try await Task.sleep(for: .seconds(12))
    // Prove the empty recording loaded instead of the fallback speech loop.
    XCTAssertFalse(text(containing: "Can you check why the upload test").exists)
    try await mark("voice_perf_quiet")
    measureSteadyState()
    capture("perf-quiet-voice")
    endVoiceCall()
  }

  func testBackgroundVoiceCall() async throws {
    try await startCall()
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(2))
    measureSteadyState()
    app.activate()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    endVoiceCall()
  }

  func testCoveredVoiceCall() async throws {
    try await startCall()
    try await mute()
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    try await mark("voice_perf_covered")
    measureSteadyState()
    capture("perf-covered-voice")
    tap(settingsBackButton)
    app.terminate()
  }

  private func startCall() async throws {
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab")
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(3))
  }

  /// Mutes from the orb's panel, then minimizes it.
  private func mute() async throws {
    tap(callOrb)
    tap(button("Mute"))
    tap(button("Minimize"))
    try await waitUntilStill([callOrb])
  }

  private func mark(_ name: String) async throws {
    var request = URLRequest(url: try XCTUnwrap(URL(string: serverURL + "/lab/mark")))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["name": name])
    let (_, response) = try await URLSession.shared.data(for: request)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
  }

  private func measureSteadyState() {
    let options = XCTMeasureOptions()
    options.iterationCount = 7
    measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options) {
      let idle = XCTNSPredicateExpectation(predicate: NSPredicate(value: false), object: nil)
      idle.isInverted = true
      XCTAssertEqual(XCTWaiter.wait(for: [idle], timeout: 3), .completed)
    }
  }
}
