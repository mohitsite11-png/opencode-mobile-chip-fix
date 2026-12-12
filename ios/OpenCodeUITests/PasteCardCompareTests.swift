import XCTest

/// Long pastes and long messages for `scripts/lab-compare.sh`, unchanged on
/// both builds: a 40-line log pasted and sent (a card after, the text before),
/// then a long paragraph pasted and sent (folded after). Every touch is marked
/// with the app at rest, and where only one build has something (the card,
/// its viewer), the other build's touch lands somewhere harmless.
@MainActor
final class PasteCardCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private static let log = (0..<40).map { index in
    index == 0
      ? "Fatal error: Index out of range in UploadQueue.drain()"
      : "\(index)  UploadLab  0x\(String(0x100f0_0000 + index * 0x2c, radix: 16))  UploadQueue.drain(batch:) + \(index * 12)"
  }.joined(separator: "\n")

  private static let paragraph = String(
    repeating: "When I pick three photos and send while the agent is still working, the first one uploads but the others wait at zero percent until I leave the app and come back. ",
    count: 5
  ).trimmingCharacters(in: .whitespaces)

  private func point(_ p: CGPoint) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y))
  }

  /// Copies `text` from the test runner, as another app would, then pastes
  /// it from the field's edit menu and sends it.
  /// A focused field shows its menu on one tap at the caret; an unfocused
  /// one needs a tap to focus first.
  private func pasteAndSend(_ text: String, message: XCUIElement, focused: Bool) async throws {
    UIPasteboard.general.string = text
    if !focused {
      let field = message.frame
      try await markSyncPoint()
      point(CGPoint(x: field.midX, y: field.midY)).tap()
      // The keyboard lifts the composer; tap where the field now rests.
      try await Task.sleep(for: .milliseconds(900))
      try await waitUntilStill([message])
    }
    let field = message.frame
    try await markSyncPoint()
    point(CGPoint(x: field.midX, y: field.midY)).tap()
    let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
    XCTAssertTrue(paste.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    let target = paste.frame
    try await markSyncPoint()
    point(CGPoint(x: target.midX, y: target.midY)).tap()
    try await Task.sleep(for: .seconds(2))
    let send = button("Send message")
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    let sendFrame = send.frame
    try await markSyncPoint()
    point(CGPoint(x: sendFrame.midX, y: sendFrame.midY)).tap()
    try await Task.sleep(for: .seconds(2.5))
  }

  func testLongPasteAndLongMessage() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    // The reply waits, so only the sends move the transcript.
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 120_000])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 8))
    try await waitUntilStill([message])
    try await Task.sleep(for: .seconds(1))

    try await pasteAndSend(Self.log, message: message, focused: false)
    // The field keeps its focus after a send on both builds.
    try await pasteAndSend(Self.paragraph, message: message, focused: true)

    // After: the card opens the whole log. Before: a quiet tap on the transcript.
    let card = app.buttons["pasted-text-card"]
    let cardPoint = card.exists && card.isHittable
      ? CGPoint(x: card.frame.midX, y: card.frame.midY)
      : CGPoint(x: app.frame.width * 0.12, y: app.frame.height * 0.3)
    // Flashed before the touch: opening the viewer holds the main thread long
    // enough to draw a touch's flash twice.
    try await markSyncPoint(.now)
    try await Task.sleep(for: .milliseconds(300))
    point(cardPoint).tap()
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }
}
