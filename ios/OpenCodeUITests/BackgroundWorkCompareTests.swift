import XCTest

final class BackgroundWorkCompareTests: SessionLabUITestCase {
  /// Hold the one-subagent capsule to expose its interactive glass outline,
  /// then let the same glass open into its panel and close again.
  func testBackgroundWorkPanel() async throws {
    try await start(mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 0]])
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent" }
    try await waitUntilStill([capsule])
    XCTAssertGreaterThanOrEqual(capsule.frame.height, 44)
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    capsule.press(forDuration: 1.5)
    let panel = app.descendants(matching: .any)["background-work-panel"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    try await waitUntilStill([panel])
    try await Task.sleep(for: .seconds(0.8))
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
    try await waitUntil(timeout: 5) { !panel.exists }
    try await markSyncEnd()

    // Verify the rectangle outside the visible end caps also opens the panel.
    // markSyncEnd arms the next touch: don't generate extra video markers.
    guard !LabCompare.isRecording else { return }
    for point in [CGVector(dx: 0.1, dy: 0.1), CGVector(dx: 0.9, dy: 0.1),
                  CGVector(dx: 0.1, dy: 0.9), CGVector(dx: 0.9, dy: 0.9)] {
      try await waitUntilStill([capsule])
      capsule.coordinate(withNormalizedOffset: point).tap()
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await waitUntil(timeout: 5) { !panel.exists }
    }
  }
}
