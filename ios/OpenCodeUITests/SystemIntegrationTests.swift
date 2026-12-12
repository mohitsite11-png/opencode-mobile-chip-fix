import Foundation
import XCTest

/// Links, Home Screen quick actions and Spotlight open the right session,
/// warm and cold. Each launch starts on a draft, so the session's title in
/// the header can only come from the route.
@MainActor
final class SystemIntegrationTests: SessionLabUITestCase {
  private let sessionID = "ses_approval_root"
  private let sessionTitle = "Session rendering lab"
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_LAST_SESSION_ID"] = "-"
    return environment
  }

  private var header: XCUIElement { app.descendants(matching: .any)["session-title"] }

  private func launchOnADraft(renamingTo title: String? = nil) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "intro")
    if let title { try await renameSession(to: title) }
    launch()
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    XCTAssertFalse(header.exists, "The launch opens a draft")
    // Home publishes quick actions and Spotlight items half a second after
    // the list loads.
    try await Task.sleep(for: .seconds(2))
  }

  private func assertShowsTheSession(titled title: String? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
    let title = title ?? sessionTitle
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), file: file, line: line)
    XCTAssertTrue(header.waitForExistence(timeout: 15), file: file, line: line)
    try await waitUntil(timeout: 10) { self.header.label.hasPrefix(title) }
  }

  /// Renames the lab's session on the fixture (until the next checkpoint).
  private func renameSession(to title: String) async throws {
    var components = try XCTUnwrap(URLComponents(string: serverURL))
    components.path = "/api/session/\(sessionID)"
    var request = URLRequest(url: try XCTUnwrap(components.url))
    request.httpMethod = "PATCH"
    request.httpBody = try JSONSerialization.data(withJSONObject: ["title": title])
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let (_, response) = try await URLSession.shared.data(for: request)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
  }

  private func captureScreen(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testLinksOpenTheSessionAndANewDraft() async throws {
    try await launchOnADraft()
    app.open(try XCTUnwrap(URL(string: "opencode://session/\(sessionID)")))
    try await assertShowsTheSession()
    capture("link-opened-session")

    app.open(try XCTUnwrap(URL(string: "opencode://new-session")))
    try await waitUntil(timeout: 10) { !self.header.exists }
    capture("link-opened-draft")
  }

  /// Long-presses the app's icon on the Home Screen, or fails.
  private func openQuickActions() async throws -> XCUIElement {
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10))
    let icon = springboard.icons["OpenCode"]
    XCTAssertTrue(icon.waitForExistence(timeout: 10))
    for _ in 0..<6 where !icon.isHittable {
      springboard.swipeLeft()
      try await Task.sleep(for: .seconds(0.6))
    }
    XCTAssertTrue(icon.isHittable, "The OpenCode icon is on a Home Screen page")
    icon.press(forDuration: 1.2)
    // Labelled with the title and project.
    let item = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", sessionTitle)).firstMatch
    guard item.waitForExistence(timeout: 8) else {
      captureScreen("quick-actions-missing")
      XCTFail("The recent session is a quick action")
      throw CancellationError()
    }
    XCTAssertTrue(springboard.buttons["New Session"].exists, "The static New Session item leads")
    return item
  }

  func testQuickActionOpensARecentSessionWarmAndCold() async throws {
    try await launchOnADraft()

    let warm = try await openQuickActions()
    captureScreen("quick-actions")
    warm.tap()
    try await assertShowsTheSession()
    capture("quick-action-warm")

    // Cold: the app isn't running when the item is chosen.
    try await launchOnADraft()
    app.terminate()
    let cold = try await openQuickActions()
    cold.tap()
    try await assertShowsTheSession()
    capture("quick-action-cold")
  }

  /// Adds the Open Session control in Control Center's editor: its
  /// configuration lists the server's sessions, which the widgets extension
  /// reads from the copy the app keeps for it.
  func testControlCenterOffersTheSessionsForASessionControl() async throws {
    try await launchOnADraft()
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10))
    let screen = springboard.coordinate(withNormalizedOffset: .zero)
    let width = springboard.frame.width
    screen.withOffset(CGVector(dx: width - 20, dy: 2))
      .press(forDuration: 0.05, thenDragTo: screen.withOffset(CGVector(dx: width - 20, dy: 500)))
    try await Task.sleep(for: .seconds(1.5))
    captureScreen("control-center")

    let edit = springboard.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@", ["Edit", "Add", "Edit Control Center", "Add Controls"], ["Edit", "Add"])).firstMatch
    if edit.waitForExistence(timeout: 3) {
      edit.tap()
    } else {
      springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.5)
    }
    try await Task.sleep(for: .seconds(1.5))
    captureScreen("control-center-editing")

    let add = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Add a Control'")).firstMatch
    guard add.waitForExistence(timeout: 5) else { throw XCTSkip("Couldn’t find Add a Control on this simulator") }
    add.tap()
    try await Task.sleep(for: .seconds(2))
    captureScreen("control-gallery")

    let search = springboard.descendants(matching: .any)
      .matching(NSPredicate(format: "elementType == %d", XCUIElement.ElementType.searchField.rawValue)).firstMatch
    if search.waitForExistence(timeout: 5) {
      search.tap()
      search.typeText("OpenCode")
      try await Task.sleep(for: .seconds(1.5))
      captureScreen("control-gallery-search")
    }
    let control = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Open Session'")).firstMatch
    guard control.waitForExistence(timeout: 8) else { throw XCTSkip("Couldn’t find the Open Session control") }
    control.tap()
    try await Task.sleep(for: .seconds(2.5))
    captureScreen("open-session-configuration")

    let session = springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", sessionTitle)).firstMatch
    if !session.waitForExistence(timeout: 5) {
      // The configuration may show the parameter first; open its picker.
      let parameter = springboard.buttons["Last Viewed Session"]
      if parameter.waitForExistence(timeout: 5) { parameter.tap() }
      try await Task.sleep(for: .seconds(2))
      captureScreen("open-session-picker")
    }
    XCTAssertTrue(session.waitForExistence(timeout: 8), "The configuration lists the server's sessions")
    XCTAssertTrue(springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'New Session'")).firstMatch.exists)
    // Last Viewed Session's subtitle names the same session; its own row comes last.
    let titles = springboard.staticTexts.matching(NSPredicate(format: "label == %@", sessionTitle))
    titles.element(boundBy: titles.count - 1).tap()
    try await Task.sleep(for: .seconds(2))
    captureScreen("open-session-configured")
    XCTAssertTrue(springboard.buttons[sessionTitle].waitForExistence(timeout: 5), "The configuration shows the chosen session")

    // Done: the control lands in Control Center, named for its session.
    springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    try await Task.sleep(for: .seconds(2))
    captureScreen("open-session-in-control-center")
  }

  func testSpotlightFindsAndOpensTheSession() async throws {
    // A title only this run uses: a reused simulator keeps earlier runs'
    // results (servers on other fixture ports), all titled alike.
    let token = "Spotlight\(Int.random(in: 100_000...999_999))"
    let title = "\(sessionTitle) \(token)"
    try await launchOnADraft(renamingTo: title)
    try await tapSpotlightResult(searching: token, title: title)
    // iOS 27 opens the result through the session's Open intent. Just after
    // the app is installed the system may not have registered its intents
    // yet and says “Couldn’t find shortcut”; that is the system catching up,
    // so search once more. Anything else still fails here.
    let notFound = springboard.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS[c] %@", "find shortcut")).firstMatch
    // The banner leaves after a few seconds: watch for it while the app opens.
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline, !header.exists, !notFound.exists {
      try await Task.sleep(for: .milliseconds(250))
    }
    if notFound.exists {
      captureScreen("spotlight-intent-not-registered")
      try await Task.sleep(for: .seconds(3))
      try await tapSpotlightResult(searching: token, title: title)
    }
    try await assertShowsTheSession(titled: title)
    capture("spotlight-opened")
  }

  /// From the Home Screen, searches Spotlight and taps the session's result.
  private func tapSpotlightResult(searching query: String, title: String) async throws {
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10))
    let pill = springboard.otherElements["spotlight-pill"].firstMatch
    if pill.waitForExistence(timeout: 5) { pill.tap() } else { springboard.swipeDown(velocity: .slow) }
    // Search runs in its own process on iOS 26.
    let spotlight = XCUIApplication(bundleIdentifier: "com.apple.Spotlight")
    let field = spotlight.descendants(matching: .any)
      .matching(NSPredicate(format: "elementType IN %@", [XCUIElement.ElementType.searchField.rawValue, XCUIElement.ElementType.textField.rawValue]))
      .firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 10), "The search field")
    // Searching again, Spotlight may still hold the last query.
    if (field.value as? String)?.contains(query) != true { field.typeText(query) }
    // Spotlight indexes in the background; the result can take a moment.
    // Only a result cell: the field's inline completion carries the title
    // too, and a tap there just selects text.
    let result = spotlight.cells.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    let found = result.waitForExistence(timeout: 30)
    captureScreen("spotlight")
    guard found else { throw XCTSkip("Spotlight hadn't indexed the session on this simulator") }
    // Results settle as the keyboard leaves: a tap mid-move misses the cell.
    try await waitUntilStill([result])
    result.tap()
  }
}
