import Foundation
import XCTest

/// Full-screen media follows the finger down and shrinks back into the
/// transcript, like Photos: a short drag springs back, a long or quick one
/// dismisses, paging and pinch zoom keep working, and a zoomed image pans.
@MainActor
final class MediaDismissTests: SessionLabUITestCase {
  private func startLab(_ checkpoint: String, launchArguments: [String] = []) async throws {
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: launchArguments)
  }

  private var gallery: XCUIElement { app.descendants(matching: .any)["image-gallery"] }
  private var close: XCUIElement { app.buttons["Close"] }
  private var save: XCUIElement { app.buttons["Save to Photos"] }
  private var share: XCUIElement { app.buttons["Share"] }

  /// Drags from the middle of the screen. A slow drag that holds before
  /// lifting carries no release velocity, so only its distance counts.
  private func dragDown(_ distance: CGFloat, fast: Bool, from start: CGVector = CGVector(dx: 0.5, dy: 0.42)) {
    let origin = app.coordinate(withNormalizedOffset: start)
    origin.press(
      forDuration: 0.1,
      thenDragTo: origin.withOffset(CGVector(dx: 0, dy: distance)),
      withVelocity: fast ? .fast : XCUIGestureVelocity(240),
      thenHoldForDuration: fast ? 0 : 0.5
    )
  }

  func testDraggingToolImageDownDismissesIntoTheCollage() async throws {
    try await startLab("tool-images")
    let first = app.buttons["Open tool image 1 of 4"]
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    tap(first)
    let page1 = app.images["Tool image 1 of 4"]
    let page2 = app.images["Tool image 2 of 4"]
    XCTAssertTrue(page1.waitForExistence(timeout: 5))
    XCTAssertFalse(close.exists, "Controls stay hidden from accessibility while hidden on open")
    XCTAssertFalse(save.exists, "Save to Photos stays hidden from accessibility while hidden on open")
    XCTAssertFalse(share.exists, "Share stays hidden from accessibility while hidden on open")
    try await Task.sleep(for: .seconds(0.8))
    capture("media-dismiss-gallery-open")

    // Single tap toggles controls on and off.
    page1.tap()
    try await waitUntil(timeout: 3) { self.close.isHittable && self.save.isHittable && self.share.isHittable }
    XCTAssertFalse(app.staticTexts["image-gallery-title"].exists, "Generic tool image placeholders show no title")
    capture("media-dismiss-gallery-controls")
    page1.tap()
    try await waitUntil(timeout: 3) { !self.close.exists && !self.save.exists && !self.share.exists }

    // A short drag springs back.
    dragDown(70, fast: false)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(gallery.exists, "A short drag must spring back")
    XCTAssertTrue(page1.isHittable)

    // Paging still works after the spring back.
    app.swipeLeft()
    try await waitUntil(timeout: 5) { page2.isHittable }
    XCTAssertTrue(gallery.exists, "Paging must not dismiss")
    app.swipeRight()
    try await waitUntil(timeout: 5) { page1.isHittable }

    // A long drag dismisses back to the transcript.
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 3) { first.isHittable }
    capture("media-dismiss-gallery-dismissed")

    // So does a quick flick.
    tap(first)
    XCTAssertTrue(page1.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    dragDown(160, fast: true)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 3) { first.isHittable }
  }

  func testZoomedImagePansInsteadOfDismissing() async throws {
    try await startLab("tool-image")
    let preview = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(preview.waitForExistence(timeout: 8))
    tap(preview)
    let image = app.images["Tool image 1 of 1"]
    XCTAssertTrue(image.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))

    let fit = image.frame
    image.pinch(withScale: 4, velocity: 3)
    let zoomed = try await settledFrame(of: image)
    XCTAssertGreaterThan(zoomed.width, app.frame.width * 1.5, "Pinching zooms in")
    XCTAssertGreaterThan(zoomed.height, app.frame.height, "Tall enough to pan up and down")

    dragDown(260, fast: false)
    XCTAssertTrue(gallery.exists, "A zoomed image pans; it doesn't dismiss")
    let panned = try await settledFrame(of: image)
    XCTAssertGreaterThan(panned.minY, zoomed.minY + 20, "The drag panned the zoomed image down")
    assertSettledInside(panned, "Dragged past its top edge")
    capture("media-dismiss-zoomed-pan")

    doubleTapCenter()
    assertClose(try await settledFrame(of: image), fit, within: 1, "A double tap returns to fit")
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 3) { preview.isHittable }
  }

  // MARK: Zoom and pan

  /// Flicks across the screen, letting go while moving, so the image carries
  /// on with momentum.
  private func flick(dx: CGFloat) {
    let origin = app.coordinate(withNormalizedOffset: CGVector(dx: dx > 0 ? 0.1 : 0.9, dy: 0.5))
    origin.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: dx, dy: 0)), withVelocity: XCUIGestureVelocity(3000), thenHoldForDuration: 0)
  }

  /// Drags slowly and holds before letting go: no momentum, only the drag.
  private func drag(dy: CGFloat) {
    let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    origin.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: 0, dy: dy)), withVelocity: XCUIGestureVelocity(400), thenHoldForDuration: 0.3)
  }

  /// The middle of the screen: a zoomed image's own middle can be off it.
  private func doubleTapCenter() {
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
  }

  /// The image's frame once it has stopped moving.
  private func settledFrame(of image: XCUIElement, timeout: TimeInterval = 5) async throws -> CGRect {
    var previous = CGRect.null
    var still = 0
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      try await Task.sleep(for: .milliseconds(200))
      let frame = image.frame
      still = frame == previous ? still + 1 : 0
      previous = frame
      if still >= 2 { return frame }
    }
    XCTFail("The image never came to rest: \(previous)")
    return previous
  }

  /// At rest, a zoomed image covers the screen along every axis it's larger
  /// than the screen, and is centred along any it isn't: never drifted off
  /// with empty space showing.
  private func assertSettledInside(_ frame: CGRect, _ message: String, line: UInt = #line) {
    let screen = app.frame
    if frame.width >= screen.width - 1 {
      XCTAssertLessThanOrEqual(frame.minX, screen.minX + 1, "\(message): empty space on the left, \(frame)", line: line)
      XCTAssertGreaterThanOrEqual(frame.maxX, screen.maxX - 1, "\(message): empty space on the right, \(frame)", line: line)
    } else {
      XCTAssertEqual(frame.midX, screen.midX, accuracy: 1, "\(message): off centre, \(frame)", line: line)
    }
    if frame.height >= screen.height - 1 {
      XCTAssertLessThanOrEqual(frame.minY, screen.minY + 1, "\(message): empty space above, \(frame)", line: line)
      XCTAssertGreaterThanOrEqual(frame.maxY, screen.maxY - 1, "\(message): empty space below, \(frame)", line: line)
    } else {
      XCTAssertEqual(frame.midY, screen.midY, accuracy: 1, "\(message): off centre, \(frame)", line: line)
    }
  }

  /// Zoomed in, the image pans like Photos: thrown past an edge it bounces
  /// back flush with it, a drag down never dismisses it, a pan that has
  /// reached the edge hands off to the next page, and a double tap returns
  /// it to fit.
  func testZoomedImageSettlesInsideItsEdges() async throws {
    try await startLab("tool-images")
    let first = app.buttons["Open tool image 1 of 4"]
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    tap(first)
    let image = app.images["Tool image 1 of 4"]
    XCTAssertTrue(image.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    let fit = try await settledFrame(of: image)
    let width = app.frame.width

    // A double tap zooms in about the tap.
    doubleTapCenter()
    let zoomed = try await settledFrame(of: image)
    XCTAssertGreaterThan(zoomed.width, fit.width * 1.8, "A double tap zooms in")
    XCTAssertEqual(zoomed.midX, fit.midX, accuracy: 2, "About the tap, in the middle")
    assertSettledInside(zoomed, "Zoomed in")
    capture("media-zoom-double-tapped")

    // Thrown far past the left edge, it comes back flush with it.
    flick(dx: width * 0.8)
    let left = try await settledFrame(of: image)
    XCTAssertTrue(gallery.exists, "Panning doesn't dismiss")
    XCTAssertTrue(image.isHittable, "Still on the first page")
    XCTAssertEqual(left.minX, app.frame.minX, accuracy: 1, "Flush with the left edge: \(left)")
    assertSettledInside(left, "Thrown past the left edge")
    capture("media-zoom-left-edge")

    // Dragged far down and let go, it never dismisses and stays inside.
    drag(dy: 420)
    XCTAssertTrue(gallery.exists, "A zoomed image never dismisses")
    assertSettledInside(try await settledFrame(of: image), "Dragged down past its edge")
    drag(dy: -420)
    assertSettledInside(try await settledFrame(of: image), "Dragged up past its edge")

    // Thrown to the right edge it stops there, still on its page; the next
    // drag from the edge turns the page.
    flick(dx: -width * 0.8)
    let right = try await settledFrame(of: image)
    XCTAssertEqual(right.maxX, app.frame.maxX, accuracy: 1, "Flush with the right edge: \(right)")
    XCTAssertTrue(image.isHittable, "Reaching the edge doesn't turn the page")
    capture("media-zoom-right-edge")
    let second = app.images["Tool image 2 of 4"]
    flick(dx: -width * 0.6)
    try await waitUntil(timeout: 5) { second.isHittable }
    assertClose(try await settledFrame(of: second), fit, within: 1, "The next page opens at fit")

    // Back on the first page, it's at fit again.
    app.swipeRight()
    try await waitUntil(timeout: 5) { image.isHittable }
    assertClose(try await settledFrame(of: image), fit, within: 1, "A page left behind returns to fit")

    // In and back out.
    doubleTapCenter()
    let zoomedAgain = try await settledFrame(of: image)
    XCTAssertGreaterThan(zoomedAgain.width, fit.width * 1.8)
    doubleTapCenter()
    assertClose(try await settledFrame(of: image), fit, within: 1, "A second double tap returns to fit")
    capture("media-zoom-back-to-fit")

    // At fit, a drag down dismisses.
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
  }

  func testDraggingSentImageDownDismissesIt() async throws {
    try await startLab("markdown", launchArguments: ["-lab-pasteboard-image"])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.tap()
    let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
    XCTAssertTrue(paste.waitForExistence(timeout: 5))
    paste.tap()
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
    message.typeText("This one")
    tap(button("Send message"))
    // The first send offers notifications.
    let notNow = app.buttons["Not Now"]
    if notNow.waitForExistence(timeout: 3) { notNow.tap() }
    // Let the reply land, then scroll back up to the sent image.
    XCTAssertTrue(text(containing: "Final streamed message").waitForExistence(timeout: 30))
    try await Task.sleep(for: .seconds(1))
    let sent = app.buttons["Open attached image"]
    // Clear of the header and the composer: a SwiftUI image under the
    // header still reads as hittable. Short drags, so it can't overshoot.
    let header = app.buttons["Open sessions"]
    let composer = app.descendants(matching: .any)["session-composer"]
    for _ in 0..<12 {
      guard sent.exists else {
        transcriptList.swipeDown()
        try await Task.sleep(for: .seconds(0.5))
        continue
      }
      let frame = sent.frame
      let distance: CGFloat
      if frame.minY < header.frame.maxY {
        distance = min(250, header.frame.maxY - frame.minY + 40)
      } else if frame.maxY > composer.frame.minY {
        distance = -min(250, frame.maxY - composer.frame.minY + 40)
      } else {
        break
      }
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: .slow, thenHoldForDuration: 0.2)
      try await Task.sleep(for: .seconds(0.6))
    }
    try await waitUntilAboveComposer(sent)
    tap(sent)
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    dragDown(70, fast: false)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(gallery.exists, "A short drag must spring back")
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 3) { sent.isHittable }
  }

  func testDraggingAgentFileMediaDownDismissesIt() async throws {
    let done = app.buttons["agent-file-done"]
    try await startLab("files")
    let image = app.links["docs/drawer.png"]
    XCTAssertTrue(image.waitForExistence(timeout: 10))
    revealBelowHeader(image)

    image.tap()
    XCTAssertTrue(app.images["drawer.png"].waitForExistence(timeout: 10), "Images open zoomable, like transcript images")
    try await Task.sleep(for: .seconds(0.8))
    capture("media-dismiss-agent-image")
    dragDown(70, fast: false)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(done.exists, "A short drag must spring back")
    try await waitUntil(timeout: 3) { done.isHittable }
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !done.exists }
    try await waitUntil(timeout: 3) { image.isHittable }

    let video = app.buttons["Open drawer-demo.mp4"]
    tap(video)
    let player = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-file-player")).firstMatch
    XCTAssertTrue(player.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    capture("media-dismiss-agent-video")
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !done.exists }
    try await waitUntil(timeout: 3) { video.isHittable }

    // Documents keep the system zoom, whose swipe down dismisses too.
    tap(app.buttons["Open drawer-spec.pdf"])
    XCTAssertTrue(app.descendants(matching: .any)["agent-file-quick-look"].waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    dragDown(500, fast: true, from: CGVector(dx: 0.5, dy: 0.25))
    try await waitUntil(timeout: 5) { !done.exists }

    let codeLink = app.links["OpenCode/SessionView.swift:12"]
    XCTAssertTrue(codeLink.waitForExistence(timeout: 5))
    codeLink.tap()
    XCTAssertTrue(app.descendants(matching: .any)["agent-file-code"].waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    dragDown(500, fast: true, from: CGVector(dx: 0.5, dy: 0.25))
    try await waitUntil(timeout: 5) { !done.exists }
  }

  func testReduceMotionFadesInsteadOfFlying() async throws {
    try await startLab("tool-image", launchArguments: ["-lab-reduce-motion", "YES"])
    let preview = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(preview.waitForExistence(timeout: 8))
    tap(preview)
    let image = app.images["Tool image 1 of 1"]
    XCTAssertTrue(image.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    dragDown(70, fast: false)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(gallery.exists, "A short drag must fade back in")
    XCTAssertEqual(image.frame.minX, app.frame.minX, accuracy: 1, "Nothing scales under Reduce Motion")
    dragDown(420, fast: false)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await waitUntil(timeout: 3) { preview.isHittable }
  }

  // MARK: Transition trace

  /// One frame of the image in flight, from `-lab-media-trace`.
  private struct TraceSample {
    var frame: CGRect
    var radius: CGFloat
    var backdrop: CGFloat
    var sourceAlpha: CGFloat
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
  }

  private struct TracePhase {
    var name: String
    var source: CGRect?
    var sourceRadius: CGFloat?
    var rest: CGRect
    var page: CGRect?
    var samples: [TraceSample]
  }

  private func numbers(_ text: Substring) -> [CGFloat] {
    text.split(separator: ",").compactMap { Double($0).map { CGFloat($0) } }
  }

  private func rect(_ values: [CGFloat]) -> CGRect {
    CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
  }

  /// The latest phase named `name`.
  private func tracePhase(_ name: String) throws -> TracePhase {
    let value = app.descendants(matching: .any)["media-trace"].value as? String ?? ""
    let attachment = XCTAttachment(string: value)
    attachment.name = "media-trace"
    attachment.lifetime = .keepAlways
    add(attachment)
    let line = try XCTUnwrap(value.split(separator: "\n").last { $0.hasPrefix(name + "|") }, "No \(name) phase in the trace")
    let fields = line.split(separator: "|", omittingEmptySubsequences: false)
    XCTAssertEqual(fields.count, 5)
    let source = numbers(fields[1].dropFirst("source ".count))
    let page = numbers(fields[3].dropFirst("page ".count))
    return TracePhase(
      name: name,
      source: source.count == 5 ? rect(source) : nil,
      sourceRadius: source.count == 5 ? source[4] : nil,
      rest: rect(numbers(fields[2].dropFirst("rest ".count))),
      page: page.count == 4 ? rect(page) : nil,
      samples: fields[4].split(separator: " ").map { sample in
        let values = numbers(sample)
        return TraceSample(frame: rect(values), radius: values[4], backdrop: values[5], sourceAlpha: values[6])
      }
    )
  }

  private func assertClose(_ a: CGRect, _ b: CGRect, within tolerance: CGFloat, _ message: String, line: UInt = #line) {
    let off = max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height))
    XCTAssertLessThanOrEqual(off, tolerance, "\(message): \(a) vs \(b)", line: line)
  }

  private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
    hypot(a.x - b.x, a.y - b.y)
  }

  /// Opening a collage tile flies its image out of the tile's own frame and
  /// shape onto exactly where the page shows it, with nothing jumping on
  /// the way and the tile out of the transcript all along.
  func testOpeningFliesOutOfTheThumbnail() async throws {
    try await startLab("tool-images", launchArguments: ["-lab-media-trace"])
    // The last image: the session opens at the end, and the images stand
    // whole in full-width rows, so the first is above the screen.
    let first = app.buttons["Open tool image 4 of 4"]
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(0.5))
    if LabCompare.isRecording {
      try await markSyncPoint()
      tap(first)
      try await Task.sleep(for: .seconds(1.1))
      try await markSyncPoint()
      app.images["Tool image 4 of 4"].tap()
      try await Task.sleep(for: .seconds(1.0))
      try await markSyncPoint()
      dragDown(260, fast: false)
      try await Task.sleep(for: .seconds(1.0))
      try await markSyncEnd()
      return
    }
    // Revealing the tile can scroll the transcript. Measure it at the tap position.
    reveal(first)
    let tile = first.frame
    first.tap()
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    capture("media-open-landed")

    let open = try tracePhase("open")
    let source = try XCTUnwrap(open.source)
    assertClose(source, tile, within: 2, "The flight starts on the tile")
    XCTAssertEqual(open.sourceRadius ?? 0, 14, accuracy: 0.01, "The tile's own corner radius")
    let samples = open.samples
    XCTAssertGreaterThanOrEqual(samples.count, 8, "A flight, frame by frame")
    let first0 = try XCTUnwrap(samples.first), last = try XCTUnwrap(samples.last)
    let travel = distance(CGPoint(x: source.midX, y: source.midY), CGPoint(x: open.rest.midX, y: open.rest.midY))
    XCTAssertLessThanOrEqual(distance(first0.center, CGPoint(x: source.midX, y: source.midY)), max(travel * 0.3, 8), "No jump at the start")
    XCTAssertGreaterThanOrEqual(first0.radius, 14 * 0.5, "It leaves rounded like the tile")
    assertClose(last.frame, open.rest, within: 1, "It lands on the resting frame")
    XCTAssertLessThanOrEqual(last.radius, 0.1, "Square at full screen")
    assertClose(try XCTUnwrap(open.page), open.rest, within: 1, "The page draws the image exactly where the flight lands")
    let settledImage = app.images["Tool image 4 of 4"]
    XCTAssertTrue(settledImage.exists)
    assertClose(settledImage.frame, open.rest, within: 1, "The settled image view sits at the flight's resting frame")
    XCTAssertGreaterThanOrEqual(last.backdrop, 0.99)
    for (previous, next) in zip(samples, samples.dropFirst()) {
      XCTAssertLessThanOrEqual(distance(previous.center, next.center), max(travel * 0.45, 8), "No jump mid-flight")
      XCTAssertGreaterThanOrEqual(next.frame.width, previous.frame.width - 1, "It only grows")
      XCTAssertLessThanOrEqual(next.radius, previous.radius + 0.3, "Its corners only square up")
      XCTAssertGreaterThanOrEqual(next.backdrop, previous.backdrop - 0.02, "The dark room only fades in")
    }
    XCTAssertTrue(samples.allSatisfy { $0.sourceAlpha == 0 }, "The tile is out of the transcript while its image flies")

    // A drag rounds the image toward the tile's corners with its scale, and
    // the flight home lands exactly on the tile's frame and shape.
    dragDown(260, fast: false)
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await Task.sleep(for: .seconds(0.5))
    let drag = try tracePhase("drag")
    XCTAssertGreaterThanOrEqual(drag.samples.count, 8)
    for sample in drag.samples {
      let progress = min(max((1 - sample.frame.width / drag.rest.width) / 0.4, 0), 1)
      XCTAssertEqual(sample.radius, 14 * progress, accuracy: 0.6, "The corners round with the scale")
      XCTAssertEqual(sample.backdrop, 1 - progress, accuracy: 0.03, "The dark room lifts with the scale")
      XCTAssertEqual(sample.sourceAlpha, 0, "The tile stays out while the image is dragged")
    }
    let held = try XCTUnwrap(drag.samples.max { $0.radius < $1.radius })
    XCTAssertGreaterThan(held.radius, 14 * 0.35, "Mid-drag, it's visibly rounded: \(held)")
    XCTAssertLessThan(held.radius, 14, "Mid-drag, not yet the tile's")
    let home = try tracePhase("close")
    let landing = try XCTUnwrap(home.samples.last)
    assertClose(landing.frame, tile, within: 1.5, "It lands on the tile")
    XCTAssertEqual(landing.radius, 14, accuracy: 0.3, "In the tile's shape")
    XCTAssertLessThanOrEqual(landing.backdrop, 0.01)
    if let start = home.samples.first, let left = drag.samples.last {
      XCTAssertGreaterThanOrEqual(start.radius, left.radius - 1, "It flies home already rounded")
    }
    for (previous, next) in zip(home.samples, home.samples.dropFirst()) {
      XCTAssertGreaterThanOrEqual(next.radius, previous.radius - 0.3, "Its corners only round up on the way home")
    }
    XCTAssertGreaterThan(try app.inkFraction(in: tile.insetBy(dx: 4, dy: 4)), 0.05, "The tile is back in the transcript")
    capture("media-closed-tile-back")

    // Also test a tile near the top screen edge and closing via the Close button.
    let nearEdge = app.buttons["Open tool image 3 of 4"]
    XCTAssertTrue(nearEdge.waitForExistence(timeout: 3))
    reveal(nearEdge)
    let edgeTile = nearEdge.frame
    nearEdge.tap()
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    let edgeOpen = try tracePhase("open")
    let edgeImage = app.images["Tool image 3 of 4"]
    XCTAssertTrue(edgeImage.exists)
    assertClose(edgeImage.frame, edgeOpen.rest, within: 1, "Near-edge open lands directly on the page image frame")
    edgeImage.tap()
    try await waitUntil(timeout: 3) { self.close.isHittable }
    close.tap()
    try await waitUntil(timeout: 5) { !self.gallery.exists }
    try await Task.sleep(for: .seconds(0.5))
    let buttonClose = try tracePhase("close")
    let closeStart = try XCTUnwrap(buttonClose.samples.first)
    let closeEnd = try XCTUnwrap(buttonClose.samples.last)
    let closeTravel = distance(CGPoint(x: buttonClose.rest.midX, y: buttonClose.rest.midY), CGPoint(x: edgeTile.midX, y: edgeTile.midY))
    XCTAssertLessThanOrEqual(distance(closeStart.center, CGPoint(x: buttonClose.rest.midX, y: buttonClose.rest.midY)), max(closeTravel * 0.3, 8), "Close button flight starts at the resting frame without jumping")
    assertClose(closeEnd.frame, edgeTile, within: 1.5, "Close button flight lands on the tile")
  }

  /// A short drag rounds the corners a little; springing back squares them.
  func testCancelledDragSpringsBackSquare() async throws {
    try await startLab("tool-image", launchArguments: ["-lab-media-trace"])
    let preview = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(preview.waitForExistence(timeout: 8))
    tap(preview)
    XCTAssertTrue(gallery.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))

    dragDown(90, fast: false)
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(gallery.exists, "A short drag springs back")
    let drag = try tracePhase("drag")
    let held = try XCTUnwrap(drag.samples.max { $0.radius < $1.radius })
    XCTAssertGreaterThan(held.radius, 0.5, "Even a short drag starts rounding")
    let spring = try tracePhase("spring")
    let settled = try XCTUnwrap(spring.samples.last)
    assertClose(settled.frame, spring.rest, within: 1, "It springs back to full screen")
    XCTAssertLessThanOrEqual(settled.radius, 0.1, "Square again")
    XCTAssertGreaterThanOrEqual(settled.backdrop, 0.99)
    XCTAssertTrue(spring.samples.allSatisfy { $0.sourceAlpha == 0 })
    capture("media-spring-back")
  }
}
