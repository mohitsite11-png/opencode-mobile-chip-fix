import XCTest

extension LabCompareTests {
  /// OC-471: a tall permission with the keyboard up, then dragged down
  /// interactively. On a smaller phone the composer used to overflow the
  /// room, carrying the subagent capsule over the header; it now stays under
  /// the header, the command giving up the room.
  func testTallPermissionWithTheKeyboard() async throws {
    try await openLabSession("permission", launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark"))
    XCTAssertTrue(requestDock.waitForExistence(timeout: 10))
    let field = app.descendants(matching: .any)["session-composer"].textViews.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    try await waitUntilStill([requestDock])
    try await Task.sleep(for: .seconds(1))

    try await markSyncPoint()
    field.tapDrawn()
    try await waitUntil(timeout: 3) { self.app.keyboards.firstMatch.exists }
    try await Task.sleep(for: .seconds(2))

    // Slowly down from the panel's caption, the composer's own swipe down
    // (timed from the one sync point, so both sides drag at the same moment).
    let caption = requestDock.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04))
    caption.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)), withVelocity: 260, thenHoldForDuration: 0.2)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }
}
