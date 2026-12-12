import Foundation
import XCTest

/// Composer Autocomplete (OC-441, D-105 option 3 "Composer Grows"):
/// `@` at a word start grows the composer glass upward for skills, files, and
/// subagents; `/` at the start of the message opens commands; choosing a row
/// flies a solid chip into the composer text and maps onto prompt mentions or
/// slash-command execution.
@MainActor
final class ComposerAutocompleteLabTests: SessionLabUITestCase {
  private var title: XCUIElement { app.buttons["session-title"] }
  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }
  private var list: XCUIElement { app.descendants(matching: .any)["composer-autocomplete-list"] }
  private var trace: XCUIElement { app.descendants(matching: .any)["autocomplete-glass-trace"] }
  private func row(_ id: String) -> XCUIElement { app.buttons["autocomplete-row-\(id)"] }
  private func chip(_ id: String) -> XCUIElement { app.descendants(matching: .any)["composer-chip-\(id)"] }

  private func save(_ name: String) { saveScreen(name, into: "composer-autocomplete") }

  private func start(appearance: String, checkpoint: String = "intro", arguments: [String] = []) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: checkpoint)
    launch(arguments: interfaceStyleArguments(appearance) + ["-lab-glass-trace"] + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    let dismissReport = app.buttons["Dismiss report banner"]
    if dismissReport.exists {
      dismissReport.tapDrawn()
    }
  }

  private func labState() async throws -> [String: Any] {
    let data = try await fixture(path: "/lab/state")
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func waitForLabPosts(_ key: String, timeout: TimeInterval = 5) async throws -> [[String: Any]] {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      let state = try await labState()
      if let posts = state[key] as? [[String: Any]], !posts.isEmpty {
        return posts
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTFail("Timed out waiting for \(key) in /lab/state")
    return []
  }

  private func maxStep(for phase: String, in rawTrace: String) -> Double? {
    for section in rawTrace.split(separator: "|") {
      let trimmed = section.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("\(phase): ") else { continue }
      for token in trimmed.split(separator: " ") where token.hasPrefix("maxStep=") {
        return Double(token.dropFirst("maxStep=".count))
      }
    }
    return nil
  }

  func testAtMentionGrowsGlassFiltersChoosesChipAndSendsPayload() async throws {
    for (appearance, reduceMotion) in [("dark", false), ("light", false), ("dark", true)] {
      try await start(appearance: appearance, arguments: reduceMotion ? ["-lab-reduce-motion", "YES"] : [])
      let label = "\(appearance)\(reduceMotion ? "-reduced" : "")"
      let message = answerField(named: "Message")
      tap(message)
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
      try await waitUntilStill([composer])
      let restFrame = composer.frame

      message.typeText("@")
      XCTAssertTrue(row("skill:kit-motion").waitForExistence(timeout: 5), "Skill row appeared (\(label))")
      try await waitUntilStill([list])
      save("at-open-\(label)")

      // Composer bottom stays anchored while the list grows above it.
      XCTAssertEqual(composer.frame.maxY, restFrame.maxY, accuracy: 3, "Bottom edge stays anchored (\(label))")
      XCTAssertGreaterThan(list.frame.height, 120, "Autocomplete list grew upward (\(label)): \(list.frame)")

      if !reduceMotion {
        try await waitUntil(timeout: 3) { (self.trace.value as? String ?? "").contains("open: ") }
        let rawTrace = trace.value as? String ?? ""
        print("AUTOCOMPLETE trace open (\(label)): \(rawTrace)")
        let openStep = try XCTUnwrap(maxStep(for: "open", in: rawTrace), rawTrace)
        XCTAssertLessThan(openStep, 1.5, "Glass grew with no step above 1.5 pt/ms (\(label)): \(rawTrace)")
      }

      // Fuzzy filter narrows to kit-motion.
      message.typeText("kit")
      try await waitUntil(timeout: 3) { !self.row("skill:puckett").exists }
      XCTAssertTrue(row("skill:kit-motion").exists)
      save("at-filtered-\(label)")

      // Choose row -> turns into solid inline chip in composer and collapses list.
      tap(row("skill:kit-motion"))
      XCTAssertTrue(chip("skill:kit-motion").waitForExistence(timeout: 3), "Inline chip created (\(label))")
      try await waitUntil(timeout: 3) { !self.row("skill:kit-motion").exists }
      try await waitUntilStill([composer])
      save("at-chip-\(label)")

      if !reduceMotion {
        try await waitUntil(timeout: 3) { (self.trace.value as? String ?? "").contains("close: ") }
        let rawTrace = trace.value as? String ?? ""
        print("AUTOCOMPLETE trace close (\(label)): \(rawTrace)")
        let closeStep = try XCTUnwrap(maxStep(for: "close", in: rawTrace), rawTrace)
        XCTAssertLessThan(closeStep, 1.5, "Glass collapsed with no step above 1.5 pt/ms (\(label)): \(rawTrace)")
      }

      // Mention a file and send on dark mode to verify the server payload.
      if appearance == "dark", !reduceMotion {
        message.typeText("in @Ses")
        let fileID = "file:OpenCode/Views/Session/SessionView.swift"
        let foundFile = row(fileID).waitForExistence(timeout: 5)
        if !foundFile {
          let state = try? await labState()
          let queries = state?["findQueries"] ?? "nil"
          let rowIDs = app.buttons.allElementsBoundByIndex.map(\.identifier).filter { $0.hasPrefix("autocomplete-row-") }
          XCTFail("File match did not appear. message.value=\(String(describing: message.value)) findQueries=\(queries) rowIDs=\(rowIDs)")
        }
        tap(row(fileID))
        XCTAssertTrue(chip(fileID).waitForExistence(timeout: 3), "File chip created")
        try await waitUntilStill([composer])

        tap(button("Send message"))
        let posts = try await waitForLabPosts("promptPosts")
        let lastPost = try XCTUnwrap(posts.last)
        XCTAssertEqual(
          lastPost["text"] as? String,
          "@kit-motion in @SessionView.swift"
        )
        let skills = try XCTUnwrap(lastPost["skills"] as? [[String: Any]])
        XCTAssertEqual(skills.first?["id"] as? String, "kit-motion")
        XCTAssertEqual(lastPost["fileCount"] as? Int, 1)
      }
    }
  }

  func testSlashCommandOpensCommandsAndExecutesOnSend() async throws {
    try await start(appearance: "dark")
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])

    message.typeText("/rev")
    XCTAssertTrue(row("command:review").waitForExistence(timeout: 5), "Command row appeared")
    try await waitUntilStill([list])
    save("slash-filtered-dark")

    tap(row("command:review"))
    XCTAssertTrue(chip("command:review").waitForExistence(timeout: 3), "Command chip created")
    try await waitUntilStill([composer])
    save("slash-chip-dark")

    message.typeText("check composer")
    tap(button("Send message"))
    let commands = try await waitForLabPosts("commandPosts")
    let lastCommand = try XCTUnwrap(commands.last)
    XCTAssertEqual(lastCommand["name"] as? String, "review")
    XCTAssertEqual(lastCommand["text"] as? String, "check composer")
  }

  /// OC-564: `@` lists recent root sessions between skills and files, a
  /// spaced query searches titles, and picking one sends desktop's
  /// `@session:<id>` while the bubble shows the title.
  func testAtMentionListsSessionsAndSendsTheSessionToken() async throws {
    let drawerID = "ses_lab0mention0drawer0polish0"
    try await start(appearance: "dark")
    _ = try await fixture(path: "/lab/mentions", body: ["enabled": true])
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])

    message.typeText("@")
    XCTAssertTrue(row("session:\(drawerID)").waitForExistence(timeout: 5), "Session row appeared")
    XCTAssertTrue(row("skill:kit-motion").exists, "Skills still list")
    XCTAssertTrue(row("session:\(drawerID)").label.hasPrefix("Session, Drawer polish pass"), row("session:\(drawerID)").label)

    message.typeText("drawer p")
    try await waitUntil(timeout: 3) { !self.row("skill:kit-motion").exists }
    XCTAssertTrue(row("session:\(drawerID)").exists, "A spaced query keeps matching titles")
    try await waitUntilStill([list])
    save("session-mention-filtered-dark")

    tap(row("session:\(drawerID)"))
    XCTAssertTrue(chip("session:\(drawerID)").waitForExistence(timeout: 3), "Session chip created")
    try await waitUntilStill([composer])
    message.typeText("check this")
    tap(button("Send message"))

    let posts = try await waitForLabPosts("promptPosts")
    XCTAssertEqual(posts.last?["text"] as? String, "@session:\(drawerID) check this")
    let searches = try await labState()["mentionSearches"] as? [String] ?? []
    XCTAssertEqual(searches.first, "", "`@` asks for recent sessions at once")
    XCTAssertTrue(searches.contains("drawer"), "Typing searches the first word: \(searches)")

    let titled = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Drawer' AND label CONTAINS 'check this'"))
    try await waitUntil(timeout: 5) { titled.count > 0 }
    let token = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '@session:'"))
    XCTAssertEqual(token.count, 0, "The sent bubble shows the title, not the token")
    save("session-mention-sent-dark")

    // Tapping the mention opens that session, as a reply's session link does.
    // The lab answers with a long streamed reply that carries the sent bubble
    // up and under the header while the transcript follows, so a tap on the
    // moving chip lands elsewhere (p553). Tap once the run ends, with the chip
    // scrolled back into view and resting.
    try await waitForLab("the reply's end") { $0["running"] as? Bool == false }
    let mention = app.links.matching(NSPredicate(format: "identifier BEGINSWITH %@", "opencode-session://open?id=\(drawerID)")).firstMatch
    for _ in 0..<8 where !mention.exists { app.collectionViews.firstMatch.swipeDown(velocity: .slow) }
    XCTAssertTrue(mention.waitForExistence(timeout: 10), "The sent mention is a session link")
    revealBelowHeader(mention)
    try await waitUntilStill([mention])
    // The chip keeps its title on one line with non-breaking spaces.
    let words = mention.label.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
    XCTAssertEqual(words, ["Drawer", "polish", "pass"], mention.label)
    mention.tap()
    try await waitUntil(timeout: 5) { self.title.label.contains("Drawer polish pass") }
  }

  /// Recorded by `scripts/lab-compare.sh` for OC-564: `@` (files only before,
  /// sessions too after), `drawer p`, pick the session, send.
  func testRecordSessionMentionMoment() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    let drawerID = "ses_lab0mention0drawer0polish0"
    try await start(appearance: "dark")
    _ = try await fixture(path: "/lab/mentions", body: ["enabled": true])
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    let scale = max(0.1, LabCompare.configuredTimeScale)
    let beat: (Double) -> Duration = { .milliseconds(Int(($0 / scale).rounded())) }

    try await markSyncPoint()
    tap(message)
    try await Task.sleep(for: .milliseconds(300))
    message.typeText("@")
    try await Task.sleep(for: beat(1_400))
    try await markSyncPoint(.now) // typing isn't a touch
    for text in ["d", "r", "a", "w", "e", "r", " ", "p"] {
      message.typeText(text)
      try await Task.sleep(for: beat(160))
    }
    try await Task.sleep(for: beat(1_000))
    // Return picks the top row without a touch, which would flash the marker again.
    try await markSyncPoint(.now)
    if row("session:\(drawerID)").exists {
      message.typeText("\n")
    } else {
      message.typeText("olish pass ")
    }
    try await Task.sleep(for: beat(700))
    message.typeText("check this")
    try await Task.sleep(for: beat(500))
    try await markSyncPoint()
    tap(button("Send message"))
    try await Task.sleep(for: beat(1_600))
    try await markSyncEnd()
  }

  /// OC-474: dragging to scroll the list never picks the row under the finger;
  /// a tap still picks it.
  func testDragScrollingTheListSelectsNothingAndATapStillSelects() async throws {
    try await start(appearance: "dark")
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    message.typeText("@")
    XCTAssertTrue(row("skill:kit-motion").waitForExistence(timeout: 5))
    try await waitUntilStill([list])
    let chips = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'composer-chip-'"))

    let root = app.coordinate(withNormalizedOffset: .zero)
    let listFrame = list.frame
    for (dy, label) in [(CGFloat(110), "down"), (-110, "up")] {
      let start = root.withOffset(CGVector(dx: listFrame.midX, dy: listFrame.midY - dy / 3))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)), withVelocity: .slow, thenHoldForDuration: 0.05)
      try await Task.sleep(for: .milliseconds(600))
      XCTAssertEqual(chips.count, 0, "Dragging \(label) picked a row")
      XCTAssertTrue(list.exists, "Dragging \(label) closed the list")
    }
    // A short drag under the tap slop still counts as a tap.
    let target = try XCTUnwrap(
      app.buttons.allElementsBoundByIndex.first { $0.identifier.hasPrefix("autocomplete-row-") && $0.isHittable && listFrame.insetBy(dx: 0, dy: 20).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) },
      "No hittable row"
    )
    let rowID = String(target.identifier.dropFirst("autocomplete-row-".count))
    let center = root.withOffset(CGVector(dx: target.frame.midX, dy: target.frame.midY))
    center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 3)), withVelocity: .slow, thenHoldForDuration: 0)
    XCTAssertTrue(chip(rowID).waitForExistence(timeout: 3), "A tap picks the row")
  }

  /// Recorded by `scripts/lab-compare.sh` for OC-474: typing `@pu`, back to `@`,
  /// `@hell` (Kit's Scrawl), then a drag through the list.
  func testRecordAutocompleteSearchAndScrollMoment() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await start(appearance: "dark")
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    let scale = max(0.1, LabCompare.configuredTimeScale)
    let beat: (Double) -> Duration = { .milliseconds(Int(($0 / scale).rounded())) }
    let delete = XCUIKeyboardKey.delete.rawValue

    try await markSyncPoint()
    tap(message)
    try await Task.sleep(for: .milliseconds(300))
    message.typeText("@")
    try await Task.sleep(for: beat(600))
    for text in ["p", "u", delete, delete, "h", "e", "l", "l"] {
      message.typeText(text)
      try await Task.sleep(for: beat(text == delete ? 260 : 220))
    }
    try await Task.sleep(for: beat(500))
    for _ in 0..<4 {
      message.typeText(delete)
      try await Task.sleep(for: beat(140))
    }
    try await Task.sleep(for: beat(600))

    try await waitUntilStill([list])
    let root = app.coordinate(withNormalizedOffset: .zero)
    let listFrame = list.frame
    try await markSyncPoint()
    let start = root.withOffset(CGVector(dx: listFrame.midX, dy: listFrame.minY + 50))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 110)), withVelocity: .slow, thenHoldForDuration: 0.05)
    try await Task.sleep(for: beat(1200))
    try await markSyncEnd()
  }

  /// Recorded by `scripts/record-moment.sh` (`1×` and `0.25×`) and `scripts/lab-compare.sh`
  /// (synced dark before/after): `@` → filter → choose → chip and `/` → command.
  func testRecordComposerAutocompleteMoments() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/record-moment.sh or scripts/lab-compare.sh") }
    try await start(appearance: "dark")
    let message = answerField(named: "Message")
    let root = app.coordinate(withNormalizedOffset: .zero)
    // Warm up the software keyboard once and dismiss it so the sync-point touch
    // on `message` slides the keyboard up identically on both before and after.
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    let warmRect = composer.frame
    let warmStart = root.withOffset(CGVector(dx: warmRect.midX, dy: warmRect.minY + 18))
    warmStart.press(forDuration: 0.05, thenDragTo: warmStart.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .milliseconds(900))

    let scale = max(0.1, LabCompare.configuredTimeScale)
    let beat: (Double) -> Duration = { .milliseconds(Int(($0 / scale).rounded())) }
    let postWindow: Double = scale < 0.5 ? 2.55 : 3.3

    // Moment 1: focus composer → `@` → filter → choose → chip.
    try await markMoment("at-mention", at: .nextTouch, pre: 0.15, post: postWindow)
    tap(message)
    try await Task.sleep(for: .milliseconds(450))
    message.typeText("@")
    try await Task.sleep(for: beat(460))
    message.typeText("kit")
    try await Task.sleep(for: beat(420))
    let skillRow = row("skill:kit-motion")
    if skillRow.exists {
      let f = skillRow.frame
      app.coordinate(withNormalizedOffset: .zero)
        .withOffset(CGVector(dx: f.midX, dy: f.midY))
        .tap()
    } else {
      message.typeText("-motion ")
    }
    try await Task.sleep(for: beat(520))
    // Clear draft for the slash-command sequence (a chip deletes whole in 1 delete after trailing space).
    let deleteCount = chip("skill:kit-motion").exists ? 2 : 12
    message.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: deleteCount))
    try await Task.sleep(for: .milliseconds(250))

    // Sequence 2: `/` → command.
    message.typeText("/")
    try await Task.sleep(for: beat(460))
    message.typeText("rev")
    try await Task.sleep(for: beat(420))
    let cmdRow = row("command:review")
    if cmdRow.exists {
      let f = cmdRow.frame
      app.coordinate(withNormalizedOffset: .zero)
        .withOffset(CGVector(dx: f.midX, dy: f.midY))
        .tap()
    } else {
      message.typeText("iew ")
    }
    try await Task.sleep(for: beat(520))
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-short", "delayMs": 50])
    try await Task.sleep(for: .milliseconds(150))
    try await markSyncEnd()
  }

  /// Recorded by `scripts/record-moment.sh` (`1×` and `0.25×`) for `/` → command.
  func testRecordSlashCommandMoment() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/record-moment.sh") }
    try await start(appearance: "dark")
    let message = answerField(named: "Message")
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    let scale = max(0.1, LabCompare.configuredTimeScale)
    try await setLabTimeScale(scale)
    message.typeText("a" + XCUIKeyboardKey.delete.rawValue)
    try await Task.sleep(for: .milliseconds(350))

    let beat: (Double) -> Duration = { .milliseconds(Int(($0 / scale).rounded())) }
    let postWindow: Double = scale < 0.5 ? 2.15 : 2.85

    try await markMoment("slash-command", at: .now, pre: 0.15, post: postWindow)
    try await Task.sleep(for: .milliseconds(180))
    message.typeText("/")
    try await Task.sleep(for: beat(460))
    message.typeText("rev")
    try await Task.sleep(for: beat(420))
    let cmdRow = row("command:review")
    if cmdRow.exists {
      let f = cmdRow.frame
      app.coordinate(withNormalizedOffset: .zero)
        .withOffset(CGVector(dx: f.midX, dy: f.midY))
        .tap()
    } else {
      message.typeText("iew ")
    }
    try await Task.sleep(for: beat(520))
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-short", "delayMs": 50])
    try await Task.sleep(for: .milliseconds(150))
    try await markSyncEnd()
  }
}
