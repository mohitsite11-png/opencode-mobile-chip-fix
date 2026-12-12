// test-tier: lab
import XCTest

/// The drawer's pin motions in one recording (docs/drawer-and-settings.md, Pins).
extension LabCompareTests {
  /// OC-574: every drawer list motion around pins, in one recording: Pin
  /// from the menu (the first pin brings the Pinned header in), a second
  /// pin, a reorder inside Pinned, a drag from Recents into Pinned, a drag
  /// cancelled onto the card, Unpin from the menu, and the last unpin
  /// (the header leaves).
  func testPinMotion() async throws {
    let args = interfaceStyleArguments(LabCompare.appearance ?? "dark") + ["-lab-pin-drag-trace"]
    try await openLabSession("intro", launchArguments: args)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 8])
    try await Task.sleep(for: .seconds(0.8))
    try await openDrawer()
    let recents = app.staticTexts["Recents"]
    XCTAssertTrue(recents.waitForExistence(timeout: 8))
    func row(_ prefix: String) -> XCUIElement {
      app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", prefix)).firstMatch
    }
    func isPinned(_ element: XCUIElement) -> Bool { (element.value as? String ?? "").hasPrefix("Pinned") }
    // Pins outlive the app: start with none.
    for prefix in ["Upload tests", "Fix login flow"] + (3...10).map({ "Background check \($0)" }) {
      let element = row(prefix)
      guard element.exists, isPinned(element) else { continue }
      holdForMenu(element)
      if app.buttons["Unpin"].waitForExistence(timeout: 2) {
        try withoutSettling { tap(app.buttons["Unpin"]) }
        try await waitUntil(timeout: 3) { !isPinned(element) }
      }
    }
    try await Task.sleep(for: .seconds(1))
    let settle = 1.4 / max(0.1, LabCompare.configuredTimeScale)
    let origin = app.coordinate(withNormalizedOffset: .zero)

    func menu(_ prefix: String, _ title: String, moment: String) async throws {
      let element = row(prefix)
      XCTAssertTrue(element.waitForExistence(timeout: 5))
      try await waitUntilStill([element])
      holdForMenu(element)
      let action = app.buttons[title]
      XCTAssertTrue(action.waitForExistence(timeout: 3))
      try await markMoment(moment, at: .nextTouch, pre: 0.15)
      try withoutSettling { tap(action) }
      try await Task.sleep(for: .seconds(settle))
    }
    func drag(_ prefix: String, to target: XCUICoordinate, moment: String) async throws {
      let element = row(prefix)
      XCTAssertTrue(element.waitForExistence(timeout: 5))
      try await waitUntilStill([element])
      try await markMoment(moment, at: .nextTouch, pre: 0.15)
      element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
        forDuration: 0.45, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.5
      )
      try await Task.sleep(for: .seconds(settle))
    }

    try await menu("Background check 6", "Pin", moment: "menu-pin-first")
    try await menu("Background check 4", "Pin", moment: "menu-pin-second")
    // Pinned: 6, 4. The second pin to the top.
    let firstPin = row("Background check 6")
    try await drag("Background check 4", to: origin.withOffset(CGVector(dx: firstPin.frame.midX, dy: firstPin.frame.minY + 6)), moment: "drag-reorder")
    // Pinned: 4, 6. A recent between them.
    let secondPin = row("Background check 6")
    try await drag("Background check 8", to: origin.withOffset(CGVector(dx: secondPin.frame.midX, dy: secondPin.frame.minY + 6)), moment: "drag-recent-into-pinned")
    // A drag up into Pinned, then off onto the card: cancelled.
    let recent = row("Background check 3")
    let top = row("Background check 4")
    let window = app.windows.firstMatch.frame
    let list = app.descendants(matching: .any)["drawer-list"].frame
    let start = recent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    // Past the list's edge onto the card cancels; with no room for that,
    // back to where it started.
    let cancelX = list.maxX + 40 < window.maxX - 4 ? list.maxX + 40 : recent.frame.midX
    let cancelY = list.maxX + 40 < window.maxX - 4 ? top.frame.midY : recent.frame.midY
    try await waitUntilStill([recent])
    try await markMoment("drag-cancel", at: .nextTouch, pre: 0.15)
    start.press(
      forDuration: 0.45,
      thenDragTo: origin.withOffset(CGVector(dx: cancelX, dy: cancelY)),
      withVelocity: .slow,
      thenHoldForDuration: 0.4
    )
    try await Task.sleep(for: .seconds(settle))
    // Pinned: 4, 8, 6. Unpin the middle one, then the rest.
    try await menu("Background check 8", "Unpin", moment: "menu-unpin")
    try await menu("Background check 4", "Unpin", moment: "menu-unpin-second")
    try await menu("Background check 6", "Unpin", moment: "menu-unpin-last")
    try await markSyncEnd()
  }
}
