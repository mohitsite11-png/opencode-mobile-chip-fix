import Foundation
import XCTest

/// Inline tool groups and answered questions against the session lab's
/// `inline-rows` checkpoints: Used N groups and answered questions open onto
/// the code band in place, and nothing vanishes or jumps.
@MainActor
final class InlineRowsLabTests: SessionLabUITestCase {
  private var question: XCUIElement { app.buttons["transcript-question"] }
  private var lastReply: XCUIElement { text(containing: "I’ll look at that next") }
  private var band: XCUIElement { app.descendants(matching: .any)["inline-band"] }

  private func startLab(
    _ appearance: String, checkpoint: String = "inline-rows",
    waitFor last: String = "I’ll look at that next", arguments: [String] = []
  ) async throws {
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments(appearance) + arguments)
    let end = text(containing: last)
    XCTAssertTrue(end.waitForExistence(timeout: 10))
    try await waitUntilStill([end], timeout: 10)
  }

  func testInlineRowsOpenOntoTheBandInPlace() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(appearance)
      let group = button("Used 12 tools")
      let failed = button("Used 3 tools")
      XCTAssertTrue(group.exists)
      XCTAssertEqual(group.label, "Used 12 tools")
      XCTAssertEqual(failed.label, "Used 3 tools, 1 failed")
      XCTAssertEqual(question.label, "Reply to Maya, Send it")
      XCTAssertFalse(band.exists)
      capture("on-\(appearance)-collapsed")

      // The question: the draft without its stray "?", then the options as
      // offered, yours chosen.
      try await assertOpensInPlace(question, reveals: "Signed the contractor agreement", appearance: appearance)
      assertFullWidthBand(appearance)
      let draft = text(containing: "Signed the contractor agreement")
      XCTAssertFalse(draft.label.hasSuffix("\"?"), "The stray question mark is gone: \(draft.label)")
      XCTAssertFalse(draft.label.hasPrefix("Send this"), "Only the draft is quoted")
      XCTAssertTrue(text(containing: "Edit first").exists, "Unchosen options are listed")
      XCTAssertTrue(text(containing: "Don’t send").exists)
      let chosen = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Send it", "Chosen"))
      XCTAssertEqual(chosen.count, 1, "The answer shows once, chosen")

      // The tools: Execute names the tools its script called, Skill its
      // skill, consecutive reads share one row.
      try await assertOpensInPlace(group, reveals: "slack.send", appearance: appearance)
      XCTAssertTrue(text(containing: "search slack").exists)
      XCTAssertTrue(text(containing: "chat-ops").exists)
      XCTAssertTrue(text(containing: ".config, README.md, code, chat-tools").exists)
      XCTAssertFalse(text(containing: "return search").exists, "No code in Execute rows")
      capture("on-\(appearance)-expanded")
      try await assertClosesInPlace(group, hides: "slack.send")
      try await assertClosesInPlace(question, hides: "Signed the contractor agreement")
      try await waitUntil(timeout: 3) { !self.band.exists }

      try await assertOpensInPlace(failed, reveals: "cargo test --locked --test approvals", appearance: appearance)
      let failedRow = button("Shell")
      XCTAssertTrue((failedRow.value as? String ?? "").hasPrefix("Failed"), "The failed row says so: \(String(describing: failedRow.value))")
      capture("on-\(appearance)-failed")
      try await assertClosesInPlace(failed, hides: "cargo test --locked --test approvals")
    }
  }

  /// The band grows with its row: per frame (`-lab-scroll-trace`), the row's
  /// edge and the next row's top follow one spring each without a step back,
  /// and the band is never drawn below the row's growing edge, so it never
  /// shows at full size before its content or snaps in at the end.
  func testBandGrowsAndShrinksWithItsRow() async throws {
    try await startLab("light", arguments: ["-lab-scroll-trace"])
    let group = button("Used 12 tools")
    for row in [question, group, button("Used 3 tools")] {
      XCTAssertTrue(row.exists)
      row.tap()
      // Quiet while it animates: accessibility queries stall the main thread.
      try await Task.sleep(for: .seconds(1.2))
      XCTAssertEqual(row.value as? String, "Expanded")
      row.tap()
      try await Task.sleep(for: .seconds(1.2))
      XCTAssertEqual(row.value as? String, "Collapsed")
    }
    let value = transcriptList.value as? String ?? ""
    let attachment = XCTAttachment(string: value)
    attachment.name = "band-trace"
    attachment.lifetime = .keepAlways
    add(attachment)
    func number(_ key: String) -> Double? {
      guard let range = value.range(of: key + " ") else { return nil }
      return Double(value[range.upperBound...].prefix { $0 == "." || $0 == "-" || $0.isNumber })
    }
    let bands = try XCTUnwrap(number("bands"), "No band trace in \(value)")
    XCTAssertGreaterThanOrEqual(bands, 6, "Every toggle is measured")
    XCTAssertLessThanOrEqual(try XCTUnwrap(number("bandover")), 1, "The band was drawn below the row's edge: \(value)")
    XCTAssertLessThanOrEqual(try XCTUnwrap(number("edgefit")), 2, "The row's edge left its spring: \(value)")
    XCTAssertLessThanOrEqual(try XCTUnwrap(number("nextfit")), 2, "The next row left its spring: \(value)")
    // The band's own edge only moves one way (a long group's first frames
    // can render late, so it may trail the row's spring, never lead it).
    XCTAssertLessThanOrEqual(try XCTUnwrap(number("reverse")), 0.5, "A step back: \(value)")
    XCTAssertLessThanOrEqual(try XCTUnwrap(number("anchor")), 0.5, "The tapped row moved: \(value)")

    // Rapid taps retarget: open, close mid-way, open again; it lands open
    // with everything below still there.
    group.tap()
    try await Task.sleep(for: .milliseconds(90))
    group.tap()
    try await Task.sleep(for: .milliseconds(90))
    group.tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertEqual(group.value as? String, "Expanded")
    XCTAssertTrue(text(containing: "slack.send").exists)
    capture("on-light-retargeted")
  }

  /// For a before/after recording (`scripts/lab-compare.sh --test InlineRowsLabTests/testOpenCloseTour`
  /// or `TEST_RUNNER_INLINE_ROWS_TOUR=on`): dark mode, the question and both
  /// Used N groups each opened, held, and closed at a reading pace. Skipped otherwise.
  func testOpenCloseTour() async throws {
    let mode = ProcessInfo.processInfo.environment["INLINE_ROWS_TOUR"]
    try XCTSkipUnless(LabCompare.isRecording || mode == "off" || mode == "on", "Set TEST_RUNNER_INLINE_ROWS_TOUR=on or run via lab-compare")
    try await startLab("dark")
    try await Task.sleep(for: .seconds(1))
    let firstGroup = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Used 12 tools")).firstMatch.exists
      ? button("Used 12 tools")
      : button("Used 3 Execute")
    let secondGroup = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Used 3 tools")).firstMatch.exists
      ? button("Used 3 tools")
      : button("Used 1 Read")
    for row in [question, firstGroup, secondGroup] {
      XCTAssertTrue(row.exists)
      try await markSyncPoint()
      row.tap()
      try await Task.sleep(for: .seconds(1.8))
      XCTAssertEqual(row.value as? String, "Expanded")
      try await markSyncPoint()
      row.tap()
      try await Task.sleep(for: .seconds(1.4))
      XCTAssertEqual(row.value as? String, "Collapsed")
    }
    try await markSyncEnd()
  }

  /// A running call: no duration in the header yet, and its row pulses.
  func testRunningRow() async throws {
    for appearance in ["light", "dark"] {
      try await startLab(appearance, checkpoint: "inline-rows-running", waitFor: "reran the approval tests")
      let group = button("Used 3 tools")
      XCTAssertTrue(group.waitForExistence(timeout: 5))
      XCTAssertEqual(group.label, "Used 3 tools", "No duration while a call runs")
      tap(group)
      try await Task.sleep(for: .seconds(1.2))
      let running = app.buttons.matching(NSPredicate(format: "value BEGINSWITH %@", "Running")).firstMatch
      XCTAssertTrue(running.exists, "The running row says so")
      XCTAssertGreaterThan(try app.inkFraction(in: running.frame), 0.002)
      capture("on-\(appearance)-running")
    }
  }

  /// At an accessibility text size the header and rows wrap rather than clip.
  func testAccessibilitySize() async throws {
    try await startLab("light", arguments: [
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL",
    ])
    let failed = button("Used 3 tools")
    tap(failed)
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertEqual(failed.value as? String, "Expanded")
    XCTAssertTrue(text(containing: "cargo test --locked --test approvals").exists)
    capture("on-light-accessibility-size")
  }

  /// The band runs the screen's full width, like code and tables.
  private func assertFullWidthBand(_ appearance: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(band.exists, file: file, line: line)
    let window = app.windows.firstMatch.frame
    XCTAssertEqual(band.frame.minX, window.minX, accuracy: 1, "\(appearance): the band starts at the screen edge", file: file, line: line)
    XCTAssertEqual(band.frame.maxX, window.maxX, accuracy: 1, "\(appearance): the band ends at the screen edge", file: file, line: line)
    let prose = text(containing: "Found her thread")
    let draft = text(containing: "Signed the contractor agreement")
    XCTAssertEqual(draft.frame.minX, prose.frame.minX, accuracy: 1, "\(appearance): band content starts at the prose edge", file: file, line: line)
  }

  /// The tapped row and the rows above it stay put; what opens paints.
  private func assertOpensInPlace(_ row: XCUIElement, reveals fragment: String, appearance: String,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
    let rowY = row.frame.minY
    let above = text(containing: "Found her thread")
    let aboveY = above.exists ? above.frame.minY : nil
    row.tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertEqual(row.value as? String, "Expanded", file: file, line: line)
    XCTAssertEqual(row.frame.minY, rowY, accuracy: 0.5, "\(appearance): opening moved the tapped row", file: file, line: line)
    if let aboveY { XCTAssertEqual(above.frame.minY, aboveY, accuracy: 0.5, "\(appearance): opening moved the row above", file: file, line: line) }
    let revealed = text(containing: fragment)
    XCTAssertTrue(revealed.exists, "\(fragment) opens", file: file, line: line)
    XCTAssertGreaterThan(try app.inkFraction(in: revealed.frame), 0.005, "\(fragment) paints", file: file, line: line)
  }

  private func assertClosesInPlace(_ row: XCUIElement, hides fragment: String,
                                   file: StaticString = #filePath, line: UInt = #line) async throws {
    if !row.isHittable { transcriptList.swipeDown() }
    let rowY = row.frame.minY
    row.tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertEqual(row.value as? String, "Collapsed", file: file, line: line)
    XCTAssertEqual(row.frame.minY, rowY, accuracy: 0.5, "Closing moved the tapped row", file: file, line: line)
    if text(containing: fragment).exists {
      // Name what kept the closed content in the accessibility tree.
      let tree = XCTAttachment(string: app.debugDescription)
      tree.name = "tree-after-close"
      tree.lifetime = .keepAlways
      add(tree)
    }
    XCTAssertFalse(text(containing: fragment).exists, "\(fragment) is still in the accessibility tree after closing", file: file, line: line)
    XCTAssertTrue(lastReply.exists, "Nothing below vanished", file: file, line: line)
  }
}
