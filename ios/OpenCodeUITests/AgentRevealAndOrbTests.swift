import Foundation
import XCTest

/// The inner glow on agents' messages, measured in pixels against the
/// session lab's playground. The status orb's motion isn't measured here:
/// unit tests cover its states and stillness.
@MainActor
final class AgentRevealAndOrbTests: SessionLabUITestCase {
  private func startPlayground(_ arguments: [String]) async throws {
    try await start(mode: "playground", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
  }

  private func play(_ action: String) async throws {
    _ = try await fixture(path: "/lab/play", body: ["action": action, "delayMs": 300, "tps": 200])
  }

  /// The orb's lab override, as the panel's buttons post it.
  private func orb(_ command: String) {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName(("ai.opencode.lab.activity." + command) as CFString), nil, nil, true
    )
  }

  private var voiceMessage: XCUIElement { app.descendants(matching: .any)["voice-message"].firstMatch }

  private var agentText: XCUIElement {
    app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'upload tests' OR label CONTAINS 'update the client'")).firstMatch
  }

  /// A user bubble around its text: the text plus the bubble's padding.
  private func bubble(around text: XCUIElement) -> CGRect {
    text.frame.insetBy(dx: -14, dy: -8)
  }

  /// Share of pixels lit by the reveal's cool pearl: blue well above red.
  /// A plain bubble, its text, and the page around it stay near neutral.
  private func glow(in frame: CGRect) throws -> Double {
    let pixels = try app.rgba(in: frame)
    var lit = 0
    for offset in stride(from: 0, to: pixels.count, by: 4) where Int(pixels[offset + 2]) - Int(pixels[offset]) > 18 {
      lit += 1
    }
    return Double(lit) / Double(pixels.count / 4)
  }

  /// The most glow seen over `seconds`.
  private func peakGlow(in frame: () -> CGRect, for seconds: Double) async throws -> Double {
    var peak = 0.0
    let end = Date.now.addingTimeInterval(seconds)
    while Date.now < end {
      peak = max(peak, try glow(in: frame()))
      try await Task.sleep(for: .milliseconds(120))
    }
    return peak
  }

  /// Mean distance in luminance from the frame's first pixel: how much ink shows.
  private func contrast(in frame: CGRect) throws -> Double {
    let pixels = try app.rgba(in: frame)
    func luminance(_ o: Int) -> Double { 0.299 * Double(pixels[o]) + 0.587 * Double(pixels[o + 1]) + 0.114 * Double(pixels[o + 2]) }
    let background = luminance(0)
    let count = pixels.count / 4
    return stride(from: 0, to: pixels.count, by: 4).reduce(0) { $0 + abs(luminance($1) - background) } / Double(count)
  }

  // MARK: Status orb

  /// Not an assertion of the motion: captures the lab's 120 pt orb settled in
  /// Done and Failed in both appearances, and, with
  /// `TEST_RUNNER_ORB_FRAMES=1`, a burst of frames through Idle → Starting Up
  /// → Thinking, Streaming → Done and Tool Burst → Failed for a recording.
  func testStatusOrbSettledStates() async throws {
    let frames = ProcessInfo.processInfo.environment["ORB_FRAMES"] == "1"
    for appearance in ["dark", "light"] {
      try await startPlayground(interfaceStyleArguments(appearance))
      orb("preview")
      let burst = frames && appearance == "dark"
      for (from, to, settle) in [("streaming", "done", 6.0), ("tool", "failed", 7.0)] {
        if burst, to == "done" {
          orb("idle"); try await Task.sleep(for: .seconds(1))
          orb("startup"); record("orb-seq-startup", seconds: 1.5)
          orb("thinking"); record("orb-seq-thinking", seconds: 1.5)
        }
        orb(from); try await Task.sleep(for: .seconds(1.5))
        orb(to)
        if burst { record("orb-seq-\(to)", seconds: 3) }
        try await Task.sleep(for: .seconds(settle))
        capture("orb-\(to)-settled-\(appearance)")
      }
      orb("live")
    }
  }

  /// Screenshots as fast as XCTest takes them, numbered in order.
  private func record(_ name: String, seconds: Double) {
    let end = Date.now.addingTimeInterval(seconds)
    var i = 0
    while Date.now < end {
      capture("\(name)-\(String(format: "%03d", i))")
      i += 1
    }
  }

  // MARK: Inner glow

