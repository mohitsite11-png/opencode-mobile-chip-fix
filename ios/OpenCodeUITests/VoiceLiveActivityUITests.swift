import XCTest
import ActivityKit

/// The scripted lab call's Live Activity, seen from outside the app: the
/// Dynamic Island while another screen is up, its expanded buttons, and the
/// Lock Screen. Set `LIVE_ACTIVITY_SCREENSHOT_DIR` (as
/// `TEST_RUNNER_LIVE_ACTIVITY_SCREENSHOT_DIR`) to also write full-screen PNGs.
@MainActor
final class VoiceLiveActivityUITests: SessionLabUITestCase {
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    return environment
  }

  func testCallShowsInTheDynamicIslandAndItsButtonsDriveTheCall() async throws {
    try skipUnlessLiveActivitiesCanStart()
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    startCallFromDrawer()
    let orb = callOrb
    XCTAssertTrue(orb.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))
    screen("island-compact")

    // Touch and hold expands the island.
    let island = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 26))
    island.press(forDuration: 1.0)
    try await Task.sleep(for: .seconds(1))
    screen("island-expanded")

    let mute = springboard.buttons["Mute"]
    XCTAssertTrue(mute.waitForExistence(timeout: 3), "The expanded island offers Mute")
    mute.tap()
    let unmuted = try await waitForIslandUnmute(island)
    XCTAssertTrue(unmuted, "Mute reached the call and came back as Unmute")
    screen("island-expanded-muted")

    // Lock Screen.
    XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
    try await Task.sleep(for: .seconds(1.5))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(2))
    try await allowLiveActivitiesIfAsked()
    screen("lock-screen")
    let lockEnd = springboard.buttons["End call"]
    if lockEnd.waitForExistence(timeout: 3) {
      lockEnd.tap()
      try await Task.sleep(for: .seconds(1))
      screen("lock-screen-ended")
    }
    try await Task.sleep(for: .seconds(4))
    screen("lock-screen-dismissed")
    XCTAssertFalse(springboard.buttons["End call"].exists, "Ending the call dismisses the activity")

    app.activate()
    XCTAssertTrue(orb.waitForNonExistence(timeout: 2), "End from the activity ended the call in the app")
    screen("app-after-end")
  }

  /// Live Activities turned off in Settings (which declining the Lock Screen
  /// prompt does too) keep a call's activity away. The app still asks,
  /// records why it couldn't start, and starts it once they're back on.
  func testActivitiesTurnedOffInSettingsAreRecordedAndStartOnceAllowed() async throws {
    try skipUnlessLiveActivitiesCanStart()
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark") + ["-diagnostics-enabled"])
    try setLiveActivities(false)
    app.activate()
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))
    let island = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 26))
    island.press(forDuration: 1.0)
    XCTAssertFalse(springboard.buttons["Mute"].waitForExistence(timeout: 2), "No activity while they're off")
    screen("off-island")

    // Back on, and back in the app: the running call's activity starts.
    try setLiveActivities(true)
    app.activate()
    try await Task.sleep(for: .seconds(2))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))
    island.press(forDuration: 1.0)
    XCTAssertTrue(springboard.buttons["Mute"].waitForExistence(timeout: 3), "Allowing them again starts the call's activity")
    screen("on-again-island-expanded")

    // The diagnostics timeline says what happened.
    app.activate()
    endVoiceCall()
    try await openDrawer()
    tap(app.buttons["Settings"])
    let developer = app.buttons["settings-developer"]
    XCTAssertTrue(developer.waitForExistence(timeout: 5))
    for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
    tap(developer)
    XCTAssertTrue(app.switches["Record diagnostics"].waitForExistence(timeout: 5))
    tap(app.buttons["diagnostics-troubleshooting"])
    for fragment in ["error=ActivityAuthorizationError", "live activity retry", "live activity started"] {
      let row = diagnosticsRow(containing: fragment)
      // The timeline lists every request from launch first, so the call's
      // rows can sit a few dozen screens down.
      for _ in 0..<40 where !row.exists { app.swipeUp(velocity: .fast) }
      XCTAssertTrue(row.exists, "The timeline records “\(fragment)”")
      if fragment.hasPrefix("error=") { screen("diagnostics-refusal") }
    }
  }

  /// The real call path against `scripts/realtime-lab.ts`, whose drops the
  /// test triggers. Set `TEST_RUNNER_REALTIME_URL`; skipped otherwise.
  func testReconnectingAndEndedStates() async throws {
    guard let url = ProcessInfo.processInfo.environment["REALTIME_URL"] else { throw XCTSkip("No REALTIME_URL") }
    var environment = launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = nil
    environment["OPENCODE_LAB_REALTIME_URL"] = url
    try await lab("/reset")
    try await startCall(environment: environment)
    try await Task.sleep(for: .seconds(2))

    // Two refused retries keep the call reconnecting from 1 s to about 9 s.
    try await lab("/drop?refuse=2")
    XCTAssertTrue(voiceCall(reading: "Reconnecting…").waitForExistence(timeout: 5))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))
    screen("island-compact-reconnecting")
    let island = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 26))
    island.press(forDuration: 1.0)
    try await Task.sleep(for: .seconds(0.8))
    screen("island-expanded-reconnecting")
    app.activate()
    XCTAssertTrue(voiceCall(reading: "Listening").waitForExistence(timeout: 15), "The third attempt restores the call")

    // Every retry refused: the call is dropped and the island reads “Call ended”, then dismisses.
    try await lab("/drop?refuse=3")
    XCUIDevice.shared.press(.home)
    try await waitForRefusals(3)
    try await Task.sleep(for: .seconds(1.2))
    screen("island-compact-ended")
    try await Task.sleep(for: .seconds(4))
    screen("island-ended-dismissed")

    // Rejoin brings the call back; a drop while locked reads “Call ended” on the Lock Screen.
    app.activate()
    tap(button("Rejoin"))
    XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(2))
    XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
    try await Task.sleep(for: .seconds(1.5))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1.5))
    try await allowLiveActivitiesIfAsked()
    screen("lock-screen-live")
    try await lab("/drop?refuse=3")
    try await waitForRefusals(3)
    try await Task.sleep(for: .seconds(1.2))
    screen("lock-screen-ended")
    try await Task.sleep(for: .seconds(4))
    screen("lock-screen-ended-dismissed")
    XCTAssertFalse(springboard.buttons["End call"].exists, "A dropped call's activity dismisses itself")

    app.activate()
    tap(button("Close"))
  }

  private func startCall(environment: [String: String]) async throws {
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark"),
      environment: environment
    )
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
  }

  /// Skips where Live Activities can't start at all. The runner asks
  /// ActivityKit for itself, with no Settings switch of its own: it reads as
  /// off when the system's Live Activity service isn't running, as on
  /// simlanes' slim lanes (simslim's `widgets` category disables
  /// `com.apple.liveactivitiesd` and `com.apple.chronod`), and as on where
  /// that service runs, so the test still runs and fails there.
  /// The island's buttons also need `com.apple.linkd` (simslim's `other`
  /// category): without it the system finds no metadata for their intents
  /// and a tap never reaches the app.
  private func skipUnlessLiveActivitiesCanStart() throws {
    guard ActivityAuthorizationInfo().areActivitiesEnabled else {
      throw XCTSkip("Live Activities can't start here: ActivityKit reads them as off for the test runner, so the system's Live Activity service isn't running (simlanes' slim lanes disable com.apple.liveactivitiesd and com.apple.chronod). Run it on a stock simulator or a device.")
    }
  }

  /// The island stays expanded, showing what it showed, until the system
  /// finishes running the tapped button's intent (about 5 s in the
  /// simulator), then collapses; a touch and hold while it's still expanded
  /// does nothing. So wait for it to settle, expanding it again once it
  /// collapses, until it offers Unmute.
  private func waitForIslandUnmute(_ island: XCUICoordinate) async throws -> Bool {
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
      if springboard.buttons["Unmute"].exists { return true }
      if !springboard.buttons["Mute"].exists {
        island.press(forDuration: 1.0)
        _ = springboard.buttons["Unmute"].waitForExistence(timeout: 1)
        continue
      }
      try await Task.sleep(for: .milliseconds(500))
    }
    return springboard.buttons["Unmute"].exists
  }

  /// A fresh simulator's Lock Screen asks whether to allow Live Activities
  /// (“Allow”), and later whether to keep allowing them (“Always Allow”).
  private func allowLiveActivitiesIfAsked() async throws {
    for label in ["Always Allow", "Allow"] where springboard.buttons[label].exists {
      springboard.buttons[label].tap()
      try await Task.sleep(for: .seconds(1))
      return
    }
  }

  /// Settings → Apps → OpenCode → Live Activities.
  private func setLiveActivities(_ isOn: Bool) throws {
    let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    settings.launch()
    let apps = settings.staticTexts["Apps"]
    for _ in 0..<8 where !apps.isHittable { settings.swipeUp() }
    apps.tap()
    let row = settings.staticTexts["OpenCode"]
    let search = settings.searchFields.firstMatch
    if search.waitForExistence(timeout: 3) {
      search.tap()
      search.typeText("OpenCode")
    }
    for _ in 0..<12 where !row.isHittable { settings.swipeUp() }
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    row.tap()
    let toggle = settings.switches["Live Activities"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 5), "OpenCode’s settings offer Live Activities")
    if (toggle.value as? String == "1") != isOn {
      toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
    }
    XCTAssertEqual(toggle.value as? String, isOn ? "1" : "0")
  }

  private func diagnosticsRow(containing fragment: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
  }

  private func voiceCall(reading status: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "label == 'Voice call' AND value == %@", status)).firstMatch
  }

  /// Talks to the lab's stand-in Realtime server over HTTP.
  @discardableResult
  private func lab(_ path: String) async throws -> Data {
    let socket = try XCTUnwrap(ProcessInfo.processInfo.environment["REALTIME_URL"])
    let base = socket.replacingOccurrences(of: "ws://", with: "http://")
    var request = URLRequest(url: try XCTUnwrap(URL(string: base + path)))
    request.httpMethod = path == "/log" ? "GET" : "POST"
    return try await URLSession.shared.data(for: request).0
  }

  /// The app gives up after its last refused retry.
  private func waitForRefusals(_ count: Int) async throws {
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
      let log = try JSONSerialization.jsonObject(with: try await lab("/log")) as? [[String: Any]] ?? []
      let lastDrop = log.lastIndex { $0["event"] as? String == "network drop" } ?? 0
      if log[lastDrop...].filter({ $0["event"] as? String == "connection refused" }).count >= count { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("The app didn't retry \(count) times")
  }

  private func screen(_ name: String) {
    let screenshot = XCUIScreen.main.screenshot()
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
    if let directory = ProcessInfo.processInfo.environment["LIVE_ACTIVITY_SCREENSHOT_DIR"] {
      try? screenshot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }
  }
}
