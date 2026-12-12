import Foundation
import XCTest

/// Opt-in drawer journey against a real isolated V2 server: start
/// `tools/session-review/home-demo.drive.ts` in OpenCode Drive, bridge it to
/// port 4116 with `tools/session-review/drive-home.py`, then set
/// `OPENCODE_HOME_DEMO=1` (`TEST_RUNNER_OPENCODE_HOME_DEMO` via xcodebuild).
@MainActor
final class HomeInboxDemoTests: FixtureUITestCase {
  override var serverURL: String { "http://127.0.0.1:4116" }
  override func reset(mode: String, emitEvent: Bool = true) async throws {}

  func testPinnedRecentJourney() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENCODE_HOME_DEMO"] == "1", "Requires an isolated OpenCode Drive home demo")
    let startup = try await connect(mode: "demo", waitFor: "Investigate slow startup")
    XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 10))
    capture("drawer-01-recents")

    startup.press(forDuration: 0.8)
    tap(app.buttons["Pin"])
    try await waitUntil { (startup.value as? String)?.contains("Pinned") == true }
    XCTAssertTrue(app.staticTexts["Pinned"].exists)
    capture("drawer-02-pinned")

    let id = try await driveSessionID(titled: "Investigate slow startup")
    // A real server prompt reaches Drive's simulated model. No store injection.
    _ = try await fixture(path: "/api/session/\(id)/prompt", body: ["text": "Check startup performance"])
    try await waitUntil(timeout: 20) { (startup.value as? String)?.contains("Needs your input") == true }
    XCTAssertEqual(app.buttons.matching(identifier: "drawer-session-row-\(id)").count, 1)
    XCTAssertTrue((startup.value as? String)?.contains("Pinned") == true)
    XCTAssertTrue(app.staticTexts["Pinned"].exists, "Attention does not remove a chat from its explicit pin position")
    capture("drawer-03-pinned-attention")

    tap(startup)
    try await waitForRequestDock(timeout: 15)
    XCTAssertTrue(app.staticTexts["Can I run the startup profiler?"].waitForExistence(timeout: 10))
    capture("home-04-answer")
    tap(button("Go ahead"))
    tap(button("request-send"))
    try await waitUntil(timeout: 15) { !self.requestDock.exists }
    // The session screen has no navigation bar; the drawer carries status.
    tap(app.buttons["Open sessions"])
    let row = drawerRow(id)
    XCTAssertTrue(row.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 15) { (row.value as? String)?.contains("Needs your input") == false }
    XCTAssertTrue((row.value as? String)?.contains("Pinned") == true)
    capture("drawer-05-returned-to-pinned")

    row.press(forDuration: 0.8)
    tap(app.buttons["Unpin"])
    try await waitUntil { (row.value as? String)?.contains("Pinned") == false }
    capture("drawer-06-unpinned")
    tap(button("Settings"))
    XCTAssertTrue(app.descendants(matching: .any)["connection-card"].waitForExistence(timeout: 5))
    tap(settingsBackButton)
  }
}

/// Opt-in: run `tools/session-review/table-stream.drive.ts` behind
/// `drive-home.py` on port 4116, then set `OPENCODE_TABLE_DEMO=1`.
@MainActor
final class DriveTableStreamTests: FixtureUITestCase {
  override var serverURL: String {
    ProcessInfo.processInfo.environment["OPENCODE_TABLE_DEMO_URL"] ?? "http://127.0.0.1:4116"
  }
  override func reset(mode: String, emitEvent: Bool = true) async throws {}

  func testRealServerTableRendersBeforeTheTurnEnds() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENCODE_TABLE_DEMO"] == "1", "Requires the Drive table-stream demo")
    let row = try await connect(mode: "demo", waitFor: "Streaming table")
    tap(row)

    let id = try await driveSessionID(titled: "Streaming table")
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 15))

    // The Drive model echoes this token, so rows from earlier turns (or
    // recycled offscreen cells) can never satisfy these checks.
    let token = String(UUID().uuidString.prefix(6))
    let firstCell = text(containing: "Alpha-\(token)"), lastCell = text(containing: "Delta-\(token)")
    let note = text(containing: "Mid-turn note \(token)"), closing = text(containing: "Closing line \(token)")
    _ = try await fixture(path: "/api/session/\(id)/prompt", body: ["text": "Stream a table \(token)"])

    try await waitUntil(timeout: 20) { firstCell.exists }
    XCTAssertFalse(closing.exists, "The first table row must render before the turn finishes")
    capture("drive-table-first-row")
    try await waitUntilAboveComposer(lastCell)
    XCTAssertFalse(closing.exists, "The whole table must render during the held turn")
    XCTAssertGreaterThan(try app.inkFraction(in: lastCell.frame), 0.03, "The streamed row must be painted")
    capture("drive-table-before-end")

    try await waitUntilAboveComposer(note)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertFalse(closing.exists, "The note must arrive during the held turn")
    let noteInk = try app.inkFraction(in: note.frame)
    capture("drive-table-mid-turn-note")
    XCTAssertGreaterThan(noteInk, 0.03, "Mid-turn paragraph after a table at \(note.frame) is not painted")

    // The closing line lands in the same update that ends the run and
    // removes Working…; that combination used to leave it unpainted.
    try await waitUntilAboveComposer(closing)
    try await Task.sleep(for: .milliseconds(500))
    let ink = try app.inkFraction(in: closing.frame)
    capture("drive-table-complete")
    XCTAssertGreaterThan(ink, 0.03, "Closing text at \(closing.frame) is in accessibility but not painted")
  }
}

private extension FixtureUITestCase {
  /// The real Drive server's ID for the session with `title`.
  func driveSessionID(titled title: String) async throws -> String {
    struct Session: Decodable { var id: String; var title: String }
    struct Sessions: Decodable { var data: [Session] }
    let sessions = try JSONDecoder().decode(Sessions.self, from: await fixture(path: "/api/session"))
    return try XCTUnwrap(sessions.data.first { $0.title == title }?.id)
  }
}
