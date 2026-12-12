import Foundation
import XCTest
import UIKit

/// Replays settlement and the idle reload at phone width, including a live
/// call and a browsing reader. The optional file is local investigation data.
@MainActor
final class TranscriptLayoutReplayTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_VOICE_DEMO"] = "1"
    environment["OPENCODE_LAB_VOICE_MUTE_OUTPUT"] = "1"
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    return environment
  }

  func testTableSettlementWithVoiceAndDynamicType() async throws {
    let supplied = try ProcessInfo.processInfo.environment["TRANSCRIPT_REPLAY_FILE"].map {
      try String(contentsOfFile: $0, encoding: .utf8)
    }
    for index in 0..<4 {
      let voice = index % 2 == 1
      var arguments = interfaceStyleArguments(voice ? "dark" : "light") + ["-lab-layout-trap"]
      if index >= 2 { arguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
      try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: arguments)
      if voice {
        startCallFromDrawer()
        XCTAssertTrue(callOrb.waitForExistence(timeout: 5))
      }
      var markdown = supplied ?? "| Agent | Status | Next action |\n|---|---|---|\n" + (0..<12).map {
        "| Agent \($0) | Running `command_with_a_long_argument_\($0)` | Inspect the result, then continue with the next request |\n"
      }.joined()
      if index >= 2 {
        markdown += "\n\n| Area | Long code | Status | Extra |\n|---|---|---|---|\n" + (0..<24).map {
          "| Row \($0) | `" + String(repeating: "argument_", count: 18) + "` | A wrapped status with several words | Continue |\n"
        }.joined()
      }
      markdown += "\n\nReplay complete."
      _ = try await fixture(path: "/lab/table-stream", body: ["intervalMs": 100, "text": markdown])
      if index >= 2 {
        transcriptList.swipeDown()
        transcriptList.swipeDown()
      }
      // Includes text.ended, REST settlement, the 400 ms idle repaint and
      // several display-link frames after that repaint.
      try await Task.sleep(for: .seconds(Double((markdown.count + 79) / 80) * 0.1 + 3))
      XCTAssertEqual(app.state, .runningForeground)
      if button("Scroll to latest").exists { tap(button("Scroll to latest")) }
      let last = app.staticTexts["Replay complete."]
      XCTAssertTrue(last.waitForExistence(timeout: 8))
      try await waitUntil(timeout: 8) { last.isHittable }
      XCTAssertGreaterThan(try app.inkFraction(in: last.frame), 0.005)
      let stateData = try await fixture(path: "/lab/state")
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: stateData) as? [String: Any])
      let marks = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
      XCTAssertFalse(marks.contains { ($0["name"] as? String)?.hasPrefix("transcript_layout_pressure") == true })
      capture("layout-replay-\(index)")
      if voice { endVoiceCall() }
    }
  }
}

