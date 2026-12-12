import XCTest

/// The title over the transcript, against `scripts/gauntlet-fixture.py`: a
/// link scrolled under it loses the accessibility hit test to it, as touches
/// there already reach the title (`TranscriptCollectionView`, OC-471).
@MainActor
final class TitleHitTestTests: GauntletUITestCase {
  override var serverURL: String {
    let environment = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }

  private var title: XCUIElement { app.descendants(matching: .any)["session-title"] }

  /// A transcript link scrolled exactly under a Catch Up card's title loses
  /// the accessibility hit test to it, as touches there already reach the
  /// title (`TranscriptCollectionView`); clear of the header, on the card
  /// and in the session, it takes it again. The first session's history
  /// repeats the link, so one can be scrolled down under the title from
  /// above (a short session rests at its end, with its link below the title).
  func testTitleWinsTheAccessibilityHitTestOverALinkScrolledUnderIt() async throws {
    try await connectDrawer()
    try await act("ask", ["sessionID": id(1)])
    let row = app.buttons["drawer-catch-up"]
    try await waitUntil(timeout: 5) { (row.value as? String)?.contains("session") == true }
    row.tap()
    XCTAssertTrue(app.staticTexts["catch-up-remaining"].waitForExistence(timeout: 5))
    let link = try await restLinkUnderTitle()
    XCTAssertTrue(title.isHittable, "The card's title wins over the link under it")
    XCTAssertFalse(link.isHittable, "The link under the title gives way")

    // Scrolled clear of the title, the link takes it again.
    let list = transcriptList.frame
    let grab = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: list.midX, dy: title.frame.maxY + 40))
    grab.press(forDuration: 0.1, thenDragTo: grab.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.6)
    try await waitUntilStill([transcriptList.links.matching(identifier: Self.proseLink).firstMatch])
    let clear = try XCTUnwrap(linkBelowTitle(), "A file link clear of the title")
    XCTAssertTrue(clear.isHittable, "Clear of the title, the link takes the hit test")

    tap(title)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 5))
    try await waitUntilStill([title, transcriptList])
    // In the session, under the status bar and header: the title wins, and
    // the link resting below them still takes the hit test.
    XCTAssertTrue(title.isHittable)
    let sessionLink = try XCTUnwrap(linkBelowTitle(), "A file link below the header")
    XCTAssertTrue(sessionLink.isHittable, "Below the header, the link takes the hit test")
  }

  /// With the transcript's history scrolled under the header, its rows give
  /// the header's drawer button the hit test, and once the drawer opens the
  /// controls at its foot take it (keys down: nothing reported over them).
  func testDrawerFooterIsHittableWithTheTranscriptUnderTheHeader() async throws {
    try await connectDrawer()
    tap(drawerRow(id(1)))
    let drawer = button("Open sessions")
    try await waitUntil(timeout: 5) { drawer.exists && self.app.frame.contains(drawer.frame) && !self.firstDrawerRow.isHittable }
    try await waitUntilStill([title, transcriptList])
    let list = transcriptList.frame
    XCTAssertLessThan(list.minY, drawer.frame.minY, "The transcript runs under the header")
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    XCTAssertTrue(drawer.isHittable, "The drawer button wins over the rows under it")

    try await openDrawer()
    XCTAssertTrue(button("Settings").isHittable, "Settings at the drawer's foot takes the hit test")
    XCTAssertTrue(app.buttons["New Session"].firstMatch.isHittable)
    tap(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
  }

  private static let proseLink = "opencode-file://open?path=SessionView.swift"

  /// The topmost copy of the link wholly below the title, inside the list.
  private func linkBelowTitle() -> XCUIElement? {
    let list = transcriptList.frame, below = title.frame.maxY
    return transcriptList.links.matching(identifier: Self.proseLink).allElementsBoundByIndex
      .filter { $0.frame.minY > below && list.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
      .min { $0.frame.minY < $1.frame.minY }
  }

  /// Drags the transcript until the prose's file link rests centred under
  /// the title (the drag holds still before lifting, so nothing coasts).
  private func restLinkUnderTitle() async throws -> XCUIElement {
    let links = transcriptList.links.matching(identifier: Self.proseLink)
    XCTAssertTrue(links.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([title, transcriptList])
    // The copy inside the list's frame nearest the title (the prose repeats,
    // and the list clips copies scrolled past its top).
    func nearest() -> XCUIElement? {
      let list = transcriptList.frame
      return links.allElementsBoundByIndex
        .filter { list.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        .min { abs($0.frame.midY - title.frame.midY) < abs($1.frame.midY - title.frame.midY) }
    }
    // Within 10 pt of the 44 pt title's centre, the link's hit point is well
    // inside it; a short drag loses a few points to touch slop, so asking
    // for an exact rest never converges.
    for _ in 0..<6 {
      if let link = nearest(), abs(title.frame.midY - link.frame.midY) < 10 { break }
      // The card rests at the transcript's end, so the copy to bring under
      // the title comes from above it (listed even past the list's top);
      // with none yet, scroll back through the history to find one.
      let candidate = links.allElementsBoundByIndex
        .filter { $0.frame.midY < title.frame.midY + 40 }
        .max { $0.frame.midY < $1.frame.midY }
      let delta = candidate.map { min(title.frame.midY - $0.frame.midY, 400) } ?? 300
      // Clear of the header and the composer, so the drag lands on the list.
      let list = transcriptList.frame
      let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: list.midX, dy: title.frame.maxY + 30))
      start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta)), withVelocity: .slow, thenHoldForDuration: 0.6)
      try await waitUntilStill([links.firstMatch])
    }
    capture("link-under-title")
    let link = try XCTUnwrap(nearest(), "A file link on screen")
    XCTAssertLessThan(abs(title.frame.midY - link.frame.midY), 10, "The link rests under the title")
    XCTAssertTrue(title.frame.intersects(link.frame))
    return link
  }
}
