import Foundation
import XCTest

extension LabCompareTests {
  /// OC-426: focusing and unfocusing the composer with the default (plain)
  /// model picker so the bottom accessory row expands and collapses smoothly
  /// with the composer instead of popping in and out.
  func testComposerExpandPlainPicker() async throws {
    try await runComposerExpandComparison()
  }

  private func runComposerExpandComparison() async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "markdown")
    _ = try await fixture(path: "/lab/models", body: ["catalog": "picker"])
    launch(arguments: ["-lab-reset-model-preferences"])
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    let title = app.buttons["session-title"]
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { title.label.hasPrefix("Session rendering lab") }
    let composer = app.descendants(matching: .any)["session-composer"]
    let message = answerField(named: "Message")
    let model = app.buttons["composer-model"]
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    try await waitUntilStill([composer])

    // Warm up the software keyboard process once before recording sync points.
    tap(message)
    XCTAssertTrue(model.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    let warmRect = composer.frame
    let root = app.coordinate(withNormalizedOffset: .zero)
    let warmStart = root.withOffset(CGVector(dx: warmRect.midX, dy: warmRect.minY + 18))
    warmStart.press(forDuration: 0.05, thenDragTo: warmStart.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.0))

    for _ in 0..<2 {
      try await markSyncPoint()
      tap(message)
      XCTAssertTrue(model.waitForExistence(timeout: 5))
      try await Task.sleep(for: .seconds(1.1))

      let rect = composer.frame
      let startPoint = root.withOffset(CGVector(dx: rect.midX, dy: rect.minY + 18))
      try await markSyncPoint()
      startPoint.press(forDuration: 0.05, thenDragTo: startPoint.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .fast, thenHoldForDuration: 0)
      try await Task.sleep(for: .seconds(1.1))
    }
    try await markSyncEnd()
  }
}
