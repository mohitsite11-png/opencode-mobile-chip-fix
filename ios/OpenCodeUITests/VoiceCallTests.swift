import XCTest

/// The scripted lab call (`OPENCODE_LAB_VOICE_DEMO`): you speak at 1.4 s, the
/// agent replies at 5.3 s, and you cut in at 7.6 s, measured from connecting.
@MainActor
final class VoiceCallTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    if let engine = ProcessInfo.processInfo.environment["VOICE_ENGINE"] {
      environment["OPENCODE_LAB_VOICE_ENGINE"] = engine
    }
    if labDictation {
      environment["OPENCODE_LAB_DICTATION"] = "1"
      environment["OPENCODE_LAB_DICTATION_SENTENCES"] = "200"
    }
    return environment
  }

  /// For `scripts/lab-compare.sh`: the empty composer with the call button,
  /// then focused, then typed with Send, each held still.
  func testComposerGlyphsCompare() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    let send = app.buttons["Send message"]
    XCTAssertTrue(send.waitForExistence(timeout: 8))
    let message = answerField(named: "Message")
    try await waitUntilStill([send, message])
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint(.now)
    message.typeText("Also check the retry test")
    XCTAssertTrue(button("Send message").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(2.5))
    try await markSyncEnd()
  }

  /// The composer's + and mic at large symbol scale beside the call button
  /// (D-37): stills in both appearances and at the largest Dynamic Type the
  /// composer follows, with every control's target at least 44 pt and the
  /// trailing controls clear of each other.
  func testComposerGlyphStills() async throws {
    let runs: [(name: String, arguments: [String])] = [
      ("light", interfaceStyleArguments("light")),
      ("dark", interfaceStyleArguments("dark")),
      ("light-ax3", interfaceStyleArguments("light") + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
    ]
    for run in runs {
      try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: run.arguments)
      let plus = app.descendants(matching: .any)["attachment-menu-button"]
      // Empty, the trailing control is the dimmed Send (no call in the composer).
      let empty = app.buttons["Send message"]
      let mic = button("Dictate message")
      XCTAssertTrue(empty.waitForExistence(timeout: 8))
      let message = answerField(named: "Message")
      try await waitUntilStill([empty, message])
      try await Task.sleep(for: .seconds(0.8))
      captureComposer("composer-glyphs-empty-\(run.name)", ["plus": plus, "message": message, "mic": mic, "trailing": empty])
      assertComposerTargets(plus: plus, mic: mic, trailing: empty, run.name)
      tap(message)
      let model = button("Choose model")
      XCTAssertTrue(model.waitForExistence(timeout: 3))
      try await waitUntilStill([plus, model, mic, empty])
      captureComposer("composer-glyphs-focused-\(run.name)", ["plus": plus, "message": message, "model": model, "mic": mic, "trailing": empty])
      message.typeText("Also check the retry test")
      let send = button("Send message")
      XCTAssertTrue(send.waitForExistence(timeout: 3))
      try await waitUntilStill([plus, model, mic, send])
      captureComposer("composer-glyphs-typed-\(run.name)", ["plus": plus, "message": message, "model": model, "mic": mic, "trailing": send])
      assertComposerTargets(plus: plus, mic: mic, trailing: send, run.name)
    }
  }

  /// The open menu's × on the large +, turned and (under Reduce Motion)
  /// cross-faded: the stills should show the same ×.
  func testComposerCloseGlyphStills() async throws {
    for (name, arguments) in [("motion", [String]()), ("reduce-motion", ["-lab-reduce-motion", "YES"])] {
      try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("light") + arguments)
      let plus = app.descendants(matching: .any)["attachment-menu-button"]
      XCTAssertTrue(plus.waitForExistence(timeout: 8))
      tap(plus)
      XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Close")).firstMatch.waitForExistence(timeout: 3))
      try await Task.sleep(for: .seconds(1))
      capture("composer-glyphs-close-\(name)")
    }
  }

  /// The scripted dictation, for tests that dictate beside the call.
  private var labDictation = false

  /// Raise to Talk (the lab trigger stands in for the proximity sensor) while
  /// dictating starts no call, and the recording carries on. Once it ends, a
  /// raise within the grace still starts nothing; after it, the call starts.
  /// Marked for `scripts/lab-compare.sh`, so it states what it saw only after
  /// `markSyncEnd()` and records on a build without the guard too.
  func testRaiseToTalkNeverInterruptsDictation() async throws {
    labDictation = true
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    let dismissReport = app.buttons["Dismiss report banner"]
    if dismissReport.exists { tap(dismissReport) }
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 10))
    try await Task.sleep(for: .milliseconds(600))

    try await markSyncPoint()
    tap(mic)
    let stop = button("Stop dictation")
    XCTAssertTrue(stop.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.6))
    capture("raise-dictating")

    try await markSyncPoint(.now)
    postLabTrigger("ai.opencode.lab.voice-raise")
    try await Task.sleep(for: .seconds(2.5))
    let orb = callOrb
    let callStarted = orb.exists
    let stillDictating = stop.exists
    capture("raise-during-dictation")
    try await markSyncEnd()
    XCTAssertFalse(callStarted, "A raise while dictating must not start a call")
    XCTAssertTrue(stillDictating, "The recording carries on through the raise")

    // Stopped into the draft: lifting the phone to read it starts nothing.
    // Raised before anything is queried, so a slow simulator can't let the
    // grace run out first.
    tap(stop)
    try await Task.sleep(for: .milliseconds(300))
    postLabTrigger("ai.opencode.lab.voice-raise")
    try await Task.sleep(for: .seconds(1))
    XCTAssertFalse(orb.exists, "A raise right after dictation is within the grace")
    let message = answerField(named: "Message")
    XCTAssertTrue(((message.value as? String) ?? "").contains("Dictated sentence number 1"), "The words wait in the draft")
    capture("raise-within-grace")

    // After the grace, Raise to Talk works again.
    try await Task.sleep(for: .seconds(2.5))
    postLabTrigger("ai.opencode.lab.voice-raise")
    XCTAssertTrue(orb.waitForExistence(timeout: 5), "A raise after the grace starts the call")
    capture("raise-after-grace")
    endVoiceCall()
  }

  /// A paced walk through the call bar and the composer for a recording
  /// (`TEST_RUNNER_HAPTICS_TOUR=1`). Haptics can't be recorded, so
  /// `-lab-haptic-caption` shows each one the app plays at the top.
  func testHapticsTour() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["HAPTICS_TOUR"] == "1")
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-haptic-caption"]
    )
    func beat(_ seconds: Double = 1.6) async throws { try await Task.sleep(for: .seconds(seconds)) }
    // The drawer stays open under the call: its Call button starts each one.
    tap(button("Open sessions"))
    let call = drawerCallButton
    XCTAssertTrue(call.waitForExistence(timeout: 5))
    try await beat()

    // A call, its panel, mute, and End.
    tap(call)
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await beat(4)
    tap(button("Voice call"))
    try await beat()
    tap(button("Mute"))
    try await beat()
    tap(button("Unmute"))
    try await beat()
    tap(button("End voice call"))
    try await waitUntil(timeout: 5) { call.label == "Start Call" }
    try await beat(2)

    // Cancelling a call while it connects.
    tap(call)
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await beat(0.5)
    endVoiceCall()
    try await waitUntil(timeout: 5) { call.label == "Start Call" }
    try await beat(2)
    closeSessionDrawer()

    // The composer: the attachment menu, Send, and Stop.
    let plus = app.descendants(matching: .any)["attachment-menu-button"]
    tap(plus)
    try await beat()
    tap(plus)
    try await beat()
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 6000])
    tap(app.textViews.firstMatch)
    app.textViews.firstMatch.typeText("Ship it")
    tap(button("Send message"))
    let stop = button("Stop")
    XCTAssertTrue(stop.waitForExistence(timeout: 5))
    try await beat()
    tap(stop)
    try await beat(2.5)
  }

  func testCallStartsFromTheDrawer() async throws {
    for appearance in ["dark", "light"] {
      try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments(appearance))
      // The composer keeps dictation only: a dimmed Send in its place, no call.
      let send = app.buttons["Send message"]
      XCTAssertTrue(send.waitForExistence(timeout: 5))
      XCTAssertFalse(send.isEnabled, "Empty, Send is dimmed")
      XCTAssertTrue(app.buttons["Dictate message"].exists)
      XCTAssertFalse(app.buttons["Start voice call"].exists, "The composer offers no call")
      capture("voice-composer-idle-\(appearance)")
      tap(app.textViews.firstMatch)
      app.textViews.firstMatch.typeText("Also check the retry test")
      try await waitUntil(timeout: 3) { send.isEnabled }
      capture("voice-composer-text-\(appearance)")
      app.textViews.firstMatch.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30))
      try await waitUntil(timeout: 3) { !send.isEnabled }
      // The call starts from the drawer's Call button, the one in the app.
      tap(button("Open sessions"))
      XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 5))
      XCTAssertEqual(drawerCallButton.label, "Start Call")
      XCTAssertGreaterThanOrEqual(drawerCallButton.frame.height, 44)
      XCTAssertEqual(app.buttons.matching(identifier: "drawer-call").count, 1, "One call button in the drawer")
      capture("voice-drawer-call-\(appearance)")
      tapDrawerFooter(drawerCallButton)
      XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 5) { self.drawerCallButton.label == "Show Call" }
      capture("voice-drawer-live-\(appearance)")
      closeSessionDrawer()
      try await Task.sleep(for: .seconds(2.6))
      capture("voice-you-\(appearance)")
      try await Task.sleep(for: .seconds(3.6))
      capture("voice-agent-\(appearance)")
      try await Task.sleep(for: .seconds(2.2))
      capture("voice-both-\(appearance)")

      // The orb leaves the keyboard up; put it away so the drawer's footer takes taps.
      let composer = app.descendants(matching: .any)["session-composer"]
      let grip = composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
      grip.press(forDuration: 0.05, thenDragTo: grip.withOffset(CGVector(dx: 0, dy: 90)))
      try await waitUntil(timeout: 5) { !self.app.keyboards.firstMatch.exists }

      // New Session keeps the call: it moves to the draft.
      tap(button("Open sessions"))
      tap(button("New Session"))
      XCTAssertTrue(app.buttons["All Projects"].waitForExistence(timeout: 5))
      XCTAssertTrue(callOrb.waitForExistence(timeout: 2), "New Session must not end the call")
      try await Task.sleep(for: .seconds(1))
      capture("voice-draft-\(appearance)")
      endVoiceCall()
      XCTAssertTrue(callOrb.waitForNonExistence(timeout: 3))
    }
  }

  /// Mid-run, a call from the drawer leaves the run going; Stop (no call
  /// of its own now) still stops on a tap.
  func testACallMidRunKeepsTheRunGoing() async throws {
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(app.staticTexts["Detail 12"].waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 15000])
    let stop = app.buttons["Stop"]
    XCTAssertTrue(stop.waitForExistence(timeout: 5), "The run's Stop shows while it runs")
    XCTAssertTrue(app.buttons["Dictate message"].exists, "mic · Stop")
    XCTAssertFalse(app.buttons["Start voice call"].exists, "No call beside Stop")
    let before = try await fetchLabState()["interrupts"] as? Int ?? -1
    XCTAssertGreaterThanOrEqual(before, 0)
    capture("run-composer-dark")
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5), "The drawer's Call button starts a call")
    try await Task.sleep(for: .seconds(1.5))
    capture("run-call-dark")
    let afterCall = try await fetchLabState()["interrupts"] as? Int ?? -1
    XCTAssertEqual(afterCall, before, "The call must not stop the run")
    XCTAssertTrue(stop.exists, "The run is still going during the call")
    tap(stop)
    try await waitForLab("the run's stop", timeout: 5) { ($0["interrupts"] as? Int ?? 0) > before }
    endVoiceCall()
  }

  /// A call from the drawer over a new session: starting it creates an
  /// empty session in the chosen project, and the call goes on there.
  func testCallStartsFromANewSession() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    tap(button("Open sessions"))
    tap(button("New Session"))
    let allProjects = app.buttons["All Projects"]
    XCTAssertTrue(allProjects.waitForExistence(timeout: 5))
    let sessionsBefore = try await reportSessions().count
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await waitForLab("the call's empty session", timeout: 10) { state in
      (state["reportSessions"] as? [String: Any])?.count == sessionsBefore + 1
    }
    XCTAssertTrue(allProjects.waitForNonExistence(timeout: 5), "The recent projects go with the draft")
    XCTAssertTrue(callOrb.exists, "The call carries on in the session")
    try await Task.sleep(for: .seconds(1.5))
    capture("voice-new-session")

    endVoiceCall()
    XCTAssertTrue(callOrb.waitForNonExistence(timeout: 3))
    XCTAssertFalse(allProjects.exists, "Ending the call leaves the session, not a draft")
  }

  /// A call starting closes the background-work panel. The panel's scrim
  /// covers the call button, so a lab trigger stands in.
  func testCallClosesTheBackgroundWorkPanel() async throws {
    try await start(
      mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-glass-trace"]
    )
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
    let panel = app.descendants(matching: .any)["background-work-panel"]
    tap(capsule)
    XCTAssertTrue(panel.waitForExistence(timeout: 5))

    postLabTrigger("ai.opencode.lab.voice-start")
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 3) { !panel.exists && self.backgroundWorkStages().last == "closed" }
    try await waitUntil(timeout: 3) { capsule.isHittable }
    XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005, "The capsule shows again")

    tap(capsule)
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
    try await waitUntil(timeout: 3) { !panel.exists && self.backgroundWorkStages().last == "closed" }
    endVoiceCall()
  }

  /// Verifies the scanner's 0.55 s sweep pings, connect draw, hang-up sweep
  /// into End, mixer-metered sound output, and synchronized haptic log in dark and light.
  func testScannerPingsConnectsAndSweepsIntoEnd() async throws {
    struct Telemetry: Decodable {
      struct CueEvent: Decodable { var cue: String; var time: Double }
      struct Meter: Decodable { var time: Double; var rms: Float; var peak: Float }
      struct HapticEvent: Decodable { var haptic: String; var time: Double }
      var scheduledCues: [CueEvent]
      var meterSamples: [Meter]
      var hapticEvents: [HapticEvent]
    }

    let appearances = ProcessInfo.processInfo.environment["VOICE_APPEARANCE"].map { [$0] } ?? ["dark", "light"]
    let recordOnly = ProcessInfo.processInfo.environment["VOICE_RECORD_ONLY"] != nil

    for appearance in appearances {
      let logPath = ProcessInfo.processInfo.environment["VOICE_SOUND_LOG"]
        ?? FileManager.default.temporaryDirectory.appendingPathComponent("voice-sound-\(appearance).json").path
      try? FileManager.default.removeItem(atPath: logPath)
      var environment = launchEnvironment
      // Device-like engine startup; the connect lands 2.1 s after it.
      environment["OPENCODE_LAB_VOICE_ENGINE_DELAY"] = "0.3"
      environment["OPENCODE_LAB_VOICE_CONNECT_DELAY"] = "2.1"
      environment["OPENCODE_LAB_VOICE_SOUND_LOG"] = logPath
      try await start(
        mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: interfaceStyleArguments(appearance), environment: environment
      )
      // The drawer stays open: its Call button starts the call and takes it back.
      tap(button("Open sessions"))
      let call = drawerCallButton
      XCTAssertTrue(call.waitForExistence(timeout: 10))
      try await waitUntilStill([call])

      func waitForTelemetry(
        _ description: String,
        timeout: TimeInterval = 5,
        matching predicate: (Telemetry) -> Bool
      ) async throws -> Telemetry {
        let decoder = JSONDecoder()
        let url = URL(fileURLWithPath: logPath)
        let deadline = Date().addingTimeInterval(timeout)
        var latest: Telemetry?
        while true {
          if let data = try? Data(contentsOf: url),
             let decoded = try? decoder.decode(Telemetry.self, from: data) {
            latest = decoded
            if predicate(decoded) { return decoded }
          }
          guard Date() < deadline else { break }
          try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for telemetry (\(description)) in \(logPath); latest: \(String(describing: latest))")
        return latest ?? Telemetry(scheduledCues: [], meterSamples: [], hapticEvents: [])
      }

      // Tap directly by coordinate so XCTest's idle wait doesn't block during the sweep animation.
      call.tapDrawn()
      _ = try await waitForTelemetry("callStarted") {
        $0.hapticEvents.contains { $0.haptic == "callStarted" }
      }
      let started = Date()
      func at(_ seconds: Double) async throws {
        let wait = seconds - Date().timeIntervalSince(started)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
      }

      if !recordOnly {
        try await at(0.28)
        capture("scanner-pass1-\(appearance)")
        try await at(0.82)
        capture("scanner-pass2-\(appearance)")
        try await at(2.55)
        capture("scanner-draw-\(appearance)")
        try await at(4.0)
        capture("scanner-live-\(appearance)")
      } else {
        try await at(3.2)
      }
      _ = try await waitForTelemetry("connected") {
        $0.scheduledCues.contains { $0.cue == "connected" }
          && $0.hapticEvents.contains { $0.haptic == "connected" }
      }

      callOrb.tapDrawn()
      let mute = button("Mute")
      XCTAssertTrue(mute.waitForExistence(timeout: 3))
      mute.tapDrawn()
      _ = try await waitForTelemetry("muted") {
        $0.hapticEvents.contains { $0.haptic == "muted" }
      }
      let unmute = button("Unmute")
      unmute.tapDrawn()
      _ = try await waitForTelemetry("unmuted") {
        $0.hapticEvents.contains { $0.haptic == "unmuted" }
      }

      let end = button("End voice call")
      end.tapDrawn()
      if !recordOnly {
        try await Task.sleep(for: .milliseconds(180))
        capture("scanner-end-\(appearance)")
      }
      let telemetry = try await waitForTelemetry("ended") { snapshot in
        let haptics = snapshot.hapticEvents.map(\.haptic)
        return snapshot.scheduledCues.last?.cue == "ended"
          && haptics.first == "callStarted"
          && haptics.filter { $0 == "sweepPass" }.count >= 3
          && haptics.contains("connected")
          && haptics.contains("muted")
          && haptics.contains("unmuted")
          && haptics.last == "ended"
      }
      try await waitUntil(timeout: 5) { call.label == "Start Call" }
      if !recordOnly {
        capture("scanner-idle-\(appearance)")
      }

      let cues = telemetry.scheduledCues.map(\.cue)
      // Pings follow the scanner from the tap: each on a turnaround (pass n at
      // 0.02 + 0.55 n s; odd passes head right), none for those passed during startup.
      let pings = telemetry.scheduledCues.prefix { $0.cue.hasPrefix("sweep") }
      XCTAssertGreaterThanOrEqual(pings.count, 3, "Expected sweep pings before connecting, got \(cues)")
      for ping in pings {
        let pass = ((ping.time - 0.02) / 0.55).rounded()
        XCTAssertGreaterThanOrEqual(pass, 1, "No ping for the launch out of the call button: \(cues)")
        XCTAssertEqual(ping.time, 0.02 + 0.55 * pass, accuracy: 0.08, "Ping on its turnaround: \(ping.time)")
        XCTAssertEqual(ping.cue, Int(pass) % 2 == 1 ? "sweepRight" : "sweepLeft", "Ping \(ping.time) matches the beam's direction")
      }
      XCTAssertTrue(zip(pings, pings.dropFirst()).allSatisfy { $0.cue != $1.cue }, "Expected alternating sweep pings, got \(cues)")
      XCTAssertTrue(cues.contains("connected"), "Expected connect chord in \(cues)")
      XCTAssertEqual(cues.last, "ended", "Expected hang-up glide at end in \(cues)")
      let haptics = telemetry.hapticEvents.map(\.haptic)
      XCTAssertEqual(haptics.first, "callStarted", "Expected callStarted haptic on call button tap, got \(haptics)")
      XCTAssertGreaterThanOrEqual(haptics.filter { $0 == "sweepPass" }.count, 3, "Expected sweepPass haptics synced with pings, got \(haptics)")
      XCTAssertTrue(haptics.contains("connected"), "Expected connected haptic in \(haptics)")
      XCTAssertTrue(haptics.contains("muted") && haptics.contains("unmuted"), "Expected mute/unmute haptics in \(haptics)")
      XCTAssertEqual(haptics.last, "ended", "Expected ended haptic on hang-up, got \(haptics)")
      XCTAssertFalse(telemetry.meterSamples.isEmpty, "Mixer tap must record rendered audio energy")
      let maxPeak = telemetry.meterSamples.map(\.peak).max() ?? 0
      let maxRMS = telemetry.meterSamples.map(\.rms).max() ?? 0
      XCTAssertGreaterThan(maxPeak, 0.03, "Mixer tap peak should be non-silent (\(maxPeak))")
      XCTAssertGreaterThan(maxRMS, 0.008, "Mixer tap RMS should be non-silent (\(maxRMS))")
    }
  }

  /// Exercises connect blooms during the launch toward Mute, mid-pass going
  /// right, and just after End's turnaround, plus hang-up sweeps from live,
  /// from connecting, and from the launch before the engine is up.
  func testScannerTransitionsAcrossConnectPhasesAndHangups() async throws {
    let appearances = ProcessInfo.processInfo.environment["VOICE_APPEARANCE"].map { [$0] } ?? ["dark", "light"]
    for appearance in appearances {
      var environment = launchEnvironment
      // Device-like engine startup; connects land 0.4, 0.8, and 1.2 s after the tap.
      environment["OPENCODE_LAB_VOICE_ENGINE_DELAY"] = "0.3"
      environment["OPENCODE_LAB_VOICE_CONNECT_DELAYS"] = "0.1,0.5,0.9,3.0"
      try await start(
        mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: interfaceStyleArguments(appearance), environment: environment
      )

      let dismissReport = app.buttons["Dismiss report banner"]
      if dismissReport.exists { dismissReport.tapDrawn() }

      tap(button("Open sessions"))
      let call = drawerCallButton
      XCTAssertTrue(call.waitForExistence(timeout: 10))
      try await Task.sleep(for: .milliseconds(300))

      // 1–3: Connect during launch toward Mute (0.4 s), mid-pass going right (0.8 s), and just
      // after End's turnaround (1.2 s), each followed by a live hang-up.
      // 4–5: Hang-up while connecting (0.82 s into a 3.0 s connect delay) and during launch
      // before the engine is up (0.15 s).
      for holdMilliseconds in [1_100, 1_250, 1_800, 820, 150] {
        call.tapDrawn()
        try await Task.sleep(for: .milliseconds(holdMilliseconds))
        postLabTrigger("ai.opencode.lab.voice-end")
        try await waitUntil(timeout: 3) { call.label == "Start Call" }
        try await Task.sleep(for: .milliseconds(250))
      }
    }
  }

  /// Paced for a screen recording: set `TEST_RUNNER_VOICE_SCRIPT` to a
  /// recorded conversation (`VoiceLabDemo.Script`). Skipped otherwise.
  func testDemoRecording() async throws {
    guard let script = ProcessInfo.processInfo.environment["VOICE_SCRIPT"] else { throw XCTSkip("No VOICE_SCRIPT") }
    var environment = launchEnvironment
    environment["OPENCODE_LAB_VOICE_SCRIPT"] = script
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"), environment: environment
    )
    try await Task.sleep(for: .seconds(2))
    startCallFromDrawer()
    let started = Date()
    func at(_ seconds: Double) async throws {
      let wait = seconds - Date().timeIntervalSince(started)
      if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
    }
    try await at(8)
    tap(button("Voice call"))
    try await at(22.5)
    tap(button("Voice call"))
    try await at(25)
    endVoiceCall()
    try await Task.sleep(for: .seconds(2))
  }

  /// The bar must not move or resize; a glide can leave it a sub-point off, which isn't a move.
  func assertSameFrame(
    _ frame: CGRect, _ expected: CGRect, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
  ) {
    for (actual, wanted) in [(frame.minX, expected.minX), (frame.minY, expected.minY), (frame.width, expected.width), (frame.height, expected.height)] {
      XCTAssertEqual(actual, wanted, accuracy: 1, "\(message) \(frame) vs \(expected)", file: file, line: line)
    }
  }
}

