// test-tier: drawer
import XCTest

/// OC-600: a dragged drawer row tracks the finger 1:1, floats above the
/// drawer's header and footer, is never clipped, and scrolls the list at its
/// edges (`-lab-pin-drag-trace`, `DrawerDragAudit`). Each drag reads the
/// trace the app keeps for it: the finger against the lifted row's drawn
/// frame, every display frame.
@MainActor
final class DrawerDragFollowLabTests: SessionLabUITestCase {
  private let rowCount = 12

  func testPinDragFollowsTheFinger() async throws {
    try await openDrawerUnpinned()
    let row = row("Background check 6")
    let recents = app.staticTexts["Recents"]
    try await waitUntilStill([row, recents])
    drag(row, to: CGPoint(x: row.frame.midX, y: recents.frame.minY + 10))
    let metrics = try readTrace("pin")
    try await waitUntil(timeout: 4) { self.isPinned(row) }
    assertFollowed(metrics)
  }

  func testUnpinDragFollowsTheFinger() async throws {
    try await openDrawerUnpinned()
    let row = row("Background check 6")
    try await setPinned(row, true)
    let recents = app.staticTexts["Recents"]
    try await waitUntilStill([row, recents])
    drag(row, to: CGPoint(x: row.frame.midX, y: recents.frame.maxY + 90))
    let metrics = try readTrace("unpin")
    try await waitUntil(timeout: 4) { !self.isPinned(row) }
    assertFollowed(metrics)
  }

  func testReorderWithinPinnedFollowsTheFinger() async throws {
    try await openDrawerUnpinned()
    let first = row("Background check 6"), second = row("Background check 4")
    try await setPinned(first, true)
    try await setPinned(second, true)
    try await waitUntilStill([first, second])
    XCTAssertLessThan(first.frame.minY, second.frame.minY, "Pins append in order")
    drag(second, to: CGPoint(x: first.frame.midX, y: first.frame.minY + 6))
    let metrics = try readTrace("reorder")
    try await waitUntil(timeout: 4) { second.frame.minY < first.frame.minY }
    assertFollowed(metrics)
  }

  /// Up past the drawer's header, nearly to the top of the screen: the row
  /// stays under the finger and above the header the whole way, then lands
  /// in the top slot.
  func testLongDragPastTheHeaderFloatsAboveIt() async throws {
    try await openDrawerUnpinned()
    let row = row("Background check 6")
    try await waitUntilStill([row])
    let top = app.windows.firstMatch.frame.minY + 40
    drag(row, to: CGPoint(x: row.frame.midX, y: top), hold: 0.8)
    let metrics = try readTrace("past-header")
    assertFollowed(metrics)
    XCTAssertLessThan(metrics.values["liftedMinY"] ?? .infinity, (metrics.values["fingerMinY"] ?? 0) + 1, "The row went as high as the finger did")
    try await Task.sleep(for: .seconds(1))
    _ = try readTrace("past-header-end")
    try await waitUntil(timeout: 4) { self.isPinned(row) }
  }

  /// Down to the bottom edge: the list scrolls under the held row.
  func testDragToTheBottomEdgeScrollsTheList() async throws {
    try await openDrawerUnpinned()
    let row = row("Background check 5")
    try await waitUntilStill([row])
    let bottom = app.windows.firstMatch.frame.maxY - 24
    drag(row, to: CGPoint(x: row.frame.midX, y: bottom), hold: 1.6)
    let metrics = try readTrace("bottom-edge")
    assertFollowed(metrics)
    XCTAssertGreaterThan(metrics.values["scrolled"] ?? 0, 30, "Holding at the bottom edge scrolls the list")
  }

