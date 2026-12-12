import XCTest

extension VoiceCallTests {
  /// A still plus every control's frame (points, screen space), so the
  /// composer's spacing can be measured against the pixels.
  func captureComposer(_ name: String, _ elements: [String: XCUIElement]) {
    capture(name)
    var frames: [String: [Double]] = [:]
    let composer = app.descendants(matching: .any)["session-composer"]
    for (key, element) in elements.merging(["composer": composer], uniquingKeysWith: { a, _ in a }) where element.exists {
      let f = element.frame
      frames[key] = [f.minX, f.minY, f.width, f.height].map(Double.init)
    }
    frames["screen"] = [0, 0, Double(app.frame.width), Double(app.frame.height)]
    let data = (try? JSONSerialization.data(withJSONObject: frames, options: [.sortedKeys])) ?? Data()
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = name + "-frames"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func assertComposerTargets(plus: XCUIElement, mic: XCUIElement, trailing: XCUIElement, _ run: String, file: StaticString = #filePath, line: UInt = #line) {
    for (name, element) in [("+", plus), ("mic", mic), ("trailing", trailing)] {
      XCTAssertTrue(element.exists, "\(run): \(name) exists", file: file, line: line)
      XCTAssertGreaterThanOrEqual(element.frame.width, 44, "\(run): \(name) target width", file: file, line: line)
      XCTAssertGreaterThanOrEqual(element.frame.height, 44, "\(run): \(name) target height", file: file, line: line)
    }
    XCTAssertLessThanOrEqual(mic.frame.maxX, trailing.frame.minX + 0.5, "\(run): the mic stays clear of the trailing control", file: file, line: line)
    XCTAssertEqual(mic.frame.midY, trailing.frame.midY, accuracy: 1, "\(run): the mic and the trailing control share a row", file: file, line: line)
    XCTAssertEqual(plus.frame.midY, trailing.frame.midY, accuracy: 1, "\(run): + shares the row", file: file, line: line)
  }

  func reportSessions() async throws -> [String: Any] {
    try await fetchLabState()["reportSessions"] as? [String: Any] ?? [:]
  }
}

/// Shared with `VoiceResumeLabTests`, which runs the resume flow.
extension SessionLabUITestCase {
  func postLabTrigger(_ name: String) {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true
    )
  }

}

extension VoiceResumeLabTests {
  func runResumeFlow(envKey: String, url: String, prefix: String) async throws {
    struct Telemetry: Decodable {
      struct CueEvent: Decodable { var cue: String; var time: Double }
      struct HapticEvent: Decodable { var haptic: String; var time: Double }
      var scheduledCues: [CueEvent]
      var hapticEvents: [HapticEvent]
    }

    let logPath = ProcessInfo.processInfo.environment["VOICE_SOUND_LOG"]
      ?? FileManager.default.temporaryDirectory.appendingPathComponent("voice-resume-sound-\(prefix).json").path
    try? FileManager.default.removeItem(atPath: logPath)
    var environment = launchEnvironment
    environment[envKey] = url
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    environment["OPENCODE_LAB_VOICE_ROTATE_AFTER"] = ProcessInfo.processInfo.environment["ROTATE_AFTER"] ?? "12"
    environment["OPENCODE_LAB_VOICE_SOUND_LOG"] = logPath
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"),
      environment: environment
    )
    try await Task.sleep(for: .seconds(1.5))
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(7))
    tap(button("Voice call"))
    capture("\(prefix)-first-session")
    XCTAssertTrue(text(containing: "upload test is flaky").exists)
    XCTAssertTrue(text(containing: "progress callback").exists)

    // After the rotation (≈13 s) the conversation carries on.
    XCTAssertTrue(text(containing: "retry test").waitForExistence(timeout: 20))
    // A drop that recovers on the second attempt shows Reconnecting.
    // It shows for only about a second, shorter than waitForExistence's polling interval.
    let reconnecting = app.buttons.matching(NSPredicate(format: "label == 'Voice call' AND value == 'Reconnecting…'")).firstMatch
    var sawReconnecting = false
    for _ in 0..<150 where !sawReconnecting {
      sawReconnecting = reconnecting.exists
      if !sawReconnecting { try await Task.sleep(for: .milliseconds(100)) }
    }
    XCTAssertTrue(sawReconnecting)
    capture("\(prefix)-reconnecting")
    XCTAssertTrue(text(containing: "open a PR").waitForExistence(timeout: 15))
    capture("\(prefix)-after-reconnect")

    // Mid-call rotation and reconnect must not replay sweep pings, the connect chord, or haptics.
    if let data = try? Data(contentsOf: URL(fileURLWithPath: logPath)),
       let telemetry = try? JSONDecoder().decode(Telemetry.self, from: data) {
      let cues = telemetry.scheduledCues.map(\.cue)
      XCTAssertEqual(cues.filter { $0 == "connected" }.count, 1, "Connect chord must play only once across rotation and reconnect: \(cues)")
      if let connectedIndex = cues.firstIndex(of: "connected") {
        let afterConnect = cues[(connectedIndex + 1)...]
        XCTAssertFalse(afterConnect.contains("sweepRight") || afterConnect.contains("sweepLeft"), "No sweep pings after initial connect: \(cues)")
      }
      let haptics = telemetry.hapticEvents.map(\.haptic)
      XCTAssertEqual(haptics.filter { $0 == "connected" }.count, 1, "Connected haptic must fire only once across rotation and reconnect: \(haptics)")
      if let connectedHapticIndex = haptics.firstIndex(of: "connected") {
        let hapticsAfterConnect = haptics[(connectedHapticIndex + 1)...]
        XCTAssertFalse(hapticsAfterConnect.contains("sweepPass"), "No sweepPass haptics on mid-call reconnect: \(haptics)")
      }
    }

    // A drop nothing recovers from ends the call; Rejoin starts a new one.
    let rejoin = button("Rejoin")
    XCTAssertTrue(rejoin.waitForExistence(timeout: 20))
    capture("\(prefix)-call-ended")
    try await Task.sleep(for: .seconds(2))
    tap(rejoin)
    XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(3))
    capture("\(prefix)-rejoined")
    endVoiceCall()
    try await Task.sleep(for: .milliseconds(700))
  }
}
