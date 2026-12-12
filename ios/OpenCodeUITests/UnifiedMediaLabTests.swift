// test-tier: media
import XCTest

@MainActor
final class UnifiedMediaLabTests: SessionLabUITestCase {
  func testSwipeToVideoDrawPausedFrameAndOpenDocument() async throws {
    try await start(mode: "mixed-media", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments("dark"))
    let tile = app.buttons.matching(NSPredicate(format: "identifier == 'agent-image' AND label == 'lab-iso.png'")).firstMatch
    revealBelowHeader(tile)
    try await waitUntil { tile.isHittable && tile.value as? String != "Loading" }
    tap(tile)

    let image = app.images["lab-iso.png"]
    XCTAssertTrue(image.waitForExistence(timeout: 10))
    try await waitUntilStill([image])
    let title = app.staticTexts["image-gallery-title"]
    if !title.exists { image.tap() }
    try await waitUntil { title.exists && title.label == "lab-iso.png" }
    capture("unified-01-image-dark")
    try await markSyncPoint()
    image.swipeLeft()
    try await waitUntil { title.exists && title.label == "drawer-demo.mp4" }

    let player = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-file-player")).firstMatch
    XCTAssertTrue(player.waitForExistence(timeout: 15))
    let videoFrame = CGRect(x: player.frame.minX, y: player.frame.midY - player.frame.width * 9 / 32,
                            width: player.frame.width, height: player.frame.width * 9 / 16)
    // The page plays on arrival.
    let first = try frameSamples(in: videoFrame)
    try await waitUntil(timeout: 10) {
      guard let next = try? self.frameSamples(in: videoFrame) else { return false }
      return zip(first, next).filter { abs($0.0 - $0.1) > 70 }.count > 8
    }
    // Draw pauses the player before it captures, so the step never races
    // AVKit's auto-hiding transport. Cancel to see the paused page.
    let draw = app.buttons["image-gallery-draw"]
    let canvas = app.descendants(matching: .any)["image-drawing-canvas"]
    let add = app.buttons["image-drawing-add"]
    let cancel = app.buttons["image-drawing-cancel"]
    try await waitUntil { draw.isHittable && draw.isEnabled }
    XCTAssertEqual(draw.label, "Draw on Image")
    tap(draw)
    XCTAssertTrue(canvas.waitForExistence(timeout: 8))
    tap(cancel)
    XCTAssertTrue(canvas.waitForNonExistence(timeout: 5))
    try await waitUntil { draw.isHittable && draw.isEnabled }
    // Paused, AVKit's transport stays as it is. If it shows, remove it and
    // its dimming layer before comparing the displayed pixels to the
    // undecorated current frame in the editor.
    let play = app.buttons["Play"].firstMatch
    if play.isHittable {
      // Tap empty letterbox space, not transport, the gallery toolbar or the scrubber.
      player.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)).tap()
    }
    try await waitUntil { !play.isHittable }
    let paused = try frameSamples(in: videoFrame)
    capture("unified-02-paused-video-dark")
    tap(draw)

    XCTAssertTrue(canvas.waitForExistence(timeout: 8))
    let captured = try frameSamples(in: canvas.frame)
    // The lab movie is ffmpeg testsrc2. Check the colored bars on both
    // surfaces, not a player label, a black canvas, or a poster image.
    XCTAssertGreaterThan(stride(from: 0, to: paused.count, by: 3).filter {
      let rgb = paused[$0...($0 + 2)]
      return rgb.max()! - rgb.min()! > 80
    }.count, paused.count / 12)
    XCTAssertGreaterThan(zip(paused, captured).filter { abs($0.0 - $0.1) < 65 }.count, paused.count * 2 / 3)
    XCTAssertTrue(add.exists)
    XCTAssertFalse(add.isEnabled)
    // Draw across the letterboxed frame, not the empty margins.
    let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.46))
    start.press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.54)))
    try await waitUntil { add.isEnabled }
    capture("unified-03-marked-frame-dark")
    tap(add)
    XCTAssertTrue(canvas.waitForNonExistence(timeout: 5))
    let copy = app.descendants(matching: .any)["pending-attachment-0"]
    XCTAssertTrue(copy.waitForExistence(timeout: 5))
    XCTAssertFalse(app.descendants(matching: .any)["pending-attachment-1"].exists)
    try await waitUntilStill([copy])
    capture("unified-04-frame-in-draft-dark")

    // Documents open from the transcript; they must not become horizontal gallery pages.
    let notes = app.links["docs/voice-routing.md"]
    revealBelowHeader(notes)
    tap(notes)
    let document = app.descendants(matching: .any)["agent-file-markdown"]
    XCTAssertTrue(document.waitForExistence(timeout: 10))
    let done = app.buttons["agent-file-done"]
    let heading = app.staticTexts["Executive Summary"]
    XCTAssertTrue(heading.waitForExistence(timeout: 5), "The Markdown is rendered, not its raw source")
    try await waitUntilStill([heading, done])
    capture("unified-05-document-dark")
    try await markSyncEnd()
    tap(done)
    XCTAssertTrue(document.waitForNonExistence(timeout: 5))
    XCTAssertTrue(copy.exists, "Opening a document preserves the draft")
  }

  private func frameSamples(in frame: CGRect) throws -> [Int] {
    let screen = try app.screenPixels()
    var result: [Int] = []
    for row in 1...8 {
      for column in 1...24 {
        let point = CGPoint(x: frame.minX + frame.width * CGFloat(column) / 25,
                            y: frame.minY + frame.height * CGFloat(row) / 9)
        let rgb = try XCTUnwrap(screen.rgb(at: point))
        result.append(contentsOf: [rgb.r, rgb.g, rgb.b])
      }
    }
    return result
  }
}
