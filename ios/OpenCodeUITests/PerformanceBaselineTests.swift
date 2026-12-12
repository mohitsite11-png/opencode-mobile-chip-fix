import XCTest

/// `scripts/perf-run.sh`'s scenarios (docs/performance.md). Each test marks
/// phases (`benchmark_phase:<scenario>:<condition>`) and drives the app; the
/// app's `perf_*` marks carry the durations, and the run's parser turns them
/// into medians and p90s. Opt-in: `PERF_BASELINE=1`.
@MainActor
final class PerformanceBaselineTests: GauntletUITestCase {
  override var cachedHomeSnapshot: String { perfHomeSnapshot() }

  override var serverURL: String {
    let env = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (env["PERF_PORT"] ?? env["GAUNTLET_PORT"] ?? env["TEST_RUNNER_GAUNTLET_PORT"] ?? "4400")
  }

  private var iterations: Int { Int(ProcessInfo.processInfo.environment["PERF_ITERATIONS"] ?? "") ?? 5 }

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(ProcessInfo.processInfo.environment["PERF_BASELINE"] == "1")
    continueAfterFailure = true
  }

  /// A fresh process on a reset fixture, settled on the remembered session.
  private func relaunch() async throws {
    app.terminate()
    try await act("reset")
    let before = try await perfMarks("perf_cold_first_timeline").count
    launch()
    let landed = try await waitForPerfMark("perf_cold_first_timeline", after: before, timeout: .seconds(30))
    XCTAssertTrue(landed, "The remembered session didn't load")
  }

  /// Process start → the remembered session's first REST-backed frame.
  func testColdStartToFirstTimeline() async throws {
    for condition in ["loopback", "cellular"] {
      try await perfPhase("cold:\(condition)")
      for _ in 0..<iterations {
        app.terminate()
        try await act("reset")
        if condition == "cellular" { try await apply(.cellular) }
        let before = try await perfMarks("perf_cold_first_timeline").count
        launch()
        let landed = try await waitForPerfMark("perf_cold_first_timeline", after: before, timeout: .seconds(30))
        XCTAssertTrue(landed, "No first timeline after a cold start (\(condition))")
      }
    }
    try await perfPhase("idle")
  }

  /// Opening the long session from a fresh launch, then every older page.
  func testOpenLongSession() async throws {
    for condition in ["loopback", "cellular"] {
      for iteration in 0..<iterations {
        try await relaunch()
        if condition == "cellular" { try await apply(.cellular) }
        try await perfPhase("long:\(condition)")
        let opened = try await perfOpen(longSessionID, timeout: .seconds(60))
        XCTAssertTrue(opened, "The long session didn't open (\(condition))")
        if opened, iteration == iterations - 1 {
          let paged = try await perfPageToOldest(longSessionID, timeout: .seconds(240))
          XCTAssertTrue(paged, "Older history didn't finish loading (\(condition))")
          capture("perf-long-\(condition)-oldest")
        }
        try await perfPhase("idle")
      }
    }
  }

  /// Ten switches around three sessions, the long one among them.
  func testSwitchBetweenThreeSessions() async throws {
    let cycle = [gauntletSessionID(2), longSessionID, gauntletSessionID(3)]
    for condition in ["loopback", "cellular"] {
      try await relaunch()
      if condition == "cellular" { try await apply(.cellular) }
      // Visit each once so the measured switches are between known sessions.
      for id in cycle { try await perfOpen(id, timeout: .seconds(60)) }
      try await perfPhase("switch:\(condition)")
      for index in 0..<10 {
        let id = cycle[index % cycle.count]
        let switched = try await perfOpen(id, timeout: .seconds(60))
        XCTAssertTrue(switched, "Switch \(index + 1) to \(id) didn't complete (\(condition))")
      }
      try await perfPhase("idle")
    }
  }

  /// Time to timeline and reconnect to fresh under each fault phase, with
  /// the long session in the rotation.
  func testFaultPhases() async throws {
    let cycle = [gauntletSessionID(1), longSessionID, gauntletSessionID(3)]
    try await relaunch()
    for id in cycle { try await perfOpen(id, timeout: .seconds(60)) }

    // Cellular: switches, then three short drops with the long session open.
    try await apply(.cellular)
    try await perfPhase("fault:cellular")
    for index in 0..<6 { try await perfOpen(cycle[index % cycle.count], timeout: .seconds(60)) }
    try await perfOpen(longSessionID, timeout: .seconds(60))
    for _ in 0..<3 {
      let before = try await perfMarks("perf_reconnect_fresh").count
      try await act("drop", ["ms": 2_000])
      let fresh = try await waitForPerfMark("perf_reconnect_fresh", after: before, timeout: .seconds(40))
      XCTAssertTrue(fresh, "No reconnect after a drop on cellular")
      try await Task.sleep(for: .seconds(2))
    }
    try await clear(.cellular)
    try await perfPhase("idle")

    // Flapping: keep switching while the link drops 3 s in every 10.
    try await perfPhase("fault:flapping")
    try await apply(.flapping)
    let flapping = ContinuousClock.now
    var index = 0
    while ContinuousClock.now - flapping < .seconds(45) {
      try await perfOpen(cycle[index % cycle.count], timeout: .seconds(30))
      index += 1
      try await Task.sleep(for: .seconds(2))
    }
    try await clear(.flapping)
    try await perfOpen(longSessionID, timeout: .seconds(40))
    try await Task.sleep(for: .seconds(3))
    try await perfPhase("idle")

    // Outage, then recovery, with the long session open.
    try await perfPhase("fault:outage")
    for _ in 0..<3 {
      let before = try await perfMarks("perf_reconnect_fresh").count
      try await apply(.outage)
      try await Task.sleep(for: .seconds(6))
      try await clear(.outage)
      let fresh = try await waitForPerfMark("perf_reconnect_fresh", after: before, timeout: .seconds(60))
      XCTAssertTrue(fresh, "No reconnect after an outage")
      try await Task.sleep(for: .seconds(2))
    }
    try await perfPhase("idle")
  }
}
