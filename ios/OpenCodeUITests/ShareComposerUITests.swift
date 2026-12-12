import Foundation
import XCTest

/// The share sheet's composer (OC-218), from Safari: share the lab's page to
/// OpenCode, write a message, then Send it from the sheet or Continue in
/// OpenCode. Needs the App Group, so a simulator build that keeps the
/// entitlements (Xcode's default; not `CODE_SIGNING_ALLOWED=NO`).
///
/// `testShareSendsFromTheSheet` also runs unchanged under
/// `scripts/lab-compare.sh`: on a build from before, the sheet's Add only
/// leaves a draft for the next time the app opens.
@MainActor
final class ShareComposerUITests: SessionLabUITestCase {
  private let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
  private let message = "Can we use this pattern here?"

  private func attach(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// Opens the lab's session (so the app publishes it to the share sheet),
  /// leaves the app, and shares the lab's article from Safari to OpenCode.
  private func shareArticleToOpenCode() async throws {
    try await start(mode: "browser", expectsReview: false, sessionTitle: "Session rendering lab")
    try await Task.sleep(for: .seconds(2))
    // Both recordings line up on a touch the app sees: a tap on the transcript.
    try await markSyncPoint()
    transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
    try await Task.sleep(for: .seconds(1.5))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .seconds(1))

    safari.open(URL(string: "\(serverURL)/lab/page/article")!)
    XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10))
    try await Task.sleep(for: .seconds(2))
    for label in ["Continue", "Not Now", "Close"] where safari.buttons[label].exists {
      safari.buttons[label].tap()
    }
    try await openShareSheet()
    let openCode = shareSheetApp("OpenCode")
    XCTAssertTrue(openCode.waitForExistence(timeout: 8), "OpenCode is in the share sheet")
    openCode.tap()
  }

  private func openShareSheet() async throws {
    let share = safari.buttons["Share"]
    if share.waitForExistence(timeout: 3), share.isHittable {
      share.tap()
      return
    }
    // iOS 26 Safari keeps Share in its … menu.
    for label in ["More", "Page Menu", "Show Page Menu", "TabBarItemMoreButton"] {
      let more = safari.buttons[label]
      if more.exists, more.isHittable {
        more.tap()
        break
      }
    }
    let menuShare = safari.buttons["Share"]
    if menuShare.waitForExistence(timeout: 3) {
      menuShare.tap()
    } else {
      attach("safari-no-share")
      XCTFail("Couldn’t find Safari’s Share")
    }
  }

  private func shareSheetApp(_ name: String) -> XCUIElement {
    safari.descendants(matching: .any).matching(NSPredicate(
      format: "label == %@ AND (elementType == %d OR elementType == %d)",
      name, XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.button.rawValue
    )).firstMatch
  }

  private var messageField: XCUIElement {
    for label in ["Message", "Add a message"] {
      let view = safari.textViews[label]
      if view.exists { return view }
      let field = safari.textFields[label]
      if field.exists { return field }
    }
    return safari.textFields["Message"]
  }

  /// Send from the sheet: the server takes it while the sheet waits, and the
  /// app shows it sent. Before, the sheet's Add left an unsent draft.
  func testShareSendsFromTheSheet() async throws {
    try await shareArticleToOpenCode()
    try await waitUntil(timeout: 10) { self.messageField.exists }
    try await Task.sleep(for: .seconds(1))
    attach("01-sheet")
    let field = messageField
    if !field.hasKeyboardFocus { field.tap() }
    field.typeText(message)
    attach("02-typed")
    let send = safari.buttons["Send"].exists ? safari.buttons["Send"] : safari.buttons["Add"]
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    send.tap()
    try await waitUntil(timeout: 15) { !self.messageField.exists }
    attach("03-closed")
    if !LabCompare.isRecording {
      // Sent by the sheet itself, before the app is opened again.
      let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
      XCTAssertEqual((state?["promptPosts"] as? [Any])?.count, 1, "The sheet sent it")
    }

    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    try await Task.sleep(for: .seconds(3))
    attach("04-app")
    try await markSyncEnd()
    if LabCompare.isRecording { return }
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let posts = state?["promptPosts"] as? [[String: Any]] ?? []
    XCTAssertEqual(posts.count, 1, "The sheet sent one message")
    XCTAssertEqual(posts.first?["outcome"] as? String, "admitted")
    XCTAssertTrue((posts.first?["text"] as? String)?.hasPrefix(message) == true)
    XCTAssertTrue((posts.first?["text"] as? String)?.contains("/lab/page/article") == true, "The page's link goes with it")
    // The lab answers at once, so the message may already be above the reply.
    let bubble = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", message, message)).firstMatch
    for _ in 0..<6 where !bubble.waitForExistence(timeout: 2) {
      transcriptList.swipeDown(velocity: .slow)
    }
    XCTAssertTrue(bubble.exists, "The app shows it sent")
  }

  /// Continue in OpenCode: the app opens on the session with the message and
  /// the link in its composer and the keyboard up; nothing is sent.
  func testContinueOpensTheSessionWithTheDraft() async throws {
    try await shareArticleToOpenCode()
    try await waitUntil(timeout: 10) { self.messageField.exists }
    messageField.typeText(message)
    let continueButton = safari.buttons["Continue in OpenCode"]
    XCTAssertTrue(continueButton.waitForExistence(timeout: 5))
    attach("01-before-continue")
    continueButton.tap()

    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "OpenCode opened")
    let composer = app.textViews["Message"]
    try await waitUntil(timeout: 10) { (composer.value as? String)?.hasPrefix(self.message) == true }
    XCTAssertTrue((composer.value as? String)?.contains("/lab/page/article") == true)
    try await waitUntil(timeout: 5) { composer.hasKeyboardFocus }
    attach("02-app-draft")
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    XCTAssertEqual((state?["promptPosts"] as? [Any])?.count ?? 0, 0, "Continue sends nothing")
  }
}

private extension XCUIElement {
  var hasKeyboardFocus: Bool { (value(forKey: "hasKeyboardFocus") as? Bool) ?? false }
}
