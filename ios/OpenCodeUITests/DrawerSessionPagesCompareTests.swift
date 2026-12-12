import XCTest

/// The drawer's older sessions for `scripts/lab-compare.sh` (p244), unchanged
/// on both builds: a search for sessions past the first page, then the list
/// scrolled to its end while the next page is read slowly.
@MainActor
final class DrawerSessionPagesCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  func testSearchAndOlderPages() async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "intro")
    _ = try await fixture(path: "/lab/session-history", body: ["count": 120])
    launch(arguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    try await openDrawer(timeout: 20)
    try await Task.sleep(for: .seconds(1.5))

    // "Pairing codes 1" is on the first page; 10, 11 and 12 are far older.
    try await markSyncPoint(.now)
    let field = drawerSearchField()
    field.typeText("Pairing codes 1")
    try await Task.sleep(for: .seconds(2))
    keepStill("p244-search")
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1))

    tap(app.buttons["drawer-search-cancel"])
    try await Task.sleep(for: .seconds(1.5))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 4000])
    let list = app.collectionViews["drawer-list"]
    try await markSyncPoint(.now)
    for _ in 0..<6 { list.swipeUp(velocity: .fast) }
    try await Task.sleep(for: .seconds(1.5))
    keepStill("p244-older-pages")
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(4))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await markSyncEnd()
  }

  /// A still in the result bundle, uncropped.
  private func keepStill(_ name: String) {
    let still = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    still.name = name
    still.lifetime = .keepAlways
    add(still)
  }
}
