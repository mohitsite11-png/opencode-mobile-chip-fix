import Foundation
import XCTest

@MainActor
final class SettingsAppearanceLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    for key in ["OPENCODE_LAB_STILLS_DIR", "OPENCODE_LAB_A11Y_STILLS"] {
      if let value = ProcessInfo.processInfo.environment[key] {
        environment[key] = value
      }
    }
    return environment
  }

  private func writePng(_ name: String) {
    capture(name)
    guard LabCompare.side != "before",
          let dir = ProcessInfo.processInfo.environment["OPENCODE_LAB_STILLS_DIR"],
          !dir.isEmpty else { return }
    let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
  }

  func testAppearanceSettingsUpdatesPreviewAndSessionThemeLive() async throws {
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-tuning-enabled", "NO"]
    )
    let heading = text(containing: "What I would change")
    XCTAssertTrue(heading.waitForExistence(timeout: 8))

    try await openDrawer()
    tap(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))

    let appearanceRow = app.buttons["settings-appearance"]
    XCTAssertTrue(appearanceRow.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    writePng("settings-root-with-appearance-dark")

    tap(appearanceRow)
    XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.descendants(matching: .any)["appearance-rhythm-picker"].exists)
    if LabCompare.side != "before" {
      XCTAssertFalse(text(containing: "Themes colour the transcript canvas").exists)
    }

    let themesRow = app.buttons["appearance-themes-row"]
    XCTAssertTrue(themesRow.waitForExistence(timeout: 5))
    if (themesRow.value as? String) != "System" && !themesRow.label.contains("System") {
      tap(themesRow)
      XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5))
      let systemRow = app.buttons["appearance-theme-system"]
      if systemRow.waitForExistence(timeout: 3) {
        tap(systemRow)
        try await Task.sleep(for: .milliseconds(350))
      }
      tap(app.navigationBars["Themes"].buttons.firstMatch)
      XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    }
    XCTAssertTrue(themesRow.label.contains("System") || (themesRow.value as? String) == "System")
    try await Task.sleep(for: .milliseconds(400))
    writePng("settings-appearance-system-dark")

    let lightSegment = app.segmentedControls["appearance-mode-picker"].buttons["Light"]
    let darkSegment = app.segmentedControls["appearance-mode-picker"].buttons["Dark"]
    if lightSegment.exists {
      tap(lightSegment)
      try await Task.sleep(for: .milliseconds(450))
      writePng("settings-appearance-system-light")
    }

    tap(themesRow)
    XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5))
    if LabCompare.side != "before" {
      XCTAssertFalse(text(containing: "Themes colour the transcript canvas").exists)
      XCTAssertFalse(text(containing: "Storm-blue night").exists)
    }

    let preview = app.descendants(matching: .any)["appearance-transcript-preview"]
    XCTAssertTrue(preview.waitForExistence(timeout: 5))
    XCTAssertEqual(preview.value as? String, "System")
    let initialPreviewMinY = preview.frame.minY
    try await Task.sleep(for: .milliseconds(450))
    writePng("settings-themes-system-light")

    tap(app.navigationBars["Themes"].buttons.firstMatch)
    XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    if darkSegment.exists {
      tap(darkSegment)
      try await Task.sleep(for: .milliseconds(450))
    }

    try await setLabTimeScale(1.0)
    try await Task.sleep(for: .milliseconds(200))
    try await markSyncPoint()
    tap(themesRow)
    XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5))
    XCTAssertEqual(preview.value as? String, "System")
    try await Task.sleep(for: .milliseconds(450))
    writePng("settings-themes-system-dark")

    // Scrolling the theme list keeps the pinned split preview fixed at the top.
    let githubRow = app.buttons["appearance-theme-github"]
    if githubRow.waitForExistence(timeout: 5) {
      githubRow.swipeUp()
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(preview.frame.minY, initialPreviewMinY, accuracy: 2)
      writePng("settings-themes-scrolled-pinned-dark")
      githubRow.swipeDown()
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(preview.frame.minY, initialPreviewMinY, accuracy: 2)
    }

    for (id, expectedTitle) in [
      ("appearance-theme-catppuccin", "Catppuccin"),
      ("appearance-theme-rosepine", "Rosé Pine"),
      ("appearance-theme-tokyonight", "Tokyo Night"),
    ] {
      let row = app.buttons[id]
      XCTAssertTrue(row.waitForExistence(timeout: 5))
      try await markSyncPoint()
      tap(row)
      try await waitUntil(timeout: 5) { preview.value as? String == expectedTitle }
      XCTAssertEqual(preview.frame.minY, initialPreviewMinY, accuracy: 2)
      try await Task.sleep(for: .milliseconds(450))
    }
    writePng("settings-themes-tokyonight-dark")
    try await markSyncEnd()
    try await Task.sleep(for: .milliseconds(250))

    tap(app.navigationBars["Themes"].buttons.firstMatch)
    XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    XCTAssertTrue(themesRow.label.contains("Tokyo Night") || (themesRow.value as? String) == "Tokyo Night")
    try await Task.sleep(for: .milliseconds(400))
    writePng("settings-appearance-tokyonight-dark")

    if lightSegment.exists {
      tap(lightSegment)
      try await Task.sleep(for: .milliseconds(500))
      writePng("settings-appearance-tokyonight-light")

      tap(themesRow)
      XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(450))
      writePng("settings-themes-tokyonight-light")

      tap(app.navigationBars["Themes"].buttons.firstMatch)
      XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))

      tap(app.navigationBars["Appearance"].buttons.firstMatch)
      XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
      tap(app.navigationBars["Settings"].buttons["BackButton"])
      let lightSessionRow = drawerRow("ses_approval_root")
      XCTAssertTrue(lightSessionRow.waitForExistence(timeout: 5))
      tap(lightSessionRow)
      XCTAssertTrue(heading.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(400))
      writePng("session-after-live-theme-switch-tokyonight-light")

      try await openDrawer()
      tap(app.buttons["Settings"])
      XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
      tap(appearanceRow)
      XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))

      if darkSegment.exists {
        tap(darkSegment)
        try await Task.sleep(for: .milliseconds(450))
      }
    }

    tap(app.navigationBars["Appearance"].buttons.firstMatch)
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    XCTAssertTrue(appearanceRow.label.contains("Tokyo Night") || (appearanceRow.value as? String) == "Tokyo Night")

    tap(app.navigationBars["Settings"].buttons["BackButton"])
    let row = drawerRow("ses_approval_root")
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    tap(row)
    XCTAssertTrue(heading.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    writePng("session-after-live-theme-switch-tokyonight")

    if LabCompare.side != "before",
       ProcessInfo.processInfo.environment["OPENCODE_LAB_A11Y_STILLS"] == "1" {
      try await start(
        mode: "markdown",
        expectsReview: false,
        sessionTitle: "Session rendering lab",
        launchArguments: interfaceStyleArguments("dark") + [
          "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL",
          "-tuning-enabled", "NO",
        ]
      )
      XCTAssertTrue(text(containing: "What I would change").waitForExistence(timeout: 8))
      try await openDrawer()
      tap(app.buttons["Settings"])
      XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
      tap(app.buttons["settings-appearance"])
      XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))

      let a11yThemesRow = app.buttons["appearance-themes-row"]
      XCTAssertTrue(a11yThemesRow.waitForExistence(timeout: 5))
      XCTAssertGreaterThanOrEqual(a11yThemesRow.frame.height, 44)
      try await Task.sleep(for: .milliseconds(400))
      writePng("settings-appearance-a11y3-dark")

      tap(a11yThemesRow)
      XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5))
      let a11yPreview = app.descendants(matching: .any)["appearance-transcript-preview"]
      XCTAssertTrue(a11yPreview.waitForExistence(timeout: 5))
      XCTAssertLessThan(a11yPreview.frame.maxY, app.windows.firstMatch.frame.height * 0.55)
      try await Task.sleep(for: .milliseconds(400))
      writePng("settings-themes-a11y3-dark")

      tap(app.navigationBars["Themes"].buttons.firstMatch)
      XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
      let a11yLightSegment = app.segmentedControls["appearance-mode-picker"].buttons["Light"]
      let a11yDarkSegment = app.segmentedControls["appearance-mode-picker"].buttons["Dark"]
      if a11yLightSegment.exists {
        tap(a11yLightSegment)
        try await Task.sleep(for: .milliseconds(450))
        writePng("settings-appearance-a11y3-light")

        tap(a11yThemesRow)
        XCTAssertTrue(app.navigationBars["Themes"].waitForExistence(timeout: 5))
        try await Task.sleep(for: .milliseconds(450))
        writePng("settings-themes-a11y3-light")

        tap(app.navigationBars["Themes"].buttons.firstMatch)
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
        if a11yDarkSegment.exists {
          tap(a11yDarkSegment)
          try await Task.sleep(for: .milliseconds(350))
        }
      }
    }
  }

  func testReturnKeySendsToggleAndComposerNewline() async throws {
    try await start(
      mode: "markdown",
      expectsReview: false,
      sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-tuning-enabled", "NO"]
    )
    let heading = text(containing: "What I would change")
    XCTAssertTrue(heading.waitForExistence(timeout: 8))

    try await openDrawer()
    tap(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    saveScreenshotIfRequested("settings-root-dark.png")

    let composerRow = app.buttons["settings-sessions"]
    XCTAssertTrue(composerRow.waitForExistence(timeout: 5))
    tap(composerRow)
    XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 5))

    let toggle = app.switches["settings-return-key-sends"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 5))
    XCTAssertEqual(toggle.value as? String, "0")
    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    try await waitUntil(timeout: 5) { toggle.value as? String == "1" }
    try await Task.sleep(for: .milliseconds(400))
    capture("settings-return-key-sends-dark")
    saveScreenshotIfRequested("settings-return-key-sends-dark.png")

    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    try await waitUntil(timeout: 5) { toggle.value as? String == "0" }
    try await Task.sleep(for: .milliseconds(300))
    capture("settings-return-key-sends-off-dark")
    saveScreenshotIfRequested("settings-return-key-sends-off-dark.png")

    tap(app.navigationBars["Sessions"].buttons.firstMatch)
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    tap(settingsBackButton)
    let row = drawerRow("ses_approval_root")
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    tap(row)

    let composer = app.textViews["Message"]
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    composer.tap()
    composer.typeText("First line\nSecond line")
    XCTAssertEqual(composer.value as? String, "First line\nSecond line")
    try await Task.sleep(for: .milliseconds(400))
    capture("composer-return-key-newline-dark")
    saveScreenshotIfRequested("composer-return-key-newline-dark.png")
  }

  private func saveScreenshotIfRequested(_ filename: String) {
    guard let dir = ProcessInfo.processInfo.environment["OPENCODE_CAPTURE_DIR"], !dir.isEmpty else { return }
    let url = URL(fileURLWithPath: dir).appendingPathComponent(filename)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? app.screenshot().pngRepresentation.write(to: url)
  }

  func testAllCuratedThemesRenderSessionInLightAndDark() async throws {
    guard ProcessInfo.processInfo.environment["OPENCODE_CAPTURE_THEME_GALLERY"] == "1" else {
      throw XCTSkip("Set OPENCODE_CAPTURE_THEME_GALLERY=1 to capture all 14 light/dark theme stills")
    }
    let themes = ["system", "oc-2", "tokyonight", "catppuccin", "dracula", "rosepine", "github"]
    for appearance in ["dark", "light"] {
      for theme in themes {
        try await start(
          mode: "markdown",
          expectsReview: false,
          sessionTitle: "Session rendering lab",
          launchArguments: interfaceStyleArguments(appearance) + [
            "-lab-appearance", appearance,
            "-lab-theme", theme,
            "-tuning-enabled", "NO",
          ]
        )
        let heading = text(containing: "What I would change")
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        try await Task.sleep(for: .milliseconds(500))
        capture("session-theme-\(theme)-\(appearance)")
      }
    }
  }
}
