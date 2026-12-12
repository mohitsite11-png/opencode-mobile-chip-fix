// test-tier: settings
import Foundation
import XCTest

/// Settings › Controls & Shortcuts (App Review 2.1, “locate the widget
/// feature”): the page says there are no Home Screen widgets, lists the
/// three controls, and offers Show a Sample, which turns into End Sample
/// while the sample shows (where the simulator has Live Activities on).
@MainActor
final class ControlsAndShortcutsUITests: SessionLabUITestCase {
  func testThePageListsTheControlsAndShowsASample() async throws {
    continueAfterFailure = false
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments("dark") + ["-tuning-enabled", "NO"])
    try await openDrawer()
    tapDrawerFooter(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    let row = app.buttons["settings-controls-and-shortcuts"]
    for _ in 0..<3 where !row.isHittable { app.swipeUp() }
    tap(row)
    XCTAssertTrue(app.navigationBars["Controls & Shortcuts"].waitForExistence(timeout: 5))

    let note = app.staticTexts["controls-widget-note"]
    XCTAssertTrue(note.waitForExistence(timeout: 3))
    XCTAssertTrue(note.label.contains("no Home Screen widgets"))
    for control in ["New Session", "Open Session", "Start Call"] {
      XCTAssertTrue(app.staticTexts[control].firstMatch.exists, "\(control) is listed")
    }

    let sample = app.buttons["controls-live-activity-sample"]
    for _ in 0..<3 where !sample.isHittable { app.swipeUp() }
    XCTAssertTrue(sample.waitForExistence(timeout: 3))
    guard sample.isEnabled else {
      let footer = app.staticTexts["controls-live-activity-footer"]
      XCTAssertTrue(footer.label.contains("Live Activities are off"))
      throw XCTSkip("Live Activities are off on this simulator (simslim's widgets category)")
    }
    tap(sample)
    try await waitUntil(timeout: 5) { sample.label.contains("End Sample") }
    tap(sample)
    try await waitUntil(timeout: 5) { sample.label.contains("Show a Sample") }
  }
}
