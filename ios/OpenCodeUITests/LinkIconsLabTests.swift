import Foundation
import XCTest

/// Link Icons (Experimental, OC-348) on the `link-icons` checkpoint: Kit's
/// reply with a bare device-login URL, then a link with text, several links
/// in one paragraph, a GitHub PR, a private host and a long query string.
/// `-lab-link-previews` serves the fixture icons after a delay.
@MainActor
final class LinkIconsLabTests: SessionLabUITestCase {
  private func open(style: String, appearance: String = "dark", arguments: [String] = []) async throws {
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "link-icons")
    launch(arguments: interfaceStyleArguments(appearance) + ["-lab-link-previews", "-lab-link-icons", style] + arguments)
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    let title = app.buttons["session-title"]
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
  }

  private func paragraph(containing fragment: String) -> XCUIElement {
    app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
  }

  /// The icon slot is there from the first frame, so the icon arriving
  /// (held back 1.5 s) moves nothing, and the address reads whole at both
  /// default and large Dynamic Type sizes.
  func testAnArrivingIconMovesNoText() async throws {
    try await open(style: "address", arguments: ["-lab-link-preview-delay", "1500"])
    let mix = paragraph(containing: "example.com/status")
    let issue = paragraph(containing: "DGN-115")
    XCTAssertTrue(mix.waitForExistence(timeout: 15))
    XCTAssertTrue(issue.waitForExistence(timeout: 5))
    try await waitUntilStill([mix, issue])
    let beforeMix = mix.frame
    let beforeIssue = issue.frame
    try await Task.sleep(for: .seconds(2.5))
    XCTAssertEqual(mix.frame, beforeMix, "An arriving icon never moves the text")
    XCTAssertEqual(issue.frame, beforeIssue, "An arriving Linear icon never moves its list row")
    let defaultShot = XCTAttachment(screenshot: app.screenshot())
    defaultShot.name = "list-default-dark"
    defaultShot.lifetime = .keepAlways
    add(defaultShot)
    if let directory = ProcessInfo.processInfo.environment["LINK_ICON_STILLS"] {
      try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
      try app.screenshot().pngRepresentation.write(
        to: URL(fileURLWithPath: directory).appending(path: "list-default-dark.png")
      )
    }
    app.swipeDown(velocity: .slow)
    let login = paragraph(containing: "vercel.com/oauth/device?user_code=SPTL-FFCD")
    XCTAssertTrue(login.waitForExistence(timeout: 5), "A clean address keeps its code")
    XCTAssertFalse(login.label.contains("https://"))

    try await open(
      style: "address",
      arguments: [
        "-lab-link-preview-delay", "1500",
        "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL",
      ]
    )
    let largeIssue = paragraph(containing: "DGN-115")
    XCTAssertTrue(largeIssue.waitForExistence(timeout: 15))
    try await waitUntilStill([largeIssue])
    let beforeLargeIssue = largeIssue.frame
    try await Task.sleep(for: .seconds(2.5))
    XCTAssertEqual(largeIssue.frame, beforeLargeIssue, "An arriving icon at large Dynamic Type never moves its row")
    let largeShot = XCTAttachment(screenshot: app.screenshot())
    largeShot.name = "list-large-dark"
    largeShot.lifetime = .keepAlways
    add(largeShot)
    if let directory = ProcessInfo.processInfo.environment["LINK_ICON_STILLS"] {
      try app.screenshot().pngRepresentation.write(
        to: URL(fileURLWithPath: directory).appending(path: "list-large-dark.png")
      )
    }
    app.terminate()
  }

  /// Stills of each option, light and dark, for the decision:
  ///
  ///     TEST_RUNNER_LINK_ICON_STILLS=<dir> … -only-testing:OpenCodeUITests/LinkIconsLabTests/testStills
  func testStills() async throws {
    guard let directory = ProcessInfo.processInfo.environment["LINK_ICON_STILLS"] else {
      throw XCTSkip("Captures for the Link Icons decision")
    }
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    func save(_ name: String) throws {
      try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: directory).appending(path: "\(name).png"))
    }
    for appearance in ["dark", "light"] {
      for (index, style) in ["today", "icon", "chip", "address"].enumerated() {
        try await open(style: style, appearance: appearance)
        let mix = paragraph(containing: "example.com")
        XCTAssertTrue(mix.waitForExistence(timeout: 15))
        try await Task.sleep(for: .seconds(2))
        // The login reply and the mix's first paragraphs, under the header.
        app.swipeDown(velocity: .slow)
        try await Task.sleep(for: .seconds(1.5))
        try save("\(index + 1)-\(style)-\(appearance)")
        if appearance == "dark", style != "today" {
          // Holding the login link: its full address and the link menu.
          let login = paragraph(containing: "vercel.com/oauth")
          if login.exists {
            let frame = login.frame
            app.coordinate(withNormalizedOffset: .zero)
              .withOffset(CGVector(dx: frame.minX + 60, dy: frame.minY + frame.height * 0.55))
              .press(forDuration: 1.0)
            try await Task.sleep(for: .seconds(1.2))
            try save("\(index + 1)-\(style)-\(appearance)-hold")
          }
        }
      }
    }
    app.terminate()
  }

  /// `scripts/lab-compare.sh … --test LinkIconsLabTests/testCompareLinkIcons
  /// --env OPENCODE_LAB_LINK_ICONS=address`: the same fixture and navigation on
  /// both builds while the login reply streams in again, then a scroll.
  func testCompareLinkIcons() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    continueAfterFailure = false
    app.terminate()
    try await reset(mode: "link-icons")
    launch(arguments: ["-lab-link-previews"])
    XCTAssertTrue(button("Open sessions").waitForExistence(timeout: 20))
    let title = app.buttons["session-title"]
    if !(title.waitForExistence(timeout: 3) && title.label.hasPrefix("Session rendering lab")) {
      try await openDrawer()
      tap(drawerRow("ses_approval_root"))
    }
    XCTAssertTrue(paragraph(containing: "example.com").waitForExistence(timeout: 15))
    XCTAssertTrue(paragraph(containing: "DGN-115").waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(2))
    let defaultAttachment = XCTAttachment(screenshot: app.screenshot())
    defaultAttachment.name = "compare-default"
    defaultAttachment.lifetime = .keepAlways
    add(defaultAttachment)
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint()
    app.swipeDown(velocity: .slow)
    try await Task.sleep(for: .seconds(2))
    try await markSyncPoint()
    app.swipeUp(velocity: .slow)
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncPoint(.now)
    _ = try await fixture(path: "/lab/table-stream", body: [
      "intervalMs": 250,
      "text": "Run `vercel login` again, then open https://vercel.com/oauth/device?user_code=QWRT-PLMN and confirm the code. The [CLI docs](https://vercel.com/docs/cli/login) explain the rest.",
    ])
    try await Task.sleep(for: .seconds(4))
    try await markSyncEnd()
    try await Task.sleep(for: .seconds(1))
    try await open(
      style: "address",
      arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
    )
    XCTAssertTrue(paragraph(containing: "DGN-115").waitForExistence(timeout: 15))
    try await Task.sleep(for: .seconds(2))
    let largeAttachment = XCTAttachment(screenshot: app.screenshot())
    largeAttachment.name = "compare-large"
    largeAttachment.lifetime = .keepAlways
    add(largeAttachment)
    app.terminate()
  }
}
