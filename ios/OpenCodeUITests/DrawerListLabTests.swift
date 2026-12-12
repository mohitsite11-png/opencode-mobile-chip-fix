// test-tier: drawer
import XCTest

/// The drawer's session list (a collection view) against
/// `scripts/gauntlet-fixture.py`: rows keep their identifiers, statuses,
/// menus, pinning and selection, VoiceOver comes back to Catch Up, and the
/// rows grow with the largest text sizes. `TEST_RUNNER_DRAWER_LIST_STILLS=1`
/// also keeps dark stills at XXXL and three accessibility sizes.
@MainActor
final class DrawerListLabTests: GauntletUITestCase {
  private var appearance = "dark"
  private var extraArguments: [String] = []

  override var serverURL: String {
    "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["GAUNTLET_PORT"] ?? "4120")
  }
  override var additionalLaunchArguments: [String] { interfaceStyleArguments(appearance) + extraArguments }

  func testRowsStatusesMenuPinAndSelect() async throws {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    XCTAssertTrue(app.collectionViews["drawer-list"].exists, "The list is a collection view")

    try await showStatuses()
    XCTAssertTrue(app.buttons["drawer-catch-up"].waitForExistence(timeout: 5), "Catch Up shows above the sections")

    // Hold: the row's menu, then Pin moves it into Pinned.
    holdForMenu(drawerRow(id(5)))
    let pin = app.buttons["Pin"]
    XCTAssertTrue(pin.waitForExistence(timeout: 5))
    try withoutSettling { tap(pin) }
    try await waitUntil(timeout: 5) { self.status(self.id(5)).hasPrefix("Pinned") }
    XCTAssertTrue(app.descendants(matching: .any)["drawer-section-pinned"].exists)

    // A tap opens the session and closes the drawer.
    tap(drawerRow(id(2)))
    try await waitUntil(timeout: 8) { !self.firstDrawerRow.isHittable }
    try await openDrawer()
    try await waitUntil(timeout: 5) { self.drawerRow(self.id(2)).isSelected }
  }

