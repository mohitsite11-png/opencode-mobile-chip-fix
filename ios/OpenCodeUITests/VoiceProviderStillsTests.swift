// test-tier: lab
import XCTest

/// Stills of Voice Provider (t381) in dark and light against
/// the session lab: Settings › Voice's row, the provider page, a call
/// connecting through the server, and the failure card when the server has
/// no key, and a connecting call over a full transcript. Captures only:
///
///     TEST_RUNNER_VOICE_PROVIDER_STILLS=<dir> … -only-testing:OpenCodeUITests/VoiceProviderStillsTests
///
/// Uncropped PNGs land in `<dir>`, and in the result bundle's attachments.
@MainActor
final class VoiceProviderStillsTests: SessionLabUITestCase {
  private static let serverNoKeyMessage =
    "Couldn’t start voice: GPT-Live needs an OpenAI API key (a stored key or OPENAI_API_KEY) or an OpenCode Console connection on the server. ChatGPT sign-in can’t start voice sessions."

  private var output: URL? {
    ProcessInfo.processInfo.environment["VOICE_PROVIDER_STILLS"].map { URL(fileURLWithPath: $0) }
  }

  override func setUp() async throws {
    guard output != nil else { throw XCTSkip("Captures for the Voice Provider review") }
    try await super.setUp()
  }

  func testPageAndError() async throws {
    for appearance in ["dark", "light"] {
      try await pageAndConnecting(appearance: appearance)
      try await failure(appearance: appearance)
    }
  }

  /// A call connecting over a full transcript: the orb alone says so, with
  /// no caption above the composer.
  func testConnectingOverTranscript() async throws {
    for appearance in ["dark", "light"] {
      try await start(
        mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: arguments(appearance, extra: ["-voice-server", "connected"]),
        environment: environment(["OPENCODE_LAB_VOICE_CONNECT_DELAY": "120"])
      )
      _ = try await fixture(path: "/lab/voice-models", body: ["state": "ready"])
      startCallFromDrawer()
      XCTAssertTrue(callOrb.waitForExistence(timeout: 8))
      XCTAssertFalse(text(containing: "Connecting via").exists)
      // Pull the transcript down a little, so messages run behind the composer.
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
      try await beat(2)
      save("5-connecting-transcript-\(appearance)")
    }
  }

  private func arguments(_ appearance: String, extra: [String] = []) -> [String] {
    interfaceStyleArguments(appearance) + [
      "-voice-mode-enabled", "<true/>",
      "-voice-engine", "gpt-live",
      "-voice-call-voice", "marin",
      "-tuning-enabled", "NO",
    ] + extra
  }

  private func environment(_ extra: [String: String]) -> [String: String] {
    voiceDemo(launchEnvironment).merging(extra) { $1 }
  }

  private func pageAndConnecting(appearance: String) async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: arguments(appearance),
      environment: environment(["OPENCODE_LAB_VOICE_CONNECT_DELAY": "120"])
    )
    try await openDrawer()
    tap(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    tap(app.buttons["settings-voice"])
    let voiceBar = app.navigationBars["Voice"]
    XCTAssertTrue(voiceBar.waitForExistence(timeout: 5))
    let row = app.buttons["voice-provider-row"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 8) { (row.value as? String)?.contains("Ready") == true }
    try await beat(1.5)
    save("1-row-\(appearance)")

    tap(row)
    let pageBar = app.navigationBars["Voice Provider"]
    XCTAssertTrue(pageBar.waitForExistence(timeout: 5))
    try await beat(1.5)
    save("2-page-\(appearance)")

    tap(pageBar.buttons.firstMatch)
    XCTAssertTrue(voiceBar.waitForExistence(timeout: 5))
    tap(voiceBar.buttons.firstMatch)
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    tap(settingsBackButton)
    try await waitUntil { !self.app.navigationBars["Settings"].exists }
    tap(drawerRow("ses_approval_root"))
    startCallFromDrawer()
    XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
    XCTAssertFalse(text(containing: "Connecting via").exists)
    try await beat(2)
    save("3-connecting-\(appearance)")
  }

  /// The connected server, picked, has no key: the card names it and offers
  /// Choose Provider, never this iPhone's key.
  private func failure(appearance: String) async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: arguments(appearance, extra: ["-voice-server", "connected"]),
      environment: environment(["OPENCODE_LAB_VOICE_FAIL": Self.serverNoKeyMessage])
    )
    _ = try await fixture(path: "/lab/voice-models", body: ["state": "no-key"])
    startCallFromDrawer()
    XCTAssertTrue(text(containing: "Couldn’t Start Call").waitForExistence(timeout: 8))
    XCTAssertTrue(app.buttons["Choose Provider"].exists)
    try await beat(2)
    save("4-error-\(appearance)")
  }

  /// The whole screen, status bar included.
  private func save(_ name: String) {
    let screenshot = XCUIScreen.main.screenshot()
    if let output {
      try? screenshot.pngRepresentation.write(to: output.appendingPathComponent("\(name).png"))
    }
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
