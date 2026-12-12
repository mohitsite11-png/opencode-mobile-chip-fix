import Foundation
import XCTest

/// Hide Unused Models (OC-510): Settings › Models hides a provider and a
/// model, the model list shows the rest with Show All at its foot, and Only
/// Show narrows it too. Against `scripts/session-lab.py`'s
/// picker catalog; paced for the prototype video.
@MainActor
final class HideModelsLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_EXPERIMENTS"] = "hide-models"
    return environment
  }

  private var title: XCUIElement { app.buttons["session-title"] }
  private var modelChip: XCUIElement { app.buttons["composer-model"] }
  private var pickerBar: XCUIElement { app.descendants(matching: .any)["model-list"] }

  /// A tap above the model list, on the dimmed transcript, puts it away.
  private func closePicker() {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: 120)).tap()
  }

  private func pause(_ seconds: Double = 1.2) async throws {
    try await Task.sleep(for: .seconds(seconds))
  }

  /// `fresh` forgets favorite, recent, and hidden models.
  private func start(fresh: Bool = true, arguments: [String] = []) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "markdown")
    _ = try await fixture(path: "/lab/models", body: ["catalog": "picker"])
    launch(arguments: interfaceStyleArguments("dark") + ["-tuning-enabled", "NO"]
      + (fresh ? ["-lab-reset-model-preferences"] : []) + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    if !modelChip.exists { tap(answerField(named: "Message")) }
    XCTAssertTrue(modelChip.waitForExistence(timeout: 10))
  }

  /// A Settings switch flips from its trailing edge, where the control is.
  private func flip(_ element: XCUIElement) {
    XCTAssertTrue(element.waitForExistence(timeout: 5))
    // tap-target: ok a List toggle row takes its tap on the switch at its trailing edge
    element.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
  }

  private func back(from page: String) {
    tap(app.navigationBars[page].buttons.firstMatch)
  }

  private func openSettingsPage(_ identifier: String, title: String) async throws {
    try await openDrawer()
    tapDrawerFooter(button("Settings"))
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    try await pause(0.6)
    tap(app.buttons[identifier])
    XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
    try await pause()
  }

  private func closeSettings() async throws {
    try await waitUntilStill([app.navigationBars["Settings"]])
    tap(app.buttons["BackButton"])
    try await waitUntil(timeout: 5) { !self.app.navigationBars["Settings"].exists }
    try await pause(0.6)
    // Settings closes onto the drawer: back to the session.
    let row = drawerRow("ses_approval_root")
    if row.waitForExistence(timeout: 2), row.isHittable { tap(row) }
    try await waitUntil(timeout: 5) { self.title.isHittable }
    try await pause(0.4)
    if !modelChip.exists { tap(answerField(named: "Message")) }
    XCTAssertTrue(modelChip.waitForExistence(timeout: 5))
  }

  func testHidingModelsNarrowsBothPickers() async throws {
    try await start()

    // The whole catalog.
    tap(modelChip)
    XCTAssertTrue(pickerBar.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["model-row-opencode/quill-coder-fast"].waitForExistence(timeout: 5))
    try await pause(0.8)
    pickerBar.swipeUp()
    try await pause(1.4)
    closePicker()
    try await waitUntil(timeout: 5) { !self.pickerBar.exists }

    // Settings › Models: hide OpenRouter and Meridian, and OpenCode models.
    try await openSettingsPage("settings-models", title: "Models")
    for provider in ["openrouter", "meridian"] {
      tap(app.buttons["model-visibility-provider-\(provider)"])
      flip(app.switches["model-visibility-provider-toggle"])
      try await pause(0.8)
      tap(app.navigationBars.firstMatch.buttons.firstMatch)
      try await pause(0.6)
    }
    tap(app.buttons["model-visibility-provider-opencode"])
    flip(app.switches["model-visibility-model-opencode/quill-coder-fast"])
    try await pause(0.5)
    flip(app.switches["model-visibility-model-opencode/ember-3"])
    try await pause(0.8)
    back(from: "OpenCode")
    try await pause(1.4)
    back(from: "Models")
    try await pause(0.4)
    try await closeSettings()

    // Only what's left, with Show All at the foot.
    tap(modelChip)
    XCTAssertTrue(pickerBar.waitForExistence(timeout: 5))
    let showAll = app.buttons["model-show-all"]
    if !showAll.isHittable { app.swipeUp() }
    XCTAssertTrue(showAll.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["model-row-openrouter/vendor/cirrus-4"].exists)
    XCTAssertFalse(app.buttons["model-row-opencode/ember-3"].exists)
    try await pause(1.6)
    tap(showAll)
    XCTAssertTrue(app.buttons["model-row-opencode/ember-3"].waitForExistence(timeout: 5))
    try await pause(2)
    closePicker()
    try await waitUntil(timeout: 5) { !self.pickerBar.exists }

    // Only Show.
    try await openSettingsPage("settings-models", title: "Models")
    let mode = app.segmentedControls["model-visibility-mode"]
    XCTAssertTrue(mode.waitForExistence(timeout: 5))
    tap(mode.buttons["Only Show"])
    try await pause(0.8)
    tap(app.buttons["model-visibility-provider-opencode"])
    flip(app.switches["model-visibility-model-opencode/cirrus-4"])
    try await pause(0.4)
    flip(app.switches["model-visibility-model-opencode/basalt-pro"])
    try await pause(0.8)
    back(from: "OpenCode")
    try await pause(0.6)
    back(from: "Models")
    try await pause(0.4)
    try await closeSettings()

    // The list, from the same choice.
    try await start(fresh: false)
    tap(modelChip)
    XCTAssertTrue(app.descendants(matching: .any)["model-list"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["model-row-opencode/basalt-pro"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["model-row-opencode/cirrus-4-mini"].exists)
    try await pause(1.6)
    let sheetShowAll = app.buttons["model-show-all"]
    if !sheetShowAll.isHittable { app.swipeUp() }
    tap(sheetShowAll)
    XCTAssertTrue(app.buttons["model-row-opencode/cirrus-4-mini"].waitForExistence(timeout: 5))
    try await pause(1.6)

  }
}
