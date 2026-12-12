import CoreFoundation
import Foundation
import notify
import XCTest

/// Sync points for `scripts/lab-compare.sh`, which runs one UI test unchanged
/// against a before and an after build and lines the two recordings up on the
/// marker this test asks for. The script injects `scripts/lab-sync-marker.m`
/// into the app under test, so the marker works on any build, including one
/// older than this file; outside lab-compare every call here does nothing.
enum LabCompare {
  /// `TEST_RUNNER_LAB_COMPARE_MARKER`: the marker library lab-compare built.
  static var marker: String? { ProcessInfo.processInfo.environment["LAB_COMPARE_MARKER"] }
  static var isRecording: Bool { marker != nil }
  /// Which build this run records: `before` or `after`. A test can give one
  /// side a lab option the other lacks when both are the same build.
  static var side: String? { ProcessInfo.processInfo.environment["LAB_COMPARE_SIDE"] }
  /// The appearance lab-compare asked for (dark unless `--appearance light`).
  static var appearance: String? { ProcessInfo.processInfo.environment["LAB_COMPARE_APPEARANCE"] }
  /// Render-time animation speed (`1.0`, `0.5`, `0.25`, `0.1`) requested for the recorded moment.
  static var configuredTimeScale: Double {
    let env = ProcessInfo.processInfo.environment
    if let raw = env["LAB_COMPARE_TIME_SCALE"] ?? env["OPENCODE_LAB_TIME_SCALE"],
       let val = Double(raw), val > 0, val <= 2.0 {
      return val
    }
    return 1.0
  }

  /// What `FixtureUITestCase.launch` adds while recording: the marker, and the
  /// comparison's appearance unless the test chose one.
  static func launch(arguments: [String], environment: [String: String]) -> (arguments: [String], environment: [String: String]) {
    guard let marker else { return (arguments, environment) }
    var environment = environment
    environment["DYLD_INSERT_LIBRARIES"] = marker
    environment["OPENCODE_LAB_VSYNC_HEARTBEAT"] = "1"
    // `--env OPENCODE_LAB_…=…` reaches the app on both sides (`OPENCODE_LAB_TIME_SCALE`
    // is applied at the first sync marker so setup before the moment runs at 1x).
    for (key, value) in ProcessInfo.processInfo.environment
    where key.hasPrefix("OPENCODE_LAB_") && key != "OPENCODE_LAB_TIME_SCALE" && environment[key] == nil {
      environment[key] = value
    }
    var arguments = arguments
    if let appearance, !arguments.contains("-lab-interface-style") {
      arguments += ["-lab-interface-style", appearance]
    }
    return (arguments, environment)
  }

  enum Moment {
    /// The next touch-down the app receives (the tap that follows): both
    /// recordings line up on the frame where the app saw the touch.
    case nextTouch
    /// Now: for a scenario the test starts through the lab instead of a touch.
    case now
  }

  fileprivate static func post(_ name: String) {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("ai.opencode.lab-sync.\(name)" as CFString), nil, nil, true
    )
  }

  fileprivate nonisolated(unsafe) static var armedCount = 0
  fileprivate nonisolated(unsafe) static var speedAppliedCount = 0
  fileprivate nonisolated(unsafe) static var momentIndex = 0
  fileprivate nonisolated(unsafe) static var firstMomentWallTime: TimeInterval?
  fileprivate nonisolated(unsafe) static var appliedTimeScale: Double = 1.0

  fileprivate static func resetTestState() {
    momentIndex = 0
    firstMomentWallTime = nil
    appliedTimeScale = 1.0
  }

  fileprivate static let observeArmed: Void = {
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in LabCompare.armedCount += 1 },
      "ai.opencode.lab-sync.armed" as CFString, nil, .deliverImmediately
    )
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in LabCompare.speedAppliedCount += 1 },
      "ai.opencode.lab-sync.speed.applied" as CFString, nil, .deliverImmediately
    )
  }()
}

extension FixtureUITestCase {
  /// Marks a moment `scripts/lab-compare.sh` aligns the before and after
  /// recordings on. Call it right before each action (after any waits and
  /// scrolling), with the app at rest: until the next mark, the side that got
  /// there first holds its last frame.
  ///
  ///     try await markSyncPoint()
  ///     tap(app.buttons["background-activity"])
  func markSyncPoint(_ moment: LabCompare.Moment = .nextTouch, file: StaticString = #filePath, line: UInt = #line) async throws {
    guard LabCompare.isRecording else { return }
    let isFirstMoment = LabCompare.momentIndex == 0
    if isFirstMoment {
      let requested = LabCompare.configuredTimeScale
      if abs(requested - LabCompare.appliedTimeScale) > 1e-4 {
        try await setLabTimeScale(requested, file: file, line: line)
      }
    }
    LabCompare.momentIndex += 1
    _ = LabCompare.observeArmed
    let armed = LabCompare.armedCount
    LabCompare.post("arm")
    let deadline = Date().addingTimeInterval(3)
    while LabCompare.armedCount == armed {
      guard Date() < deadline else {
        return XCTFail("The app never armed the sync marker: was it launched through FixtureUITestCase.launch?", file: file, line: line)
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(175))
    if isFirstMoment {
      LabCompare.firstMomentWallTime = ProcessInfo.processInfo.systemUptime
    }
    switch moment {
    case .now:
      LabCompare.post("now")
    case .nextTouch:
      break
    }
  }

  /// Marks a named moment (`scripts/record-moment.sh --moments <name>`) and
  /// flashes the sync marker so the trimmer can cut `[moment - pre, moment + post]`
  /// with zero startup or trailing wait.
  func markMoment(
    _ name: String,
    at moment: LabCompare.Moment = .now,
    pre: Double? = nil,
    post: Double? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    guard LabCompare.isRecording else { return }
    let idx = LabCompare.momentIndex
    try await markSyncPoint(moment, file: file, line: line)
    let now = ProcessInfo.processInfo.systemUptime
    let first = LabCompare.firstMomentWallTime ?? now
    var payload: [String: Any] = [
      "name": "lab_moment",
      "moment": name,
      "index": idx,
      "scale": LabCompare.appliedTimeScale,
      "offsetMs": Int(((now - first) * 1000).rounded()),
    ]
    if let pre { payload["pre"] = pre }
    if let post { payload["post"] = post }
    if var components = URLComponents(string: serverURL) {
      components.path = "/lab/mark"
      components.query = nil
      if let url = components.url,
         let data = try? JSONSerialization.data(withJSONObject: payload) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try? await URLSession.shared.data(for: req)
      }
    }
  }

