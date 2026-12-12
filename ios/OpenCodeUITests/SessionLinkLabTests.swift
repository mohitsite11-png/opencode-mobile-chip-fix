// test-tier: lab
import Foundation
import XCTest

extension LabCompareTests {
  /// OC-536: a reply naming sessions by ID. Once their titles show, tap the
  /// OPENCODE link, which opens that session.
  func testSessionLinks() async throws {
    try await start(
      mode: "session-links", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(LabCompare.appearance ?? "dark")
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await markSyncPoint(.now)
    try await Task.sleep(for: .seconds(2.0))
    // The before build has no such link: it taps the same reply's text, so
    // both sides touch (and mark) at once.
    let link = app.links.matching(NSPredicate(format: "label CONTAINS 'OPENCODE'")).firstMatch
    if link.exists {
      link.tap()
    } else {
      app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'owns the client'")).firstMatch.tap()
    }
    try await Task.sleep(for: .seconds(2.4))
    try await markSyncEnd()
  }
}

/// OC-536's chip looks, run on their own (lab-compare only records).
@MainActor
final class SessionLinkChipLabTests: SessionLabUITestCase {
  /// OC-536's chip corner radii (pt at body size) on the same reply in dark
  /// and light, for the decision's stills. `TEST_RUNNER_SESSION_CHIP_STILLS=<dir>`
  /// also writes them there as `chips-<appearance>-<option>.png`.
  func testSessionLinkChipStills() async throws {
    let directory = ProcessInfo.processInfo.environment["SESSION_CHIP_STILLS"]
    if let directory { try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true) }
    for appearance in ["dark", "light"] {
      for (option, radius) in ["3", "4.5", "6"].enumerated() {
        let style = option + 1
        app.terminate()
        try await start(
          mode: "session-links", expectsReview: false, sessionTitle: "Session rendering lab",
          launchArguments: interfaceStyleArguments(appearance) + ["-lab-session-chip-radius", radius]
        )
        XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
        let resolved = app.links.matching(NSPredicate(format: "label CONTAINS 'OPENCODE'")).firstMatch
        XCTAssertTrue(resolved.waitForExistence(timeout: 10), "The titles resolved")
        try await Task.sleep(for: .seconds(1.5))
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "chips-\(appearance)-\(style)"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory {
          try shot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appending(path: "chips-\(appearance)-\(style).png"))
        }
      }
    }
    app.terminate()
  }
}
