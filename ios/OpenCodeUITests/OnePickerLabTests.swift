// test-tier: composer
import Foundation
import XCTest

/// End-to-end lab journeys for One Picker, the model picker (`t785`):
/// - Opens as one Liquid Glass shape from the composer chip (and from Session Info's Model row)
/// - Favorites + Recent up top, swipe to favorite, no top header
/// - Bottom search riding the keyboard without a jump
/// - Inline Filled Arc + level popover in place, pick resolving into chip, drag to dismiss
@MainActor
final class OnePickerLabTests: SessionLabUITestCase {
  private var titleButton: XCUIElement { app.buttons["session-title"] }
  private var modelChip: XCUIElement { app.buttons["composer-model"] }
  private var pickerList: XCUIElement { app.descendants(matching: .any)["model-list"] }
  private var grabber: XCUIElement { app.descendants(matching: .any)["model-list-grabber"] }
  private var searchField: XCUIElement { app.textFields["model-search"] }

  private func save(_ name: String) { saveScreen(name, into: "one-picker") }

  private func startSession(appearance: String, mode: String = "markdown", arguments: [String] = []) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: mode)
    _ = try await fixture(path: "/lab/models", body: ["catalog": "picker"])
    launch(arguments: interfaceStyleArguments(appearance) + ["-lab-reset-model-preferences"] + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(titleButton.waitForExistence(timeout: 3) && titleButton.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.titleButton.label.hasPrefix("Session rendering lab") }
    if !modelChip.exists {
      tap(answerField(named: "Message"))
    }
    XCTAssertTrue(modelChip.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 10) { (self.modelChip.value as? String) == "Cirrus 4, High" }
  }

  /// Full dark-mode showcase flow for video & stills:
  /// open from chip → swipe to favorite (Favorites + Recent at top) → bottom search →
  /// pick → reopen → change level inline → dismiss by drag.
  func testOnePickerDarkShowcaseFlow() async throws {
    try await startSession(appearance: "dark")
    try await Task.sleep(for: .milliseconds(500))
    save("01-composer-chip-dark")

    // 1. Open from the composer chip (keyboard was up: morphs smoothly into compact sheet without a drop).
    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    let recentCirrus = app.buttons["model-recent-opencode/cirrus-4"]
    XCTAssertTrue(recentCirrus.waitForExistence(timeout: 5))
    let basaltRow = app.buttons["model-row-opencode/basalt-pro"]
    XCTAssertTrue(basaltRow.waitForExistence(timeout: 5))
    try await waitUntilStill([pickerList, searchField])

    // Verify search is at the bottom (below rows) and there is no "Model" navigation bar.
    XCTAssertFalse(app.navigationBars["Model"].exists, "No top navigation bar header")
    XCTAssertGreaterThan(searchField.frame.minY, recentCirrus.frame.maxY, "Search field sits at the bottom")

    // 2. Swipe to favorite Basalt Pro -> Favorites section appears right at the top above Recent.
    basaltRow.swipeLeft()
    let favBasalt = app.buttons["model-favorite-opencode/basalt-pro"]
    if !favBasalt.waitForExistence(timeout: 0.8), app.buttons["Favorite"].exists {
      tap(app.buttons["Favorite"])
    }
    XCTAssertTrue(favBasalt.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(550))
    save("02-favorites-and-recents-dark")

    // 3. Tap bottom search -> keyboard rises smoothly with the search bar riding its top edge.
    let screen = app.windows.firstMatch.frame
    let searchBeforeFocusY = searchField.frame.minY
    tap(searchField)
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))
    if keyboard.frame.minY < screen.maxY - 120 {
      XCTAssertLessThan(searchField.frame.minY, searchBeforeFocusY - 100, "Bottom search rode the keyboard up")
    }
    searchField.typeText("ember")
    try await Task.sleep(for: .milliseconds(500))
    save("03-bottom-search-dark")

    // 4. Pick Ember 3 -> folds back into the composer chip and restores keyboard cleanly.
    let emberResult = app.buttons["model-row-opencode/ember-3"]
    XCTAssertTrue(emberResult.waitForExistence(timeout: 5))
    tap(emberResult)
    try await waitUntil(timeout: 5) { !self.pickerList.exists }
    try await waitUntil(timeout: 5) { (self.modelChip.value as? String)?.hasPrefix("Ember 3") == true }
    try await Task.sleep(for: .milliseconds(500))

    // 5. Reopen -> Favorites (Basalt Pro) and Recent (Ember 3, Cirrus 4) sit right at the top.
    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    let recentEmber = app.buttons["model-recent-opencode/ember-3"]
    let recentEmberLevel = app.buttons["model-recent-level-opencode/ember-3"]
    XCTAssertTrue(recentEmber.waitForExistence(timeout: 5))
    XCTAssertTrue(recentEmberLevel.exists)
    XCTAssertLessThan(favBasalt.frame.minY, recentEmber.frame.minY, "Favorites sits above Recent")
    try await waitUntilStill([recentEmberLevel])

    // 6. Change level inline via the row's native UIMenu -> stays open, updates level immediately.
    let alreadyHigh = (recentEmberLevel.value as? String) == "High"
    let targetLevelID = alreadyHigh ? "xhigh" : "high"
    let targetLevelLabel = alreadyHigh ? "Extra High" : "High"
    tap(recentEmberLevel)
    let targetStop = app.buttons["model-stack-level-\(targetLevelID)"]
    XCTAssertTrue(targetStop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))
    save("04-inline-level-popover-dark")

    tap(targetStop)
    try await waitUntil(timeout: 5) { !targetStop.exists }
    try await waitUntil(timeout: 5) { (recentEmberLevel.value as? String) == targetLevelLabel }
    XCTAssertTrue(pickerList.exists, "Changing a level in place keeps the picker open")
    try await Task.sleep(for: .milliseconds(350))

    // 7. Dismiss by dragging the top grabber downward -> folds into the chip (`Ember 3, <Level>`).
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let dragStart = origin.withOffset(CGVector(dx: screen.midX, dy: grabber.frame.midY))
    dragStart.press(
      forDuration: 0.05,
      thenDragTo: origin.withOffset(CGVector(dx: screen.midX, dy: grabber.frame.midY + 260)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    try await waitUntil(timeout: 5) { !self.pickerList.exists }
    try await waitUntil(timeout: 5) { (self.modelChip.value as? String) == "Ember 3, \(targetLevelLabel)" }
    try await Task.sleep(for: .milliseconds(500))
    save("05-picked-chip-resolved-dark")
  }

  /// Light mode, non-variant models (no level button), Session sheet Model row entry point,
  /// and Reduce Motion verification.
  func testOnePickerLightModeEntryPointsAndReduceMotion() async throws {
    try await startSession(appearance: "light")
    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    try await waitUntilStill([pickerList])
    save("06-one-picker-light")

    // Non-adjustable model (`tundra-70b`) has no level control.
    tap(searchField)
    searchField.typeText("tundra")
    let tundra = app.buttons["model-row-openrouter/tundra-70b"]
    XCTAssertTrue(tundra.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["model-row-level-openrouter/tundra-70b"].exists, "Models without variants show no level button")
    tap(tundra)
    try await waitUntil(timeout: 5) { !self.pickerList.exists }
    try await waitUntil(timeout: 5) { (self.modelChip.value as? String) == "Tundra 70B" }

    // Entry point: Session Info sheet -> Model row opens One Picker directly.
    tap(titleButton)
    let sessionSheetModel = app.buttons["session-sheet-model"]
    XCTAssertTrue(sessionSheetModel.waitForExistence(timeout: 5))
    tap(sessionSheetModel)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5), "Session sheet Model row opens One Picker")
    try await Task.sleep(for: .milliseconds(600))
    let screen = app.windows.firstMatch.frame
    let origin = app.coordinate(withNormalizedOffset: .zero)
    origin.withOffset(CGVector(dx: screen.midX, dy: grabber.frame.midY)).press(
      forDuration: 0.05,
      thenDragTo: origin.withOffset(CGVector(dx: screen.midX, dy: grabber.frame.midY + 260)),
      withVelocity: .fast,
      thenHoldForDuration: 0
    )
    try await waitUntil(timeout: 5) { !self.pickerList.exists }

    // Reduce Motion: opens and closes cleanly with cross-fade.
    try await startSession(appearance: "dark", arguments: ["-lab-reduce-motion", "YES"])
    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    tap(app.buttons["model-row-opencode/cirrus-4-mini"])
    try await waitUntil(timeout: 5) { !self.pickerList.exists }
    try await waitUntil(timeout: 5) { (self.modelChip.value as? String)?.hasPrefix("Cirrus 4 Mini") == true }
  }

  /// Round 3 polish flow (`polish-3.mp4`):
  /// keyboard up with a long transcript → open (picker takes the keyboard's place,
  /// transcript contentOffset & presentation bounds.origin.y stay 100% constant!) →
  /// inline level popover open/close → tap search (search rides keyboard up, transcript
  /// still doesn't move) → pick → close with keyboard back in place!
  func testOnePickerPolishFlow() async throws {
    try await startSession(
      appearance: "dark",
      mode: "long",
      arguments: ["-lab-glass-trace", "-lab-motion-watch", "-lab-focus-trace"]
    )
    let screen = app.windows.firstMatch.frame
    let keyboard = app.keyboards.firstMatch
    let hadSoftwareKeyboard = keyboard.exists && keyboard.frame.height > 120 && keyboard.frame.minY < screen.maxY - 120

    try await Task.sleep(for: .milliseconds(550))
    save("polish3-01-long-transcript-keyboard-up")

    // 1. Open from composer chip: keyboard slides away as One Picker grows into its place; transcript stays still!
    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    let cirrusLevel = app.buttons["model-recent-level-opencode/cirrus-4"]
    XCTAssertTrue(cirrusLevel.waitForExistence(timeout: 5))
    try await waitUntilStill([pickerList, searchField])
    if hadSoftwareKeyboard {
      try await waitUntil(timeout: 3) {
        !keyboard.exists || keyboard.frame.minY >= screen.maxY - 20
      }
    }
    XCTAssertGreaterThan(searchField.frame.maxY, screen.maxY - 120, "Search field rests near the bottom while keyboard is down")
    try await Task.sleep(for: .milliseconds(350))
    save("polish3-02-open-transcript-held")

    // 2. Tap level word -> native UIMenu morphs open out of the word; pick Medium -> morphs back into row.
    tap(cirrusLevel)
    let mediumStop = app.buttons["model-stack-level-medium"]
    XCTAssertTrue(mediumStop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))
    save("polish3-03-level-popover")

    tap(mediumStop)
    try await waitUntil(timeout: 5) { !mediumStop.exists }
    try await waitUntil(timeout: 5) { (cirrusLevel.value as? String) == "Medium" }
    try await Task.sleep(for: .milliseconds(350))

    // 3. Tap Search inside the picker -> keyboard rises, search rides it up smoothly, transcript still doesn't move!
    let searchAtRestY = searchField.frame.minY
    tap(searchField)
    if hadSoftwareKeyboard {
      try await waitUntil(timeout: 3) {
        keyboard.exists && keyboard.frame.minY < screen.maxY - 120
      }
      try await waitUntilStill([searchField])
      XCTAssertLessThan(searchField.frame.minY, searchAtRestY - 120, "Search field rode the rising keyboard up")
    }
    searchField.typeText("ember")
    try await Task.sleep(for: .milliseconds(450))
    save("polish3-04-search-transcript-still")

    // 4. Pick Ember 3 -> closes smoothly while handing keyboard straight back to the message box; transcript stays still!
    let emberRow = app.buttons["model-row-opencode/ember-3"]
    XCTAssertTrue(emberRow.waitForExistence(timeout: 5))
    tap(emberRow)
    try await waitUntil(timeout: 5) { !self.pickerList.exists }
    try await waitUntil(timeout: 5) { (self.modelChip.value as? String)?.hasPrefix("Ember 3") == true }
    if hadSoftwareKeyboard {
      XCTAssertTrue(keyboard.exists && keyboard.frame.minY < screen.maxY - 120, "Keyboard handed straight back to message box without dropping")
    }
    try await Task.sleep(for: .milliseconds(550))
    save("polish3-05-closed-keyboard-back")
    let integrityValue = (app.descendants(matching: .any)["one-picker-integrity-probe"].value as? String) ?? ""
    XCTAssertTrue(
      integrityValue.hasPrefix("ok("),
      "Live glass & label integrity monitor caught transition defect(s): \(integrityValue)"
    )

    // 5. Verify frame-by-frame motion traces:
    //    - Multi-frame open & close with zero jumps / excursions
    //    - Constant transcript presentation-layer offset (`open-outgoing` & `close-outgoing`) across every frame!
    let traceProbe = app.descendants(matching: .any)["model-sheet-trace"]
    let historyProbe = app.descendants(matching: .any)["model-sheet-trace-history"]
    XCTAssertTrue(traceProbe.waitForExistence(timeout: 3))
    try await waitUntil(timeout: 3) {
      ((traceProbe.value as? String) ?? "").contains("close:")
    }
    let summary = (traceProbe.value as? String) ?? ""
    let history = GlassMotion.history(in: (historyProbe.value as? String) ?? "")
    let openFrames = GlassMotion.frames("open", in: summary) ?? []
    let closeFrames = GlassMotion.frames("close", in: summary) ?? []
    XCTAssertGreaterThanOrEqual(openFrames.count, 8, "Open morph recorded multi-frame trajectory: \(summary)")
    XCTAssertGreaterThanOrEqual(closeFrames.count, 6, "Close morph recorded multi-frame trajectory: \(summary)")
    let worst = GlassMotion.largestStep(history)
    let excursion = GlassMotion.largestExcursion(history)
    XCTAssertLessThan(worst.step, 110, "No single-frame snap across open/close phases (worst: \(worst))")
    XCTAssertLessThan(excursion.size, 24, "No out-and-back flash across open/close phases (excursion: \(excursion))")

    let transcriptOffsets = (
      GlassMotion.shares("open-outgoing", in: summary) +
      GlassMotion.shares("close-outgoing", in: summary)
    ).map(\.share)
    XCTAssertGreaterThanOrEqual(transcriptOffsets.count, 12, "Sampled transcript offset across open, level popover, and close: \(summary)")
    let minOffset = transcriptOffsets.min() ?? 0
    let maxOffset = transcriptOffsets.max() ?? 0
    XCTAssertGreaterThan(minOffset, 200, "Long transcript was scrolled well down (\(minOffset) pt)")
    XCTAssertLessThan(maxOffset - minOffset, 1.0, "Transcript presentation offset stayed completely constant (\(minOffset)...\(maxOffset) pt)")
  }

  /// Native UIMenu Liquid Glass level menu + single-glass composer morph showcase (`glass-level-2.mp4`):
  /// open One Picker with keyboard up (one piece of glass morphs out of the composer in step with the keyboard,
  /// transcript completely still) → open native UIMenu on Cirrus 4 (system Liquid Glass morphs out of word with
  /// no blur/dim halo) → pick Medium (morphs smoothly back into word, zero "Mightium" crossfade) → open native
  /// UIMenu on Ember 3 → pick Extra High → pick Ember 3 (closes smoothly into composer with keyboard back in place),
  /// asserting `one-picker-integrity-probe` catches zero empty-glass, unbacked-content, or overlapping-label frames!
  func testOnePickerGlassLevelMenuFlow() async throws {
    try await runGlassLevelMenuJourney(extraArguments: [], stillPrefix: "glass-level-2")
  }

  private func runGlassLevelMenuJourney(extraArguments: [String], stillPrefix: String) async throws {
    try await startSession(
      appearance: "dark",
      mode: "long",
      arguments: ["-lab-glass-trace", "-lab-motion-watch", "-lab-focus-trace"] + extraArguments
    )
    let screen = app.windows.firstMatch.frame
    let keyboard = app.keyboards.firstMatch
    let hadSoftwareKeyboard = keyboard.exists && keyboard.frame.height > 120 && keyboard.frame.minY < screen.maxY - 120
    try await Task.sleep(for: .milliseconds(450))

    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    let cirrusLevel = app.buttons["model-recent-level-opencode/cirrus-4"]
    XCTAssertTrue(cirrusLevel.waitForExistence(timeout: 5))
    try await waitUntilStill([pickerList, cirrusLevel])
    try await Task.sleep(for: .milliseconds(350))

    // 1. Open native UIMenu on Cirrus 4 (High) -> capture dark still -> pick Medium.
    tap(cirrusLevel)
    let mediumStop = app.buttons["model-stack-level-medium"]
    XCTAssertTrue(mediumStop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))
    save("\(stillPrefix)-dark")

    tap(mediumStop)
    try await waitUntil(timeout: 5) { !mediumStop.exists }
    try await waitUntil(timeout: 5) { (cirrusLevel.value as? String) == "Medium" }
    try await Task.sleep(for: .milliseconds(400))

    // 2. Open native UIMenu on Ember 3 (High) -> pick Extra High -> pick Ember 3 to close back into composer.
    let emberLevel = app.buttons["model-row-level-opencode/ember-3"]
    XCTAssertTrue(emberLevel.waitForExistence(timeout: 5))
    tap(emberLevel)
    let xhighStop = app.buttons["model-stack-level-xhigh"]
    XCTAssertTrue(xhighStop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))

    tap(xhighStop)
    try await waitUntil(timeout: 5) { !xhighStop.exists }
    try await waitUntil(timeout: 5) { (emberLevel.value as? String) == "Extra High" }
    try await Task.sleep(for: .milliseconds(350))

    tap(app.buttons["model-row-opencode/ember-3"])
    try await waitUntil(timeout: 5) { !self.pickerList.exists }
    try await waitUntil(timeout: 5) { (self.modelChip.value as? String) == "Ember 3, Extra High" }
    if hadSoftwareKeyboard {
      try await waitUntil(timeout: 3) {
        keyboard.exists && keyboard.frame.minY < screen.maxY - 120
      }
    }
    try await Task.sleep(for: .milliseconds(500))

    // 3. Assert live frame-by-frame integrity monitor (`one-picker-integrity-probe`):
    //    zero empty-glass frames, zero unbacked/protruding content frames, and zero overlapping label crossfades!
    let integrityProbe = app.descendants(matching: .any)["one-picker-integrity-probe"]
    XCTAssertTrue(integrityProbe.waitForExistence(timeout: 3))
    let integrityValue = (integrityProbe.value as? String) ?? ""
    XCTAssertTrue(
      integrityValue.hasPrefix("ok("),
      "Live glass & label integrity monitor caught transition defect(s): \(integrityValue)"
    )

    // 4. Verify sheet trajectory & constant transcript presentation offset.
    let traceProbe = app.descendants(matching: .any)["model-sheet-trace"]
    let historyProbe = app.descendants(matching: .any)["model-sheet-trace-history"]
    XCTAssertTrue(traceProbe.waitForExistence(timeout: 3))
    let summary = (traceProbe.value as? String) ?? ""
    let history = GlassMotion.history(in: (historyProbe.value as? String) ?? "")
    let openFrames = GlassMotion.frames("open", in: summary) ?? []
    let closeFrames = GlassMotion.frames("close", in: summary) ?? []
    XCTAssertGreaterThanOrEqual(openFrames.count, 8, "Open morph recorded multi-frame trajectory: \(summary)")
    XCTAssertGreaterThanOrEqual(closeFrames.count, 6, "Close morph recorded multi-frame trajectory: \(summary)")
    let worst = GlassMotion.largestStep(history)
    let excursion = GlassMotion.largestExcursion(history)
    XCTAssertLessThan(worst.step, 110, "No single-frame snap across open/close phases (worst: \(worst))")
    XCTAssertLessThan(excursion.size, 24, "No out-and-back flash across open/close phases (excursion: \(excursion))")

    let transcriptOffsets = (
      GlassMotion.shares("open-outgoing", in: summary) +
      GlassMotion.shares("close-outgoing", in: summary)
    ).map(\.share)
    let minOffset = transcriptOffsets.min() ?? 0
    let maxOffset = transcriptOffsets.max() ?? 0
    XCTAssertGreaterThan(minOffset, 200)
    XCTAssertLessThan(maxOffset - minOffset, 1.0, "Transcript stayed completely still (\(minOffset)...\(maxOffset) pt)")
  }

  /// Light-mode native UIMenu Liquid Glass inline level menu verification + uncropped light still.
  func testOnePickerGlassLevelMenuLight() async throws {
    try await startSession(
      appearance: "light",
      mode: "long",
      arguments: ["-lab-glass-trace", "-lab-motion-watch"]
    )
    tap(modelChip)
    XCTAssertTrue(pickerList.waitForExistence(timeout: 5))
    let cirrusLevel = app.buttons["model-recent-level-opencode/cirrus-4"]
    XCTAssertTrue(cirrusLevel.waitForExistence(timeout: 5))
    try await waitUntilStill([pickerList, cirrusLevel])

    tap(cirrusLevel)
    let mediumStop = app.buttons["model-stack-level-medium"]
    XCTAssertTrue(mediumStop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(450))
    save("glass-level-2-light")

    tap(mediumStop)
    try await waitUntil(timeout: 5) { !mediumStop.exists }
    try await waitUntil(timeout: 5) { (cirrusLevel.value as? String) == "Medium" }

    let integrityProbe = app.descendants(matching: .any)["one-picker-integrity-probe"]
    XCTAssertTrue(integrityProbe.waitForExistence(timeout: 3))
    let integrityValue = (integrityProbe.value as? String) ?? ""
    XCTAssertTrue(integrityValue.hasPrefix("ok("), "Light-mode integrity check failed: \(integrityValue)")
  }
}