/// The real call path against `scripts/realtime-lab.ts` / `scripts/live-lab.ts`:
/// sessions expire in seconds, the call rotates to a seeded replacement,
/// survives a network drop, and offers Rejoin when reconnecting fails. Set
/// `TEST_RUNNER_REALTIME_URL` or `TEST_RUNNER_LIVE_URL` (and run the lab
/// server); skipped otherwise.
@MainActor
final class VoiceResumeLabTests: SessionLabUITestCase {
  func testCallSurvivesRotationAndDropsThenRejoins() async throws {
    guard let url = ProcessInfo.processInfo.environment["REALTIME_URL"] else { throw XCTSkip("No REALTIME_URL") }
    try await runResumeFlow(envKey: "OPENCODE_LAB_REALTIME_URL", url: url, prefix: "resume")
  }

  func testLiveCallDelegatesAndSurvivesRotationAndDropsThenRejoins() async throws {
    guard let url = ProcessInfo.processInfo.environment["LIVE_URL"] else { throw XCTSkip("No LIVE_URL") }
    try await runResumeFlow(envKey: "OPENCODE_LAB_LIVE_URL", url: url, prefix: "live-resume")
  }

  private func resetLiveLab(_ url: String) async {
    if let reset = URL(string: url.replacingOccurrences(of: "ws://", with: "http://") + "/reset") {
      _ = try? await URLSession.shared.data(from: reset)
    }
  }

