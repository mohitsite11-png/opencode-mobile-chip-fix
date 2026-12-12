import XCTest

/// The app icon's badge counts the sessions Catch Up holds: the session lab's
/// "Upload tests" waiting on a permission and "Fix login flow" finished
/// unread.
@MainActor
final class AppIconBadgeUITests: SessionLabUITestCase {
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

  private func otherSession(_ action: String, ms: Int? = nil) async throws {
    var body: [String: Any] = ["action": action]
    if let ms { body["ms"] = ms }
    _ = try await fixture(path: "/lab/other-session", body: body)
  }

  func testTheIconCountsWhatCatchUpHolds() async throws {
    try await start(mode: "intro", expectsReview: false, sessionTitle: "Session rendering lab")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await otherSession("add")
    try await otherSession("input")
    try await otherSession("done", ms: 500)
    try await waitUntil(timeout: 10) { self.button("Open sessions").value as? String == "A session needs your input" }
    try await Task.sleep(for: .seconds(1.5))

    // Badges show only once notifications are allowed.
    try await openDrawer()
    XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Catch Up")).firstMatch.waitForExistence(timeout: 5))
    tap(button("Settings"))
    tap(button("Notifications"))
    let turnOn = app.buttons["Turn On Notifications"]
    if turnOn.waitForExistence(timeout: 3) {
      turnOn.tap()
      let allow = springboard.alerts.buttons["Allow"]
      XCTAssertTrue(allow.waitForExistence(timeout: 10), "iOS asks once")
      allow.tap()
    }
    if app.buttons["Open iOS Settings"].exists { throw XCTSkip("Notifications are denied on this simulator") }

    XCUIDevice.shared.press(.home)
    XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10))
    let icon = springboard.icons["OpenCode"]
    XCTAssertTrue(icon.waitForExistence(timeout: 10))
    for _ in 0..<6 where !icon.isHittable {
      springboard.swipeLeft()
      try await Task.sleep(for: .seconds(0.6))
    }
    try await waitUntil(timeout: 10) { (icon.value as? String)?.isEmpty == false }
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = "badged-icon"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertEqual(icon.value as? String, "2 new items", "Icon value: \(String(describing: icon.value))")
  }
}
