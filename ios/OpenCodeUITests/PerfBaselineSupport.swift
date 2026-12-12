import XCTest

/// The performance baseline's shared pieces (docs/performance.md), for any
/// suite on `scripts/gauntlet-fixture.py`: the long session, the fault phases,
/// phase marks, and waits on the app's `perf_*` marks (`PerfTimeline`).
enum PerfFault: String, CaseIterable {
  /// 180 ms RTT at 3 Mbps.
  case cellular
  /// Every connection lost for 3 s, every 10 s.
  case flapping
  /// The server answering 503 with its streams ended, until `clear`.
  case outage
}

extension GauntletUITestCase {
  /// 500+ messages with lots of tool calls, captured from a real V2 server
  /// (`perf/fixtures/long-session.json`).
  var longSessionID: String { "ses_gauntlet_long" }

  /// A home snapshot that also lists the heavy and long sessions.
  func perfHomeSnapshot() -> String {
    gauntletHomeSnapshot(sessionCount: 8, extraSessions: [
      gauntletSessionEntry(id: "ses_gauntlet_heavy", title: "Heavy session", index: 0, updated: Self.gauntletSnapshotBase - 60_000),
      gauntletSessionEntry(id: longSessionID, title: "Long session", index: 0, updated: Self.gauntletSnapshotBase - 120_000),
    ])
  }

  func apply(_ fault: PerfFault) async throws {
    switch fault {
    case .cellular: try await act("latency", ["profile": "cellular"])
    case .flapping: try await act("flap", ["enabled": true, "dropMs": 3_000, "everyMs": 10_000])
    case .outage: try await act("outage", ["enabled": true])
    }
  }

  func clear(_ fault: PerfFault) async throws {
    switch fault {
    case .cellular: try await act("latency", ["profile": "loopback"])
    case .flapping: try await act("flap", ["enabled": false])
    case .outage: try await act("outage", ["enabled": false])
    }
  }

  /// Everything the app marks from here on belongs to `name` in
  /// `scripts/perf-run.sh`'s report (`<phase>.<mark>`).
  func perfPhase(_ name: String) async throws {
    _ = try await fixture(path: "/lab/mark", body: ["name": "benchmark_phase:\(name)"])
  }

  /// The session the app shows: the last tapped since launch, else the remembered one.
  func currentSessionID() async throws -> String {
    let last = try await perfMarks(named: ["session_tap", "app_launch"]).last
    return last?["name"] as? String == "session_tap" ? last?["sessionID"] as? String ?? rememberedSessionID : rememberedSessionID
  }

  /// The fixture's marks named `name`, oldest first, across resets.
  func perfMarks(_ name: String, sessionID: String? = nil) async throws -> [[String: Any]] {
    try await perfMarks(named: [name], sessionID: sessionID)
  }

  func perfMarks(named names: [String], sessionID: String? = nil) async throws -> [[String: Any]] {
    var components = try XCTUnwrap(URLComponents(string: serverURL))
    components.path = "/lab/marks"
    components.queryItems = names.map { URLQueryItem(name: "name", value: $0) }
    let (data, _) = try await URLSession.shared.data(from: try XCTUnwrap(components.url))
    let marks = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["marks"] as? [[String: Any]] ?? []
    return marks.filter { sessionID == nil || $0["sessionID"] as? String == sessionID }
  }

  /// Waits for a mark beyond the `count` already seen; false on timeout.
  @discardableResult
  func waitForPerfMark(_ name: String, sessionID: String? = nil, after count: Int, timeout: Duration = .seconds(20)) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if try await perfMarks(name, sessionID: sessionID).count > count { return true }
      try await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  /// Opens a session from the drawer (unless it was the last one opened), scrolling to its row if needed, and
  /// waits until its switch completes (fresh rows on screen, card at rest).
  @discardableResult
  func perfOpen(_ sessionID: String, timeout: Duration = .seconds(30)) async throws -> Bool {
    // A tap on the session already open doesn't switch.
    if try await currentSessionID() == sessionID { return true }
    let before = try await perfMarks("perf_switch_complete", sessionID: sessionID).count
    try await openDrawer()
    let row = drawerRow(sessionID)
    for _ in 0..<6 where !row.isHittable { app.swipeUp(velocity: .slow) }
    tap(row)
    return try await waitForPerfMark("perf_switch_complete", sessionID: sessionID, after: before, timeout: timeout)
  }

  /// Scrolls the open transcript back until every older page has loaded.
  @discardableResult
  func perfPageToOldest(_ sessionID: String, timeout: Duration = .seconds(120)) async throws -> Bool {
    let before = try await perfMarks("perf_history_complete", sessionID: sessionID).count
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if try await perfMarks("perf_history_complete", sessionID: sessionID).count > before { return true }
      transcriptList.swipeDown(velocity: .fast)
    }
    return false
  }
}
