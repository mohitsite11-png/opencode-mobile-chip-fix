import XCTest

/// Opt-in probe against a real OpenCode server, for phone-path timing that the
/// loopback fixtures cannot reproduce (large transcripts, real markdown).
/// Read the `opencode.perf` log stream alongside it:
///
///     TEST_RUNNER_OPENCODE_LIVE_SERVER=http://127.0.0.1:4096 TEST_RUNNER_OPENCODE_LIVE_PASSWORD=… \
///     TEST_RUNNER_OPENCODE_LIVE_SESSION_TITLE="OPENCODE IOS" \
///     xcodebuild test … -only-testing:OpenCodeUITests/LiveServerProbeTests
///
/// The `TEST_RUNNER_` prefix forwards each variable from xcodebuild's
/// environment. Optional: `OPENCODE_LIVE_SETTLE_SECONDS`, `OPENCODE_LIVE_DARK=1`.
@MainActor
final class LiveServerProbeTests: FixtureUITestCase {
  private let environment = ProcessInfo.processInfo.environment

  func testOpenAndResumeLiveSession() throws {
    let title = try launchAgainstLiveServer()

    let openSessions = app.buttons["Open sessions"]
    XCTAssertTrue(openSessions.waitForExistence(timeout: 15))
    openSessions.tap()
    let row = app.staticTexts[title].firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 15), "Session '\(title)' should be listed in the drawer")
    row.tap()

    // Cold open: let the transcript settle.
    settle(defaultSeconds: 20)

    // Resume: background, wait, foreground, settle.
    XCUIDevice.shared.press(.home)
    sleep(4)
    app.activate()
    settle(defaultSeconds: 20)
    capture("live-after-resume")
  }

  func testCaptureLiveDiagnostics() throws {
    let title = try launchAgainstLiveServer()

    XCTAssertTrue(app.buttons["Open sessions"].waitForExistence(timeout: 15))
    app.buttons["Open sessions"].tap()
    XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
    app.buttons["Settings"].tap()
    let developer = app.buttons["settings-developer"]
    for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
    developer.tap()
    let toggle = app.switches["Record diagnostics"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 5))
    if toggle.value as? String == "0" { toggle.tap() }
    app.buttons["diagnostics-troubleshooting"].tap()
    XCTAssertTrue(app.staticTexts["Summary"].waitForExistence(timeout: 3))
    app.navigationBars["Troubleshooting"].buttons.firstMatch.tap()
    app.navigationBars["Developer"].buttons.firstMatch.tap()
    // Back from Settings returns to the open drawer.
    settingsBackButton.tap()
    XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
    let row = app.staticTexts[title].firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 15))
    row.tap()
    settle(defaultSeconds: 10)

    app.buttons["Open sessions"].tap()
    XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
    app.buttons["Settings"].tap()
    for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
    developer.tap()
    app.buttons["diagnostics-troubleshooting"].tap()
    let requestRow = app.descendants(matching: .any)["diagnostics-request-row"].firstMatch
    for _ in 0..<6 where !requestRow.exists { app.swipeUp() }
    XCTAssertTrue(requestRow.waitForExistence(timeout: 5))
    capture(environment["OPENCODE_LIVE_DARK"] == "1" ? "diagnostics-dark" : "diagnostics-light")
  }

  /// Launches with diagnostics enabled against the live server and returns
  /// the title of the session to open.
  private func launchAgainstLiveServer() throws -> String {
    guard let server = environment["OPENCODE_LIVE_SERVER"],
          let title = environment["OPENCODE_LIVE_SESSION_TITLE"] else {
      throw XCTSkip("Set OPENCODE_LIVE_SERVER and OPENCODE_LIVE_SESSION_TITLE to run the live probe")
    }
    app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-diagnostics-enabled"]
    if environment["OPENCODE_LIVE_DARK"] == "1" {
      app.launchArguments += ["-AppleInterfaceStyle", "Dark"]
    }
    app.launchEnvironment = [
      "OPENCODE_LAB_SERVER_URL": server,
      "OPENCODE_PASSWORD": environment["OPENCODE_LIVE_PASSWORD"] ?? "",
      "OPENCODE_DIAGNOSTICS_ENABLED": "1",
    ]
    app.launch()
    return title
  }

  private func settle(defaultSeconds: UInt32) {
    sleep(environment["OPENCODE_LIVE_SETTLE_SECONDS"].flatMap { UInt32($0) } ?? defaultSeconds)
  }
}
