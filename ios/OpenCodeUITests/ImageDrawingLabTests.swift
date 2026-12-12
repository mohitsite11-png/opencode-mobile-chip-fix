// test-tier: media
import Foundation
import XCTest

/// Draw on Image from a transcript image: the marked-up copy joins the
/// draft that opened the viewer beside what was typed, nothing is sent, and
/// the transcript keeps its original.
@MainActor
final class ImageDrawingLabTests: SessionLabUITestCase {
  private var gallery: XCUIElement { app.descendants(matching: .any)["image-gallery"] }
  private func attachment(_ index: Int) -> XCUIElement { app.descendants(matching: .any)["pending-attachment-\(index)"] }

  func testDrawingOnATranscriptImageAddsACopyToTheDraft() async throws {
    try await start(mode: "tool-images", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    let field = answerField(named: "Message")
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    tap(field)
    field.typeText("Check this detail")
    let first = app.buttons["Open tool image 1 of 4"]
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    tap(first)
    let page = app.images["Tool image 1 of 4"]
    XCTAssertTrue(page.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    page.tap()
    let draw = app.buttons["image-gallery-draw"]
    try await waitUntil(timeout: 5) { draw.isHittable && draw.isEnabled }
    capture("transcript-drawing-viewer-dark")

    tap(draw)
    let add = app.buttons["image-drawing-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertFalse(add.isEnabled, "Nothing to add before a stroke")
    let canvas = app.descendants(matching: .any)["image-drawing-canvas"]
    XCTAssertTrue(canvas.waitForExistence(timeout: 3))
    let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.4))
    start.press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.6)))
    XCTAssertTrue(add.isEnabled)
    capture("transcript-drawing-editor-dark")

    tap(add)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    XCTAssertTrue(attachment(0).waitForExistence(timeout: 5))
    XCTAssertFalse(attachment(1).exists, "One copy, added once")
    XCTAssertEqual(field.value as? String, "Check this detail")
    XCTAssertTrue(first.exists, "The transcript keeps its original")
    try await waitUntilStill([attachment(0)])
    capture("transcript-drawing-draft-dark")
  }

  func testDrawingOnAnAgentImageFileAddsACopyToTheDraft() async throws {
    try await start(mode: "files", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    let image = app.links["docs/drawer.png"]
    XCTAssertTrue(image.waitForExistence(timeout: 10))
    revealBelowHeader(image)
    image.tap()
    XCTAssertTrue(app.images["drawer.png"].waitForExistence(timeout: 10))
    let draw = app.buttons["image-gallery-draw"]
    try await waitUntil(timeout: 5) { draw.isHittable }
    tap(draw)
    let add = app.buttons["image-drawing-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    let canvas = app.descendants(matching: .any)["image-drawing-canvas"]
    XCTAssertTrue(canvas.waitForExistence(timeout: 3))
    let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3))
    start.press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.7)))
    tap(add)
    try await waitUntil(timeout: 5) { !self.app.buttons["agent-file-done"].exists }
    XCTAssertTrue(attachment(0).waitForExistence(timeout: 5))
    XCTAssertFalse(attachment(1).exists, "One copy, added once")
  }
}
