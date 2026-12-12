import Foundation
import XCTest

/// Opt-in: a message sent into the open session from outside its composer (as
/// the voice agent sends one) shows before, or with, the Working line its run
/// starts. Run `tools/session-review/working-order.drive.ts` in OpenCode Drive
/// behind `drive-home.py --page-delay 4` (a session heavy with screenshots
/// takes seconds to return its newest page on a phone), then set
/// `OPENCODE_WORKING_ORDER=1`.
@MainActor
final class DriveWorkingOrderTests: FixtureUITestCase {
  override var serverURL: String { "http://127.0.0.1:4116" }
  override func reset(mode: String, emitEvent: Bool = true) async throws {}
  override var additionalLaunchArguments: [String] { interfaceStyleArguments("dark") }

  func testOutsideSendShowsBeforeItsWorkingLine() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENCODE_WORKING_ORDER"] == "1", "Requires the Drive working-order demo")
    let row = try await connect(mode: "demo", waitFor: "Blog game")
    tap(row)
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 20))
    let id = try await sessionID(titled: "Blog game")
    try await Task.sleep(for: .seconds(6))

    let token = String(UUID().uuidString.prefix(6))
    let text = "Voice delegation. Instruction is the user's own spoken words since the previous delegation.\n{\n  \"instruction\" : \"improve the desk lockbox \(token) slow 5000\"\n}"
    let message = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'voice-message' AND value CONTAINS %@", token)).firstMatch
    let working = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Working'")).firstMatch
    let sent = Date()
    _ = try await fixture(path: "/api/session/\(id)/prompt", body: ["text": text, "delivery": "steer"])

    var workingAt: TimeInterval?
    var messageAt: TimeInterval?
    var messageAboveWorking = true
    var bothAt: Date?
    // Watch until both show, then a moment more for any move between them.
    while Date().timeIntervalSince(sent) < 9, bothAt.map({ Date().timeIntervalSince($0) < 1.5 }) ?? true {
      let now = Date().timeIntervalSince(sent)
      let workingShows = working.exists, messageShows = message.exists
      if workingAt == nil, workingShows { workingAt = now }
      if messageAt == nil, messageShows { messageAt = now }
      if workingShows, messageShows {
        if bothAt == nil { bothAt = Date() }
        // Top edges: a row easing in reports its full height while clipped.
        if message.frame.minY >= working.frame.minY { messageAboveWorking = false }
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    print("working-order: Working at \(workingAt.map { String(format: "%.2f s", $0) } ?? "never"), message at \(messageAt.map { String(format: "%.2f s", $0) } ?? "never")")
    capture("working-order-after-send")
    // Let the turn play out for the recording.
    try await Task.sleep(for: .seconds(7))
    capture("working-order-reply")

    let shownAt = try XCTUnwrap(messageAt, "The message never showed")
    let runningAt = try XCTUnwrap(workingAt, "Working never showed")
    XCTAssertLessThanOrEqual(shownAt, runningAt + 0.3, "Working ran \(String(format: "%.1f", shownAt - runningAt)) s before its message")
    XCTAssertTrue(messageAboveWorking, "The message sits above the Working line it started")
  }

  private func sessionID(titled title: String) async throws -> String {
    struct Session: Decodable { var id: String; var title: String }
    struct Sessions: Decodable { var data: [Session] }
    let sessions = try JSONDecoder().decode(Sessions.self, from: await fixture(path: "/api/session"))
    return try XCTUnwrap(sessions.data.first { $0.title == title }?.id)
  }
}