@MainActor
final class SessionLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    environment["OPENCODE_LAB_DICTATION"] = "1"
    if let dictationSentences { environment["OPENCODE_LAB_DICTATION_SENTENCES"] = String(dictationSentences) }
    return environment
  }

  /// How many sentences the scripted dictation speaks before finishing itself.
  var dictationSentences: Int?

  /// Opens the lab's only session at `checkpoint`; requests are reviewed explicitly.
  func startLab(_ checkpoint: String, launchArguments: [String] = []) async throws {
    try await start(mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: launchArguments)
  }

  /// The shell glyph draws in the capsule, the running shell tool row and
  /// the panel's shell row, and moves while the shells' output flows.
  func testShellGlyphRendersAndMovesWithOutput() async throws {
    try await startLab("shell-glyph", launchArguments: interfaceStyleArguments("dark") + ["-lab-expand-tools"])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 shell" }
    try await waitUntilStill([capsule])
    // The pill's glyph: 14 pt in from its edge, 18 pt wide, its glow around it.
    let glyph = CGRect(x: capsule.frame.minX + 8, y: capsule.frame.minY + 5, width: 30, height: capsule.frame.height - 10)
    XCTAssertGreaterThan(try app.inkFraction(in: glyph), 0.01, "The capsule's `>_` is drawn")
    let tool = app.buttons.matching(NSPredicate(format: "label CONTAINS 'bun test --watch'")).firstMatch
    XCTAssertTrue(tool.waitForExistence(timeout: 5))
    capture("shell-glyph-idle")

    _ = try await fixture(path: "/lab/shell-glyph", body: [:])
    // The first burst plays from 1.5 s to 4 s; the probe reads it a second later.
    try await Task.sleep(for: .seconds(3.2))
    func moves(_ frame: CGRect) async throws -> Bool {
      let first = try app.rgba(in: frame)
      for _ in 0..<6 {
        try await Task.sleep(for: .milliseconds(70))
        if try app.rgba(in: frame) != first { return true }
      }
      return false
    }
    let movesInCapsule = try await moves(glyph)
    let movesInToolRow = try await moves(tool.frame)
    XCTAssertTrue(movesInCapsule, "The capsule's chevron laps")
    XCTAssertTrue(movesInToolRow, "The tool row's chevron laps")
    capture("shell-glyph-lapping")

    tap(capsule)
    let row = app.buttons["background-shell-sh_lab_glyph_dev"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await waitUntilStill([row])
    let leading = CGRect(x: row.frame.minX + 14, y: row.frame.minY + 8, width: 32, height: row.frame.height - 16)
    XCTAssertGreaterThan(try app.inkFraction(in: leading), 0.01, "The panel row's glyph is drawn")
    capture("shell-glyph-panel")
  }

  /// Drawer Catch Up badge and Catch Up "N Left" header roll across carries
  /// (2 -> 9 -> 10 -> 9 -> 8) and Undo (8 -> 9 -> 10).
  func testCatchUpCountsRollAcrossCarriesAndUndo() async throws {
    try await startLab("intro", launchArguments: interfaceStyleArguments("dark"))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 2])
    try await Task.sleep(for: .milliseconds(800))
    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }

    for unread in [9, 10] {
      _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": unread])
      try await waitUntil(timeout: 5) { (catchUp.value as? String) == "\(unread) sessions" }
    }
    try await Task.sleep(for: .milliseconds(500))
    capture("catch-up-drawer-badge-10")

    tap(catchUp)
    let remaining = app.staticTexts["catch-up-remaining"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { remaining.label == "10 Left" }

    let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
    let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))
    for expected in ["9 Left", "8 Left"] {
      swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
      try await waitUntil(timeout: 5) { remaining.label == expected }
    }
    let undo = app.buttons["Undo"]
    XCTAssertTrue(undo.exists && undo.isEnabled)
    tap(undo)
    try await waitUntil(timeout: 5) { remaining.label == "9 Left" }
    tap(undo)
    try await waitUntil(timeout: 5) { remaining.label == "10 Left" }
    capture("catch-up-remaining-10")
  }

  func testSiblingSettlementKeepsLiveToolInEverySnapshot() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("long", launchArguments: interfaceStyleArguments(appearance))
      try await waitForViewedCheckpoint("long")
      _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 1500, "settleSibling": true])
      XCTAssertTrue(text(containing: "Checking the live tool").waitForExistence(timeout: 8))
      // Let the deliberately incomplete REST read, next tool event, and final
      // durable snapshot all land. Inspect every applied snapshot, not one
      // lucky accessibility observation after the row returned.
      try await Task.sleep(for: .seconds(8))
      let data = try await fixture(path: "/lab/state")
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let marks = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
      XCTAssertTrue(marks.contains { $0["name"] as? String == "refresh_end(reconnect)" })
      XCTAssertGreaterThanOrEqual(marks.filter { $0["name"] as? String == "refresh_end(settlement)" }.count, 2)
      let snapshots = marks.filter { $0["name"] as? String == "transcript_snapshot" }
      let id = "group-msg_lab_live_tool-tool-call_lab_live"
      XCTAssertTrue(snapshots.contains { ($0["ids"] as? [String] ?? []).contains(id) })
      let vanished = snapshots.flatMap { $0["vanished"] as? [String] ?? [] }.filter { $0 == id }
      let reappeared = snapshots.flatMap { $0["reappeared"] as? [String] ?? [] }.filter { $0 == id }
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      attachment.name = "flicker-trace-\(appearance)"
      attachment.lifetime = .keepAlways
      add(attachment)
      XCTAssertEqual(vanished.count, 0, "A sibling settlement removed the live tool")
      XCTAssertEqual(reappeared.count, 0, "A later event restored the removed live tool")
      let row = text(containing: "Checking the live tool")
      XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005)
      let tool = button("Used 1 tool")
      XCTAssertTrue(tool.isHittable)
      XCTAssertGreaterThan(try app.inkFraction(in: tool.frame), 0.005)
      capture("flicker-\(appearance)")
    }
  }

  func testSteeringPromotionSnapshotIdentity() async throws {
    for appearance in ["light", "dark", "reduced-motion"] {
      for voice in [false, true] {
        let arguments = appearance == "reduced-motion"
          ? interfaceStyleArguments("light") + ["-lab-reduce-motion", "YES"]
          : interfaceStyleArguments(appearance)
        try await startLab(voice ? "long" : "tool-running", launchArguments: arguments)
        continueAfterFailure = true
        if voice {
          _ = try await fixture(path: "/lab/delegations", body: ["count": 1, "intervalMs": 3000])
        } else {
          _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 800])
          let field = answerField(named: "Message")
          field.tap()
          field.typeText("Keep this steering row")
          tap(button("Send message"))
        }
        let label = voice ? "Check why the upload test keeps failing on CI." : "Keep this steering row"
        let row = app.staticTexts[label]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        try await Task.sleep(for: .seconds(8))
        let data = try await fixture(path: "/lab/state")
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let marks = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
        let snapshots = marks.filter { $0["name"] as? String == "transcript_snapshot" }.sorted {
          ($0["t"] as? Int ?? 0) < ($1["t"] as? Int ?? 0)
        }
        let pending = try XCTUnwrap(snapshots.flatMap { $0["rows"] as? [[String: String]] ?? [] }.first { $0["phase"] == "pending" })
        let promptID = try XCTUnwrap(pending["promptID"])
        let stableID = try XCTUnwrap(pending["rowID"])
        let promoted = snapshots.filter { snapshot in
          (snapshot["rows"] as? [[String: String]] ?? []).contains { $0["promptID"] == promptID && $0["phase"] == "delivered" }
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "promotion-\(voice ? "voice" : "typed")-\(appearance)"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(promoted.isEmpty)
        XCTAssertTrue(promoted.allSatisfy { snapshot in
          (snapshot["rows"] as? [[String: String]] ?? []).contains { $0["promptID"] == promptID && $0["rowID"] == stableID }
        }, "Pending and delivered must have the same diffable ID")
        XCTAssertEqual(snapshots.flatMap { $0["vanished"] as? [String] ?? [] }.filter { $0 == stableID }.count, 0)
        XCTAssertEqual(snapshots.flatMap { $0["reappeared"] as? [String] ?? [] }.filter { $0 == stableID }.count, 0)
        XCTAssertEqual(snapshots.flatMap { $0["insertedIDs"] as? [String] ?? [] }.filter { $0 == stableID }.count, 1)
        XCTAssertTrue(promoted.contains { ($0["reconfigured"] as? [String] ?? []).contains(stableID) })
        if let index = snapshots.firstIndex(where: { snapshot in
          (snapshot["rows"] as? [[String: String]] ?? []).contains { $0["promptID"] == promptID && $0["phase"] == "delivered" }
        }), index > 0 {
          let before = snapshots[index - 1]["ids"] as? [String] ?? []
          let after = snapshots[index]["ids"] as? [String] ?? []
          let kept = Set(before).intersection(after)
          XCTAssertEqual(before.filter(kept.contains), after.filter(kept.contains), "Promotion must not reorder surviving rows")
        }
        XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005)
        capture("promotion-\(voice ? "voice" : "typed")-\(appearance)")
      }
    }
  }

  /// A steering message shows once: never as both a pending row and its
  /// delivered bubble, whichever of the inbox listing, the history echo, and
  /// the SSE delivery lands first. It waits below Working, and when the agent
  /// takes it the same row (reconfigured, never deleted and inserted) moves
  /// up past Working, which ends the transcript again.
  func testSteeringShowsOnceBelowWorkingAndPromotesPastIt() async throws {
    let cases: [(scenario: String, appearance: String)] = [
      ("idle", "light"), ("steer", "light"), ("steer", "dark"), ("steer", "reduced-motion"), ("sendNow", "light"), ("voice", "light"),
    ]
    for (scenario, appearance) in cases {
      let name = "\(scenario)-\(appearance)"
      let arguments = appearance == "reduced-motion"
        ? interfaceStyleArguments("light") + ["-lab-reduce-motion", "YES"]
        : interfaceStyleArguments(appearance)
      try await startLab(scenario == "steer" || scenario == "sendNow" ? "tool-running" : "long", launchArguments: arguments)
      continueAfterFailure = true
      let label: String
      switch scenario {
      case "idle":
        // The server admits even an idle send to its inbox and delivers it
        // when the run reaches its first step: the inbox lists a message the
        // transcript already shows as sent.
        label = "Check the share extension too"
        _ = try await fixture(path: "/lab/idle-admission", body: ["ms": 2500])
        let field = answerField(named: "Message")
        tap(field)
        field.typeText(label)
        tap(button("Send message"))
        try await Task.sleep(for: .seconds(1.2))
        capture("steering-once-\(name)-admitted")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", label)).count, 1, "\(name): one bubble while the inbox lists it")
      case "steer":
        label = "Keep this steering row"
        _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "pageDelayMs": 800, "holdPromotion": true])
        let field = answerField(named: "Message")
        tap(field)
        field.typeText(label)
        tap(button("Send message"))
        let row = app.staticTexts[label]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        try await waitUntilAboveComposer(row)
        let working = workingLine
        XCTAssertTrue(working.exists)
        XCTAssertLessThan(working.frame.maxY, row.frame.minY, "\(name): steering waits below Working")
        capture("steering-once-\(name)-pending")
        // Inbox and per-message reads overtake the history window (pageDelayMs).
        _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "pageDelayMs": 800])
        var frames: [XCUIScreenshot] = []
        let start = Date()
        while Date().timeIntervalSince(start) < 1.6 { frames.append(XCUIScreen.main.screenshot()) }
        for (index, frame) in frames.enumerated() {
          let attachment = XCTAttachment(screenshot: frame)
          attachment.name = String(format: "steering-promotion-\(name)-%02d", index)
          attachment.lifetime = .keepAlways
          add(attachment)
        }
        try await waitUntil(timeout: 6) { !self.app.staticTexts["Steering"].exists }
        try await waitUntilAboveComposer(row)
        XCTAssertLessThan(row.frame.maxY, working.frame.minY, "\(name): accepted, it sits above Working")
        capture("steering-once-\(name)-accepted")
      case "sendNow":
        label = "Hold this until the response ends"
        _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true])
        queueMessage(label)
        let pill = app.buttons["queued-messages"]
        XCTAssertTrue(pill.waitForExistence(timeout: 6))
        tap(pill)
        let sendNow = button("Send Now")
        XCTAssertTrue(sendNow.waitForExistence(timeout: 3))
        sendNow.tap()
        XCTAssertTrue(app.staticTexts["No Queued Messages"].waitForExistence(timeout: 3))
        tap(app.buttons["queued-messages-close"])
        try await Task.sleep(for: .milliseconds(800))
        capture("steering-once-\(name)-sent-now")
        _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0])
      default:
        label = "Check why the upload test keeps failing on CI."
        _ = try await fixture(path: "/lab/delegations", body: ["count": 1, "intervalMs": 3000])
      }
      XCTAssertTrue(app.staticTexts[label].waitForExistence(timeout: 8), "\(name): the message shows")
      try await Task.sleep(for: .seconds(7))
      XCTAssertLessThanOrEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", label)).count, 1, "\(name): one bubble")
      let data = try await fixture(path: "/lab/state")
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      attachment.name = "steering-once-\(name)"
      attachment.lifetime = .keepAlways
      add(attachment)
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let snapshots = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
        .filter { $0["name"] as? String == "transcript_snapshot" }
        .sorted { ($0["t"] as? Int ?? 0) < ($1["t"] as? Int ?? 0) }
      XCTAssertFalse(snapshots.isEmpty)
      for snapshot in snapshots {
        let rows = snapshot["rows"] as? [[String: String]] ?? []
        for (promptID, shown) in Dictionary(grouping: rows, by: { $0["promptID"] ?? "" }) where shown.count > 1 {
          XCTFail("\(name): \(promptID) shows twice (\(shown.compactMap { $0["phase"] }.joined(separator: ", "))) at \(snapshot["t"] ?? 0)")
        }
        let order = snapshot["order"] as? [String] ?? []
        guard let working = order.firstIndex(of: "·working") else { continue }
        for row in rows {
          guard let rowID = row["rowID"], let index = order.firstIndex(of: rowID) else { continue }
          if row["phase"] == "pending" {
            XCTAssertGreaterThan(index, working, "\(name): a steering row waits below Working")
          } else {
            XCTAssertLessThan(index, working, "\(name): a delivered row sits above Working")
          }
        }
      }
      guard scenario != "idle" else { continue }
      // The pending row promotes in place: one insertion, then a reconfigure
      // of the same row ID.
      let pending = try XCTUnwrap(snapshots.flatMap { $0["rows"] as? [[String: String]] ?? [] }.first { $0["phase"] == "pending" }, name)
      let promptID = try XCTUnwrap(pending["promptID"])
      let rowID = try XCTUnwrap(pending["rowID"])
      let promoted = snapshots.filter { snapshot in
        (snapshot["rows"] as? [[String: String]] ?? []).contains { $0["promptID"] == promptID && $0["phase"] == "delivered" }
      }
      XCTAssertFalse(promoted.isEmpty, "\(name): delivered")
      XCTAssertTrue(promoted.allSatisfy { snapshot in
        (snapshot["rows"] as? [[String: String]] ?? []).contains { $0["promptID"] == promptID && $0["rowID"] == rowID }
      }, "\(name): pending and delivered share one row ID")
      XCTAssertEqual(snapshots.flatMap { $0["insertedIDs"] as? [String] ?? [] }.filter { $0 == rowID }.count, 1, "\(name): inserted once")
      XCTAssertEqual(snapshots.flatMap { $0["vanished"] as? [String] ?? [] }.filter { $0 == rowID }.count, 0, "\(name): never removed")
      XCTAssertTrue(promoted.first.map { ($0["reconfigured"] as? [String] ?? []).contains(rowID) } ?? false, "\(name): promotion reconfigures the row")
    }
  }

  func testCompactionRendersAsLabelledRule() async throws {
    try await startLab("compaction")
    let rule = app.descendants(matching: .any)["transcript-compaction"]
    XCTAssertTrue(rule.waitForExistence(timeout: 10))
    XCTAssertEqual(rule.label, "Context compacted")
    capture("session-compaction-rule")
  }

  func testCompactionStatesMatchTheTUI() async throws {
    try await startLab("compaction-states")
    let rules = app.descendants(matching: .any).matching(identifier: "transcript-compaction")
    try await waitUntil(timeout: 10) { rules.count >= 5 }
    let labels = (0..<rules.count).map { rules.element(boundBy: $0).label }
    XCTAssertTrue(labels.contains("Context compacted, 53,200 in · 2,040 out"), "\(labels)")
    XCTAssertTrue(labels.contains("Provider compaction"), "\(labels)")
    XCTAssertTrue(labels.contains("Compaction cancelled"), "\(labels)")
    XCTAssertTrue(labels.contains("Compaction failed, 53,200 in · 2,040 out"), "\(labels)")
    XCTAssertTrue(labels.contains("Compacting context"), "\(labels)")
    XCTAssertTrue(app.staticTexts["Compaction summary reached the output token limit"].exists)
    XCTAssertTrue(app.descendants(matching: .any)["Compaction queued"].waitForExistence(timeout: 5))
    capture("compaction-states")

    let completed = rules.matching(NSPredicate(format: "label BEGINSWITH %@", "Context compacted")).firstMatch
    tap(completed)
    XCTAssertTrue(text(containing: "Kept the composer layout plan").waitForExistence(timeout: 3))
    XCTAssertEqual(completed.value as? String, "Expanded")
    capture("compaction-summary-expanded")
  }

  func testMarkdownThematicBreakRendersAsDivider() async throws {
    try await startLab("markdown")
    let heading = app.staticTexts["A small example"]
    XCTAssertTrue(heading.waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["---"].exists, "A thematic break must not render as literal dashes")
    capture("markdown-divider")
  }

  func testSessionDrawerOpensAndHighlightsCurrentSession() async throws {
    try await startLab("markdown")
    let open = app.buttons["Open sessions"]
    XCTAssertTrue(open.waitForExistence(timeout: 10))
    XCTAssertTrue(app.navigationBars.allElementsBoundByIndex.isEmpty)
    tap(open)

    let selected = app.buttons["drawer-session-row-ses_approval_root"]
    XCTAssertTrue(selected.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["New Session"].exists)
    XCTAssertTrue(app.buttons["Settings"].exists, "Settings stays reachable from the drawer")
    XCTAssertTrue(selected.isSelected)
    XCTAssertEqual(app.collectionViews["drawer-list"].frame.width, app.frame.width * 0.75, accuracy: 4)
    capture("session-drawer-selected")

    tap(selected)
    XCTAssertTrue(open.waitForExistence(timeout: 5))
    transcriptList.swipeRight()
    XCTAssertTrue(selected.waitForExistence(timeout: 5))
  }

  func testOpenDrawerMutesTheSessionCard() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      let open = button("Open sessions")
      XCTAssertTrue(open.waitForExistence(timeout: 10))
      // The strip of card still showing beside the open drawer, sampled at
      // the same screen spot (mostly background) closed and open.
      let strip = CGRect(x: app.frame.width * 0.8, y: app.frame.height * 0.55, width: app.frame.width * 0.17, height: app.frame.height * 0.12)
      let closed = try medianLuminance(in: strip)

      tap(open)
      let cover = app.buttons["Close session list"]
      XCTAssertTrue(cover.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertFalse(open.exists, "The muted card is hidden from accessibility while the drawer is open")
      let opened = try medianLuminance(in: strip)
      capture("drawer-dim-open-\(appearance)")
      if appearance == "light" {
        XCTAssertLessThan(opened, closed - 50, "The open card darkens: \(closed) → \(opened)")
      } else {
        XCTAssertGreaterThan(opened, closed + 20, "The open card lifts off the black drawer: \(closed) → \(opened)")
      }

      tap(cover)
      XCTAssertTrue(open.waitForExistence(timeout: 5), "A tap on the muted card closes the drawer")
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertEqual(try medianLuminance(in: strip), closed, accuracy: 6)

      // Held mid-drag for a recording frame, then released short of halfway.
      let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.62))
      let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.62))
      start.press(forDuration: 0.05, thenDragTo: middle, withVelocity: 300, thenHoldForDuration: 1.5)
      XCTAssertTrue(open.waitForExistence(timeout: 5), "A drag released short of halfway falls back shut")
      app.terminate()
    }
  }

  private func medianLuminance(in frame: CGRect) throws -> Double {
    let pixels = try app.rgba(in: frame)
    let luminance = stride(from: 0, to: pixels.count, by: 4).map { (i: Int) -> Double in
      let red = 0.2126 * Double(pixels[i])
      let green = 0.7152 * Double(pixels[i + 1])
      let blue = 0.0722 * Double(pixels[i + 2])
      return red + green + blue
    }.sorted()
    return luminance[luminance.count / 2]
  }

  /// New Session and Settings stay pinned to the drawer's bottom whatever
  /// the keyboard does: up in the session as the drawer is swiped open, going
  /// away while it opens from its button, and search's own keyboard. The
  /// trace keeps the highest they were ever laid out, so a single frame
  /// above their rest (or a stale inset leaving them mid-drawer) fails.
  func testDrawerFloatingControlsNeverMoveWithTheKeyboard() async throws {
    try await startLab("markdown", launchArguments: interfaceStyleArguments("dark") + ["-lab-drawer-controls-trace"])
    let trace = app.descendants(matching: .any)["drawer-controls-trace"]
    let keyboard = app.keyboards.firstMatch
    func position() -> (top: Double, highest: Double) {
      let parts = ((trace.value as? String) ?? "").split(separator: " ").compactMap { $0.split(separator: "=").last.flatMap { Double($0) } }
      return parts.count == 2 ? (parts[0], parts[1]) : (0, 0)
    }
    func focusComposer() {
      tap(answerField(named: "Message"))
      XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The composer takes the keyboard")
    }
    func assertPinned(_ when: String, file: StaticString = #filePath, line: UInt = #line) {
      let (top, highest) = position()
      XCTAssertGreaterThan(top, app.frame.height * 0.8, "\(when): the controls rest at the drawer's bottom", file: file, line: line)
      XCTAssertGreaterThanOrEqual(highest, top - 1, "\(when): they never rose with the keyboard (top \(top), highest \(highest))", file: file, line: line)
    }

    // The keyboard up in the session, and the drawer swiped open over it.
    focusComposer()
    try await Task.sleep(for: .milliseconds(600))
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.4))
    start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42)), withVelocity: .default, thenHoldForDuration: 0)
    XCTAssertTrue(trace.waitForExistence(timeout: 5))
    // The keys slide aside with the card (OC-244); the controls stay put.
    XCTAssertTrue(app.buttons["Close session list"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    assertPinned("Swiped open over the keyboard")
    capture("drawer-controls-after-swipe")

    // Back to the session, the keyboard up again, and the drawer's button.
    tap(app.buttons["Close session list"])
    try await Task.sleep(for: .milliseconds(600))
    focusComposer()
    try await Task.sleep(for: .milliseconds(600))
    // Not `tap(_:)`: with the keys up its reveal may scroll the transcript.
    button("Open sessions").tap()
    XCTAssertTrue(app.buttons["Close session list"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    assertPinned("Opened by its button over the keyboard")

    // Search's keyboard covers them; they don't climb above it.
    _ = drawerSearchField()
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    assertPinned("With search's keyboard")
    tap(app.buttons["drawer-search-cancel"])
    try await waitUntil(timeout: 5) { !keyboard.exists }
    try await Task.sleep(for: .milliseconds(400))
    assertPinned("After search")
  }

  /// New Session and Settings never move with the keyboard: search's keyboard
  /// rises over them (they fade out of its way) and goes again, and they
  /// stand exactly where they rested throughout, never laid out a point
  /// higher (`-lab-drawer-controls-trace` keeps the highest they ever were).
  func testDrawerFloatingControlsStayAnchoredWithKeyboard() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("markdown", launchArguments: interfaceStyleArguments(appearance) + ["-lab-drawer-controls-trace"])
      tap(app.buttons["Open sessions"])
      let settings = button("Settings")
      let newSession = button("New Session")
      let trace = app.descendants(matching: .any)["drawer-controls-trace"]
      let keyboard = app.keyboards.firstMatch
      XCTAssertTrue(settings.waitForExistence(timeout: 5))
      XCTAssertTrue(trace.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(400))
      let restingSettings = settings.frame
      let restingNewSession = newSession.frame
      let restingTrace = trace.value as? String
      XCTAssertGreaterThan(restingSettings.minY, app.frame.height * 0.8, "They rest at the drawer's bottom")
      capture("drawer-controls-\(appearance)-keyboard-down")

      // The keyboard appears: it covers them, and they fade out of its way.
      _ = drawerSearchField()
      XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
      try await waitUntil { !settings.isHittable }
      XCTAssertFalse(newSession.isHittable)
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertEqual(trace.value as? String, restingTrace, "The keyboard appearing never moves them")
      capture("drawer-controls-\(appearance)-keyboard-up")

      // The keyboard goes: they're back exactly where they were.
      tap(app.buttons["drawer-search-cancel"])
      try await waitUntil(timeout: 5) { !keyboard.exists }
      try await waitUntil(timeout: 3) { settings.isHittable }
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(settings.frame, restingSettings, "The keyboard going never moves Settings")
      XCTAssertEqual(newSession.frame, restingNewSession, "or New Session")
      XCTAssertEqual(trace.value as? String, restingTrace, "and they were never laid out anywhere else")
      app.terminate()
    }
  }

  func testFastResumeDoesNotFlashSyncingInLightAndDark() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("markdown", launchArguments: interfaceStyleArguments(appearance))
      let title = app.buttons["session-title"]
      XCTAssertTrue(title.waitForExistence(timeout: 5))

      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .milliseconds(500))
      app.activate()
      XCTAssertTrue(title.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(250))
      XCTAssertFalse((title.value as? String)?.contains("Syncing") == true)
      capture("resume-fast-no-syncing-\(appearance)")
      app.terminate()
    }
  }

  func testCaptureDrawerSettingsAndDraft() async throws {
    try await startLab("markdown")
    capture("launch-remembered-session")
    tap(app.buttons["Open sessions"])
    let settings = button("Settings")
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    settings.doubleTap()
    XCTAssertTrue(app.descendants(matching: .any)["connection-card"].waitForExistence(timeout: 5))
    capture("settings")
    // Back returns to the open drawer.
    tap(settingsBackButton)
    tap(button("New Session"))
    XCTAssertTrue(app.buttons["All Projects"].waitForExistence(timeout: 5))
    // No title yet: the drawer button keeps its leading place.
    XCTAssertLessThan(button("Open sessions").frame.minX, 40)
    capture("launch-draft-session")
  }

  func testPasteboardImageAddsPendingAttachment() async throws {
    try await startLab("markdown", launchArguments: ["-lab-pasteboard-image"])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    tap(button("Add attachment"))
    let paste = app.buttons["Paste"]
    XCTAssertTrue(paste.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    capture("composer-paste-menu")
    tap(paste)
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
    capture("composer-pasted-image")
  }

  /// An image another app copied (here the test runner) pastes from the
  /// menu's Paste row without the system's paste alert, which a paste
  /// control the system doesn't trust falls back to.
  func testPasteRowPastesAnotherAppsImageWithoutTheAlert() async throws {
    UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
      UIColor.systemOrange.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    }
    try await startLab("markdown")
    XCTAssertTrue(answerField(named: "Message").waitForExistence(timeout: 5))
    tap(attachmentMenuButton)
    let paste = app.buttons["Paste"]
    XCTAssertTrue(paste.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    tap(paste)
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    XCTAssertFalse(app.buttons["Allow Paste"].exists || springboard.buttons["Allow Paste"].exists, "Paste must not raise the paste alert")
    try await waitUntil { !self.app.buttons["Photos"].exists }
  }

  func testTappingComposerChromeFocusesMessage() async throws {
    try await startLab("intro")
    let composer = app.descendants(matching: .any)["session-composer"]
    let message = answerField(named: "Message")
    let model = button("Choose model")
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    XCTAssertFalse(model.exists)

    composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
    XCTAssertTrue(model.waitForExistence(timeout: 5), "Tapping the interactive glass composer focuses and expands it")

    // Swiping down on the focused composer dismisses the keyboard.
    let start = composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)))
    try await waitUntil(timeout: 5) { !model.exists }

    composer.tapDrawn()
    XCTAssertTrue(model.waitForExistence(timeout: 5))
    message.typeText("Hit area")

    XCTAssertEqual(message.value as? String, "Hit area")
  }

  func testPasteboardImagePastedIntoFocusedFieldAddsAttachment() async throws {
    try await startLab("markdown", launchArguments: ["-lab-pasteboard-image"])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    // A second insertion-point tap presents UIKit's edit menu without
    // selecting/replacing any draft text.
    message.tap()
    let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
    XCTAssertTrue(paste.waitForExistence(timeout: 5), "Focused text input should offer image Paste")
    paste.tap()
    XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
    XCTAssertEqual(message.value as? String, "", "Image paste must not modify draft text")
  }

  func testInlineWorkingAndRenderedQuote() async throws {
    try await startLab("tool-running")
    let quote = app.staticTexts["The fixture controls the conversation. You are looking at the actual native renderer."]
    XCTAssertTrue(quote.waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["> The fixture controls the conversation. You are looking at the actual native renderer."].exists)
    XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Working")).firstMatch.waitForExistence(timeout: 5))
    XCTAssertEqual(app.activityIndicators.count, 0)
    capture("inline-working-rendered-quote")
  }

  /// The status orb leads the Working line: painted at its leading edge,
  /// apart from the text, centred on the text's capitals rather than its
  /// line box, and inside the line's height, so the row doesn't grow.
  /// `TEST_RUNNER_WORKING_CAPTURE_ONLY=1` only captures, for a before frame
  /// from a build without the orb.
  func testOrbPaintsBesideWorking() async throws {
    let captureOnly = ProcessInfo.processInfo.environment["WORKING_CAPTURE_ONLY"] == "1"
    for appearance in ["light", "dark"] {
      try await startLab("tool-running", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(workingLine.waitForExistence(timeout: 10))
      try await waitUntilAboveComposer(workingLine)
      // Past Starting Up, into Thinking's band.
      try await Task.sleep(for: .seconds(2))
      capture("working-orb-\(appearance)")
      if captureOnly { continue }

      // The line's element; its frame takes in the orb's glow.
      let line = workingLine.frame
      let screen = try app.screenPixels()
      let scale = screen.scale
      let lead: CGFloat = 34, slack: CGFloat = 4
      let region = CGRect(x: max(0, line.minX - lead), y: line.minY - slack, width: line.maxX - max(0, line.minX - lead), height: line.height + 2 * slack)
      let left = Int((region.minX * scale).rounded(.down)), top = Int((region.minY * scale).rounded(.down))
      let columns = Int((region.width * scale).rounded()), rows = Int((region.height * scale).rounded())
      func rgb(_ x: Int, _ y: Int) -> [Int] {
        let offset = ((top + y) * screen.width + left + x) * 4
        return (0..<3).map { Int(screen.rgba[offset + $0]) }
      }
      // Past the text's trailing edge, above its line: the page.
      let background = rgb(columns - 1, 0)
      func ink(_ x: Int, _ y: Int) -> Bool {
        zip(rgb(x, y), background).contains { abs($0 - $1) > 48 }
      }
      let inked = (0..<columns).map { x in (0..<rows).contains { ink(x, $0) } }
      func points(_ pixels: Int) -> CGFloat { CGFloat(pixels) / scale }

      let orbStart = try XCTUnwrap(inked.firstIndex(of: true), "\(appearance): nothing painted")
      let gap = Int(4 * scale)
      var orbEnd = orbStart
      while orbEnd < columns, inked[orbEnd..<min(columns, orbEnd + gap)].contains(true) { orbEnd += 1 }
      let textStart = try XCTUnwrap(inked[orbEnd...].firstIndex(of: true), "\(appearance): no text after the orb")
      XCTAssertGreaterThan(points(orbEnd - orbStart), 6, "\(appearance): the orb is painted")
      XCTAssertLessThan(points(orbEnd - orbStart), 20, "\(appearance): the orb is one glyph wide")

      func inkRows(_ range: Range<Int>) -> ClosedRange<Int>? {
        let lit = (0..<rows).filter { y in range.contains { ink($0, y) } }
        return lit.first.flatMap { first in lit.last.map { first...$0 } }
      }
      let orbRows = try XCTUnwrap(inkRows(orbStart..<orbEnd))
      // The W: cap top to baseline.
      let capRows = try XCTUnwrap(inkRows(textStart..<min(columns, textStart + Int(8 * scale))))
      let orbCentre = points(orbRows.lowerBound + orbRows.upperBound) / 2
      let capCentre = points(capRows.lowerBound + capRows.upperBound) / 2
      XCTAssertEqual(orbCentre, capCentre, accuracy: 2, "\(appearance): the orb centres on the capitals")
      // Within the text's ascent and descent, so the row is as tall as it was without the orb.
      XCTAssertGreaterThanOrEqual(points(orbRows.lowerBound - capRows.lowerBound), -4.5, "\(appearance): the orb fits the line")
      XCTAssertLessThanOrEqual(points(orbRows.upperBound - capRows.upperBound), 4, "\(appearance): the orb fits the line")
    }
  }

  /// A run's end swaps Working for the reply's end once: after the finale,
  /// in one update, with neither row coming back. (The finale used to start
  /// a frame late, so the first update dropped Working and showed the reply's
  /// end, the next swapped them back, and the finale's end swapped again.)
  func testWorkingLeavesWithTheReplyEndInOneUpdate() async throws {
    for reduceMotion in [false, true] {
      let name = reduceMotion ? "reduce-motion" : "motion"
      try await startLab("long", launchArguments: ["-lab-working-trace"] + (reduceMotion ? ["-lab-reduce-motion", "YES"] : []))
      try await waitForViewedCheckpoint("long")
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 1500])
      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Check the run's end")
      tap(button("Send message"))
      XCTAssertTrue(workingLine.waitForExistence(timeout: 5))
      XCTAssertTrue(app.staticTexts["Final streamed message"].waitForExistence(timeout: 15))
      try await waitUntil(timeout: 8) { !self.workingLine.exists }
      // The trace ends 0.3 s after the reply's end takes over.
      try await Task.sleep(for: .seconds(1))

      let data = try await fixture(path: "/lab/state")
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      attachment.name = "working-end-trace-\(name)"
      attachment.lifetime = .keepAlways
      add(attachment)
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let all = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
      // From the send on: opening the checkpoint has a run of its own.
      let sent = try XCTUnwrap(all.firstIndex { $0["name"] as? String == "send_tap" })
      let marks = Array(all[sent...])
      func time(_ mark: [String: Any]) -> Double { (mark["t"] as? Double ?? Double(mark["t"] as? Int ?? 0)) / 1000 }
      let snapshots = marks.filter { $0["name"] as? String == "transcript_snapshot" }
      let orders = snapshots.map { $0["order"] as? [String] ?? [] }
      let first = try XCTUnwrap(orders.firstIndex { $0.contains("·working") }, "\(name): Working never showed")
      let shown = orders[first...].map { $0.contains("·working") }
      let left = try XCTUnwrap(shown.firstIndex(of: false).map { $0 + first }, "\(name): Working never left")
      XCTAssertFalse(orders[left...].contains { $0.contains("·working") }, "\(name): Working came back after it left")

      let before = Set(orders[first].filter { $0.hasPrefix("reply-end") })
      let ends = Set(orders.last!.filter { $0.hasPrefix("reply-end") }).subtracting(before)
      XCTAssertEqual(ends.count, 1, "\(name): one new reply end: \(ends)")
      let end = try XCTUnwrap(ends.first)
      let insertions = snapshots.enumerated().filter { ($0.element["insertedIDs"] as? [String] ?? []).contains(end) }.map(\.offset)
      XCTAssertEqual(insertions, [left], "\(name): the reply's end arrives once, in the update Working leaves")
      XCTAssertFalse(snapshots.contains { ($0["vanished"] as? [String] ?? []).contains(end) }, "\(name): the reply's end never leaves")

      // The run's end began the finale: the flash, then the handoff, then the swap.
      let finale = try XCTUnwrap(marks.first { $0["name"] as? String == "working_run:finale" }, "\(name): the run ended without a finale")
      let held = time(snapshots[left]) - time(finale)
      XCTAssertGreaterThan(held, 0.75, "\(name): Working held for the flash and the handoff")
      // 0.89 s in the app; a loaded simulator's main thread can wake late.
      XCTAssertLessThan(held, 3.5, "\(name): Working left once the handoff was over")

      // The last row, frame by frame: [ms, row (0 Working, 1 reply end), top, height,
      // indicatorBlur, indicatorAlpha, copyBlur, copyAlpha, offset].
      let trace = try XCTUnwrap(marks.last { $0["name"] as? String == "working_trace" }, "\(name): no working trace")
      let frames = try XCTUnwrap(trace["frames"] as? [[Double]])
      let swap = try XCTUnwrap(frames.firstIndex { $0[1] == 1 }, "\(name): the trace never saw the reply end")
      XCTAssertGreaterThan(swap, 2)
      let heights = frames.map { $0[3] }
      let heightRange = (heights.max() ?? 0) - (heights.min() ?? 0)
      // The row's place in the content: its top on screen plus the scroll.
      // (The view settling onto a shrunk end may scroll it then.)
      let swapTopStep = abs((frames[swap][2] + frames[swap][8]) - (frames[swap - 1][2] + frames[swap - 1][8]))
      let swapScroll = frames[swap][8] - frames[swap - 1][8]
      let swapHeightStep = abs(frames[swap][3] - frames[swap - 1][3])
      let topRange = (frames.map { $0[2] }.max() ?? 0) - (frames.map { $0[2] }.min() ?? 0)
      var blurRate = 0.0, copyBlurRate = 0.0, alphaRate = 0.0
      for (a, b) in zip(frames, frames.dropFirst()) {
        let dt = (b[0] - a[0]) / 1000
        guard dt > 0.004 else { continue }
        // Only what's drawn: an indicator or glyph at no opacity has no blur to see.
        if a[5] > 0.01, b[5] > 0.01 { blurRate = max(blurRate, abs(b[4] - a[4]) / dt) }
        if a[7] > 0.01, b[7] > 0.01 { copyBlurRate = max(copyBlurRate, abs(b[6] - a[6]) / dt) }
        alphaRate = max(alphaRate, abs(b[5] - a[5]) / dt, abs(b[7] - a[7]) / dt)
      }
      let fadeStart = frames.first { $0[1] == 0 && $0[5] < 0.99 }?[0] ?? -1
      let lastWorking = frames[swap - 1]
      let summary = String(
        format: "WORKING_TRACE %@ frames=%d swapAtMs=%.0f fadeStartMs=%.0f heightRange=%.2f swapHeightStep=%.2f swapTopStep=%.2f swapScroll=%.2f topRange=%.2f maxBlurRate=%.1f maxCopyBlurRate=%.1f maxAlphaRate=%.2f lastWorking=[blur %.2f alpha %.2f copyBlur %.2f copyAlpha %.2f] swapCopyBlurStep=%.2f",
        name, frames.count, frames[swap][0], fadeStart, heightRange, swapHeightStep, swapTopStep, swapScroll, topRange,
        blurRate, copyBlurRate, alphaRate, lastWorking[4], lastWorking[5], lastWorking[6], lastWorking[7], lastWorking[7] > 0.01 ? lastWorking[6] : 0
      )
      print(summary)
      XCTContext.runActivity(named: summary) { _ in }
      XCTAssertLessThanOrEqual(heightRange, 0.5, "\(name): the row never changes height")
      XCTAssertLessThanOrEqual(swapTopStep, 0.5, "\(name): the swap doesn't move the row in the transcript")
      XCTAssertGreaterThanOrEqual(fadeStart, 450, "\(name): the flash plays out before the handoff")
      XCTAssertGreaterThan(lastWorking[7], 0.75, "\(name): the copy glyph is in before the reply's end takes over")
      if reduceMotion {
        XCTAssertTrue(frames.allSatisfy { $0[4] == 0 && $0[6] == 0 }, "\(name): a cross-fade, no blur")
      } else {
        // 6 px over about 0.24 s (25 px/s, more by sampling jitter): a frame that jumped would be far above.
        XCTAssertLessThan(blurRate, 60, "\(name): the indicator's blur is continuous")
        XCTAssertLessThan(copyBlurRate, 60, "\(name): the copy glyph's blur is continuous")
        XCTAssertLessThan(lastWorking[6], 1.5, "\(name): the copy glyph is nearly sharp at the swap")
      }
    }
  }

  func testJumpToLatestReturnsToFinalMessage() async throws {
    try await startLab("long")
    let final = text(containing: "Detail 12")
    XCTAssertTrue(final.waitForExistence(timeout: 10))
    let scroll = transcriptList
    for _ in 0..<4 { scroll.swipeDown() }
    let latest = app.buttons["Scroll to latest"]
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    // Alone, it floats where the pill row would sit, just above the composer.
    let composerTop = answerField(named: "Message").frame.minY
    XCTAssertLessThanOrEqual(latest.frame.maxY, composerTop)
    XCTAssertGreaterThan(latest.frame.maxY, composerTop - 40)
    capture("jump-before")
    latest.tap()
    try await waitUntil(timeout: 8) { !latest.exists && final.isHittable }
    capture("jump-after")
  }

  func testJumpToLatestWithKeyboardAfterLoadingHistory() async throws {
    try await startLab("long")
    let scroll = transcriptList
    for _ in 0..<10 { scroll.swipeDown() }
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.typeText("A draft stays here")
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    latest.tap()
    let lastLine = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Leave the composer accessible.")).allElementsBoundByIndex.last
    try await waitUntil(timeout: 8) { !latest.exists && lastLine?.isHittable == true }
    XCTAssertEqual(message.value as? String, "A draft stays here")
    capture("jump-keyboard-bottom")
  }

  func testPagedHistoryReachesOldestMessageAndReturnsToLatest() async throws {
    try await startLab("history", launchArguments: ["-lab-scroll-trace"])
    let latestMessage = try await pageToOldest()
    try await returnToLatest(latestMessage, draft: "History draft")
  }

  func testExpandedSubagentOpensChildAndReturnsToParent() async throws {
    try await startLab("subagent")
    let used = button("Used 1 tool")
    XCTAssertTrue(used.waitForExistence(timeout: 10))
    tap(used)
    let task = app.buttons["subagent-task"]
    XCTAssertTrue(task.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { task.isEnabled }
    capture("subagent-expanded-card")
    tap(task)
    let back = app.buttons["subagent-back"]
    XCTAssertTrue(back.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 3) { back.isHittable }
    // The child has a Used 1 tool row of its own; the parent's subagent card
    // is what it covers.
    XCTAssertFalse(task.exists, "The child session covers the parent transcript")
    tap(back)
    XCTAssertTrue(used.waitForExistence(timeout: 10))
    XCTAssertFalse(back.exists)
  }
  func testComposerCollapsesWhenUnfocusedAndExpandsForEditing() async throws {
    try await startLab("intro")
    let composer = app.otherElements["session-composer"]
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    XCTAssertTrue(composer.waitForExistence(timeout: 5), "Composer container must be exposed for measurement")
    XCTAssertFalse(app.buttons["Choose model"].exists, "Model picker belongs to the expanded composer")
    let collapsedHeight = composer.frame.height
    XCTAssertLessThan(collapsedHeight, 76)
    capture("composer-collapsed")
    message.tap()
    try await waitUntil(timeout: 5) { self.app.buttons["Choose model"].exists }
    let expandedHeight = composer.frame.height
    XCTAssertGreaterThan(expandedHeight, collapsedHeight + 30)
    XCTAssertTrue(app.buttons["Add attachment"].isHittable)
    XCTAssertTrue(app.buttons["Dictate message"].exists || app.buttons["Send message"].exists)
    message.typeText("Composer check")
    XCTAssertEqual(message.value as? String, "Composer check")
    capture("composer-expanded-keyboard")
  }

  /// The space between the last row's cell and the composer when following
  /// (the list's bottom spacing); space held below the end would add to it.
  let restingGap: CGFloat = 56

  /// A send the server never takes keeps its bubble, dimmed, with Couldn’t
  /// send and Retry; the bubble opens Retry, Edit, and Delete. Retry
  /// delivers it with the same ID, once.
  func testFailedSendStaysInPlaceAndRetries() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      XCTAssertTrue(text(containing: "I found the layout issue").waitForExistence(timeout: 10))
      // A 4xx: the app retries a 5xx or a dropped connection itself.
      _ = try await fixture(path: "/lab/send-failures", body: ["count": 1, "status": 400])
      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Check the retry path")
      dismissKeyboardTip()
      tap(button("Send message"))

      let retry = app.buttons["failed-send-retry"]
      XCTAssertTrue(retry.waitForExistence(timeout: 10))
      try await waitUntilAboveComposer(retry)
      let status = app.buttons["failed-send-status"]
      XCTAssertTrue(status.exists)
      XCTAssertNotEqual(status.value as? String, "Couldn’t send", "VoiceOver reads Couldn’t send once on the status line")
      let bubble = app.buttons.matching(NSPredicate(format: "label == %@", "Check the retry path")).firstMatch
      XCTAssertTrue(bubble.exists)
      XCTAssertEqual(bubble.value as? String, "Couldn’t send")
      XCTAssertFalse((message.value as? String ?? "").contains("Check the retry path"), "The words stay in their bubble")
      XCTAssertFalse(app.staticTexts["Final streamed message"].exists)
      try await Task.sleep(for: .milliseconds(600))
      capture("failed-send-\(appearance)")

      tap(bubble)
      XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["Delete"].exists)
      try await Task.sleep(for: .milliseconds(400))
      capture("failed-send-menu-\(appearance)")
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
      try await waitUntil(timeout: 5) { !self.app.buttons["Edit"].exists }

      tap(retry)
      try await waitUntil(timeout: 10) { !retry.exists }
      XCTAssertTrue(app.staticTexts["Final streamed message"].waitForExistence(timeout: 30))
      // The first delivered send offers notifications; it isn't this test's subject.
      if app.buttons["Not Now"].waitForExistence(timeout: 2) { tap(app.buttons["Not Now"]) }
      try await Task.sleep(for: .milliseconds(600))
      capture("failed-send-retried-\(appearance)")

      let state = try JSONSerialization.jsonObject(with: try await fixture(path: "/lab/state")) as? [String: Any]
      let posts = try XCTUnwrap(state?["promptPosts"] as? [[String: Any]])
      XCTAssertEqual(posts.compactMap { $0["outcome"] as? String }, ["failed", "admitted"])
      XCTAssertEqual(Set(posts.compactMap { $0["id"] as? String }).count, 1, "Retry reuses the message ID")
    }
  }

  func testLiveReadToolImageAppearsWithoutReopeningSession() async throws {
    try await startLab("long")
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 1000, "withImage": true])
    let preview = app.buttons["Open tool image 1 of 1"]
    XCTAssertTrue(preview.waitForExistence(timeout: 8), "The durable tool boundary must settle its image into the open transcript")
    try await waitUntil(timeout: 3) { preview.isHittable && !self.button("Scroll to latest").exists }
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertGreaterThan(preview.frame.height, 180)
    XCTAssertLessThan(preview.frame.midY, composer.frame.minY - 10,
                      "The image must be visible above the composer: preview \(preview.frame), composer \(composer.frame)")
    try await Task.sleep(for: .milliseconds(350))
    let center = try app.rgba(in: CGRect(x: preview.frame.midX, y: preview.frame.midY, width: 1, height: 1))
    XCTAssertGreaterThan(Int(center[2]), Int(center[0]) + 40, "The blue image must actually paint, not just expose an empty button")
    capture("tool-image-live-settlement")
    tap(preview)
    let close = app.buttons["Close"]
    let image = app.images["Tool image 1 of 1"]
    XCTAssertTrue(image.waitForExistence(timeout: 5))
    image.tap()
    try await waitUntil(timeout: 3) { close.isHittable }
    close.tap()
  }

  func testSteeringDuringLiveToolKeepsCurrentResponseOnScreen() async throws {
    try await startLab("long")
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 10000])
    let activeTool = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Used 1 tool")).firstMatch
    XCTAssertTrue(activeTool.waitForExistence(timeout: 5))
    let message = answerField(named: "Message")
    message.tap()
    message.typeText("A second prompt while the first response is live")
    tap(button("Send message"))
    let queued = app.staticTexts["A second prompt while the first response is live"]
    XCTAssertTrue(queued.waitForExistence(timeout: 2))
    for _ in 0..<5 {
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertTrue(activeTool.exists, "A stale REST page must not erase the active SSE tool while the second prompt is queued")
    }
    capture("steer-keeps-live-tool")
  }

  func testJumpToLatestWinsRepeatedFastScrolls() async throws {
    try await startLab("long")
    let last = app.staticTexts["Detail 12"]
    XCTAssertTrue(last.waitForExistence(timeout: 5))
    for _ in 0..<3 {
      transcriptList.swipeDown(velocity: .fast)
      let latest = button("Scroll to latest")
      XCTAssertTrue(latest.waitForExistence(timeout: 5))
      tap(latest)
      try await waitUntil(timeout: 5) { !latest.exists && last.isHittable }
    }
    capture("jump-latest-after-fast-scrolls")
  }

  /// From more than twenty screens up, Jump to latest still glides in its
  /// fixed time: it lands exactly on the end within the glide plus 0.3 s,
  /// over many frames, and never steps back up the transcript.
  func testFarJumpToLatestGlidesOntoTheEndOnTime() async throws {
    try await startLab("far", launchArguments: ["-lab-scroll-trace"])
    continueAfterFailure = true
    let last = text(containing: "Far reply 14 ends here.")
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    let first = app.staticTexts["Far question 1"]
    for _ in 0..<80 where !(first.exists && first.isHittable) { transcriptList.swipeDown(velocity: .fast) }
    XCTAssertTrue(first.isHittable)
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    // The list comes to rest first, so only the jump moves it.
    try await Task.sleep(for: .seconds(1.5))
    tap(latest)
    try await waitUntil(timeout: 4) { !latest.exists && last.isHittable }
    try await Task.sleep(for: .seconds(1))
    reportFollowStats("far-jump")
    let jump = try XCTUnwrap(followStats("jump"))
    XCTAssertEqual(jump.count, 1, "The jump reached the end exactly")
    XCTAssertLessThanOrEqual(jump.max, 800, "A far jump takes as long as a near one")
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpTravel")), 20, "The jump started over twenty screens up")
    XCTAssertLessThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpBack")), 0.5, "The jump never stepped back up")
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpFrames")), 10, "The jump glides rather than landing at once")
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap, "The end rests on the composer")
    capture("far-jump-latest")
    assertSmoothScroll("far-jump")
  }

  func scrollTraceNumber(_ key: String) -> Double? {
    let value = transcriptList.value as? String ?? ""
    guard let range = value.range(of: "; \(key) ") else { return nil }
    return Double(value[range.upperBound...].prefix { $0 == "." || $0.isNumber })
  }

  func testSteeredSendIsADimTranscriptRowThatPromotesInPlace() async throws {
    try await startLab("tool-running")
    // The server takes 4 s to admit it, so a row within 3 s is the local one.
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "admissionDelayMs": 4000])
    let working = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label == %@", "Working")).firstMatch
    XCTAssertTrue(working.waitForExistence(timeout: 5))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.typeText("Promote this steered message")
    let send = button("Send message")
    // Typing turns Stop into the steer menu button; tap once it has settled.
    try await waitUntil(timeout: 3) { send.label == "Steer message" }
    tap(send)

    // Like any send from the bottom, the text flies off the composer into
    // its bubble, which shows once it lands (`testComposerSendContinuity`).
    let row = app.staticTexts["Promote this steered message"]
    // Hidden under the flight, the row isn't in the accessibility tree yet.
    let visibleAtOnce = row.waitForExistence(timeout: 0.1)
    XCTAssertTrue(row.waitForExistence(timeout: 3), "The local steering row renders before the server admits it")
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005, "The flight has landed on the dim bubble")
    let marks = (try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any])?["windowMarks"]
      as? [[String: Any]] ?? []
    let flight = marks.compactMap { $0["name"] as? String }.filter { $0.hasPrefix("send_flight") }
    XCTAssertEqual(flight, ["send_flight_started", "send_flight_finished"], "The steering send flew from the composer")
    let note = XCTAttachment(string: "row visible within 0.1 s: \(visibleAtOnce); flight marks: \(flight)")
    note.name = "steered-send-flight"
    note.lifetime = .keepAlways
    add(note)
    XCTAssertTrue(app.staticTexts["Steering"].exists, "Steering waits in the transcript, labelled")
    XCTAssertFalse(app.buttons["queued-messages"].exists, "Only queued messages use the pill")
    XCTAssertEqual(app.images.matching(NSPredicate(format: "label ==[c] %@", "clock")).count, 0)
    capture("steered-send-dimmed")

    let pendingFrame = row.frame
    try await waitUntil(timeout: 10) { !self.app.staticTexts["Steering"].exists && row.exists }
    XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005)
    // The same bubble, promoted: its size holds as it moves up past Working; only its label above it leaves.
    XCTAssertEqual(row.frame.width, pendingFrame.width, accuracy: 1)
    XCTAssertEqual(row.frame.height, pendingFrame.height, accuracy: 1)
    capture("steered-send-promoted")
  }

  /// Sending never waits for the server: while the first message's POST is
  /// still being admitted, Send stays Send (no spinner), the second shows at
  /// once, and the server gets both, in order.
  func testASecondSendIsNotBlockedWhileTheFirstIsBeingAdmitted() async throws {
    struct Inbox: Decodable {
      struct Input: Decodable { var payload: Payload }
      struct Payload: Decodable { var text: String }
      var data: [Input]
    }
    try await startLab("tool-running")
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 6000])
    let first = "Use the staging bucket"
    let second = "Then check the share extension"
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    tap(message)
    message.typeText(first)
    let send = button("Send message")
    try await waitUntil(timeout: 3) { send.label == "Steer message" }
    tap(send)
    XCTAssertTrue(app.staticTexts[first].waitForExistence(timeout: 3))

    message.typeText(second)
    try await Task.sleep(for: .milliseconds(600))
    capture("send-while-first-in-flight")
    let inbox = try JSONDecoder().decode(Inbox.self, from: await fixture(path: "/api/session/ses_approval_root/inbox")).data
    XCTAssertTrue(inbox.isEmpty, "The first send is still being admitted")
    XCTAssertEqual(send.label, "Steer message", "Send isn't a spinner while the first send is on its way")
    XCTAssertTrue(send.isEnabled)
    tap(send)
    let row = app.staticTexts[second]
    XCTAssertTrue(row.waitForExistence(timeout: 3), "The second send shows at once")
    XCTAssertEqual((message.value as? String ?? "").contains(second), false, "The composer is clear")
    try await Task.sleep(for: .milliseconds(800))
    capture("second-send-shown")

    var texts: [String] = []
    for _ in 0..<250 {
      texts = (try? JSONDecoder().decode(Inbox.self, from: await fixture(path: "/api/session/ses_approval_root/inbox")).data.map(\.payload.text)) ?? []
      if texts.count == 2 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(texts, [first, second], "The server admits both, in the order they were sent")
    XCTAssertTrue(app.staticTexts[first].exists && row.exists)
    XCTAssertFalse(app.buttons["failed-send-retry"].exists)
    capture("both-sends-admitted")
  }

  func testQueuedSendOutsideNewestWindowDoesNotStickBelowLaterMessages() async throws {
    try await startLab("tool-running")
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 40])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("This message was sent first")
    tap(button("Send message"))
    let queued = app.staticTexts["This message was sent first"]
    XCTAssertTrue(queued.waitForExistence(timeout: 2))
    let tail = app.staticTexts["Queue tail message 040"]
    XCTAssertTrue(tail.waitForExistence(timeout: 12))
    try await waitUntil(timeout: 8) { !queued.exists }
    XCTAssertGreaterThan(try app.inkFraction(in: tail.frame), 0.005)
    capture("queue-delivered-outside-window")
    // The delivered prompt still belongs in history, once and before replies.
    for _ in 0..<15 {
      if queued.isHittable { break }
      transcriptList.swipeDown(velocity: .slow)
    }
    XCTAssertTrue(queued.isHittable)
    XCTAssertEqual(app.staticTexts.matching(identifier: "This message was sent first").count, 1)
    capture("queue-delivered-original-position")
  }

  func queueMessage(_ text: String) {
    let message = answerField(named: "Message")
    tap(message)
    message.typeText(text)
    let send = button("Send message")
    XCTAssertTrue(send.waitForExistence(timeout: 3))
    // The trailing control settles from Mic to Steer before it takes a hold.
    let settled = expectation(for: NSPredicate(format: "label == %@", "Steer message"), evaluatedWith: send)
    wait(for: [settled], timeout: 3)
    send.press(forDuration: 0.8)
    if !button("Queue").waitForExistence(timeout: 2) { send.press(forDuration: 1.0) }
    XCTAssertTrue(button("Queue").waitForExistence(timeout: 3))
    // A tap while the menu is still animating in dismisses it without a choice.
    Thread.sleep(forTimeInterval: 0.6)
    tap(button("Queue"))
  }

  func testQueuedPillCanBeInspectedAndSettlesWhileOpen() async throws {
    try await startLab("tool-running", launchArguments: interfaceStyleArguments("dark"))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 8000])
    queueMessage("Please keep the composer steady")
    let pill = app.buttons["queued-messages"]
    XCTAssertTrue(pill.waitForExistence(timeout: 4))
    tap(pill)
    XCTAssertTrue(app.navigationBars["Queued Messages"].waitForExistence(timeout: 3))
    let pending = app.descendants(matching: .any)["queued-message-list"].descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Please keep the composer steady")).firstMatch
    XCTAssertTrue(pending.waitForExistence(timeout: 3))
    XCTAssertTrue(pending.isHittable)
    XCTAssertGreaterThan(try app.inkFraction(in: pending.frame), 0.005)
    capture("queued-message-inspection")
    XCTAssertTrue(app.staticTexts["No Queued Messages"].waitForExistence(timeout: 12))
    tap(app.buttons["queued-messages-close"])
    XCTAssertFalse(pill.exists)
    XCTAssertTrue(app.staticTexts["Please keep the composer steady"].waitForExistence(timeout: 3))
    capture("queued-message-delivered")
  }

  /// A voice delegation reads as a Voice message: the voice agent's framing
  /// in a bubble wearing the waveform badge, right-aligned but set apart from
  /// the user's own bubble. The full prompt is a long press away.
  func testVoiceDelegationShowsAVoiceMessage() async throws {
    let prompt = "Voice delegation. Instruction is the user's own spoken words since the previous delegation.\n{\n  \"instruction\" : \"hey can you figure out why the upload test keeps failing on CI\",\n  \"transcript_delta\" : [\n    \"user: hey can you figure out why the upload test keeps failing on CI\",\n    \"assistant: Checking the upload test.\"\n  ],\n  \"voice\" : \"Checking the upload test.\"\n}"
    for appearance in ["dark", "light"] {
      app.terminate()
      try await reset(mode: "markdown")
      _ = try await fixture(path: "/lab/first-user", body: ["text": prompt])
      launch(arguments: interfaceStyleArguments(appearance))
      let openSessions = button("Open sessions")
      XCTAssertTrue(openSessions.waitForExistence(timeout: 20))
      tap(openSessions)
      let session = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH 'Session rendering lab'")).firstMatch
      XCTAssertTrue(session.waitForExistence(timeout: 15))
      tap(session)
      let message = app.descendants(matching: .any)["voice-message"]
      for _ in 0..<6 where !message.exists { app.swipeDown() }
      XCTAssertTrue(message.waitForExistence(timeout: 8))
      XCTAssertEqual(message.label, "Voice message")
      XCTAssertEqual(message.value as? String, "Checking the upload test.")
      XCTAssertGreaterThan(message.frame.midX, app.frame.midX, "Right-aligned like the user's own messages")
      XCTAssertGreaterThan(try app.inkFraction(in: message.frame), 0.005)
      XCTAssertFalse(text(containing: "Voice delegation.").exists, "The prompt's header stays out of the session")
      XCTAssertFalse(text(containing: "transcript_delta").exists)
      XCTAssertFalse(text(containing: "hey can you figure out").exists, "The user's words aren't shown for now")
      capture("voice-message-\(appearance)")
      message.press(forDuration: 1.0)
      XCTAssertTrue(app.buttons["Copy Full Message"].waitForExistence(timeout: 4))
      try await Task.sleep(for: .milliseconds(500))
      capture("voice-message-menu-\(appearance)")
      app.buttons["Copy Full Message"].tap()
    }
  }

  /// A Voice message wears its waveform badge in every state; the label
  /// above a waiting message says only Steering, and leaves on delivery while
  /// the bubble keeps its size. Captures each state in light and dark.
  func testSteeringVoiceMessagePromotesInPlace() async throws {
    let prompt = "Voice delegation. Instruction is the user's own spoken words since the previous delegation.\n{\n  \"instruction\" : \"check the upload test\",\n  \"transcript_delta\" : [\n    \"user: check the upload test\"\n  ],\n  \"voice\" : \"Checking the upload test.\"\n}"
    for appearance in ["light", "dark"] {
      try await startLab("tool-running", launchArguments: interfaceStyleArguments(appearance))
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true])
      // The Voice message leads the run of steering messages, so the run's one label is its own.
      _ = try await fixture(path: "/api/session/ses_approval_root/prompt", body: ["id": "msg_lab_voice_steer", "text": prompt, "delivery": "steer"])
      _ = try await fixture(path: "/api/session/ses_approval_root/prompt", body: ["id": "msg_lab_plain_steer", "text": "Use the staging bucket", "delivery": "steer"])
      let message = app.descendants(matching: .any)["voice-message"]
      XCTAssertTrue(message.waitForExistence(timeout: 8))
      try await waitUntil(timeout: 4) { (message.value as? String) == "Checking the upload test., Steering" }
      XCTAssertEqual(message.label, "Voice message")
      XCTAssertTrue(app.staticTexts["Use the staging bucket"].exists)
      try await waitUntilAboveComposer(message)
      let pending = message.frame
      let pendingBubble = try XCTUnwrap(try paintedBubbleEdges(in: pending))
      XCTAssertGreaterThan(try app.inkFraction(in: message.frame), 0.005)
      capture("voice-steering-pending-\(appearance)")

      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0])
      try await waitUntil(timeout: 6) { (message.value as? String) == "Checking the upload test." }
      try await waitUntil(timeout: 6) { !self.app.staticTexts["Steering"].exists }
      try await waitUntilAboveComposer(message)
      // The same bubble, delivered: only the Steering label above it left.
      // Measured in pixels: the element's accessibility frame sometimes
      // reports the pending row 8 pt wider than it paints.
      let delivered = try XCTUnwrap(try paintedBubbleEdges(in: message.frame))
      XCTAssertEqual(delivered.lowerBound, pendingBubble.lowerBound, accuracy: 1)
      XCTAssertEqual(delivered.upperBound, pendingBubble.upperBound, accuracy: 1)
      XCTAssertEqual(message.frame.maxX, pending.maxX, accuracy: 1)
      XCTAssertLessThan(message.frame.height, pending.height)
      capture("voice-steering-delivered-\(appearance)")
    }
  }

  /// The Working line never offers Move to Background
  /// (`MoveToBackground.showsManualAction` is off): past the three seconds
  /// a blocking watcher used to wait, there's no action on the line.
  func testWorkingLineDoesNotOfferMoveToBackground() async throws {
    try await startLab("move-background", launchArguments: interfaceStyleArguments("dark"))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 10))
    XCTAssertTrue(workingLine.waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(4))
    XCTAssertTrue(workingLine.exists, "Still blocked on the watcher")
    XCTAssertFalse(app.descendants(matching: .any)["move-to-background"].exists)
    XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Move to Background")).firstMatch.exists)
    XCTAssertEqual(capsule.label, "1 subagent · 1 shell", "The watcher stays in the foreground")
    capture("working-line-no-move-to-background-dark")
  }

  func testSteeringMovesABlockingShellToTheBackgroundAndRuns() async throws {
    try await startLab("move-background", launchArguments: interfaceStyleArguments("dark"))
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 10))
    XCTAssertEqual(capsule.label, "1 subagent · 1 shell")
    try await Task.sleep(for: .seconds(3.5))
    XCTAssertFalse(app.descendants(matching: .any)["move-to-background"].exists)
    try await waitUntilStill([capsule])

    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Check the failing snapshot first")
    let send = button("Send message")
    XCTAssertEqual(send.label, "Steer message")
    tap(send)

    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
    let reply = text(containing: "Checking the failing snapshot assertion now")
    XCTAssertTrue(reply.waitForExistence(timeout: 8))
    XCTAssertFalse(app.staticTexts["Steering"].exists, "The steering message was taken and promoted")
    capture("auto-background-steer-dark")
  }

  func testSteerByDefaultAndQueueFromSendMenu() async throws {
    struct Inbox: Decodable {
      struct Input: Decodable { var delivery: String }
      var data: [Input]
    }
    for appearance in ["light", "dark"] {
      for queued in [false, true] {
        try await startLab("tool-running", launchArguments: interfaceStyleArguments(appearance))
        _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 10000])
        let message = answerField(named: "Message")
        tap(message)
        message.typeText(queued ? "Do this afterwards" : "Use this approach")
        let send = button("Send message")
        XCTAssertEqual(send.label, "Steer message")
        if queued {
          send.press(forDuration: 0.8)
          XCTAssertTrue(button("Queue").waitForExistence(timeout: 3))
          capture("send-delivery-menu-\(appearance)")
          try await Task.sleep(for: .milliseconds(600))
          tap(button("Queue"))
        } else {
          tap(send)
        }
        // Queued waits in the pill; steering is a labelled row in the transcript.
        let pending = queued ? app.buttons["queued-messages"] : app.staticTexts["Steering"]
        XCTAssertTrue(pending.waitForExistence(timeout: 6))
        if queued { XCTAssertEqual(pending.label, "1 queued message") }
        try await waitUntil(timeout: 3) { !self.button("Sending message").exists }
        // The row shows from local state at once; the fixture admits a prompt
        // sent during a run two seconds later (`admissionDelayMs`).
        var inbox = Inbox(data: [])
        let deadline = ContinuousClock.now + .seconds(6)
        while inbox.data.isEmpty, ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(200))
          inbox = try JSONDecoder().decode(Inbox.self, from: await fixture(path: "/api/session/ses_approval_root/inbox"))
        }
        XCTAssertEqual(inbox.data.map(\.delivery), [queued ? "queue" : "steer"])
        XCTAssertEqual(message.value as? String, "")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        capture("delivery-\(queued ? "queue" : "steer")-\(appearance)")
      }
    }
  }

  func testTranscriptPagingAndSendVideoJourney() async throws {
    try await startLab("history")
    let latestMessage = try await pageToOldest()
    try await returnToLatest(latestMessage)
    try await sendAndAwaitStreamedReply("Show the streamed reply")
  }

  private func pageToOldest() async throws -> XCUIElement {
    let latestMessage = app.staticTexts["History message 240"]
    XCTAssertTrue(latestMessage.waitForExistence(timeout: 10))
    let oldestMessage = app.staticTexts["History message 001"]
    for _ in 0..<100 {
      if oldestMessage.exists && oldestMessage.isHittable { break }
      transcriptList.swipeDown(velocity: .fast)
    }
    XCTAssertTrue(oldestMessage.isHittable, "Cursor paging must reach message 001, beyond the former 200-message cap")
    XCTAssertFalse(app.staticTexts["Loading earlier messages…"].exists, "Exhausted history has no top status row")
    XCTAssertEqual(app.activityIndicators.count, 0)
    capture("history-oldest")
    return latestMessage
  }

  private func returnToLatest(_ latestMessage: XCUIElement, draft: String? = nil) async throws {
    let message = answerField(named: "Message")
    if let draft {
      message.tap()
      message.typeText(draft)
    }
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    tap(latest)
    try await waitUntil(timeout: 8) { !latest.exists && latestMessage.isHittable }
    if let draft { XCTAssertEqual(message.value as? String, draft) }
    capture("history-latest-keyboard")
  }

  /// Sends from the bottom: the bubble rests above the composer and the
  /// reply streams below it, followed to its end.
  func sendAndAwaitStreamedReply(_ text: String) async throws {
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.typeText(text)
    tap(button("Send message"))

    let sent = app.staticTexts[text]
    XCTAssertTrue(sent.exists || sent.waitForExistence(timeout: 1))
    try await Task.sleep(for: .milliseconds(800))
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(sent.frame.maxY, composer.frame.minY + 1, "The sent bubble rests above the composer")
    capture("send-landed")

    // Quiet while the reply streams; see the arrivals test.
    try await Task.sleep(for: .seconds(6))
    let final = app.staticTexts["Final streamed message"]
    try await waitUntil(timeout: 8) { final.exists }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertLessThanOrEqual(final.frame.maxY, composer.frame.minY + 1, "The reply is followed to its end")
    XCTAssertFalse(button("Scroll to latest").exists, "Following never leaves the reader behind")
    capture("send-reply-followed")
  }

  func testVisibleSessionAcknowledgesServerIdle() async throws {
    try await startLab("intro")
    try await waitForViewedCheckpoint("intro")
    try await reset(mode: "markdown")
    try await waitForViewedCheckpoint("markdown")
  }

  func waitForViewedCheckpoint(_ checkpoint: String) async throws {
    struct State: Decodable {
      var checkpoint: String
      var generation: Int64
      var viewed: [String: Int64]
    }
    for _ in 0..<80 {
      let state = try JSONDecoder().decode(State.self, from: await fixture(path: "/lab/state"))
      if state.checkpoint == checkpoint, state.viewed["ses_approval_root"] == 1789440000000 + state.generation { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Visible checkpoint did not acknowledge its server idle watermark: \(checkpoint)")
  }

  /// Opt-in capture study run by `tools/session-review/capture.py`, which sets
  /// `OPENCODE_LAB_CHECKPOINT` to one checkpoint, or empty for all of them.
  func testCaptureReviewGallery() async throws {
    guard let selected = ProcessInfo.processInfo.environment["OPENCODE_LAB_CHECKPOINT"] else {
      throw XCTSkip("Set OPENCODE_LAB_CHECKPOINT (empty for every checkpoint) to capture the review gallery")
    }
    try await startLab("intro")
    let prose = text(containing: "I found the layout issue")
    XCTAssertTrue(prose.waitForExistence(timeout: 10))
    capture("review-intro-start")
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("How does the composer feel?")
    capture("review-intro-end")
    message.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "How does the composer feel?".count))
    tap(prose)

    for checkpoint in ["markdown", "compaction", "tool-running", "tool-completed", "permission", "question", "complete", "error", "long", "subagent", "history"] {
      if !selected.isEmpty && selected != checkpoint { continue }
      if checkpoint == "question" || checkpoint == "complete" {
        try await reset(mode: "intro")
        try await waitUntil(timeout: 10) { !self.requestDock.exists }
      }
      if checkpoint == "history" {
        try await startLab(checkpoint)
      } else {
        try await reset(mode: checkpoint)
      }
      if checkpoint == "permission" || checkpoint == "question" {
        try await waitForRequestDock()
        capture("review-\(checkpoint)-start")
        if checkpoint == "question" {
          try answerQuestion("Spacing, keyboard behavior, and tool readability")
        } else {
          app.swipeUp()
        }
      } else {
        let marker: String
        switch checkpoint {
        case "markdown": marker = "What I would change"
        case "compaction": marker = "Context compacted"
        case "tool-running", "tool-completed": marker = "Used 1 tool"
        case "subagent": marker = "Used 1 tool"
        case "history": marker = "History message 240"
        case "error": marker = "The layout check failed."
        case "complete": marker = "Ready to review"
        default: marker = "Detail 12"
        }
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", marker)).firstMatch
        let control = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", marker)).firstMatch
        try await waitUntil(timeout: 10) { text.exists || control.exists }
        // Let normal native scrolling expose the newest checkpoint contents.
        app.swipeUp()
        capture("review-\(checkpoint)-start")
        if checkpoint.hasPrefix("tool-") || checkpoint == "error" {
          let group = button("Used 1 tool")
          if group.exists && (group.value as? String)?.hasPrefix("Collapsed") == true { tap(group) }
          // An open row hides its one-line command, so match the tool name.
          let shell = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Shell")).firstMatch
          if shell.exists && (shell.value as? String) != "Expanded" { tap(shell) }
          app.swipeUp()
        } else if checkpoint == "subagent" {
          tap(button("Used 1 tool"))
        } else {
          app.swipeDown()
          app.swipeUp()
        }
      }
      capture("review-\(checkpoint)-end")
    }
  }

  func testSessionCheckpointsRenderAndRewind() async throws {
    try await startLab("intro")
    let prose = text(containing: "I found the layout issue")
    XCTAssertTrue(prose.waitForExistence(timeout: 10))
    capture("lab-01-intro")

    try await reset(mode: "markdown")
    let heading = text(containing: "What I would change")
    XCTAssertTrue(heading.waitForExistence(timeout: 10))
    capture("lab-02-markdown")

    try await reset(mode: "tool-running")
    let tool = button("Used 1 tool")
    try await waitUntil(timeout: 10) {
      tool.exists
    }
    capture("lab-03-tool-running")

    try await reset(mode: "question")
    try await waitForRequestDock()
    capture("lab-04-question")

    try await reset(mode: "intro")
    try await waitUntil(timeout: 10) { !heading.exists && prose.exists }
    capture("lab-05-rewound")
  }

  /// Verifies that workload replay drives the session drawer (multiple root
  /// sessions and running indicators) and a busy session with live streaming
  /// events. `TEST_RUNNER_WORKLOAD_REPLAY_FILE` selects a specific recording.
  func testWorkloadReplayDrivesDrawerAndBusySession() async throws {
    struct ReplayInfo: Decodable {
      var primaryRootSessionID: String
      var rootSessionCount: Int
      var totalSessionCount: Int
      var activeSessionCount: Int
    }
    let env = ProcessInfo.processInfo.environment
    let replayFile = env["WORKLOAD_REPLAY_FILE"] ?? env["TEST_RUNNER_WORKLOAD_REPLAY_FILE"]
    var resetBody: [String: Any] = ["speed": 2.0, "loop": true, "action": "reset"]
    if let replayFile, !replayFile.isEmpty {
      resetBody["file"] = replayFile
    }
    app.terminate()
    let infoData = try await fixture(path: "/lab/replay", body: resetBody)
    let info = try JSONDecoder().decode(ReplayInfo.self, from: infoData)
    XCTAssertGreaterThanOrEqual(info.rootSessionCount, 3)

    launch(arguments: interfaceStyleArguments("dark"))
    let openSessions = button("Open sessions")
    XCTAssertTrue(openSessions.waitForExistence(timeout: 20))
    try await openDrawer()
    try await Task.sleep(for: .milliseconds(800))

    let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "drawer-session-row-"))
    XCTAssertGreaterThanOrEqual(rows.count, 3, "Drawer should list replayed root sessions")
    try await saveReplayCapture("replay-drawer")

    let targetRow = drawerRow(info.primaryRootSessionID)
    if targetRow.exists && targetRow.isHittable {
      tap(targetRow)
    } else {
      tap(firstDrawerRow)
    }
    try await waitUntil(timeout: 10) { !self.firstDrawerRow.isHittable }
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 10) { self.transcriptList.cells.count > 0 }

    var startBody: [String: Any] = ["speed": 2.0, "loop": true, "action": "start"]
    if let replayFile, !replayFile.isEmpty {
      startBody["file"] = replayFile
    }
    _ = try await fixture(path: "/lab/replay", body: startBody)
    try await Task.sleep(for: .seconds(2.5))
    XCTAssertEqual(app.state, .runningForeground)
    XCTAssertGreaterThan(transcriptList.cells.count, 0)
    try await saveReplayCapture("replay-busy-session")

    _ = try await fixture(path: "/lab/replay", body: ["action": "stop"])
  }

  private func saveReplayCapture(_ name: String) async throws {
    capture(name)
    let png = XCUIScreen.main.screenshot().pngRepresentation.base64EncodedString()
    _ = try await fixture(path: "/lab/capture", body: ["name": name, "png": png])
  }

  /// Selecting text in an assistant reply offers Quote next to Copy in the
  /// edit menu, inserts a Markdown blockquote into the composer with the caret
  /// ready on a new line, clears the selection, and keeps the quoted prose
  /// visible above the composer and keyboard.
  func testQuotingAssistantReplyInsertsBlockquoteIntoComposer() async throws {
    try await startLab("markdown", launchArguments: interfaceStyleArguments("dark"))
    let heading = app.staticTexts["A small example"]
    let prose = app.staticTexts["The fixture controls the conversation. You are looking at the actual native renderer."]
    XCTAssertTrue(heading.waitForExistence(timeout: 10))
    XCTAssertTrue(prose.waitForExistence(timeout: 10))
    try await waitUntilStill([heading, prose])

    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertTrue(composer.waitForExistence(timeout: 5))

    let copyItem = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
    let quoteItem = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Quote")).firstMatch

    try await markSyncPoint()
    prose.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.3)).press(forDuration: 1.0)
    if LabCompare.side == "before" {
      XCTAssertTrue(copyItem.waitForExistence(timeout: 4))
      try await Task.sleep(for: .milliseconds(1600))
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.2)).tap()
      try await Task.sleep(for: .milliseconds(600))
      try await markSyncEnd()
      return
    }

    XCTAssertTrue(copyItem.waitForExistence(timeout: 4), "Selecting assistant reply text shows Copy")
    XCTAssertTrue(quoteItem.waitForExistence(timeout: 4), "Selecting assistant reply text shows Quote")
    XCTAssertGreaterThan(quoteItem.frame.minX, copyItem.frame.minX, "Quote sits next to Copy in the edit menu")
    try await Task.sleep(for: .milliseconds(600))
    capture("assistant-quote-edit-menu")

    tap(quoteItem)
    try await waitUntil(timeout: 3) { !quoteItem.exists && !copyItem.exists }
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4), "Quoting focuses the composer")
    try await waitUntilStill([prose, composer])

    let firstDraft = (message.value as? String) ?? ""
    XCTAssertTrue(firstDraft.hasPrefix("> "), "Composer draft starts with a Markdown blockquote: \(firstDraft.debugDescription)")
    XCTAssertTrue(firstDraft.hasSuffix("\n\n"), "Blockquote is followed by a blank line ready for the reply: \(firstDraft.debugDescription)")
    XCTAssertLessThanOrEqual(prose.frame.maxY, composer.frame.minY + 2, "The quoted prose stays visible above the composer and keyboard")

    message.typeText("Agreed.")
    try await waitUntil(timeout: 3) { ((message.value as? String) ?? "").hasSuffix("\n\nAgreed.") }
    try await Task.sleep(for: .milliseconds(500))
    capture("assistant-quote-composer-filled")

    let sendButton = button("Send message")
    XCTAssertTrue(sendButton.waitForExistence(timeout: 3))
    tap(sendButton)
    let sentReply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Agreed.")).firstMatch
    XCTAssertTrue(sentReply.waitForExistence(timeout: 5), "Sending delivers the quoted blockquote and reply into the transcript")
    try await Task.sleep(for: .milliseconds(600))
    capture("assistant-quote-sent")
    try await markSyncEnd()
  }
}

