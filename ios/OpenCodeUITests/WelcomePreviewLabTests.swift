// test-tier: settings
import Foundation
import XCTest

/// Welcome Preview (t485): the first run with no saved server shows the laptop
/// and phone loop (dictate, the laptop's browser and screenshot, the proof on
/// the phone, “Ship it”), Get Started swaps to the pairing step, and Other Ways to
/// Connect opens its sheet. Paced for the proof clip; `OPENCODE_CAPTURE_DIR`
/// (`TEST_RUNNER_OPENCODE_CAPTURE_DIR`) saves stills.
@MainActor
final class WelcomePreviewLabTests: FixtureUITestCase {
  override var launchEnvironment: [String: String] {
    [
      "OPENCODE_PASSWORD": "",
      "OPENCODE_LAB_FRESH_INSTALL": "1",
      "OPENCODE_LAB_EXPERIMENTS": "welcome-preview",
    ]
  }

  private func pause(_ seconds: Double) async throws {
    try await Task.sleep(for: .seconds(seconds))
  }

  private func still(_ name: String) {
    guard let dir = ProcessInfo.processInfo.environment["OPENCODE_CAPTURE_DIR"], !dir.isEmpty else { return }
    let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? app.screenshot().pngRepresentation.write(to: url)
  }

  private func open(_ appearance: String) -> XCUIElement {
    continueAfterFailure = false
    app.terminate()
    launch(arguments: interfaceStyleArguments(appearance))
    let getStarted = app.buttons["Get Started"]
    XCTAssertTrue(getStarted.waitForExistence(timeout: 20))
    return getStarted
  }

  func testWelcomeLoopThenPairDark() async throws {
    let getStarted = open("dark")
    // One whole loop: dictation, the browser, the screenshot back on the phone, “Ship it”.
    try await pause(1.8)
    still("dark-loop-dictation")
    try await pause(2.7)
    still("dark-meta-website")
    try await pause(0.8)
    still("dark-loop-browser")
    try await pause(3.0)
    still("dark-loop-proof")
    try await pause(9.2)
    tap(getStarted)
    let scan = app.buttons["Scan Pairing Code"]
    XCTAssertTrue(scan.waitForExistence(timeout: 5))
    try await pause(2)
    still("dark-pair")
    tap(app.buttons["Other Ways to Connect"])
    XCTAssertTrue(app.staticTexts["Run This in a Terminal"].waitForExistence(timeout: 5))
    try await pause(2)
    still("dark-other-ways")
    app.swipeDown(velocity: .fast)
    try await pause(1.2)
    tap(app.buttons["Back"])
    XCTAssertTrue(getStarted.waitForExistence(timeout: 5))
    try await pause(3)
  }

  func testWelcomeReducedMotionDark() async throws {
    continueAfterFailure = false
    app.terminate()
    launch(arguments: interfaceStyleArguments("dark") + ["-lab-reduce-motion", "YES"])
    let getStarted = app.buttons["Get Started"]
    XCTAssertTrue(getStarted.waitForExistence(timeout: 20))
    try await pause(0.8)
    still("dark-reduced-motion")
    tap(getStarted)
    XCTAssertTrue(app.buttons["Scan Pairing Code"].waitForExistence(timeout: 5))
  }

  func testWelcomeStillLight() async throws {
    _ = open("light")
    try await pause(8.6)
    still("light-loop")
  }
}
