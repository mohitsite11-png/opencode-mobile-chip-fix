import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  func testSendShowsStopOnlyUntilTheServerFinishes() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("long", launchArguments: interfaceStyleArguments(appearance))
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 5000])
      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Check the completed reply")
      tap(button("Send message"))
      XCTAssertTrue(button("Stop").waitForExistence(timeout: 3))
      XCTAssertTrue(app.keyboards.firstMatch.exists)
      XCTAssertTrue(text(containing: "Working").waitForExistence(timeout: 3))
      XCTAssertTrue(app.staticTexts["Final streamed message"].waitForExistence(timeout: 15))
      try await waitUntil(timeout: 8) {
        !self.button("Stop").exists && !self.text(containing: "Working").exists
      }
      XCTAssertEqual(message.value as? String, "")
      capture("send-idle-controls-\(appearance)")
    }
  }

  /// TestFlight 203: a subagent's completion waiting in the parent's inbox
  /// showed as a bare “Agent finished” row under the reply. Like desktop's
  /// compact timeline, it folds into a quiet group that says what it was
  /// (“General finished”), and stays there once delivered.
  func testPendingAgentNoticeFoldsIntoUpdates() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("subagent-notice", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "I started a subagent").waitForExistence(timeout: 8))
      let updates = button("General finished")
      XCTAssertTrue(updates.waitForExistence(timeout: 5))
      XCTAssertFalse(text(containing: "General finished · ").exists, "No standalone notice")
      XCTAssertFalse(text(containing: "<subagent").exists)
      capture("pending-agent-notice-collapsed-\(appearance)")

      tap(updates)
      // Quiet while it animates: accessibility queries stall the main thread.
      try await Task.sleep(for: .seconds(1.2))
      XCTAssertEqual(updates.value as? String, "Expanded")
      // An inline notice row: its name and detail read as one element (its
      // two texts still show to XCUITest as that element's children).
      let notices = app.staticTexts.matching(NSPredicate(format: "label == %@", "General finished, Small fixes: labels, rename test, awake"))
      let notice = notices.firstMatch
      XCTAssertTrue(notice.exists)
      XCTAssertGreaterThan(try app.inkFraction(in: notice.frame), 0.005)
      capture("pending-agent-notice-expanded-\(appearance)")

      // Delivery adds the same message to history: the group the reader
      // opened stays open, with the notice inside it once. Slow history
      // reads so the emptied inbox lands first.
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 800])
      _ = try await fixture(path: "/lab/deliver-notices", body: [:])
      let followUp = text(containing: "small fixes are in")
      XCTAssertTrue(followUp.waitForExistence(timeout: 8))
      try await Task.sleep(for: .seconds(1.2))
      XCTAssertEqual(updates.value as? String, "Expanded")
      XCTAssertEqual(notices.count, 1)
      // Between the group's label (whose target reaches into the row below)
      // and the reply that followed delivery.
      XCTAssertGreaterThan(notice.frame.midY, updates.frame.midY)
      XCTAssertLessThan(notice.frame.maxY, followUp.frame.minY + 1)
      capture("delivered-agent-notice-expanded-\(appearance)")

      // Every applied snapshot kept the group: it never left and came back.
      let data = try await fixture(path: "/lab/state")
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let snapshots = try XCTUnwrap(state["windowMarks"] as? [[String: Any]]).filter { $0["name"] as? String == "transcript_snapshot" }
      let group = "group-msg_lab_subagent_notice"
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      attachment.name = "agent-notice-trace-\(appearance)"
      attachment.lifetime = .keepAlways
      add(attachment)
      XCTAssertTrue(snapshots.contains { ($0["ids"] as? [String] ?? []).contains(group) })
      XCTAssertEqual(snapshots.flatMap { $0["vanished"] as? [String] ?? [] }.filter { $0 == group }.count, 0)
      XCTAssertEqual(snapshots.flatMap { $0["reappeared"] as? [String] ?? [] }.filter { $0 == group }.count, 0)
      XCTAssertEqual(snapshots.flatMap { $0["insertedIDs"] as? [String] ?? [] }.filter { $0 == group }.count, 1)
    }
  }

  func testDeliveredShellNoticesCollapseWithToolActivity() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("synthetic", launchArguments: interfaceStyleArguments(appearance))
      let used = button("Used 1 tool")
      let notice = text(containing: "Check session layout")
      XCTAssertTrue(used.waitForExistence(timeout: 5))
      XCTAssertFalse(notice.exists)
      // The delivered notice and the one still queued, counted.
      let notices = button("2 shells finished")
      XCTAssertTrue(notices.waitForExistence(timeout: 5))
      capture("shell-notices-collapsed-\(appearance)")
      tap(used)
      XCTAssertTrue(notice.waitForExistence(timeout: 3))
      XCTAssertGreaterThan(try app.inkFraction(in: notice.frame), 0.005)
      XCTAssertFalse(text(containing: "<shell").exists)
      tap(notices)
      XCTAssertTrue(text(containing: "Finish verification").waitForExistence(timeout: 3))
      capture("shell-notices-expanded-\(appearance)")
    }
  }

  func testReadToolImageAppearsInlineAndOpensNativeViewer() async throws {
    try await startLab("tool-image")
    let preview = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(preview.waitForExistence(timeout: 8))
    capture("tool-image-inline")
    tap(preview)
    let close = app.buttons["Close"]
    let image = app.images["Tool image 1 of 1"]
    XCTAssertTrue(image.waitForExistence(timeout: 5))
    capture("tool-image-viewer")
    image.tap()
    try await waitUntil(timeout: 3) { close.isHittable }
    close.tap()
    XCTAssertTrue(preview.waitForExistence(timeout: 3))
  }

  func testReadToolImageCollageOpensSwipeableGallery() async throws {
    try await startLab("tool-images")
    let first = app.buttons["Open tool image 1 of 4"]
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    XCTAssertTrue(app.buttons["Open tool image 2 of 4"].exists)
    XCTAssertTrue(app.buttons["Open tool image 3 of 4"].exists)
    XCTAssertTrue(app.buttons["Open tool image 4 of 4"].exists, "Every image shows inline, none behind a +N")
    // Whole images in rows that fill the width: no tile runs off it.
    let width = app.windows.firstMatch.frame.width
    for index in 1...4 {
      let frame = app.buttons["Open tool image \(index) of 4"].frame
      XCTAssertGreaterThan(frame.width, 60)
      XCTAssertLessThanOrEqual(frame.maxX, width)
    }
    capture("tool-images-collage")

    tap(first)
    let close = app.buttons["Close"]
    XCTAssertTrue(app.images["Tool image 1 of 4"].waitForExistence(timeout: 5))
    XCTAssertFalse(close.exists, "Controls stay hidden from accessibility until revealed")
    app.swipeLeft()
    try await waitUntil(timeout: 5) { self.app.images["Tool image 2 of 4"].isHittable }
    app.swipeLeft()
    app.swipeLeft()
    let fourth = app.images["Tool image 4 of 4"]
    try await waitUntil(timeout: 5) { fourth.isHittable }
    capture("tool-images-gallery-last")
    fourth.tap()
    try await waitUntil(timeout: 3) { close.isHittable }
    close.tap()
    XCTAssertTrue(first.waitForExistence(timeout: 3))
  }

  func testToolBurstCountUpdatesInPlace() async throws {
    try await startLab("long")
    _ = try await fixture(path: "/lab/tool-burst", body: ["count": 6, "intervalMs": 900])
    let groups = app.buttons.matching(NSPredicate(format: "label MATCHES %@", "Used [0-9]+ tools?"))
    let group = groups.firstMatch
    var seen: [String] = []
    let deadline = Date().addingTimeInterval(14)
    while Date() < deadline, !seen.contains("Used 6 tools") {
      let count = groups.count
      XCTAssertLessThanOrEqual(count, 1, "The growing group must stay one row")
      if count == 1 {
        let label = group.label
        if !label.isEmpty, seen.last != label {
          seen.append(label)
        }
      }
      try await Task.sleep(for: .milliseconds(40))
    }
    let frame = group.frame
    let shot = XCUIScreen.main.screenshot()
    let attachment = XCTAttachment(screenshot: shot)
    // The row can be mid-reload with no frame; never trap on NaN.
    attachment.name = "tool-burst-transition \(frame.minY.isFinite ? Int(frame.minY) : -1)"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertEqual(seen.last, "Used 6 tools", "\(seen)")
    XCTAssertGreaterThanOrEqual(seen.count, 4, "The count should step in place: \(seen)")
    capture("tool-burst-final")
  }

  func testExpandedLiveToolStaysExpandedThroughCompletionRepaint() async throws {
    try await startLab("long")
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 4000])
    let group = button("Used 1 tool")
    try await waitUntil(timeout: 8) { group.exists && group.isHittable }
    tap(group)
    try await waitUntil(timeout: 3) { (group.value as? String)?.hasPrefix("Expanded") == true }
    // Completion changes the row, then the idle repaint reloads its cell.
    try await Task.sleep(for: .seconds(6))
    XCTAssertTrue(group.exists)
    XCTAssertTrue((group.value as? String)?.hasPrefix("Expanded") == true,
                  "A cell reload must not collapse a group the reader opened: \(String(describing: group.value))")
    capture("expanded-tool-after-repaint")
  }

  /// A long group of several tools, one failed, collapses to one line with
  /// a red “· 1 failed” cue, up to the largest non-accessibility text
  /// size. Accessibility sizes may wrap; they are captured for review.
  func testFailedToolMixStaysOnOneLine() async throws {
    let sizes = [("large", nil), ("xxxl", "UICTContentSizeCategoryXXXL"), ("ax3", "UICTContentSizeCategoryAccessibilityXXXL")]
    for appearance in ["light", "dark"] {
      for (size, category) in sizes {
        let arguments = interfaceStyleArguments(appearance) + (category.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? [])
        try await startLab("tool-mix-failed", launchArguments: arguments)
        let group = button("Used 19 tools")
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        try await waitUntil(timeout: 5) { group.isHittable }
        capture("tool-mix-failed-\(appearance)-\(size)")
        XCTAssertEqual(group.label, "Used 19 tools, 1 failed")
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertGreaterThan(try app.inkFraction(in: group.frame), 0.005)
        XCTAssertGreaterThan(try redFraction(in: group.frame), 0, "\(appearance) \(size): · 1 failed is red")
        guard category != "UICTContentSizeCategoryAccessibilityXXXL" else { continue }
        // One line: as tall as the one-tool row below it.
        let single = button("Used 1 tool")
        XCTAssertTrue(single.exists)
        XCTAssertEqual(group.frame.height, single.frame.height, accuracy: 1,
                       "\(appearance) \(size): the row wrapped to \(group.frame.height) pt")
      }
    }
  }

  /// Tool failures count in red on the collapsed row, and a background shell
  /// that failed keeps a quiet grey cue naming it. Expanded, each failed call
  /// still says it failed.
  func testFailedNoticeKeepsAQuietCueAndToolFailuresStayExpanded() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("tool-mix-notice-failed", launchArguments: interfaceStyleArguments(appearance))
      let group = button("Used 19 tools")
      XCTAssertTrue(group.waitForExistence(timeout: 10))
      try await waitUntil(timeout: 5) { group.isHittable }
      XCTAssertEqual(group.label, "Used 19 tools, 3 failed, Shell failed")
      XCTAssertEqual(group.value as? String, "Collapsed")
      let single = button("Used 1 tool")
      XCTAssertEqual(group.frame.height, single.frame.height, accuracy: 1, "\(appearance): the row wrapped")
      capture("tool-mix-notice-failed-\(appearance)-collapsed")

      group.tap()
      try await waitUntil(timeout: 5) { (group.value as? String) == "Expanded" }
      // The missing read, the timed-out edit, and the empty grep.
      let failed = app.buttons.matching(NSPredicate(format: "value BEGINSWITH %@", "Failed"))
      try await waitUntil(timeout: 5) { failed.count == 3 }
      capture("tool-mix-notice-failed-\(appearance)-expanded")
    }
  }

  /// Fraction of saturated red pixels inside `frame`: system red text.
  private func redFraction(in frame: CGRect) throws -> Double {
    let pixels = try app.rgba(in: frame)
    let red = stride(from: 0, to: pixels.count, by: 4).count { offset in
      let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
      return r > 160 && r - g > 90 && r - b > 90
    }
    return Double(red) / Double(pixels.count / 4)
  }

  /// Opening a "Used N" group at the bottom keeps the tapped row where it
  /// is: the tools reveal downward and the reader isn't pulled after the new
  /// end (Jump to latest offers it). Closing it lands back on the bottom.
  func testDisclosureHoldsTheTappedRowWhileFollowing() async throws {
    try await startLab("tool-groups", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    let reply = text(containing: "Step 9 checks out")
    if !reply.waitForExistence(timeout: 3), button("Scroll to latest").waitForExistence(timeout: 2) {
      button("Scroll to latest").tapDrawn()
    }
    XCTAssertTrue(reply.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { reply.isHittable && !self.button("Scroll to latest").exists }
    try await Task.sleep(for: .seconds(1))
    try await assertDisclosureHoldsRow(button("Used 10 tools"), above: text(containing: "Check step 9"),
                                       firstTool: "Step9Case1", name: "following")
  }

  /// A browsing reader opens a group mid-screen: nothing above it moves.
  func testDisclosureHoldsTheTappedRowWhileBrowsing() async throws {
    try await startLab("tool-groups", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    let reply = text(containing: "Step 9 checks out")
    if !reply.waitForExistence(timeout: 3), button("Scroll to latest").waitForExistence(timeout: 2) {
      button("Scroll to latest").tapDrawn()
    }
    XCTAssertTrue(reply.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { reply.isHittable && !self.button("Scroll to latest").exists }
    let group = button("Used 6 tools")
    for _ in 0..<10 where !(group.exists && group.frame.minY > 260 && group.frame.minY < 560) {
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
      let distance: CGFloat = group.exists && group.frame.minY > 560 ? -200 : 200
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                  withVelocity: .slow, thenHoldForDuration: 0.4)
    }
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1))
    try await assertDisclosureHoldsRow(group, above: text(containing: "Check step 5"),
                                       firstTool: "Step5Case1", name: "browsing")
  }

  /// Expands then collapses `group`, checking the tapped row and the row
  /// above it hold their places and the revealed tools paint. With
  /// `-lab-scroll-trace`, the per-frame disclosure measurements must show no
  /// movement of the tapped row and no overshoot below it.
  private func assertDisclosureHoldsRow(
    _ group: XCUIElement, above: XCUIElement, firstTool: String, name: String,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    XCTAssertTrue(group.isHittable, file: file, line: line)
    // Report every measurement of both toggles, not just the first miss.
    continueAfterFailure = true
    let following = !button("Scroll to latest").exists
    let rowY = group.frame.minY
    let aboveY = above.exists ? above.frame.minY : nil
    print("[DisclosureTest] \(name) tapped=\(group.frame) above=\(String(describing: aboveY))")
    group.tap()
    // Quiet while it animates: accessibility queries stall the main thread.
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertEqual(group.value as? String, "Expanded", file: file, line: line)
    XCTAssertEqual(group.frame.minY, rowY, accuracy: 0.5, "\(name): opening moved the tapped row", file: file, line: line)
    if let aboveY { XCTAssertEqual(above.frame.minY, aboveY, accuracy: 0.5, "\(name): opening moved the row above", file: file, line: line) }
    let tool = text(containing: firstTool)
    XCTAssertTrue(tool.exists, file: file, line: line)
    XCTAssertGreaterThan(try app.inkFraction(in: tool.frame), 0.005, "\(name): the revealed tool must paint", file: file, line: line)
    if following {
      XCTAssertTrue(button("Scroll to latest").exists, "\(name): the new end lies below; Jump to latest offers it", file: file, line: line)
    }
    capture("disclosure-\(name)-expanded")
    try await Task.sleep(for: .seconds(0.6))

    group.tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertEqual(group.value as? String, "Collapsed", file: file, line: line)
    XCTAssertEqual(group.frame.minY, rowY, accuracy: 0.5, "\(name): closing moved the tapped row", file: file, line: line)
    if let aboveY { XCTAssertEqual(above.frame.minY, aboveY, accuracy: 0.5, "\(name): closing moved the row above", file: file, line: line) }
    XCTAssertFalse(tool.exists, file: file, line: line)
    if following {
      XCTAssertFalse(button("Scroll to latest").exists, "\(name): back on the bottom, the reader follows again", file: file, line: line)
    }
    capture("disclosure-\(name)-collapsed")
    assertDisclosureMotion(name, file: file, line: line)
  }

  /// The worst disclosure motion the `-lab-scroll-trace` build measured, per
  /// frame from the rows' presentation layers: how far the tapped row moved,
  /// how far a row below passed its destination, and the largest share of
  /// its travel covered in one frame.
  private func assertDisclosureMotion(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
    let value = transcriptList.value as? String ?? ""
    func number(_ key: String) -> Double? {
      guard let range = value.range(of: key + " ") else { return nil }
      return Double(value[range.upperBound...].prefix { $0 == "." || $0.isNumber })
    }
    let attachment = XCTAttachment(string: "\(name): \(value)")
    attachment.name = "disclosure-stats-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    guard let toggles = number("disclosures"), let anchor = number("anchor"),
          let overshoot = number("overshoot"), let share = number("share") else {
      return XCTFail("No disclosure trace in \(value)", file: file, line: line)
    }
    XCTAssertEqual(toggles, 2, "\(name): both toggles are measured", file: file, line: line)
    XCTAssertLessThanOrEqual(anchor, 0.5, "\(name): the tapped row moved \(anchor) pt", file: file, line: line)
    XCTAssertLessThanOrEqual(overshoot, 0.5, "\(name): a row below overshot by \(overshoot) pt", file: file, line: line)
    // A pop moves the rows below their whole distance in one frame; the
    // spring's fastest frame covers about a sixth of it.
    XCTAssertLessThanOrEqual(share, 25, "\(name): a row below moved \(share)% of its travel in one frame", file: file, line: line)
  }

  /// A streamed reply's text fades in as it lands. Once it settles, the last
  /// line paints at full strength: a fade must never leave text translucent
  /// (near-black pixels prove full opacity in light appearance).
  func testStreamedTextFadesInAndSettlesOpaque() async throws {
    try await startLab("intro", launchArguments: interfaceStyleArguments("light"))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.typeText("Stream a reply")
    tap(button("Send message"))
    // Quiet while the reply streams; see the arrivals test.
    try await Task.sleep(for: .seconds(7))
    let final = app.staticTexts["Final streamed message"]
    try await waitUntil(timeout: 8) { final.exists && final.isHittable }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertGreaterThan(try app.darkFraction(in: final.frame), 0.03, "The last streamed line at \(final.frame) must paint opaque")
    let detail = text(containing: "Reply detail 14")
    XCTAssertGreaterThan(try app.darkFraction(in: detail.frame), 0.03, "Earlier streamed text must paint opaque")
    capture("streamed-text-settled")
  }
}
