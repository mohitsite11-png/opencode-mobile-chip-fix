import XCTest

/// A model picked and then a thinking level picked between sends, as the
/// desktop app shows them: a quiet rule above each send that applied one.
/// `scripts/lab-compare.sh --test ModelSwitchLabTests/testModelAndThinkingSwitchesShowInTheTranscript`
/// records it on both builds; the rows' assertions hold only outside it.
@MainActor
final class ModelSwitchLabTests: SessionLabUITestCase {
  /// An empty Home cache, so the session opens on the model the lab has now
  /// rather than one a previous run left in the cached session list.
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_CACHED_HOME_SNAPSHOT"] = #"{"serverID":"lab","snapshot":{"projects":[],"sessions":[],"activeSessionIDs":[]}}"#
    return environment
  }

  private func switchRow(_ label: String) -> XCUIElement {
    app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier == 'transcript-model-switch' AND label == %@", label)).firstMatch
  }

  /// Both builds mark the same moments whichever branch they take, so
  /// lab-compare pairs every segment: `.now` stands in for a skipped tap,
  /// held apart from the next mark so their flashes don't merge.
  private func openModelPicker(_ message: XCUIElement) async throws {
    // The model button belongs to the expanded composer.
    let collapsed = !app.buttons["Choose model"].exists
    try await markSyncPoint(collapsed ? .nextTouch : .now)
    if collapsed { tap(message) } else { try await Task.sleep(for: .milliseconds(600)) }
    let choose = app.buttons["Choose model"]
    XCTAssertTrue(choose.waitForExistence(timeout: 5))
    try await waitUntilStill([choose])
    try await markSyncPoint()
    tap(choose)
    try await waitUntil(timeout: 5) {
      self.app.navigationBars["Model"].exists || self.app.descendants(matching: .any)["model-list"].exists
    }
    try await Task.sleep(for: .milliseconds(800))
  }

  private func send(_ text: String, _ message: XCUIElement) async throws {
    XCTAssertTrue(message.waitForExistence(timeout: 5))
    try await waitUntilStill([message])
    let keyboardDown = !app.keyboards.firstMatch.exists
    try await markSyncPoint(keyboardDown ? .nextTouch : .now)
    if keyboardDown { tap(message) } else { try await Task.sleep(for: .milliseconds(600)) }
    message.typeText(text)
    let send = button("Send message")
    try await waitUntilStill([send])
    // Flashed just before the touch: a send keeps the main thread busy long
    // enough that a touch's flash can be drawn twice.
    try await markSyncPoint(.now)
    try await Task.sleep(for: .milliseconds(300))
    tap(send)
  }

  private func waitForReply(_ final: String) async throws {
    XCTAssertTrue(text(containing: final).waitForExistence(timeout: 30), "The reply finished")
    // The run's settlement read lands before the next send goes out idle.
    try await Task.sleep(for: .seconds(2))
  }

  private func assertRow(_ label: String, above bubble: String) async throws {
    let row = switchRow(label)
    let message = app.staticTexts[bubble]
    XCTAssertTrue(row.waitForExistence(timeout: 8), "“\(label)” shows once the send applies it")
    try await waitUntilStill([row, message])
    XCTAssertLessThan(row.frame.maxY, message.frame.minY, "The rule sits above the message it applied to")
    let copies = app.buttons.matching(identifier: "reply-copy").allElementsBoundByIndex.map(\.frame)
    XCTAssertTrue(
      copies.contains { $0.maxY <= row.frame.minY && row.frame.minY - $0.maxY < 60 },
      "The reply before keeps its copy button above the rule"
    )
    XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.004, "“\(label)” paints")
  }

  func testModelAndThinkingSwitchesShowInTheTranscript() async throws {
    // `TEST_RUNNER_MODEL_SWITCH_APPEARANCE=light` runs it in light.
    let appearance = LabCompare.isRecording ? nil : ProcessInfo.processInfo.environment["MODEL_SWITCH_APPEARANCE"] ?? "dark"
    do {
      try await start(
        mode: "markdown", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: appearance.map(interfaceStyleArguments) ?? []
      )
      // Long enough to see each rule land above its message before the reply.
      _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 4000])
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      try await Task.sleep(for: .seconds(1))

      // Another model.
      try await openModelPicker(message)
      let row = app.buttons["model-row-fixture/fixture-pro"]
      let pro = row.exists ? row : app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fixture Pro'")).firstMatch
      XCTAssertTrue(pro.waitForExistence(timeout: 5))
      try await markSyncPoint()
      tap(pro)
      try await Task.sleep(for: .seconds(1))
      try await send("Use the bigger model", message)
      if !LabCompare.isRecording { try await assertRow("Switched to Fixture Pro", above: "Use the bigger model") }
      try await Task.sleep(for: .seconds(1.5))
      try await waitForReply("Final streamed message")

      // The same model, thinking harder: the level on Fixture Pro's row in
      // One Picker, then the row itself closes the list.
      let collapsed = !app.buttons["Choose model"].exists
      try await markSyncPoint(collapsed ? .nextTouch : .now)
      if collapsed { tap(message) } else { try await Task.sleep(for: .milliseconds(600)) }
      let choose = app.buttons["Choose model"]
      XCTAssertTrue(choose.waitForExistence(timeout: 5))
      try await waitUntilStill([choose])
      try await markSyncPoint()
      tap(choose)
      let level = app.buttons["model-row-level-fixture/fixture-pro"]
      XCTAssertTrue(level.waitForExistence(timeout: 5))
      try await waitUntilStill([level])
      tap(level)
      let high = app.buttons["model-stack-level-high"]
      XCTAssertTrue(high.waitForExistence(timeout: 5))
      try await markSyncPoint()
      tap(high)
      try await waitUntil(timeout: 5) { (level.value as? String) == "High" }
      try await Task.sleep(for: .milliseconds(800))
      try await markSyncPoint()
      tap(app.buttons["model-row-fixture/fixture-pro"])
      try await waitUntil(timeout: 5) { !self.app.descendants(matching: .any)["model-list"].exists }
      try await Task.sleep(for: .seconds(1))
      try await send("Now think harder", message)
      if !LabCompare.isRecording {
        try await assertRow("Switched to Fixture Pro, High thinking", above: "Now think harder")
        capture("model-switch-\(appearance ?? "dark")")
      }
      try await Task.sleep(for: .seconds(1.5))
      try await waitForReply("Final streamed message 2")

      let data = try await fixture(path: "/lab/state")
      let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual((state["modelSwitches"] as? [Any])?.count, 2, "Each send applied its pick once")
      try await markSyncEnd()
    }
  }
}
