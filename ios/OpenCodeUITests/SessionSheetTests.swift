import Foundation
import XCTest

/// The session header (title, project, context ring) and the Session sheet,
/// against `scripts/session-lab.py`.
@MainActor
final class SessionSheetTests: SessionLabUITestCase {
  private var title: XCUIElement { app.buttons["session-title"] }
  /// The "…" menu; its rim is the context gauge and its value the usage.
  private var ring: XCUIElement { app.buttons["session-menu"] }
  private var experiments: String?

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    if let experiments { environment["OPENCODE_LAB_EXPERIMENTS"] = experiments }
    return environment
  }

  private func openMenuItem(_ name: String) {
    tap(ring)
    let item = app.buttons[name]
    XCTAssertTrue(item.waitForExistence(timeout: 5), "\(name) is in the menu")
    tap(item)
  }
  private var sheet: XCUIElement { app.descendants(matching: .any)["session-sheet"] }
  /// The sheet's tiles (`pin`, `read`, `mute`, `compact`, `fork`, `export`) and its Delete row.
  private func tile(_ id: String) -> XCUIElement { app.buttons["session-sheet-\(id)"] }

  /// Selects `checkpoint`, applies fixture setup, then opens the lab session.
  private func startLab(
    _ checkpoint: String,
    appearance: String = "light",
    arguments: [String] = [],
    setup: () async throws -> Void = {}
  ) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: checkpoint)
    try await setup()
    launch(arguments: interfaceStyleArguments(appearance) + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    // A remembered session restores itself; a fresh install starts a draft.
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
  }

  private func setContext(_ percent: Int?, cost: Double? = nil) async throws {
    var body: [String: Any] = ["percent": percent as Any? ?? NSNull()]
    if let cost { body["cost"] = cost }
    _ = try await fixture(path: "/lab/context", body: body)
  }

  // MARK: Header

  func testHeaderShowsProjectAndContextRingLevels() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("markdown", appearance: appearance) { try await setContext(30) }
      XCTAssertEqual(title.label, "Session rendering lab, Session lab")
      XCTAssertTrue(ring.waitForExistence(timeout: 10))
      XCTAssertEqual(ring.value as? String, "30% used of 400,000 tokens")
      try await Task.sleep(for: .milliseconds(800))
      XCTAssertGreaterThan(try app.inkFraction(in: ring.frame), 0.05, "The gauge paints")
      capture("header-project-ring-30-\(appearance)")

      // Usage follows replies live: a step ending rereads it.
      for percent in [85, 97] {
        try await setContext(percent)
        try await waitUntil(timeout: 10) { (self.ring.value as? String)?.hasPrefix("\(percent)% used") == true }
        try await Task.sleep(for: .milliseconds(800))
        capture("header-ring-\(percent)-\(appearance)")
      }
      app.terminate()
    }
  }

  func testHeaderWithoutProjectOrUsageIsJustTheTitle() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("markdown", appearance: appearance) {
        _ = try await fixture(path: "/lab/project", body: ["global": true])
      }
      XCTAssertEqual(title.label, "Session rendering lab")
      XCTAssertEqual(ring.value as? String ?? "", "", "Unknown usage draws no gauge")
      XCTAssertTrue(button("Open sessions").exists, "The drawer button stays")
      capture("header-no-project-\(appearance)")
      app.terminate()
    }
  }

  // MARK: Sheet

  /// The header's controls sit in the scroll-edge element container. They
  /// must take their own taps under the shipped style, not let them fall
  /// through to the transcript.
  func testHeaderControlsTakeTapsInsideTheEdgeContainer() async throws {
    try await assertHeaderControlsTakeTaps()
  }

  /// iOS 26's path (the app's blur, no edge container), on any runtime.
  func testHeaderControlsTakeTapsWithTheAppBlur() async throws {
    try await assertHeaderControlsTakeTaps(arguments: ["-lab-force-app-blur"], capturing: "header-app-blur")
  }

  /// iOS 26's blur over transcript text that has scrolled under the header,
  /// in both appearances. Dark mode once lifted the black into a gray band.
  func testHeaderAppBlurOverTheTranscript() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("complete", appearance: appearance, arguments: ["-lab-force-app-blur", "-lab-header-blur-probe"])
      try await Task.sleep(for: .milliseconds(1200))
      let probe = app.descendants(matching: .any)["header-blur-probe"]
      XCTAssertTrue(probe.waitForExistence(timeout: 3), "The header blur probe is mounted")
      let value = probe.value as? String ?? ""
      XCTAssertTrue(Self.drawsBlur(value, radius: 8.0), "\(appearance): \(value)")
      XCTAssertTrue(value.contains("path=app(start=40,end=68,r=8.0)"), "\(appearance): \(value)")
      capture("header-app-blur-\(appearance)")
      let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
      center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 240)), withVelocity: .slow, thenHoldForDuration: 0.25)
      try await Task.sleep(for: .milliseconds(600))
      center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: -240)), withVelocity: .slow, thenHoldForDuration: 0.25)
      try await Task.sleep(for: .milliseconds(600))
      let afterScroll = probe.value as? String ?? ""
      XCTAssertTrue(Self.drawsBlur(afterScroll, radius: 8.0), "\(appearance) after scroll: \(afterScroll)")
      app.terminate()
    }

    // Also verify the OS-default header blur (system edge on iOS 27, app blur on iOS 26) while scrolling.
    try await startLab("complete", appearance: "dark", arguments: ["-lab-header-blur-probe"])
    try await Task.sleep(for: .milliseconds(1000))
    let probe = app.descendants(matching: .any)["header-blur-probe"]
    XCTAssertTrue(probe.waitForExistence(timeout: 3))
    let initial = probe.value as? String ?? ""
    XCTAssertTrue(Self.drawsBlur(initial, radius: 8.0), "default dark: \(initial)")
    let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
    center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .milliseconds(700))
    center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .milliseconds(700))
    let scrolled = probe.value as? String ?? ""
    XCTAssertTrue(Self.drawsBlur(scrolled, radius: 8.0), "default dark after scroll: \(scrolled)")
    capture("header-default-blur-dark")
    app.terminate()
  }

  /// Synchronized lab-compare walkthrough of all four progressive-blur surfaces:
  /// 1) transcript scrolling under the session header (`-lab-force-app-blur`),
  /// 2) drawer rows scrolling under the top and bottom drawer edges,
  /// 3) model list sticky provider header blur, and
  /// 4) thinking-level picker progressive dark band blur over the composer.
  func testProgressiveBlurTour() async throws {
    continueAfterFailure = LabCompare.isRecording
    app.terminate()
    try await reset(mode: "complete")
    _ = try await fixture(path: "/lab/models", body: ["catalog": "picker"])
    launch(arguments: interfaceStyleArguments("dark") + [
      "-lab-force-app-blur", "-lab-header-blur-probe", "-lab-scroll-trace", "-lab-reset-model-preferences",
    ])
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    for index in 1...14 {
      _ = try await fixture(path: "/api/session", body: ["location": ["directory": "/fixture/approval-playground"]])
      var patch = URLRequest(url: try XCTUnwrap(URL(string: serverURL + "/api/session/ses_lab_report_\(index)")))
      patch.httpMethod = "PATCH"
      patch.httpBody = try JSONSerialization.data(withJSONObject: ["title": "Earlier session \(index)"])
      patch.setValue("application/json", forHTTPHeaderField: "Content-Type")
      _ = try await URLSession.shared.data(for: patch)
    }
    try await Task.sleep(for: .milliseconds(700))

    // 1. Scroll the transcript under the session header.
    try await markSyncPoint()
    let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
    center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .milliseconds(700))
    capture("blur-tour-1-header-scroll-up")
    try await markSyncPoint()
    center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .milliseconds(700))
    capture("blur-tour-2-header-scroll-down")
    if let trace = transcriptList.value as? String, !trace.isEmpty {
      print("[ScrollTrace] \(trace)")
      let attachment = XCTAttachment(string: trace)
      attachment.name = "transcript-scroll-trace"
      attachment.lifetime = .keepAlways
      add(attachment)
    }

    // 2. Open the drawer and scroll rows beneath its top and bottom edges.
    try await markSyncPoint()
    try await openDrawer()
    try await Task.sleep(for: .milliseconds(600))
    let drawerDrag = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.65))
    try await markSyncPoint()
    drawerDrag.press(forDuration: 0.05, thenDragTo: drawerDrag.withOffset(CGVector(dx: 0, dy: -220)), withVelocity: .slow, thenHoldForDuration: 0.25)
    try await Task.sleep(for: .milliseconds(600))
    capture("blur-tour-3-drawer-edges")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    try await waitUntil(timeout: 10) { self.title.isHittable }
    try await Task.sleep(for: .milliseconds(500))

    // 3. Expand the composer, open the model list, and scroll a provider header under Search Models.
    let modelChip = app.buttons["composer-model"]
    if !modelChip.exists { tap(answerField(named: "Message")) }
    XCTAssertTrue(modelChip.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 10) { modelChip.value as? String == "Cirrus 4, High" }
    try await markSyncPoint()
    tap(modelChip)
    let modelList = app.descendants(matching: .any)["model-list"]
    XCTAssertTrue(modelList.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    modelList.swipeUp(velocity: .slow)
    try await Task.sleep(for: .milliseconds(700))
    capture("blur-tour-4-model-sticky-header")
    let cirrusLevel = app.buttons["model-row-level-opencode/cirrus-4"]
    if !cirrusLevel.isHittable { modelList.swipeDown(velocity: .fast) }
    try await Task.sleep(for: .milliseconds(400))

    // 4. Open the thinking-level stack over the local feathered blur and pick Low.
    try await markSyncPoint()
    tap(cirrusLevel)
    let lowStop = app.buttons["model-stack-level-low"]
    XCTAssertTrue(lowStop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    capture("blur-tour-5-level-picker")
    try await markSyncPoint()
    tap(lowStop)
    try await waitUntil(timeout: 5) { !lowStop.exists && cirrusLevel.value as? String == "Low" }
    // An inline level change leaves the model list open; choosing the row closes it.
    tap(app.buttons["model-row-opencode/cirrus-4"])
    try await waitUntil(timeout: 5) { !modelList.exists }
    XCTAssertEqual(modelChip.value as? String, "Cirrus 4, Low")
    try await Task.sleep(for: .milliseconds(600))
    try await markSyncEnd()
  }

  /// The Tuning Panel's header knobs change the blur live: every knob keeps a
  /// `variableBlur` filter on the backdrop at the radius asked for, a mode
  /// switch never leaves the header without a blur, and resetting returns
  /// the system edge (`-lab-header-blur-probe` reads the layers). The probe
  /// sees what UIKit holds, not what the render server drew: a filter edited
  /// in place read right here while the screen showed no blur, so
  /// `variableBlurAttachesANewFilterOnEveryLiveChange` pins that, and this
  /// run's recording (`scripts/lab-compare.sh --test SessionSheetTests/…`)
  /// shows the blur itself.
  func testHeaderBlurTuningKnobsChangeTheBlurLive() async throws {
    // `{}`: no overrides left from an earlier run.
    try await startLab("complete", appearance: "dark", arguments: [
      "-tuning-enabled", "YES", "-tuning-panel-dock", "bottom", "-tuning-overrides", "<7b7d>", "-lab-header-blur-probe",
    ])
    // Every step's failure is evidence.
    continueAfterFailure = true
    let probe = app.descendants(matching: .any)["header-blur-probe"]
    // lab-compare's before build predates the probe.
    let probes = probe.waitForExistence(timeout: 5)
    if !LabCompare.isRecording { XCTAssertTrue(probes, "The probe is on") }
    func read() -> String { probes ? (probe.value as? String ?? "") : "" }
    try await Task.sleep(for: .milliseconds(800))
    if probes {
      let shipped = read()
      XCTAssertTrue(shipped.contains("path=system") && shipped.contains("edge=shown"), shipped)
    }
    capture("header-tuning-0-shipped")

    // The panel's gesture, over a paragraph in the middle of the screen.
    let paragraph = try XCTUnwrap(app.staticTexts.allElementsBoundByIndex.first {
      $0.frame.height > 40 && $0.frame.midY > 200 && $0.frame.midY < 700 && $0.isHittable
    })
    paragraph.tap(withNumberOfTaps: 2, numberOfTouches: 3)
    let panel = app.descendants(matching: .any)["tuning-panel"]
    // Folded into its pill from an earlier run: unfold it.
    let pill = app.descendants(matching: .any)["tuning-pill"]
    if !panel.waitForExistence(timeout: 3), pill.exists { tap(pill) }
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))

    /// Scrolls the panel's rows (its scroll view, not the panel, which drags to dock).
    func scrollPanel(up: Bool) {
      // The tallest: the chips scroll sideways in a short one.
      guard let rows = panel.scrollViews.allElementsBoundByIndex.max(by: { $0.frame.height < $1.frame.height }) else {
        return XCTFail("The panel's rows scroll")
      }
      if up { rows.swipeUp(velocity: .slow) } else { rows.swipeDown(velocity: .slow) }
    }
    func reveal(_ element: XCUIElement) {
      for _ in 0..<5 where !element.isHittable { scrollPanel(up: true) }
      for _ in 0..<5 where !element.isHittable { scrollPanel(up: false) }
    }
    func set(_ key: String, _ position: CGFloat) async throws {
      let slider = app.sliders["tuning-slider-session.header.\(key)"]
      reveal(slider)
      try await markSyncPoint()
      slider.adjust(toNormalizedSliderPosition: position)
    }
    /// The radius the panel shows.
    func radius() -> Double {
      Double(app.staticTexts["tuning-value-session.header.blurRadius"].label) ?? -1
    }
    /// Waits for the probe to settle on a blur drawn at the panel's radius.
    func expectBlur(_ step: String) async throws {
      try await Task.sleep(for: .milliseconds(700))
      if probes {
        var last = ""
        let deadline = Date().addingTimeInterval(4)
        repeat {
          last = read()
          if Self.drawsBlur(last, radius: radius()) { break }
          try await Task.sleep(for: .milliseconds(150))
        } while Date() < deadline
        XCTAssertTrue(Self.drawsBlur(last, radius: radius()), "\(step): \(last)")
      }
      capture("header-tuning-\(step)")
    }

    for position in [0.75, 0.25, 1.0, 0.5] {
      try await set("blurRadius", position)
      try await expectBlur("1-radius-\(Int(position * 100))")
    }
    for position in [0.1, 0.9, 0.5] {
      try await set("fadeEnd", position)
      try await expectBlur("2-fadeEnd-\(Int(position * 100))")
    }
    for position in [0.0, 0.8, 0.4] {
      try await set("fadeStart", position)
      try await expectBlur("3-fadeStart-\(Int(position * 100))")
    }
    for position in [0.6, 0.0] {
      try await set("washOpacity", position)
      try await expectBlur("4-wash-\(Int(position * 100))")
    }

    // The mode is a menu of its choices, the group's first row.
    let modeMenu = app.buttons["tuning-choice-session.header.mode"]
    for (index, mode) in ["Off", "Custom Blur", "System Edge"].enumerated() {
      reveal(modeMenu)
      try await markSyncPoint()
      tap(modeMenu)
      let choice = app.buttons[mode].firstMatch
      XCTAssertTrue(choice.waitForExistence(timeout: 3), "\(mode) is in the menu")
      tap(choice)
      try await waitUntil(timeout: 3) { modeMenu.value as? String == mode }
      if mode == "Off" {
        try await Task.sleep(for: .milliseconds(700))
        if probes { XCTAssertTrue(read().contains("path=none"), "Off: \(read())") }
        capture("header-tuning-5-mode-off")
      } else {
        try await expectBlur("5-mode-\(index)")
      }
    }

    // Reset from the group's menu.
    let groupMenu = app.buttons["tuning-group-menu-session"]
    reveal(groupMenu)
    try await markSyncPoint()
    tap(groupMenu)
    let resetSession = app.buttons["Reset Session"]
    XCTAssertTrue(resetSession.waitForExistence(timeout: 3))
    tap(resetSession)
    try await Task.sleep(for: .milliseconds(800))
    if probes {
      let reset = read()
      XCTAssertTrue(reset.contains("path=system") && reset.contains("edge=shown"), "Reset restores the system edge: \(reset)")
    }
    capture("header-tuning-6-reset")

    for position in [0.8, 0.3] {
      try await set("pocketExtension", position)
      try await Task.sleep(for: .milliseconds(700))
      if probes {
        let value = read()
        XCTAssertTrue(value.contains("path=system") && value.contains("edge=shown"), "Pocket \(position): \(value)")
      }
      capture("header-tuning-7-pocket-\(Int(position * 100))")
    }
    try await markSyncEnd()
  }

  func testDiceUndoHeaderPresetsAndCopyValues() async throws {
    try await startLab("complete", appearance: "dark", arguments: [
      "-tuning-enabled", "YES", "-tuning-panel-dock", "bottom", "-tuning-overrides", "<7b7d>",
    ])
    try await Task.sleep(for: .milliseconds(800))

    let paragraph = try XCTUnwrap(app.staticTexts.allElementsBoundByIndex.first {
      $0.frame.height > 40 && $0.frame.midY > 200 && $0.frame.midY < 700 && $0.isHittable
    })
    try await markSyncPoint()
    paragraph.tap(withNumberOfTaps: 2, numberOfTouches: 3)
    let panel = app.descendants(matching: .any)["tuning-panel"]
    let pill = app.descendants(matching: .any)["tuning-pill"]
    if !panel.waitForExistence(timeout: 3), pill.exists { tap(pill) }
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    let panelTitle = app.descendants(matching: .any)["tuning-title"]
    try await waitUntil(timeout: 3) { panelTitle.label == "Session" }
    try await Task.sleep(for: .milliseconds(800))

    let headerPreset1 = app.buttons["tuning-preset-session.headerStyle-1"]
    let headerPreset4 = app.buttons["tuning-preset-session.headerStyle-4"]
    let sessionDice = app.buttons["tuning-group-dice-session"]
    if !LabCompare.isRecording {
      XCTAssertTrue(headerPreset1.waitForExistence(timeout: 3))
      XCTAssertTrue(headerPreset4.exists)
      XCTAssertTrue(app.buttons["tuning-preset-session.headerStyle-5"].exists)
      XCTAssertTrue(sessionDice.exists)
    }

    // Pick Header Style preset 4 (F · Recommended), then roll the session knobs.
    try await markSyncPoint()
    if headerPreset4.exists {
      tap(headerPreset4)
      try await waitUntil(timeout: 3) { headerPreset4.isSelected }
      try await Task.sleep(for: .milliseconds(900))
      tap(sessionDice)
      let sessionUndo = app.buttons["tuning-group-undo-session"]
      XCTAssertTrue(sessionUndo.waitForExistence(timeout: 3))
      try await Task.sleep(for: .milliseconds(1000))
    } else {
      let slider = app.sliders["tuning-slider-session.header.blurRadius"]
      if slider.waitForExistence(timeout: 3) { slider.adjust(toNormalizedSliderPosition: 0.75) }
      try await Task.sleep(for: .milliseconds(1200))
    }

    // Copy Values, then Undo the roll back to F · Recommended and reset to A · Current.
    try await markSyncPoint()
    tap(app.buttons["tuning-group-menu-session"])
    let copyValues = app.buttons["Copy Values"]
    if copyValues.waitForExistence(timeout: 2) {
      tap(copyValues)
      if !LabCompare.isRecording {
        try await waitUntil(timeout: 3) {
          let copied = panelTitle.value as? String ?? ""
          return copied.hasPrefix("# Tuning · Session (") && copied.contains("session.header.")
        }
      }
      try await Task.sleep(for: .milliseconds(600))
      let sessionUndo = app.buttons["tuning-group-undo-session"]
      XCTAssertTrue(sessionUndo.exists)
      tap(sessionUndo)
      try await waitUntil(timeout: 3) { !sessionUndo.exists && headerPreset4.isSelected }
      tap(headerPreset1)
      try await waitUntil(timeout: 3) { headerPreset1.isSelected }
    } else {
      let copySwift = app.buttons["Copy as Swift"]
      if copySwift.waitForExistence(timeout: 2) { tap(copySwift) }
      try await Task.sleep(for: .milliseconds(800))
    }

    // Open the drawer, roll the drawer's spacing, and undo back to Today.
    try await markSyncPoint()
    button("Open sessions").tapDrawn()
    try await waitUntil(timeout: 4) { panelTitle.label == "Drawer" }
    let drawerPreset1 = app.buttons["tuning-preset-drawer.spacing-1"]
    let drawerDice = app.buttons["tuning-group-dice-drawer"]
    if drawerDice.exists {
      tap(drawerDice)
      let drawerUndo = app.buttons["tuning-group-undo-drawer"]
      XCTAssertTrue(drawerUndo.waitForExistence(timeout: 3))
      try await Task.sleep(for: .milliseconds(1000))
      tap(drawerUndo)
      try await waitUntil(timeout: 3) { !drawerUndo.exists && drawerPreset1.isSelected }
    } else {
      let drawerPreset2 = app.buttons["tuning-preset-drawer.spacing-2"]
      if drawerPreset2.exists { tap(drawerPreset2) }
      try await Task.sleep(for: .milliseconds(1000))
      if drawerPreset1.exists { tap(drawerPreset1) }
    }
    try await Task.sleep(for: .milliseconds(800))
    try await markSyncEnd()
  }

  /// A probe that shows the header blurred at about `radius` points, by the
  /// app's filter or the system edge.
  private static func drawsBlur(_ probe: String, radius: Double) -> Bool {
    if probe.contains("path=system") { return probe.contains("edge=shown") }
    guard probe.contains("path=app"), probe.contains("hidden=0"), probe.contains("window=1"),
          let range = probe.range(of: #"variableBlur\(r=([0-9.]+),mask=([0-9]+),ours=1\)"#, options: .regularExpression)
    else { return false }
    let numbers = probe[range].split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Double($0) }
    guard numbers.count >= 2 else { return false }
    return abs(numbers[0] - radius) < 0.01 && numbers[1] > 0
  }

  private func assertHeaderControlsTakeTaps(arguments: [String] = [], capturing name: String? = nil) async throws {
    try await startLab("complete", arguments: arguments)
    if let name {
      try await Task.sleep(for: .milliseconds(800))
      capture(name)
    }
    // Taps where a finger lands, not at XCUI's hit point: with transcript
    // text carried up under the header, XCUI reports header controls not
    // hittable and `tap()` aims at a corner instead (devbox, Oct 19).
    try await waitUntilStill([title, ring])
    title.tapDrawn()
    XCTAssertTrue(sheet.waitForExistence(timeout: 5), "The title opens the Session sheet")
    sheet.swipeDown(velocity: .fast)
    try await waitUntil { !self.sheet.exists }

    // The "…" menu opens from anywhere in its 44 pt frame, corners included.
    for (dx, dy) in [(0.5, 0.5), (0.9, 0.1), (0.1, 0.9)] {
      ring.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)).tap()
      let info = app.buttons["Session Info"]
      XCTAssertTrue(info.waitForExistence(timeout: 3), "The menu opens from (\(dx), \(dy))")
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6)).tap()
      try await waitUntil { !info.exists }
    }

    let drawer = button("Open sessions")
    drawer.tapDrawn()
    try await waitUntil(timeout: 10) { self.firstDrawerRow.isHittable }
    XCTAssertTrue(drawerRow("ses_approval_root").waitForExistence(timeout: 5), "The drawer button opens the drawer")
  }

  func testTitleAndMenuOpenTheSessionSheet() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("complete", appearance: appearance) { try await setContext(64, cost: 1.42) }
      XCTAssertTrue(ring.waitForExistence(timeout: 10))

      tap(title)
      XCTAssertTrue(sheet.waitForExistence(timeout: 5))
      XCTAssertEqual(app.buttons["session-sheet-title"].value as? String, "Session rendering lab")
      XCTAssertTrue(app.staticTexts["/fixture/approval-playground"].exists)
      XCTAssertEqual(app.descendants(matching: .any)["session-sheet-context"].value as? String, "64% used of 400,000 tokens")
      let cost = app.descendants(matching: .any)["session-sheet-cost"]
      XCTAssertTrue(cost.exists)
      XCTAssertTrue((cost.label + " " + (cost.value as? String ?? "")).contains("$1.42"), cost.debugDescription)
      let status = app.descendants(matching: .any)["session-sheet-status"]
      XCTAssertTrue(status.exists, "The status orb leads the title")
      XCTAssertTrue(["Idle", "Working", "Needs your input"].contains(status.value as? String ?? ""), status.debugDescription)
      XCTAssertFalse(text(containing: "Updated").exists, "No status pill")
      for id in ["pin", "read", "mute", "compact", "fork", "export", "delete"] {
        XCTAssertTrue(tile(id).exists, "\(id) is offered")
      }
      for id in ["pin", "read", "mute"] {
        XCTAssertEqual(tile(id).value as? String, "Off")
      }
      XCTAssertEqual(tile("pin").label, "Pin")
      XCTAssertEqual(tile("read").label, "Unread")
      XCTAssertEqual(tile("mute").label, "Mute")
      try await Task.sleep(for: .milliseconds(500))
      capture("session-sheet-medium-\(appearance)")

      // A toggle keeps its name and carries its state as a value.
      for id in ["pin", "read", "mute"] {
        tap(tile(id))
        try await waitUntil(timeout: 3) { self.tile(id).value as? String == "On" }
      }
      XCTAssertEqual(tile("pin").label, "Pin")
      XCTAssertEqual(tile("mute").label, "Mute")
      try await Task.sleep(for: .milliseconds(600))
      capture("session-sheet-medium-on-\(appearance)")
      for id in ["pin", "read", "mute"] {
        tap(tile(id))
        try await waitUntil(timeout: 3) { self.tile(id).value as? String == "Off" }
      }

      app.swipeUp()
      try await Task.sleep(for: .milliseconds(800))
      capture("session-sheet-large-\(appearance)")
      sheet.swipeDown(velocity: .fast)
      app.swipeDown(velocity: .fast)
      try await waitUntil { !self.sheet.exists }

      tap(ring)
      let info = app.buttons["Session Info"]
      XCTAssertTrue(info.waitForExistence(timeout: 5), "Session Info is in the menu")
      try await Task.sleep(for: .milliseconds(500))
      capture("session-menu-\(appearance)")
      tap(info)
      XCTAssertTrue(sheet.waitForExistence(timeout: 5))
      app.terminate()
    }
  }

  func testSessionSheetContextAndCostRollAcrossCarries() async throws {
    for reduceMotion in [false, true] {
      let args = reduceMotion ? ["-lab-reduce-motion", "YES"] : []
      try await startLab("complete", appearance: "dark", arguments: args) {
        try await setContext(38, cost: 0.18)
      }
      tap(title)
      XCTAssertTrue(sheet.waitForExistence(timeout: 5))
      let context = app.descendants(matching: .any)["session-sheet-context"]
      let cost = app.descendants(matching: .any)["session-sheet-cost"]
      XCTAssertEqual(context.value as? String, "38% used of 400,000 tokens")
      XCTAssertTrue((cost.label + " " + (cost.value as? String ?? "")).contains("$0.18"))

      for (pct, usd) in [(99, 0.99), (100, 1.04), (19, 1.42)] {
        try await setContext(pct, cost: usd)
        try await waitUntil(timeout: 8) {
          (context.value as? String) == "\(pct)% used of 400,000 tokens"
        }
        let formattedCost = String(format: "$%.2f", usd)
        try await waitUntil(timeout: 8) {
          (cost.label + " " + (cost.value as? String ?? "")).contains(formattedCost)
        }
      }
      try await Task.sleep(for: .milliseconds(500))
      capture("session-sheet-rolling-\(reduceMotion ? "reduce-motion" : "motion")")
      app.terminate()
    }
  }

  /// At accessibility sizes the tiles wrap into rows instead of shrinking.
  func testSheetTilesWrapAtAccessibilitySizes() async throws {
    try await startLab("complete", arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]) {
      try await setContext(64, cost: 1.42)
    }
    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    XCTAssertTrue(tile("compact").waitForExistence(timeout: 5))
    XCTAssertGreaterThan(tile("compact").frame.minY, tile("pin").frame.maxY - 1, "Compact wraps below Pin")
    try await Task.sleep(for: .milliseconds(600))
    capture("session-sheet-accessibility-size-medium")
    app.swipeUp()
    try await Task.sleep(for: .milliseconds(800))
    capture("session-sheet-accessibility-size-large")
  }

  func testRenameModelPinAndReadFromTheSheet() async throws {
    try await startLab("markdown")
    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))

    tap(app.buttons["session-sheet-title"])
    let field = app.alerts["Rename Session"].textFields.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    XCTAssertEqual(field.value as? String, "Session rendering lab")
    capture("session-sheet-rename")
    tap(field.buttons["Clear text"])
    try await waitUntil(timeout: 3) { (field.value as? String) != "Session rendering lab" }
    field.typeText("Sheet review")
    tap(app.alerts["Rename Session"].buttons["Rename"])
    try await waitUntil(timeout: 5) { (self.app.buttons["session-sheet-title"].value as? String) == "Sheet review" }
    try await waitUntil(timeout: 5) { self.title.label.hasPrefix("Sheet review") }
    let renames = try await unwrapLabState()["sheetActions"] as? [[String: Any]]
    XCTAssertEqual(renames?.last?["title"] as? String, "Sheet review")

    tap(tile("pin"))
    try await waitUntil(timeout: 3) { self.tile("pin").value as? String == "On" }
    tap(tile("read"))
    try await waitUntil(timeout: 3) { self.tile("read").value as? String == "On" }
    tap(tile("read"))
    try await waitUntil(timeout: 3) { self.tile("read").value as? String == "Off" }
    tap(tile("pin"))
    try await waitUntil(timeout: 3) { self.tile("pin").value as? String == "Off" }

    // Model swaps the sheet for the model list.
    tap(app.buttons["session-sheet-model"])
    let list = app.descendants(matching: .any)["model-list"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    XCTAssertFalse(sheet.exists)
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: 120)).tap()
    try await waitUntil(timeout: 5) { !list.exists }
  }

  func testCompactShowsProgressAndClearsTheRing() async throws {
    try await startLab("markdown") { try await setContext(97) }
    try await waitUntil(timeout: 10) { (self.ring.value as? String)?.hasPrefix("97%") == true }
    openMenuItem("Compact")
    XCTAssertTrue(app.descendants(matching: .any)["Compaction queued"].waitForExistence(timeout: 5))
    capture("compact-queued")
    let rules = app.descendants(matching: .any).matching(identifier: "transcript-compaction")
    try await waitUntil(timeout: 5) { rules.matching(NSPredicate(format: "label == %@", "Compacting context")).count > 0 }
    try await waitUntil(timeout: 10) { rules.matching(NSPredicate(format: "label BEGINSWITH %@", "Context compacted")).count > 0 }
    try await waitUntil(timeout: 10) { (self.ring.value as? String ?? "").isEmpty }
    capture("compact-completed")
  }

  func testHeaderMenuActsWithoutTheSheet() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("complete", appearance: appearance) { try await setContext(64) }
      tap(ring)
      for item in ["Pin", "Rename", "Copy Session ID", "Mark as Unread", "Compact", "Fork", "Export", "Session Info", "Delete Session"] {
        XCTAssertTrue(app.buttons[item].waitForExistence(timeout: 5), "\(item) is in the menu")
      }
      try await Task.sleep(for: .milliseconds(600))
      capture("header-menu-\(appearance)")
      tap(app.buttons["Rename"])
      let field = app.textFields["Title"]
      XCTAssertTrue(field.waitForExistence(timeout: 5), "Rename prompts from the header")
      XCTAssertTrue(app.buttons["Auto Rename"].exists, "The prompt offers a generated title")
      XCTAssertFalse(sheet.exists)
      capture("rename-prompt-\(appearance)")
      tap(app.buttons["Cancel"])
      app.terminate()
    }
  }

  /// Auto Rename: the header title breathes while the server writes a title
  /// (the lab takes 2 s), then the new title replaces it.
  func testAutoRenameBreathesThenShowsTheNewTitle() async throws {
    for appearance in ["dark", "light"] {
      try await startLab("complete", appearance: appearance)
      openMenuItem("Rename")
      let auto = app.buttons["Auto Rename"]
      XCTAssertTrue(auto.waitForExistence(timeout: 5))
      tap(auto)
      try await Task.sleep(for: .milliseconds(900))
      XCTAssertEqual(title.label.hasPrefix("Session rendering lab"), true, "The old title stays while renaming")
      capture("auto-rename-breathing-\(appearance)")
      try await waitUntil(timeout: 6) { self.title.label.hasPrefix("Fix the flaky upload test") }
      try await Task.sleep(for: .milliseconds(150))
      capture("auto-rename-swap-\(appearance)")
      try await Task.sleep(for: .milliseconds(700))
      capture("auto-rename-done-\(appearance)")
      app.terminate()
    }
  }

  func testFinishedReplyOffersCopy() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("complete", appearance: appearance)
      let copy = app.buttons["reply-copy"].firstMatch
      for _ in 0..<4 where !copy.exists { app.swipeUp() }
      XCTAssertTrue(copy.waitForExistence(timeout: 5))
      XCTAssertEqual(copy.label, "Copy reply")
      capture("reply-copy-\(appearance)")
      tap(copy)
      try await waitUntil(timeout: 3) { copy.label == "Copied" }
      try await waitUntil(timeout: 4) { copy.label == "Copy reply" }
      app.terminate()
    }
  }

  /// Copying swaps the glyph in place: the row and the transcript stay put
  /// through the checkmark and its return.
  func testCopyingAReplyKeepsTheTranscriptStill() async throws {
    try await startLab("complete")
    let copy = app.buttons["reply-copy"].firstMatch
    for _ in 0..<4 where !copy.exists { app.swipeUp() }
    XCTAssertTrue(copy.waitForExistence(timeout: 5))
    let reply = text(containing: "No project files were changed").firstMatch
    XCTAssertTrue(reply.exists)
    var settled = copy.frame
    try await waitUntil(timeout: 5) {
      let frame = copy.frame
      defer { settled = frame }
      return frame == settled
    }
    let row = copy.frame
    let anchor = reply.frame
    tap(copy)
    var sawCopied = false
    let start = Date()
    while Date().timeIntervalSince(start) < 3 {
      let label = copy.label
      if label == "Copied" { sawCopied = true }
      let frame = copy.frame
      XCTAssertEqual(frame.minY, row.minY, accuracy: 0.5, "\(label): the transcript doesn't move")
      XCTAssertEqual(frame.height, row.height, accuracy: 0.5, "\(label): the row keeps its height")
      XCTAssertEqual(reply.frame.minY, anchor.minY, accuracy: 0.5, "\(label): the reply above stays put")
      if sawCopied, label == "Copy reply" { break }
    }
    XCTAssertTrue(sawCopied, "The checkmark showed")
    XCTAssertEqual(copy.label, "Copy reply", "The copy glyph came back")
    XCTAssertEqual(copy.frame.minY, row.minY, accuracy: 0.5)
    XCTAssertEqual(copy.frame.height, row.height, accuracy: 0.5)
  }

  func testExportPresentsTheShareSheet() async throws {
    try await startLab("complete")
    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    tap(button("Export"))
    tap(button("Markdown"))
    let share = app.otherElements["ActivityListView"]
    try await waitUntil(timeout: 10) { share.exists || self.app.navigationBars["UIActivityContentView"].exists }
    XCTAssertTrue(text(containing: "Session rendering lab").waitForExistence(timeout: 5), "Shares the titled file")
    capture("export-share-sheet")
    let exports = try await unwrapLabState()["sheetActions"] as? [[String: Any]]
    XCTAssertEqual(exports?.last?["action"] as? String, "export")
    let close = app.buttons["Close"]
    if close.waitForExistence(timeout: 3) { close.tap() } else { app.swipeDown(velocity: .fast) }
    try await waitUntil(timeout: 5) { !share.exists }
    XCTAssertTrue(sheet.exists, "Closing the share sheet returns to the Session sheet")
  }

  func testForkOpensTheCopyAndDeleteRemovesIt() async throws {
    try await startLab("complete")
    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    tap(button("Fork"))
    try await waitUntil(timeout: 10) { self.title.exists && self.title.label.hasPrefix("Session rendering lab (fork)") }
    XCTAssertFalse(sheet.exists)
    XCTAssertTrue(text(containing: "Ready to review").waitForExistence(timeout: 10), "The copy has the history")
    capture("fork-opened")

    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    tap(button("Delete Session"))
    let confirm = app.buttons["Delete"]
    XCTAssertTrue(confirm.waitForExistence(timeout: 5))
    capture("delete-confirmation")
    tap(confirm)
    // Deleting the open session leaves a draft, which has no title.
    XCTAssertTrue(title.waitForNonExistence(timeout: 10))
    let actions = try await unwrapLabState()["sheetActions"] as? [[String: Any]]
    XCTAssertEqual(actions?.compactMap { $0["action"] as? String }, ["fork", "delete"])
  }

  func testSubagentHeaderKeepsBackButtonAndOffersNoListActions() async throws {
    try await startLab("subagent") { try await setContext(40) }
    let used = button("Used 1 tool")
    XCTAssertTrue(used.waitForExistence(timeout: 10))
    tap(used)
    let task = app.buttons["subagent-task"]
    XCTAssertTrue(task.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { task.isEnabled }
    tap(task)
    let back = app.buttons["subagent-back"]
    XCTAssertTrue(back.waitForExistence(timeout: 10))
    XCTAssertTrue(title.label.hasPrefix("UI checks"))
    capture("header-subagent")
    tap(title)
    XCTAssertTrue(sheet.waitForExistence(timeout: 5))
    XCTAssertTrue(tile("compact").exists)
    XCTAssertTrue(tile("fork").exists)
    XCTAssertTrue(tile("export").exists)
    XCTAssertFalse(tile("pin").exists, "Subagents aren't list rows")
    XCTAssertFalse(tile("read").exists)
    XCTAssertFalse(tile("mute").exists)
    XCTAssertFalse(tile("delete").exists)
  }
}
