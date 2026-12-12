import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  func testTranscriptGrowthStaysPinnedToLatest() async throws {
    try await startLab("intro", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    try await waitForViewedCheckpoint("intro")
    try await reset(mode: "long")
    let last = app.staticTexts["Detail 12"]
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { last.isHittable && !self.button("Scroll to latest").exists }
    _ = try await fixture(
      path: "/lab/window-stream",
      body: ["durationMs": 10000, "intervalMs": 100]
    )
    for _ in 0..<100 {
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertFalse(button("Scroll to latest").exists, "Following mode should stay pinned during streaming")
    }
    // The last update may land just as the loop ends, still gliding in: the
    // end is where it comes to rest.
    let final = text(containing: "Window stream update 100")
    try await waitUntilAboveComposer(final, timeout: 3)
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("transcript-growth-bottom")
  }

  /// A user message from elsewhere, Working, a growing "Used N Shell" group
  /// and a streamed reply arrive while the reader follows the bottom: every
  /// one lands above the composer and the reader never stops following.
  /// `-lab-scroll-trace` logs the per-frame offsets the glide is judged by.
  func testArrivalsWhileFollowingStayPinnedToLatest() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    let last = app.staticTexts["Detail 12"]
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { last.isHittable && !self.button("Scroll to latest").exists }
    try await Task.sleep(for: .seconds(1))
    _ = try await fixture(path: "/lab/arrivals", body: ["intervalMs": 900])
    // Accessibility queries stall the app's main thread; stay quiet while
    // the rows arrive so the recorded motion is the app's own.
    try await Task.sleep(for: .seconds(8))
    let composer = app.descendants(matching: .any)["session-composer"]
    let final = text(containing: "Nothing else needs attention")
    try await waitUntil(timeout: 5) { final.exists && final.isHittable }
    XCTAssertFalse(button("Scroll to latest").exists, "Arrivals must not leave the following reader behind")
    XCTAssertTrue(app.staticTexts["Can you also check the release notes?"].exists)
    XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Used 2 tools")).firstMatch.isHittable)
    XCTAssertLessThan(final.frame.maxY, composer.frame.minY + 1)
    XCTAssertGreaterThan(try app.inkFraction(in: final.frame), 0.005)
    capture("arrivals-following-final")
    assertArrivalsGrowIn("arrivals")
  }

  /// Streamed text keeps its lines with a clear run of zero-width
  /// characters after it, drawn on a layer VoiceOver never reads: each
  /// paragraph is one accessible text of just its words, while it streams,
  /// while the run goes on, and once the run ends and it settles.
  func testStreamedTextReadsWithoutTheLineHold() async throws {
    try await startLab("long", launchArguments: windowAppearanceArguments)
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/turn", body: ["intervalMs": 800])
    let hold = CharacterSet(charactersIn: "\u{200B}\u{2060}")
    @discardableResult func check(_ fragment: String) -> Bool {
      let matches = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fragment)).allElementsBoundByIndex
      for match in matches {
        XCTAssertNil(match.label.rangeOfCharacter(from: hold), "“\(fragment)…” reads the line hold: \(match.label.unicodeScalars.map { String($0.value, radix: 16) }.suffix(14))")
      }
      XCTAssertLessThanOrEqual(matches.count, 1, "The held copy of “\(fragment)…” is hidden from VoiceOver")
      return !matches.isEmpty
    }
    var seenWhileRunning = 0
    let until = Date().addingTimeInterval(12)
    repeat {
      if check("Both release checks") { seenWhileRunning += 1 }
      check("nothing else needs")
      try await Task.sleep(for: .milliseconds(200))
    } while Date() < until
    XCTAssertGreaterThan(seenWhileRunning, 0, "The streamed paragraph was read during the run")
    try await waitForLabStreamToEnd()
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(check("Both release checks"))
    XCTAssertTrue(check("nothing else needs"))
  }

  /// One turn's every kind of arrival reaches a following reader: a user
  /// message from elsewhere with Working, a Used N group growing from 1 to 2,
  /// streamed text, an image collage, a notice folding into the group, and
  /// the reply's end. Each grows in from the bottom.
  func testATurnsArrivalsGrowInFromTheBottom() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/turn", body: ["intervalMs": 800])
    // Quiet while the rows arrive; see the arrivals test.
    try await Task.sleep(for: .seconds(13))
    try await waitForLabStreamToEnd()
    let final = text(containing: "nothing else needs attention")
    try await waitUntil(timeout: 5) { final.exists && final.isHittable }
    try await Task.sleep(for: .seconds(1))
    XCTAssertFalse(button("Scroll to latest").exists, "Arrivals must not leave the following reader behind")
    XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Open tool image")).firstMatch.exists)
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap)
    XCTAssertGreaterThan(try app.inkFraction(in: final.frame), 0.005, "The last line grew in but isn't painted")
    capture("turn-arrivals-final")
    assertSmoothScroll("turn")
    assertArrivalsGrowIn("turn")
    // When history settles the turn, rows the reader saw keep their identity
    // and reconfigure: the read's Used N row isn't deleted and grown back.
    // Only a reply's end may leave: the notice is shown inside the read's
    // group from the start, never as its own Updates row.
    let data = try await fixture(path: "/lab/state")
    let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let marks = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
    let snapshots = marks.filter { $0["name"] as? String == "transcript_snapshot" }
    let read = "group-msg_lab_turn_image-tool-call_lab_turn_read"
    let noticeRow = "group-msg_lab_turn_notice"
    // The turn's rows in each snapshot, with refreshes between them.
    let trace = marks.compactMap { mark -> String? in
      let name = mark["name"] as? String ?? ""
      if name.hasPrefix("refresh_end") { return "\(mark["t"] ?? "") \(name)" }
      guard name == "transcript_snapshot", let order = mark["order"] as? [String] else { return nil }
      let vanished = mark["vanished"] as? [String] ?? []
      return "\(mark["t"] ?? "") \(order.suffix(6).joined(separator: " | "))\(vanished.isEmpty ? "" : " — vanished \(vanished)")"
    }
    let traceAttachment = XCTAttachment(string: trace.joined(separator: "\n"))
    traceAttachment.name = "turn-snapshot-trace"
    traceAttachment.lifetime = .keepAlways
    add(traceAttachment)
    print("[TurnSnapshots]\n" + trace.joined(separator: "\n"))
    let strays = snapshots.filter { ($0["ids"] as? [String] ?? []).contains(noticeRow) }
    XCTAssertEqual(strays.count, 0, "The notice showed as its own row in \(strays.count) snapshots before joining the read's group")
    XCTAssertTrue(marks.contains { ["refresh_end(settlement)", "refresh_end(runState)"].contains($0["name"] as? String) },
                  "History never settled the turn")
    // The settled transcript (the reply's end is there) still has the read's row.
    let settled = try XCTUnwrap(snapshots.last?["ids"] as? [String])
    XCTAssertTrue(settled.contains("reply-end-msg_lab_turn_image-text-0"), "The last snapshot isn't the settled turn: \(settled)")
    XCTAssertTrue(settled.contains(read), "The read's row lost its identity at settlement: \(settled)")
    let vanished = snapshots.flatMap { $0["vanished"] as? [String] ?? [] }
      .filter { !$0.hasPrefix("reply-end-") }
    XCTAssertEqual(vanished, [], "Rows on screen left at settlement")
    // Growing rows fade out at their edge instead of a hard clip, and the
    // settled transcript keeps no mask.
    let masked = try XCTUnwrap(scrollTraceCount("masked n"), "No mask trace")
    XCTAssertGreaterThan(masked, 10, "A growing row's edge was never soft")
    XCTAssertEqual(scrollTraceCount("now"), 0, "A settled row kept its mask")
    // Streamed text still arrives in pieces that each fade in.
    let words = try XCTUnwrap(scrollTraceCount("words n"), "No word trace")
    XCTAssertGreaterThanOrEqual(words, 8, "Streamed text no longer fades in as it arrives")
  }

  /// A whole number after `key ` in the `-lab-scroll-trace` value.
  private func scrollTraceCount(_ key: String) -> Int? {
    let value = transcriptList.value as? String ?? ""
    guard let range = value.range(of: key + " ") else { return nil }
    return Int(value[range.upperBound...].prefix { $0.isNumber })
  }

  /// Jump to latest while a turn's rows keep arriving: rows don't grow under
  /// the jump, which lands exactly on the end, and following resumes.
  func testJumpToLatestMidTurnLandsOnTheEnd() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/turn", body: ["intervalMs": 500])
    try await Task.sleep(for: .seconds(2))
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 500)), withVelocity: .slow, thenHoldForDuration: 0.5)
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    tap(button("Scroll to latest"))
    try await Task.sleep(for: .seconds(1.5))
    reportFollowStats("jump-mid-turn")
    let jump = try XCTUnwrap(followStats("jump"))
    XCTAssertEqual(jump.count, 1, "The jump reached the end")
    // Rows landing under the glide lengthen it by up to 0.2 s.
    XCTAssertLessThanOrEqual(jump.max, 1_000, "Jump to latest must land promptly")
    try await waitForLabStreamToEnd()
    let final = text(containing: "nothing else needs attention")
    try await waitUntilAboveComposer(final, timeout: 5)
    // The read's image can load as the turn ends. While its row grows in, the
    // mosaic's accessibility frame is already full height over the text below,
    // and XCTest fails a hittability query there instead of answering false.
    let mosaic = app.descendants(matching: .any)["tool-image-mosaic"]
    try await waitUntil(timeout: 5) { !(mosaic.exists && mosaic.frame.intersects(final.frame)) && final.isHittable }
    try await Task.sleep(for: .seconds(1))
    XCTAssertFalse(button("Scroll to latest").exists)
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap)
    XCTAssertEqual(trailingSpace(), 0)
    capture("jump-mid-turn-final")
  }

  /// One reply taller than the screen is a catch-up: it lands on its end at
  /// once rather than growing in for longer than a glide.
  func testATallArrivalLandsOnItsEnd() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/tall-arrival", body: [:])
    let end = text(containing: "The tall arrival ends here")
    let composer = app.descendants(matching: .any)["session-composer"]
    try await waitUntil(timeout: 2) { end.exists && end.isHittable && end.frame.maxY <= composer.frame.minY + 1 }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertFalse(button("Scroll to latest").exists)
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap)
    XCTAssertGreaterThan(try app.inkFraction(in: end.frame), 0.005)
    capture("tall-arrival-landed")
  }

  /// While following, no arrival moves the last visible row's top by more
  /// than 2 pt beyond its previous frame's movement: it grows in, it
  /// doesn't jump. The `-lab-scroll-trace` value carries the worst case,
  /// and each arrival's, by kind.
  private func assertArrivalsGrowIn(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
    let value = transcriptList.value as? String ?? ""
    let arrivals = value.range(of: "; arrivals ").map { String(value[$0.upperBound...]) } ?? ""
    print("[ArrivalTable] \(name): \(arrivals)")
    let attachment = XCTAttachment(string: "\(name): \(value)")
    attachment.name = "arrival-table-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    guard let range = value.range(of: "; tail "),
          let tail = Double(value[range.upperBound...].prefix { $0 == "." || $0.isNumber }) else {
      return XCTFail("No tail measurement in \(value)", file: file, line: line)
    }
    XCTAssertLessThanOrEqual(tail, 2, "\(name): an arrival jumped the last row \(tail) pt in one frame (\(arrivals))", file: file, line: line)
  }

  /// A steering message sent mid-run joins the bottom of a following
  /// transcript and promotes in place without leaving the bottom.
  func testSteeringWhileFollowingStaysPinnedToLatest() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    let last = app.staticTexts["Detail 12"]
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { last.isHittable && !self.button("Scroll to latest").exists }
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 15000])
    let tool = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Used 1 tool")).firstMatch
    try await waitUntil(timeout: 5) { tool.exists && tool.isHittable }
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Steer toward the release notes")
    let send = button("Send message")
    try await waitUntil(timeout: 3) { send.label == "Steer message" }
    tap(send)
    // Quiet while the row arrives and promotes; see the arrivals test.
    try await Task.sleep(for: .seconds(6))
    let row = app.staticTexts["Steer toward the release notes"]
    try await waitUntil(timeout: 4) { row.exists && !self.app.staticTexts["Steering"].exists }
    XCTAssertTrue(row.isHittable)
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("steering-following-promoted")
  }

  func testMarkdownTableRendersWhileSSETextIsStillStreaming() async throws {
    try await startLab("long")
    _ = try await fixture(path: "/lab/table-stream", body: ["intervalMs": 1200])
    let cell = app.staticTexts["Red"]
    try await waitUntilAboveComposer(cell, timeout: 7)
    struct StreamState: Decodable {
      var windowStreamActive: Bool
      var windowStreamRevision: Int
    }
    let during = try JSONDecoder().decode(StreamState.self, from: await fixture(path: "/lab/state"))
    XCTAssertTrue(during.windowStreamActive, "The table must render before text.ended")
    XCTAssertGreaterThanOrEqual(during.windowStreamRevision, 4)
    capture("table-stream-before-end")

    let final = app.staticTexts["Purple"]
    XCTAssertTrue(final.waitForExistence(timeout: 8))
    // The trailing paragraph lands with the run's completion; it must paint,
    // not merely exist in accessibility.
    let after = app.staticTexts["After the table."]
    try await waitUntilAboveComposer(after, timeout: 8)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertGreaterThan(try app.inkFraction(in: after.frame), 0.03, "Trailing text at \(after.frame) is not painted")
    capture("table-stream-complete")
  }

  func testWideMarkdownTableKeepsLatestStreamingRowVisible() async throws {
    try await startLab("long")
    _ = try await fixture(path: "/lab/table-stream", body: ["intervalMs": 700, "wide": true])
    let lastRow = app.staticTexts["Delta"]
    let composer = app.descendants(matching: .any)["session-composer"]
    try await waitUntilAboveComposer(lastRow, timeout: 12)
    struct StreamState: Decodable { var windowStreamActive: Bool }
    let during = try JSONDecoder().decode(StreamState.self, from: await fixture(path: "/lab/state"))
    XCTAssertTrue(during.windowStreamActive, "The newest wide table row must render before text.ended")
    XCTAssertLessThan(lastRow.frame.maxY, composer.frame.minY - 8,
                      "The newest row must be above the composer: row \(lastRow.frame), composer \(composer.frame)")
    capture("wide-table-stream-before-end")
  }

  func testBrowsingAnchorSurvivesStreamingTail() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"] + windowAppearanceArguments)
    let anchor = app.staticTexts["Detail 6"]
    for _ in 0..<8 where !anchor.isHittable { transcriptList.swipeDown() }
    XCTAssertTrue(anchor.isHittable)
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 5))
    let anchorMinY = anchor.frame.minY

    struct WindowState: Decodable {
      struct Mark: Decodable {
        var name: String
        var changed: Int?
        var inserted: Int?
        var removed: Int?
      }
      var windowMarks: [Mark]
    }
    let marksBefore = try JSONDecoder().decode(WindowState.self, from: await fixture(path: "/lab/state")).windowMarks.count

    _ = try await fixture(
      path: "/lab/window-stream",
      body: ["durationMs": 10000, "intervalMs": 100]
    )
    for _ in 0..<100 {
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertTrue(anchor.exists)
      XCTAssertEqual(anchor.frame.minY, anchorMinY, accuracy: 1, "Streaming tail moved the browsing anchor")
    }

    let marks = try JSONDecoder().decode(WindowState.self, from: await fixture(path: "/lab/state"))
      .windowMarks.dropFirst(marksBefore)
    XCTAssertTrue(marks.contains { mark in
      mark.name == "snapshot_apply"
        && mark.changed == 1
        && mark.inserted == 0
        && mark.removed == 0
    }, "A streaming text increment should reconfigure exactly one existing row")

    tap(button("Scroll to latest"))
    let final = text(containing: "Window stream update 100")
    try await waitUntil(timeout: 8) {
      !self.button("Scroll to latest").exists
        && final.exists
        && self.app.frame.contains(CGPoint(x: final.frame.midX, y: final.frame.midY))
        && final.isHittable
    }
    capture("window-stream-browsing-anchor")
  }

  var windowAppearanceArguments: [String] {
    interfaceStyleArguments(ProcessInfo.processInfo.environment["WINDOW_STREAM_APPEARANCE"] ?? "light")
  }

  func testSendFollowsTheReplyFromTheBottom() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    try await sendAndAwaitStreamedReply("Follow this message")
    assertSmoothScroll("send")
  }

  func testComposerSendContinuity() async throws {
    for appearance in ["light", "dark"] {
      for prompt in ["A little hello", "Keep this longer message together as it leaves the composer and lands in its bubble, then let the reply follow it."] {
        // Dark sends with Return, which inserts a new line unless Return Key Sends is on.
        try await startLab("long", launchArguments: interfaceStyleArguments(appearance) + ["-lab-scroll-trace", "-return-key-sends", "<true/>"])
        try await waitUntilFollowing()
        _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 10000])
        let message = answerField(named: "Message")
        tap(message)
        message.typeText(prompt)
        capture("send-source-\(appearance)-\(prompt.count)")
        if appearance == "dark" { message.typeText("\n") }
        else { tap(button("Send message")) }
        let sent = app.staticTexts.matching(NSPredicate(format: "label == %@", prompt)).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 3))
        try await Task.sleep(for: .milliseconds(800))
        // The bubble rises out of the composer and rests just above it, with
        // only the Working line below: the draft clearing holds no space.
        let composer = app.descendants(matching: .any)["session-composer"]
        XCTAssertLessThanOrEqual(sent.frame.maxY, composer.frame.minY + 1)
        XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap, "Nothing but the resting gap below the last row")
        XCTAssertEqual(trailingSpace(), 0, "A send from the bottom holds no space")
        XCTAssertGreaterThan(try app.inkFraction(in: sent.frame), 0.005)
        XCTAssertEqual(message.value as? String, "")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertFalse(button("Scroll to latest").exists)
        capture("send-landed-\(appearance)-\(prompt.count)")
        assertSmoothScroll("send-\(appearance)-\(prompt.count)")
      }
    }
  }

  /// Several messages sent in quick succession: the first starts a reply,
  /// the rest steer into it. Each arrival is followed; nothing jumps or
  /// moves backward.
  func testRepeatedSendsFollowWithoutJumps() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 300])
    let message = answerField(named: "Message")
    tap(message)
    let texts = (1...4).map { "Quick message \($0)" }
    for text in texts {
      message.typeText(text)
      let send = button("Send message")
      try await waitUntil(timeout: 3) { ["Send message", "Steer message"].contains(send.label) && send.isEnabled }
      send.tap()
      try await Task.sleep(for: .milliseconds(250))
    }
    // Quiet while the replies and promotions land; see the arrivals test.
    try await Task.sleep(for: .seconds(9))
    let history = String(decoding: try await fixture(path: "/api/session/ses_approval_root/message"), as: UTF8.self)
    for text in texts { XCTAssertTrue(history.contains(text), "\(text) was delivered") }
    XCTAssertTrue(app.staticTexts[texts[texts.count - 1]].exists || text(containing: "Final streamed message").exists)
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("repeated-sends")
    assertSmoothScroll("repeated-sends")
    try await Task.sleep(for: .seconds(4))
    try await assertSettledWhenIdle("repeated-sends")
  }

  /// Voice delegations steered in from elsewhere in quick succession, each
  /// answered with code, a table, an image, or tool groups, and a typed
  /// follow-up in between, while the reader follows.
  func testRapidDelegationsFollowWithoutJumps() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    // XCTest's typing speed used to decide whether the follow-up landed
    // between delegations, after the last one, or after the run had ended.
    // Typed first and sent once the first delegation is in, it waits as a
    // steering message while the rest arrive, then is delivered after the
    // last one, into the same run.
    let followUp = "Also check the retry delay"
    let message = answerField(named: "Message")
    message.tap()
    message.typeText(followUp)
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "admissionDelayMs": 0, "holdPromotion": true])
    _ = try await fixture(path: "/lab/delegations", body: ["count": 5, "intervalMs": 1800])
    try await waitForLab("the first delegation delivered") { $0["windowStreamRevision"] as? Int ?? 0 >= 1 }
    let send = button("Send message")
    try await waitUntil(timeout: 3) { send.label == "Steer message" && send.isEnabled }
    send.tap()
    // Quiet while the replies and promotions land: ask the lab, not the UI.
    try await waitForLab("the follow-up admitted") { state in
      (state["promptPosts"] as? [[String: Any]] ?? []).contains { $0["text"] as? String == followUp }
    }
    try await waitForLab("the last delegation delivered") { $0["windowStreamRevision"] as? Int ?? 0 >= 5 }
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "admissionDelayMs": 0, "promotionDelayMs": 0])
    try await waitForLab("the follow-up delivered and the run ended") { state in
      state["windowStreamActive"] as? Bool == false && (state["queuedInputs"] as? [String]) == []
    }
    let history = String(decoding: try await fixture(path: "/api/session/ses_approval_root/message"), as: UTF8.self)
    XCTAssertTrue(history.contains(followUp), "The follow-up was delivered")
    // Let the last answer's glide finish before querying accessibility,
    // which would stall the frames the scroll trace is measuring.
    try await Task.sleep(for: .seconds(1))
    let final = text(containing: "Two files changed")
    try await waitUntilAboveComposer(final, timeout: 8)
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(final.frame.maxY, composer.frame.minY + 1)
    XCTAssertTrue(app.staticTexts["Also check the retry delay"].exists)
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("rapid-delegations")
    assertSmoothScroll("rapid-delegations")
    try await assertSettledWhenIdle("rapid-delegations")
  }

  /// Rows arriving at a following reader's end (a growing tool group, a user
  /// message from elsewhere, Working, a reply) are fully on screen within
  /// 0.3 s. A browsing reader is never moved, and Jump to latest lands promptly.
  func testArrivalsReachAFollowingReaderQuickly() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    // Report every measurement, not just the first that misses.
    continueAfterFailure = true
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/tool-burst", body: ["count": 6, "intervalMs": 500])
    // The lab runs one stream at a time: start the arrivals once the burst
    // has ended, after a moment for its last row to land.
    try await waitForLabStreamToEnd()
    try await Task.sleep(for: .seconds(1))
    _ = try await fixture(path: "/lab/arrivals", body: ["intervalMs": 700])
    // Quiet while the rows arrive; see the arrivals test.
    try await Task.sleep(for: .seconds(8))
    let final = text(containing: "Nothing else needs attention")
    try await waitUntil(timeout: 5) { final.exists }
    reportFollowStats("arrivals")
    let arrive = try XCTUnwrap(followStats("arrive"))
    XCTAssertGreaterThanOrEqual(arrive.count, 4, "Each discrete arrival is measured")
    XCTAssertLessThanOrEqual(arrive.p90, 380, "New rows must be fully on screen within about 0.3 s")
    XCTAssertEqual(followStats("stray")?.count, 0, "A settled arrival must rest exactly on the end, with no stray step after it")
    assertSmoothScroll("arrivals-quickly")

    // About a screen up, within Jump to latest's glide.
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 500)), withVelocity: .slow, thenHoldForDuration: 0.5)
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1))
    let anchor = try XCTUnwrap(transcriptList.staticTexts.allElementsBoundByIndex.first {
      $0.isHittable && $0.frame.minY > transcriptList.frame.midY - 200
    })
    let anchorMinY = anchor.frame.minY
    _ = try await fixture(path: "/lab/delegations", body: ["count": 2, "intervalMs": 600])
    try await Task.sleep(for: .seconds(4))
    XCTAssertEqual(anchor.frame.minY, anchorMinY, accuracy: 0.5, "Arrivals must not move a browsing reader")
    tap(button("Scroll to latest"))
    try await waitUntil(timeout: 4) { !self.button("Scroll to latest").exists }
    try await Task.sleep(for: .seconds(1))
    reportFollowStats("jump")
    let jump = try XCTUnwrap(followStats("jump"))
    XCTAssertEqual(jump.count, 1)
    XCTAssertLessThanOrEqual(jump.max, 800, "Jump to latest must land promptly")
    assertSmoothScroll("arrivals-then-jump")
  }

  /// A reply streaming at a following reader is chased closely: its end
  /// stays near the composer and each new line is soon fully on screen.
  func testStreamingReplyIsChasedClosely() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    continueAfterFailure = true
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/window-stream", body: ["durationMs": 5000, "intervalMs": 100])
    // The stream's 50 steps take longer than 5 s on a busy host; read the
    // stats after its end, plus the settling the old fixed pause allowed.
    try await waitForLabStreamToEnd()
    try await Task.sleep(for: .seconds(1.5))
    reportFollowStats("stream")
    let lag = try XCTUnwrap(followStats("lag"))
    XCTAssertGreaterThan(lag.count, 0)
    // Each line lands whole, so right after one the lag is its height; the
    // median is how far behind the reader rides.
    XCTAssertLessThanOrEqual(lag.p50, 50, "A streaming reply's end must stay close to the composer")
    let chase = try XCTUnwrap(followStats("chase"))
    let arrive = try XCTUnwrap(followStats("arrive"))
    XCTAssertLessThanOrEqual(max(chase.p90, arrive.p90), 380, "Each streamed line must be on screen within about 0.3 s")
    XCTAssertEqual(followStats("stray")?.count, 0, "The stream must settle exactly on its end, with no stray step after it")
    assertSmoothScroll("stream-chased")
    try await assertSettledWhenIdle("stream-chased")
  }

  /// Follow latency (ms) or lag (pt) from the `-lab-scroll-trace` value.
  func followStats(_ key: String) -> (count: Int, p50: Double, p90: Double, max: Double)? {
    let value = transcriptList.value as? String ?? ""
    guard let range = value.range(of: "; \(key) n ") else { return nil }
    let numbers = value[range.upperBound...].prefix { $0 != ";" }
      .split(whereSeparator: { $0 == " " || $0 == "/" }).compactMap { Double($0) }
    guard let count = numbers.first else { return nil }
    guard numbers.count == 4 else { return (Int(count), 0, 0, 0) }
    return (Int(count), numbers[1], numbers[2], numbers[3])
  }

  func reportFollowStats(_ name: String) {
    let value = transcriptList.value as? String ?? ""
    print("[FollowStats] \(name): \(value)")
    let attachment = XCTAttachment(string: "\(name): \(value)")
    attachment.name = "follow-stats-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// A reader who scrolled up stays exactly where they are while
  /// delegations and replies arrive, then follows again from the bottom.
  func testBrowsingReaderStaysPutDuringDelegationsThenFollowsAgain() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    let anchor = app.staticTexts["Detail 6"]
    for _ in 0..<8 where !anchor.isHittable { transcriptList.swipeDown() }
    XCTAssertTrue(anchor.isHittable)
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))
    let anchorMinY = anchor.frame.minY
    _ = try await fixture(path: "/lab/delegations", body: ["count": 4, "intervalMs": 600])
    try await Task.sleep(for: .seconds(7))
    XCTAssertEqual(anchor.frame.minY, anchorMinY, accuracy: 0.5, "Arrivals must not move a browsing reader")
    XCTAssertTrue(button("Scroll to latest").exists)
    capture("browsing-during-delegations")

    // Scrolling back down by hand resumes following.
    for _ in 0..<12 where button("Scroll to latest").exists { transcriptList.swipeUp() }
    try await waitUntil(timeout: 4) { !self.button("Scroll to latest").exists }
    try await Task.sleep(for: .seconds(1))
    _ = try await fixture(path: "/lab/arrivals", body: ["intervalMs": 500])
    try await Task.sleep(for: .seconds(6))
    let final = text(containing: "Nothing else needs attention")
    try await waitUntil(timeout: 5) { final.exists }
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(final.frame.maxY, composer.frame.minY + 1)
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("following-again")
    assertSmoothScroll("browse-then-follow")
  }

  /// Jump to latest leaves the moment the reader's hand reaches the end,
  /// not once scrolling stops: a drag that rubber-bands past the end and
  /// holds there, and a fling that bounces off it, both hide it while the
  /// list is still moving under the reader. Also recorded by
  /// `scripts/lab-compare.sh`, which runs it on the base build too, so the
  /// trace's assertions only apply to builds that have the trace.
  func testJumpToLatestLeavesTheMomentTheReaderReachesTheEnd() async throws {
    try await startLab("long", launchArguments: ["-lab-jump-trace"])
    let latest = button("Scroll to latest")
    // Opening the drawer can scroll the transcript when its button isn't hittable yet.
    if latest.waitForExistence(timeout: 2) { tap(latest) }
    try await waitUntilFollowing()
    let trace = app.descendants(matching: .any)["jump-trace"]
    func lastEvent() -> String { ((trace.value as? String) ?? "").split(separator: " ").last.map(String.init) ?? "" }
    func browseUp() async throws {
      let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
      start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 420)), withVelocity: .slow, thenHoldForDuration: 0.3)
      XCTAssertTrue(latest.waitForExistence(timeout: 3))
      try await Task.sleep(for: .seconds(1))
    }

    // A slow drag back down that passes the end by about 250 pt and holds.
    try await browseUp()
    let hasTrace = trace.waitForExistence(timeout: 2)
    if !LabCompare.isRecording { XCTAssertTrue(hasTrace, "-lab-jump-trace publishes the button's changes") }
    try await markSyncPoint()
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -680)), withVelocity: 500, thenHoldForDuration: 0.8)
    if hasTrace {
      XCTAssertEqual(lastEvent(), "hide:scrolling", "Hidden while the finger still held the list past the end")
    }
    try await waitUntil(timeout: 4) { !latest.exists }
    try await Task.sleep(for: .seconds(1))

    // A fling that decelerates into the end and bounces.
    try await browseUp()
    try await markSyncPoint()
    transcriptList.swipeUp(velocity: .fast)
    if hasTrace {
      try await waitUntil(timeout: 4) { lastEvent().hasPrefix("hide") }
      XCTAssertEqual(lastEvent(), "hide:scrolling", "Hidden as the deceleration reached the end, before it came to rest")
    }
    try await waitUntil(timeout: 4) { !latest.exists }
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncEnd()
  }

  /// The keyboard rising and leaving while rows arrive.
  func testKeyboardUpAndDownDuringArrivals() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/arrivals", body: ["intervalMs": 900])
    try await Task.sleep(for: .seconds(1.5))
    answerField(named: "Message").tap()
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1.5))
    // Any drag dismisses the keyboard; one toward the end only pulls past the
    // bottom and springs back, so the reader keeps following.
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -60)), withVelocity: .slow, thenHoldForDuration: 0.3)
    try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
    try await Task.sleep(for: .seconds(5))
    let final = text(containing: "Nothing else needs attention")
    try await waitUntil(timeout: 5) { final.exists }
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(final.frame.maxY, composer.frame.minY + 1)
    XCTAssertFalse(button("Scroll to latest").exists)
    capture("keyboard-during-arrivals")
    assertSmoothScroll("keyboard-during-arrivals")
    try await assertSettledWhenIdle("keyboard-during-arrivals")
  }

  /// Sending while scrolled far up returns the reader to the end: the list
  /// glides there as Jump to latest does, never stepping back, and the sent
  /// message rests above the composer without a flight on top of the glide.
  func testSendingWhileBrowsingReturnsToTheEnd() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 2500])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Sent while reading")
    let anchor = app.staticTexts["Detail 2"]
    for _ in 0..<12 where !anchor.isHittable { transcriptList.swipeDown(velocity: .fast) }
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    if !app.keyboards.firstMatch.exists { message.tap() }
    // At rest, so only the send moves the list.
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertTrue(button("Scroll to latest").exists, "Still browsing before the send")
    let flightsBefore = try await sendFlightsStarted()
    tap(button("Send message"))
    // Quiet while it glides: accessibility queries stall the main thread.
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertFalse(button("Scroll to latest").exists, "Sending returns the reader to the end")
    let sent = text(containing: "Sent while reading")
    XCTAssertTrue(sent.exists && sent.isHittable, "The sent message is on screen")
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(sent.frame.maxY, composer.frame.minY + 1)
    XCTAssertGreaterThan(try app.inkFraction(in: sent.frame), 0.005, "The sent message is painted")
    reportFollowStats("send-while-browsing")
    let jump = try XCTUnwrap(followStats("jump"))
    XCTAssertEqual(jump.count, 1, "The send reached the end exactly")
    XCTAssertLessThanOrEqual(jump.max, 800, "The send glides there in Jump to latest's time")
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpTravel")), 1.5, "The send started screens up")
    XCTAssertLessThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpBack")), 0.5, "The glide never stepped back up")
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpFrames")), 10, "The send glides rather than landing at once")
    let flightsAfter = try await sendFlightsStarted()
    XCTAssertEqual(flightsAfter, flightsBefore, "No flight on top of the glide")
    capture("send-while-browsing")
    // The reply follows on from there.
    let final = app.staticTexts["Final streamed message"]
    try await waitUntil(timeout: 15) { final.exists }
    try await assertSettledWhenIdle("send-while-browsing")
    XCTAssertFalse(button("Scroll to latest").exists)
    assertSmoothScroll("send-while-browsing")
  }

  /// A session longer than its window (the newest rows the transcript
  /// shows), browsed without paging in earlier history: the send lets go of
  /// the rows above in its own snapshot, not one a frame into the glide, so
  /// the glide never steps back.
  func testSendingWhileBrowsingTheWindowTrimsItInTheSendsSnapshot() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    // Two catch-ups, each within the newest page, so the session outgrows
    // the window the transcript opened with.
    for round in 0..<2 {
      _ = try await fixture(path: "/lab/catch-up", body: ["count": 25])
      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .seconds(1))
      app.activate()
      let last = text(containing: "Catch-up \(round == 0 ? "question 024" : "answer 049")")
      try await waitUntil(timeout: 10) { last.exists }
      try await Task.sleep(for: .seconds(1))
    }
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 2500])
    // A few screens up the newest rows, far from the window's top.
    for _ in 0..<2 { transcriptList.swipeDown(velocity: .slow) }
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Sent from the window")
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertTrue(button("Scroll to latest").exists, "Still browsing before the send")
    tap(button("Send message"))
    // Quiet while it glides: accessibility queries stall the main thread.
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(button("Scroll to latest").exists, "Sending returns the reader to the end")
    let sent = text(containing: "Sent from the window")
    XCTAssertTrue(sent.exists && sent.isHittable, "The sent message is on screen")
    reportFollowStats("send-from-window")
    XCTAssertEqual(try XCTUnwrap(followStats("jump")).count, 1, "The send reached the end exactly")
    XCTAssertLessThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpBack")), 0.5, "The glide never stepped back up")
    // The window's first row changes once, with the send, and holds through the glide.
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let marks = state?["windowMarks"] as? [[String: Any]] ?? []
    let sendTime = try XCTUnwrap(marks.last { $0["name"] as? String == "send_tap" }?["t"] as? Int, "No send mark")
    func first(_ mark: [String: Any]) -> String? { (mark["ids"] as? [String])?.first }
    let snapshots = marks.filter { $0["name"] as? String == "transcript_snapshot" }
    let reading = try XCTUnwrap(snapshots.last { ($0["t"] as? Int ?? 0) < sendTime }.flatMap(first))
    XCTAssertNotEqual(reading, "user-msg_lab_user", "The window holds the whole session: nothing to let go of")
    let glide = snapshots.filter { ($0["t"] as? Int ?? 0) >= sendTime && ($0["t"] as? Int ?? 0) < sendTime + 1_000 }
    let starts = glide.compactMap(first)
    print("[SendWindow] reading \(reading); after the send \(starts)")
    XCTAssertNotEqual(starts.first, reading, "The send's own snapshot lets go of the rows above")
    XCTAssertEqual(Set(starts).count, 1, "A second snapshot moved the window's start during the glide: \(starts)")
    capture("send-from-window")
  }

  /// A send while Jump to latest is still gliding arrives under the glide:
  /// no flight from the composer on top of it.
  func testSendDuringAJumpDoesNotFly() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace", "-lab-jump-slowmo", "6"])
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 4000])
    let anchor = text(containing: "Review detail 8:")
    for _ in 0..<8 where !anchor.isHittable { transcriptList.swipeDown(velocity: .slow) }
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 3))
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Sent during the jump")
    try await Task.sleep(for: .seconds(1))
    let flightsBefore = try await sendFlightsStarted()
    tap(latest)
    tap(button("Send message"))
    try await Task.sleep(for: .seconds(4))
    let sent = text(containing: "Sent during the jump")
    XCTAssertTrue(sent.exists && sent.isHittable, "The sent message is on screen")
    XCTAssertFalse(latest.exists)
    let flightsAfter = try await sendFlightsStarted()
    XCTAssertEqual(flightsAfter, flightsBefore, "No flight on top of the jump's glide")
    XCTAssertLessThanOrEqual(try XCTUnwrap(scrollTraceNumber("jumpBack")), 0.5, "The glide never stepped back up")
    XCTAssertGreaterThan(try app.inkFraction(in: sent.frame), 0.005, "The sent message is painted")
    capture("send-during-jump")
  }

  private func sendFlightsStarted() async throws -> Int {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let names = (state?["windowMarks"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    return names.count { $0 == "send_flight_started" }
  }

  /// The first drag with the keyboard up dismisses it. The list isn't
  /// clamped or rubber-banded under the finger, and the end comes down with
  /// the keyboard while the finger still holds the list: no gap waits for
  /// the finger to lift. Once the drag rests, nothing is held.
  func testTheFirstDragWithTheKeyboardUpSettlesOntoTheEnd() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace", "-lab-motion-trace"])
    try await waitUntilFollowing()
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 10000])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    message.tap()
    message.typeText(String(repeating: "This dictated prompt keeps going so the sent bubble is taller than the space above the keyboard. ", count: 5))
    tap(button("Send message"))
    let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "This dictated prompt")).firstMatch
    XCTAssertTrue(sent.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(900))
    XCTAssertFalse(button("Scroll to latest").exists, "Just sent from the bottom: following")
    capture("long-prompt-sent")

    // Held well past the keyboard's exit before the finger lifts.
    let dragged = Date()
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 20)), withVelocity: .slow, thenHoldForDuration: 1.5)
    try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
    try await waitUntil(timeout: 4) { self.trailingSpace() == 0 && self.gapAboveComposer() <= self.restingGap }
    XCTAssertEqual(trailingSpace(), 0, "No space is held once the drag rests")
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap, "The end rests on the composer, with no gap below it")
    capture("long-prompt-first-drag")

    // Frame by frame while the finger held the list: once the keyboard is
    // down (the trace's geometry is the model's, so the composer's top there
    // is already final), no space waits between the last row and the
    // composer for the finger to lift. The drawn tracking is in the lab
    // comparison (`LabCompareTests/testBottomSpace`).
    try await Task.sleep(for: .seconds(1))
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let since = Int(dragged.timeIntervalSince1970 * 1000)
    let frames = (state?["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
      .filter { ($0["w"] as? Int ?? 0) >= since }
      .sorted { ($0["w"] as? Int ?? 0) < ($1["w"] as? Int ?? 0) }
    func number(_ frame: [String: Any], _ key: String) -> Double { (frame[key] as? NSNumber)?.doubleValue ?? 0 }
    func composerTop(_ frame: [String: Any]) -> Double { number(frame, "vh") - (number(frame, "ib") - number(frame, "ts")) }
    /// The composer's top less the last drawn row's bottom, on the list's screen.
    func gap(_ frame: [String: Any]) -> Double? {
      let bottoms = (frame["r"] as? [[Any]] ?? []).compactMap { row -> Double? in
        guard row.count >= 4, ((row[3] as? NSNumber)?.doubleValue ?? 0) > 0.5 else { return nil }
        return ((row[1] as? NSNumber)?.doubleValue ?? 0) + ((row[2] as? NSNumber)?.doubleValue ?? 0)
      }
      guard let last = bottoms.max() else { return nil }
      return composerTop(frame) - last
    }
    let held = frames.filter { ($0["g"] as? Int ?? 0) == 1 }
    let before = try XCTUnwrap(held.first.flatMap(gap), "A motion trace of the drag")
    let grew = try XCTUnwrap(held.firstIndex { composerTop($0) > composerTop(held[0]) + 100 }, "The keyboard left under the finger")
    let gaps = held[grew...].compactMap { frame in gap(frame).map { (t: (frame["w"] as? Int ?? 0) - (held[grew]["w"] as? Int ?? 0), gap: $0) } }
    let attachment = XCTAttachment(string: gaps.map { "\($0.t) \(Int($0.gap))" }.joined(separator: "\n"))
    attachment.name = "keyboard-drag-gaps"
    attachment.lifetime = .keepAlways
    add(attachment)
    // Frames are kept only when something changes: the last one under the
    // finger is how the list stayed until the finger lifted.
    let last = try XCTUnwrap(gaps.last, "The finger still held the list after the keyboard left")
    XCTAssertLessThanOrEqual(last.gap, before + 8, "With the finger still down, a \(Int(last.gap)) pt gap waited under the end (from \(Int(before))) for it to lift")
  }

  /// Coming to rest a little above the bottom is browsing: the reader
  /// stays there while content arrives.
  func testReaderCanRestJustAboveTheBottom() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 70)), withVelocity: .slow, thenHoldForDuration: 0.6)
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3), "Resting above the bottom is browsing")
    let anchor = app.staticTexts["Detail 12"]
    try await Task.sleep(for: .seconds(1))
    let anchorY = anchor.frame.minY
    _ = try await fixture(path: "/lab/arrivals", body: ["intervalMs": 500])
    try await Task.sleep(for: .seconds(6))
    XCTAssertEqual(anchor.frame.minY, anchorY, accuracy: 0.5, "Arrivals must not pull back a reader resting above the bottom")
    capture("rest-above-bottom")
    assertSmoothScroll("rest-above-bottom")
  }

  /// Sending while the follower is still gliding to an arrival: the bubble
  /// is not yet on screen when the send lands, and must still paint.
  func testSendDuringAGlideLandsVisibly() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Sent mid-glide")
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 10000])
    // Keep the run alive through XCTest's tap delivery. A two-tool burst
    // ends during the tap and swaps the steering Menu for the idle Button,
    // leaving the draft unsent instead of exercising a send during motion.
    _ = try await fixture(path: "/lab/tool-burst", body: ["count": 6, "intervalMs": 300])
    try await Task.sleep(for: .milliseconds(350))
    let send = button("Send message")
    try await waitUntil(timeout: 3) { ["Send message", "Steer message"].contains(send.label) && send.isEnabled }
    send.tap()
    try await Task.sleep(for: .seconds(3))
    let sent = app.staticTexts["Sent mid-glide"]
    XCTAssertTrue(sent.exists)
    let composer = app.descendants(matching: .any)["session-composer"]
    XCTAssertLessThanOrEqual(sent.frame.maxY, composer.frame.minY + 1)
    XCTAssertGreaterThan(try app.inkFraction(in: sent.frame), 0.005, "The landed bubble must paint")
    capture("send-mid-glide")
    assertSmoothScroll("send-mid-glide")
  }

  /// Deleting draft lines shrinks the composer while idle: the reader
  /// settles onto the end; no gap is held.
  func testDeletingDraftLinesLeavesNoGap() async throws {
    try await startLab("long", launchArguments: ["-lab-scroll-trace"])
    try await waitUntilFollowing()
    let message = answerField(named: "Message")
    tap(message)
    let draft = String(repeating: "A draft long enough to wrap across several lines of the composer. ", count: 3)
    message.typeText(draft)
    try await Task.sleep(for: .seconds(1))
    message.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: draft.count))
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertEqual(trailingSpace(), 0, "An idle composer shrinking holds no space")
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap, "The end rests on the composer again")
    capture("draft-deleted")
  }

  /// Space held below the content (only ever under the finger), from the
  /// `-lab-scroll-trace` value.
  private func trailingSpace() -> Int? {
    let value = transcriptList.value as? String ?? ""
    guard let range = value.range(of: "Trailing space: ") else { return nil }
    return Int(value[range.upperBound...].prefix { $0.isNumber })
  }

  /// Waits for the lab's stream and the session to go idle, then for the
  /// follower to settle: once idle, no held space remains.
  private func assertSettledWhenIdle(_ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await waitForLabStreamToEnd(file: file, line: line)
    try await waitUntil(timeout: 6) { self.trailingSpace() == 0 && self.gapAboveComposer() <= self.restingGap }
    XCTAssertEqual(trailingSpace(), 0, "\(name): held space must clear once idle", file: file, line: line)
    XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap, "\(name): a gap was left above the composer", file: file, line: line)
  }

  /// Distance from the bottom of the last transcript row to the composer.
  func gapAboveComposer() -> CGFloat {
    let composer = app.descendants(matching: .any)["session-composer"].frame
    // Composer-slot pills reserve real layout space. Measure to the top of
    // that slot, rather than counting a running subagent's control as a gap.
    let accessories = ["background-activity", "queued-messages"]
      .map { app.buttons[$0] }.filter(\.exists).map { $0.frame.minY }
    let top = min(composer.minY, accessories.min() ?? composer.minY)
    let last = transcriptList.cells.allElementsBoundByIndex.map(\.frame)
      .filter { $0.height > 0 && $0.minY < top }.map(\.maxY).max() ?? 0
    return top - last
  }

  func waitUntilFollowing() async throws {
    let last = app.staticTexts["Detail 12"]
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 5) { last.isHittable && !self.button("Scroll to latest").exists }
    try await Task.sleep(for: .seconds(1))
  }

  /// Worst on-screen motion the `-lab-scroll-trace` build saw since launch:
  /// the largest step per 60 Hz frame while following, the largest backward
  /// step while following, and the largest drift while browsing.
  func assertSmoothScroll(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
    let value = transcriptList.value as? String ?? ""
    func number(_ key: String) -> Double? {
      guard let range = value.range(of: key + " ") else { return nil }
      return Double(value[range.upperBound...].prefix { $0 == "." || $0.isNumber })
    }
    guard let follow = number("follow"), let back = number("back"), let drift = number("drift") else {
      return XCTFail("No scroll trace in \(value)", file: file, line: line)
    }
    let attachment = XCTAttachment(string: "\(name): \(value)")
    attachment.name = "scroll-stats-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertLessThanOrEqual(follow, 20, "\(name): a following frame moved \(follow) pt", file: file, line: line)
    XCTAssertLessThanOrEqual(back, 0.5, "\(name): following content moved backward \(back) pt", file: file, line: line)
    XCTAssertLessThanOrEqual(drift, 0.5, "\(name): a browsing reader drifted \(drift) pt", file: file, line: line)
  }
}
