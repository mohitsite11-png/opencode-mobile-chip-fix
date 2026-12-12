import Foundation
import XCTest

/// A call starts only from a deliberate tap on the drawer's Call button: the
/// session screen offers none, so a thumb resting on the composer's
/// trailing control, Stop held mid-run, or a palm on the screen's edge and
/// bottom corner start nothing (docs/voice.md, The call composer). Counts
/// the lab's `voice_call_start` marks against `scripts/session-lab.py`.
@MainActor
final class AccidentalCallTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = voiceDemo(super.launchEnvironment)
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    return environment
  }

  private var send: XCUIElement { app.buttons["Send message"] }

  private func startLab() async throws {
    try await start(
      mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark")
    )
    XCTAssertTrue(send.waitForExistence(timeout: 8))
    try await waitUntilStill([send])
  }

  private func callStarts() async throws -> Int {
    let marks = try await fetchLabState()["windowMarks"] as? [[String: Any]] ?? []
    return marks.filter { $0["name"] as? String == "voice_call_start" }.count
  }

  private func assertNoCall(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    try await Task.sleep(for: .seconds(1.5))
    let starts = try await callStarts()
    XCTAssertEqual(starts, 0, "\(what) started a call", file: file, line: line)
    XCTAssertFalse(callOrb.exists, "No call after \(what)", file: file, line: line)
  }

  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
  }

  /// The composer keeps dictation only: nothing on the session screen is a
  /// call button, and a thumb resting where one used to be starts nothing.
  /// The drawer's Call button still does, once.
  func testTheSessionScreenOffersNoCallAndTheDrawerDoes() async throws {
    try await startLab()
    XCTAssertFalse(app.buttons["Start voice call"].exists, "The composer offers no call")
    XCTAssertTrue(app.buttons["Dictate message"].exists, "Dictation stays in the composer")
    send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.2)
    try await assertNoCall("a 1.2 s press on the empty Send")

    startCallFromDrawer(closesDrawer: false)
    var starts = 0
    for _ in 0..<50 where starts == 0 {
      starts = try await callStarts()
      if starts == 0 { try await Task.sleep(for: .milliseconds(100)) }
    }
    XCTAssertEqual(starts, 1, "The drawer's Call button starts the call")
  }

  /// Mid-run, Stop held past a tap (and past the old call hold's 1 s)
  /// neither stops the run nor starts a call; a quick tap still stops.
  func testAHeldStopNeitherStopsNorCalls() async throws {
    try await start(mode: "long", expectsReview: false, sessionTitle: "Session rendering lab", launchArguments: interfaceStyleArguments("dark"))
    XCTAssertTrue(app.staticTexts["Detail 12"].waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 15000])
    let stop = app.buttons["Stop"]
    XCTAssertTrue(stop.waitForExistence(timeout: 5))
    let before = try await fetchLabState()["interrupts"] as? Int ?? -1
    XCTAssertGreaterThanOrEqual(before, 0)
    for held in [0.7, 1.5] {
      stop.press(forDuration: held)
      try await Task.sleep(for: .seconds(1.5))
      let afterHold = try await fetchLabState()["interrupts"] as? Int ?? -1
      XCTAssertEqual(afterHold, before, "A \(held) s press must not stop the run")
      let starts = try await callStarts()
      XCTAssertEqual(starts, 0, "A \(held) s press must not start a call")
      XCTAssertTrue(stop.exists, "The run is still going")
    }
    tap(stop)
    var afterTap = before
    for _ in 0..<50 where afterTap == before {
      try await Task.sleep(for: .milliseconds(100))
      afterTap = try await fetchLabState()["interrupts"] as? Int ?? before
    }
    XCTAssertGreaterThan(afterTap, before, "A tap still stops the run")
  }

  func testTouchesAtTheEdgeAndCornerBesideTheComposerDoNotStartACall() async throws {
    try await startLab()
    let frame = send.frame
    let screen = app.frame
    point(screen.maxX - 3, frame.midY).tap()
    try await assertNoCall("a touch on the trailing edge")
    point(screen.maxX - 4, screen.maxY - 4).tap()
    try await assertNoCall("a touch in the bottom corner")
  }
}
