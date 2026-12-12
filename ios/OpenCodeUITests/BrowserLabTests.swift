import Foundation
import XCTest

/// The in-app browser (Experimental → In-App Browser) against the session
/// lab's local pages (`browser` checkpoint, `/lab/page/*`): no external
/// network. Loopback pages are allowed only for these DEBUG runs.
@MainActor
final class BrowserLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_BROWSER_LOOPBACK"] = "1"
    environment["OPENCODE_LAB_EXPERIMENTS"] = ExperimentalFeatureName.inAppBrowser
    return environment
  }

  private let articleTitle = "Links that keep the conversation open"

  private func startBrowserLab(_ appearance: String) async throws {
    try await start(
      mode: "browser", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance)
    )
  }

  private var link: XCUIElement { app.links[articleTitle] }
  private var page: XCUIElement { app.webViews.firstMatch }
  private var heading: XCUIElement { app.webViews.staticTexts[articleTitle] }
  private var pop: XCUIElement { app.buttons["browser-pop"] }
  private var address: XCUIElement { app.buttons["browser-address"] }

  /// Taps the article link and waits for the page to push in and load.
  private func openArticle() async throws {
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    link.tap()
    XCTAssertTrue(page.waitForExistence(timeout: 10), "The page opens in the app")
    XCTAssertTrue(heading.waitForExistence(timeout: 10), "The local page loaded")
    XCTAssertTrue(pop.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 8) { self.address.label.contains(self.articleTitle) }
    // Settled: the push has landed and the back button sits at the leading edge.
    try await waitUntil(timeout: 3) { self.pop.isHittable && self.pop.frame.minX < 40 }
  }

  /// The edge swipe, from the leading edge across most of the screen.
  private func edgeSwipe() {
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.55))
      .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.55)), withVelocity: 900, thenHoldForDuration: 0)
  }

  func testALinkPushesThePageAndTheEdgeSwipeGoesBackThroughItsHistoryThenToTheSession() async throws {
    for appearance in ["light", "dark"] {
      try await startBrowserLab(appearance)
      XCTAssertTrue(link.waitForExistence(timeout: 10))
      try await Task.sleep(for: .seconds(0.5))
      capture("browser-before-\(appearance)")

      try await openArticle()
      XCTAssertFalse(link.isHittable, "The page covers the session")
      XCTAssertFalse(app.buttons["Send message"].exists && app.buttons["Send message"].isHittable)
      XCTAssertFalse(app.buttons["browser-back"].isEnabled, "Nothing to go back to in the page yet")
      XCTAssertFalse(app.buttons["browser-forward"].isEnabled)
      for control in ["browser-address", "browser-share", "browser-safari", "browser-ask"] {
        XCTAssertTrue(app.buttons[control].isHittable, "\(control) is one tap away")
      }
      XCTAssertGreaterThan(app.buttons["browser-ask"].frame.minY, app.frame.height * 0.8, "The bar sits at the bottom")
      try await Task.sleep(for: .seconds(0.6))
      capture("browser-open-\(appearance)")

      // A link in the page: the page's own history grows.
      let notes = page.links["page reader notes"]
      for _ in 0..<3 where !notes.isHittable { page.swipeUp() }
      XCTAssertTrue(notes.waitForExistence(timeout: 5))
      notes.tap()
      try await waitUntil(timeout: 8) { self.address.label.contains("Page reader notes") }
      try await waitUntil(timeout: 3) { self.app.buttons["browser-back"].isEnabled }

      // The edge swipe is the page's back first, like Safari.
      edgeSwipe()
      try await waitUntil(timeout: 8) { self.address.label.contains(self.articleTitle) }
      XCTAssertTrue(pop.exists, "Still on the page")
      try await waitUntil(timeout: 3) { self.app.buttons["browser-forward"].isEnabled }
      try await Task.sleep(for: .seconds(0.8))

      // From the first page it pops back to the session, which takes taps again.
      edgeSwipe()
      try await waitUntil(timeout: 5) { !self.pop.exists }
      try await waitUntil(timeout: 5) { self.link.isHittable }
      XCTAssertFalse(page.exists, "The page left the stack")
      capture("browser-popped-\(appearance)")

      // The back button does the same.
      try await openArticle()
      tap(pop)
      try await waitUntil(timeout: 5) { !self.pop.exists && self.link.isHittable }
    }
  }

  func testAskingFromThePageCarriesItsContextAndTheReplyCapsuleGoesBack() async throws {
    try await startBrowserLab("light")
    try await openArticle()
    tap(app.buttons["browser-ask"])
    let field = app.textFields["browser-ask-field"].exists ? app.textFields["browser-ask-field"] : app.textViews["browser-ask-field"]
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 3) { self.app.keyboards.firstMatch.exists }
    field.typeText("What does this page say?")
    tap(app.buttons["browser-ask-send"])

    // The first send from this phone offers notifications.
    if app.buttons["Not Now"].waitForExistence(timeout: 2) { tap(app.buttons["Not Now"]) }
    let reply = app.descendants(matching: .any)["browser-reply"]
    XCTAssertTrue(reply.waitForExistence(timeout: 10), "The capsule shows the reply's progress")
    XCTAssertTrue(heading.exists, "Asking never leaves the page")

    let stateData = try await fixture(path: "/lab/state")
    let state = try XCTUnwrap(JSONSerialization.jsonObject(with: stateData) as? [String: Any])
    let post = try XCTUnwrap((state["promptPosts"] as? [[String: Any]])?.last)
    let sent = try XCTUnwrap(post["text"] as? String)
    XCTAssertTrue(sent.hasPrefix("What does this page say?\n\n<page url=\""), sent)
    XCTAssertTrue(sent.contains("/lab/page/article\" title=\"\(articleTitle)\">"), sent)
    XCTAssertTrue(sent.contains("the page pushes in like any screen"), "Visible text rides along: \(sent)")
    XCTAssertFalse(sent.contains("hidden-form-value"), "Never form fields")
    XCTAssertFalse(sent.contains("hidden-password-value"), "Never passwords")
    XCTAssertTrue(sent.hasSuffix("</page>"))
    let metadata = try XCTUnwrap(post["metadata"] as? [String: Any])
    XCTAssertEqual(metadata["displayText"] as? String, "What does this page say?")
    XCTAssertEqual(metadata["comments"] as? [String], [])
    let page = try XCTUnwrap(metadata["page"] as? [String: Any])
    XCTAssertTrue((page["url"] as? String)?.hasSuffix("/lab/page/article") == true)
    XCTAssertEqual(post["fileCount"] as? Int, 0, "No screenshot")

    try await waitUntil(timeout: 15) { reply.label == "Reply ready" }
    capture("browser-reply-ready")

    // The capsule goes back to the session, where the bubble shows only the typed words.
    tap(reply)
    try await waitUntil(timeout: 5) { !self.pop.exists }
    let bubble = text(containing: "What does this page say?")
    // A loaded simulator can take seconds to bring the session back after
    // the pop: wait for it before scrolling up to look for the bubble.
    _ = transcriptList.waitForExistence(timeout: 10)
    if !bubble.waitForExistence(timeout: 10) {
      for _ in 0..<4 where !bubble.exists { transcriptList.swipeDown() }
    }
    XCTAssertTrue(bubble.waitForExistence(timeout: 5))
    XCTAssertFalse(text(containing: "<page").exists, "The page block stays out of the bubble")
    capture("browser-sent-transcript")
  }

  func testHoldingALinkOffersSafariCopyAndShare() async throws {
    try await startBrowserLab("dark")
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    link.press(forDuration: 1.2)
    for title in ["Open in Safari", "Copy Link", "Share…"] {
      XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 5), "\(title) is offered")
    }
    capture("browser-link-menu")
    tap(app.buttons["Copy Link"])
    try await waitUntil(timeout: 5) { !self.app.buttons["Copy Link"].exists }
    XCTAssertFalse(pop.exists, "Copying never opens the page")
    // A tap still opens it.
    try await openArticle()
  }
}