  /// Sets the render-time animation speed (`1.0`, `0.5`, `0.25`, `0.1`) in both
  /// the app (`AnimationTimeScale` + `UIWindow.layer.speed`) and `session-lab.py`.
  func setLabTimeScale(_ scale: Double, force: Bool = false, file: StaticString = #filePath, line: UInt = #line) async throws {
    guard force || LabCompare.isRecording else { return }
    _ = LabCompare.observeArmed
    let appliedBefore = LabCompare.speedAppliedCount
    var token: Int32 = 0
    if notify_register_check("ai.opencode.lab-sync.speed", &token) == NOTIFY_STATUS_OK {
      let encoded = UInt64(max(500, min(20000, (scale * 10000.0).rounded())))
      notify_set_state(token, encoded)
      notify_cancel(token)
    }
    notify_post("ai.opencode.lab-sync.speed")
    _ = try? await fixture(path: "/lab/time-scale", body: ["scale": scale])
    let deadline = Date().addingTimeInterval(3)
    while LabCompare.speedAppliedCount == appliedBefore {
      guard Date() < deadline else {
        return XCTFail("The app never applied the lab time scale (\(scale)x)", file: file, line: line)
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    LabCompare.appliedTimeScale = scale
  }

  /// Marks the end of the comparison: lab-compare keeps each recording up to
  /// here (plus a short tail) and holds the shorter side's last frame. Waits
  /// for the flash to reach the screen before the test ends the app.
  func markSyncEnd() async throws {
    guard LabCompare.isRecording else { return }
    if abs(LabCompare.appliedTimeScale - 1.0) > 1e-4 {
      try? await setLabTimeScale(1.0)
    }
    _ = LabCompare.observeArmed
    let armed = LabCompare.armedCount
    LabCompare.post("arm")
    let deadline = Date().addingTimeInterval(2)
    while LabCompare.armedCount == armed && Date() < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(175))
    LabCompare.post("end")
    try await Task.sleep(for: .seconds(0.8))
  }
}

/// Comparison scenarios for `scripts/lab-compare.sh`. Each skips outside it and
/// asserts only what it needs to keep going, so it runs on the before build too.
@MainActor
final class LabCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    LabCompare.resetTestState()
    try await super.setUp()
  }

  var forcedExperiments: String?
  /// The lab's scripted dictation instead of the microphone.
  var dictates = false
  private var dictatedText: String?
  /// Holds Launch Bloom at `t = 0` (`UILaunchScreen`) until `markMoment` fires.
  private var holdLaunchBloom = false
  private var tracesMotion = false

  /// `--env LAB_COMPARE_EXPERIMENTS=in-app-browser` turns experiments on in both builds.
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    if tracesMotion {
      environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    }
    if let experiments = forcedExperiments ?? ProcessInfo.processInfo.environment["LAB_COMPARE_EXPERIMENTS"] {
      environment["OPENCODE_LAB_EXPERIMENTS"] = experiments
    }
    if dictates {
      environment["OPENCODE_LAB_DICTATION"] = "1"
      if let dictatedText {
        environment["OPENCODE_LAB_DICTATION_TEXT"] = dictatedText
      } else {
        environment["OPENCODE_LAB_DICTATION_SENTENCES"] = "200"
      }
    }
    if holdLaunchBloom {
      environment["OPENCODE_LAB_HOLD_LAUNCH_BLOOM"] = "1"
    }
    return environment
  }

  /// OC-366: the composer folding under the dictation bar and back at the
  /// default size: tap to lock, × to cancel, a quick re-lock while the bar is
  /// still leaving, and × again.
  func testDictationFold() async throws {
    dictates = true
    try await openLabSession("intro", launchArguments: interfaceStyleArguments("dark"))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    let dismissReport = app.buttons["Dismiss report banner"]
    if dismissReport.exists { dismissReport.tapDrawn() }
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    try await waitUntilStill([mic])
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let micPoint = origin.withOffset(CGVector(dx: mic.frame.midX, dy: mic.frame.midY))
    let cancel = button("Cancel dictation")
    try await Task.sleep(for: .seconds(1))

    try await markSyncPoint()
    micPoint.tap()
    XCTAssertTrue(cancel.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.5))
    let cancelPoint = origin.withOffset(CGVector(dx: cancel.frame.midX, dy: cancel.frame.midY))

    try await markSyncPoint()
    cancelPoint.tap()
    try await Task.sleep(for: .milliseconds(150))
    micPoint.tap()
    XCTAssertTrue(cancel.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.5))

    try await markSyncPoint()
    cancelPoint.tap()
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }

  /// OC-453: dictating several lines into a docked permission's RequestBar
  /// ("Tell it what to do instead") and stopping into the 4-line capped field.
  func testRequestBarDictationFold() async throws {
    dictates = true
    dictatedText = "Write the new benchmark output to .lab-output/run-2 instead of deleting the previous baseline directory so we can compare both runs side by side and inspect the per-frame layout deltas"
    try await openLabSession("permission", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    let deny = button("request-deny")
    XCTAssertTrue(deny.waitForExistence(timeout: 10))
    let dismissReport = app.buttons["Dismiss report banner"]
    if dismissReport.exists { dismissReport.tapDrawn() }
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    try await waitUntilStill([deny, mic])
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let micPoint = origin.withOffset(CGVector(dx: mic.frame.midX, dy: mic.frame.midY))
    let cancel = button("Cancel dictation")
    let stop = button("Stop dictation")
    // Warm up the dictation scope's Metal pipeline before the first sync marker
    // so the recorded fold touch never stalls the main run loop on shader setup.
    micPoint.tap()
    XCTAssertTrue(stop.waitForExistence(timeout: 3))
    let stopPoint = origin.withOffset(CGVector(dx: stop.frame.midX, dy: stop.frame.midY))
    try await Task.sleep(for: .milliseconds(180))
    cancel.tapDrawn()
    try await waitUntilStill([deny, mic])
    try await Task.sleep(for: .milliseconds(600))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    try await markMoment("request-bar-dictation-fold", at: .nextTouch, pre: 0.15, post: 0.55)
    micPoint.tap()
    try await Task.sleep(for: .seconds(max(2.55, 0.7 / scale)))

    try await markMoment("request-bar-dictation-unfold", at: .nextTouch, pre: 0.15, post: 0.65)
    stopPoint.tap()
    try await Task.sleep(for: .seconds(max(1.0, 0.85 / scale)))
    try await markSyncEnd()
  }

  func openLabSession(_ checkpoint: String, launchArguments: [String] = []) async throws {
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: launchArguments)
  }

  /// Launch arguments per scripted scenario (`--scenario`).
  private static let scenarioLaunchArguments: [String: [String]] = [
    "showcase": ["-lab-link-previews"],
    // The shell glyph's tool row sits inside its Used N group: open it.
    "shell-glyph": ["-lab-link-previews", "-lab-expand-tools"],
    "stream-text": ["-lab-motion-trace"],
  ]

  /// A scripted lab scenario (`--scenario showcase|shell-glyph|stream-text`,
  /// `LAB_COMPARE_SCENARIO`): marked as the test asks the lab to start it.
  func testScenario() async throws {
    let env = ProcessInfo.processInfo.environment
    let scenario = env["LAB_COMPARE_SCENARIO"] ?? "showcase"
    try await openLabSession(scenario, launchArguments: Self.scenarioLaunchArguments[scenario] ?? ["-lab-link-previews"])
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(scenario == "stream-text" ? 1.8 : 4.0))
    try await markMoment(scenario, at: .now)
    var body: [String: Any] = [:]
    if scenario == "stream-text" {
      let scale = LabCompare.configuredTimeScale
      body["cadence"] = env["LAB_STREAM_CADENCE"] ?? "steady"
      if let rawParagraphs = env["LAB_STREAM_PARAGRAPHS"], let p = Int(rawParagraphs) {
        body["paragraphs"] = p
      } else {
        body["paragraphs"] = scale <= 0.12 ? 1 : 2
      }
      body["scale"] = scale
    }
    let response = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/\(scenario)", body: body)) as? [String: Any]
    let duration = (response?["durationMs"] as? Double ?? 0) / 1000
    try await Task.sleep(for: .seconds(duration + 0.35))
    try await waitForLab("the scenario's end", timeout: max(30, duration + 15)) {
      // Scenarios report their clock as `showcase`.
      (($0[scenario] ?? $0["showcase"]) as? [String: Any])?["active"] as? Bool == false
    }
    let settleSeconds = scenario == "stream-text"
      ? max(0.95, min(3.8, (LabCompare.configuredTimeScale <= 0.12 ? 0.32 : 0.96) / max(0.1, LabCompare.configuredTimeScale)))
      : 1.0
    try await Task.sleep(for: .seconds(settleSeconds))
    try await markSyncEnd()
  }

  /// Streams a deterministic assistant reply over SSE to showcase text arrival
  /// (`TranscriptTextReveal` + `RowGrowth` + `growthMask`) at any render-time speed.
  func testStreamText() async throws {
    let env = ProcessInfo.processInfo.environment
    try await openLabSession("stream-text", launchArguments: ["-lab-motion-trace"])
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.8))
    let scale = LabCompare.configuredTimeScale
    let cadence = env["LAB_STREAM_CADENCE"] ?? "steady"
    let paragraphs = env["LAB_STREAM_PARAGRAPHS"].flatMap(Int.init) ?? (scale <= 0.12 ? 1 : 2)
    try await markMoment("stream-text", at: .now)
    let response = try JSONSerialization.jsonObject(
      with: await fixture(path: "/lab/stream-text", body: [
        "cadence": cadence,
        "paragraphs": paragraphs,
        "scale": scale,
      ])
    ) as? [String: Any]
    let duration = (response?["durationMs"] as? Double ?? 0) / 1000
    try await Task.sleep(for: .seconds(duration + 0.35))
    try await waitForLab("the stream-text end", timeout: max(30, duration + 15)) {
      (($0["streamText"] ?? $0["showcase"]) as? [String: Any])?["active"] as? Bool == false
    }
    let settleSeconds = max(0.95, min(3.8, (scale <= 0.12 ? 0.32 : 0.96) / max(0.1, scale)))
    try await Task.sleep(for: .seconds(settleSeconds))
    try await markSyncEnd()
  }

  /// Scrolled up in a long session, the reader types and sends.
  func testSendWhileBrowsing() async throws {
    try await openLabSession("long")
    let last = text(containing: "Review detail 12:")
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 1500])
    let anchor = text(containing: "Review detail 4:")
    for _ in 0..<12 where !anchor.isHittable { transcriptList.swipeDown(velocity: .slow) }
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    message.typeText("What changed in the release notes?")
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint()
    tap(button("Send message"))
    try await Task.sleep(for: .seconds(5))
    try await markSyncEnd()
  }

  /// A run blocked on a test watcher, with a subagent and a dev server
  /// running: steering moves the watcher into the capsule while the steer
  /// runs (before: the steer waits dimmed).
  func testAutoBackgroundOnSteer() async throws {
    try await openLabSession("move-background")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 10))
    // Past the three seconds a build that offers Move to Background waits.
    let move = app.descendants(matching: .any)["move-to-background"]
    _ = move.waitForExistence(timeout: 4)
    try await waitUntilStill([capsule])
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    message.typeText("Check the failing snapshot first")
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint()
    tap(button("Send message"))
    // Before, the steer waits behind the watcher: wait without failing.
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline,
          !(capsule.label == "1 subagent · 2 shells" && text(containing: "Checking the failing snapshot assertion").exists) {
      try await Task.sleep(for: .milliseconds(100))
    }
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncEnd()
  }

  /// A run blocked on a test watcher for six seconds, marked as Working
  /// appears: whether the Working line offers Move to Background three
  /// seconds in.
  func testLongRunningShellWorkingLine() async throws {
    try await openLabSession("move-background")
    let working = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Working")).firstMatch
    XCTAssertTrue(working.waitForExistence(timeout: 10))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(6))
    try await markSyncEnd()
  }

  /// OC-477: the composer at rest under the background-work capsule, with two
  /// shells (Kit's Scrawl), then a subagent and both: the +, the mic and the
  /// capsule's glyph inset equally from their glass's edges. One mark: the
  /// counts then change on the same clock on both sides.
  func testOpticalInsets() async throws {
    try await openLabSession("background-work")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [0, 2]])
    try await waitUntil(timeout: 8) { capsule.label == "2 shells" }
    try await waitUntilStill([capsule])
    try await Task.sleep(for: .seconds(0.6))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(2.5))
    for counts in [[1, 0], [1, 2]] {
      _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
      try await Task.sleep(for: .seconds(2.5))
    }
    try await markSyncEnd()
  }

  /// The drawer's footer at rest (OC-477): New Session's symbol against the
  /// pill's leading end. One mark once the drawer has settled.
  func testOpticalInsetsDrawer() async throws {
    try await openLabSession("background-work")
    try await openDrawer()
    let newSession = button("New Session")
    try await waitUntilStill([newSession])
    try await Task.sleep(for: .seconds(0.6))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }

  /// The background-work capsule as its work comes and goes: it appears for
  /// one shell, gains a subagent group, counts up and back down, and leaves;
  /// then the same changes arrive a few frames apart. Marked at each change.
  func testBackgroundWorkCounts() async throws {
    try await openLabSession("background-work")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [0, 0]])
    try await waitUntil(timeout: 5) { !capsule.exists }
    try await Task.sleep(for: .seconds(1))
    for counts in [[0, 1], [1, 1], [1, 2], [2, 2], [2, 3], [2, 1], [1, 1], [0, 1], [0, 2], [0, 0]] {
      try await markSyncPoint(.now)
      _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
      try await Task.sleep(for: .seconds(1.3))
    }
    try await markSyncPoint(.now)
    for counts in [[0, 1], [1, 1], [1, 2], [2, 2], [3, 4]] {
      _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
      try await Task.sleep(for: .milliseconds(120))
    }
    try await Task.sleep(for: .seconds(1.3))
    try await markSyncPoint(.now)
    for counts in [[2, 2], [1, 1], [0, 1]] {
      _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
      try await Task.sleep(for: .milliseconds(120))
    }
    try await Task.sleep(for: .seconds(1.3))
    try await markSyncEnd()
  }

  /// OC-355: the Transcript playground's queued pill beside the background
  /// work capsule, dark then light. It read “2 queu…” with room to spare.
  func testQueuedPillTitle() async throws {
    for appearance in ["dark", "light"] {
      app.terminate()
      launch(arguments: ["-tuning-enabled", "YES", "-tuning-playground", "transcript"] + interfaceStyleArguments(appearance), environment: [:])
      let pill = app.buttons["queued-messages"].firstMatch
      XCTAssertTrue(pill.waitForExistence(timeout: 10))
      try await waitUntilStill([pill])
      try await markSyncPoint(.now)
      try await Task.sleep(for: .seconds(2))
    }
    try await markSyncEnd()
  }

  /// D-50 Rolling Numbers across the background-work capsule, Session sheet
  /// context % and cost, and Catch Up badge + "N Left" header.
  func testRollingNumbers() async throws {
    try await openLabSession("background-work")
    _ = try await fixture(path: "/lab/context", body: ["percent": 38, "cost": 0.18])
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 9]])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 9 shells" }
    try await waitUntilStill([capsule])
    try await Task.sleep(for: .seconds(0.8))

    // Sync 1: Background-work capsule carries (9 → 10, 10 → 9) and rapid 120 ms burst (8..14).
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 10]])
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(0.9))
    for counts in [[2, 10], [2, 9], [1, 8]] {
      _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
      try await Task.sleep(for: .seconds(0.9))
    }
    for shells in 9...14 {
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, shells]])
      try await Task.sleep(for: .milliseconds(120))
    }
    try await Task.sleep(for: .seconds(1.1))

    // Sync 2: Session sheet context % (79% → 80% → 99% → 100% → 19%) and cost ($0.18 → $2.35).
    let title = app.buttons["session-title"]
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    try await markSyncPoint()
    tap(title)
    let sheet = app.descendants(matching: .any)["session-sheet"]
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))

    for (pct, usd) in [(79, 0.89), (80, 1.04), (99, 1.95), (100, 2.10), (19, 2.35)] {
      _ = try await fixture(path: "/lab/context", body: ["percent": pct, "cost": usd])
      try await Task.sleep(for: .seconds(0.95))
    }

    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    if sheet.exists {
      sheet.swipeDown(velocity: .fast)
      app.swipeDown(velocity: .fast)
    }
    try await waitUntil(timeout: 5) { !sheet.exists }
    try await Task.sleep(for: .seconds(0.6))

    // Drawer Catch Up badge (2 → 9 → 10) and Sync 3: Catch Up "N Left" header (10 → 9 → 8 → 9 → 10).
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .milliseconds(600))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntilStill([catchUp])
    try await Task.sleep(for: .milliseconds(500))

    for unread in [9, 10] {
      _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": unread])
      try await Task.sleep(for: .seconds(0.9))
    }

    try await markSyncPoint()
    tap(catchUp)
    let remaining = app.staticTexts["catch-up-remaining"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.0))

    let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))
    for _ in 0..<2 {
      swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
      try await Task.sleep(for: .seconds(1.0))
    }
    let undo = app.buttons["Undo"]
    if undo.exists && undo.isEnabled {
      tap(undo)
      try await Task.sleep(for: .milliseconds(800))
      tap(undo)
      try await Task.sleep(for: .milliseconds(150))
    }
    try await markSyncEnd()
  }

  /// A turn's end: Working's finish and the reply's copy button taking its
  /// place. Marked at the send; the lab's reply lands on the same clock on
  /// both builds, so the finish falls about 3 s in.
  func testWorkingFinish() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 200])
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    message.typeText("Check the run's end")
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(button("Send message"))
    XCTAssertTrue(app.staticTexts["Final streamed message"].waitForExistence(timeout: 15))
    try await waitUntil(timeout: 8) { !self.app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Working")).firstMatch.exists }
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }

  /// The status orb (`AgentActivityGlyph`) across all ten states in the 120 pt
  /// preview and session chrome, aligned on the start of the sequence.
  func testActivityOrbStates() async throws {
    try await openLabSession("playground", launchArguments: ["-lab-expand-tools"])
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/play", body: ["action": "working-start"])
    _ = try await fixture(path: "/lab/play", body: ["action": "glyph-done", "delayMs": 200, "tps": 200])
    postOrb("done")
    postOrb("preview")
    try await Task.sleep(for: .milliseconds(400))
    postOrb("idle")
    try await Task.sleep(for: .seconds(2.5))
    let canvasTap = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
    try await markSyncPoint()
    canvasTap.tap()
    let sequence: [(String, Double)] = [
      ("startup", 1.4),
      ("thinking", 1.6),
      ("streaming", 1.6),
      ("tool", 1.6),
      ("longWork", 1.6),
      ("waiting", 1.6),
      ("handoff", 1.6),
      ("done", 2.2),
      ("tool", 1.2),
      ("failed", 2.2),
    ]
    for (state, duration) in sequence {
      postOrb(state)
      try await Task.sleep(for: .seconds(duration))
    }
    _ = try await fixture(path: "/lab/play", body: ["action": "glyph-end", "delayMs": 100, "tps": 200])
    _ = try await fixture(path: "/lab/play", body: ["action": "working-stop"])
    try await Task.sleep(for: .milliseconds(600))
    canvasTap.tap()
    try await markSyncEnd()
    postOrb("live")
  }

  /// Agent message arrival inner glow (`AgentMessageReveal`): a Voice delegation
  /// and a forwarded agent prompt arriving bright and decaying to the plain bubble.
  func testAgentMessageReveal() async throws {
    try await openLabSession("playground", launchArguments: ["-lab-reveal-slowmo", "3"])
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(2.5))
    let canvasTap = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
    try await markSyncPoint()
    canvasTap.tap()
    _ = try await fixture(path: "/lab/play", body: ["action": "voice-delivered", "delayMs": 200, "tps": 200])
    try await Task.sleep(for: .seconds(4.8))
    _ = try await fixture(path: "/lab/play", body: ["action": "agent-message", "delayMs": 200, "tps": 200])
    try await Task.sleep(for: .seconds(4.6))
    canvasTap.tap()
    try await markSyncEnd()
  }

  private func postOrb(_ command: String) {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName(("ai.opencode.lab.activity." + command) as CFString), nil, nil, true
    )
  }

  /// Back from the drawer into a session where a message arrived while the
  /// reader was in another one (`MotionAuditTests`' return-drawer).
  ///
  /// The 2500 ms `/lab/latency` and 0.4 s `openPause` are a timing heuristic
  /// intended to outlast the drawer's background prefetch (~1.2 s until tap) so
  /// the cached transcript renders before the delayed REST refresh returns, not
  /// a deterministic guarantee by themselves. Callers must inspect
  /// `before.lab-state.json` and `after.lab-state.json` (`windowMarks`) after
  /// capture to confirm that cached `snapshot_apply` and `motion_trace` frames
  /// for `ses_approval_root` precede `transcript_response` / `session_data` and
  /// the post-REST `snapshot_apply` (`inserted >= 2`).
  func testReturnToASessionWithANewMessage() async throws {
    tracesMotion = true
    defer { tracesMotion = false }
    addTeardownBlock { @MainActor in
      _ = try? await self.fixture(path: "/lab/latency", body: ["ms": 0])
    }
    try await openLabSession("long", launchArguments: ["-lab-motion-trace", "-lab-scroll-trace"])
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(1))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "bottom-loading"])
    try await Task.sleep(for: .seconds(1))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 2500])
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true, openPause: 0.4)
    try await Task.sleep(for: .seconds(6.5))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await markSyncEnd()
    if let trace = transcriptList.value as? String {
      print("[ScrollTraceSummary] \(trace)")
    }
  }

  /// Coming back to what arrived while the reader was away: one short reply
  /// from the drawer (read as the drawer arrives, so it's there as the
  /// session opens), then ten replies after a trip out of the app (the read
  /// after the return brings them).
  func testReturnToWhatArrivedWhileAway() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(1))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "reply"])
    try await Task.sleep(for: .seconds(1))
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true)
    try await Task.sleep(for: .seconds(2))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1.5))
    _ = try await fixture(path: "/lab/catch-up", body: ["shape": "many"])
    try await markSyncPoint(.now)
    app.activate()
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }

  /// Opening a short session for the first time since launch: its first
  /// window turns out to be the whole session, so the earlier-history row
  /// at its top leaves.
  func testOpenAShortSession() async throws {
    try await openLabSession("playground")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(1))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    // Relaunched on the other session, the lab session has nothing cached.
    app.terminate()
    launch()
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    try await Task.sleep(for: .seconds(3))
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true)
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
  }

  /// Back in a session whose reply streamed on while the reader was away.
  func testReturnWhileAReplyStreams() async throws {
    try await openLabSession("playground")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-long", "delayMs": 400, "tps": 25])
    try await Task.sleep(for: .seconds(1.5))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    try await returnThroughTheDrawer(to: "ses_approval_root", marked: true)
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }

  /// Opens the drawer and taps a session's row, marking both touches.
  func returnThroughTheDrawer(to sessionID: String, marked: Bool = false, openPause: Double = 0.8) async throws {
    let row = drawerRow(sessionID)
    if marked { try await markSyncPoint() }
    tap(button("Open sessions"))
    try await waitUntil(timeout: 8) { row.exists && row.isHittable }
    try await Task.sleep(for: .seconds(openPause))
    if marked { try await markSyncPoint() }
    row.tap()
    try await Task.sleep(for: .seconds(1.5))
  }

  /// The cases that once held space below the transcript's end: three quick
  /// sends from the bottom (each pending row leaving as its message lands),
  /// a short drag that dismisses the keyboard, and Jump to latest from
  /// history.
  func testBottomSpace() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 300])
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    let send = button("Send message")
    for index in 1...3 {
      message.typeText("Quick message \(index)")
      try await waitUntil(timeout: 3) { ["Send message", "Steer message"].contains(send.label) && send.isEnabled }
      if index == 1 { try await markSyncPoint() }
      send.tap()
      try await Task.sleep(for: .milliseconds(250))
    }
    try await waitForLabStreamToEnd(timeout: 30)
    try await Task.sleep(for: .seconds(2))

    // A short drag with the keyboard up dismisses it.
    if !app.keyboards.firstMatch.exists {
      tap(message)
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
      try await Task.sleep(for: .seconds(1))
    }
    try await markSyncPoint()
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(2.5))

    // Back to the end from history.
    let anchor = text(containing: "Review detail 4:")
    for _ in 0..<12 where !anchor.isHittable { transcriptList.swipeDown(velocity: .slow) }
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    tap(button("Scroll to latest"))
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
  }

  /// A message sent from outside the composer (as a voice call's agent sends
  /// one) into the idle session, whose newest page takes 4 s to load: marked
  /// as the lab sends it, and again as the reply settles.
  func testOutsideSend() async throws {
    try await openLabSession("long")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(4))
    try await markSyncPoint(.now)
    let sent = Date()
    _ = try await fixture(path: "/lab/outside-send", body: ["pageDelayMs": 4000, "thinkMs": 5000])
    try await waitForLabStreamToEnd(timeout: 30)
    // On the lab's clock, not when this poll noticed: the reply ends about
    // 5.3 s after the send.
    try await Task.sleep(for: .seconds(max(0, 6 - Date().timeIntervalSince(sent))))
    try await markSyncPoint(.now)
    // The settling read is held too.
    try await Task.sleep(for: .seconds(5.5))
    try await markSyncEnd()
  }

  /// Steer, then Stop (OC-166): a running reply, a steering message sent
  /// into it, then Stop. Marked at each send and at Stop.
  func testSteerThenStop() async throws {
    try await openLabSession("intro")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 30000])
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 8))
    tap(message)
    message.typeText("Check the build")
    let send = button("Send message")
    try await waitUntil(timeout: 4) { send.isEnabled }
    try await Task.sleep(for: .seconds(0.8))
    try await markSyncPoint()
    tap(send)
    XCTAssertTrue(app.staticTexts["Working"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))
    message.typeText("Use the staging bucket instead")
    try await waitUntil(timeout: 4) { send.label == "Steer message" && send.isEnabled }
    try await Task.sleep(for: .seconds(0.8))
    try await markSyncPoint()
    tap(send)
    XCTAssertTrue(app.staticTexts["Use the staging bucket instead"].waitForExistence(timeout: 5))
    try await waitForLab("the steering message waiting", timeout: 5) { ($0["queuedInputs"] as? [String])?.count == 1 }
    try await Task.sleep(for: .seconds(2))
    let stop = app.buttons["Stop"]
    XCTAssertTrue(stop.waitForExistence(timeout: 3))
    try await markSyncPoint()
    tap(stop)
    try await Task.sleep(for: .seconds(7))
    try await markSyncEnd()
  }

  /// Typography bug fixes: consecutive headings with inline code, file-path
  /// inline code pill, tabular digits in tables and day stamps, Increase
  /// Contrast in the header subtitle, and drawer time reveal under Reduce Motion.
  func testTypographyBugs() async throws {
    let env = ProcessInfo.processInfo.environment
    var args: [String] = ["-lab-reveal-trace"]
    if env["OPENCODE_LAB_CONTRAST"] == "1" {
      args += ["-lab-increase-contrast", "YES"]
    }
    if env["OPENCODE_LAB_REDUCE_MOTION"] == "1" {
      args += ["-lab-reduce-motion", "YES"]
    }
    try await openLabSession("typography-bugs", launchArguments: args)
    XCTAssertTrue(text(containing: "Why Stream.takeUntil changed").waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1.8))

    if env["OPENCODE_LAB_REDUCE_MOTION"] == "1" {
      try await markSyncPoint(.now)
      try await openDrawer()
      let row = firstDrawerRow
      XCTAssertTrue(row.waitForExistence(timeout: 5))
      row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(
        forDuration: 0.05,
        thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)),
        withVelocity: .slow,
        thenHoldForDuration: 1.6
      )
      try await Task.sleep(for: .seconds(0.8))
    }
    try await markSyncEnd()
  }

  /// Session view typography (D-52 option 2, Refined Standard, with Used N and
  /// Working at 17 pt body size): H1–H3 hierarchy, 92% prose with 100% bold,
  /// 4.5 pt prose leading, 13 pt tabular list numbers, 3 pt code leading, and
  /// 17 pt Used N and Working (`--test LabCompareTests/testSessionTypography`).
  func testSessionTypography() async throws {
    try await openLabSession("typography-session")
    XCTAssertTrue(text(containing: "Effect rc.118 upgrade").waitForExistence(timeout: 10))
    let usedTools = button("Used 5 tools")
    XCTAssertTrue(usedTools.waitForExistence(timeout: 5))
    try await waitUntilStill([usedTools])
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let usedToolsPoint = origin.withOffset(CGVector(dx: usedTools.frame.midX, dy: usedTools.frame.midY))
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(2.2))

    try await markSyncPoint()
    usedToolsPoint.tap()
    try await Task.sleep(for: .seconds(1.8))

    try await markSyncPoint()
    usedToolsPoint.tap()
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }

  /// Streamed assistant text reveal (`--test LabCompareTests/testStreamedTextReveal`):
  /// streams a multi-block Markdown reply (heading, wrapped prose, bullet list)
  /// followed by a syntax-highlighted Swift code block and closing line.
  func testStreamedTextReveal() async throws {
    try await openLabSession("playground")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-long", "delayMs": 150, "tps": 32])
    try await Task.sleep(for: .seconds(5.2))
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-code", "delayMs": 150, "tps": 32])
    try await Task.sleep(for: .seconds(4.2))
    try await markSyncEnd()
  }

  /// Cold-launch Bloom transition (OC-427, D-98 option 4): holds on the centred
  /// `LaunchMark` (`t = 0`) while the restored session paints underneath, then
  /// inhales and blooms into the live session at the moment marker.
  func testLaunchBloom() async throws {
    if LabCompare.side != "before" {
      holdLaunchBloom = true
    }
    defer {
      holdLaunchBloom = false
    }
    let env = ProcessInfo.processInfo.environment
    let isReduced = env["OPENCODE_LAB_REDUCE_MOTION"] == "1"
    var args: [String] = []
    if isReduced {
      args += ["-lab-reduce-motion", "YES"]
    }
    try await openLabSession("intro", launchArguments: args)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .milliseconds(500))

    let scale = max(0.05, LabCompare.configuredTimeScale)
    LabCompare.post("arm")
    LabCompare.post("prepare")
    try await Task.sleep(for: .milliseconds(400))

    let virtualDuration: Double = isReduced ? 0.45 : 0.90
    try await markMoment("launch-bloom", at: .now, pre: 0.15, post: virtualDuration + 0.25)
    try await Task.sleep(for: .seconds((virtualDuration + 0.45) / scale + 0.6))
    try await markSyncEnd()
  }

  /// OC-430: opening an empty session while its transcript and initial history
  /// page are still loading. The chat-bubbles glyph breathes in place centered
  /// between the header and composer, then stops breathing as "No messages yet"
  /// and its subtitle reveal with MotionBlurReveal.
  func testEmptySessionWhileLoading() async throws {
    try await openLabSession("empty", launchArguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(0.8))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    let row = drawerRow("ses_approval_root")
    tap(button("Open sessions"))
    try await waitUntil(timeout: 8) { row.exists && row.isHittable }
    try await Task.sleep(for: .seconds(0.6))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 1800])
    try await markSyncPoint()
    row.tap()
    try await Task.sleep(for: .seconds(4.2))
    try await markSyncEnd()
  }

  /// OC-430: opening a session whose cold load settles with messages. The
  /// centered chat-bubbles glyph breathes while loading, then fades out in
  /// place as the transcript messages fade in.
  func testLoadedSessionWhileLoading() async throws {
    try await openLabSession("empty", launchArguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(0.8))
    try await returnThroughTheDrawer(to: "ses_lab_other_upload")
    let row = drawerRow("ses_approval_root")
    tap(button("Open sessions"))
    try await waitUntil(timeout: 8) { row.exists && row.isHittable }
    try await Task.sleep(for: .seconds(0.6))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 1800])
    _ = try await fixture(path: "/lab/catch-up", body: ["count": 4])
    try await markSyncPoint()
    row.tap()
    try await Task.sleep(for: .seconds(0.5))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 0])
    try await Task.sleep(for: .seconds(3.7))
    try await markSyncEnd()
  }

  /// OC-446 / D-106: OpenCode mark loading (`ExperimentalFeature.markLoading`): connects
  /// from `AppView.connectionView` (`Servers`), which looks as on `main` (wordmark, and a
  /// `ProgressView` in `savedServerList`), then opens into the loading session
  /// (`TranscriptEmptyView`), showing the 40 pt `Tilt Rock` mark while its first page read
  /// fails twice and is retried (R-159 round 4: only the rocking mark, nothing added), then
  /// its hand-off as messages arrive (R-159 / D-107: it lifts and dissolves while a feathered
  /// wipe uncovers the messages from the composer up, `TranscriptMarkHandoff`), vs `main`'s
  /// breathing bubble glyph. `-lab-mark-handoff-trace` prints what the hand-off did.
  func testMarkLoading() async throws {
    forcedExperiments = "mark-loading"
    defer { forcedExperiments = nil }
    var env = launchEnvironment
    env["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    env["OPENCODE_LAB_EXTRA_SERVERS"] = "http://127.0.0.1:1"
    env["OPENCODE_LAB_LAST_SESSION_ID"] = "ses_approval_root"
    env["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = "1"
    try await start(
      mode: "empty",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-mark-handoff-trace"],
      environment: env
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))

    // Switch to the unreachable extra server to reach `AppView.connectionView` (`Servers`),
    // then clear the error card and extra row so `savedServerList` rests cleanly before the sync mark.
    try await openDrawer()
    let drawerTitle = app.descendants(matching: .any)["drawer-title"]
    XCTAssertTrue(drawerTitle.waitForExistence(timeout: 5))
    tap(drawerTitle)
    let deadServer = app.buttons["Server 1"].exists ? app.buttons["Server 1"] : app.switches["Server 1"]
    XCTAssertTrue(deadServer.waitForExistence(timeout: 5))
    tap(deadServer)

    let manualButton = app.buttons["Enter a Server Manually"]
    XCTAssertTrue(manualButton.waitForExistence(timeout: 10))
    tap(manualButton)
    let cancelButton = app.navigationBars.buttons["Cancel"]
    XCTAssertTrue(cancelButton.waitForExistence(timeout: 5))
    tap(cancelButton)
    try await waitUntil(timeout: 5) { !cancelButton.exists }

    let removeDead = app.buttons["Remove 127.0.0.1:1"]
    if removeDead.waitForExistence(timeout: 2) {
      tap(removeDead)
      let confirmRemove = app.buttons["Remove Server"]
      if confirmRemove.waitForExistence(timeout: 3) {
        tap(confirmRemove)
      }
    }

    let myMac = button("My Mac")
    XCTAssertTrue(myMac.waitForExistence(timeout: 5))
    _ = try await fixture(path: "/lab/catch-up", body: ["count": 4])
    // The session's first page read fails twice (503) before it lands: the app retries it,
    // and the mark just keeps rocking until the third read hands off to the messages.
    _ = try await fixture(path: "/lab/page-failures", body: ["count": 2])
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 600])
    _ = try await fixture(path: "/lab/latency", body: ["ms": 1150])
    try await Task.sleep(for: .milliseconds(600))

    try await markSyncPoint()
    tap(myMac)
    try await Task.sleep(for: .milliseconds(1450))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await Task.sleep(for: .milliseconds(6000))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 0])
    _ = try await fixture(path: "/lab/page-failures", body: ["count": 0])
    try await markSyncEnd()

    // What the loading mark's hand-off did (`MarkHandoffTrace`); builds before it publish nothing.
    let handoffTrace = app.descendants(matching: .any)["mark-handoff-trace"]
    let handoffEvents = handoffTrace.exists ? (handoffTrace.value as? String ?? "") : "(no trace)"
    print("[mark-handoff-trace] \(LabCompare.side ?? "-"): \(handoffEvents)")
    let traceAttachment = XCTAttachment(string: handoffEvents)
    traceAttachment.name = "mark-handoff-trace"
    traceAttachment.lifetime = .keepAlways
    add(traceAttachment)
    if let dir = ProcessInfo.processInfo.environment["OPENCODE_CAPTURE_DIR"], !dir.isEmpty {
      try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
      try? handoffEvents.write(toFile: (dir as NSString).appendingPathComponent("mark-handoff-trace-\(LabCompare.side ?? "x").txt"), atomically: true, encoding: .utf8)
    }

    if LabCompare.side == "after" {
      try await Task.sleep(for: .milliseconds(400))
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 2000])
      app.terminate()
      launch(
        arguments: interfaceStyleArguments("light"),
        environment: env
      )
      try await Task.sleep(for: .milliseconds(1100))
      if let dir = ProcessInfo.processInfo.environment["OPENCODE_CAPTURE_DIR"], !dir.isEmpty {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: dir).appendingPathComponent("mark-loading-light.png")
        try? app.screenshot().pngRepresentation.write(to: url)
      }
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 0])
    }
  }

  /// OC-431: an unread notification arriving on the top-left drawer button while
  /// the reader is in a session (`DrawerBadgeDot`, arriving on `Motion.microIn`).
  func testDrawerDotArrival() async throws {
    try await openLabSession("intro", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    let openSessions = button("Open sessions")
    XCTAssertTrue(openSessions.waitForExistence(timeout: 5))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await waitUntilStill([openSessions])
    try await Task.sleep(for: .seconds(1.0))

    let scale = LabCompare.configuredTimeScale
    try await markMoment("drawer-dot-arrival", at: .now, pre: 0.15, post: 0.90)
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 1])
    let settleWall = max(1.1, 1.05 / max(0.1, scale))
    try await Task.sleep(for: .seconds(settleWall))
    try await markSyncEnd()
  }
  /// OC-375: while browsing mid-history with the previous reply peeking under
  /// the header, updates that expand the reply above and append new messages
  /// at the tail must hold the reading row steady on screen.
  func testBrowsingAnchorHold() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))

    let header = button("Open sessions").frame.maxY
    let middle = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let anchorText = "Review detail 8:"
    for _ in 0..<15 {
      let rows = transcriptList.descendants(matching: .any)
        .matching(NSPredicate(format: "label BEGINSWITH %@", anchorText))
        .allElementsBoundByIndex
      let top = rows.map(\.frame.minY).filter { $0 > 0 && $0 < app.frame.maxY }.min()
      if let top, top >= header + 20, top <= header + 36 { break }
      let distance = top.map { max(-260, min(260, header + 28 - $0)) } ?? 220
      middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: .slow, thenHoldForDuration: 0.3)
      try await Task.sleep(for: .milliseconds(450))
    }
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.0))

    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/browsing-update", body: ["target": 7, "step": 1])
    try await Task.sleep(for: .seconds(1.8))

    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/browsing-update", body: ["target": 7, "step": 2])
    try await Task.sleep(for: .seconds(1.8))
    try await markSyncEnd()
  }

  /// Drawer search pill open and close (`scripts/proof drawer-search`): opens
  /// the drawer, taps `drawer-search` to expand the glass search pill across
  /// the header, and taps Cancel to fold it back into its circular button.
  func testDrawerSearch() async throws {
    var env = launchEnvironment
    env["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    try await start(
      mode: "intro",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"),
      environment: env
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 3])
    try await Task.sleep(for: .milliseconds(600))

    try await openDrawer()
    let search = app.buttons["drawer-search"]
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    try await waitUntilStill([search])

    // Warm up the software keyboard process once before recording sync points
    // so cold keyboard launch does not jitter the recorded open transition.
    let origin = app.coordinate(withNormalizedOffset: .zero)
    origin.withOffset(CGVector(dx: search.frame.midX, dy: search.frame.midY)).tap()
    let field = app.textFields["Search sessions"]
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))
    let warmCancel = app.buttons["drawer-search-cancel"].exists ? app.buttons["drawer-search-cancel"] : app.buttons["Cancel"]
    XCTAssertTrue(warmCancel.waitForExistence(timeout: 3))
    let cancelFrame = warmCancel.frame
    let cancelTap = origin.withOffset(CGVector(dx: cancelFrame.midX, dy: cancelFrame.midY))
    cancelTap.tap()
    try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists && search.exists }
    try await waitUntilStill([search])
    try await Task.sleep(for: .milliseconds(700))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    let settleSeconds = max(1.0, 0.55 / scale)
    let searchFrame = search.frame
    let searchTap = origin.withOffset(CGVector(dx: searchFrame.midX, dy: searchFrame.midY))

    try await markSyncPoint()
    searchTap.tap()
    try await Task.sleep(for: .seconds(settleSeconds))

    try await markSyncPoint()
    cancelTap.tap()
    try await Task.sleep(for: .seconds(settleSeconds))
    try await markSyncEnd()
  }

  /// Generic lab-link / checkpoint driver for `scripts/proof <lab-link>`.
  func testLabLink() async throws {
    let env = ProcessInfo.processInfo.environment
    let appearance = LabCompare.appearance ?? "dark"
    if let playground = env["LAB_COMPARE_PLAYGROUND"], !playground.isEmpty {
      app.terminate()
      launch(
        arguments: ["-tuning-enabled", "YES", "-tuning-playground", playground] + interfaceStyleArguments(appearance),
        environment: [:]
      )
      try await Task.sleep(for: .seconds(1.5))
      let scale = max(0.1, LabCompare.configuredTimeScale)
      try await markSyncPoint()
      let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.2)
      try await Task.sleep(for: .seconds(max(1.0, 0.6 / scale)))
      try await markSyncEnd()
      return
    }
    let checkpoint = env["LAB_COMPARE_CHECKPOINT"] ?? "intro"
    try await openLabSession(checkpoint, launchArguments: interfaceStyleArguments(appearance))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    if env["LAB_COMPARE_DRAWER"] == "1" {
      _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
      try await openDrawer()
    }
    try await Task.sleep(for: .seconds(1.2))
    let scale = max(0.1, LabCompare.configuredTimeScale)
    if let action = env["LAB_COMPARE_ACTION"], !action.isEmpty {
      try await markSyncPoint(.now)
      let path = action.hasPrefix("/") ? action : "/lab/\(action)"
      _ = try await fixture(path: path, body: [:])
      try await Task.sleep(for: .seconds(max(1.4, 0.9 / scale)))
    } else {
      try await markSyncPoint()
      let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.2)
      try await Task.sleep(for: .seconds(max(1.0, 0.6 / scale)))
    }
    try await markSyncEnd()
  }

  /// OC-448: dragging an unpinned session up to pin it (with and without
  /// existing pins) and dragging a pinned session down into Recents to unpin it.
  /// `OPENCODE_LAB_PIN_DROP_ONLY=1` records only the empty-pins moment.
  func testDragToPin() async throws {
    let env = ProcessInfo.processInfo.environment
    let args = interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-pin-drag-trace"]
    let emptyOnly = env["OPENCODE_LAB_PIN_DROP_ONLY"] == "1"

    try await openLabSession("intro", launchArguments: args)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 5])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .seconds(0.8))

    try await openDrawer()
    let recents = app.staticTexts["Recents"]
    XCTAssertTrue(recents.waitForExistence(timeout: 8))
    func sessionRow(_ prefix: String) -> XCUIElement {
      app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", prefix)).firstMatch
    }
    for prefix in ["Fix login flow", "Background check 5", "Background check 4", "Background check 3"] {
      let row = sessionRow(prefix)
      if row.exists, (row.value as? String ?? "").contains("Pinned") {
        row.press(forDuration: 0.8)
        if app.buttons["Unpin"].waitForExistence(timeout: 2) {
          tap(app.buttons["Unpin"])
          try await waitUntil(timeout: 2) { !(row.value as? String ?? "").contains("Pinned") }
        }
      }
    }

    let firstRecent = sessionRow("Background check 5")
    let secondRecent = sessionRow("Background check 4")
    XCTAssertTrue(firstRecent.waitForExistence(timeout: 5))
    try await waitUntilStill([recents, firstRecent])
    try await Task.sleep(for: .milliseconds(500))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    let holdDuration = 0.65 / scale
    let settleDuration = 1.35 / scale
    let origin = app.coordinate(withNormalizedOffset: .zero)

    // Moment 1: Empty-pins case — drag an unpinned row up to the top drop zone.
    let emptyTarget = origin.withOffset(CGVector(dx: firstRecent.frame.midX, dy: recents.frame.minY + 18))
    try await markMoment("pin-from-empty", at: .nextTouch, pre: 0.15)
    firstRecent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.45,
      thenDragTo: emptyTarget,
      withVelocity: .slow,
      thenHoldForDuration: holdDuration
    )
    try await Task.sleep(for: .seconds(settleDuration))

    if emptyOnly {
      try await markSyncEnd()
      try await Task.sleep(for: .milliseconds(400))
      return
    }

    // Moment 2: Existing-pins case — drag a second unpinned row into Pinned at index 0.
    XCTAssertTrue(secondRecent.waitForExistence(timeout: 5))
    try await waitUntilStill([firstRecent, secondRecent])
    let topPinTarget = origin.withOffset(CGVector(dx: firstRecent.frame.midX, dy: firstRecent.frame.minY + 8))
    try await markMoment("pin-into-existing", at: .nextTouch, pre: 0.15)
    secondRecent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.45,
      thenDragTo: topPinTarget,
      withVelocity: .slow,
      thenHoldForDuration: holdDuration
    )
    try await Task.sleep(for: .seconds(settleDuration))

    // Moment 3: Dragging a pinned row down into Recents unpins it.
    try await waitUntilStill([secondRecent, recents])
    let unpinTarget = origin.withOffset(CGVector(dx: secondRecent.frame.midX, dy: recents.frame.maxY + 80))
    try await markMoment("unpin-by-drag", at: .nextTouch, pre: 0.15)
    secondRecent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.45,
      thenDragTo: unpinTarget,
      withVelocity: .slow,
      thenHoldForDuration: holdDuration
    )
    try await Task.sleep(for: .seconds(settleDuration))
    try await markSyncEnd()
  }

  /// OC-436: Catch Up in the session drawer collapsing smoothly when its count
  /// reaches zero, expanding back in when unread sessions arrive, and the
  /// Catch Up card stack expanding smoothly into a session when tapping the
  /// card's title.
  func testDrawerCatchUpExit() async throws {
    try await openLabSession("intro", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .milliseconds(600))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    let firstRow = drawerRow("ses_lab_other_upload")
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    XCTAssertTrue(firstRow.waitForExistence(timeout: 5))
    try await waitUntilStill([catchUp, firstRow])
    try await Task.sleep(for: .milliseconds(500))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    let settle = max(1.3, 0.95 / scale)
    try await setLabTimeScale(scale)
    try await Task.sleep(for: .milliseconds(250))

    // Sync 1: Catch Up exits the drawer as unread count drops to zero.
    try await pulseSyncNow()
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 0])
    try await Task.sleep(for: .seconds(settle))

    // Sync 2: Catch Up enters the drawer as unread sessions arrive.
    try await pulseSyncNow()
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .seconds(settle))

    // Sync 3: Open Catch Up, then tap the card's title to expand smoothly into the session.
    tap(catchUp)
    let remaining = app.staticTexts["catch-up-remaining"]
    let title = app.buttons["session-title"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    let titleFrame = title.frame
    let titlePoint = app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: titleFrame.midX, dy: titleFrame.midY))
    try await Task.sleep(for: .seconds(max(1.2, 0.85 / scale)))

    try await pulseSyncNow()
    titlePoint.tap()
    try await Task.sleep(for: .seconds(max(1.2, 0.85 / scale)))
    try await pulseSyncEnd()
  }

  /// OC-436: What’s New and Catch Up in the session drawer collapsing smoothly
  /// after What’s New has been seen and when unread sessions are cleared.
  func testDrawerWhatsNewExit() async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "intro")
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 1])
    var env = launchEnvironment
    env["OPENCODE_LAB_WHATS_NEW"] = "unseen"
    launch(
      arguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"),
      environment: env
    )
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    let whatsNew = app.buttons["drawer-whats-new"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    XCTAssertTrue(whatsNew.waitForExistence(timeout: 5))
    try await waitUntilStill([catchUp, whatsNew])
    try await Task.sleep(for: .milliseconds(500))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    let settle = max(1.1, 0.85 / scale)
    try await setLabTimeScale(scale)
    try await Task.sleep(for: .milliseconds(250))

    // Push What’s New over the drawer, then close it so the row collapses on return.
    tap(whatsNew)
    let bar = app.navigationBars["What’s New"]
    XCTAssertTrue(bar.waitForExistence(timeout: 5))
    let back = bar.buttons["BackButton"]
    XCTAssertTrue(back.waitForExistence(timeout: 5))
    let backFrame = back.frame
    let backPoint = app.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: backFrame.midX, dy: backFrame.midY))
    try await Task.sleep(for: .milliseconds(800))

    try await pulseSyncNow()
    backPoint.tap()
    try await Task.sleep(for: .seconds(settle))

    // Clear the remaining unread session so Catch Up collapses too.
    try await pulseSyncNow()
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 0])
    try await Task.sleep(for: .seconds(settle))
    try await pulseSyncEnd()
  }

  /// Holds the sync marker for ~170 ms (within lab-compare's 200 ms cover
  /// window), then waits past lab-sync-marker's 100 ms removal timer while the
  /// main queue is idle so a subsequent XCTest tap never blocks layer removal.
  private func pulseSyncNow() async throws {
    try await markSyncPoint(.now)
    for _ in 0..<2 {
      try await Task.sleep(for: .milliseconds(35))
      LabCompare.post("now")
    }
    _ = app.frame
    try await Task.sleep(for: .milliseconds(120))
  }

  private func pulseSyncEnd() async throws {
    LabCompare.post("end")
    for _ in 0..<2 {
      try await Task.sleep(for: .milliseconds(35))
      LabCompare.post("end")
    }
    _ = app.frame
    try await Task.sleep(for: .milliseconds(120))
    _ = app.frame
    try await Task.sleep(for: .seconds(0.9))
  }

  /// Scroll Jumps Round 2 (items 1–3): (1) row resizing above while user scrolls
  /// (`f3-scroll / d`), (2) Jump to latest (`↓`) when browsing window trims (`g2-a`),
  /// and (3) sending a message while browsing in the evicted prefix (`g-evicted`).
  func testScrollJumpsRound2() async throws {
    try await openLabSession("long")
    XCTAssertTrue(text(containing: "Review detail 12:").waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(0.8))

    // Scroll up into history so `Scroll to latest` appears and `browsingWindowStartID` pins the window.
    let middle = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    for _ in 0..<4 {
      middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 240)), withVelocity: .slow, thenHoldForDuration: 0.15)
      try await Task.sleep(for: .milliseconds(350))
    }
    let jump = button("Scroll to latest")
    XCTAssertTrue(jump.waitForExistence(timeout: 4))

    // (2) `f3-scroll / d`: expand a row above while the user scrolls through mid-history.
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/browsing-update", body: ["target": 4, "step": 1])
    middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -90)), withVelocity: .slow, thenHoldForDuration: 0.25)
    _ = try await fixture(path: "/lab/browsing-update", body: ["target": 4, "step": 2])
    try await Task.sleep(for: .seconds(1.4))

    // (1) `g2-a`: append tail messages while browsing so the window exceeds `visibleLimit`, then tap `↓`.
    _ = try await fixture(path: "/lab/catch-up", body: ["count": 8])
    try await Task.sleep(for: .seconds(0.8))
    try await markSyncPoint()
    tap(jump)
    try await Task.sleep(for: .seconds(1.6))

    // (3) `g-evicted`: scroll back up into the prefix, append tail items, and send from the composer.
    for _ in 0..<5 {
      middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .slow, thenHoldForDuration: 0.15)
      try await Task.sleep(for: .milliseconds(300))
    }
    _ = try await fixture(path: "/lab/catch-up", body: ["count": 10])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Ship the scroll fixes")
    let send = button("Send message")
    try await waitUntil(timeout: 4) { send.isEnabled }
    try await Task.sleep(for: .seconds(0.6))
    try await markSyncPoint()
    tap(send)
    try await Task.sleep(for: .seconds(2.0))
    try await markSyncEnd()
  }

  /// OC-480: scrolling a populated drawer in dark mode while a background
  /// session runs (`ActivityRing` spinner) and unread/waiting badges are shown.
  func testDrawerScrollPerf() async throws {
    try await openLabSession("intro", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 12])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 9500])
    try await Task.sleep(for: .milliseconds(600))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    let firstRow = drawerRow("ses_lab_other_upload")
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    XCTAssertTrue(firstRow.waitForExistence(timeout: 5))
    try await waitUntilStill([catchUp, firstRow])
    try await Task.sleep(for: .milliseconds(600))

    let listPoint = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.68))

    try await pulseSyncNow()
    listPoint.press(forDuration: 0.05, thenDragTo: listPoint.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .seconds(1.2))

    try await pulseSyncNow()
    listPoint.press(forDuration: 0.05, thenDragTo: listPoint.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .seconds(1.2))

    try await pulseSyncNow()
    listPoint.press(forDuration: 0.05, thenDragTo: listPoint.withOffset(CGVector(dx: 0, dy: 480)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .seconds(1.4))
    try await pulseSyncEnd()
  }
}