  /// Down a list several screens long: the held row scrolls the list far
  /// past its slot in Recents, which recycles its cell, and the drag carries
  /// on and drops back into that slot instead of cancelling.
  func testLongAutoScrollPastTheRowStillDrops() async throws {
    try await openDrawerUnpinned()
    _ = try await fixture(path: "/lab/other-session", body: ["action": "many", "count": 40])
    try await Task.sleep(for: .seconds(0.8))
    let row = row("Background check 6")
    try await waitUntilStill([row])
    let window = app.windows.firstMatch.frame
    drag(row, to: CGPoint(x: row.frame.midX, y: window.maxY - 24), hold: 3)
    let trace = try readTrace("long-scroll")
    assertFollowed(trace)
    XCTAssertGreaterThan(trace.values["scrolled"] ?? 0, window.height, "The list scrolled more than a screen past the row: \(trace.summary)")
    XCTAssertTrue(trace.summary.contains("+drop") && trace.summary.contains("+commit"), "The drag dropped: \(trace.summary)")
    XCTAssertFalse(trace.summary.contains("cancel"), "Recycling the row's cell didn't cancel the drag: \(trace.summary)")
    try await Task.sleep(for: .seconds(1))
    // Back to the top: the row is still in Recents, where it was.
    for _ in 0..<6 where !(row.exists && row.isHittable) {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3))
        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.9)), withVelocity: .fast, thenHoldForDuration: 0)
      try await Task.sleep(for: .seconds(0.4))
    }
    try await waitUntil(timeout: 4) { row.exists && !self.isPinned(row) }
  }

  // MARK: - Helpers

  private func openDrawerUnpinned() async throws {
    try await start(
      mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-pin-drag-trace", "-lab-drag-finger"]
    )
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": rowCount])
    // Enough rows that the list scrolls.
    _ = try await fixture(path: "/lab/other-session", body: ["action": "long-titles"])
    try await Task.sleep(for: .seconds(0.8))
    try await openDrawer()
    XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 8))
    // Pins outlive the app: start with none.
    for index in 3...rowCount {
      let element = row("Background check \(index)")
      if element.exists, isPinned(element) { try await setPinned(element, false) }
    }
    try await Task.sleep(for: .seconds(0.6))
  }

  private func row(_ prefix: String) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", prefix)).firstMatch
  }

  private func isPinned(_ element: XCUIElement) -> Bool { (element.value as? String ?? "").hasPrefix("Pinned") }

  private func setPinned(_ row: XCUIElement, _ pinned: Bool) async throws {
    guard isPinned(row) != pinned else { return }
    try await waitUntilStill([row])
    holdForMenu(row)
    let action = app.buttons[pinned ? "Pin" : "Unpin"]
    XCTAssertTrue(action.waitForExistence(timeout: 4))
    try withoutSettling { tap(action) }
    try await waitUntil(timeout: 5) { self.isPinned(row) == pinned }
    try await Task.sleep(for: .seconds(0.6))
  }

  private func drag(_ element: XCUIElement, to point: CGPoint, hold: TimeInterval = 0.5) {
    let origin = app.coordinate(withNormalizedOffset: .zero)
    element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.6,
      thenDragTo: origin.withOffset(CGVector(dx: point.x, dy: point.y)),
      withVelocity: .slow,
      thenHoldForDuration: hold
    )
  }

  /// The last drag's trace, kept with the test's results.
  private func readTrace(_ name: String) throws -> (summary: String, values: [String: Double]) {
    let trace = app.descendants(matching: .any)["drawer-pin-drag-trace"]
    XCTAssertTrue(trace.waitForExistence(timeout: 3))
    let summary = trace.value as? String ?? ""
    print("DRAWER-DRAG-TRACE \(name): \(summary)")
    let attachment = XCTAttachment(string: summary)
    attachment.name = "drawer-drag-trace-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    return (summary, Self.metrics(summary))
  }

  /// Every frame the row sat within a point of where the finger put it (a
  /// frame's latency allowed), nothing clipped it, and no chrome drew over it.
  private func assertFollowed(_ trace: (summary: String, values: [String: Double])) {
    let (summary, metrics) = trace
    XCTAssertGreaterThan(metrics["followFrames"] ?? 0, 20, "The trace saw the lifted row: \(summary)")
    XCTAssertEqual(metrics["missing"] ?? 1, 0, "The lifted row was drawn every frame: \(summary)")
    XCTAssertEqual(metrics["lagFrames"] ?? 1, 0, "The row stays within 1 pt of the finger, a frame behind at most: \(summary)")
    XCTAssertLessThanOrEqual(metrics["clipped"] ?? 99, 0.5, "Nothing clips the lifted row: \(summary)")
    XCTAssertEqual(metrics["underChrome"] ?? 1, 0, "No chrome draws over the lifted row: \(summary)")
    XCTAssertLessThanOrEqual(metrics["maxJump"] ?? 99, 1.5, "No row jumps: \(summary)")
  }

  private static func metrics(_ summary: String) -> [String: Double] {
    var metrics: [String: Double] = [:]
    for part in summary.split(separator: " ") {
      let pair = part.split(separator: "=", maxSplits: 1)
      if pair.count == 2, let value = Double(pair[1]) { metrics[String(pair[0])] = value }
    }
    return metrics
  }
}
