import Foundation
import XCTest

/// The transcript motion audit: every scenario records what the app drew,
/// frame by frame (`-lab-motion-trace`), and fails on any jump the reader
/// would see (`MotionAuditDetector`): a row popping in or out, rows snapping,
/// the offset jumping, a height snapping, duplicated or reordered rows, and,
/// once at rest, a row that drew nothing. Each run writes a readable report
/// to `.lab-output/motion-audit/` and attaches it.
///
/// `TEST_RUNNER_MOTION_AUDIT_APPEARANCES=dark` runs one appearance;
/// `TEST_RUNNER_MOTION_AUDIT_BASELINE=1` reports without failing (for a
/// baseline).
@MainActor
final class MotionAuditTests: SessionLabUITestCase {
  private var keepsDiskCache = false

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    if keepsDiskCache { environment["OPENCODE_LAB_DISABLE_TRANSCRIPT_DISK_CACHE"] = nil }
    return environment
  }

  private var environment: [String: String] { ProcessInfo.processInfo.environment }
  private var appearances: [String] {
    (environment["MOTION_AUDIT_APPEARANCES"] ?? environment["TEST_RUNNER_MOTION_AUDIT_APPEARANCES"])
      .map { $0.split(separator: ",").map(String.init) } ?? ["light", "dark"]
  }
  private var reportOnly: Bool {
    (environment["MOTION_AUDIT_BASELINE"] ?? environment["TEST_RUNNER_MOTION_AUDIT_BASELINE"]) == "1"
  }

  private static let labSession = "ses_approval_root"
  private static let otherSession = "ses_lab_other_upload"

  // MARK: Scenarios

  /// A message arrived while the reader was in another session: back from the
  /// drawer, the cached transcript draws first, then REST brings the message.
  func testReturnFromDrawerWithMessageFromWhileAway() async throws {
    try await audit("return-drawer") {
      try await self.open("long", $0)
      try await self.addOtherSessions()
      try await self.switchTo(Self.otherSession)
      _ = try await self.fixture(path: "/lab/catch-up", body: ["count": 2])
    } scenario: {
      let reads = try await self.labQuiet().reads
      try await self.switchTo(Self.labSession, settle: 0)
      try await self.settle(atMost: 4.5) { $0.reads > reads }
    }
  }

  /// The same, on a slow link: REST lands after the opening settle.
  func testReturnFromDrawerWithMessageFromWhileAwayOnASlowLink() async throws {
    try await audit("return-drawer-slow") {
      try await self.open("long", $0)
      try await self.addOtherSessions()
      try await self.switchTo(Self.otherSession)
      _ = try await self.fixture(path: "/lab/catch-up", body: ["count": 2])
      _ = try await self.fixture(path: "/lab/latency", body: ["ms": 900])
    } scenario: {
      try await self.switchTo(Self.labSession)
      try await Task.sleep(for: .seconds(4))
      _ = try await self.fixture(path: "/lab/latency", body: ["ms": 0])
    }
  }

  // What arrived while the reader was away, coming back by opening the app
  // (the read after the return brings it) or through the drawer (read as the
  // drawer arrives, so it's there in the first frame): one reply, three
  // short messages, a reply taller than the screen, ten replies of one run,
  // and ten turns the reader sent from another client (their own messages
  // never count, so only the last reply is new). A
  // reader lands at the New divider when what arrived doesn't fit, and at
  // the end with no divider when it does. One scrolled up stays put (the drawer reopens a session at the
  // bottom, so there it lands as from the bottom). Each combination is its
  // own test, so the fleet shards them across simulators:
  // `testReturnTo<Shape>_<reader>_<way>`.

  func testReturnToOneReply_bottom_foreground() async throws { try await returnCase("reply", fits: true, .bottom, .foreground) }
  func testReturnToOneReply_bottom_drawer() async throws { try await returnCase("reply", fits: true, .bottom, .drawer) }
  func testReturnToOneReply_up_foreground() async throws { try await returnCase("reply", fits: true, .up, .foreground) }
  func testReturnToOneReply_up_drawer() async throws { try await returnCase("reply", fits: true, .up, .drawer) }

  func testReturnToThreeShortMessages_bottom_foreground() async throws { try await returnCase("short", fits: true, .bottom, .foreground) }
  func testReturnToThreeShortMessages_bottom_drawer() async throws { try await returnCase("short", fits: true, .bottom, .drawer) }
  func testReturnToThreeShortMessages_up_foreground() async throws { try await returnCase("short", fits: true, .up, .foreground) }
  func testReturnToThreeShortMessages_up_drawer() async throws { try await returnCase("short", fits: true, .up, .drawer) }

  func testReturnToALongReply_bottom_foreground() async throws { try await returnCase("long", fits: false, .bottom, .foreground) }
  func testReturnToALongReply_bottom_drawer() async throws { try await returnCase("long", fits: false, .bottom, .drawer) }
  func testReturnToALongReply_up_foreground() async throws { try await returnCase("long", fits: false, .up, .foreground) }
  func testReturnToALongReply_up_drawer() async throws { try await returnCase("long", fits: false, .up, .drawer) }

  func testReturnToTenReplies_bottom_foreground() async throws { try await returnCase("many", fits: false, .bottom, .foreground) }
  func testReturnToTenReplies_bottom_drawer() async throws { try await returnCase("many", fits: false, .bottom, .drawer) }
  func testReturnToTenReplies_up_foreground() async throws { try await returnCase("many", fits: false, .up, .foreground) }
  func testReturnToTenReplies_up_drawer() async throws { try await returnCase("many", fits: false, .up, .drawer) }

  func testReturnToTurnsSentFromAnotherClient_bottom_foreground() async throws { try await returnCase("turns", fits: true, .bottom, .foreground) }
  func testReturnToTurnsSentFromAnotherClient_bottom_drawer() async throws { try await returnCase("turns", fits: true, .bottom, .drawer) }
  func testReturnToTurnsSentFromAnotherClient_up_foreground() async throws { try await returnCase("turns", fits: true, .up, .foreground) }
  func testReturnToTurnsSentFromAnotherClient_up_drawer() async throws { try await returnCase("turns", fits: true, .up, .drawer) }

  private enum Reader: String { case bottom, up }
  private enum Return: String { case foreground, drawer }

  private func returnCase(_ shape: String, fits: Bool, _ reader: Reader, _ way: Return) async throws {
    var reads = 0
    try await audit("return-\(shape)-\(reader.rawValue)-\(way.rawValue)") { appearance in
      try await self.open("long", appearance)
      if way == .drawer { try await self.addOtherSessions() }
      if reader == .up {
        self.transcriptList.swipeDown(velocity: .slow)
        try await self.settle(atMost: 1.5)
      }
      if way == .drawer {
        try await self.switchTo(Self.otherSession)
      } else {
        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(1.5))
      }
      _ = try await self.fixture(path: "/lab/catch-up", body: ["shape": shape])
      reads = try await self.labQuiet().reads
    } scenario: {
      if way == .drawer {
        try await self.switchTo(Self.labSession, settle: 0)
      } else {
        self.app.activate()
      }
      // What arrived comes with the first page read after the return.
      try await self.settle(atMost: way == .drawer ? 4.5 : 3) { $0.reads > reads }
      try self.checkLanding(shows: !fits, browsing: reader == .up && way == .foreground)
    }
  }

  /// Where the reader came to rest: at the end with no divider (everything
  /// new fits); or at the divider, under the header, with Jump
  /// to latest showing. A reader who was browsing has Jump to latest and
  /// wasn't moved.
  private func checkLanding(shows: Bool, browsing: Bool) throws {
    let divider = app.descendants(matching: .any)["transcript-new-messages"]
    let latest = button("Scroll to latest")
    let list = transcriptList.frame
    if browsing {
      XCTAssertTrue(latest.exists, "a browsing reader keeps Jump to latest")
      return
    }
    if !shows {
      XCTAssertFalse(divider.exists, "no New divider")
      XCTAssertFalse(latest.exists, "the reader follows at the end")
    } else {
      XCTAssertTrue(divider.waitForExistence(timeout: 3), "the New divider shows")
      XCTAssertTrue(latest.exists, "landed at the divider: Jump to latest shows")
      XCTAssertLessThan(divider.frame.minY, list.minY + list.height * 0.3, "the divider sits under the header")
    }
  }

  // The New divider on screen, then a change that takes it away or moves it:
  // another client (the desktop) reading the session, Mark as Read from the
  // header menu, Catch Up's Mark as Read, an earlier page moving it up, and a
  // reconnect's REST reconcile. Each from a
  // reader who returned at the bottom (landed at the divider) and one who
  // was scrolled up (left where they were). What fits on screen is
  // `testReturnToOneReply_*`.
  // `testNewDivider<Change>_<reader>`.

  func testNewDividerDesktopViewed_bottom() async throws { try await dividerCase(.viewed, .bottom) }
  func testNewDividerDesktopViewed_up() async throws { try await dividerCase(.viewed, .up) }
  func testNewDividerMarkAsRead_bottom() async throws { try await dividerCase(.markRead, .bottom) }
  func testNewDividerMarkAsRead_up() async throws { try await dividerCase(.markRead, .up) }
  func testNewDividerCatchUp_bottom() async throws { try await dividerCase(.catchUp, .bottom) }
  func testNewDividerCatchUp_up() async throws { try await dividerCase(.catchUp, .up) }
  func testNewDividerEarlierHistory_bottom() async throws { try await dividerCase(.earlierHistory, .bottom) }
  func testNewDividerEarlierHistory_up() async throws { try await dividerCase(.earlierHistory, .up) }
  func testNewDividerReconnect_bottom() async throws { try await dividerCase(.reconnect, .bottom) }
  func testNewDividerReconnect_up() async throws { try await dividerCase(.reconnect, .up) }

  private enum DividerChange: String { case viewed, markRead, catchUp, earlierHistory, reconnect }

  private func dividerCase(_ change: DividerChange, _ reader: Reader) async throws {
    let divider = app.descendants(matching: .any)["transcript-new-messages"]
    try await audit("new-divider-\(change.rawValue)-\(reader.rawValue)") { appearance in
      try await self.open("long", appearance)
      if reader == .up {
        self.transcriptList.swipeDown(velocity: .slow)
        try await self.settle(atMost: 1.5)
      }
      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .seconds(1.5))
      _ = try await self.fixture(path: "/lab/catch-up", body: ["shape": change == .earlierHistory ? "deep" : "long"])
      let reads = try await self.labQuiet().reads
      self.app.activate()
      try await self.settle(atMost: 4) { $0.reads > reads }
      // Scrolled up, the reader stays put: they scroll down to the divider.
      if reader == .up { try await self.scrollIntoMiddle(divider) }
      XCTAssertTrue(divider.waitForExistence(timeout: 3), "the New divider shows")
      if change == .markRead || change == .catchUp { try await self.sessionMenu("Mark as Unread") }
    } scenario: {
      switch change {
      case .viewed:
        _ = try await self.fixture(path: "/lab/viewed", body: [:])
      case .markRead:
        try await self.sessionMenu("Mark as Read")
      case .catchUp:
        let drawer = self.button("Open sessions")
        try await self.waitUntilStill([drawer])
        drawer.tapDrawn()
        let catchUp = self.app.buttons["drawer-catch-up"]
        XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
        try await self.waitUntilStill([catchUp])
        catchUp.tapDrawn()
        let markRead = self.app.buttons["Mark as Read"]
        XCTAssertTrue(markRead.waitForExistence(timeout: 5))
        try await Task.sleep(for: .seconds(1))
        markRead.tapDrawn()
        try await Task.sleep(for: .seconds(1.2))
        try await self.switchTo(Self.labSession, settle: 0)
      case .earlierHistory:
        // Up to the top of the window: the earlier page comes in above.
        for _ in 0..<4 {
          self.transcriptList.swipeDown(velocity: .fast)
          try await Task.sleep(for: .seconds(1.2))
        }
      case .reconnect:
        _ = try await self.fixture(path: "/lab/catch-up", body: ["count": 1])
        _ = try await self.fixture(path: "/lab/reconnect", body: [:])
      }
      try await self.settle(atMost: 3)
    }
  }

  /// Drags the transcript, without a fling, until `element` sits in the
  /// middle of the screen.
  private func scrollIntoMiddle(_ element: XCUIElement) async throws {
    let list = transcriptList
    for _ in 0..<10 {
      let frame = list.frame
      let low = frame.minY + frame.height * 0.3, high = frame.maxY - frame.height * 0.3
      var drag: CGFloat = -260
      if element.exists, !element.frame.isEmpty {
        let y = element.frame.midY
        if y >= low, y <= high { return }
        drag = y < low ? min(low - y + 40, 260) : -min(y - high + 40, 260)
      }
      let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: drag < 0 ? 0.7 : 0.3))
      start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: drag)), withVelocity: .slow, thenHoldForDuration: 0.4)
      try await settle(atMost: 1.5)
    }
  }

  /// Opens the session's header menu and picks `item`.
  private func sessionMenu(_ item: String) async throws {
    let menu = app.buttons["session-menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    try await waitUntilStill([menu])
    menu.tapDrawn()
    let button = app.buttons[item]
    XCTAssertTrue(button.waitForExistence(timeout: 5), "\(item) is in the header menu")
    try await Task.sleep(for: .milliseconds(500))
    button.tap()
    try await Task.sleep(for: .milliseconds(800))
  }

  /// Back in a session whose reply is still streaming.
  func testReturnWhileAReplyStreams() async throws {
    try await audit("return-streaming") {
      try await self.open("playground", $0)
      try await self.addOtherSessions()
      try await self.play("reply-long", tps: 25)
      try await Task.sleep(for: .seconds(1.5))
      try await self.switchTo(Self.otherSession)
      try await Task.sleep(for: .seconds(1.5))
    } scenario: {
      try await self.switchTo(Self.labSession)
      try await Task.sleep(for: .seconds(6))
    }
  }

  /// Back from the background after the connection dropped: the stream
  /// reconnects and the refresh brings what arrived meanwhile.
  func testReturnAfterAReconnect() async throws {
    try await audit("return-reconnect") {
      try await self.open("long", $0)
    } scenario: {
      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .seconds(1.5))
      _ = try await self.fixture(path: "/lab/catch-up", body: ["count": 2])
      self.app.activate()
      try await Task.sleep(for: .seconds(4))
    }
  }

  /// A cold launch into the last-viewed session, drawn from its persisted
  /// snapshot, then refreshed with what arrived since.
  func testColdLaunchIntoTheLastViewedSession() async throws {
    keepsDiskCache = true
    defer { keepsDiskCache = false }
    var appearance = "dark"
    // The setup's own launch restores the last run's snapshot, which the
    // lab's reset has made stale; only the relaunch is audited.
    try await audit("cold-launch", auditsSetup: false) {
      appearance = $0
      try await self.open("long", $0)
      try await Task.sleep(for: .seconds(1.5))
      self.app.terminate()
      _ = try await self.fixture(path: "/lab/catch-up", body: ["count": 2])
    } scenario: {
      self.launch(arguments: self.interfaceStyleArguments(appearance) + ["-lab-motion-trace"])
      try await Task.sleep(for: .seconds(5))
    }
  }

  /// Back and forth between two sessions, quickly.
  func testSwitchingSessionsQuickly() async throws {
    try await audit("switch-quickly") {
      try await self.open("long", $0)
      try await self.addOtherSessions()
    } scenario: {
      for _ in 0..<2 {
        try await self.switchTo(Self.otherSession, settle: 0.3)
        try await self.switchTo(Self.labSession, settle: 0.3)
      }
      try await Task.sleep(for: .seconds(3))
    }
  }

  /// A whole turn arriving at a following reader: a message from elsewhere,
  /// Working, a Used N group forming, streamed paragraphs, an image collage,
  /// a notice folding into Updates, and Working's finish into the copy button.
  func testATurnArrivesAtTheBottom() async throws {
    try await audit("turn-following") {
      try await self.open("long", $0)
    } scenario: {
      _ = try await self.fixture(path: "/lab/turn", body: ["intervalMs": 700])
      try await self.waitForLabStreamToEnd(timeout: 30)
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// A long reply streaming word by word to a following reader, through
  /// Working's handoff and the settle: every wrapped line grows in behind a
  /// soft edge that only ever brightens.
  func testALongReplyStreamsAtTheBottom() async throws {
    try await audit("long-reply-following") {
      try await self.open("playground", $0)
    } scenario: {
      // About 4 s of words at 40 a second, then the settle.
      try await self.play("reply-long", tps: 40)
      try await Task.sleep(for: .seconds(8))
    }
  }

  /// Typing lines into the composer and deleting them again at the end of a
  /// session: each line the field gains or loses rides its spring, and the
  /// reader at the end rides the composer's drawn top with it (no snap).
  func testTypingAddsAndRemovesLines() async throws {
    try await audit("typing-lines") {
      try await self.open("long", $0)
      self.answerField(named: "Message").tap()
      XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5), "The keyboard came up")
      try await Task.sleep(for: .seconds(1))
    } scenario: {
      for chunk in ["Can you check why the drawer ", "stutters when four sessions ", "stream at once?\n", "Then the header.\n", "Thanks"] {
        self.app.typeText(chunk)
        try await Task.sleep(for: .milliseconds(400))
      }
      for count in [6, 17, 16, 30] {
        self.app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count))
        try await Task.sleep(for: .milliseconds(400))
      }
      try await Task.sleep(for: .seconds(1))
    }
  }

  /// Sending a three-line draft: the composer shrinks on the send flight's
  /// spring and the transcript rides it, with no snap.
  func testSendingAMultilineDraft() async throws {
    try await audit("send-lines", auditsSetup: false) {
      try await self.open("long", $0)
      self.answerField(named: "Message").tap()
      XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5), "The keyboard came up")
      self.app.typeText("Can you check why the drawer stutters\nwhen four sessions stream at once?\nThen the header.")
      try await Task.sleep(for: .seconds(1))
    } scenario: {
      let send = self.button("Send message")
      XCTAssertTrue(send.waitForExistence(timeout: 5))
      try await self.waitUntilStill([send])
      send.tapDrawn()
      try await Task.sleep(for: .seconds(1.5))
    }
  }

  /// The same turn while the reader browses history, then Jump to latest.
  func testATurnArrivesWhileBrowsingThenJumpToLatest() async throws {
    try await audit("turn-browsing-jump") {
      try await self.open("long", $0)
      self.transcriptList.swipeDown(velocity: .slow)
      try await Task.sleep(for: .seconds(1.5))
    } scenario: {
      _ = try await self.fixture(path: "/lab/turn", body: ["intervalMs": 700])
      try await self.waitForLabStreamToEnd(timeout: 30)
      try await Task.sleep(for: .seconds(1))
      let latest = self.button("Scroll to latest")
      XCTAssertTrue(latest.waitForExistence(timeout: 5))
      try await self.waitUntilStill([latest])
      latest.tapDrawn()
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// A running tool finishing, a Used N group growing, and a group opening
  /// and closing.
  func testToolRowsGrowOpenAndClose() async throws {
    try await audit("tools") {
      try await self.open("playground", $0)
    } scenario: {
      try await self.play("tool-burst")
      try await Task.sleep(for: .seconds(6))
      try await self.play("tool")
      try await Task.sleep(for: .seconds(4))
      let group = self.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Used'")).allElementsBoundByIndex.last { $0.isHittable }
      if let group {
        group.tap()
        try await Task.sleep(for: .seconds(1.5))
        group.tap()
        try await Task.sleep(for: .seconds(1.5))
      }
    }
  }

  /// A steering message promoting past Working, and a queued one delivering.
  func testSteeringPromotesAndQueuedDelivers() async throws {
    try await audit("steering") {
      try await self.open("playground", $0)
    } scenario: {
      try await self.play("steering")
      try await Task.sleep(for: .seconds(7))
      try await self.play("queued")
      try await Task.sleep(for: .seconds(8))
    }
  }

  /// A compaction queued, running, and completing.
  func testCompactionRows() async throws {
    try await audit("compaction") {
      try await self.open("playground", $0)
    } scenario: {
      try await self.play("compaction")
      try await Task.sleep(for: .seconds(7))
    }
  }

  /// The keyboard showing and hiding under a following reader.
  func testKeyboardShowsAndHides() async throws {
    try await audit("keyboard") {
      try await self.open("long", $0)
    } scenario: {
      let message = self.answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      message.tap()
      try await Task.sleep(for: .seconds(1.5))
      // The first short drag dismisses it.
      let start = self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
      start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 20)), withVelocity: .slow, thenHoldForDuration: 0.3)
      try await Task.sleep(for: .seconds(2))
      // And up again, with the reader following.
      message.tap()
      try await Task.sleep(for: .seconds(1.5))
    }
  }

  /// Sending from the composer: send flight into the bubble, Working, streamed
  /// reply, and Working handing off to the reply-end copy button.
  func testComposerSendAndReply() async throws {
    try await audit("send") {
      try await self.open("long", $0)
    } scenario: {
      let message = self.answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      message.tap()
      try await Task.sleep(for: .milliseconds(800))
      message.typeText("Check the animation timing")
      let send = self.button("Send message")
      XCTAssertTrue(send.waitForExistence(timeout: 5))
      try await self.waitUntilStill([send])
      send.tapDrawn()
      _ = self.text(containing: "Final streamed message").waitForExistence(timeout: 25)
      try await Task.sleep(for: .seconds(2.5))
    }
  }

  /// Model list open/close, level picker open/close, and `ModelSwitchRule`
  /// settling in above the message that applied it.
  func testModelSwitchRowAndLevelPicker() async throws {
    try await audit("model-switch") {
      try await self.open("markdown", $0)
      _ = try await self.fixture(path: "/lab/reply-delay", body: ["ms": 2500])
    } scenario: {
      let message = self.answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      if !self.app.buttons["Choose model"].exists {
        message.tap()
        try await Task.sleep(for: .milliseconds(700))
      }
      let choose = self.app.buttons["Choose model"]
      if choose.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([choose])
        choose.tapDrawn()
        let pro = self.app.buttons["model-row-fixture/fixture-pro"]
        if pro.waitForExistence(timeout: 5) {
          try await Task.sleep(for: .milliseconds(600))
          pro.tapDrawn()
          try await Task.sleep(for: .milliseconds(900))
        }
      }
      let level = self.app.descendants(matching: .any)["composer-level"]
      if level.waitForExistence(timeout: 1) {
        try await self.waitUntilStill([level])
        level.tapDrawn()
        let track = self.app.descendants(matching: .any)["level-panel"]
        if track.waitForExistence(timeout: 5) {
          try await Task.sleep(for: .milliseconds(500))
          let frame = track.frame
          track.coordinate(withNormalizedOffset: CGVector(dx: (22 + (frame.width - 44) * 2 / 3) / max(1, frame.width), dy: 0.5)).tap()
          try await Task.sleep(for: .milliseconds(800))
        }
      } else if choose.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([choose])
        choose.tapDrawn()
        let thinking = self.app.buttons["Thinking"]
        if thinking.waitForExistence(timeout: 5) {
          thinking.tap()
          let high = self.app.buttons["High"]
          if high.waitForExistence(timeout: 5) { high.tap() }
          try await Task.sleep(for: .milliseconds(500))
          let cancel = self.app.buttons["Cancel"]
          if cancel.exists { cancel.tap() }
          try await Task.sleep(for: .milliseconds(800))
        }
      }
      if !self.app.keyboards.firstMatch.exists {
        message.tap()
        try await Task.sleep(for: .milliseconds(600))
      }
      message.typeText("Use Fixture Pro High")
      let send = self.button("Send message")
      if send.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([send])
        send.tapDrawn()
      }
      _ = self.text(containing: "Final streamed message").waitForExistence(timeout: 25)
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// Link preview entries expanding (`Show All Links`) and collapsing back
  /// (`Show Fewer Links`) on the disclosure motion.
  func testLinkPreviewsExpandAndCollapse() async throws {
    try await audit("link-previews", auditsSetup: false) {
      try await self.open("rich-link-previews", $0)
      let more = self.app.buttons["link-preview-more"]
      for _ in 0..<3 where !more.exists {
        self.transcriptList.swipeDown(velocity: .slow)
        try await Task.sleep(for: .milliseconds(700))
      }
      if more.exists, more.frame.minY > 320 || more.frame.minY < 160 {
        let start = self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: 260 - more.frame.minY))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        try await Task.sleep(for: .seconds(1.2))
      }
    } scenario: {
      let more = self.app.buttons["link-preview-more"]
      XCTAssertTrue(more.waitForExistence(timeout: 8), "Compact link list shows its expand chevron")
      XCTAssertEqual(more.label, "Show All Links")
      try await self.waitUntilStill([more])
      more.tapDrawn()
      try await self.waitUntil(timeout: 5) { more.label == "Show Fewer Links" }
      try await Task.sleep(for: .seconds(1.4))
      try await self.waitUntilStill([more])
      more.tapDrawn()
      try await self.waitUntil(timeout: 5) { more.label == "Show All Links" }
      try await Task.sleep(for: .seconds(1.4))
    }
  }

  /// Day and time stamps across a week-long session, plus today's stamp
  /// arriving with the first message sent today.
  func testDayStampsAndFirstMessageOfTheDay() async throws {
    try await audit("day-stamps") {
      try await self.open("days-yesterday", $0)
      _ = try await self.fixture(path: "/lab/reply-delay", body: ["ms": 2000])
    } scenario: {
      let message = self.answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 5))
      message.tap()
      try await Task.sleep(for: .milliseconds(700))
      message.typeText("Morning check on stamps")
      let send = self.button("Send message")
      if send.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([send])
        send.tapDrawn()
      }
      _ = self.text(containing: "Final streamed message").waitForExistence(timeout: 25)
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// Opening Catch Up from the drawer, swiping through unread/waiting cards,
  /// and returning to the session.
  func testCatchUpSwipeAndReturn() async throws {
    try await audit("catch-up") {
      try await self.open("long", $0)
      _ = try await self.fixture(path: "/lab/other-session", body: ["action": "add"])
      _ = try await self.fixture(path: "/lab/other-session", body: ["action": "input"])
      _ = try await self.fixture(path: "/lab/other-session", body: ["action": "done", "ms": 200])
      try await Task.sleep(for: .seconds(1.2))
    } scenario: {
      let drawer = self.button("Open sessions")
      if drawer.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([drawer])
        drawer.tapDrawn()
      }
      let catchUp = self.app.buttons["drawer-catch-up"]
      if catchUp.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([catchUp])
        catchUp.tapDrawn()
        try await Task.sleep(for: .seconds(1.2))
        let swipeStart = self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.45))
        let swipeEnd = self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.46))
        swipeStart.press(forDuration: 0.06, thenDragTo: swipeEnd, withVelocity: XCUIGestureVelocity(420), thenHoldForDuration: 0)
        try await Task.sleep(for: .seconds(1.2))
        let leave = self.app.buttons["Leave Catch Up"]
        if leave.exists {
          leave.tapDrawn()
          try await Task.sleep(for: .seconds(1.2))
        }
      }
      try await self.switchTo(Self.labSession, settle: 1.5)
    }
  }

  /// Expanding a subagent card, pushing its child session, and popping back
  /// to the parent session.
  func testSubagentPushAndPop() async throws {
    try await audit("subagent-push-pop") {
      try await self.open("subagent", $0)
    } scenario: {
      let used = self.button("Used 1 tool")
      if used.waitForExistence(timeout: 8) {
        try await self.waitUntilStill([used])
        used.tapDrawn()
        let task = self.app.buttons["subagent-task"]
        if task.waitForExistence(timeout: 5) {
          try await Task.sleep(for: .milliseconds(600))
          task.tapDrawn()
          let back = self.app.buttons["subagent-back"]
          if back.waitForExistence(timeout: 8) {
            try await Task.sleep(for: .seconds(1.2))
            back.tapDrawn()
            try await Task.sleep(for: .seconds(1.4))
          }
        }
      }
    }
  }

  /// Background-work capsule count changes and morphing into the panel and back.
  func testBackgroundWorkCapsuleCountsAndPanel() async throws {
    try await audit("background-work") {
      try await self.open("background-work", $0)
    } scenario: {
      _ = try await self.fixture(path: "/lab/background-work", body: ["counts": [2, 2]])
      try await Task.sleep(for: .seconds(1.2))
      _ = try await self.fixture(path: "/lab/background-work", body: ["counts": [1, 2]])
      try await Task.sleep(for: .seconds(1.2))
      let capsule = self.app.buttons["background-activity"]
      if capsule.waitForExistence(timeout: 5) {
        try await self.waitUntilStill([capsule])
        capsule.tapDrawn()
        let panel = self.app.descendants(matching: .any)["background-work-panel"]
        if panel.waitForExistence(timeout: 5) {
          try await Task.sleep(for: .seconds(1.2))
          self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
          try await Task.sleep(for: .seconds(1.2))
        }
      }
    }
  }

  /// Replays a recorded workload (`/lab/replay`) while auditing transcript motion.
  func testWorkloadReplay() async throws {
    let replayFile = environment["MOTION_AUDIT_REPLAY"] ?? environment["TEST_RUNNER_MOTION_AUDIT_REPLAY"]
    var primarySessionID = Self.labSession
    try await audit("workload-replay") { appearance in
      self.continueAfterFailure = false
      self.app.terminate()
      var resetBody: [String: Any] = ["speed": 2.0, "loop": false, "action": "reset"]
      if let replayFile, !replayFile.isEmpty { resetBody["file"] = replayFile }
      let data = try await self.fixture(path: "/lab/replay", body: resetBody)
      if let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
         let primary = info["primaryRootSessionID"] as? String, !primary.isEmpty {
        primarySessionID = primary
      }
      self.launch(arguments: self.interfaceStyleArguments(appearance) + self.traceArguments)
      try await self.switchTo(primarySessionID, settle: 1.5)
      XCTAssertTrue(self.transcriptList.waitForExistence(timeout: 10))
    } scenario: {
      var startBody: [String: Any] = ["speed": 2.0, "loop": false, "action": "start"]
      if let replayFile, !replayFile.isEmpty { startBody["file"] = replayFile }
      _ = try await self.fixture(path: "/lab/replay", body: startBody)
      try await Task.sleep(for: .seconds(6))
      _ = try await self.fixture(path: "/lab/replay", body: ["action": "stop"])
      try await Task.sleep(for: .seconds(1.5))
    }
  }

  // MARK: Driving

  private var traceArguments: [String] {
    [
      "-lab-motion-trace",
      "-lab-scroll-trace",
      "-lab-glass-trace",
      "-lab-count-trace",
      "-lab-promotion-trace",
      "-lab-working-trace",
      "-lab-link-previews",
      "-lab-motion-watch",
    ]
  }

  func open(_ checkpoint: String, _ appearance: String, landedOn text: String? = nil) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: checkpoint)
    launch(arguments: interfaceStyleArguments(appearance) + traceArguments)
    // Everything is tapped directly once hittable: `tap` swipes whatever
    // scrolls to reveal a control that is still sliding in, which can
    // scroll the transcript and leave the reader browsing.
    try await switchTo(Self.labSession, settle: 0)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    if let text {
      // Just after the opening lands on this text: what comes next is audited.
      XCTAssertTrue(self.text(containing: text).waitForExistence(timeout: 10))
      try await Task.sleep(for: .seconds(0.3))
    } else {
      try await settle(atMost: 2)
    }
  }

  private func play(_ action: String, tps: Int = 60) async throws {
    _ = try await fixture(path: "/lab/play", body: ["action": action, "delayMs": 400, "tps": tps])
  }

  private func addOtherSessions() async throws {
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(0.5))
  }

  /// Opens the drawer and taps a session's row; the card slides back over it.
  /// Taps land by coordinate once the control rests on screen: the header's
  /// glass controls can report themselves not hittable (iOS 27), and `tap`
  /// would swipe whatever scrolls to reveal them.
  private func switchTo(_ sessionID: String, settle: Double = 1.5) async throws {
    let drawer = button("Open sessions")
    let row = drawerRow(sessionID)
    let list = transcriptList
    let width = app.windows.firstMatch.frame.width
    // The drawer's rows exist under the session card too: it's open once
    // the card has slid off them. The card's drawer button says where it is
    // even when the session couldn't load and has no list (a remembered
    // session the lab no longer has).
    func drawerOpen() -> Bool {
      if drawer.exists { return drawer.frame.minX > width * 0.5 }
      return !list.exists || list.frame.minX > width * 0.5
    }
    // A launch without a remembered session opens on the drawer.
    try await waitUntil(timeout: 20) { drawer.exists || drawerOpen() }
    if !drawerOpen() {
      try await waitUntilStill([drawer])
      drawer.tapDrawn()
    }
    try await waitUntil(timeout: 8) { drawerOpen() && row.exists }
    try await waitUntilStill([row])
    row.tapDrawn()
    try await self.settle(atMost: settle)
  }

  /// `/lab/motion-quiet`: the lab's clock, the newest motion-trace frame it
  /// has (the trace records a frame only when something drawn changed), and
  /// the lab session's page reads.
  private struct LabQuiet {
    var now: Int
    var last: Int
    var reads: Int
  }

  private func labQuiet() async throws -> LabQuiet {
    let object = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/motion-quiet")) as? [String: Any] ?? [:]
    return LabQuiet(now: object["now"] as? Int ?? 0, last: object["last"] as? Int ?? 0, reads: object["reads"] as? Int ?? 0)
  }

  /// Lets the motion play out instead of a fixed pause: once `ready` holds
  /// (the read that brings what the scenario waits for), until nothing drawn
  /// has changed for `quiet` seconds, counted from no earlier than this call,
  /// and two polls agree. Never longer than `atMost`, the pause it replaces,
  /// so a scenario that never settles records exactly what it did before.
  private func settle(atMost: Double, quiet: Double = 1.0, until ready: ((LabQuiet) -> Bool)? = nil) async throws {
    guard atMost > 0 else { return }
    let deadline = Date().addingTimeInterval(atMost)
    var readyAt: Int?
    var previous: Int?
    while Date() < deadline {
      let state = try await labQuiet()
      if readyAt == nil, ready?(state) ?? true { readyAt = state.now }
      if let readyAt {
        if state.now - max(state.last, readyAt) >= Int(quiet * 1000), previous == state.last { return }
        previous = state.last
      }
      let left = deadline.timeIntervalSinceNow
      if left > 0 { try await Task.sleep(for: .seconds(min(0.3, left))) }
    }
  }

  /// After a scenario: every frame it drew has reached the lab (a chunk
  /// posts within half a second of the last change) once the trace has been
  /// still for a second, over at least half a second here. At most the
  /// second the audit used to wait.
  private func waitForTraceToPost() async throws {
    let start = Date()
    let deadline = start.addingTimeInterval(1)
    var previous: Int?
    while Date() < deadline {
      let state = try await labQuiet()
      if Date().timeIntervalSince(start) >= 0.5, state.now - state.last >= 1000, previous == state.last { return }
      previous = state.last
      let left = deadline.timeIntervalSinceNow
      if left > 0 { try await Task.sleep(for: .seconds(min(0.25, left))) }
    }
  }

  // MARK: Audit

  /// Runs `setup`, then records `scenario` and audits what it drew, in each
  /// appearance.
  func audit(
    _ name: String,
    auditsSetup: Bool = true,
    checksImages: Bool = false,
    setup: @escaping (String) async throws -> Void,
    scenario: @escaping () async throws -> Void
  ) async throws {
    var failures: [String] = []
    for appearance in appearances {
      // From before the setup, so opening the session is audited too.
      var started = Date()
      try await setup(appearance)
      if !auditsSetup { started = Date() }
      try await scenario()
      try await waitForTraceToPost()
      let scrollTrace = transcriptList.exists ? (transcriptList.value as? String) : nil
      let glassElement = app.descendants(matching: .any)["background-work-glass-trace"]
      let glassTrace = glassElement.exists ? (glassElement.value as? String) : nil
      let (frames, raw, extraTraces) = try await motionFrames(since: started)
      XCTAssertFalse(frames.isEmpty, "\(name) (\(appearance)): no motion trace; was the app launched with -lab-motion-trace?")
      var findings = MotionAuditDetector.findings(in: frames)
      findings += try blankRows(in: frames)
      if checksImages { findings += Self.imageFindings(in: frames) }
      var report = MotionAuditDetector.report(scenario: "\(name) (\(appearance))", frames: frames, findings: findings)
      if checksImages {
        let first = Set(frames.first?.boxes.filter { $0.kind == "image" }.map(\.id) ?? [])
        let tiles = Set(frames.flatMap { $0.boxes.filter { $0.kind == "image" }.map(\.id) })
        report += "  image-tiles: \(tiles.count) traced, \(tiles.subtracting(first).count) entered\n"
        XCTAssertFalse(tiles.subtracting(first).isEmpty, "\(name) (\(appearance)): no image tile entered while traced")
      }
      if let scrollTrace, !scrollTrace.isEmpty { report += "  scroll-trace: \(scrollTrace)\n" }
      if let glassTrace, !glassTrace.isEmpty { report += "  glass-trace: \(glassTrace)\n" }
      for line in extraTraces { report += "  \(line)\n" }
      write(report, findings: findings, name: "\(name)-\(appearance)", raw: raw, scrollTrace: scrollTrace, glassTrace: glassTrace)
      let errors = findings.filter(\.kind.isError)
      if !errors.isEmpty { failures.append(report) }
      app.terminate()
    }
    if !reportOnly, !failures.isEmpty {
      XCTFail("Transcript motion jumps:\n" + failures.joined(separator: "\n\n"))
    }
  }

  func motionFrames(since start: Date) async throws -> ([MotionFrame], [[String: Any]], [String]) {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let since = Int(start.timeIntervalSince1970 * 1000)
    let marks = state?["windowMarks"] as? [[String: Any]] ?? []
    let raw = marks
      .filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
    let promotions = marks.filter { ($0["name"] as? String == "promotion_trace") && (($0["t"] as? Int ?? 0) >= since) }
    let workings = marks.filter { ($0["name"] as? String == "working_trace") && (($0["t"] as? Int ?? 0) >= since) }
    var extra: [String] = []
    if !promotions.isEmpty {
      let counts = promotions.map { ($0["frames"] as? [Any])?.count ?? 0 }
      extra.append("promotion-trace: \(promotions.count) trace(s), frames=\(counts)")
    }
    if !workings.isEmpty {
      let counts = workings.map { ($0["frames"] as? [Any])?.count ?? 0 }
      extra.append("working-trace: \(workings.count) trace(s), frames=\(counts)")
    }
    var launches: [String: Int] = [:]
    let kept = raw.filter { ($0["w"] as? Int ?? 0) >= since }
    let frames = kept.compactMap(MotionFrame.init)
    for frame in frames where launches[frame.launch] == nil { launches[frame.launch] = frame.wall }
    return (frames.sorted { (launches[$0.launch] ?? 0, $0.index) < (launches[$1.launch] ?? 0, $1.index) }, kept, extra)
  }

  /// Every row on screen at rest draws something.
  private func blankRows(in frames: [MotionFrame]) throws -> [MotionFinding] {
    guard let last = frames.last, transcriptList.exists, last.cardX < 1 else { return [] }
    let list = transcriptList.frame
    return try last.rows.compactMap { row in
      guard row.h >= 14, row.alpha > 0.9, row.y >= last.visibleTop, row.bottom <= last.visibleBottom,
            !["history", "empty"].contains(row.kind) else { return nil }
      let frame = CGRect(x: list.minX, y: list.minY + row.y, width: list.width, height: row.h)
      let ink = try app.inkFraction(in: frame)
      guard ink < 0.002 else { return nil }
      return MotionFinding(kind: .blank, frame: last.index, time: last.wall - (frames.first?.wall ?? 0), rows: [row.id],
                           detail: String(format: "%@ at y %.0f, h %.0f drew %.4f ink at rest", row.kind, row.y, row.h, ink))
    }
  }

  private func write(_ report: String, findings: [MotionFinding], name: String, raw: [[String: Any]], scrollTrace: String? = nil, glassTrace: String? = nil) {
    let attachment = XCTAttachment(string: report)
    attachment.name = "motion-audit-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    // The frames themselves when something failed: remote runs can't keep files.
    if findings.contains(where: \.kind.isError), let data = try? JSONSerialization.data(withJSONObject: raw) {
      let frames = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      frames.name = "motion-audit-\(name)-frames"
      frames.lifetime = .keepAlways
      add(frames)
    }
    let directory: URL = if let custom = environment["MOTION_AUDIT_OUT_DIR"] ?? environment["TEST_RUNNER_MOTION_AUDIT_OUT_DIR"], !custom.isEmpty {
      URL(fileURLWithPath: custom)
    } else {
      URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".lab-output/motion-audit")
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? report.write(to: directory.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
    try? JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent("\(name).json"))
    let counts = Dictionary(grouping: findings, by: \.kind.rawValue).mapValues(\.count)
    var summaryObj: [String: Any] = ["scenario": name, "t": Int(Date().timeIntervalSince1970), "counts": counts]
    if let scrollTrace, !scrollTrace.isEmpty { summaryObj["scrollTrace"] = scrollTrace }
    if let glassTrace, !glassTrace.isEmpty { summaryObj["glassTrace"] = glassTrace }
    let line = (try? JSONSerialization.data(withJSONObject: summaryObj))
      .flatMap { String(data: $0, encoding: .utf8) }
    if let line, let handle = try? FileHandle(forWritingTo: directory.appendingPathComponent("summary.jsonl")) {
      handle.seekToEndOfFile()
      handle.write(Data((line + "\n").utf8))
      try? handle.close()
    } else if let line {
      try? (line + "\n").write(to: directory.appendingPathComponent("summary.jsonl"), atomically: true, encoding: .utf8)
    }
  }
}
