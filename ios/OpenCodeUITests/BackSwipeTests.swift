import Foundation
import XCTest

/// One back swipe for everything nested, against `scripts/session-lab.py`:
/// a subagent opened from its card pushes over its parent, and a rightward
/// swipe goes back to the parent first; only at the root session does it
/// open the drawer. Settings goes back the same way. From the leading edge
/// the swipe always wins; anywhere else, content that scrolls sideways
/// keeps its scroll.
@MainActor
final class BackSwipeTests: SessionLabUITestCase {
  private var back: XCUIElement { app.buttons["subagent-back"] }
  private var used: XCUIElement { button("Used 1 tool") }
  private var settingsBar: XCUIElement { app.navigationBars["Settings"] }

  private func startLab(_ mode: String = "subagent", arguments: [String] = []) async throws {
    try await start(mode: mode, expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark") + arguments)
  }

  /// A point in the app's frame, in points.
  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
  }

  private func swipeRight(fromX x: CGFloat, toX endX: CGFloat, y: CGFloat) {
    point(x, y).press(forDuration: 0.05, thenDragTo: point(endX, y), withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0)
  }

  private func openSubagent() async throws {
    XCTAssertTrue(used.waitForExistence(timeout: 10))
    tap(used)
    let task = app.buttons["subagent-task"]
    XCTAssertTrue(task.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { task.isEnabled }
    try await Task.sleep(for: .milliseconds(500))
    tap(task)
    XCTAssertTrue(back.waitForExistence(timeout: 10), "The subagent pushes with a back button")
    try await waitUntil(timeout: 3) { self.back.isHittable }
    try await Task.sleep(for: .milliseconds(500))
  }

  private func waitForParent() async throws {
    try await waitUntil(timeout: 5) { !self.back.exists && self.used.isHittable }
  }

  /// Open a subagent from its card, swipe from the leading edge back to the
  /// parent, then swipe again to open the drawer.
  func testSubagentPushesThenTheEdgeSwipeGoesBackThenOpensTheDrawer() async throws {
    try await startLab()
    try await openSubagent()
    // The subagent has its own Used 1 tool row; the task card is the parent's.
    XCTAssertFalse(app.buttons["subagent-task"].exists, "The parent waits underneath, out of reach")
    capture("subagent-pushed")

    let screen = app.frame
    swipeRight(fromX: 4, toX: screen.width * 0.9, y: screen.height * 0.55)
    try await waitForParent()
    XCTAssertFalse(firstDrawerRow.isHittable, "The first swipe goes back, not to the drawer")
    capture("subagent-popped")

    try await Task.sleep(for: .milliseconds(600))
    swipeRight(fromX: 4, toX: screen.width * 0.9, y: screen.height * 0.55)
    try await waitUntil(timeout: 5) { self.firstDrawerRow.isHittable }
    capture("drawer-after-pop")
  }

  /// The back button returns to the parent, which kept its place.
  func testBackButtonReturnsToTheParent() async throws {
    try await startLab()
    try await openSubagent()
    tap(back)
    try await waitForParent()
  }

  /// From mid-screen on plain transcript, the swipe goes back too.
  func testMidScreenSwipeOnPlainTranscriptGoesBack() async throws {
    try await startLab()
    try await openSubagent()
    let screen = app.frame
    swipeRight(fromX: screen.width * 0.35, toX: screen.width * 0.95, y: screen.height * 0.3)
    try await waitForParent()
  }

  /// A code band scrolled sideways keeps a mid-screen swipe for its scroll;
  /// a swipe that starts at the leading edge on the same band goes back.
  func testCodeBandKeepsMidScreenSwipesAndTheEdgeStillGoesBack() async throws {
    try await startLab()
    try await openSubagent()
    let code = text(containing: "retryDelays")
    XCTAssertTrue(code.waitForExistence(timeout: 10))
    try await waitUntilStill([code, back])
    let screen = app.frame
    let y = code.frame.midY
    let resting = code.frame.minX
    // Scrolled toward its end with a leftward drag.
    point(screen.width * 0.85, y).press(forDuration: 0.05, thenDragTo: point(screen.width * 0.2, y), withVelocity: .slow, thenHoldForDuration: 0.2)
    try await waitUntil(timeout: 3) { code.frame.minX < resting - 60 }
    try await waitUntilStill([code, back])
    let scrolled = code.frame.minX
    XCTAssertTrue(back.isHittable)

    // Mid-screen, rightward, on the band: the band scrolls back; the
    // subagent stays.
    point(screen.width * 0.3, y).press(forDuration: 0.05, thenDragTo: point(screen.width * 0.6, y), withVelocity: .slow, thenHoldForDuration: 0.2)
    try await waitUntil(timeout: 3) { code.frame.minX > scrolled + 30 }
    try await waitUntilStill([code, back])
    XCTAssertTrue(back.isHittable, "A mid-screen swipe on a scrolled band scrolls it")
    capture("code-band-scrolled-back")

    // Scrolled again, then from the leading edge on the band: back.
    point(screen.width * 0.85, y).press(forDuration: 0.05, thenDragTo: point(screen.width * 0.2, y), withVelocity: .slow, thenHoldForDuration: 0.2)
    try await waitUntil(timeout: 3) { code.frame.minX < resting - 60 }
    try await waitUntilStill([code, back])
    swipeRight(fromX: 4, toX: screen.width * 0.9, y: y)
    try await waitForParent()
  }

  // MARK: Scrolling the parent after going back

  /// The parent's transcript, taller than the screen: its opening message
  /// runs long, so it scrolls with the subagent card at its foot.
  private func startTallParent() async throws {
    // The fixture takes 1 KB at most.
    firstUserText = (1...60).map { "Line \($0)" }.joined(separator: "\n")
    try await startLab()
    let more = button("Show More")
    XCTAssertTrue(more.waitForExistence(timeout: 10))
    tap(more)
    try await waitUntil(timeout: 5) { self.text(containing: "Line 60").exists }
    try await scrollToFoot()
    // It scrolls before any subagent opens.
    try await assertParentScrolls("parent-scrolled-before-subagent")
    try await scrollToFoot()
  }

  private func scrollToFoot() async throws {
    transcriptList.swipeUp(velocity: .fast)
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
    try await waitUntilStill([used])
  }

  private var firstUserText: String?
  private var backgroundHistory = false

  override func reset(mode: String, emitEvent: Bool = true) async throws {
    try await super.reset(mode: mode, emitEvent: emitEvent)
    if backgroundHistory, mode == "background-work" {
      _ = try await fixture(path: "/lab/background-work", body: ["history": true])
    }
    guard let firstUserText else { return }
    _ = try await fixture(path: "/lab/first-user", body: ["text": firstUserText])
  }

  /// A drag down the parent's transcript moves it: the subagent card at its
  /// foot travels down with the content.
  private func assertParentScrolls(_ name: String, marker: XCUIElement? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
    let marker = marker ?? used
    XCTAssertTrue(marker.waitForExistence(timeout: 5), file: file, line: line)
    try await waitUntilStill([marker])
    let before = marker.frame.minY
    let screen = app.frame
    point(screen.width * 0.5, screen.height * 0.3).press(
      forDuration: 0.05, thenDragTo: point(screen.width * 0.5, screen.height * 0.75),
      withVelocity: .slow, thenHoldForDuration: 0.1
    )
    try await Task.sleep(for: .milliseconds(600))
    capture(name)
    let after = marker.exists ? marker.frame.minY : .infinity
    XCTAssertGreaterThan(after - before, 120, "The parent's transcript scrolls after going back", file: file, line: line)
  }

  /// The first of `candidates` on screen, for a parent that moved while covered.
  private func shownMarker(_ candidates: [XCUIElement]) async throws -> XCUIElement {
    var found: XCUIElement?
    try await waitUntil(timeout: 5) {
      found = candidates.first { $0.exists && $0.isHittable }
      return found != nil
    }
    return try XCTUnwrap(found)
  }

  private var arrivalMarkers: [XCUIElement] {
    [
      text(containing: "Nothing else needs attention before the next upload"),
      text(containing: "Both shell checks passed"),
      text(containing: "The release notes are up to date"),
      text(containing: "Can you also check the release notes"),
      used,
    ]
  }

  /// Back while the parent's turn is still arriving (p547).
  func testParentScrollsAfterBackWhileATurnArrives() async throws {
    try await startTallParent()
    try await openSubagent()
    _ = try await fixture(path: "/lab/arrivals", body: ["intervalMs": 900])
    try await Task.sleep(for: .seconds(1.5))
    tap(back)
    try await waitUntil(timeout: 5) { !self.back.exists }
    try await Task.sleep(for: .milliseconds(500))
    try await assertParentScrolls("parent-scrolled-while-turn-arrives", marker: shownMarker(arrivalMarkers))
  }

  /// A working subagent opened from the panel of a long, working parent (p547).
  func testParentScrollsAfterBackFromAWorkingSubagent() async throws {
    backgroundHistory = true
    try await startLab("background-work")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    let foot = text(containing: "The dev server and test watcher keep running")
    XCTAssertTrue(foot.waitForExistence(timeout: 8))
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("working-parent-before", marker: foot)
    transcriptList.swipeUp(velocity: .fast)
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
    tap(capsule)
    let row = app.buttons["background-subagent-ses_approval_child"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    tap(row)
    XCTAssertTrue(back.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 3) { self.back.isHittable }
    try await Task.sleep(for: .seconds(1.5))
    tap(back)
    try await waitUntil(timeout: 5) { !self.back.exists }
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("working-parent-after", marker: foot)
  }

  /// Back with the back button, then the parent scrolls (p547).
  func testParentScrollsAfterBackButton() async throws {
    try await startTallParent()
    try await openSubagent()
    tap(back)
    try await waitForParent()
    try await assertParentScrolls("parent-scrolled-after-back-button")
  }

  /// A parent whose subagent has finished, as one opened from history has:
  /// no capsule, the card at rest.
  private func startFinishedSubagentParent() async throws {
    try await startTallParent()
    _ = try await fixture(path: "/lab/background-work", body: ["end": "now"])
    let capsule = app.buttons["background-activity"]
    try await waitUntil(timeout: 10) { !capsule.exists }
    try await Task.sleep(for: .seconds(1))
    try await scrollToFoot()
  }

  /// A finished card opens collapsed and expands under the composer, so
  /// scroll it into view before tapping its subagent.
  private func openFinishedSubagent() async throws {
    XCTAssertTrue(used.waitForExistence(timeout: 10))
    tap(used)
    let task = app.buttons["subagent-task"]
    XCTAssertTrue(task.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(500))
    try await scrollToFoot()
    try await waitUntil(timeout: 5) { task.isHittable }
    tap(task)
    XCTAssertTrue(back.waitForExistence(timeout: 10), "The subagent pushes with a back button")
    try await waitUntil(timeout: 3) { self.back.isHittable }
    try await Task.sleep(for: .milliseconds(500))
  }

  /// Back from a finished subagent with the back button (p547).
  func testParentScrollsAfterBackFromAFinishedSubagent() async throws {
    try await startFinishedSubagentParent()
    try await openFinishedSubagent()
    tap(back)
    try await waitForParent()
    try await assertParentScrolls("parent-scrolled-after-finished-subagent")
  }

  /// Back with the subagent's Plus menu still open (p547).
  func testParentScrollsAfterBackWithThePlusMenuOpen() async throws {
    try await startTallParent()
    try await openSubagent()
    let plus = app.descendants(matching: .any)["attachment-menu-button"]
    XCTAssertTrue(plus.waitForExistence(timeout: 5))
    tap(plus)
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    // The menu's catcher takes the first tap on back; the second goes back.
    point(back.frame.midX, back.frame.midY).tap()
    try await waitUntil(timeout: 5) { !self.app.buttons["Photos"].exists }
    try await Task.sleep(for: .milliseconds(800))
    capture("subagent-after-plus-closed-by-back")
    if back.exists { tap(back) }
    try await waitForParent()
    try await assertParentScrolls("parent-scrolled-after-back-with-plus")
  }

  /// An edge swipe back with a second finger landing mid-swipe at `x`, `y`
  /// (fractions of the screen), lifting at `lift` s (the swipe lifts at 0.9 s).
  private func backSwipeWithSecondFinger(x: CGFloat, y: CGFloat, lift: TimeInterval) async throws {
    let screen = app.frame
    let row = screen.height * 0.55
    let second = point(screen.width * x, screen.height * y)
    TouchPath.fingers([
      [(point(4, row), 0), (point(screen.width * 0.3, row), 0.25), (point(screen.width * 0.5, row), 0.5), (point(screen.width * 0.9, row), 0.9)],
      [(second, 0.35), (second, lift)],
    ])
    try await Task.sleep(for: .milliseconds(800))
    capture("after-two-finger-back-swipe")
    // However the swipe ended, the parent comes back.
    if back.exists { tap(back) }
    try await waitForParent()
  }

  /// A second finger taps mid back swipe, then the parent scrolls (p547).
  func testParentScrollsAfterASecondFingerTapsMidBackSwipe() async throws {
    try await startTallParent()
    try await openSubagent()
    try await backSwipeWithSecondFinger(x: 0.7, y: 0.35, lift: 0.5)
    try await assertParentScrolls("parent-scrolled-after-second-finger-tap")
  }

  /// A second finger rests through the end of a back swipe (p547).
  func testParentScrollsAfterASecondFingerOutlastsTheBackSwipe() async throws {
    try await startTallParent()
    try await openSubagent()
    try await backSwipeWithSecondFinger(x: 0.7, y: 0.35, lift: 1.4)
    try await assertParentScrolls("parent-scrolled-after-second-finger-rest")
  }

  /// A drawer swipe from the edge with a second finger landing mid-swipe,
  /// then the drawer closes and the session scrolls (p547).
  func testSessionScrollsAfterASecondFingerMidDrawerSwipe() async throws {
    try await startTallParent()
    let screen = app.frame
    let row = screen.height * 0.55
    let second = point(screen.width * 0.7, screen.height * 0.35)
    TouchPath.fingers([
      [(point(4, row), 0), (point(screen.width * 0.3, row), 0.25), (point(screen.width * 0.5, row), 0.5), (point(screen.width * 0.9, row), 0.9)],
      [(second, 0.35), (second, 1.4)],
    ])
    try await Task.sleep(for: .milliseconds(800))
    capture("after-two-finger-drawer-swipe")
    if firstDrawerRow.isHittable {
      point(screen.width * 0.95, row).press(forDuration: 0.05, thenDragTo: point(screen.width * 0.1, row), withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0)
      try await waitUntil(timeout: 5) { !self.firstDrawerRow.isHittable }
      try await Task.sleep(for: .milliseconds(600))
    }
    try await assertParentScrolls("session-scrolled-after-two-finger-drawer-swipe")
  }

  /// A finger still dragging the parent's transcript when a subagent opens
  /// from the background work panel, then back (p547).
  func testParentScrollsAfterASubagentOpensMidDrag() async throws {
    backgroundHistory = true
    try await startLab("background-work")
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    let foot = text(containing: "The dev server and test watcher keep running")
    XCTAssertTrue(foot.waitForExistence(timeout: 8))
    transcriptList.swipeUp(velocity: .fast)
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
    tap(capsule)
    let row = app.buttons["background-subagent-ses_approval_child"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    let screen = app.frame
    let rowPoint = point(row.frame.midX, row.frame.midY)
    // The drag runs beside the panel, down the transcript's leading side.
    let x = screen.width * 0.12
    TouchPath.fingers([
      [(point(x, screen.height * 0.25), 0), (point(x, screen.height * 0.35), 0.4), (point(x, screen.height * 0.45), 1.2), (point(x, screen.height * 0.5), 1.8)],
      [(rowPoint, 0.6), (rowPoint, 0.7)],
    ])
    try await Task.sleep(for: .milliseconds(800))
    capture("after-push-mid-drag")
    XCTAssertTrue(back.waitForExistence(timeout: 10), "The subagent opens under the drag")
    try await waitUntil(timeout: 3) { self.back.isHittable }
    try await Task.sleep(for: .milliseconds(800))
    tap(back)
    try await waitUntil(timeout: 5) { !self.back.exists }
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("parent-scrolled-after-push-mid-drag", marker: shownMarker([foot, text(containing: "approval")]))
  }

  // MARK: The background work panel, with no subagent opened (p547)

  private var foot: XCUIElement { text(containing: "The dev server and test watcher keep running") }
  private var panelRow: XCUIElement { app.buttons["background-subagent-ses_approval_child"] }

  /// A long, working parent scrolled near its foot, the capsule up.
  private func startPanelParent(arguments: [String] = []) async throws -> XCUIElement {
    backgroundHistory = true
    try await startLab("background-work", arguments: arguments)
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    XCTAssertTrue(foot.waitForExistence(timeout: 8))
    transcriptList.swipeUp(velocity: .fast)
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("panel-parent-before", marker: foot)
    transcriptList.swipeUp(velocity: .fast)
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
    return capsule
  }

  private func openPanel(_ capsule: XCUIElement) async throws {
    tap(capsule)
    XCTAssertTrue(panelRow.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
  }

  /// Above the panel, in the dimmed transcript.
  private func outside() -> XCUICoordinate {
    point(app.frame.width * 0.5, app.frame.height * 0.2)
  }

  /// Open, closed by a tap outside, then the parent scrolls.
  func testParentScrollsAfterThePanelClosesOnAnOutsideTap() async throws {
    let capsule = try await startPanelParent()
    try await openPanel(capsule)
    outside().tap()
    try await waitUntil(timeout: 5) { !self.panelRow.exists }
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("parent-scrolled-after-panel-outside-tap", marker: shownMarker([foot, text(containing: "approval")]))
  }

  /// Open, a drag behind it (the parent doesn't scroll while it's up), then
  /// closed by a tap outside, and the very next drag scrolls the parent.
  func testParentScrollsRightAfterThePanelClosesFromADragBehindIt() async throws {
    let capsule = try await startPanelParent()
    try await openPanel(capsule)
    let screen = app.frame
    point(screen.width * 0.5, screen.height * 0.15).press(
      forDuration: 0.05, thenDragTo: point(screen.width * 0.5, screen.height * 0.4), withVelocity: .slow, thenHoldForDuration: 0.1
    )
    try await Task.sleep(for: .milliseconds(400))
    capture("panel-after-drag-behind")
    if panelRow.exists { outside().tap() }
    // No settling wait: the drag lands while the glass morphs home.
    try await Task.sleep(for: .milliseconds(150))
    let before = foot.exists ? foot.frame.minY : -1
    point(screen.width * 0.5, screen.height * 0.3).press(
      forDuration: 0.05, thenDragTo: point(screen.width * 0.5, screen.height * 0.75), withVelocity: .slow, thenHoldForDuration: 0.1
    )
    try await Task.sleep(for: .milliseconds(600))
    capture("parent-scrolled-right-after-panel-close")
    XCTAssertFalse(panelRow.exists, "The panel closed")
    if before >= 0 {
      let after = foot.exists ? foot.frame.minY : .infinity
      XCTAssertGreaterThan(after - before, 120, "The first drag after the panel closes scrolls the parent")
    } else {
      try await assertParentScrolls("parent-scrolled-after-panel-close", marker: shownMarker([foot, text(containing: "approval")]))
    }
  }

  /// Open, dragged down until it closes into the capsule, then the parent scrolls.
  func testParentScrollsAfterThePanelIsDraggedClosed() async throws {
    let capsule = try await startPanelParent()
    try await openPanel(capsule)
    let screen = app.frame
    let start = point(panelRow.frame.midX, panelRow.frame.midY)
    start.press(forDuration: 0.05, thenDragTo: point(panelRow.frame.midX, screen.height * 0.98), withVelocity: .fast, thenHoldForDuration: 0)
    try await waitUntil(timeout: 5) { !self.panelRow.exists }
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("parent-scrolled-after-panel-dragged-closed", marker: shownMarker([foot, text(containing: "approval")]))
  }

  /// Opened, closed and reopened mid-morph, then closed: the parent scrolls.
  func testParentScrollsAfterThePanelReopensMidClose() async throws {
    let capsule = try await startPanelParent()
    let capsulePoint = point(capsule.frame.midX, capsule.frame.midY)
    tap(capsule)
    try await Task.sleep(for: .milliseconds(120))
    outside().tap()
    try await Task.sleep(for: .milliseconds(80))
    capsulePoint.tap()
    try await Task.sleep(for: .milliseconds(300))
    capture("panel-reopened-mid-close")
    if panelRow.exists { outside().tap() }
    try await waitUntil(timeout: 5) { !self.panelRow.exists }
    try await Task.sleep(for: .milliseconds(800))
    try await assertParentScrolls("parent-scrolled-after-panel-reopen", marker: shownMarker([foot, text(containing: "approval")]))
  }

  /// A row tapped while the panel is still morphing open, then back with
  /// the edge swipe: the parent scrolls.
  func testParentScrollsAfterASubagentOpensMidMorphAndSwipesBack() async throws {
    let capsule = try await startPanelParent()
    tap(capsule)
    XCTAssertTrue(panelRow.waitForExistence(timeout: 5))
    tap(panelRow)
    XCTAssertTrue(back.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 3) { self.back.isHittable }
    try await Task.sleep(for: .milliseconds(800))
    let screen = app.frame
    swipeRight(fromX: 4, toX: screen.width * 0.9, y: screen.height * 0.55)
    try await waitUntil(timeout: 5) { !self.back.exists }
    // No settling wait.
    try await Task.sleep(for: .milliseconds(200))
    try await assertParentScrolls("parent-scrolled-after-mid-morph-subagent", marker: shownMarker([foot, text(containing: "approval")]))
  }

  // MARK: An overflowing panel ('11 subagents · 1 shell' and more), closed after a fling (p547)

  private var panel: XCUIElement { app.descendants(matching: .any)["background-work-panel"] }

  /// The lowest row (its last shell) and the first subagent, by where they're laid out.
  private func panelEnds() throws -> (top: XCUIElement, bottom: XCUIElement) {
    let shells = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'background-shell-'")).allElementsBoundByIndex
    return (panelRow, try XCTUnwrap(shells.max { $0.frame.maxY < $1.frame.maxY }))
  }

  /// Settled open and overflowing, wherever its list was left: a row lies
  /// outside its glass.
  private func openOverflowingPanel(_ capsule: XCUIElement, _ name: String, file: StaticString = #filePath, line: UInt = #line) async throws -> CGRect {
    tap(capsule)
    XCTAssertTrue(panel.waitForExistence(timeout: 5), "The panel settles open", file: file, line: line)
    try await Task.sleep(for: .milliseconds(500))
    let frame = panel.frame
    let (top, bottom) = try panelEnds()
    capture(name)
    XCTAssertTrue(bottom.frame.maxY > frame.maxY + 1 || top.frame.minY < frame.minY - 1, "The list overflows its glass", file: file, line: line)
    return frame
  }

  /// Above the panel's glass, still on the dimmed screen.
  private func above(_ frame: CGRect) -> XCUICoordinate {
    point(app.frame.width * 0.5, max(70, frame.minY - 30))
  }

  /// Flung toward its end, the way run 1 left it before closing.
  private func fling(_ frame: CGRect) {
    point(frame.midX, frame.maxY - 40).press(forDuration: 0.02, thenDragTo: point(frame.midX, frame.maxY - 260), withVelocity: .fast, thenHoldForDuration: 0)
  }

  /// Where the drags were taken in run 1: inside the panel's glass.
  private func footprint(_ frame: CGRect, file: StaticString = #filePath, line: UInt = #line) -> CGPoint {
    let spot = CGPoint(x: app.frame.width * 0.5, y: app.frame.height * 0.3)
    XCTAssertTrue(frame.contains(spot), "The drags start inside the panel's old glass", file: file, line: line)
    return spot
  }

  /// Two drags in a row starting in the panel's old glass each move the
  /// parent's transcript, not just the first.
  private func assertFootprintScrollsTwice(_ spot: CGPoint, _ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    for swipe in 1...2 {
      let marker = try await shownMarker([text(containing: "Review detail 6"), text(containing: "Review detail 5"), foot])
      try await waitUntilStill([marker])
      let before = marker.frame.minY
      point(spot.x, spot.y).press(forDuration: 0.05, thenDragTo: point(spot.x, spot.y + 140), withVelocity: .slow, thenHoldForDuration: 0.1)
      try await Task.sleep(for: .milliseconds(600))
      capture("\(name)-\(swipe)")
      let travel = (marker.exists ? marker.frame.minY : .infinity) - before
      XCTAssertGreaterThan(travel, 60, "Drag \(swipe) in the panel's old glass moves the parent", file: file, line: line)
    }
  }

  private func backToFoot() async throws {
    transcriptList.swipeUp(velocity: .fast)
    transcriptList.swipeUp(velocity: .fast)
    try await Task.sleep(for: .milliseconds(800))
  }

  /// Scrolls the panel's list until `row` is inside its glass, whichever
  /// way it was left.
  private func reveal(_ row: XCUIElement, in frame: CGRect, file: StaticString = #filePath, line: UInt = #line) async throws {
    XCTAssertTrue(row.exists, file: file, line: line)
    let inGlass = { row.frame.minY >= frame.minY && row.frame.maxY <= frame.maxY && row.isHittable }
    var scrolls = 0
    while !inGlass(), scrolls < 5 {
      let below = row.frame.midY > frame.midY
      let from = below ? frame.maxY - 50 : frame.minY + 50
      point(frame.midX, from).press(forDuration: 0.05, thenDragTo: point(frame.midX, from + (below ? -180 : 180)), withVelocity: .slow, thenHoldForDuration: 0.3)
      try await Task.sleep(for: .milliseconds(700))
      scrolls += 1
    }
    XCTAssertTrue(inGlass(), "The row is inside the panel's glass after \(scrolls) scrolls", file: file, line: line)
    XCTAssertTrue(panel.exists, "Scrolling its list leaves the panel open", file: file, line: line)
  }

  /// The list scrolls inside the panel with the parent at rest; then after
  /// a fling, closing by a tap outside, by dragging it down, or by opening
  /// a subagent from low in the list and coming back, the parent scrolls
  /// from the panel's old glass, twice.
  func testParentScrollsUnderAnOverflowingPanelAfterEveryCloseFollowingAFling() async throws {
    let capsule = try await startPanelParent()
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [12, 6]])
    try await waitUntil(timeout: 10) { capsule.label.contains("12 subagents") && capsule.label.contains("6 shells") }
    try await Task.sleep(for: .milliseconds(800))
    let resting = foot.frame.minY

    // The list scrolls inside: its lowest row comes into view.
    var frame = try await openOverflowingPanel(capsule, "overflowing-panel-open")
    let (_, lowest) = try panelEnds()
    try await reveal(lowest, in: frame)
    above(frame).tap()
    try await waitUntil(timeout: 5) { !self.panel.exists && !self.panelRow.exists }
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertEqual(foot.frame.minY, resting, accuracy: 2, "The parent stayed at rest under the panel")

    // Flung, then closed by a tap outside.
    frame = try await openOverflowingPanel(capsule, "panel-before-fling-tap-close")
    fling(frame)
    above(frame).tap()
    try await waitUntil(timeout: 5) { !self.panel.exists && !self.panelRow.exists }
    try await Task.sleep(for: .milliseconds(1000))
    try await assertFootprintScrollsTwice(footprint(frame), "after-fling-tap-close")
    try await backToFoot()

    // Flung, then dragged down until it closes into the capsule.
    frame = try await openOverflowingPanel(capsule, "panel-before-fling-drag-close")
    fling(frame)
    try await Task.sleep(for: .milliseconds(300))
    var drags = 0
    while panel.exists, drags < 3 {
      point(frame.midX, frame.minY + 60).press(forDuration: 0.05, thenDragTo: point(frame.midX, app.frame.height * 0.98), withVelocity: .fast, thenHoldForDuration: 0)
      try await Task.sleep(for: .milliseconds(900))
      drags += 1
    }
    XCTAssertFalse(panel.exists, "Dragging down closed the panel (\(drags) drags)")
    XCTAssertFalse(panelRow.exists)
    try await Task.sleep(for: .milliseconds(600))
    try await assertFootprintScrollsTwice(footprint(frame), "after-fling-drag-close")
    try await backToFoot()

    // Flung, then the last subagent opened from low in the list, and back.
    frame = try await openOverflowingPanel(capsule, "panel-before-lower-subagent")
    fling(frame)
    try await Task.sleep(for: .milliseconds(300))
    let low = app.buttons["background-subagent-ses_lab_bg_11"]
    try await reveal(low, in: frame)
    capture("lower-subagent-in-view")
    tap(low)
    XCTAssertTrue(back.waitForExistence(timeout: 10), "The subagent pushes")
    try await waitUntil(timeout: 3) { self.back.isHittable }
    XCTAssertTrue(text(containing: "Audit capsule width transitions").waitForExistence(timeout: 5), "The tapped subagent is the one shown")
    try await Task.sleep(for: .milliseconds(800))
    capture("lower-subagent-open")
    tap(back)
    try await waitUntil(timeout: 5) { !self.back.exists }
    XCTAssertTrue(text(containing: "Session rendering lab").waitForExistence(timeout: 5), "Back returns to the parent")
    XCTAssertTrue(capsule.waitForExistence(timeout: 5), "The parent's capsule is back")
    XCTAssertFalse(panel.exists, "The panel stayed closed")
    try await Task.sleep(for: .milliseconds(800))
    try await assertFootprintScrollsTwice(footprint(frame), "after-lower-subagent-back")
  }

  /// Back with the edge swipe, then the parent scrolls (p547).
  func testParentScrollsAfterBackSwipe() async throws {
    try await startTallParent()
    try await openSubagent()
    let screen = app.frame
    swipeRight(fromX: 4, toX: screen.width * 0.9, y: screen.height * 0.55)
    try await waitForParent()
    try await assertParentScrolls("parent-scrolled-after-back-swipe")
  }

  // MARK: Settings

  private func openSettings() async throws {
    try await openDrawer()
    let cog = button("Settings")
    try await waitUntilStill([cog])
    tap(cog)
    XCTAssertTrue(settingsBar.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
  }

  /// A mid-screen swipe on Settings' root returns to the drawer as it was.
  func testFullWidthSwipeClosesSettingsFromItsRoot() async throws {
    try await startLab("markdown")
    try await openSettings()
    let screen = app.frame
    swipeRight(fromX: screen.width * 0.4, toX: screen.width * 0.98, y: screen.height * 0.6)
    try await waitUntil(timeout: 5) { !self.settingsBar.exists }
    try await waitUntil(timeout: 5) { self.firstDrawerRow.isHittable }
    capture("settings-closed-by-swipe")
  }

  /// A mid-screen swipe on a Settings page goes back to Settings; the next
  /// one closes it.
  func testFullWidthSwipeGoesBackFromASettingsPage() async throws {
    try await startLab("markdown")
    try await openSettings()
    tap(app.buttons["settings-experimental"])
    let advanced = app.navigationBars["Experimental"]
    XCTAssertTrue(advanced.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(800))
    let screen = app.frame
    swipeRight(fromX: screen.width * 0.4, toX: screen.width * 0.98, y: screen.height * 0.6)
    try await waitUntil(timeout: 5) { !advanced.exists }
    XCTAssertTrue(settingsBar.exists, "One level at a time")
    try await Task.sleep(for: .milliseconds(800))
    swipeRight(fromX: screen.width * 0.4, toX: screen.width * 0.98, y: screen.height * 0.6)
    try await waitUntil(timeout: 5) { !self.settingsBar.exists }
  }
}

/// The before/after for `scripts/lab-compare.sh`: open a subagent, swipe
/// back, swipe again, then Settings and a mid-screen swipe on it. Unchanged
/// on both builds; it asserts nothing the before build lacks.
@MainActor
final class BackSwipeCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
  }

  private func swipeRight(fromX x: CGFloat, y: CGFloat) {
    let screen = app.frame
    point(x, y).press(forDuration: 0.05, thenDragTo: point(screen.width * 0.9, y), withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0)
  }

  func testSubagentAndSettingsBackSwipes() async throws {
    try await start(mode: "subagent", expectsReview: false, sessionTitle: "Session rendering lab")
    let used = button("Used 1 tool")
    XCTAssertTrue(used.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(used)
    let task = app.buttons["subagent-task"]
    XCTAssertTrue(task.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 5) { task.isEnabled }
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(task)
    try await Task.sleep(for: .seconds(2))

    let screen = app.frame
    // Before: the drawer opens. After: back to the parent.
    try await markSyncPoint()
    swipeRight(fromX: 4, y: screen.height * 0.55)
    try await Task.sleep(for: .seconds(2))
    // Before: the open drawer's rows slide to show their times. After: the drawer opens.
    try await markSyncPoint()
    swipeRight(fromX: 4, y: screen.height * 0.55)
    try await Task.sleep(for: .seconds(2))

    let cog = button("Settings")
    if cog.waitForExistence(timeout: 3) {
      let frame = cog.frame
      try await markSyncPoint()
      point(frame.midX, frame.midY).tap()
    }
    try await Task.sleep(for: .seconds(2))
    // Before: a mid-screen swipe on Settings does nothing. After: it closes.
    try await markSyncPoint()
    swipeRight(fromX: screen.width * 0.4, y: screen.height * 0.6)
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
  }
}
