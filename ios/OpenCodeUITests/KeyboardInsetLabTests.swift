import XCTest

/// The keyboard is the transcript's content inset, never its height: the
/// list keeps its frame, and the content moves with the keyboard in the
/// keyboard's own animation, at the end or browsing just above it.
@MainActor
final class KeyboardInsetLabTests: SessionLabUITestCase {
  private var reducedMotion = false
  private var backgroundHistory = false

  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    // Build 616's report ran these.
    environment["OPENCODE_LAB_DICTATION"] = "1"
    environment["OPENCODE_LAB_DICTATION_SENTENCES"] = "200"
    if backgroundHistory {
      environment["OPENCODE_LAB_EXPERIMENTS"] = "in-app-browser,background-call-intent"
    }
    return environment
  }

  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }

  private func startLong(extraArguments: [String] = [], appearance: String? = nil) async throws {
    try await start(
      mode: "long", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance ?? ProcessInfo.processInfo.environment["KEYBOARD_APPEARANCE"] ?? "dark")
        // These cover the list that grows above the keyboard and hands it to
        // Search Models (the Today preset); the sheet's are ModelPickerLabTests.
        + ["-lab-scroll-trace"] + (reducedMotion ? ["-lab-reduce-motion", "YES"] : []) + extraArguments
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1))
    let latest = button("Scroll to latest")
    if latest.exists { tap(latest) }
    let last = app.staticTexts["Detail 12"]
    try await waitUntil(timeout: 8) { last.exists && last.isHittable && !latest.exists }
    try await Task.sleep(for: .seconds(1))
  }

  /// The list's frame on screen.
  private var listFrame: CGRect { transcriptList.frame }

  /// OC-310: the floating menu must not blur an empty field, collapse its
  /// controls, or take the keyboard. This also paces the before/after proof.
  func testAttachmentMenuKeepsTheKeyboardAndControlsInPlace() async throws {
    try await startLong()
    let field = answerField(named: "Message")
    tap(field)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    let plus = app.descendants(matching: .any)["attachment-menu-button"]
    let model = app.buttons["composer-model"]
    try await waitUntilStill([composer, plus, model])
    let frames = [composer.frame, plus.frame, model.frame, app.keyboards.firstMatch.frame]
    try await markSyncPoint()
    tap(plus)
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    capture("attachment-keyboard-menu")
    if !LabCompare.isRecording {
      XCTAssertTrue(app.keyboards.firstMatch.exists, "Opening + keeps the keyboard")
      for (element, frame) in zip([composer, plus, model, app.keyboards.firstMatch], frames) {
        assertSameFrame(element.frame, frame, "Opening + holds every control in place")
      }
    }
    try await markSyncPoint()
    tap(app.buttons["Photos"])
    XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 8))
    try await Task.sleep(for: .seconds(1))
    capture("attachment-keyboard-photos")
    if !LabCompare.isRecording {
      XCTAssertFalse(app.keyboards.firstMatch.exists, "Choosing Photos makes room for the grid")
      XCTAssertEqual(composer.frame.height, frames[0].height, accuracy: 1, "The photo grid keeps the expanded controls")
      XCTAssertTrue(plus.isHittable, "Close stays reachable")
    }
    try await markSyncPoint()
    tap(app.buttons["Back"])
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    try await markSyncPoint()
    tap(plus)
    try await Task.sleep(for: .milliseconds(700))
    if !LabCompare.isRecording {
      XCTAssertTrue(app.keyboards.firstMatch.exists)
      assertSameFrame(composer.frame, frames[0], "Closing leaves the composer in place")
    }
    try await markSyncEnd()
  }

  func testNewModelPickerKeyboardMotion() async throws {
    try await modelPickerKeyboardMotion()
  }

  func testNewModelPickerKeyboardWithReduceMotion() async throws {
    reducedMotion = true
    try await modelPickerKeyboardMotion()
  }

  private func modelPickerKeyboardMotion() async throws {
    try await startLong(extraArguments: ["-lab-header-blur-probe"])
    let field = answerField(named: "Message")
    tap(field)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    let model = app.buttons["composer-model"]
    try await waitUntilStill([composer, model])
    try await markSyncPoint()
    tap(model)
    try await Task.sleep(for: .seconds(1.2))
    capture("new-model-keyboard-open")
    XCTAssertTrue(app.descendants(matching: .any)["model-list"].exists)
    if !LabCompare.isRecording {
      XCTAssertTrue(app.keyboards.firstMatch.exists, "Search Models has the keyboard")
      // Reduce Motion changes the composer's height at once, as the
      // existing keyboard test does; only the system keyboard animates.
      if !reducedMotion {
        XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1, "The picker keeps the transcript on the keyboard's spring")
      }
      try assertTopEdgeIntact()
    }
    try await markSyncPoint()
    tap(app.buttons["model-row-fixture/fixture-model"])
    try await Task.sleep(for: .seconds(1.2))
    capture("new-model-keyboard-closed")
    try await markSyncEnd()
  }

  private func assertSameFrame(_ a: CGRect, _ b: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.origin.x, b.origin.x, accuracy: 0.01, message, file: file, line: line)
    XCTAssertEqual(a.origin.y, b.origin.y, accuracy: 0.01, message, file: file, line: line)
    XCTAssertEqual(a.size.width, b.size.width, accuracy: 0.01, message, file: file, line: line)
    XCTAssertEqual(a.size.height, b.size.height, accuracy: 0.01, message, file: file, line: line)
  }

  /// From `text`'s bottom to the composer's top.
  private func distanceToComposer(_ text: XCUIElement) -> CGFloat { composer.frame.minY - text.frame.maxY }

  /// From the last row's bottom to the composer's top.
  private func gapAboveComposer() -> CGFloat {
    let top = composer.frame.minY
    let last = transcriptList.cells.allElementsBoundByIndex.map(\.frame)
      .filter { $0.height > 0 && $0.minY < top }.map(\.maxY).max() ?? 0
    return top - last
  }

  /// A short drag in the middle of the list: the first drag with the keyboard
  /// up puts it away. Toward the end, so it only pulls past the end (or
  /// toward it) and springs back, rather than flinging the reader away.
  private func dragToDismiss() {
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -60)), withVelocity: .slow, thenHoldForDuration: 0.3)
  }

  /// Swipes down on the composer using window coordinates resolved before the
  /// gesture starts, so XCTest does not query accessibility while the keyboard moves.
  private func swipeDownComposer() {
    let rect = composer.frame
    let root = app.coordinate(withNormalizedOffset: .zero)
    let start = root.withOffset(CGVector(dx: rect.midX, dy: rect.minY + 24))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 80)), withVelocity: .fast, thenHoldForDuration: 0)
  }

  private func swipeUpComposer(velocity: XCUIGestureVelocity = .fast) {
    let rect = composer.frame
    let root = app.coordinate(withNormalizedOffset: .zero)
    let start = root.withOffset(CGVector(dx: rect.midX, dy: rect.midY))
    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: velocity == .fast ? -60 : -120)), withVelocity: velocity, thenHoldForDuration: 0)
  }

  private func traceMetric(_ key: String) -> Double? {
    let value = transcriptList.value as? String ?? ""
    guard let range = value.range(of: "\(key) ") else { return nil }
    return Double(value[range.upperBound...].prefix { $0 == "." || $0 == "-" || $0.isNumber })
  }

  private func keyboardDrift() -> Double? { traceMetric("kbd") }

  /// OC-310: opening a floating attachment menu keeps the keyboard and the
  /// empty composer's control frames. The model picker then makes a complete
  /// round trip, including taking the keyboard in Search Models.
  func testKeyboardMenuRoundTrips() async throws {
    try await startLong()
    let field = answerField(named: "Message")
    let plus = app.descendants(matching: .any)["attachment-menu-button"]
    let model = app.buttons["composer-model"]
    field.tap()
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer, plus, model])
    let original = composer.frame
    let plusFrame = plus.frame
    let modelFrame = model.frame
    try await markSyncPoint()
    tap(plus)
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(700))
    capture("keyboard-menu-open")
    if !LabCompare.isRecording {
      XCTAssertTrue(app.keyboards.firstMatch.exists, "The floating menu keeps the keyboard")
      XCTAssertEqual(composer.frame, original, "An empty composer must not fold under its menu")
      XCTAssertEqual(plus.frame, plusFrame, "The close button stays under the finger")
      XCTAssertEqual(model.frame, modelFrame, "The model control stays in place")
    }
    try await markSyncPoint()
    tap(plus)
    try await waitUntil(timeout: 5) { !self.app.buttons["Photos"].exists }
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await waitUntilStill([composer, model])

    try await markSyncPoint()
    tap(model)
    let search = app.textFields["model-search"]
    XCTAssertTrue(search.waitForExistence(timeout: 2))
    try await Task.sleep(for: .milliseconds(800))
    capture("keyboard-model-open")
    if !LabCompare.isRecording { XCTAssertTrue(app.keyboards.firstMatch.exists, "Search Models has the keyboard") }
    try await markSyncPoint()
    tap(search)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    search.typeText("Fixture")
    try await Task.sleep(for: .milliseconds(500))
    try await markSyncPoint()
    tap(app.buttons["model-row-fixture/fixture-model"])
    try await Task.sleep(for: .seconds(1))
    capture("keyboard-model-closed")
    if !LabCompare.isRecording {
      XCTAssertTrue(app.keyboards.firstMatch.exists, "Closing returns to the field that had focus")
      XCTAssertEqual(composer.frame.maxY, original.maxY, accuracy: 1)
      XCTAssertEqual(composer.frame.height, original.height, accuracy: 1)
    }
    try await markSyncEnd()
  }

  /// The header's blur as drawn at rest: UIKit's soft pocket on iOS 27, our
  /// own variable blur (`SessionHeaderAppBlur`) on iOS 26.
  private func assertHeaderBlurDrawn(_ probe: String, file: StaticString = #filePath, line: UInt = #line) throws {
    if probe.contains("path=system") {
      XCTAssertTrue(probe.contains("path=system(pocket=52)"), probe, file: file, line: line)
      XCTAssertTrue(probe.contains("edge=shown") && probe.contains("style=soft"), probe, file: file, line: line)
      XCTAssertTrue(probe.contains("backdrop(y=0.0,") && probe.contains("pocket(y=0.0,"), probe, file: file, line: line)
      XCTAssertTrue(probe.contains("a=1.00,hidden=0)"), probe, file: file, line: line)
    } else {
      XCTAssertTrue(probe.contains("path=app("), probe, file: file, line: line)
      XCTAssertTrue(probe.contains("view(hidden=0,window=1,"), probe, file: file, line: line)
      XCTAssertTrue(probe.contains("ours=1"), probe, file: file, line: line)
    }
  }

  /// OC-288, Kit's repro: following at the very end, raising and lowering
  /// the keyboard again and again must never drop the header's blur for a
  /// frame (it vanished as the keyboard rose and came back after). Every
  /// frame is sampled (`-lab-scroll-trace`), in dark and in light.
  func testHeaderBlurHoldsAtTheEndThroughRepeatedKeyboards() async throws {
    // Recorded by lab-compare, one appearance (its own), each rise a sync point.
    let recording = LabCompare.isRecording
    for appearance in recording ? [nil] : ["dark", "light"] as [String?] {
      try await startLong(extraArguments: ["-lab-header-blur-probe"], appearance: appearance)
      let probe = app.descendants(matching: .any)["header-blur-probe"]
      if !recording {
        XCTAssertTrue(probe.waitForExistence(timeout: 3))
        try assertHeaderBlurDrawn(probe.value as? String ?? "")
      }
      let field = answerField(named: "Message")
      for cycle in 0..<4 {
        if recording { try await markSyncPoint() }
        field.tap()
        try await Task.sleep(for: .seconds(1.2))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "cycle \(cycle): keyboard up")
        XCTAssertFalse(button("Scroll to latest").exists, "cycle \(cycle): still at the end")
        if !recording { try assertTopEdgeIntact() }
        if recording { try await markSyncPoint() }
        swipeDownComposer()
        try await Task.sleep(for: .seconds(1.2))
        XCTAssertFalse(app.keyboards.firstMatch.exists, "cycle \(cycle): keyboard down")
        if !recording { try assertTopEdgeIntact() }
      }
      if recording {
        try await markSyncEnd()
      } else {
        try assertHeaderBlurDrawn(probe.value as? String ?? "")
        app.terminate()
      }
    }
  }

  private func assertTopEdgeIntact(file: StaticString = #filePath, line: UInt = #line) throws {
    let trace = transcriptList.value as? String ?? ""
    XCTAssertEqual(try XCTUnwrap(traceMetric("topEdgeDrops"), "Missing topEdgeDrops in \(trace)", file: file, line: line), 0, "The top edge pocket must never drop a frame (\(trace))", file: file, line: line)
    XCTAssertLessThanOrEqual(try XCTUnwrap(traceMetric("topEdgeShift"), "Missing topEdgeShift in \(trace)", file: file, line: line), 0.5, "The top edge pocket stays pinned at y=0 (\(trace))", file: file, line: line)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(traceMetric("topEdgeAlpha"), "Missing topEdgeAlpha in \(trace)", file: file, line: line), 0.99, "The top edge pocket stays opaque (\(trace))", file: file, line: line)
    XCTAssertGreaterThan(try XCTUnwrap(traceMetric("topEdgeFrames"), "Missing topEdgeFrames in \(trace)", file: file, line: line), 0, "Top edge frames were sampled", file: file, line: line)
  }

  /// At the end: focusing the field carries the end up with the composer,
  /// and putting the keyboard away brings it back down, with no gap left.
  func testTheEndRidesTheKeyboardUpAndDown() async throws {
    try await startLong()
    let last = app.staticTexts["Detail 12"]
    let frameBefore = listFrame
    let restingDistance = distanceToComposer(last)

    try await markSyncPoint()
    answerField(named: "Message").tap()
    // Quiet while it moves: accessibility queries stall the main thread.
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list")
      XCTAssertFalse(button("Scroll to latest").exists, "Still following with the keyboard up")
      XCTAssertEqual(distanceToComposer(last), restingDistance, accuracy: 1, "The end rides up on the composer")
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0, "Content and composer move in lock-step on every frame")
      try assertTopEdgeIntact()
      NSLog("[KeyboardStats] end-up: %@", transcriptList.value as? String ?? "")
    }
    capture("keyboard-inset-end-up")

    try await markSyncPoint()
    // Swipe down on the composer itself: the keyboard falls without a list
    // drag, so `kbd` measures presentation-layer lock-step on the way down too.
    swipeDownComposer()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      NSLog("[KeyboardStats] end-down-swipe: %@", transcriptList.value as? String ?? "")
      assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list")
      XCTAssertFalse(button("Scroll to latest").exists, "Still following once the keyboard is down")
      XCTAssertEqual(distanceToComposer(last), restingDistance, accuracy: 1, "The end comes back down with the composer")
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0, "Content and composer move in lock-step on the way down too")
      try assertTopEdgeIntact()
    }

    answerField(named: "Message").tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertTrue(app.keyboards.firstMatch.exists)

    dragToDismiss()
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list")
      XCTAssertFalse(button("Scroll to latest").exists, "Still following once the keyboard is down")
      XCTAssertEqual(distanceToComposer(last), restingDistance, accuracy: 1, "The end comes back down with the composer")
      try assertTopEdgeIntact()
      NSLog("[KeyboardStats] end-down-drag: %@", transcriptList.value as? String ?? "")
    }
    capture("keyboard-inset-end-down")
    try await markSyncEnd()
  }

  /// Browsing just above the end: the keyboard rising moves what's on screen
  /// up by exactly the composer's travel, so nothing slides under it. A drag
  /// that puts it away holds what's under the finger, and the end comes down
  /// with the composer once it reaches it: no gap is left below the end.
  func testABrowsingReaderRidesTheKeyboardToo() async throws {
    try await startLong()
    let restingGap = gapAboveComposer()
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 140)), withVelocity: .slow, thenHoldForDuration: 0.6)
    XCTAssertTrue(button("Scroll to latest").waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(1))
    let anchor = app.staticTexts["Detail 11"]
    XCTAssertTrue(anchor.isHittable)
    let frameBefore = listFrame
    let distance = distanceToComposer(anchor)

    try await markSyncPoint()
    answerField(named: "Message").tap()
    // Quiet while it moves: accessibility queries stall the main thread.
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list")
      XCTAssertEqual(distanceToComposer(anchor), distance, accuracy: 1, "What the reader was reading rides up with the composer")
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0, "Browsing content and composer move in lock-step on every frame")
      try assertTopEdgeIntact()
      NSLog("[KeyboardStats] browsing-up: %@", transcriptList.value as? String ?? "")
    }
    capture("keyboard-inset-browsing-up")

    try await markSyncPoint()
    dragToDismiss()
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list")
      let last = app.staticTexts["Detail 12"]
      XCTAssertTrue(last.isHittable, "The end is on screen above the composer")
      XCTAssertLessThanOrEqual(gapAboveComposer(), restingGap + 1, "The end rests on the composer, with no gap below it")
      try assertTopEdgeIntact()
    }
    capture("keyboard-inset-browsing-down")
    try await markSyncEnd()
  }

  /// The session header's soft top-edge pocket (`BackdropView` and
  /// `ScrollEdgeEffectView`) stays pinned at `y = 0` and opaque on every
  /// rendered frame across keyboard show/hide at the end, a send, a browse
  /// drag, keyboard show/hide while browsing, and Jump to latest.
  func testTopEdgeBlurStaysPresentThroughKeyboardDragsJumpsAndSends() async throws {
    try await startLong(extraArguments: ["-lab-header-blur-probe"])
    let probe = app.descendants(matching: .any)["header-blur-probe"]
    if !LabCompare.isRecording {
      XCTAssertTrue(probe.waitForExistence(timeout: 3))
      try assertHeaderBlurDrawn(probe.value as? String ?? "")
    }

    // 1. Focus composer at the end.
    try await markSyncPoint()
    let field = answerField(named: "Message")
    field.tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0)
      try assertTopEdgeIntact()
    }

    // 2. Type and send a message while the keyboard stays up, then swipe down
    //    on the composer to dismiss the keyboard.
    field.typeText("Keep the top blur steady")
    let send = button("Send message")
    XCTAssertTrue(send.waitForExistence(timeout: 2))
    tap(send)
    try await Task.sleep(for: .seconds(0.8))

    try await markSyncPoint()
    swipeDownComposer()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0)
      try assertTopEdgeIntact()
    }

    // 3. Drag up into browsing mode, focus the composer while browsing,
    //    dismiss, then Jump to latest.
    let start = transcriptList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
    start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 240)), withVelocity: .slow, thenHoldForDuration: 0.5)
    let latest = button("Scroll to latest")
    XCTAssertTrue(latest.waitForExistence(timeout: 3))
    try await Task.sleep(for: .seconds(0.8))

    try await markSyncPoint()
    field.tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0)
      try assertTopEdgeIntact()
    }

    try await markSyncPoint()
    swipeDownComposer()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    if !LabCompare.isRecording {
      XCTAssertLessThanOrEqual(try XCTUnwrap(keyboardDrift()), 1.0)
      try assertTopEdgeIntact()
    }

    try await markSyncPoint()
    tap(latest)
    try await waitUntil(timeout: 5) { !latest.exists }
    try await Task.sleep(for: .seconds(0.6))
    if !LabCompare.isRecording {
      try assertTopEdgeIntact()
      let finalProbe = probe.value as? String ?? ""
      try assertHeaderBlurDrawn(finalProbe)
      NSLog("[TopEdgeSummary] probe=%@ trace=%@", finalProbe, transcriptList.value as? String ?? "")
    }
    try await markSyncEnd()
  }

  /// Synchronized before/after showcase of both keyboard flows:
  /// 1. Following at the end -> focus composer (0 px lock-step on After).
  /// 2. Following at the end -> drag to dismiss (Bug 2: Before holds a blank
  ///    gap / jumps; After rides the keyboard down with no gap).
  /// 3. Browsing just above the end -> focus composer (Bug 1: Before covers
  ///    what you were reading; After lifts it in lock-step with the composer).
  /// 4. Browsing just above the end -> drag to dismiss (After brings the end
  ///    down flush with the composer).
  func testKeyboardInsetShowcase() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await startLong()
    let listDrag = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))

    // 1. Following at the end: focus the composer.
    try await markSyncPoint()
    answerField(named: "Message").tap()
    try await Task.sleep(for: .seconds(1.1))

    // 2. Following at the end: drag down to dismiss the keyboard (Bug 2).
    try await markSyncPoint()
    listDrag.press(forDuration: 0.1, thenDragTo: listDrag.withOffset(CGVector(dx: 0, dy: 45)), withVelocity: .slow, thenHoldForDuration: 0.55)
    try await Task.sleep(for: .seconds(1.2))
    let latest = button("Scroll to latest")
    if latest.exists {
      latest.tap()
      try await Task.sleep(for: .seconds(0.7))
    }

    // Scroll slightly above the end into browsing mode (Detail 11 above composer).
    listDrag.press(forDuration: 0.1, thenDragTo: listDrag.withOffset(CGVector(dx: 0, dy: 140)), withVelocity: .slow, thenHoldForDuration: 0.6)
    try await Task.sleep(for: .seconds(0.9))

    // 3. Browsing slightly above the end: focus the composer (Bug 1).
    try await markSyncPoint()
    answerField(named: "Message").tap()
    try await Task.sleep(for: .seconds(1.1))

    // 4. Browsing near the end: drag to dismiss.
    try await markSyncPoint()
    dragToDismiss()
    try await Task.sleep(for: .seconds(1.4))
    try await markSyncEnd()
  }

  /// Under Reduce Motion and when dismissing by swiping down on the composer
  /// (without touching the list), the list keeps its frame and the end stays
  /// on the composer.
  func testReduceMotionAndComposerSwipeDownDismiss() async throws {
    try await startLong(extraArguments: ["-lab-reduce-motion", "YES"])
    let last = app.staticTexts["Detail 12"]
    let frameBefore = listFrame
    let restingDistance = distanceToComposer(last)

    answerField(named: "Message").tap()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list under Reduce Motion")
    XCTAssertFalse(button("Scroll to latest").exists)
    XCTAssertEqual(distanceToComposer(last), restingDistance, accuracy: 1)

    // Swipe down on the composer itself to dismiss the keyboard without dragging the list.
    swipeDownComposer()
    try await Task.sleep(for: .seconds(1.2))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    assertSameFrame(listFrame, frameBefore, "The keyboard must not resize the list on dismiss")
    XCTAssertFalse(button("Scroll to latest").exists)
    XCTAssertEqual(distanceToComposer(last), restingDistance, accuracy: 1)
  }

  /// Bottom chrome moves as one (docs/transcript.md): removing an
  /// attachment, focusing by tap or by swipe, and putting the keyboard away
  /// each move the end with the composer's top on every frame, with no late
  /// catch-up or extra scroll once it rests, and a swipe on the composer
  /// never pans the list. Each step's per-frame gap is logged as
  /// `[ChromeStep]` (pt against where it rests).
  func testBottomChromeMovesAsOne() async throws {
    try await startLong(extraArguments: ["-lab-pasteboard-image"])
    try await checkBottomChromeMovesAsOne()
  }

  /// The same with the background work capsule above the composer (build 616).
  func testBottomChromeMovesAsOneWithBackgroundWork() async throws {
    backgroundHistory = true
    try await start(
      mode: "background-work", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-scroll-trace", "-lab-pasteboard-image"]
    )
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 0]])
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent" }
    try await Task.sleep(for: .seconds(1.5))
    try await checkBottomChromeMovesAsOne(attaches: false)
  }

  /// Kit: “After I did the swipe up and then down, it shot up. Then the whole
  /// session got taller.” Tap, swipe down, swipe up, swipe down, then a tap:
  /// the end stays on the composer through every keyboard move after it.
  func testATapAfterSwipesKeepsTheEndOnTheComposer() async throws {
    try await startLong()
    let field = answerField(named: "Message")
    var results: [(step: String, drift: Double, series: String)] = []
    func record(_ step: String) async throws {
      try await Task.sleep(for: .seconds(1.8))
      let value = transcriptList.value as? String ?? ""
      let series = value.range(of: "chromeSeries ").map { String(value[$0.upperBound...].prefix { $0 != ";" }) } ?? "none"
      let label = value.range(of: "chrome ").map { String(value[$0.upperBound...].prefix { $0 != ";" }) } ?? ""
      let drift = Double(label.split(separator: " ").last ?? "") ?? -1
      NSLog("[ChromeStep] %@: %@; gap %.1f; series %@", step, label, gapAboveComposer(), series)
      results.append((step, drift, series))
    }
    let restGap = gapAboveComposer()
    field.tap()
    try await record("tap")
    swipeDownComposer()
    try await record("swipe-down")
    swipeUpComposer()
    try await record("swipe-up")
    swipeDownComposer()
    try await record("swipe-down-again")
    field.tap()
    try await record("tap-after-swipes")
    let focusedGap = gapAboveComposer()
    swipeDownComposer()
    try await record("swipe-down-after-tap")
    XCTAssertEqual(gapAboveComposer(), restGap, accuracy: 2, "The end rests on the composer again")
    field.tap()
    try await record("tap-again")
    XCTAssertEqual(gapAboveComposer(), focusedGap, accuracy: 2, "The end rests on the composer over the keyboard")
    for result in results {
      XCTAssertLessThanOrEqual(result.drift, 2, "\(result.step): the end and the composer move as one (\(result.series))")
    }
  }

  /// Kit: “When the keyboard is up and you open the photo picker, it puts the
  /// keyboard down. Why would it do that?” Photos and Back keep the keyboard,
  /// with the plus menu's photo sheet, and nothing under them moves: each
  /// frame's offset, bottom inset (keyboard plus composer) and row tops
  /// against the frame before the tap (`[PhotoKeyboard]`, from
  /// `-lab-motion-trace`).
  func testPhotosKeepTheKeyboardAndTheTranscriptStill() async throws {
    app.terminate()
    try await startLong(extraArguments: ["-lab-motion-trace", "-lab-photo-fixture", "-lab-glass-trace"])
    let label = "sheet"
    let field = answerField(named: "Message")
    let keyboard = app.keyboards.firstMatch
    tap(field)
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    try await waitUntilStill([composer])
    try await Task.sleep(for: .seconds(1))
    let keyboardRest = keyboard.frame
    tap(app.descendants(matching: .any)["attachment-menu-button"])
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1))

    var since = try await motionFrames().count
    func step(_ name: String) async throws {
      // Quiet while it moves: accessibility queries stall the main thread.
      try await Task.sleep(for: .seconds(1.6))
      let frames = try await motionFrames()
      let base = since > 0 ? frames[since - 1] : frames.first
      let moved = Array(frames.dropFirst(since))
      since = frames.count
      func rows(_ frame: [String: Any]?) -> [String: Double] {
        Dictionary(((frame?["r"] as? [[Any]]) ?? []).compactMap { row in
          guard let id = row.first as? String, row.count > 1, let y = (row[1] as? NSNumber)?.doubleValue else { return nil }
          return (id, y)
        }, uniquingKeysWith: { first, _ in first })
      }
      let baseRows = rows(base)
      let o0 = (base?["o"] as? NSNumber)?.doubleValue ?? 0
      let ib0 = (base?["ib"] as? NSNumber)?.doubleValue ?? 0
      var worst = 0.0
      var series: [String] = []
      for frame in moved {
        let o = (frame["o"] as? NSNumber)?.doubleValue ?? o0
        let ib = (frame["ib"] as? NSNumber)?.doubleValue ?? ib0
        let rowShift = rows(frame).compactMap { id, y in baseRows[id].map { abs(y - $0) } }.max() ?? 0
        worst = max(worst, abs(o - o0), abs(ib - ib0), rowShift)
        series.append(String(format: "f%d w%.0f o%+.1f ib%+.1f rows%.1f", (frame["f"] as? Int) ?? -1, (frame["w"] as? NSNumber)?.doubleValue ?? 0, o - o0, ib - ib0, rowShift))
      }
      NSLog("[PhotoKeyboard] %@ %@: %d frames (of %d), worst %.1f pt; keyboard %@; %@", label, name, moved.count, frames.count, worst,
            keyboard.exists ? NSCoder.string(for: keyboard.frame) : "gone", series.isEmpty ? "unchanged" : series.joined(separator: " | "))
      XCTAssertTrue(keyboard.exists, "\(label) \(name): the keyboard stays")
      XCTAssertEqual(keyboard.frame.minY, keyboardRest.minY, accuracy: 1, "\(label) \(name): the keyboard holds still")
      XCTAssertLessThanOrEqual(worst, 1, "\(label) \(name): the transcript holds still (\(series))")
    }

    try await markSyncPoint()
    tap(app.buttons["Photos"])
    XCTAssertTrue(app.descendants(matching: .any)["plus-photo-grid"].waitForExistence(timeout: 5))
    try await step("open")
    tap(app.buttons["plus-photo-back"])
    XCTAssertTrue(app.buttons["Photos"].waitForExistence(timeout: 5))
    try await step("back")
    let trace = app.descendants(matching: .any)["photo-sheet-trace"]
    NSLog("[PhotoKeyboard] glass %@", trace.value as? String ?? "none")
    try await markSyncEnd()
    // The probe is live: putting the keyboard away does move the list.
    // tap-target: ok the menu's outside-dismissal scrim
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3)).tap()
    try await waitUntil(timeout: 4) { !self.app.buttons["Photos"].exists }
    try await Task.sleep(for: .seconds(0.8))
    swipeDownComposer()
    try await Task.sleep(for: .seconds(1.6))
    let control = try await motionFrames().count - since
    NSLog("[PhotoKeyboard] %@ control (keyboard down): %d frames", label, control)
    XCTAssertGreaterThan(control, 5, "\(label): the motion trace records a keyboard move")
  }

  private func motionFrames() async throws -> [[String: Any]] {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    return (state?["windowMarks"] as? [[String: Any]] ?? [])
      .filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
  }

  override func reset(mode: String, emitEvent: Bool = true) async throws {
    try await super.reset(mode: mode, emitEvent: emitEvent)
    if backgroundHistory, mode == "background-work" {
      _ = try await fixture(path: "/lab/background-work", body: ["history": true])
    }
  }

  private func checkBottomChromeMovesAsOne(attaches: Bool = true) async throws {
    let field = answerField(named: "Message")
    var results: [(step: String, drift: Double, user: Double, series: String)] = []
    func record(_ step: String) async throws {
      // Quiet while it moves: accessibility queries stall the main thread.
      try await Task.sleep(for: .seconds(1.6))
      let value = transcriptList.value as? String ?? ""
      let series = value.range(of: "chromeSeries ").map { String(value[$0.upperBound...].prefix { $0 != ";" }) } ?? "none"
      let label = value.range(of: "chrome ").map { String(value[$0.upperBound...].prefix { $0 != ";" }) } ?? ""
      let drift = Double(label.split(separator: " ").last ?? "") ?? -1
      let user = traceMetric("chromeUser") ?? -1
      NSLog("[ChromeStep] %@: %@; user %.0f; series %@", step, label, user, series)
      results.append((step, drift, user, series))
    }

    field.tap()
    try await record("tap-focus")
    if attaches {
      tap(button("Add attachment"))
      let paste = app.buttons["Paste"]
      XCTAssertTrue(paste.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(600))
      tap(paste)
      XCTAssertTrue(app.descendants(matching: .any)["pending-attachment-0"].waitForExistence(timeout: 5))
      try await record("attach")
      swipeDownComposer()
      try await record("dismiss-with-attachment")
      let remove = app.descendants(matching: .any)["remove-pending-attachment-0"]
      XCTAssertTrue(remove.waitForExistence(timeout: 5))
      try await markSyncPoint()
      remove.tap()
      try await record("remove-attachment")
      try await markSyncPoint()
    } else {
      swipeDownComposer()
      try await record("dismiss")
    }
    field.tap()
    try await record("tap-focus-again")
    swipeDownComposer()
    try await record("swipe-dismiss")
    swipeUpComposer()
    try await record("swipe-focus")
    XCTAssertTrue(app.keyboards.firstMatch.exists, "A swipe up on the composer focuses it")
    swipeDownComposer()
    try await record("swipe-dismiss-again")
    swipeUpComposer(velocity: .slow)
    try await record("slow-swipe-focus")
    XCTAssertTrue(app.keyboards.firstMatch.exists, "A slow swipe up on the composer focuses it")
    swipeDownComposer()
    try await record("swipe-dismiss-last")

    // Dictation folds the composer to its bar and unfolds it again: the lab's
    // stub dictation, no microphone.
    let mic = app.buttons["Dictate message"]
    let send = button("Send dictation")
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    tap(mic)
    XCTAssertTrue(send.waitForExistence(timeout: 3))
    try await record("dictation-start")
    try await Task.sleep(for: .seconds(1))
    tap(button("Stop dictation"))
    try await waitUntil(timeout: 5) { ((field.value as? String) ?? "").contains("Dictated sentence number 2") && !send.exists }
    try await record("dictation-transcribe")
    tap(mic)
    XCTAssertTrue(send.waitForExistence(timeout: 3))
    try await record("dictation-start-with-draft")
    tap(app.buttons["attachment-menu-button"])
    try await waitUntil(timeout: 3) { !send.exists }
    try await record("dictation-cancel")
    try await markSyncEnd()

    if !LabCompare.isRecording {
      for result in results {
        XCTAssertLessThanOrEqual(result.drift, 2, "\(result.step): the end and the composer move as one (\(result.series))")
        XCTAssertEqual(result.user, 0, "\(result.step): nothing pans the list (\(result.series))")
      }
    }
  }

  /// Swiping up on the empty unfocused composer pulls up the keyboard instead
  /// of flashing a scroll bar, and a long draft past the cap still scrolls when
  /// focused.
  func testSwipeUpOnEmptyComposerFocusesAndLongDraftScrolls() async throws {
    let recording = LabCompare.isRecording
    try await startLong()
    let field = answerField(named: "Message")
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    XCTAssertFalse(app.keyboards.firstMatch.exists)

    try await markSyncPoint()
    swipeUpComposer()
    try await Task.sleep(for: .seconds(1.2))
    if !recording {
      XCTAssertTrue(app.keyboards.firstMatch.exists, "Swiping up on the empty unfocused composer raises the keyboard")
      let longDraft = String(repeating: "Words that wrap past six composer lines when typed in the lab. ", count: 8)
      field.typeText(longDraft)
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertGreaterThan(field.frame.height, 130, "A long draft expands the composer to its cap")
      // Pulling down inside the focused overflowing draft scrolls it back toward
      // the first line rather than dismissing the keyboard.
      field.swipeDown()
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertTrue(app.keyboards.firstMatch.exists, "Scrolling back toward the top of a focused long draft keeps the keyboard up")
    }

    try await markSyncPoint()
    swipeDownComposer()
    try await Task.sleep(for: .seconds(1.2))
    if !recording {
      XCTAssertFalse(app.keyboards.firstMatch.exists, "Swiping down from the top of the composer dismisses the keyboard")
    }
    try await markSyncEnd()
  }
}
