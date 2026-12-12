import Foundation
import XCTest

/// Image Previews against the session lab's `images`
/// checkpoint: images in the session folder
/// preview whole, each at the shape its header gave before its pixels (a
/// header probe, even where the pixels take 10 s; a server that answers
/// nothing stands in at a guessed shape), a missing path says Not found, a
/// file outside the project is read only once tapped, and a preview flies
/// full screen.
@MainActor
final class ImagePreviewLabTests: SessionLabUITestCase {
  private var heldImages: [String] = []

  override func reset(mode: String, emitEvent: Bool = true) async throws {
    try await super.reset(mode: mode, emitEvent: emitEvent)
    if !heldImages.isEmpty {
      _ = try await fixture(path: "/lab/files", body: ["holdImages": heldImages])
    }
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    if LabCompare.isRecording { environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark" }
    return environment
  }

  private struct Reads: Decodable {
    struct Read: Decodable { var path: String; var status: Int; var range: String? }
    var fileReads: [Read]
  }

  private func reads(of name: String) async throws -> [Reads.Read] {
    try JSONDecoder().decode(Reads.self, from: await fixture(path: "/lab/state")).fileReads.filter { $0.path.hasSuffix(name) }
  }

  private func startLab(_ appearance: String?, launchArguments: [String] = []) async throws {
    try await start(mode: "images", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: (appearance.map(interfaceStyleArguments) ?? []) + launchArguments)
    XCTAssertTrue(text(containing: "The palette notes").waitForExistence(timeout: 10))
  }

  private func preview(_ name: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier == 'agent-image' AND label == %@", name)).firstMatch
  }

  private var outside: XCUIElement { app.buttons["agent-image-outside"] }
  private var notFound: XCUIElement { app.descendants(matching: .any)["agent-image-not-found"] }

  private func aspect(_ element: XCUIElement) -> CGFloat {
    element.frame.width / max(element.frame.height, 1)
  }

  private func assertPaints(_ element: XCUIElement, _ name: String, line: UInt = #line) throws {
    let ink = try app.inkFraction(in: element.frame.insetBy(dx: 6, dy: 6))
    XCTAssertGreaterThan(ink, 0.05, "\(name) paints (ink \(ink))", line: line)
  }

  /// Scrolls the transcript until `element` is fully on screen above the composer.
  private func bringOnScreen(_ element: XCUIElement) async throws {
    let composer = app.descendants(matching: .any)["session-composer"]
    for _ in 0..<10 {
      if element.exists, element.frame.minY > 110, element.frame.maxY < composer.frame.minY - 8 { break }
      let up = !element.exists || element.frame.midY < app.frame.midY
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.35 : 0.65))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: up ? 220 : -220)), withVelocity: 400, thenHoldForDuration: 0.3)
    }
    try await waitUntilStill([element])
  }

  func testPreviewsWorkWithoutAnExperimentalSwitch() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(appearance,
                         launchArguments: ["-experimental-image-previews", "NO"])
      XCTAssertTrue(preview("lab-pano.png").waitForExistence(timeout: 10),
                    "Previews ship for everyone, including phones with the obsolete switch off")
      XCTAssertTrue(outside.exists)
      XCTAssertTrue(notFound.waitForExistence(timeout: 10))
      XCTAssertEqual(notFound.value as? String, "Not found")
      let read = try await reads(of: "pixel-mood.png")
      XCTAssertTrue(read.isEmpty, "Outside files still require a tap")
      capture("images-default-\(appearance)")
    }
  }

  func testImagesPreviewWithSlowMissingAndOutsideFiles() async throws {
    heldImages = ["feedback/shots/s005-atrium.png", "feedback/shots/s007-dusk.png", "feedback/shots/s008-noon.png"]
    if LabCompare.isRecording {
      try await startLab("dark")
      let pano = preview("lab-pano.png"), phone = preview("phone-build.png")
      let dusk = preview("s007-dusk.png"), noon = preview("s008-noon.png")
      XCTAssertTrue(pano.waitForExistence(timeout: 5))
      XCTAssertTrue(phone.waitForExistence(timeout: 5))
      XCTAssertTrue(dusk.waitForExistence(timeout: 5))
      XCTAssertTrue(noon.waitForExistence(timeout: 5))
      // Let the 0.9 s spinner threshold elapse so the loading spinners appear.
      try await Task.sleep(for: .milliseconds(1200))
      try await markSyncPoint(.now)
      try await Task.sleep(for: .milliseconds(1400))
      _ = try await fixture(path: "/lab/files", body: ["releaseImages": ["feedback/shots/s007-dusk.png", "feedback/shots/s008-noon.png"]])
      try await waitUntil(timeout: 20) {
        [pano, phone, dusk, noon].allSatisfy { $0.exists && ($0.value as? String ?? "") != "Loading" }
      }
      try await Task.sleep(for: .milliseconds(1000))

      // Switch to files checkpoint and open code + markdown viewers in Dark Mode.
      _ = try await fixture(path: "/lab/select", body: ["checkpoint": "files"])
      let codeLink = app.links["OpenCode/SessionView.swift:12"]
      XCTAssertTrue(codeLink.waitForExistence(timeout: 10))
      revealBelowHeader(codeLink)
      try await Task.sleep(for: .milliseconds(400))
      codeLink.tap()
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-code"].waitForExistence(timeout: 10))
      try await Task.sleep(for: .milliseconds(1200))
      let done = app.buttons["agent-file-done"]
      done.tap()
      XCTAssertTrue(done.waitForNonExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(400))

      let mdLink = app.links["docs/voice-routing.md"]
      XCTAssertTrue(mdLink.waitForExistence(timeout: 5))
      revealBelowHeader(mdLink)
      try await Task.sleep(for: .milliseconds(300))
      mdLink.tap()
      XCTAssertTrue(app.descendants(matching: .any)["agent-file-markdown"].waitForExistence(timeout: 10))
      try await Task.sleep(for: .milliseconds(1200))
      try await markSyncEnd()
      return
    }

    for appearance in ["light", "dark"] {
      try await startLab(appearance)
      let pano = preview("lab-pano.png"), phone = preview("phone-build.png")
      let dusk = preview("s007-dusk.png"), noon = preview("s008-noon.png")

      // Early on: the trickling read already holds its own 3:2 shape without
      // pixels, and the one whose pixels take 10 s holds its own 16:9 from a
      // header probe. (The lab holds both until the test releases them below.)
      XCTAssertTrue(dusk.waitForExistence(timeout: 5), "The trickling read's header gives it a tile")
      XCTAssertEqual(dusk.value as? String, "Loading")
      XCTAssertEqual(aspect(dusk), 1.5, accuracy: 0.04, "The header's shape before the pixels")
      XCTAssertTrue(noon.waitForExistence(timeout: 5), "The probe gives the slow transfer its tile")
      XCTAssertEqual(noon.value as? String, "Loading")
      XCTAssertEqual(aspect(noon), 16.0 / 9, accuracy: 0.04, "Its own shape before its pixels")
      let probes = try await reads(of: "s008-noon.png").filter { $0.status == 206 && $0.range?.hasPrefix("bytes=0-") == true }
      XCTAssertFalse(probes.isEmpty, "A header-only range read")
      capture("images-on-\(appearance)-loading")
      // The slow reads finish now rather than on their own clocks.
      _ = try await fixture(path: "/lab/files", body: ["releaseImages": ["feedback/shots/s007-dusk.png", "feedback/shots/s008-noon.png"]])

      // Every read lands, each at its own shape, and paints.
      XCTAssertTrue(noon.waitForExistence(timeout: 20))
      try await waitUntil(timeout: 20) {
        [pano, phone, dusk, noon].allSatisfy { $0.exists && ($0.value as? String ?? "") != "Loading" }
      }
      let bentoWidth = max(pano.frame.maxX, phone.frame.maxX) - min(pano.frame.minX, phone.frame.minX)
      XCTAssertGreaterThanOrEqual(min(phone.frame.width, phone.frame.height), max(56, bentoWidth * 0.2) - 1,
                                  "The tall phone capture beside the 3:1 panorama respects minTile")
      XCTAssertEqual(aspect(dusk), 1.5, accuracy: 0.04)
      XCTAssertEqual(aspect(noon), 16.0 / 9, accuracy: 0.04, "The shape it always had")
      for (element, name) in [(pano, "The wide strip"), (phone, "The tall capture"), (dusk, "The trickled read"), (noon, "The late read")] {
        try await bringOnScreen(element)
        try assertPaints(element, name)
      }

      // A missing path says so; the PDF keeps its card.
      XCTAssertTrue(notFound.exists)
      XCTAssertEqual(notFound.label, "s002-day.png")
      XCTAssertEqual(notFound.value as? String, "Not found")
      XCTAssertTrue(app.buttons["Open drawer-spec.pdf"].exists)

      // Outside the project: nothing read until the tap.
      XCTAssertTrue(outside.exists)
      XCTAssertEqual(outside.label, "pixel-mood.png")
      let before = try await reads(of: "pixel-mood.png")
      XCTAssertTrue(before.isEmpty, "Never read on its own: \(before.map(\.path))")
      capture("images-on-\(appearance)-settled")
      try await bringOnScreen(outside)
      tap(outside)
      let mood = preview("pixel-mood.png")
      XCTAssertTrue(mood.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 5) { (mood.value as? String ?? "") != "Loading" }
      try await waitUntilStill([mood])
      try assertPaints(mood, "The tapped outside image")
      let after = try await reads(of: "pixel-mood.png")
      XCTAssertTrue((1...2).contains(after.count), "After the tap only: its header probe and its read (\(after.count))")
      XCTAssertFalse(outside.exists)
      capture("images-on-\(appearance)-outside-loaded")

      // The paragraph naming three: the middle one's server answers nothing,
      // so past the deadline the bento is decided with a guessed 4:3 for it,
      // in the order they're named; released, its pixels fill the same tile:
      // nothing in a decided bento moves.
      let night = preview("s004-night.png"), atrium = preview("s005-atrium.png"), desk = preview("s006-desk.png")
      func precedes(_ a: XCUIElement, _ b: XCUIElement) -> Bool {
        a.frame.minY < b.frame.minY - 1 || (abs(a.frame.minY - b.frame.minY) <= 1 && a.frame.minX < b.frame.minX)
      }
      try await bringOnScreen(night)
      try await waitUntil(timeout: 10) { night.exists && desk.exists && atrium.exists }
      try await waitUntilStill([night, atrium, desk])
      XCTAssertEqual(atrium.value as? String, "Loading")
      XCTAssertTrue(precedes(night, atrium) && precedes(atrium, desk), "named order: \(night.frame) \(atrium.frame) \(desk.frame)")
      let decided = [night.frame, atrium.frame, desk.frame]
      capture("images-on-\(appearance)-order-waiting")
      _ = try await fixture(path: "/lab/files", body: ["releaseImages": ["feedback/shots/s005-atrium.png"]])
      try await waitUntil(timeout: 10) { (atrium.value as? String ?? "") != "Loading" }
      try await waitUntilStill([night, atrium, desk])
      XCTAssertEqual([night.frame, atrium.frame, desk.frame], decided, "The bento keeps the frames it was decided with")
      try assertPaints(atrium, "The late image in its tile")
      capture("images-on-\(appearance)-order-released")

      // A lone image stands full width, stopping at 360 pt: the square crops gently.
      let iso = preview("lab-iso.png")
      try await bringOnScreen(iso)
      try await waitUntil(timeout: 5) { (iso.value as? String ?? "") != "Loading" }
      XCTAssertLessThanOrEqual(iso.frame.height, 361)
      XCTAssertGreaterThan(iso.frame.width, app.frame.width * 0.85)
      XCTAssertEqual(aspect(iso), 1.1, accuracy: 0.1)
      try assertPaints(iso, "The concept")
      capture("images-on-\(appearance)-first-reply")

      // A preview flies full screen and back.
      tap(iso)
      let close = app.buttons["Close"]
      let fullScreen = app.images["lab-iso.png"]
      XCTAssertTrue(fullScreen.waitForExistence(timeout: 5))
      XCTAssertFalse(close.exists, "Controls stay hidden from accessibility until revealed")
      try await Task.sleep(for: .seconds(0.8))
      capture("images-on-\(appearance)-full-screen")
      fullScreen.tap()
      try await waitUntil(timeout: 3) { close.isHittable }
      XCTAssertEqual(app.staticTexts["image-gallery-title"].label, "lab-iso.png")
      close.tap()
      try await waitUntil(timeout: 5) { !fullScreen.exists }
    }
  }

  /// A paragraph names a second image after the first has shown: the first
  /// never leaves or moves while the second's shape is fetched, and the
  /// second makes a bento of its own under it (a decided bento never
  /// reshuffles).
  func testAnImageNamedLaterJoinsBelowWithoutMovingTheFirst() async throws {
    // The roof is held for 2 s here, past the list's idle repaint (400 ms,
    // which reloads the cell), so the deadline waits longer too.
    try await start(mode: "images", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments("dark") + ["-lab-image-shape-deadline-ms", "4000"])
    XCTAssertTrue(text(containing: "The palette notes").waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/files", body: ["latencyMs": 180])
    _ = try await fixture(path: "/lab/image-reply", body: ["partial": true])
    let harbor = preview("s010-harbor.png"), roof = preview("s011-roof.png")
    XCTAssertTrue(harbor.waitForExistence(timeout: 5))
    try await waitUntilStill([harbor])
    // Its pixels too (the lab's slow reads hold the other read slots a while).
    try await waitUntil(timeout: 20) { (harbor.value as? String ?? "") != "Loading" }
    try await Task.sleep(for: .seconds(0.5))
    let harborFrame = harbor.frame
    _ = try await fixture(path: "/lab/files", body: ["latencyMs": 2000])
    _ = try await fixture(path: "/lab/image-reply", body: ["extend": true])
    var gaps: [String] = []
    var checks = 0
    let started = Date()
    // Its top-left stays covered alone or sharing a row: only its pixels are
    // read (one screenshot each), through the repaint, the roof's probe and
    // the roof joining the row.
    // It starts on the transcript's background just left of the image, which
    // `inkFraction` compares against; the image covers almost all of it, text
    // moving into its place far less.
    let region = CGRect(x: harborFrame.minX - 6, y: harborFrame.minY + 8,
                        width: harborFrame.width * 0.4, height: harborFrame.height * 0.3)
    let painted = try app.inkFraction(in: region)
    XCTAssertGreaterThan(painted, 0.7, "The region reads the image (ink \(painted))")
    while Date().timeIntervalSince(started) < 1.8 {
      let ink = try app.inkFraction(in: region)
      if ink < 0.6 { gaps.append(String(format: "%.2fs ink %.3f", Date().timeIntervalSince(started), ink)) }
      checks += 1
    }
    XCTAssertGreaterThanOrEqual(checks, 5, "Checked through the repaint")
    XCTAssertTrue(gaps.isEmpty, "The first image stayed painted while the second's shape was fetched: \(gaps)")
    XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.5, "Watched through the repaint")
    XCTAssertTrue(roof.waitForExistence(timeout: 5))
    try await waitUntilStill([harbor, roof])
    XCTAssertEqual(harbor.frame.width, harborFrame.width, accuracy: 0.5, "The first keeps its frame")
    XCTAssertEqual(harbor.frame.height, harborFrame.height, accuracy: 0.5, "The first keeps its frame")
    XCTAssertGreaterThan(roof.frame.minY, harbor.frame.maxY, "The second, named later, below it")
    capture("images-on-dark-joined")
  }

  /// Scrolls until every tile in `tiles` is on screen above the composer.
  private func bringBentoOnScreen(_ tiles: [XCUIElement]) async throws {
    let composer = app.descendants(matching: .any)["session-composer"]
    for _ in 0..<12 {
      let union = tiles.filter(\.exists).map(\.frame).reduce(CGRect.null) { $0.union($1) }
      if tiles.allSatisfy(\.exists), union.minY > 110, union.maxY < composer.frame.minY - 8 { break }
      let up = !tiles[0].exists || union.midY < app.frame.midY
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.35 : 0.65))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: up ? 160 : -160)), withVelocity: 300, thenHoldForDuration: 0.3)
    }
    try await waitUntilStill(tiles)
  }

  /// Round 3's bentos (R-72): one image full width, two side by side, three
  /// as a hero beside two stacked, four and six as a grid; each tile at its
  /// frame, none over another, every one painted; light and dark stills.
  func testBentoStills() async throws {
    for appearance in ["light", "dark"] {
      try await start(mode: "images-bento", expectsReview: false, sessionTitle: "Session rendering lab",
                      launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "Here are all 6").waitForExistence(timeout: 10))
      // From the end up: each bento brought on screen in turn.
      for count in [6, 4, 3, 2, 1] {
        let tiles = (1...count).map { preview("bento-\(count)-\($0).png") }
        try await bringBentoOnScreen(tiles)
        XCTAssertTrue(tiles.allSatisfy(\.exists), "bento of \(count)")
        try await waitUntil(timeout: 15) { tiles.allSatisfy { $0.exists && ($0.value as? String ?? "") != "Loading" } }
        try await waitUntilStill(tiles)
        let frames = tiles.map(\.frame)
        for (i, a) in frames.enumerated() {
          for b in frames[(i + 1)...] { XCTAssertFalse(a.insetBy(dx: 1, dy: 1).intersects(b), "bento of \(count): \(a) over \(b)") }
        }
        switch count {
        case 1:
          XCTAssertEqual(aspect(tiles[0]), 4.0 / 3, accuracy: 0.03, "One keeps its shape")
          XCTAssertGreaterThan(frames[0].width, app.frame.width * 0.85, "One stands full width")
        case 2:
          XCTAssertEqual(frames[0].minY, frames[1].minY, accuracy: 1, "Two side by side")
          XCTAssertEqual(frames[0].height, frames[1].height, accuracy: 1)
        case 3:
          XCTAssertGreaterThan(frames[1].minX, frames[0].maxX, "The other two beside the hero")
          XCTAssertEqual(frames[1].minY, frames[0].minY, accuracy: 1)
          XCTAssertGreaterThan(frames[2].minY, frames[1].maxY, "Stacked")
          XCTAssertEqual(frames[2].maxY, frames[0].maxY, accuracy: 1.5, "As tall as the hero")
        default:
          XCTAssertEqual(frames[0].minY, frames[1].minY, accuracy: 1, "A grid's first row")
          XCTAssertGreaterThan(frames[count - 1].minY, frames[0].maxY, "More than one row")
        }
        for (tile, n) in zip(tiles, 1...) { try assertPaints(tile, "bento \(count) tile \(n)") }
        capture("bento-\(count)-\(appearance)")
      }
    }
  }

  /// Under Reduce Motion a new bento doesn't grow: its tiles come up
  /// together at their final frames and stay there while their pixels fade in.
  func testReduceMotionLandsABentoAtItsSize() async throws {
    try await start(mode: "images-bento", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments("dark") + ["-lab-reduce-motion", "YES"])
    XCTAssertTrue(text(containing: "Here are all 6").waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(2))
    _ = try await fixture(path: "/lab/files", body: ["latencyMs": 180])
    _ = try await fixture(path: "/lab/image-reply", body: ["count": 4])
    // The new reply's names repeat the checkpoint's bento of 4 (in a new
    // folder): its tiles are the matches below its own first line.
    let lead = text(containing: "4 renders from this pass")
    XCTAssertTrue(lead.waitForExistence(timeout: 10))
    func newTile(_ n: Int) -> CGRect? {
      let top = lead.frame.minY
      return app.buttons.matching(NSPredicate(format: "identifier == 'agent-image' AND label == %@", "bento-4-\(n).png"))
        .allElementsBoundByIndex.map(\.frame).first { $0.minY > top }
    }
    func found() -> [CGRect] { (1...4).compactMap(newTile) }
    var sightings: [Int] = []
    try await waitUntil(timeout: 10) {
      let count = found().count
      if count > 0 { sightings.append(count) }
      return count == 4
    }
    XCTAssertEqual(sightings.first, 4, "The bento's tiles come up together: \(sightings)")
    func shape() -> [CGRect] {
      let frames = found()
      // Relative to the first tile: the list may still be following.
      return frames.map { $0.offsetBy(dx: -frames[0].minX, dy: -frames[0].minY).integral }
    }
    let first = shape()
    guard first.count == 4 else { return XCTFail("Lost the new bento: \(first)") }
    let started = Date()
    while Date().timeIntervalSince(started) < 1.5 {
      XCTAssertEqual(shape(), first, "The bento keeps the frames it landed at")
    }
    XCTAssertGreaterThan(first[3].minY, first[0].maxY - 1, "A grid of more than one row")
    capture("bento-reduce-motion")
  }

  /// `scripts/lab-compare.sh <round 2> <round 3> --test ImagePreviewLabTests/testCompareImageBento --slow 4`:
  /// replies naming images never seen arrive at the end of the bento lab,
  /// four on a fast link, then three on a cellular one (350 ms round trips,
  /// 250 KB/s), each opening its row while the reader follows.
  func testCompareImageBento() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await start(mode: "images-bento", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(text(containing: "Here are all 6").waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(3))
    for (latency, rate, count) in [(20, 0, 4), (350, 250_000, 3)] {
      let jump = button("Scroll to latest")
      if jump.exists, jump.isHittable {
        tap(jump)
        try await waitUntil(timeout: 5) { !jump.exists }
      }
      _ = try await fixture(path: "/lab/files", body: ["latencyMs": latency, "bytesPerSecond": rate])
      try await Task.sleep(for: .seconds(1))
      try await markSyncPoint(.now)
      _ = try await fixture(path: "/lab/image-reply", body: ["count": count])
      try await Task.sleep(for: .seconds(latency > 100 ? 6 : 4))
    }
    try await markSyncEnd()
  }

  /// `scripts/lab-compare.sh … --test ImagePreviewLabTests/testCompareImagePreviews`:
  /// the session opening with
  /// its slow reads (the noon render's pixels take 10 s at the shape its
  /// header gave), then a new reply naming images never seen on a 50 ms link,
  /// and another on a 180 ms link, each with one image on a server silent
  /// for 3 s.
  func testCompareImagePreviews() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await startLab(nil, launchArguments: ["-lab-motion-trace"])
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(11))
    for latency in [50, 180] {
      // Opening galleries can leave the reader browsing. Bring the new
      // reply's landing place on screen before recording its arrival;
      // otherwise a passing comparison can show only the older images.
      let jump = button("Scroll to latest")
      if jump.exists, jump.isHittable {
        tap(jump)
        try await waitUntil(timeout: 5) { !jump.exists }
      }
      // Put the reader at the end with their own gesture, also when an
      // opening has left the list short of it without a jump button.
      transcriptList.swipeUp(velocity: .fast)
      try await Task.sleep(for: .seconds(1))
      _ = try await fixture(path: "/lab/files", body: ["latencyMs": latency])
      // A fixture arrival has no touch to trigger an armed marker.
      try await markSyncPoint(.now)
      _ = try await fixture(path: "/lab/image-reply", body: [:])
      try await Task.sleep(for: .seconds(5))
      let endings = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "everything from this pass"))
      XCTAssertTrue(endings.allElementsBoundByIndex.last?.isHittable == true,
                    "The comparison shows the arriving reply, not an older gallery")
    }
    try await markSyncEnd()
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let marks = state?["windowMarks"] as? [[String: Any]] ?? []
    let events = marks.filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
      .flatMap { $0["e"] as? [[String: Any]] ?? [] }
      .filter { ($0["n"] as? String)?.hasPrefix("image-") == true }
    let evidence = try JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted, .sortedKeys])
    let attachment = XCTAttachment(data: evidence, uniformTypeIdentifier: "public.json")
    attachment.name = "image-dimension-read-events"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
