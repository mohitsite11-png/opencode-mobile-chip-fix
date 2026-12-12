import XCTest

@MainActor
final class ImageLinkPreviewLabTests: SessionLabUITestCase {
  private var holdsImageLinks = false

  override func reset(mode: String, emitEvent: Bool = true) async throws {
    try await super.reset(mode: mode, emitEvent: emitEvent)
    if holdsImageLinks {
      _ = try await fixture(path: "/lab/files", body: ["holdImageLinks": true])
    }
  }

  func testLightLargeTextAndKeyboard() async throws {
    try await start(mode: "image-links", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments("light") + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL", "-lab-reduce-motion", "YES"])
    tap(answerField(named: "Message"))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    let image = app.buttons.matching(identifier: "image-link-preview").firstMatch
    for _ in 0..<5 {
      if image.exists && image.isHittable { break }
      transcriptList.swipeDown()
    }
    XCTAssertTrue(image.waitForExistence(timeout: 10))
    XCTAssertTrue(image.label.hasPrefix("Open "))
    capture("image-links-light-large-text")
  }

  /// Both refs use this fixture and test, including the delayed image arrival.
  func testCompareImageLinks() async throws {
    holdsImageLinks = true
    try await start(mode: "image-links", expectsReview: false, sessionTitle: "Session rendering lab",
                    launchArguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(text(containing: "Here’s the screenshot").waitForExistence(timeout: 10))
    let preview = app.buttons.matching(identifier: "image-link-preview").firstMatch
    XCTAssertFalse(preview.exists, "The comparison must begin before image arrival")
    try await markSyncPoint()
    tap(text(containing: "That’s the full set"))
    _ = try await fixture(path: "/lab/files", body: ["holdImageLinks": false])
    XCTAssertTrue(preview.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(2))
    capture("image-links-dark")
    try await markSyncPoint()
    tap(preview)
    XCTAssertTrue(app.descendants(matching: .any)["image-gallery"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2))
    try await markSyncEnd()
  }
}