/// Public Beta reports from the TestFlight launch (opencode-ios #59, #61).
@MainActor
final class BetaFeedbackLabTests: SessionLabUITestCase {
  private var keyboard: XCUIElement { app.keyboards.firstMatch }

  /// #59: with the composer focused, opening the drawer and then Settings
  /// must leave the keyboard down rather than raise it over Settings.
  func testSettingsFromTheDrawerKeepsTheKeyboardDown() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    let field = answerField(named: "Message")
    tap(field)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The composer's keyboard is up")
    // The keys stay held beside the open drawer (`DrawerKeyboardHold`).
    try await openDrawer()
    tapDrawerFooter(app.buttons["Settings"])
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    // Give a returning keyboard time to finish rising.
    try await Task.sleep(for: .seconds(2))
    capture("settings-from-drawer")
    let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).allElementsBoundByIndex
    XCTAssertFalse(keyboard.exists, "No keyboard over Settings; focus: \(focused.map { "\($0.elementType.rawValue) \($0.identifier) \($0.label)" })")
    // Back returns to the open drawer, still without the keyboard.
    tap(settingsBackButton)
    try await waitUntil { !self.app.navigationBars["Settings"].exists }
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(firstDrawerRow.isHittable, "Back returns to the open drawer")
    XCTAssertFalse(keyboard.exists, "No keyboard over the drawer after Back")
  }

  /// #61: a selection handle's drag adjusts the selection; it never becomes
  /// the drawer's pan, even though the finger never rested first. The
  /// tester's composer held a pasted block, so it scrolled.
  func testDraggingASelectionHandleDoesNotOpenTheDrawer() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    let field = answerField(named: "Message")
    tap(field)
    field.typeText(Array(repeating: "Several words fill the composer past its cap so it scrolls.", count: 6).joined(separator: " "))
    try await Task.sleep(for: .seconds(1))
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).doubleTap()
    try await Task.sleep(for: .seconds(1))
    capture("selection-handles")
    let knob = try XCTUnwrap(try selectionEndKnob(near: field.frame), "The selection shows its end handle")
    let handle = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: knob.x, dy: knob.y))
    handle.press(forDuration: 0.05, thenDragTo: handle.withOffset(CGVector(dx: 140, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await Task.sleep(for: .seconds(1))
    capture("after-handle-drag")
    XCTAssertFalse(firstDrawerRow.isHittable, "The handle's drag doesn't open the drawer")
  }

  /// The end handle's knob: the lowest cluster of solid tint blue around `frame`.
  private func selectionEndKnob(near frame: CGRect) throws -> CGPoint? {
    let pixels = try app.screenPixels()
    var points: [CGPoint] = []
    for y in stride(from: frame.minY - 24, through: frame.maxY + 24, by: 1) {
      for x in stride(from: frame.minX - 8, through: frame.maxX + 8, by: 1) {
        guard let c = pixels.rgb(at: CGPoint(x: x, y: y)) else { continue }
        if c.b > 200, c.r < 60, (90...150).contains(c.g) { points.append(CGPoint(x: x, y: y)) }
      }
    }
    guard let lowest = points.map(\.y).max() else { return nil }
    let knob = points.filter { $0.y >= lowest - 10 }
    guard !knob.isEmpty else { return nil }
    return CGPoint(x: knob.map(\.x).reduce(0, +) / CGFloat(knob.count), y: knob.map(\.y).reduce(0, +) / CGFloat(knob.count))
  }
}

/// D-27 C: Settings pushes full screen from the right over the open drawer
/// and the session; its pages push further, and Back or the edge swipe
/// returns to the drawer exactly as it was.
@MainActor
final class SettingsPushLabTests: SessionLabUITestCase {
  private var settingsBar: XCUIElement { app.navigationBars["Settings"] }

  private func covered(_ element: XCUIElement) -> Bool { !(element.exists && element.isHittable) }

  /// A drag from the screen's leading edge, released moving or after a rest.
  private func edgeSwipe(to x: CGFloat, velocity: XCUIGestureVelocity = .default, hold: TimeInterval = 0) {
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.55))
    let end = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.55))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: hold)
  }

  func testSettingsPushesOverTheDrawerAndBackReturnsToIt() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab")
    try await openDrawer()
    let row = firstDrawerRow
    let newSession = button("New Session")
    try await waitUntilStill([row, newSession])
    let rowFrame = row.frame, newSessionFrame = newSession.frame
    capture("settings-push-0-drawer")

    // Settings pushes full screen over the drawer: its bar sits at the top,
    // not on a sheet, and nothing of the drawer can be touched.
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    capture("settings-push-1-settings")
    XCTAssertLessThan(settingsBar.frame.minY, 80, "Settings is pushed full screen, not presented as a sheet")
    XCTAssertTrue(covered(row), "The drawer waits beneath Settings")
    XCTAssertFalse(app.buttons["Done"].exists, "Back replaces Done")
    XCTAssertTrue(settingsBackButton.exists)

    // The drawer's own pan doesn't fire over Settings (dragged below its
    // rows, where a drag can't select one).
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.8))
      .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.8)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(settingsBar.exists, "A leftward drag over Settings doesn't move the drawer")

    // A page pushes further; Back twice returns to the drawer.
    tap(app.buttons["settings-experimental"])
    let advanced = app.navigationBars["Experimental"]
    XCTAssertTrue(advanced.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    capture("settings-push-2-experimental")
    tap(advanced.buttons.firstMatch)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await waitUntil { !advanced.exists }
    tap(settingsBackButton)
    try await waitUntil { !self.settingsBar.exists && !self.covered(row) }
    try await waitUntilStill([row, newSession])
    XCTAssertEqual(row.frame, rowFrame, "Back returns to the drawer exactly as it was")
    XCTAssertEqual(newSession.frame, newSessionFrame)
    capture("settings-push-3-back-to-drawer")

    // A short drag that rests before letting go springs back to Settings.
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    edgeSwipe(to: 0.3, velocity: .slow, hold: 0.4)
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertTrue(settingsBar.exists, "A short, resting drag settles back on Settings")
    XCTAssertTrue(covered(row))

    // The edge swipe back follows the finger and returns to the drawer.
    edgeSwipe(to: 0.85)
    try await waitUntil { !self.settingsBar.exists }
    try await waitUntilStill([row, newSession])
    XCTAssertEqual(row.frame, rowFrame, "The swipe back returns to the drawer exactly as it was")
    XCTAssertTrue(row.isHittable)
    capture("settings-push-4-swiped-back")
  }

  /// Under Reduce Motion Settings cross-fades in place, with its own Back.
  func testSettingsCrossFadesUnderReduceMotion() async throws {
    try await start(mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: ["-lab-reduce-motion", "YES"])
    try await openDrawer()
    let row = firstDrawerRow
    try await waitUntilStill([row])
    let rowFrame = row.frame
    tap(button("Settings"))
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    XCTAssertLessThan(settingsBar.frame.minY, 80)
    try await Task.sleep(for: .milliseconds(600))
    capture("settings-push-reduce-motion")
    XCTAssertTrue(covered(row))
    tap(app.buttons["settings-experimental"])
    let advanced = app.navigationBars["Experimental"]
    XCTAssertTrue(advanced.waitForExistence(timeout: 5))
    tap(advanced.buttons.firstMatch)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    tap(settingsBackButton)
    try await waitUntil { !self.settingsBar.exists }
    try await waitUntilStill([row])
    XCTAssertEqual(row.frame, rowFrame)
    XCTAssertTrue(row.isHittable)
  }
}