  /// GPT-Live's spoken acknowledgement labels the delegation: the session
  /// shows it as a Voice message, not the user's words.
  func testLiveDelegationShowsTheAcknowledgementAsAVoiceMessage() async throws {
    guard let url = ProcessInfo.processInfo.environment["LIVE_URL"] else { throw XCTSkip("No LIVE_URL") }
    await resetLiveLab(url)
    var environment = launchEnvironment
    environment["OPENCODE_LAB_LIVE_URL"] = url
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"), environment: environment
    )
    try await Task.sleep(for: .seconds(1.5))
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
    let message = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'voice-message' AND value == 'Checking the upload test.'")).firstMatch
    XCTAssertTrue(message.waitForExistence(timeout: 15))
    capture("live-voice-message")
    endVoiceCall()
    try await Task.sleep(for: .seconds(2))
    capture("live-voice-message-after-call")
  }

  /// GPT-Live's voice arrives in real time with network jitter: the player
  /// must not starve mid-speech. Run the lab as
  /// `bun scripts/live-lab.ts --script scripts/live-lab-playback.json --jitter 150`
  /// and set `TEST_RUNNER_PLAYBACK_LAB=1`; `TEST_RUNNER_PREROLL_MS=0` schedules
  /// audio as it arrives, as the app did, to show the chop this prevents.
  func testLivePlaybackRidesOutNetworkJitter() async throws {
    let runner = ProcessInfo.processInfo.environment
    guard let url = runner["LIVE_URL"], runner["PLAYBACK_LAB"] != nil else { throw XCTSkip("No LIVE_URL or PLAYBACK_LAB") }
    struct Telemetry: Decodable {
      struct Playback: Decodable { var buffers: Int; var underruns: Int; var renderedGaps: Int; var renderedGapMilliseconds: Int }
      var playback: Playback?
    }
    await resetLiveLab(url)
    let logPath = FileManager.default.temporaryDirectory.appendingPathComponent("voice-playback-lab.json").path
    try? FileManager.default.removeItem(atPath: logPath)
    var environment = launchEnvironment
    environment["OPENCODE_LAB_LIVE_URL"] = url
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    environment["OPENCODE_LAB_VOICE_SOUND_LOG"] = logPath
    if let preroll = runner["PREROLL_MS"] { environment["OPENCODE_LAB_VOICE_PREROLL_MS"] = preroll }
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"), environment: environment
    )
    try await Task.sleep(for: .seconds(1.5))
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
    // The orb's card open over the call: the busiest the screen gets.
    tap(button("Voice call"))
    try await Task.sleep(for: .seconds(18))
    endVoiceCall()
    try await Task.sleep(for: .seconds(1.5))

    let data = try Data(contentsOf: URL(fileURLWithPath: logPath))
    let playback = try XCTUnwrap(try JSONDecoder().decode(Telemetry.self, from: data).playback)
    let summary = "buffers=\(playback.buffers) underruns=\(playback.underruns) gaps=\(playback.renderedGaps) gap_ms=\(playback.renderedGapMilliseconds)"
    add(XCTAttachment(string: summary))
    print("voice playback lab: preroll_ms=\(runner["PREROLL_MS"] ?? "default") \(summary)")
    XCTAssertGreaterThan(playback.buffers, 100, "The lab's three replies arrived")
    if runner["PREROLL_MS"] == "0" {
      XCTAssertGreaterThan(playback.renderedGaps, 0, "Scheduling on arrival chops jittery audio")
    } else {
      XCTAssertEqual(playback.renderedGaps, 0, "No silence inside speech")
      XCTAssertEqual(playback.underruns, 0)
    }
  }
}