  /// Voice, the delegator's format, and another session's prompt glow as
  /// they arrive and settle to the plain bubble; a typed send never glows.
  func testAgentMessagesGlowAndTypedSendsDoNot() async throws {
    for appearance in ["light", "dark"] {
      // Ten times slower, so screenshots land inside the light.
      try await startPlayground(interfaceStyleArguments(appearance) + ["-lab-reveal-slowmo", "10"])

      try await play("voice-delivered")
      XCTAssertTrue(voiceMessage.waitForExistence(timeout: 8))
      let voicePeak = try await peakGlow(in: { self.voiceMessage.frame }, for: 3)
      XCTAssertGreaterThan(voicePeak, 0.04, "A Voice message arrives lit (\(appearance))")
      capture("agent-reveal-voice-\(appearance)")

      try await play("agent-message")
      XCTAssertTrue(agentText.waitForExistence(timeout: 8))
      let agentPeak = try await peakGlow(in: { self.bubble(around: self.agentText) }, for: 3)
      XCTAssertGreaterThan(agentPeak, 0.04, "Another session's prompt arrives lit (\(appearance))")

      // 13.9 s at this speed: both reveals end on the plain bubble.
      try await Task.sleep(for: .seconds(11))
      XCTAssertLessThan(try glow(in: voiceMessage.frame), 0.005, "The Voice message settles to the plain bubble")
      XCTAssertLessThan(try glow(in: bubble(around: agentText)), 0.005, "The agent's message settles to the plain bubble")
      capture("agent-reveal-settled-\(appearance)")

      // Last, since the lab's long reply to it scrolls everything above away.
      let typed = "Check the layout on the smallest phone too."
      let field = answerField(named: "Message")
      tap(field)
      field.typeText(typed)
      tap(button("Send message"))
      let sent = app.staticTexts[typed]
      XCTAssertTrue(sent.waitForExistence(timeout: 8))
      let landed = bubble(around: sent)
      capture("agent-reveal-typed-\(appearance)")
      let typedPeak = try await peakGlow(in: { landed }, for: 1.5)
      XCTAssertLessThan(typedPeak, 0.005, "A typed send never glows (\(appearance))")
    }
  }

  /// A reveal plays once: scrolled away and back, or the cell reused, the
  /// message is already plain.
  func testRevealNeverReplaysAfterScrollingAwayAndBack() async throws {
    try await startPlayground(interfaceStyleArguments("light") + ["-lab-reveal-slowmo", "5"])
    try await play("voice-delivered")
    XCTAssertTrue(voiceMessage.waitForExistence(timeout: 8))
    let arriving = try await peakGlow(in: { self.voiceMessage.frame }, for: 1.5)
    XCTAssertGreaterThan(arriving, 0.04)
    // 7 s at this speed.
    try await Task.sleep(for: .seconds(6.5))
    XCTAssertLessThan(try glow(in: voiceMessage.frame), 0.005)

    // Long replies carry the message off screen and recycle its cell.
    for _ in 0..<3 {
      try await play("reply-long")
      try await Task.sleep(for: .seconds(2.5))
    }
    try await waitUntil(timeout: 10) { !self.voiceMessage.isHittable }

    for _ in 0..<8 where !voiceMessage.isHittable { transcriptList.swipeDown() }
    XCTAssertTrue(voiceMessage.isHittable)
    let back = try await peakGlow(in: { self.voiceMessage.frame }, for: 2.5)
    XCTAssertLessThan(back, 0.005, "Scrolling back never replays the reveal")

    for _ in 0..<8 { transcriptList.swipeUp() }
    for _ in 0..<8 where !voiceMessage.isHittable { transcriptList.swipeDown() }
    let again = try await peakGlow(in: { self.voiceMessage.frame }, for: 1.5)
    XCTAssertLessThan(again, 0.005)
    capture("agent-reveal-after-scroll")
  }

  /// Under Reduce Motion the message only fades in: no light, and its text
  /// comes up from faint.
  func testReduceMotionRevealOnlyFades() async throws {
    try await startPlayground(interfaceStyleArguments("light") + ["-lab-reduce-motion", "YES", "-lab-reveal-slowmo", "10"])
    try await play("voice-delivered")
    XCTAssertTrue(voiceMessage.waitForExistence(timeout: 8))
    let early = try contrast(in: voiceMessage.frame)
    let light = try await peakGlow(in: { self.voiceMessage.frame }, for: 3)
    XCTAssertLessThan(light, 0.005, "No light under Reduce Motion")
    try await Task.sleep(for: .seconds(2))
    let late = try contrast(in: voiceMessage.frame)
    XCTAssertLessThan(early, late * 0.9, "The message fades in (\(early) → \(late))")
  }
}
