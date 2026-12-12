import XCTest

extension PlusMenuLabTests {
  /// The UIKit pill's Add must attach the picks, not let the sheet's backdrop
  /// dismiss first and clear them (phone, Oct 21).
  func addTwoPhotosWithThePill() async throws {
    tap(answerField(named: "Message"))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    try await openMenu()
    tap(app.buttons["Photos"])
    XCTAssertTrue(photo(4).waitForExistence(timeout: 3))
    try await waitUntilStill([grid])
    tap(photo(1))
    tap(photo(3))
    let add = app.buttons["plus-photo-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 2))
    try await waitUntilStill([add])
    tap(add)
    XCTAssertTrue(attachment(1).waitForExistence(timeout: 5), "Add left no attachments")
  }

  /// Continuation of the interaction recording with two attachments already in
  /// the composer. A cancelled grid press must not become a third selection.
  func recordAddWithExistingAttachments(
    capture: (String) -> Void,
    settle: () async throws -> Void
  ) async throws {
    try await openMenu()
    tap(app.buttons["Photos"])
    XCTAssertTrue(photo(4).waitForExistence(timeout: 5))
    try await waitUntilStill([grid])
    try await settle()
    capture("cancel-selection")
    try await markSyncPoint()
    // A horizontal drag leaves the button without expanding the sheet.
    photo(2).press(forDuration: 0.08, thenDragTo: photo(4))
    try await settle()
    XCTAssertTrue(app.buttons["plus-photo-all-photos"].exists)
    capture("stop")
    try await Task.sleep(for: .milliseconds(300))
    photo(4).tapDrawn()
    try await settle()
    capture("add-existing")
    try await markSyncPoint()
    tap(app.buttons["plus-photo-add"])
    try await Task.sleep(for: .seconds(3 / LabCompare.configuredTimeScale))
    capture("stop")
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(attachment(2).exists)
  }

  /// Kit's Oct 23 capture: Photos and Back, twice, with no keyboard. Back's
  /// hand-off stacked the sheet's glass under the menu's (a brighter flash).
  func testComparePhotoBackToggle() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Manual comparison capture") }
    try await start(appearance: LabCompare.appearance ?? "dark")
    try await waitUntilStill([composer])
    try await openMenu()
    try await waitUntilStill([menu])
    for _ in 0..<2 {
      try await markSyncPoint()
      tap(app.buttons["Photos"])
      XCTAssertTrue(photo(2).waitForExistence(timeout: 5))
      try await waitUntilStill([grid])
      try await markSyncPoint()
      tap(app.buttons["plus-photo-back"])
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      try await waitUntilStill([menu])
    }
    try await markSyncEnd()
  }
}
