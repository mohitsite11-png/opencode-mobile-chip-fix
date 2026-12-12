// test-tier: voice
import XCTest

/// Audio in Calls: an agent's play request on the scripted lab
/// call shows the player row above the composer; Pause and Stop work from it.
@MainActor
final class VoiceCallAudioLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    return environment
  }

  private var row: XCUIElement { app.descendants(matching: .any)["voice-audio-row"] }

  func testPlayerRowPausesAndStops() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    startCallFromDrawer()
    try await Task.sleep(for: .seconds(2))
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName("ai.opencode.lab.voice-play-audio" as CFString), nil, nil, true
    )
    XCTAssertTrue(row.waitForExistence(timeout: 5), "The agent's track shows its row")
    XCTAssertTrue(text(containing: "Night Drive").exists)
    let pause = button("Pause Audio")
    let stop = button("Stop Audio")
    try await waitUntilStill([row, pause, stop])
    XCTAssertGreaterThanOrEqual(pause.frame.height, 44)
    XCTAssertGreaterThanOrEqual(stop.frame.height, 44)
    capture("call-audio-row-playing-dark")

    tap(pause)
    XCTAssertTrue(button("Play Audio").waitForExistence(timeout: 3), "Pause turns into Play")
    try await waitUntilStill([row])
    capture("call-audio-row-paused-dark")

    tap(stop)
    XCTAssertTrue(row.waitForNonExistence(timeout: 3), "Stop takes the row away")
  }
}
