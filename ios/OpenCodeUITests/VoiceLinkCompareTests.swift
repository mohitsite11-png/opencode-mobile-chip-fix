import XCTest

/// The call bar's Weak connection warning for `scripts/lab-compare.sh`,
/// unchanged on both builds: the lab call feeds the WebRTC link watch a
/// pattern (`OPENCODE_LAB_VOICE_LINK`, one second per character), a lone
/// degraded second at 4 s and then four in a row from 12 s.
@MainActor
final class VoiceLinkCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    environment["OPENCODE_LAB_VOICE_LINK"] = "....x.......xxxx........"
    return environment
  }

  func testBlipThenSustainedDip() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    tap(button("Open sessions"))
    XCTAssertTrue(drawerCallButton.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(21))
    try await markSyncEnd()
    // Hang up, so the call's Live Activity doesn't outlive this run into the next.
    endVoiceCall()
    XCTAssertTrue(callOrb.waitForNonExistence(timeout: 5))
  }
}
