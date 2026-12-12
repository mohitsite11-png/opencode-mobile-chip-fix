import Foundation
import XCTest

/// The Onboarding Playground (OC-351, D-72): opened from
/// Settings › Advanced › Developer › Playgrounds, walked through scan → reply
/// → first session, interrupted mid-wait, failed and closed, all without a
/// server of its own.
@MainActor
final class OnboardingPlaygroundLabTests: SessionLabUITestCase {
  private var appearance = "dark"

  private var playground: XCUIElement { app.descendants(matching: .any)["onboarding-playground"].firstMatch }

  private func page(_ id: String) -> XCUIElement {
    app.descendants(matching: .any)["onboarding-page-\(id)"].firstMatch
  }

  private func openPlayground() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments(appearance) + ["-voice-call-uploads", "<true/>", "-tuning-enabled", "NO"])
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    let developer = app.buttons["settings-developer"]
    for _ in 0..<3 where !developer.isHittable { app.swipeUp() }
    tap(developer)
    XCTAssertTrue(app.navigationBars["Developer"].waitForExistence(timeout: 5))
    let playgrounds = app.buttons["experimental-playgrounds"]
    for _ in 0..<3 where !playgrounds.isHittable { app.swipeUp() }
    tap(playgrounds)
    XCTAssertTrue(app.navigationBars["Playgrounds"].waitForExistence(timeout: 5))
    tap(app.buttons["experimental-open-onboarding-playground"])
    XCTAssertTrue(playground.waitForExistence(timeout: 5))
    XCTAssertTrue(page("welcome").waitForExistence(timeout: 5))
  }

  private func phase(_ control: String) {
    tap(app.buttons["onboarding-phase-\(control)"])
  }

  func testThePlaygroundWalksPairingInterruptsAndCloses() async throws {
    try await openPlayground()

    tap(app.buttons["onboarding-get-started"])
    XCTAssertTrue(page("story").waitForExistence(timeout: 3))
    tap(app.buttons["onboarding-connect"])
    XCTAssertTrue(page("camera").waitForExistence(timeout: 3))
    // A slow server, so the wait outlasts XCTest's own pauses.
    app.segmentedControls["onboarding-latency"].buttons["5 s"].tap()
    tap(app.buttons["onboarding-sample-code"])
    XCTAssertTrue(page("waiting").waitForExistence(timeout: 3))
    // The simulated server answers after the wait: one heartbeat.
    XCTAssertTrue(page("connected").waitForExistence(timeout: 10))
    tap(app.buttons["onboarding-start-session"])
    XCTAssertTrue(page("session").waitForExistence(timeout: 3))
    capture("first-session")

    // Interrupted mid-wait: the reply never lands.
    phase("scan")
    XCTAssertTrue(page("waiting").waitForExistence(timeout: 3))
    phase("welcome")
    XCTAssertTrue(page("welcome").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(2))
    XCTAssertTrue(page("welcome").exists, "An interrupted wait never brings the reply")
    XCTAssertFalse(page("connected").exists)

    // An unreachable server fails after the wait.
    tap(app.buttons["onboarding-failure"])
    tap(app.buttons["Unreachable"])
    phase("scan")
    XCTAssertTrue(page("failed").waitForExistence(timeout: 10))
    XCTAssertTrue(text(containing: "Couldn’t connect").exists)
    capture("failed")

    // Hidden controls leave one button to bring them back.
    tap(app.buttons["onboarding-hide-controls"])
    XCTAssertTrue(app.buttons["onboarding-show-controls"].waitForExistence(timeout: 3))
    try await waitUntil(timeout: 3) { !self.app.buttons["onboarding-replay"].exists }
    tap(app.buttons["onboarding-show-controls"])
    tap(app.buttons["onboarding-close"])
    try await waitUntil(timeout: 5) { !self.playground.exists }
    XCTAssertTrue(app.navigationBars["Playgrounds"].exists, "Closing returns to Settings")
  }

  /// Clips for the decision: each variant through scan → reply → first
  /// session, then a run interrupted mid-wait, in one appearance per launch.
  /// Wall-clock marks go to `$ONBOARDING_CLIPS/marks.tsv` for cutting a
  /// recording made alongside:
  ///
  ///     TEST_RUNNER_ONBOARDING_CLIPS=<dir> TEST_RUNNER_ONBOARDING_APPEARANCE=dark … -only-testing:OpenCodeUITests/OnboardingPlaygroundLabTests/testRecordVariants
  func testRecordVariants() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let directory = environment["ONBOARDING_CLIPS"] else { throw XCTSkip("Clips for the D-72 decision") }
    appearance = environment["ONBOARDING_APPEARANCE"] ?? "dark"
    let marks = URL(fileURLWithPath: directory).appending(path: "marks.tsv")
    func mark(_ name: String) {
      let line = "\(appearance)\t\(name)\t\(Date().timeIntervalSince1970)\n"
      if let handle = try? FileHandle(forWritingTo: marks) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
      } else {
        try? Data(line.utf8).write(to: marks)
      }
    }
    try await openPlayground()
    tap(app.buttons["onboarding-hide-controls"])
    try await Task.sleep(for: .seconds(1))

    for (index, variant) in ["signalSweep", "quietRelay", "echoHandshake"].enumerated() {
      tap(app.buttons["onboarding-show-controls"])
      app.segmentedControls["onboarding-variant"].buttons.element(boundBy: index).tap()
      app.segmentedControls["onboarding-latency"].buttons["1.5 s"].tap()
      phase("camera")
      tap(app.buttons["onboarding-hide-controls"])
      try await Task.sleep(for: .seconds(1.5))
      mark("\(variant)-start")
      tap(app.buttons["onboarding-sample-code"])
      XCTAssertTrue(page("connected").waitForExistence(timeout: 6))
      try await Task.sleep(for: .seconds(1.6))
      tap(app.buttons["onboarding-start-session"])
      try await Task.sleep(for: .seconds(2))
      mark("\(variant)-end")
      // A slow server for the interrupted run, so Cancel lands mid-wait.
      tap(app.buttons["onboarding-show-controls"])
      app.segmentedControls["onboarding-latency"].buttons["5 s"].tap()
      tap(app.buttons["onboarding-hide-controls"])
      try await Task.sleep(for: .seconds(1))

      // Interrupted: back from the session mid-wipe, then a new wait cut short.
      mark("\(variant)-interrupt-start")
      tap(app.buttons["Open Sessions"])
      try await Task.sleep(for: .milliseconds(250))
      tap(app.buttons["onboarding-start-session"])
      try await Task.sleep(for: .milliseconds(400))
      tap(app.buttons["Open Sessions"])
      try await Task.sleep(for: .seconds(1))
      tap(app.buttons["Pair Again"])
      try await Task.sleep(for: .seconds(1.2))
      tap(app.buttons["onboarding-sample-code"])
      try await Task.sleep(for: .milliseconds(700))
      tap(app.buttons["onboarding-cancel"])
      try await Task.sleep(for: .seconds(1.5))
      mark("\(variant)-interrupt-end")
    }
  }
}
