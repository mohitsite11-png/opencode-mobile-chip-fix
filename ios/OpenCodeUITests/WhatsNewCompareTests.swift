import CoreFoundation
import Foundation
import notify
import XCTest

/// What’s New opened from the drawer for `scripts/lab-compare.sh`
/// (`--test WhatsNewCompareTests/testFromTheDrawer`): the row, a feature,
/// back, another feature and its Try It. Where a build lacks a control (main
/// shows a sheet with no pages), the same touch lands somewhere harmless.
@MainActor
final class WhatsNewCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_WHATS_NEW"] = "unseen"
    return environment
  }

  private func point(_ p: CGPoint) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y))
  }

  /// Taps the element where it is, or `fallback` when this build hasn't it on screen.
  private func tapMarked(_ element: XCUIElement, fallback: CGPoint) async throws {
    let target = element.exists && element.isHittable ? CGPoint(x: element.frame.midX, y: element.frame.midY) : fallback
    try await markSyncPoint()
    point(target).tap()
  }

  func testFromTheDrawer() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    try await openDrawer()
    let row = app.buttons["drawer-whats-new"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await waitUntilStill([row, firstDrawerRow])
    try await Task.sleep(for: .seconds(1))
    let screen = app.frame

    // Open What's New from the drawer.
    try await tapMarked(row, fallback: CGPoint(x: screen.midX, y: screen.midY))
    try await Task.sleep(for: .seconds(2.5))

    // A feature.
    try await tapMarked(app.buttons["whats-new-entry-share-sheet-sends"], fallback: CGPoint(x: screen.midX, y: screen.height * 0.8))
    try await Task.sleep(for: .seconds(2.5))

    // Back: the page's back button, or above main's sheet, which closes it.
    let back = app.navigationBars.buttons.firstMatch
    try await tapMarked(back, fallback: CGPoint(x: 40, y: 82))
    try await Task.sleep(for: .seconds(2))

    // Another feature, and its Try It.
    try await tapMarked(app.buttons["whats-new-entry-model-list-and-level-meter"], fallback: CGPoint(x: screen.midX, y: screen.height * 0.45))
    try await Task.sleep(for: .seconds(2.5))
    try await tapMarked(app.buttons["whats-new-try"], fallback: CGPoint(x: screen.midX, y: screen.height * 0.45))
    try await Task.sleep(for: .seconds(3))
    try await markSyncEnd()
  }
}
