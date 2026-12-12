// test-tier: composer
import Foundation
import XCTest

/// Composer photos open full screen like transcript images (OC-535): the tile
/// flies out with the keyboard going, swipes to the next photo, drags home with
/// the keyboard back, and Remove takes a photo out of the composer.
@MainActor
final class ComposerPhotoViewerLabTests: SessionLabUITestCase {

  private var title: XCUIElement { app.buttons["session-title"] }
  private var gallery: XCUIElement { app.descendants(matching: .any)["image-gallery"] }
  private var keyboard: XCUIElement { app.keyboards.firstMatch }
  private func attachment(_ index: Int) -> XCUIElement { app.descendants(matching: .any)["pending-attachment-\(index)"] }

  private func start(appearance: String, arguments: [String] = []) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "markdown")
    launch(arguments: interfaceStyleArguments(appearance) + ["-lab-photo-fixture"] + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      let row = drawerRow("ses_approval_root")
      if !row.waitForExistence(timeout: 2) || !row.isHittable {
        try await openDrawer()
      }
      tap(row)
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
  }

  /// Two photos from the lab library, added with the keyboard up.
  private func addTwoPhotos() async throws {
    tap(answerField(named: "Message"))
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    tap(app.buttons["attachment-menu-button"])
    let photos = app.buttons["Photos"]
    XCTAssertTrue(photos.waitForExistence(timeout: 3))
    tap(photos)
    let first = app.buttons["plus-photo-lab-photo-0"]
    let third = app.buttons["plus-photo-lab-photo-2"]
    XCTAssertTrue(third.waitForExistence(timeout: 5))
    try await waitUntilStill([third])
    first.tapDrawn()
    third.tapDrawn()
    let add = app.buttons["plus-photo-add"]
    try await waitUntil(timeout: 3) { add.exists && add.label == "Add 2 Photos" }
    tap(add)
    XCTAssertTrue(attachment(1).waitForExistence(timeout: 8))
    try await waitUntil(timeout: 5) { self.keyboard.exists }
    try await waitUntilStill([attachment(0), attachment(1)])
  }

  /// The tile's middle, clear of its corner ×.
  private func open(_ index: Int) {
    attachment(index).coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.6)).tap()
  }

  private func dragDown() {
    let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
    origin.press(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: 420)), withVelocity: XCUIGestureVelocity(240), thenHoldForDuration: 0.5)
  }

  func testDrawingAddsOnlyTheConfirmedCopyToTheDraft() async throws {
    try await start(appearance: "dark")
    try await addTwoPhotos()
    let field = answerField(named: "Message")
    field.typeText("Check this detail")
    open(0)
    let draw = app.buttons["image-gallery-draw"]
    let add = app.buttons["image-drawing-add"]
    let cancel = app.buttons["image-drawing-cancel"]

    for shouldAdd in [false, true] {
      XCTAssertTrue(draw.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 5) { draw.isEnabled && draw.isHittable }
      tap(draw)
      XCTAssertTrue(add.waitForExistence(timeout: 5))
      XCTAssertFalse(add.isEnabled)
      let canvas = app.descendants(matching: .any)["image-drawing-canvas"]
      XCTAssertTrue(canvas.waitForExistence(timeout: 3))
      let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.4))
      start.press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.6)))
      XCTAssertTrue(add.isEnabled)
      if shouldAdd {
        capture("fullscreen-drawing-dark")
        tap(add)
      } else {
        tap(cancel)
        tap(app.buttons["Discard Drawing"])
        XCTAssertTrue(draw.waitForExistence(timeout: 5))
        tap(app.buttons["Close"])
        try await waitUntil(timeout: 5) { !self.gallery.exists }
        XCTAssertFalse(attachment(2).exists)
        open(0)
      }
    }
    XCTAssertTrue(attachment(2).waitForExistence(timeout: 5))
    XCTAssertTrue(attachment(0).exists && attachment(1).exists)
    XCTAssertFalse(attachment(3).exists)
    XCTAssertEqual(field.value as? String, "Check this detail")
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntilStill([attachment(0), attachment(2)])
    capture("fullscreen-draft-dark")
  }

  func testTappingAComposerPhotoOpensItFullScreen() async throws {
    try await start(appearance: LabCompare.appearance ?? "dark")
    try await addTwoPhotos()

    // Opens with its info and Remove showing; the keyboard goes.
    try await markSyncPoint()
    open(0)
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    let page1 = app.images["Image attachment 1 of 2"]
    let page2 = app.images["Image attachment 2 of 2"]
    XCTAssertTrue(page1.waitForExistence(timeout: 5))
    let detail = app.staticTexts["image-gallery-detail"]
    XCTAssertTrue(detail.waitForExistence(timeout: 3))
    XCTAssertTrue(detail.label.hasPrefix("JPEG · "), detail.label)
    XCTAssertTrue(detail.label.contains(" × "), detail.label)
    XCTAssertTrue(app.buttons["Remove"].waitForExistence(timeout: 3))
    XCTAssertTrue(app.buttons["Close"].exists)
    try await waitUntil(timeout: 3) { !self.keyboard.exists }
    try await Task.sleep(for: .seconds(1.2))
    capture("composer-photo-viewer-open")

    // Swipes to the composer's next photo.
    try await markSyncPoint()
    app.swipeLeft()
    try await waitUntil(timeout: 5) { page2.isHittable }
    try await Task.sleep(for: .seconds(1))

    // Dragged down, it flies home into its tile and the keyboard comes back.
    try await markSyncPoint()
    dragDown()
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 5) { self.keyboard.exists }
    XCTAssertTrue(attachment(0).exists && attachment(1).exists)
    try await waitUntilStill([attachment(1)])
    try await Task.sleep(for: .seconds(0.8))

    // Remove takes the photo out of the composer and pages on.
    try await markSyncPoint()
    open(1)
    XCTAssertTrue(page2.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncPoint()
    tap(app.buttons["Remove"])
    try await waitUntil(timeout: 5) { page1.isHittable }
    XCTAssertTrue(gallery.exists, "Removing one of two photos keeps the viewer up")
    try await waitUntil(timeout: 5) { !self.attachment(1).exists }
    try await Task.sleep(for: .seconds(1))
    capture("composer-photo-viewer-removed")

    // Removing the last photo puts the viewer away and empties the row.
    try await markSyncPoint()
    tap(app.buttons["Remove"])
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 5) { !self.attachment(0).exists }
    try await waitUntil(timeout: 5) { self.keyboard.exists }
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
  }

  // MARK: Transition trace

  /// One frame of the photo in flight (`-lab-media-trace`).
  private struct Sample {
    var frame: CGRect
    var radius: CGFloat
    var time: Double
  }

  private struct Phase {
    var source: CGRect?
    var sourceRadius: CGFloat?
    var rest: CGRect
    var samples: [Sample]
  }

  private func numbers(_ text: Substring) -> [CGFloat] {
    text.split(separator: ",").compactMap { Double($0).map { CGFloat($0) } }
  }

  private func phase(_ name: String) throws -> Phase {
    let value = app.descendants(matching: .any)["media-trace"].value as? String ?? ""
    let attachment = XCTAttachment(string: value)
    attachment.name = "media-trace-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    let line = try XCTUnwrap(value.split(separator: "\n").last { $0.hasPrefix(name + "|") }, "No \(name) phase in the trace")
    print("MEDIA-TRACE " + line)
    let fields = line.split(separator: "|", omittingEmptySubsequences: false)
    let source = numbers(fields[1].dropFirst("source ".count))
    let rest = numbers(fields[2].dropFirst("rest ".count))
    func rect(_ v: [CGFloat]) -> CGRect { CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
    return Phase(
      source: source.count == 5 ? rect(source) : nil,
      sourceRadius: source.count == 5 ? source[4] : nil,
      rest: rect(rest),
      samples: fields[4].split(separator: " ").map { let v = numbers($0); return Sample(frame: rect(v), radius: v[4], time: v.count > 7 ? Double(v[7]) : 0) }
    )
  }

  /// The largest edge move between two frames.
  private func step(_ a: CGRect, _ b: CGRect) -> CGFloat {
    max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
  }

  /// Both ends of a flight meet their frames without a jump: it leaves from
  /// and lands on them, and its first and last moves are at most 4 pt per
  /// 120 Hz frame (a 60 Hz simulator sample counts as two).
  private func assertSmoothEnds(_ samples: [Sample], from start: CGRect, to end: CGRect, _ name: String) {
    XCTAssertGreaterThanOrEqual(samples.count, 12, "\(name): a flight, frame by frame")
    guard samples.count > 2, let first = samples.first, let last = samples.last else { return }
    XCTAssertLessThanOrEqual(step(first.frame, start), 4, "\(name) leaves from its frame: \(first.frame) vs \(start)")
    XCTAssertLessThanOrEqual(step(last.frame, end), 1.5, "\(name) lands on its frame: \(last.frame) vs \(end)")
    func perFrame(_ a: Sample, _ b: Sample) -> CGFloat {
      step(a.frame, b.frame) / CGFloat(max((b.time - a.time) * 120, 1))
    }
    // It departs from rest (zero velocity), so its travel grows with the square
    // of time: a 60 Hz sample's first move is four 120 Hz first frames' worth.
    let departure = step(samples[0].frame, samples[1].frame) / CGFloat(pow(max((samples[1].time - samples[0].time) * 120, 1), 2))
    XCTAssertLessThanOrEqual(departure, 4, "\(name) departs at most 4 pt in its first 120 Hz frame")
    let settled = samples.lastIndex { step($0.frame, end) > 0.5 } ?? 0
    if settled > 0, settled + 1 < samples.count {
      XCTAssertLessThanOrEqual(perFrame(samples[settled], samples[settled + 1]), 4, "\(name) arrives at most 4 pt per 120 Hz frame")
    }
  }

  /// The photo grows out of its composer tile (frame, crop and corners) onto
  /// the page, and shrinks back into the same slot, like a transcript image.
  func testComposerPhotoFliesOutOfAndHomeIntoItsTile() async throws {
    try await start(appearance: LabCompare.appearance ?? "dark", arguments: ["-lab-media-trace"])
    try await addTwoPhotos()
    // Keyboard down first, as when the photo is opened while reading.
    let composer = app.descendants(matching: .any)["session-composer"]
    let grip = composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
    grip.press(forDuration: 0.05, thenDragTo: grip.withOffset(CGVector(dx: 0, dy: 120)))
    try await waitUntil(timeout: 5) { !self.keyboard.exists }
    try await waitUntilStill([attachment(0)])
    let tile = attachment(0).frame

    try await markSyncPoint()
    open(0)
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2 / LabCompare.configuredTimeScale))
    let opened = try phase("open")
    let source = try XCTUnwrap(opened.source)
    XCTAssertLessThanOrEqual(step(source, tile), 2, "The flight starts on the tile: \(source) vs \(tile)")
    XCTAssertGreaterThan(opened.sourceRadius ?? 0, 4, "The tile's own corners")
    if LabCompare.configuredTimeScale == 1 { assertSmoothEnds(opened.samples, from: source, to: opened.rest, "Open") }
    capture("composer-photo-trace-open")

    try await markSyncPoint()
    tap(app.buttons["Close"])
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await Task.sleep(for: .seconds(1.0 / LabCompare.configuredTimeScale))
    let closed = try phase("close")
    XCTAssertLessThanOrEqual(step(try XCTUnwrap(closed.source), tile), 2, "It aims at the same slot")
    if LabCompare.configuredTimeScale == 1 {
      assertSmoothEnds(closed.samples, from: closed.rest, to: tile, "Close")
      XCTAssertEqual(closed.samples.last?.radius ?? 0, opened.sourceRadius ?? 0, accuracy: 0.3, "Home in the tile's shape")
    }
    XCTAssertTrue(app.buttons["remove-pending-attachment-0"].waitForExistence(timeout: 2))
    capture("composer-photo-trace-closed")

    // With the keyboard up, the composer drops as the photo opens: the flight
    // still leaves from where the tile was drawn when it was tapped.
    tap(answerField(named: "Message"))
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await waitUntilStill([attachment(1)])
    let raised = attachment(1).frame
    try await markSyncPoint()
    open(1)
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.2 / LabCompare.configuredTimeScale))
    let lifted = try phase("open")
    let liftedSource = try XCTUnwrap(lifted.source)
    // The composer may have dropped a frame or two by the time the flight leaves.
    XCTAssertLessThanOrEqual(step(liftedSource, raised), 8, "Keyboard up, the flight starts on the tile as drawn: \(liftedSource) vs \(raised)")
    if LabCompare.configuredTimeScale == 1 { assertSmoothEnds(lifted.samples, from: liftedSource, to: lifted.rest, "Open over the keyboard") }
    try await markSyncPoint()
    tap(app.buttons["Close"])
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 5) { self.keyboard.exists }
    try await Task.sleep(for: .seconds(1.0 / LabCompare.configuredTimeScale))
    try await markSyncEnd()
  }
}
