import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  /// Dictates well past the composer's six-line cap, then taps Stop, which
  /// finalizes the transcript into the draft. The script's final line is
  /// heavy block glyphs.
  private func dictateLongDraftAndStop(into message: XCUIElement) async throws {
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    // A plain tap: the mic also records while held.
    mic.tapDrawn()
    let stop = button("Stop dictation")
    XCTAssertTrue(stop.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(3))
    stop.tapDrawn()
    try await waitUntil(timeout: 8) { (message.value as? String)?.contains("█") == true }
    let sentences = ((message.value as? String) ?? "").components(separatedBy: "Dictated sentence").count - 1
    XCTAssertGreaterThanOrEqual(sentences, 6, "The draft should run well past the composer's cap")
    try await Task.sleep(for: .milliseconds(600))
  }

  func testDictationPastTheComposerCapFollowsTheNewestLine() async throws {
    dictationSentences = 200
    // The ink check looks for dark glyphs.
    try await startLab("intro", launchArguments: interfaceStyleArguments("light"))
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    // Only a composer that follows the newest text shows the final line of
    // block glyphs in its bottom band.
    try await dictateLongDraftAndStop(into: message)
    // Stop also raises the keyboard; let the composer settle with it.
    var frame = message.frame
    var ink = 0.0
    let deadline = Date().addingTimeInterval(3)
    repeat {
      frame = message.frame
      let lastLine = CGRect(x: frame.minX, y: frame.maxY - 18, width: frame.width * 0.35, height: 14)
      ink = try app.darkFraction(in: lastLine)
      if ink > 0.3 { break }
      try await Task.sleep(for: .milliseconds(250))
    } while Date() < deadline
    XCTAssertGreaterThan(frame.height, 100, "The composer should be expanded to its cap: \(frame)")
    capture("composer-dictation-overflow")
    XCTAssertGreaterThan(ink, 0.3, "The newest dictated line must be visible at the bottom of the capped composer")
  }

  func testComposerOverflowScrollsToItsTopEdge() async throws {
    dictationSentences = 200
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      try await dictateLongDraftAndStop(into: message)
      let composer = app.descendants(matching: .any)["session-composer"]
      XCTAssertGreaterThan(message.frame.height, 100)
      // Glass's accessibility frame includes a one-point outline; leave a
      // small tolerance for its Float-to-CGFloat conversion, not text padding.
      XCTAssertEqual(message.frame.minY, composer.frame.minY, accuracy: 1.01,
                     "The scroll viewport should reach the composer edge; resting padding belongs inside the text view")
      capture("composer-overflow-edge-\(appearance)")
      message.swipeDown()
      capture("composer-overflow-browsing-\(appearance)")
      tap(message)
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
      XCTAssertEqual(message.frame.minY, composer.frame.minY, accuracy: 1.01)
      capture("composer-overflow-keyboard-\(appearance)")
    }
  }

  func testDictationScopeBarTapStopAndHoldRelease() async throws {
    dictationSentences = 200
    for appearance in ["dark", "light"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))

      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      let dismissReport = app.buttons["Dismiss report banner"]
      if dismissReport.exists {
        dismissReport.tapDrawn()
      }
      let mic = app.buttons["Dictate message"]
      XCTAssertTrue(mic.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(400))

      // 1. Quick tap enters the recording bar: Cancel · scope · Stop · Send.
      mic.tapDrawn()
      let cancel = button("Cancel dictation")
      let stop = button("Stop dictation")
      let sendDictation = button("Send dictation")
      XCTAssertTrue(cancel.waitForExistence(timeout: 3))
      XCTAssertTrue(stop.waitForExistence(timeout: 3))
      XCTAssertTrue(sendDictation.waitForExistence(timeout: 3))
      XCTAssertEqual(cancel.label, "Cancel dictation")
      XCTAssertEqual(cancel.identifier, "attachment-menu-button", "Cancel is the composer’s own + turned into a ×")
      XCTAssertEqual(stop.label, "Stop recording")
      XCTAssertEqual(sendDictation.label, "Send")
      XCTAssertLessThan(cancel.frame.midX, stop.frame.midX)
      XCTAssertLessThan(stop.frame.midX, sendDictation.frame.midX)
      for control in [cancel, stop, sendDictation] {
        XCTAssertGreaterThanOrEqual(control.frame.width, 44)
        XCTAssertGreaterThanOrEqual(control.frame.height, 44)
      }
      XCTAssertFalse(app.descendants(matching: .any)["dictation-duration"].exists)
      try await Task.sleep(for: .milliseconds(1_350))
      capture("dictation-recording-\(appearance)")

      // 2. Stop puts the transcription into the draft for review, with the
      // keyboard left down.
      stop.tapDrawn()
      try await waitUntil(timeout: 5) {
        ((message.value as? String) ?? "").contains("Dictated sentence number 1")
      }
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertFalse(app.keyboards.firstMatch.exists, "Stop must not raise the keyboard")
      XCTAssertFalse(sendDictation.exists)
      capture("dictation-after-stop-\(appearance)")

      // Send the reviewed draft, reset to idle, and verify hold-to-record → release sends immediately.
      let send = button("Send message")
      XCTAssertTrue(send.waitForExistence(timeout: 3))
      send.tapDrawn()
      try await waitUntil(timeout: 5) { ((message.value as? String) ?? "").isEmpty }
      _ = try await fixture(path: "/lab/select", body: ["checkpoint": "intro"])
      // A drag, not a tap, puts the keyboard away: a tap can land on a link.
      let drag = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
      drag.press(forDuration: 0.1, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: 20)), withVelocity: .slow, thenHoldForDuration: 0.5)
      try await Task.sleep(for: .milliseconds(500))

      // 3. Hold-to-record and release sends immediately.
      let idleMic = app.buttons["Dictate message"]
      XCTAssertTrue(idleMic.waitForExistence(timeout: 5))
      let micCoord = idleMic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      micCoord.press(forDuration: 1.1, thenDragTo: micCoord.withOffset(CGVector(dx: -2, dy: 0)))
      try await waitUntil(timeout: 5) { !stop.exists && ((message.value as? String) ?? "").isEmpty }
      try await Task.sleep(for: .milliseconds(500))
    }
  }

  /// Send in the recording bar sends the dictated words straight away.
  func testDictationBarSendSendsTheWords() async throws {
    dictationSentences = 30
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      let dismissReport = app.buttons["Dismiss report banner"]
      if dismissReport.exists {
        dismissReport.tapDrawn()
      }
      let mic = app.buttons["Dictate message"]
      XCTAssertTrue(mic.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(400))
      mic.tapDrawn()
      let send = button("Send dictation")
      XCTAssertTrue(send.waitForExistence(timeout: 3))
      try await Task.sleep(for: .milliseconds(1_100))
      send.tapDrawn()
      let sent = text(containing: "Dictated sentence number 1 keeps the composer growing.")
      XCTAssertTrue(sent.waitForExistence(timeout: 8), "The dictated words should arrive as a sent message")
      try await waitUntil(timeout: 5) { !send.exists && ((message.value as? String) ?? "").isEmpty }
      XCTAssertFalse(app.keyboards.firstMatch.exists)
      try await Task.sleep(for: .milliseconds(600))
      capture("dictation-bar-sent-\(appearance)")
    }
  }

  /// Dictating folds the composer to its control row: × · scope · ■ · ↑,
  /// where × is the composer's own + as the recording's cancel. Cancel and
  /// Stop unfold it with the draft and the attachment back. With an image
  /// attached and text typed, the mic sits on the left, as far from Send as
  /// it gets. Checked by tap with the keyboard up, by a quick re-lock while
  /// the last bar is still leaving, and by sliding to lock with the keyboard
  /// down, under Reduce Motion too, ending with a crisp ↑ each time.
  func testDictationFoldsTheComposerIntoACrispBar() async throws {
    dictationSentences = 200
    let draft = "Keep this draft"
    for (appearance, reduceMotion) in [("dark", false), ("dark", true)] {
      let name = appearance + (reduceMotion ? "-reduced-motion" : "")
      try await startLab(
        "markdown",
        launchArguments: ["-lab-pasteboard-image"] + interfaceStyleArguments(appearance)
          + (reduceMotion ? ["-lab-reduce-motion", "YES"] : [])
      )
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      let dismissReport = app.buttons["Dismiss report banner"]
      if dismissReport.exists {
        dismissReport.tapDrawn()
      }
      tap(message)
      tap(button("Add attachment"))
      let paste = app.buttons["Paste"]
      XCTAssertTrue(paste.waitForExistence(timeout: 5))
      tap(paste)
      let attachment = app.descendants(matching: .any)["pending-attachment-0"]
      XCTAssertTrue(attachment.waitForExistence(timeout: 5))
      tap(message)
      message.typeText(draft)
      let mic = app.buttons["Dictate message"]
      XCTAssertTrue(mic.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(600))
      let composer = app.descendants(matching: .any)["session-composer"]
      let plus = app.buttons["attachment-menu-button"]
      let send = button("Send dictation")
      let stop = button("Stop dictation")
      let dark = appearance == "dark"
      var unfolded = composer.frame
      var plusFrame = plus.frame

      // Tapped to lock, keyboard up.
      var micFrame = mic.frame
      var micPoint = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: micFrame.midX, dy: micFrame.midY))
      micPoint.tap()
      XCTAssertTrue(send.waitForExistence(timeout: 3))
      try await assertFoldedDictationBar(
        send: send, stop: stop, plus: plus, plusFrame: plusFrame, composer: composer, unfolded: unfolded,
        mic: micFrame, dark: dark, "tap-\(name)"
      )
      XCTAssertFalse(attachment.exists, "The attachment folds away with the field")

      // × cancels: the draft and the attachment come back as they were.
      tap(plus)
      try await waitUntil(timeout: 3) { !send.exists }
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(composer.frame.height, unfolded.height, accuracy: 1, "Cancel unfolds the composer")
      XCTAssertEqual(message.value as? String, draft)
      XCTAssertTrue(attachment.exists)
      XCTAssertEqual(plus.label, "Add attachment")

      // Locked again while the last bar is still leaving.
      micPoint.tap()
      XCTAssertTrue(send.waitForExistence(timeout: 3))
      try await Task.sleep(for: .milliseconds(450))
      plus.tapDrawn()
      micPoint.tap()
      XCTAssertTrue(send.waitForExistence(timeout: 3))
      try await assertFoldedDictationBar(
        send: send, stop: stop, plus: plus, plusFrame: plusFrame, composer: composer, unfolded: unfolded,
        mic: micFrame, dark: dark, "relock-\(name)"
      )
      tap(plus)
      try await waitUntil(timeout: 3) { !send.exists }

      // Held, slid up to lock and let go, with the keyboard down; then Stop
      // puts the words after the draft and unfolds it.
      let drag = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
      drag.press(forDuration: 0.1, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: 20)), withVelocity: .slow, thenHoldForDuration: 0.8)
      try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
      try await Task.sleep(for: .milliseconds(600))
      unfolded = composer.frame
      plusFrame = plus.frame
      micFrame = mic.frame
      micPoint = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: micFrame.midX, dy: micFrame.midY))
      micPoint.press(
        forDuration: 1.2,
        thenDragTo: micPoint.withOffset(CGVector(dx: 0, dy: -100)),
        withVelocity: .slow,
        thenHoldForDuration: 0.6
      )
      XCTAssertTrue(send.waitForExistence(timeout: 3), "Releasing while lock is armed locks")
      try await assertFoldedDictationBar(
        send: send, stop: stop, plus: plus, plusFrame: plusFrame, composer: composer, unfolded: unfolded,
        mic: micFrame, dark: dark, "slide-\(name)"
      )
      tap(stop)
      try await waitUntil(timeout: 5) { ((message.value as? String) ?? "").contains("Dictated sentence number 1") }
      try await waitUntil(timeout: 3) { !send.exists }
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertTrue(((message.value as? String) ?? "").hasPrefix(draft), "Stop keeps the draft before the words")
      XCTAssertGreaterThanOrEqual(composer.frame.height, unfolded.height - 1, "Stop unfolds the composer")
      XCTAssertTrue(attachment.exists)
      XCTAssertFalse(app.keyboards.firstMatch.exists, "Stop must not raise the keyboard")
      XCTAssertEqual(plus.label, "Add attachment")
      capture("dictation-stopped-\(name)")
    }
  }

  /// Folded to the bar, with + as the recording's × in place and a crisp ↑.
  private func assertFoldedDictationBar(
    send: XCUIElement,
    stop: XCUIElement,
    plus: XCUIElement,
    plusFrame: CGRect,
    composer: XCUIElement,
    unfolded: CGRect,
    mic: CGRect,
    dark: Bool,
    _ name: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    try await assertCrispDictationSend(send, mic: mic, dark: dark, name, file: file, line: line)
    let folded = composer.frame
    XCTAssertEqual(folded.height, 56, accuracy: 3, "\(name): folded to the control row", file: file, line: line)
    XCTAssertEqual(folded.maxY, unfolded.maxY, accuracy: 1, "\(name): the row stays put", file: file, line: line)
    XCTAssertEqual(plus.label, "Cancel dictation", file: file, line: line)
    XCTAssertEqual(plus.frame.midX, plusFrame.midX, accuracy: 1, "\(name): the same button, in place", file: file, line: line)
    XCTAssertEqual(plus.frame.midY, plusFrame.midY, accuracy: 1, "\(name): the same button, in place", file: file, line: line)
    XCTAssertTrue(stop.exists, file: file, line: line)
  }

  /// Send is a solid Label disc with a sharp edge and its arrow cut out, and
  /// no hold circle is left over the mic.
  private func assertCrispDictationSend(
    _ send: XCUIElement,
    mic: CGRect,
    dark: Bool,
    _ name: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    // Past every appearance animation.
    try await Task.sleep(for: .milliseconds(900))
    capture("dictation-send-\(name)")
    let pixels = try app.screenPixels()
    // Pure white or black, unlike the scope's pearl dots or the glass.
    func isWhite(_ c: (r: Int, g: Int, b: Int)) -> Bool { min(c.r, c.g, c.b) > 235 && max(c.r, c.g, c.b) - min(c.r, c.g, c.b) < 10 }
    func isBlack(_ c: (r: Int, g: Int, b: Int)) -> Bool { max(c.r, c.g, c.b) < 30 }
    let isLabel = dark ? isWhite : isBlack
    let isGlyph = dark ? isBlack : isWhite
    let center = CGPoint(x: send.frame.midX, y: send.frame.midY)
    // The disc is 34 pt across: solid inside the arrow's reach, gone 4 pt past its edge.
    let disc = pixels.fraction(around: center, radius: 12.5, where: isLabel)
    let halo = pixels.fraction(around: center, radius: 21, where: isLabel)
    let glyph = pixels.fraction(in: center, side: 14, where: isGlyph)
    let leftover = pixels.fraction(around: CGPoint(x: mic.midX, y: mic.midY), radius: 13, where: isLabel)
    XCTAssertGreaterThan(disc, 0.9, "\(name): Send's disc is solid and full size", file: file, line: line)
    XCTAssertLessThan(halo, 0.1, "\(name): Send's edge is sharp, not blurred", file: file, line: line)
    XCTAssertGreaterThan(glyph, 0.08, "\(name): Send shows its arrow", file: file, line: line)
    XCTAssertLessThan(leftover, 0.2, "\(name): the hold circle has faded out over the mic", file: file, line: line)
  }

  /// Tapping the mic changes each control where it stands: + turns into the
  /// recording's ×, the mic's slot becomes ■ and Send's becomes ↑. The +
  /// turns as one glyph (its angles pass between 0° and 45°), on a tap and
  /// on a hold that slides to lock, and turns back on cancel.
  func testTappingTheMicChangesEachControlInPlace() async throws {
    dictationSentences = 200
    try await startLab("intro", launchArguments: ["-lab-plus-trace"])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 10))
    tap(message)
    message.typeText("Hello")
    let plus = app.buttons["attachment-menu-button"]
    let mic = app.buttons["Dictate message"]
    let send = app.buttons["Send message"]
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    let (plusFrame, micFrame, sendFrame) = (plus.frame, mic.frame, send.frame)
    func assertSameCenter(_ frame: CGRect, _ before: CGRect, _ name: String) {
      XCTAssertEqual(frame.midX, before.midX, accuracy: 1, name)
      XCTAssertEqual(frame.midY, before.midY, accuracy: 1, name)
    }

    var seen = try await plusRotations().count
    let micPoint = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: micFrame.midX, dy: micFrame.midY))
    micPoint.tap()
    let stop = button("Stop dictation")
    let sendDictation = button("Send dictation")
    XCTAssertTrue(sendDictation.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(800))
    assertSameCenter(plus.frame, plusFrame, "+ stays as ×")
    assertSameCenter(stop.frame, micFrame, "■ takes the mic's place")
    assertSameCenter(sendDictation.frame, sendFrame, "↑ takes Send's place")
    XCTAssertEqual(plus.label, "Cancel dictation")
    try await assertPlusTurned(to: 45, after: seen, "tap")

    seen = try await plusRotations().count
    plus.tapDrawn()
    try await waitUntil(timeout: 3) { !sendDictation.exists }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(plus.label, "Add attachment")
    try await assertPlusTurned(to: 0, after: seen, "cancel")

    seen = try await plusRotations().count
    micPoint.press(forDuration: 1.2, thenDragTo: micPoint.withOffset(CGVector(dx: 0, dy: -100)), withVelocity: .slow, thenHoldForDuration: 0.6)
    XCTAssertTrue(sendDictation.waitForExistence(timeout: 3), "Releasing while lock is armed locks")
    try await Task.sleep(for: .milliseconds(600))
    try await assertPlusTurned(to: 45, after: seen, "hold, then lock")
    plus.tapDrawn()
    try await waitUntil(timeout: 3) { !sendDictation.exists }
  }

  /// The + glyph's angles, in order, from `-lab-plus-trace`.
  private func plusRotations() async throws -> [Int] {
    let data = try await fixture(path: "/lab/state")
    let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let marks = try XCTUnwrap(state["windowMarks"] as? [[String: Any]])
    return marks.compactMap { mark -> (Int, Int)? in
      let parts = (mark["name"] as? String)?.split(separator: " ") ?? []
      guard parts.count == 3, parts[0] == "plus_rotation", let sequence = Int(parts[1]), let degrees = Int(parts[2]) else { return nil }
      return (sequence, degrees)
    }
    .sorted { $0.0 < $1.0 }
    .map(\.1)
  }

  /// The + passed through angles between its ends and came to rest at `degrees`.
  private func assertPlusTurned(to degrees: Int, after seen: Int, _ name: String) async throws {
    var angles = try await plusRotations()
    for _ in 0..<30 where angles.last != degrees {
      try await Task.sleep(for: .milliseconds(100))
      angles = try await plusRotations()
    }
    let turn = Array(angles.dropFirst(seen))
    XCTAssertEqual(turn.last, degrees, "\(name): \(turn)")
    XCTAssertTrue(turn.contains { $0 > 2 && $0 < 43 }, "\(name): the + turns, not swaps: \(turn)")
  }

  /// During a run, the recording bar replaces the composer's controls, so
  /// its ■ (Stop recording) never sits beside the run's Stop.
  func testDictationBarReplacesTheRunsStop() async throws {
    dictationSentences = 200
    try await startLab("long", launchArguments: interfaceStyleArguments("dark"))
    let last = app.staticTexts["Detail 12"]
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    _ = try await fixture(path: "/lab/live-tool", body: ["durationMs": 15000])
    let runStop = app.buttons["Stop"]
    XCTAssertTrue(runStop.waitForExistence(timeout: 5), "The run's Stop shows while it runs")
    let runStopFrame = runStop.frame
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    mic.tapDrawn()
    let stop = button("Stop dictation")
    XCTAssertTrue(stop.waitForExistence(timeout: 3))
    XCTAssertEqual(stop.label, "Stop recording")
    XCTAssertTrue(button("Send dictation").exists)
    try await Task.sleep(for: .milliseconds(900))
    capture("dictation-bar-during-run-dark")
    XCTAssertFalse(runStop.exists, "The run's Stop leaves accessibility under the bar")
    // Where the run's Stop was, the tap lands on ↑ and steers the words in.
    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: runStopFrame.midX, dy: runStopFrame.midY)).tap()
    let steered = text(containing: "Dictated sentence number 1")
    XCTAssertTrue(steered.waitForExistence(timeout: 8), "The tap should have sent the words, not stopped the run")
    try await waitUntil(timeout: 3) { !stop.exists }
  }

  /// A hold shows the circle under the finger over the mic's slot, the lock
  /// target above it and the bar, at once. Build 206 drew the circle and
  /// target off the screen, leaving the right side empty while held. A lab
  /// hook begins the hold, as a touch on the mic does, since XCUITest's own
  /// press blocks until the finger lifts; then a real hold slides up to lock.
  func testHoldShowsTheCircleLockTargetAndBarAtOnce() async throws {
    dictationSentences = 200
    try await startLab("intro", launchArguments: interfaceStyleArguments("dark"))
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 10))
    try await Task.sleep(for: .milliseconds(600))
    let micFrame = mic.frame
    let window = app.windows.firstMatch.frame
    let circle = app.descendants(matching: .any)["dictation-hold-circle"]
    let lock = app.descendants(matching: .any)["dictation-lock-target"]

    var seen = try await labMarkNames().count
    postDictationLabTrigger("ai.opencode.lab.dictation-hold")
    XCTAssertTrue(circle.waitForExistence(timeout: 2), "A hold shows its circle")
    XCTAssertTrue(lock.waitForExistence(timeout: 2), "A hold shows the lock target")
    XCTAssertTrue(circle.isHittable)
    // The lock target takes no touches (the finger stays on the mic's), so
    // the transcript under it answers hit tests; its frame shows it's there.
    XCTAssertTrue(circle.frame.contains(CGPoint(x: micFrame.midX, y: micFrame.midY)), "The circle covers the mic's slot")
    XCTAssertTrue(window.contains(circle.frame))
    XCTAssertTrue(window.contains(lock.frame), "The lock target is on screen")
    XCTAssertLessThan(lock.frame.maxY, micFrame.minY, "The lock target sits above the mic")
    XCTAssertEqual(lock.frame.midX, micFrame.midX, accuracy: 2)
    XCTAssertEqual(app.buttons["attachment-menu-button"].label, "Cancel dictation", "The bar is up")
    var steps = try await latency(after: seen)
    XCTAssertLessThanOrEqual(steps["hold_circle"] ?? .max, 100, "\(steps)")
    XCTAssertLessThanOrEqual(steps["bar"] ?? .max, 100, "\(steps)")
    // The lock target shows 90 ms into a hold, so a quick tap rarely flashes
    // it; the shared simulator's main thread adds up to ~150 ms on top.
    XCTAssertLessThanOrEqual(steps["lock_target"] ?? .max, 300, "\(steps)")
    postDictationLabTrigger("ai.opencode.lab.dictation-cancel")
    try await waitUntil(timeout: 3) { !circle.exists }

    // A real hold, slid up and let go: locked.
    seen = try await labMarkNames().count
    let point = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    point.press(forDuration: 0.6, thenDragTo: point.withOffset(CGVector(dx: 0, dy: -100)), withVelocity: .slow, thenHoldForDuration: 0.4)
    XCTAssertTrue(button("Send dictation").waitForExistence(timeout: 3), "Sliding up locks")
    XCTAssertTrue(button("Stop dictation").exists)
    steps = try await latency(after: seen)
    XCTAssertLessThanOrEqual(steps["hold_circle"] ?? .max, 150, "From the touch: \(steps)")
    XCTAssertLessThanOrEqual(steps["bar"] ?? .max, 150, "From the touch: \(steps)")
    XCTAssertNotNil(steps["lock_target"], "\(steps)")
    tap(app.buttons["attachment-menu-button"])
  }

  /// A hold records from the moment the finger lands, like a tap: both are
  /// measured from the touch's own timestamp to the press reaching the mic
  /// handler (`press_began`) and to capture starting (`client_start`).
  func testHoldStartsCaptureAtTouchDownLikeATap() async throws {
    dictationSentences = 200
    try await startLab("intro")
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 10))
    try await Task.sleep(for: .milliseconds(600))
    var taps: [[String: Int]] = [], holds: [[String: Int]] = []
    for _ in 0..<3 {
      var seen = try await labMarkNames().count
      mic.tap()
      XCTAssertTrue(button("Send dictation").waitForExistence(timeout: 3), "A tap locks")
      taps.append(try await dictationSteps(after: seen, until: "client_start"))
      if taps.count == 1 {
        // Locked, the bar owns its touches: taps between ■ and ↑, and on
        // the scope, never reach the hidden mic to start another press.
        try await Task.sleep(for: .milliseconds(500))
        let stop = button("Stop dictation").frame, send = button("Send dictation").frame
        seen = try await labMarkNames().count
        app.coordinate(withNormalizedOffset: .zero)
          .withOffset(CGVector(dx: (stop.maxX + send.minX) / 2, dy: send.midY)).tap()
        app.coordinate(withNormalizedOffset: .zero)
          .withOffset(CGVector(dx: stop.minX - 30, dy: stop.midY)).tap()
        try await Task.sleep(for: .milliseconds(400))
        let stray = try await labMarkNames().dropFirst(seen).filter { $0.hasPrefix("dictation_press_began") }
        XCTAssertTrue(stray.isEmpty, "A tap on the locked bar began a press: \(stray)")
        XCTAssertTrue(button("Send dictation").exists, "Still recording, locked")
      }
      tap(app.buttons["attachment-menu-button"])
      try await waitUntil(timeout: 3) { mic.isHittable }
      try await Task.sleep(for: .milliseconds(400))

      // Held, then slid left to cancel: nothing is sent.
      seen = try await labMarkNames().count
      let point = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      point.press(forDuration: 0.8, thenDragTo: point.withOffset(CGVector(dx: -150, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0.1)
      holds.append(try await dictationSteps(after: seen, until: "client_start"))
      try await waitUntil(timeout: 3) { mic.isHittable }
      try await Task.sleep(for: .milliseconds(400))
    }
    func median(_ runs: [[String: Int]], _ step: String) -> Int {
      let values = runs.compactMap { $0[step] }.sorted()
      return values.isEmpty ? .max : values[values.count / 2]
    }
    let summary = ["press_began", "client_start"].map { step in
      "\(step): tap \(median(taps, step)) ms, hold \(median(holds, step)) ms"
    }.joined(separator: "; ")
    print("dictation touch-down latency: \(summary) (taps \(taps), holds \(holds))")
    add(XCTAttachment(string: summary))
    XCTAssertLessThanOrEqual(median(holds, "client_start"), 150, summary)
    XCTAssertLessThanOrEqual(median(holds, "client_start"), median(taps, "client_start") + 50, summary)
  }

  /// `dictation_<step>_ms=<n>` marks posted since `seen`, once `until` has arrived.
  private func dictationSteps(after seen: Int, until step: String) async throws -> [String: Int] {
    var steps: [String: Int] = [:]
    for _ in 0..<30 {
      steps = [:]
      for name in try await labMarkNames().dropFirst(seen) where name.hasPrefix("dictation_") {
        let parts = name.dropFirst("dictation_".count).split(separator: "=")
        guard parts.count == 2, parts[0].hasSuffix("_ms"), let ms = Int(parts[1]) else { continue }
        steps[String(parts[0].dropLast(3))] = ms
      }
      if steps[step] != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    return steps
  }

  private func postDictationLabTrigger(_ name: String) {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true
    )
  }

  private func labMarkNames() async throws -> [String] {
    let data = try await fixture(path: "/lab/state")
    let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return (state["windowMarks"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
  }

  /// `dictation_<step>_ms=<n>` marks posted since `seen`, by step.
  func latency(after seen: Int) async throws -> [String: Int] {
    var steps: [String: Int] = [:]
    for _ in 0..<20 {
      steps = [:]
      for name in try await labMarkNames().dropFirst(seen) where name.hasPrefix("dictation_") {
        let parts = name.dropFirst("dictation_".count).split(separator: "=")
        guard parts.count == 2, parts[0].hasSuffix("_ms"), let ms = Int(parts[1]) else { continue }
        steps[String(parts[0].dropLast(3))] = ms
      }
      if steps["hold_circle"] != nil, steps["bar"] != nil, steps["lock_target"] != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    return steps
  }

  /// Sliding only arms: letting go while lock is armed locks (nothing sent),
  /// and letting go while cancel is armed discards. Each pose is held long
  /// enough for a host-side capture of the hold, lock-armed and cancel-armed
  /// states.
  func testDictationHoldArmsAndCommitsOnRelease() async throws {
    dictationSentences = 60
    for appearance in ["light", "dark"] {
      try await startLab("intro", launchArguments: interfaceStyleArguments(appearance))
      let message = answerField(named: "Message")
      XCTAssertTrue(message.waitForExistence(timeout: 10))
      let dismissReport = app.buttons["Dismiss report banner"]
      if dismissReport.exists {
        dismissReport.tapDrawn()
      }
      let mic = app.buttons["Dictate message"]
      XCTAssertTrue(mic.waitForExistence(timeout: 5))
      try await Task.sleep(for: .milliseconds(400))
      let micCenter = mic.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))

      // Hold, then slide up past the lock target and let go: locked.
      micCenter.press(
        forDuration: 2.5,
        thenDragTo: micCenter.withOffset(CGVector(dx: 0, dy: -100)),
        withVelocity: .slow,
        thenHoldForDuration: 2.5
      )
      let stop = button("Stop dictation")
      XCTAssertTrue(stop.waitForExistence(timeout: 3), "Releasing while lock is armed locks")
      XCTAssertTrue(button("Send dictation").exists)
      XCTAssertTrue(button("Cancel dictation").exists)
      XCTAssertEqual((message.value as? String) ?? "", "", "Nothing is sent or inserted by locking")
      try await Task.sleep(for: .milliseconds(1_200))
      capture("dictation-locked-\(appearance)")
      button("Cancel dictation").tapDrawn()
      try await waitUntil(timeout: 3) { !stop.exists }
      try await Task.sleep(for: .milliseconds(600))

      // Hold, slide left past the cancel threshold and let go: discarded.
      let idleMic = app.buttons["Dictate message"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      idleMic.press(
        forDuration: 1.5,
        thenDragTo: idleMic.withOffset(CGVector(dx: -140, dy: 0)),
        withVelocity: .slow,
        thenHoldForDuration: 2.5
      )
      try await Task.sleep(for: .milliseconds(800))
      XCTAssertFalse(stop.exists)
      XCTAssertFalse(button("Send dictation").exists)
      XCTAssertEqual((message.value as? String) ?? "", "")
      XCTAssertFalse(text(containing: "Dictated sentence number 1").exists, "A cancelled recording sends nothing")
    }
  }
}