/// Open Links in Apps with the In-App Browser on. A simulator has no apps to
/// claim a link, so the lab stands one in (`OPENCODE_LAB_UNIVERSAL_LINKS`):
/// `none` takes the fallback to the in-app browser, `all` an app taking it.
/// The hand-off to a real app needs a phone.
@MainActor
final class OpenLinksInAppsLabTests: SessionLabUITestCase {
  private var universalLinks = "none"

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_BROWSER_LOOPBACK"] = "1"
    environment["OPENCODE_LAB_EXPERIMENTS"] = ExperimentalFeatureName.inAppBrowser
    environment["OPENCODE_LAB_UNIVERSAL_LINKS"] = universalLinks
    return environment
  }

  private let articleTitle = "Links that keep the conversation open"
  private var link: XCUIElement { app.links[articleTitle] }
  private var heading: XCUIElement { app.webViews.staticTexts[articleTitle] }
  private var pop: XCUIElement { app.buttons["browser-pop"] }

  private func startLab(_ claims: String, appearance: String = "dark") async throws {
    universalLinks = claims
    try await start(
      mode: "browser", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance)
    )
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(0.5))
  }

  func testWithNoAppATapFallsBackToTheInAppBrowser() async throws {
    try await startLab("none")
    try await markSyncPoint()
    link.tap()
    XCTAssertTrue(heading.waitForExistence(timeout: 10), "No app claimed it, so the page opens in the app")
    try await Task.sleep(for: .seconds(1))
    capture("open-links-fallback")
  }

  func testHoldingALinkOffersTheAppBrowserWhichSkipsTheApp() async throws {
    try await startLab("all")
    // An app claims the link: the tap hands it over and the session stays.
    link.tap()
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(pop.exists, "The app took it, so nothing opens here")
    XCTAssertTrue(link.isHittable)

    try await markSyncPoint()
    link.press(forDuration: 1.2)
    let appBrowser = app.buttons["Open in App Browser"]
    XCTAssertTrue(appBrowser.waitForExistence(timeout: 5), "Holding offers the in-app browser")
    for title in ["Open in Safari", "Open in App", "Copy Link", "Share…"] {
      XCTAssertTrue(app.buttons[title].exists, "\(title) is still offered")
    }
    XCTAssertLessThan(appBrowser.frame.minY, app.buttons["Open in Safari"].frame.minY, "It leads the menu")
    try await Task.sleep(for: .seconds(0.6))
    capture("open-links-menu")
    tap(appBrowser)
    XCTAssertTrue(heading.waitForExistence(timeout: 10), "It opens in the app even though an app claims it")
    try await Task.sleep(for: .seconds(1))
    capture("open-links-app-browser")
  }
}

private enum ExperimentalFeatureName {
  static let inAppBrowser = "in-app-browser"
}
