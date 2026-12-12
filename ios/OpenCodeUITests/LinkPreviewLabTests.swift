import Foundation
import XCTest

/// The `rich-link-previews` checkpoint: a lone PR (one row), six mixed links
/// (issue, repository, an X post, a deleted post, a video, a docs page) as
/// compact lines, the first three shown until the Copy row's “3 more”, then a
/// PR and a commit as two lines.
@MainActor
final class LinkPreviewLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    super.launchEnvironment.merging(["OPENCODE_LAB_MARKS_URL": serverURL + "/lab/mark"]) { _, new in new }
  }
  private var cards: XCUIElementQuery { app.descendants(matching: .any).matching(identifier: "link-preview-card") }
  private func card(_ prefix: String) -> XCUIElement {
    cards.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
  }

  /// The six links of the mixed reply, in reading order, once loaded.
  private var mixed: [XCUIElement] {
    [
      card("acme/widget #1234, Open"), card("acme/widget, ★"), card("Example Dev,"),
      card("Post unavailable, @deleted_post"), card("Resilient uploads on bad networks"), card("Background transfers, docs.example.org"),
    ]
  }

  private func open(
    mode: String = "rich-link-previews",
    appearance: String = "dark",
    arguments: [String] = [],
    waitForPreviews: Bool = true
  ) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: mode)
    launch(arguments: interfaceStyleArguments(appearance) + ["-lab-link-previews"] + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    let title = app.buttons["session-title"]
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    let anyPreview = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier == 'link-preview-card' OR identifier == 'link-preview-row'")
    ).firstMatch
    if !anyPreview.waitForExistence(timeout: 15) {
      capture("rich-links-missing-cards")
      XCTFail("No link cards: \(app.debugDescription)")
    }
    if waitForPreviews {
      try await Task.sleep(for: .seconds(2))
    }
  }

  /// Like `waitUntilStill`, but frames match within half a point: at a
  /// fractional scroll position separate snapshots differ in the last bits.
  /// A busy simulator takes seconds to read six frames, so it allows 15 s.
  private func waitUntilSettled(_ elements: [XCUIElement], timeout: TimeInterval = 15) async throws {
    var previous: [CGRect] = []
    var still = 0
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      let frames = elements.allSatisfy(\.exists) ? elements.map(\.frame) : []
      let same = !frames.isEmpty && frames.count == previous.count
        && zip(frames, previous).allSatisfy { abs($0.minY - $1.minY) < 0.5 && abs($0.height - $1.height) < 0.5 }
      still = same ? still + 1 : 0
      if still >= 2 { return }
      previous = frames
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Still moving after \(timeout) s: \(previous)")
  }

  /// Drags the list by `distance` points without a fling, so the reader
  /// browses exactly where they let go.
  private func drag(by distance: CGFloat) {
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let end = start.withOffset(CGVector(dx: 0, dy: distance))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
  }

  func testALoneLinkIsTheSameRowAsAListEntry() async throws {
    for appearance in ["light", "dark"] {
      try await open(appearance: appearance)
      try await waitUntil { self.card("acme/widget #1251, Merged").exists && self.card("acme/widget · a1b2c3d").exists }
      let pair = [card("acme/widget #1251, Merged"), card("acme/widget · a1b2c3d")]
      XCTAssertEqual(pair[1].frame.minY - pair[0].frame.maxY, 0, accuracy: 1.5, "Two links are two lines, a hairline apart")
      XCTAssertFalse(app.buttons["link-preview-more"].exists && app.buttons["link-preview-more"].frame.minY > pair[1].frame.maxY, "Two links don't fold")
      XCTAssertFalse(app.buttons["link-preview-expand"].exists, "No carousel or Show All")
      XCTAssertFalse(app.descendants(matching: .any)["link-preview-row"].exists)
      capture("rich-links-pair-\(appearance)")

      // The mixed reply shows its first three links; “3 more” on its Copy row.
      for _ in 0..<4 where !mixed[0].exists { app.swipeDown(velocity: .slow) }
      XCTAssertTrue(mixed[0].waitForExistence(timeout: 3))
      drag(by: 200 - mixed[0].frame.minY)
      let more = app.buttons["link-preview-more"]
      XCTAssertTrue(more.waitForExistence(timeout: 3))
      XCTAssertEqual(more.label, "Show All Links")
      XCTAssertEqual(more.value as? String, "3 of 6 links shown")
      XCTAssertGreaterThan(more.frame.minX, app.frame.midX, "The chevron sits at the right end of the Copy row")
      let copy = app.buttons.matching(identifier: "reply-copy").allElementsBoundByIndex
        .min { abs($0.frame.midY - more.frame.midY) < abs($1.frame.midY - more.frame.midY) }
      XCTAssertEqual(try XCTUnwrap(copy).frame.midY, more.frame.midY, accuracy: 2, "On the Copy row")
      XCTAssertEqual(try XCTUnwrap(copy).frame.height, more.frame.height, accuracy: 1, "The chevron's target is as tall as Copy's")
      XCTAssertFalse(mixed[3].exists, "The fourth link waits behind the chevron")
      capture("rich-links-folded-\(appearance)")
      more.tap()
      try await waitUntil { self.mixed.allSatisfy(\.exists) }
      XCTAssertEqual(more.label, "Show Fewer Links")
      XCTAssertEqual(more.value as? String, "6 of 6 links shown")

      // Entries in reading order, one column, no gaps.
      try await waitUntilSettled(mixed)
      for (first, second) in zip(mixed, mixed.dropFirst()) {
        XCTAssertEqual(second.frame.minY - first.frame.maxY, 0, accuracy: 1.5, "Lines meet at a hairline")
        XCTAssertGreaterThanOrEqual(first.frame.height, 44, "\(first.label) keeps a 44 pt target")
        XCTAssertEqual(first.frame.minX, second.frame.minX, accuracy: 1)
        XCTAssertEqual(first.frame.width, second.frame.width, accuracy: 1)
      }
      let visible = mixed.filter { $0.isHittable && app.frame.contains($0.frame) }
      XCTAssertGreaterThan(visible.count, 2, "Several whole entries are visible")
      for element in visible {
        XCTAssertGreaterThan(try app.inkFraction(in: element.frame), 0.02, "Metadata paints, not just accessibility")
      }
      capture("rich-links-mixed-\(appearance)")
      XCTAssertGreaterThanOrEqual(more.frame.width, 44, "The chevron alone keeps a wide target")
      more.tap()
      try await waitUntil { !self.mixed[3].exists && more.label == "Show All Links" }

      // The lone link is a row like the entries: same column, same height.
      let entryFrame = mixed[0].frame
      app.swipeDown(); app.swipeDown()
      try await Task.sleep(for: .milliseconds(700))
      let lone = card("acme/widget #1240, Open")
      XCTAssertTrue(lone.waitForExistence(timeout: 5))
      XCTAssertEqual(lone.frame.minX, entryFrame.minX, accuracy: 1)
      XCTAssertEqual(lone.frame.width, entryFrame.width, accuracy: 1)
      XCTAssertEqual(lone.frame.height, entryFrame.height, accuracy: 2, "Compact lines are one height, lone or listed")
      XCTAssertGreaterThan(try app.inkFraction(in: lone.frame), 0.02)
      capture("rich-links-lone-\(appearance)")

      // Holding an entry previews its card and offers the link menu.
      app.swipeUp()
      try await Task.sleep(for: .milliseconds(700))
      // Folded again, the second line is still shown.
      let post = card("Example Dev,")
      if !post.isHittable { app.swipeUp(); try await Task.sleep(for: .milliseconds(700)) }
      XCTAssertTrue(post.isHittable)
      holdForMenu(post, duration: 0.7)
      XCTAssertTrue(app.buttons["Copy Link"].waitForExistence(timeout: 5))
      capture("rich-links-menu-\(appearance)")
      try withoutSettling { app.buttons["Copy Link"].tap() }
      app.terminate()
    }
  }

  /// Every kind of link alone in its reply is the same row as in a list:
  /// one leading column, one height for one-line titles, no box.
  func testEveryLoneLinkIsAListRow() async throws {
    for appearance in ["light", "dark"] {
      try await open(mode: "rich-link-singles", appearance: appearance)
      let rows = [
        card("acme/widget #1234, Open"), card("acme/widget · a1b2c3d"), card("Example Dev,"),
        card("Resilient uploads on bad networks"), card("Background transfers, docs.example.org"),
        card("Post unavailable, @deleted_post"), card("acme/widget #1251, Merged"), card("acme/widget, ★"),
      ]
      capture("rich-links-singles-bottom-\(appearance)")
      // Frames are recorded when seen: rows scrolled away leave the tree.
      var seen: [String: CGRect] = [:]
      for _ in 0..<14 {
        for row in rows where row.exists && row.isHittable {
          let frame = row.frame
          guard app.frame.contains(frame), seen[row.label] == nil else { continue }
          XCTAssertGreaterThan(try app.inkFraction(in: frame), 0.02, "\(row.label) paints")
          seen[row.label] = frame
        }
        if seen.count == rows.count { break }
        drag(by: 280)
        try await Task.sleep(for: .milliseconds(500))
      }
      XCTAssertEqual(seen.count, rows.count, "Every lone link shows: \(seen.keys.sorted())")
      let frames = Array(seen.values)
      for frame in frames {
        XCTAssertEqual(frame.minX, frames[0].minX, accuracy: 1, "Every row shares the column")
        XCTAssertEqual(frame.width, frames[0].width, accuracy: 1)
      }
      // Every kind is one compact line, all one height.
      let heights = seen.map { "\($0.key.prefix(24)): \($0.value.height)" }
      for frame in frames { XCTAssertEqual(frame.height, frames[0].height, accuracy: 2, "One family, one height: \(heights)") }
      capture("rich-links-singles-top-\(appearance)")
      app.terminate()
    }
  }

  func testAccessibilityTextSizeAndReduceMotion() async throws {
    try await open(arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL", "-lab-reduce-motion", "YES"])
    try await waitUntil { self.card("acme/widget #1251, Merged").exists }
    capture("rich-links-accessibility-end")
    var seen = Set<String>()
    for _ in 0..<24 {
      // What shows first, then open a fold that's on screen and look again.
      for element in cards.allElementsBoundByIndex where element.isHittable && app.frame.contains(element.frame) {
        XCTAssertGreaterThan(try app.inkFraction(in: element.frame), 0.02, "\(element.label) paints")
        seen.insert(element.label)
      }
      let more = app.buttons["link-preview-more"]
      if more.exists, more.isHittable, more.label == "Show All Links" {
        more.tap()
        try await Task.sleep(for: .milliseconds(600))
        for element in cards.allElementsBoundByIndex where element.isHittable && app.frame.contains(element.frame) {
          XCTAssertGreaterThan(try app.inkFraction(in: element.frame), 0.02, "\(element.label) paints")
          seen.insert(element.label)
        }
      }
      if seen.count == 9 { break }
      // Small steps: rows are tall at this size, and a swipe can skip one.
      drag(by: 320)
      try await Task.sleep(for: .milliseconds(500))
      if seen.count == 4 { capture("rich-links-accessibility-middle") }
    }
    XCTAssertEqual(seen.count, 9, "Every link is reachable and painted at accessibility sizes: \(seen)")
    capture("rich-links-accessibility-top")
    app.terminate()
  }

  /// Metadata lands while the reader browses with the lone card above the
  /// screen's top: what they're reading doesn't move, and the cards fill in.
  func testLateMetadataHoldsTheReadingPosition() async throws {
    try await open(arguments: ["-lab-link-preview-delay", "20000"], waitForPreviews: false)
    app.swipeDown(); app.swipeDown(); app.swipeDown()
    let pending = card("acme/widget #1240, Pull request")
    XCTAssertTrue(pending.waitForExistence(timeout: 5), "The lone PR waits as what its URL says")
    XCTAssertTrue(card("acme/widget #1234, Issue").exists, "Entries wait as what their URLs say")
    XCTAssertTrue(card("@example_dev, Post").exists)
    capture("rich-links-pending")
    // Put the question under the header, its reply's card above the screen.
    let question = app.staticTexts["Why do uploads keep retrying forever on bad networks?"]
    XCTAssertTrue(question.waitForExistence(timeout: 5))
    drag(by: 140 - question.frame.minY)
    try await waitUntilStill([question])
    XCTAssertFalse(card("acme/widget #1240, Open").exists, "Still waiting: the test reads before the arrival")
    let before = question.frame
    XCTAssertLessThan(pending.frame.minY, before.minY, "The pending card sits above what's read")
    try await waitUntil(timeout: 30) { self.card("acme/widget #1240, Open").exists && self.card("acme/widget #1234, Open").exists }
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertEqual(question.frame.minY, before.minY, accuracy: 1, "Arrivals above the reader never move what they read")
    capture("rich-links-arrived")
    app.swipeDown(); app.swipeDown()
    try await Task.sleep(for: .milliseconds(700))
    capture("rich-links-arrived-lone")
    app.terminate()
  }

  /// Identical navigation and fixture on main and this branch. Main shows
  /// its carousel; this branch, the lone card and the entries. No
  /// branch-only selectors or assertions steer the comparison.
  func testCompareRichLinkStack() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await open()
    for _ in 0..<4 { app.swipeDown() }
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    app.swipeUp(velocity: .slow)
    try await Task.sleep(for: .seconds(1.5))
    // Each build's own control for the six-link reply: this branch's
    // chevron on the Copy row, main's chevron beside its page dots. Every
    // mark is placed whether or not a control was found, so both sides
    // mark the same number of points.
    let expand = NSPredicate(format: "identifier IN %@", ["link-preview-more", "link-preview-expand"])
    func control() -> XCUIElement? {
      app.buttons.matching(expand).allElementsBoundByIndex.first { $0.isHittable && app.frame.contains($0.frame) }
    }
    // A mark flashes on the next touch: with nothing to tap, at once.
    let open = control()
    try await markSyncPoint(open == nil ? .now : .nextTouch)
    open?.tap()
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    app.swipeUp(velocity: .slow)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    app.swipeDown(velocity: .slow)
    try await Task.sleep(for: .seconds(1.5))
    let close = control()
    try await markSyncPoint(close == nil ? .now : .nextTouch)
    close?.tap()
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
    app.terminate()
  }

  /// A PR title, a site's favicon, and a post in the same reply. The barrier
  /// releases only after setup and the sync marker; no launch timing guesses.
  func testCompareLinkMetadataArrival() async throws {
    try await open(mode: "rich-link-arrival", arguments: [
      "-lab-link-preview-held", "YES", "-lab-link-preview-delay", "100",
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
      "-lab-motion-trace",
    ], waitForPreviews: false)
    // Browse above the end. The prose above the link group is the anchor;
    // metadata can now expand the group downwards while the lower rows glide.
    app.swipeDown(velocity: .slow)
    let pending = card("acme/widget #1240, Pull request")
    XCTAssertTrue(pending.waitForExistence(timeout: 5))
    drag(by: 320 - pending.frame.minY)
    try await waitUntilSettled([pending])
    capture("link-arrival-pending")
    try await markSyncPoint(.now)
    let release = Date().timeIntervalSince1970 * 1000
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName("ai.opencode.lab-link-previews.release" as CFString), nil, nil, true
    )
    // Accessibility snapshots can stall the app's main thread. Keep queries
    // outside the measured fade/growth window so the recorder observes motion.
    try await Task.sleep(for: .seconds(2))
    try await waitUntil(timeout: 8) { self.card("acme/widget #1240, Open").exists && self.card("Example Dev,").exists }
    capture("link-arrival-loaded")
    if LabCompare.side != "before" {
      let data = try await fixture(path: "/lab/state")
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let marks = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
      let allFrames = marks.filter { $0["name"] as? String == "motion_trace" }
        .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
      let frames = Array(allFrames.filter { ($0["w"] as? Double ?? 0) < release }.suffix(1))
        + allFrames.filter { ($0["w"] as? Double ?? 0) >= release }
      func positions(_ id: String) -> [Double] {
        frames.compactMap { frame in
          (frame["r"] as? [[Any]])?.first { $0.first as? String == id }?[1] as? Double
        }
      }
      let above = positions("msg_lab_arrival_links-text-0")
      let below = positions("user-msg_lab_arrival_question")
      // The trace coalesces identical frames. One sample across this window
      // means metadata left every row at exactly the same geometry.
      XCTAssertFalse(below.isEmpty, "Capture the row geometry")
      XCTAssertLessThanOrEqual((above.max() ?? 0) - (above.min() ?? 0), 0.5, "Prose above metadata stays anchored")
      let peak = zip(below, below.dropFirst()).map { abs($1 - $0) }.max() ?? 0
      XCTAssertLessThan(peak, 24, "Metadata must use row growth, never a one-frame height jump")
      XCTAssertLessThanOrEqual((below.max() ?? 0) - (below.min() ?? 0), 0.5, "Single-line metadata keeps neighbouring rows stationary")
    }
    try await markSyncEnd()
    app.terminate()
  }

  /// Catch Up through sessions with 2+ link reply rows (`LinkPreviewEntries`),
  /// marking them as read quickly and finishing back onto a draft, without
  /// tripping cell reuse across transcript row families.
  func testCatchUpThroughLinkPreviewSessionsIntoDraft() async throws {
    try await open(mode: "link-previews", appearance: "light", waitForPreviews: true)
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 150])
    try await Task.sleep(for: .seconds(1.0))

    // Start from a New Session draft so finishing Catch Up returns to a draft.
    try await openDrawer()
    let newSession = app.buttons["New Session"]
    XCTAssertTrue(newSession.waitForExistence(timeout: 5))
    tap(newSession)
    XCTAssertTrue(app.buttons["draft-title"].waitForExistence(timeout: 5))

    try await openDrawer()
    let catchUp = app.buttons["drawer-catch-up"]
    XCTAssertTrue(catchUp.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { (catchUp.value as? String) == "2 sessions" }
    tap(catchUp)

    let remaining = app.staticTexts["catch-up-remaining"]
    XCTAssertTrue(remaining.waitForExistence(timeout: 5))
    let sessionTitle = app.buttons["session-title"]
    let firstCard = cards.firstMatch
    try await waitUntil(timeout: 8) { sessionTitle.label.contains("Upload tests") }
    XCTAssertTrue(firstCard.waitForExistence(timeout: 10), "First Catch Up session renders its link preview row")
    let markRead = app.buttons["Mark as Read"]
    XCTAssertTrue(markRead.waitForExistence(timeout: 5))
    tap(markRead)

    try await waitUntil(timeout: 8) { sessionTitle.label.contains("Fix login flow") }
    XCTAssertTrue(firstCard.waitForExistence(timeout: 10), "Second Catch Up session renders its link preview row")
    tap(markRead)

    // The last card closes Catch Up, back to the drawer.
    try await waitUntil(timeout: 5) { !remaining.exists }

    // Back in the drawer, close it onto the draft we started from.
    let closeCard = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
    closeCard.tap()
    XCTAssertTrue(app.buttons["draft-title"].waitForExistence(timeout: 5))
    app.terminate()
  }
}
