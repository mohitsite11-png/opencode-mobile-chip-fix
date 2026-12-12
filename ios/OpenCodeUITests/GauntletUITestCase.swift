import XCTest

/// Suites driven by `scripts/gauntlet-fixture.py`. DEBUG launches restore a
/// cached production home snapshot and remembered session, so the app opens
/// already connected; each reset returns the fixture to its initial scenario.
///
/// The fixture's root session N is `ses_gauntlet_0N`, alternates between two
/// projects, and is one minute newer than N - 1.
@MainActor
class GauntletUITestCase: FixtureUITestCase {
  var cachedHomeSnapshot: String { gauntletHomeSnapshot(sessionCount: 8) }
  var rememberedSessionID: String { gauntletSessionID(1) }

  override var launchEnvironment: [String: String] {
    var env = super.launchEnvironment.merging([
      "OPENCODE_LAB_MARKS_URL": serverURL + "/lab/mark",
      "OPENCODE_LAB_CACHED_HOME_SNAPSHOT": cachedHomeSnapshot,
      "OPENCODE_LAB_LAST_SESSION_ID": rememberedSessionID,
      "OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE": "1",
    ]) { $1 }
    if let experiments = ProcessInfo.processInfo.environment["OPENCODE_LAB_EXPERIMENTS"] {
      env["OPENCODE_LAB_EXPERIMENTS"] = experiments
    }
    return env
  }

  /// The gauntlet has scenarios, not modes: every launch starts from a reset.
  override func reset(mode: String, emitEvent: Bool = true) async throws {
    try await act("reset")
  }

  /// Drives the fixture: `POST /lab/act {"action": action, ...parameters}`.
  @discardableResult
  func act(_ action: String, _ parameters: [String: Any] = [:]) async throws -> Data {
    try await fixture(path: "/lab/act", body: parameters.merging(["action": action]) { $1 })
  }

  /// One saved server, named as a phone would show it: the drawer's title.
  func connectDrawer() async throws {
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "Kit’s MacBook Pro"
    try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
  }

  var tuneURL: String {
    ProcessInfo.processInfo.environment["TUNE_URL"] ?? "http://127.0.0.1:4792"
  }

  @discardableResult
  func tune(_ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
    var request = URLRequest(url: try XCTUnwrap(URL(string: tuneURL + path)))
    request.timeoutInterval = 5
    if let body {
      request.httpMethod = "POST"
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Start the tune server first: \(String(decoding: data, as: UTF8.self))")
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  func tuningValue(_ key: String) -> String {
    app.staticTexts["tuning-value-\(key)"].label
  }

  /// Three fingers, twice, on the drawer's title.
  func summonTuning() {
    app.staticTexts["My Mac"].firstMatch.tap(withNumberOfTaps: 2, numberOfTouches: 3)
  }

  /// Schedules host-side screenshots at `delays` after the call, then runs
  /// `gesture` and attaches them. XCUITest blocks until the finger lifts, so
  /// this is how a test sees the screen mid-drag.
  func captureDuring(_ name: String, after delays: [Duration], _ gesture: () -> Void) async throws {
    let udid = try XCTUnwrap(ProcessInfo.processInfo.environment["SIMULATOR_UDID"], "Mid-gesture captures need the simulator")
    let names = delays.indices.map { "\(name)-\($0 + 1)" }
    for (shot, delay) in zip(names, delays) {
      _ = try await fixture(path: "/lab/screenshot", body: ["udid": udid, "name": shot, "delayMs": Int(delay / .milliseconds(1))])
    }
    gesture()
    for shot in names {
      var components = try XCTUnwrap(URLComponents(string: serverURL))
      components.path = "/lab/screenshot"
      components.queryItems = [URLQueryItem(name: "name", value: shot)]
      let url = try XCTUnwrap(components.url)
      let deadline = ContinuousClock.now + .seconds(10)
      while true {
        let object = try JSONSerialization.jsonObject(with: try await URLSession.shared.data(from: url).0) as? [String: Any]
        if object?["ready"] as? Bool == true {
          let png = try XCTUnwrap((object?["png"] as? String).flatMap { Data(base64Encoded: $0) }, "\(object?["error"] ?? "No screenshot")")
          let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
          attachment.name = shot
          attachment.lifetime = .keepAlways
          add(attachment)
          break
        }
        guard ContinuousClock.now < deadline else { return XCTFail("Timed out waiting for \(shot)") }
        try await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  static let gauntletTitles = [
    "Investigate slow startup", "Fix composer keyboard overlap", "Review push notification plan",
    "Add cursor-paged history", "Profile transcript rendering", "Tidy attachment picker",
    "Design the new session card", "Audit SSE reconnect timing", "Polish the native feature tour",
  ]
  static let gauntletSnapshotBase = 1_789_600_000_000.0

  func gauntletSessionID(_ index: Int) -> String { String(format: "ses_gauntlet_%02d", index) }
  func id(_ index: Int) -> String { gauntletSessionID(index) }
  func status(_ id: String) -> String { drawerRow(id).value as? String ?? "" }

  func gauntletSessionEntry(id: String, title: String, index: Int, updated: Double) -> [String: Any] {
    [
      "id": id, "title": title,
      "projectID": index % 2 == 0 ? "prj_gauntlet_app" : "prj_gauntlet_api",
      "directory": index % 2 == 0 ? "/fixture/gauntlet/app" : "/fixture/gauntlet/api",
      "updatedAt": Date(timeIntervalSince1970: updated / 1_000).timeIntervalSinceReferenceDate,
      "idleMilliseconds": Int64(updated),
      "model": ["id": "gauntlet-model", "providerID": "gauntlet"],
    ]
  }

  /// An encoded production `CachedHomeSnapshot` of the first `sessionCount`
  /// root sessions (newest first), for `OPENCODE_LAB_CACHED_HOME_SNAPSHOT`.
  func gauntletHomeSnapshot(
    sessionCount: Int,
    extraSessions: [[String: Any]] = [],
    activeSessionIDs: [String] = []
  ) -> String {
    let projects: [[String: Any]] = [
      ["id": "prj_gauntlet_app", "name": "Gauntlet app", "directory": "/fixture/gauntlet/app"],
      ["id": "prj_gauntlet_api", "name": "Gauntlet api", "directory": "/fixture/gauntlet/api"],
    ]
    let sessions = (1...sessionCount).reversed().map { index in
      gauntletSessionEntry(
        id: gauntletSessionID(index), title: Self.gauntletTitles[index - 1],
        index: index, updated: Self.gauntletSnapshotBase + Double(index) * 60_000
      )
    } + extraSessions
    let value: [String: Any] = [
      "serverID": "replaced-by-app", "version": "gauntlet",
      "snapshot": ["projects": projects, "sessions": sessions, "activeSessionIDs": activeSessionIDs],
    ]
    return String(data: try! JSONSerialization.data(withJSONObject: value), encoding: .utf8)!
  }
}
