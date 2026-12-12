import XCTest

/// A paced walk through the drawer for a recording, against
/// `scripts/gauntlet-fixture.py`: no notifications, then unread, waiting and
/// working dots, a scroll, search, the title's menu, a held row, Settings,
/// and the drawer swiped open over the session's keyboard.
/// `TEST_RUNNER_DRAWER_DEMO_APPEARANCE` picks light or dark (dark by default).
///
/// `scripts/lab-compare.sh` runs it on two builds and lines them up on its
/// sync points, so every step marks one whatever the build has: an older
/// drawer (search in the list, a server header) takes the same steps.
@MainActor
final class DrawerDemoTests: GauntletUITestCase {
  override var serverURL: String {
    "http://127.0.0.1:" + (ProcessInfo.processInfo.environment["GAUNTLET_PORT"] ?? "4120")
  }
  override var additionalLaunchArguments: [String] {
    interfaceStyleArguments(ProcessInfo.processInfo.environment["DRAWER_DEMO_APPEARANCE"] ?? "dark")
  }

  private var awayFromMenus: XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.96)) }

  func testDrawerWalkthrough() async throws {
    var environment = launchEnvironment
    environment["OPENCODE_LAB_SERVER_NAME"] = "My Mac"
    environment["OPENCODE_LAB_EXTRA_SERVERS"] = "http://studio.tail1234.ts.net:4096,http://kits-mini.local:4096"
    try await connect(mode: "scenario", waitFor: "Investigate slow startup", environment: environment)
    let readAll = { (session: String) in !self.status(session).contains("Unread") }
    try await beat(1.0)

    // No notifications: everything read, nothing running or waiting.
    try await markSyncPoint(.now)
    let catchUp = app.buttons["drawer-catch-up"]
    if catchUp.waitForExistence(timeout: 2) {
      catchUp.press(forDuration: 1.0)
      tap(app.buttons["Mark All as Read"])
    }
    try await waitUntil(timeout: 5) { (1...8).allSatisfy { readAll(self.id($0)) } }
    try await beat(2.5)

    // Dots: one unread, one waiting, one working.
    try await markSyncPoint(.now)
    try await act("end", ["sessionID": id(4)])
    try await act("ask", ["sessionID": id(6)])
    try await act("start", ["sessionID": id(3)])
    try await waitUntil(timeout: 5) {
      self.status(self.id(4)).contains("Unread") && self.status(self.id(6)).contains("Needs your input")
        && self.status(self.id(3)).contains("Working")
    }
    try await beat(2.5)

    // A scroll down the list and back.
    try await markSyncPoint()
    let start = drawerRow(id(2)).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.4)
    try await beat(0.8)
    let back = drawerRow(id(2)).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .slow, thenHoldForDuration: 0.4)
    try await beat(1.2)

    // Search opens, filters, and closes.
    let searchButton = app.buttons["drawer-search"]
    let field = app.textFields["Search sessions"]
    try await markSyncPoint()
    if searchButton.exists { tap(searchButton) } else { tap(field) }
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    try await beat(1.0)
    field.typeText("composer")
    try await beat(1.8)
    let cancel = app.buttons["drawer-search-cancel"].exists ? app.buttons["drawer-search-cancel"] : app.buttons["Cancel"]
    try await markSyncPoint(cancel.exists ? .nextTouch : .now)
    if cancel.exists {
      tap(cancel)
    } else {
      field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "\n")
    }
    try await beat(1.4)

    // The title: the server in use, and its menu.
    let title = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["drawer-title", "drawer-server-header"])).firstMatch
    let isMenu = title.identifier == "drawer-title"
    try await markSyncPoint(title.exists ? .nextTouch : .now)
    if title.exists { tap(title) }
    try await beat(2.2)
    // A tap outside closes the menu; the older panel closes from its header.
    try await markSyncPoint()
    if isMenu { awayFromMenus.tap() } else { title.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap() }
    try await beat(1.2)

    // Press and hold a recent session.
    try await markSyncPoint()
    drawerRow(id(5)).press(forDuration: 1.0)
    try await beat(2.2)
    try await markSyncPoint()
    awayFromMenus.tap()
    try await beat(1.2)

    // Settings, and back to the drawer.
    try await markSyncPoint()
    tap(button("Settings"))
    XCTAssertTrue(settingsBackButton.waitForExistence(timeout: 5))
    try await beat(2.0)
    try await markSyncPoint()
    tap(settingsBackButton)
    try await beat(1.4)

    // The keyboard up in a session, then the drawer swiped open over it: New
    // Session and Settings stay at the drawer's bottom.
    try await markSyncPoint()
    tap(drawerRow(id(1)))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    try await beat(1.2)
    try await markSyncPoint()
    tap(message)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await beat(1.2)
    try await markSyncPoint()
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.4)).press(
      forDuration: 0.05,
      thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42)),
      withVelocity: .default,
      thenHoldForDuration: 0
    )
    try await beat(2.0)
    try await markSyncEnd()
  }
}