  /// Back out of Catch Up: VoiceOver lands on the Catch Up row itself, the
  /// hosted button, as it did in the SwiftUI list (`-lab-a11y-focus-trace`
  /// answers without VoiceOver and names what it focused).
  func testLeavingCatchUpHandsVoiceOverToItsRow() async throws {
    extraArguments = ["-lab-a11y-focus-trace"]
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    try await act("ask", ["sessionID": id(6)])
    let row = app.buttons["drawer-catch-up"]
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    try await waitUntilStill([row])

    tap(row)
    let leave = app.buttons["Leave Catch Up"]
    XCTAssertTrue(leave.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    tap(leave)
    try await waitUntil(timeout: 5) { !leave.exists && row.isHittable }
    let trace = app.descendants(matching: .any)["drawer-a11y-focus-trace"]
    try await waitUntil(timeout: 5) { (trace.value as? String) == "drawer-catch-up" }
  }

  /// At the largest accessibility size rows grow to fit their titles, keep
  /// their status inside the row and open their menu.
  func testRowsGrowAtTheLargestTextSize() async throws {
    extraArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    try await showStatuses()
    try await waitUntilStill([drawerRow(id(2))])
    for index in 2...4 {
      let row = drawerRow(id(index))
      XCTAssertTrue(row.isHittable, "Row \(index) is on screen")
      XCTAssertGreaterThan(row.frame.height, 60, "Row \(index) grows with its title (\(row.frame.height) pt)")
    }
    holdForMenu(drawerRow(id(2)))
    XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 5) || app.buttons["Unpin"].exists, "The menu opens")
    dismissMenu()
  }

  func testStillsAtLargeTextSizes() async throws {
    guard ProcessInfo.processInfo.environment["DRAWER_LIST_STILLS"] == "1" else {
      throw XCTSkip("Stills for Dynamic Type review")
    }
    for size in ["XXXL", "AccessibilityM", "AccessibilityXL", "AccessibilityXXXL"] {
      extraArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategory\(size)"]
      // The pin from the size before stays, so wait on a row near the top.
      try await connect(mode: "scenario", waitFor: "Polish the native feature tour")
      try await showStatuses()
      if !status(id(7)).hasPrefix("Pinned") {
        holdForMenu(drawerRow(id(7)))
        XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 5))
        try withoutSettling { tap(app.buttons["Pin"]) }
      }
      try await Task.sleep(for: .seconds(1.5))
      save("drawer-\(size)-rest")
      holdForMenu(drawerRow(id(2)))
      try await Task.sleep(for: .seconds(1.2))
      save("drawer-\(size)-menu")
      dismissMenu()
      try await Task.sleep(for: .seconds(0.8))
    }
  }

  /// A held row stays exactly its own size and place while its menu is
  /// up (`-lab-lift-trace` measures the drawer's lifted copy; UIKit lifts
  /// an invisible stand-in), and its title never moves.
  func testHoldingARowKeepsItsSize() async throws {
    let result = try await holdRow()
    XCTAssertEqual(result.scale, 1.0, accuracy: 0.002, "The held row stays its size: \(result.trace)")
    XCTAssertEqual(result.inkShift, 0, accuracy: 1, "Its title stays where it was")
  }

  /// A second finger landing mid reveal (the other hand, a thumb's base on
  /// the screen) never leaves the rows slid with their times showing: they
  /// spring back when the drag lets go, and stay home when the drawer
  /// closes and opens again.
  func testRevealSpringsBackWhenASecondFingerLandsMidDrag() async throws {
    extraArguments = ["-lab-reveal-trace"]
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    let row = drawerRow(id(8))
    try await waitUntilStill([row])
    let resting = row.frame
    let trace = app.descendants(matching: .any)["drawer-time-reveal"]
    let header = app.descendants(matching: .any)["drawer-section-recents"]
    XCTAssertTrue(header.exists)
    let y = row.frame.midY
    let second = at(header.frame.midX, header.frame.midY)
    TouchPath.fingers([
      [
        (at(row.frame.minX + row.frame.width * 0.2, y), 0),
        (at(row.frame.minX + row.frame.width * 0.5, y), 0.3),
        (at(row.frame.minX + row.frame.width * 0.8, y), 0.9),
      ],
      [(second, 0.45), (second, 0.6)],
    ])
    try await Task.sleep(for: .milliseconds(900))
    capture("reveal-after-second-finger")
    // Stills first, verdicts after, so a failure still shows what stuck.
    let stayedOpen = firstDrawerRow.exists && firstDrawerRow.isHittable
    if !stayedOpen { try await openDrawer() }
    let revealed = (trace.value as? String)?.hasPrefix("peak=0 ") == false
    for _ in 0..<30 where (trace.value as? String)?.hasSuffix("offset=0") != true {
      try await Task.sleep(for: .milliseconds(100))
    }
    let released = trace.value as? String ?? ""
    try await waitUntilStill([row])
    capture("reveal-after-release")
    let releasedFrame = row.frame

    // Shut and open again by the button: the times stay hidden.
    try await closeDrawerAndReopen()
    try await waitUntilStill([row])
    capture("reveal-after-reopen")
    let reopened = trace.value as? String ?? ""

    XCTAssertTrue(revealed, "The drag revealed the times")
    XCTAssertTrue(stayedOpen, "The second finger leaves the drawer open")
    XCTAssertTrue(released.hasSuffix("offset=0"), "The rows came home: \(released)")
    XCTAssertEqual(releasedFrame, resting, "The rows spring back")
    XCTAssertTrue(reopened.hasSuffix("offset=0"), "The drawer opens with the times hidden: \(reopened)")
    XCTAssertEqual(row.frame, resting, "The rows open at rest")
  }

  private func closeDrawerAndReopen() async throws {
    let screen = app.frame
    at(screen.width * 0.95, screen.height * 0.5).tap()
    try await waitUntil(timeout: 5) { !self.firstDrawerRow.exists || !self.firstDrawerRow.isHittable }
    try await Task.sleep(for: .milliseconds(400))
    try await openDrawer()
  }

  private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
  }

  private func holdRow() async throws -> (scale: Double, inkShift: CGFloat, trace: String) {
    extraArguments = ["-lab-lift-trace"]
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    let row = drawerRow(id(2))
    try await waitUntilStill([row])
    let rest = try inkStart(in: row.frame)
    holdForMenu(row, duration: 1.6)
    XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 5) || app.buttons["Unpin"].exists, "The menu opens")
    let trace = app.descendants(matching: .any)["drawer-lift-scale"]
    try await waitUntil(timeout: 5) { (trace.value as? String)?.hasPrefix("scale=") == true }
    let value = trace.value as? String ?? ""
    let held = try inkStart(in: row.frame.insetBy(dx: -16, dy: 0))
    let scale = Double(value.dropFirst("scale=".count).prefix { $0 != " " }) ?? 0
    return (scale, held - rest, value)
  }

  /// Where the leftmost bright ink in `frame`'s middle band starts, in
  /// points: the title's first glyph (dark appearance).
  private func inkStart(in frame: CGRect) throws -> CGFloat {
    let image = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    let scale = CGFloat(image.width) / app.frame.width
    let rect = CGRect(x: frame.minX * scale, y: (frame.midY - 8) * scale, width: frame.width * 0.6 * scale, height: 16 * scale)
      .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let crop = try XCTUnwrap(image.cropping(to: rect))
    let width = crop.width, height = crop.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let context = try XCTUnwrap(CGContext(
      data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
    for x in 0..<width where (0..<height).contains(where: { pixels[($0 * width + x) * 4] > 150 }) {
      return (rect.minX + CGFloat(x)) / scale
    }
    return frame.maxX
  }

  /// Unread, waiting and Working rows.
  private func showStatuses() async throws {
    try await act("end", ["sessionID": id(4)])
    try await act("ask", ["sessionID": id(6)])
    try await act("start", ["sessionID": id(3)])
    try await waitUntil(timeout: 8) {
      self.status(self.id(4)).contains("Unread") && self.status(self.id(6)).contains("Needs your input")
        && self.status(self.id(3)).contains("Working")
    }
  }

  private func save(_ name: String) {
    let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}

/// The drawer walked through on two builds for `scripts/lab-compare.sh`,
/// against the session lab. Each step marks a sync point, so both sides
/// start it on the same frame.
@MainActor
final class DrawerListCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  func testDrawerListWalkthrough() async throws {
    let row = try await openDrawerUnpinned("Background check 5")

    // Hold a row: its menu, then Pin.
    try await markSyncPoint()
    holdForMenu(row)
    let pin = app.buttons["Pin"]
    XCTAssertTrue(pin.waitForExistence(timeout: 4))
    try await Task.sleep(for: .seconds(1))
    try withoutSettling { tap(pin) }
    XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: 4))
    try await Task.sleep(for: .seconds(1.5))

    // Drag toward the card: the times slide in, then spring back.
    try await markSyncPoint()
    let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 70, dy: 0)), withVelocity: .slow, thenHoldForDuration: 1.0)
    try await Task.sleep(for: .seconds(1.5))

    // A scroll down the list and back.
    try await markSyncPoint()
    let list = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.55))
    list.press(forDuration: 0.05, thenDragTo: list.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(0.8))
    list.press(forDuration: 0.05, thenDragTo: list.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .slow, thenHoldForDuration: 0.4)
    try await Task.sleep(for: .seconds(1.2))

    // Statuses change while the drawer is open: one session needs input,
    // another works for two seconds and finishes.
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/other-session", body: ["action": "input"])
    _ = try await fixture(path: "/lab/other-session", body: ["action": "done", "ms": 2000])
    try await Task.sleep(for: .seconds(3.5))
    try await markSyncEnd()
  }

  /// Holding a row until its menu is up, then letting it go.
  func testHoldingARow() async throws {
    let row = try await openDrawerUnpinned("Background check 5")
    try await markSyncPoint()
    holdForMenu(row, duration: 1.6)
    XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 4))
    try await Task.sleep(for: .seconds(1.2))
    // The tap that closes the menu lands outside the app's own touches.
    try await markSyncPoint(.now)
    dismissMenu()
    try await Task.sleep(for: .seconds(1.2))
    try await markSyncEnd()
  }

  private func openDrawerUnpinned(_ title: String) async throws -> XCUIElement {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    _ = try await fixture(path: "/lab/other-session", body: ["action": "unread", "count": 12])
    tap(button("Open sessions"))
    let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer-session-row-' AND label BEGINSWITH %@", title)).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 8))
    // Pins outlive the app, so the other build's run may have left it pinned.
    try await setPinned(row, false)
    try await Task.sleep(for: .seconds(1.5))
    return row
  }

  private func setPinned(_ row: XCUIElement, _ pinned: Bool) async throws {
    guard ((row.value as? String) ?? "").hasPrefix("Pinned") != pinned else { return }
    holdForMenu(row)
    let action = app.buttons[pinned ? "Pin" : "Unpin"]
    XCTAssertTrue(action.waitForExistence(timeout: 4))
    try withoutSettling { tap(action) }
    try await waitUntil(timeout: 5) { ((row.value as? String) ?? "").hasPrefix("Pinned") == pinned }
  }
}
