import XCTest

/// Network faults from `scripts/gauntlet-fixture.py`'s `drop` action: for a few
/// seconds every request loses its connection, and the event stream is cut
/// too unless the drop keeps it. Start the fixture first; Xcode exposes
/// `TEST_RUNNER_GAUNTLET_PORT` here as `GAUNTLET_PORT`.
@MainActor
final class NetworkResilienceTests: GauntletUITestCase {
  override var serverURL: String {
    let environment = ProcessInfo.processInfo.environment
    return "http://127.0.0.1:" + (environment["GAUNTLET_PORT"] ?? environment["TEST_RUNNER_GAUNTLET_PORT"] ?? "4120")
  }

  /// Outside the newest-three prefetch, so opening it reads its transcript.
  private var sessionID: String { gauntletSessionID(4) }
  private let reply = "Done. The composer stays reachable"

  /// The drawer open on a connected app, the session's row at rest.
  private func openDrawerAtRest() async throws -> XCUIElement {
    try await connect(mode: "scenario", waitFor: "Investigate slow startup")
    let row = drawerRow(sessionID)
    XCTAssertTrue(row.waitForExistence(timeout: 10))
    try await waitUntil(timeout: 10) { row.isHittable }
    try await waitUntilStill([row])
    return row
  }

  /// Opens the session during a drop and requires it to load once the link
  /// returns, without ever showing the failure.
  private func openDuringDrop(_ drop: [String: Any]) async throws {
    let row = try await openDrawerAtRest()
    try await act("drop", drop)
    tap(row)
    let loaded = text(containing: reply)
    let failure = text(containing: "Couldn’t Load Session")
    let deadline = Date().addingTimeInterval(20)
    while !loaded.exists {
      XCTAssertFalse(failure.exists, "The read gave up during the drop instead of retrying")
      guard Date() < deadline else { return XCTFail("The session never loaded after the drop") }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  func testSessionOpenedDuringADropLoadsWhenTheLinkReturns() async throws {
    try await openDuringDrop(["ms": 3000])
  }

  /// Nothing reconnects to heal it: only the read's own retry can.
  func testSessionOpenedWhileRequestsFailLoadsWithTheStreamStillUp() async throws {
    try await openDuringDrop(["ms": 2000, "streams": false])
  }

  /// `scripts/lab-compare.sh … --test NetworkResilienceTests/testCompareSessionOpenedWhileRequestsFail
  /// --env GAUNTLET_PORT=<port>`: the same tap, while requests fail for 2 s
  /// with the event stream up, on both builds. Asserts nothing about the
  /// outcome, so both play it through.
  func testCompareSessionOpenedWhileRequestsFail() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    let row = try await openDrawerAtRest()
    try await Task.sleep(for: .seconds(1))
    try await act("drop", ["ms": 2000, "streams": false])
    try await markSyncPoint()
    tap(row)
    try await Task.sleep(for: .seconds(8))
    try await markSyncEnd()
  }

  // MARK: A send through an outage (OC-231)

  private let sent = "Ship it after the outage"

  /// The session open with a message typed, ready to send.
  private func openSessionWithDraft() async throws -> XCUIElement {
    let row = try await openDrawerAtRest()
    tap(row)
    XCTAssertTrue(text(containing: reply).waitForExistence(timeout: 15))
    let message = answerField(named: "Message")
    tap(message)
    message.typeText(sent)
    return app.buttons["Send message"]
  }

  /// Sent while the server is down for longer than a request's 30 s budget,
  /// the message keeps trying and goes once the server is back, without ever
  /// showing Sending… or Couldn’t send.
  private func sendThrough(_ fault: () async throws -> Void, lift: () async throws -> Void, for seconds: TimeInterval) async throws {
    let send = try await openSessionWithDraft()
    try await fault()
    tap(send)
    let failed = text(containing: "Couldn’t send")
    // Optimistic: nothing on screen (or read by VoiceOver) says it's retrying.
    let retrying = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Sending' OR value CONTAINS[c] 'Sending' OR label CONTAINS[c] 'retrying' OR value CONTAINS[c] 'retrying'")).firstMatch
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      XCTAssertFalse(failed.exists, "The send gave up during the outage instead of riding it out")
      XCTAssertFalse(retrying.exists, "A send being retried reads as sent, with no Sending… line")
      try await Task.sleep(for: .milliseconds(250))
    }
    try await lift()
    XCTAssertTrue(text(containing: "Reply to: \(sent)").waitForExistence(timeout: 25), "The send never went once the server was back")
    XCTAssertFalse(failed.exists)
  }

  func testASendDuringALongOutageGoesWhenTheServerReturns() async throws {
    try await sendThrough(
      { try await act("outage", ["enabled": true]) },
      lift: { try await act("outage", ["enabled": false]) },
      for: 40
    )
  }

  /// Connections lost rather than refused: the reconnect wakes the send.
  func testASendDuringALongDropGoesWhenTheLinkReturns() async throws {
    try await sendThrough({ try await act("drop", ["ms": 40_000]) }, lift: {}, for: 40)
  }

  /// `scripts/lab-compare.sh … --test NetworkResilienceTests/testCompareSendDuringAnOutage
  /// --env GAUNTLET_PORT=<port>`: a message sent into a 25 s outage on both
  /// builds. Asserts nothing about the outcome, so both play it through.
  func testCompareSendDuringAnOutage() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    let send = try await openSessionWithDraft()
    try await act("outage", ["enabled": true])
    try await Task.sleep(for: .seconds(1))
    try await markSyncPoint()
    tap(send)
    try await Task.sleep(for: .seconds(25))
    try await act("outage", ["enabled": false])
    try await Task.sleep(for: .seconds(18))
    try await markSyncEnd()
  }
}
