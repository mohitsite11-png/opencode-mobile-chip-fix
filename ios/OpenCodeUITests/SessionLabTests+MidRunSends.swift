import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  /// Every way a message goes mid-run flies off the composer: typed and
  /// sent, the Send menu's Steer and Queue, and dictation's ↑ (whose words
  /// were never in a field to snapshot). Steering lands on its dim bubble,
  /// queued into the pill.
  func testEveryMidRunSendFliesFromTheComposer() async throws {
    dictationSentences = 30
    try await startLab("tool-running", launchArguments: interfaceStyleArguments("light"))
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 8))
    func flights() async throws -> (started: Int, finished: Int) {
      let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
      let names = (state?["windowMarks"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
      return (names.count { $0 == "send_flight_started" }, names.count { $0 == "send_flight_finished" })
    }
    func expectFlight(_ path: String, after before: (started: Int, finished: Int)) async throws {
      for _ in 0..<60 {
        let now = try await flights()
        if now.started > before.started, now.finished > before.finished { return }
        try await Task.sleep(for: .milliseconds(100))
      }
      let now = try await flights()
      XCTFail("\(path): no flight from the composer (\(now) after \(before))")
    }
    func typeMessage(_ text: String) async throws -> XCUIElement {
      tap(message)
      message.typeText(text)
      let send = button("Send message")
      try await waitUntil(timeout: 4) { send.label == "Steer message" && send.isEnabled }
      return send
    }

    var before = try await flights()
    tap(try await typeMessage("Typed and sent"))
    try await expectFlight("typed", after: before)
    capture("flight-typed")

    before = try await flights()
    let steer = try await typeMessage("Steered from the menu")
    steer.press(forDuration: 0.8)
    let steerItem = app.buttons["Steer"]
    if !steerItem.waitForExistence(timeout: 2) { steer.press(forDuration: 1.0) }
    XCTAssertTrue(steerItem.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(600))
    // A tap while the menu is still settling can miss it: tap until it closes.
    for _ in 0..<3 where steerItem.exists {
      steerItem.tapDrawn()
      _ = steerItem.waitForNonExistence(timeout: 1.5)
    }
    try await expectFlight("Send menu's Steer", after: before)

    before = try await flights()
    queueMessage("Queued from the menu")
    try await expectFlight("Send menu's Queue", after: before)
    XCTAssertTrue(app.buttons["queued-messages"].waitForExistence(timeout: 4))

    before = try await flights()
    let mic = app.buttons["Dictate message"]
    XCTAssertTrue(mic.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(400))
    mic.tapDrawn()
    let sendDictation = button("Send dictation")
    XCTAssertTrue(sendDictation.waitForExistence(timeout: 3))
    try await Task.sleep(for: .milliseconds(1_100))
    sendDictation.tapDrawn()
    try await expectFlight("dictation's ↑", after: before)
    XCTAssertTrue(text(containing: "Dictated sentence number 1").waitForExistence(timeout: 8))
    capture("flight-dictated")
  }

  /// Steer, then Stop: Working reads Stopping… at once, the run ends, and
  /// the next run starts with the steering message (`resume=true`), which
  /// is delivered and answered. Nothing is left waiting on Working.
  func testSteerThenStopRunsTheSteerNext() async throws {
    try await startLab("intro", launchArguments: interfaceStyleArguments("dark"))
    _ = try await fixture(path: "/lab/reply-delay", body: ["ms": 30000])
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    XCTAssertTrue(message.waitForExistence(timeout: 8))
    tap(message)
    message.typeText("Check the build")
    let send = button("Send message")
    try await waitUntil(timeout: 4) { send.isEnabled }
    tap(send)
    let working = app.staticTexts["Working"]
    XCTAssertTrue(working.waitForExistence(timeout: 5))

    message.typeText("Use the staging bucket instead")
    try await waitUntil(timeout: 4) { send.label == "Steer message" && send.isEnabled }
    tap(send)
    let steering = app.staticTexts["Use the staging bucket instead"]
    XCTAssertTrue(steering.waitForExistence(timeout: 5))
    try await waitForLab("the steering message waiting in the inbox", timeout: 5) {
      ($0["queuedInputs"] as? [String])?.count == 1
    }
    try await Task.sleep(for: .seconds(1))
    capture("steer-then-stop-steering")

    let stop = app.buttons["Stop"]
    XCTAssertTrue(stop.waitForExistence(timeout: 3))
    tap(stop)
    try await waitForLab("Stop, asking to resume", timeout: 5) { $0["interruptResumed"] as? Bool == true }
    let reply = text(containing: "Picking up your steer")
    XCTAssertTrue(reply.waitForExistence(timeout: 10), "The next run answers the steering message")
    capture("steer-then-stop-resumed")
    try await waitForLab("the next run's end", timeout: 10) { ($0["queuedInputs"] as? [String])?.isEmpty == true }
    try await waitUntil(timeout: 8) { !working.exists && !self.app.staticTexts["Stopping…"].exists }
    XCTAssertFalse(app.staticTexts["Steering"].exists, "Delivered: no longer a steering message")
    XCTAssertTrue(steering.exists)
    XCTAssertTrue(app.staticTexts["Interrupted"].waitForExistence(timeout: 3), "The stopped turn ends on Interrupted")
    capture("steer-then-stop-settled")
  }

  /// A steering message accepted moves up past Working as one motion: its
  /// bubble and Working, followed frame by frame from what's drawn, never
  /// have a frame that stands out from its neighbours by over 2 pt or turn
  /// back, and the scroll under them never jumps. The Steering label leaves
  /// with it.
  func testSteeringPromotionIsOneMotion() async throws {
    // The last pass records the promotion's frames for review; screenshots
    // load the simulator enough to drop frames, so it isn't measured.
    for appearance in ["light", "dark", "reduced-motion", "frames"] {
      let reduced = appearance == "reduced-motion"
      let recording = appearance == "frames"
      try await startLab(
        "tool-running",
        launchArguments: interfaceStyleArguments(reduced || recording ? "light" : appearance) + ["-lab-promotion-trace"]
          + (reduced ? ["-lab-reduce-motion", "YES"] : [])
      )
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
      let message = answerField(named: "Message")
      tap(message)
      message.typeText("Promote me smoothly")
      let send = button("Send message")
      try await waitUntil(timeout: 4) { send.label == "Steer message" && send.isEnabled }
      tap(send)
      // The flight and the Steering label settling in with it.
      var landing: [XCUIScreenshot] = []
      let sent = Date()
      while Date().timeIntervalSince(sent) < 0.9 { landing.append(XCUIScreen.main.screenshot()) }
      for (index, frame) in landing.enumerated() {
        let attachment = XCTAttachment(screenshot: frame)
        attachment.name = String(format: "landing-\(appearance)-frame-%02d", index)
        attachment.lifetime = .keepAlways
        add(attachment)
      }
      let row = app.staticTexts["Promote me smoothly"]
      XCTAssertTrue(row.waitForExistence(timeout: 3))
      try await waitUntilAboveComposer(row)
      // The label has settled in with the flight.
      XCTAssertTrue(app.staticTexts["Steering"].exists)
      capture("promotion-\(appearance)-pending")
      _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "admissionDelayMs": 0])
      var frames: [XCUIScreenshot] = []
      let start = Date()
      while recording, Date().timeIntervalSince(start) < 1.2 { frames.append(XCUIScreen.main.screenshot()) }
      for (index, frame) in frames.enumerated() {
        let attachment = XCTAttachment(screenshot: frame)
        attachment.name = String(format: "promotion-\(appearance)-frame-%02d", index)
        attachment.lifetime = .keepAlways
        add(attachment)
      }
      var trace: [[Double]] = []
      for _ in 0..<50 {
        let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
        let marks = state?["windowMarks"] as? [[String: Any]] ?? []
        if let mark = marks.last(where: { $0["name"] as? String == "promotion_trace" }) {
          trace = mark["frames"] as? [[Double]] ?? []
          break
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      let attachment = XCTAttachment(string: trace.map { $0.map { String(format: "%.1f", $0) }.joined(separator: ",") }.joined(separator: "\n"))
      attachment.name = "promotion-trace-\(appearance)"
      attachment.lifetime = .keepAlways
      add(attachment)
      XCTAssertGreaterThan(trace.count, 20, "\(appearance): a trace of the promotion")
      // Rows take their height at once through a promotion: no row grows in.
      let marks = try await labMarks()
      if let promoted = marks.last(where: { $0.name == "promotion_started" })?.t {
        let growths = marks.filter { $0.name == "row_growth_started" && $0.t >= promoted && $0.t <= promoted + 1_000 }
        XCTAssertTrue(growths.isEmpty, "\(appearance): rows grew during the promotion (\(growths.count))")
      } else {
        XCTFail("\(appearance): no promotion_started mark")
      }
      // Reduce Motion cross-fades the rows into place instead of moving them.
      // Rows in the list's own coordinates (the update's animation, sampled
      // by time), then the scroll the follower steps once a frame.
      let inContent = trace.map { frame -> [Double] in
        guard frame.count > 4 else { return frame }
        return [frame[0], frame[1] < 0 ? -1 : frame[1] + frame[4], frame[2], frame[3] < 0 ? -1 : frame[3] + frame[4], frame[4]]
      }
      if !reduced, !recording {
        let offsets = trace.compactMap { $0.count > 4 ? $0[4] : nil }
        let steps = zip(offsets, offsets.dropFirst()).map { $1 - $0 }
        XCTAssertLessThanOrEqual(steps.map(abs).max() ?? 0, 18, "\(appearance): the scroll jumped \(steps)")
        XCTAssertTrue(steps.allSatisfy { $0 >= -0.5 } || steps.allSatisfy { $0 <= 0.5 }, "\(appearance): the scroll turned back \(steps)")
      }
      for (name, column) in reduced || recording ? [] : [("bubble", 1), ("Working", 3)] {
        let report = Self.motionReport(inContent, column: column)
        XCTAssertLessThanOrEqual(report.jump, 2, "\(appearance): the \(name) changed speed by \(report.jump) pt in a frame (\(report.detail))")
        XCTAssertLessThanOrEqual(report.reversal, 0.5, "\(appearance): the \(name) turned back \(report.reversal) pt (\(report.detail))")
      }
      try await waitUntil(timeout: 4) { !self.app.staticTexts["Steering"].exists }
      XCTAssertGreaterThan(try app.inkFraction(in: row.frame), 0.005)
      capture("promotion-\(appearance)-promoted")
    }
  }

  /// The lab's marks, oldest first: name, time (ms), and their values.
  func labMarks() async throws -> [(name: String, t: Int, values: [String: Any])] {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    return (state?["windowMarks"] as? [[String: Any]] ?? []).compactMap { mark in
      guard let name = mark["name"] as? String else { return nil }
      return (name, mark["t"] as? Int ?? 0, mark)
    }.sorted { $0.t < $1.t }
  }

  /// Sends never wait for each other, so a second send can leave while the
  /// first is still flying: both fly from the composer's own snapshot, and
  /// both land.
  func testRapidSendsBothFlyFromTheComposer() async throws {
    try await startLab("tool-running", launchArguments: interfaceStyleArguments("light") + ["-return-key-sends", "<true/>"])
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 0, "holdPromotion": true, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    tap(message)
    // With Return Key Sends on, Return sends (and steers), so each message
    // goes the moment it's typed.
    message.typeText("First of two quick ones\n")
    message.typeText("Second\n")
    XCTAssertTrue(app.staticTexts["First of two quick ones"].waitForExistence(timeout: 4))
    XCTAssertTrue(app.staticTexts["Second"].waitForExistence(timeout: 4))
    var flights: [(name: String, t: Int, values: [String: Any])] = []
    for _ in 0..<40 {
      flights = try await labMarks().filter { $0.name.hasPrefix("send_flight") }
      if flights.count { $0.name == "send_flight_finished" } >= 2 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let starts = flights.filter { $0.name == "send_flight_started" }
    let finishes = flights.filter { $0.name == "send_flight_finished" }
    let note = XCTAttachment(string: flights.map { "\($0.t) \($0.name) \($0.values["composer"] ?? "")" }.joined(separator: "\n"))
    note.name = "rapid-send-flights"
    note.lifetime = .keepAlways
    add(note)
    XCTAssertEqual(starts.count, 2, "Both sends fly")
    XCTAssertEqual(finishes.count, 2, "Both flights land")
    XCTAssertTrue(starts.allSatisfy { $0.values["composer"] as? Int == 1 }, "Both from the composer's own snapshot")
    if starts.count == 2, let firstLanding = finishes.first {
      XCTAssertLessThan(starts[1].t, firstLanding.t, "The second left while the first was flying")
    }
    capture("rapid-sends")
  }

  /// A steering message accepted while its flight is still in the air: the
  /// flight lands first, so the promotion moves one drawn row, never the
  /// row and the flight's copy of it.
  func testSteeringPromotedMidFlightLandsFirst() async throws {
    // The flight slowed to about 1.8 s, so the acceptance lands inside it.
    try await startLab(
      "tool-running",
      launchArguments: interfaceStyleArguments("light") + ["-lab-promotion-trace", "-lab-send-flight-slowmo", "4", "-return-key-sends", "<true/>"]
    )
    _ = try await fixture(path: "/lab/queue-tail", body: ["count": 0, "promotionDelayMs": 300, "admissionDelayMs": 0])
    let message = answerField(named: "Message")
    tap(message)
    message.typeText("Accepted mid flight\n")
    var marks: [(name: String, t: Int, values: [String: Any])] = []
    for _ in 0..<60 {
      marks = try await labMarks()
      if marks.contains(where: { $0.name == "promotion_trace" }) { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let started = try XCTUnwrap(marks.first { $0.name == "send_flight_started" }, "The send flew")
    let finished = try XCTUnwrap(marks.first { $0.name == "send_flight_finished" }, "The flight landed")
    let promoted = try XCTUnwrap(marks.first { $0.name == "promotion_started" }, "It was accepted")
    let note = XCTAttachment(string: marks.filter { $0.name != "transcript_snapshot" && $0.name != "promotion_trace" }.map { "\($0.t) \($0.name)" }.joined(separator: "\n"))
    note.name = "mid-flight-marks"
    note.lifetime = .keepAlways
    add(note)
    XCTAssertLessThan(promoted.t - started.t, 1_500, "Accepted while the flight was still in the air")
    XCTAssertLessThanOrEqual(finished.t, promoted.t, "The flight landed before the promotion moved")
    // The promoted row draws itself from the promotion's first frame: its
    // content isn't hidden under a flight still drawing a copy. Samples
    // read before the update commits repeat the frame before it; from the
    // first that differs, the row is drawn.
    let frames = (marks.last { $0.name == "promotion_trace" }?.values["frames"] as? [[Double]]) ?? []
    let trace = Array(frames.drop { frame in frame.dropFirst() == frames.first?.dropFirst() })
    XCTAssertGreaterThan(trace.count, 2)
    // Crossfading, its new content and its picture of how it looked add up
    // to the whole row (column 8, the picture's opacity).
    XCTAssertTrue(
      trace.allSatisfy { $0.count < 3 || $0[1] < 0 || $0[2] + ($0.count > 8 ? max(0, $0[8]) : 0) > 0.99 },
      "The row stays drawn through the promotion: \(trace.prefix(4))"
    )
    XCTAssertTrue(marks.filter { $0.name == "row_growth_started" && $0.t >= promoted.t && $0.t <= promoted.t + 1_000 }.isEmpty)
    try await waitUntil(timeout: 4) { !self.app.staticTexts["Steering"].exists }
    capture("promoted-mid-flight")
  }

  /// A traced row's motion: its largest jump (how far one frame's step, per
  /// 60 Hz frame, stands out from the average of its neighbours': a smooth
  /// curve changes speed gradually, a jump or a cut stands alone), and how
  /// far it moved against its overall travel.
  /// A promotion's content inside its row, per drawn frame (steps of at most
  /// a frame and a half; across missed frames the render server kept drawing
  /// what the main thread didn't sample). Columns: `[ms, bubbleY, bubbleAlpha,
  /// workingY, offset, rowY, surfacesY, surfacesAlpha, pictureAlpha, labelY,
  /// labelAlpha, rowAboveBottom]`.
  static func inRowFindings(_ trace: [[Double]], expectsLeavingLabel: Bool = true) -> [String] {
    let frames = trace.filter { $0.count > 8 && $0[5] >= 0 && $0[1] >= 0 }
    guard frames.count > 2 else { return ["no in-row samples"] }
    var findings: [String] = []
    func check(_ name: String, limit: Double, value: ([Double]) -> Double?) {
      for (a, b) in zip(frames, frames.dropFirst()) where b[0] - a[0] <= 1.5 * 1000 / 60 {
        guard let from = value(a), let to = value(b) else { continue }
        if abs(to - from) > limit {
          findings.append(String(format: "%@ stepped %.2f in one frame at %.0f ms", name, abs(to - from), b[0]))
          return
        }
      }
    }
    check("the bubble inside its row", limit: 3) { $0[1] - $0[5] }
    check("the image inside its row", limit: 3) { $0[6] >= 0 ? $0[6] - $0[5] : nil }
    // What's drawn: the new content and, while it crossfades, its picture
    // of how it looked (the two run on one spring).
    check("the bubble's opacity", limit: 0.15) { $0[2] + max(0, $0[8]) }
    check("the image's opacity", limit: 0.15) { $0[7] >= 0 ? $0[7] + max(0, $0[8]) : nil }
    check("the surfaces' picture", limit: 0.15) { $0[8] >= 0 ? $0[8] : nil }
    check("the leaving label", limit: 0.15) { $0.count > 10 && $0[10] >= 0 ? $0[10] : nil }
    check("the leaving label inside its row", limit: 3) { $0.count > 10 && $0[9] >= 0 ? $0[9] - $0[5] : nil }
    // The leaving label (columns 9–11: its top, its opacity, the bottom of
    // the row above): while it shows, it never rises into the row above, and
    // the bubble rising from below closes on it, as main's label is covered.
    let shown = frames.filter { $0.count > 11 && $0[9] >= 0 && $0[10] > 0.05 }
    // Every promotion here takes a message whose label leaves: it must be
    // seen leaving, not gone in a frame.
    if expectsLeavingLabel, shown.count < 4 {
      findings.append("the leaving label showed in only \(shown.count) frames")
    }
    // (Overtaking a promotion where it was still fading in, a label shows
    // only faintly from its first frame; below 0.15, the most any frame may
    // step, it doesn't count as shown.)
    if let crossing = shown.first(where: { $0[10] > 0.15 && $0[11] >= 0 && $0[9] < $0[11] - 0.5 }) {
      findings.append(String(format: "the leaving label rose %.1f pt into the row above at %.0f ms", crossing[11] - crossing[9], crossing[0]))
    }
    let gaps = shown.filter { $0[10] > 0.15 }.map { frame -> (t: Double, gap: Double) in (frame[0], (frame[6] >= 0 ? frame[6] : frame[1]) - frame[9]) }
    for (a, b) in zip(gaps, gaps.dropFirst()) where b.gap > a.gap + 0.5 {
      findings.append(String(format: "the bubble fell back from the leaving label by %.1f pt at %.0f ms", b.gap - a.gap, b.t))
      break
    }
    // It closes by how far the content moves less the label's own small
    // rise (about 13 pt less 6), over the frames the label still shows.
    if expectsLeavingLabel, let first = gaps.first, let last = gaps.last, gaps.count > 3, first.gap - last.gap < 4 {
      findings.append(String(format: "the bubble closed only %.1f pt on the leaving label", first.gap - last.gap))
    }
    // Starting together: the row's own change begins within a frame of
    // Working moving.
    let first = frames[0]
    func start(_ changed: ([Double]) -> Bool) -> Double? { frames.first(where: changed).map { $0[0] } }
    if let moves = start({ abs(($0[3] + $0[4]) - (first[3] + first[4])) > 0.5 && first[3] >= 0 && $0[3] >= 0 }),
       let content = start({ abs(($0[1] - $0[5]) - (first[1] - first[5])) > 0.5 || abs($0[2] - first[2]) > 0.02 }),
       content - moves > 1.5 * 1000 / 60 {
      findings.append(String(format: "its content started %.0f ms after Working moved", content - moves))
    }
    return findings
  }

  /// A send flight's frames: `[ms, progress, bubbleY, bubbleAlpha,
  /// attachmentsY, attachmentsAlpha, destinationY, lift]`. The attachments
  /// sit on the bubble's landing place (raised with the words by `lift`),
  /// fade in step with it, and arrive fully drawn.
  static func flightFindings(_ frames: [[Double]]) -> [String] {
    let rows = frames.filter { $0.count > 6 && $0[4] >= 0 }
    guard let first = rows.first, let last = rows.last else { return ["no frames"] }
    var findings: [String] = []
    func target(_ frame: [Double]) -> Double { frame[6] - (frame.count > 7 ? frame[7] : 0) }
    let offset = first[4] - target(first)
    if let drift = rows.map({ abs(($0[4] - target($0)) - offset) }).max(), drift > 1 {
      findings.append(String(format: "the image drifted %.1f pt off the bubble's place", drift))
    }
    for (a, b) in zip(rows, rows.dropFirst()) where b[0] - a[0] <= 1.5 * 1000 / 60 && abs(b[5] - a[5]) > 0.15 {
      findings.append(String(format: "the image's opacity stepped %.2f at %.0f ms", abs(b[5] - a[5]), b[0]))
      break
    }
    if last[1] < 0.99 || last[5] < 0.99 {
      findings.append(String(format: "it landed at progress %.2f with the image at %.2f", last[1], last[5]))
    }
    return findings
  }

  /// `jump` judges each drawn frame's step against its neighbours';
  /// `corner` is the most the step changes from one drawn frame to the next,
  /// so a speed that turns a corner in a frame (still, then moving) shows.
  static func motionReport(_ trace: [[Double]], column: Int) -> (jump: Double, corner: Double, reversal: Double, detail: String) {
    var points = trace.compactMap { frame -> (t: Double, y: Double)? in
      frame.count > column && frame[column] >= 0 ? (frame[0], frame[column]) : nil
    }
    // From the last rest pose before it moves: the update commits a frame
    // after the trace starts, and that latency isn't motion.
    if let start = points.first, let moving = points.firstIndex(where: { abs($0.y - start.y) > 0.5 }), moving > 1 {
      points.removeFirst(moving - 1)
    }
    // Two callbacks within half a frame (a late one, then the next on time)
    // are one frame: dividing their sub-point step by a sliver of time reads
    // as a jump that never drew. Never the rest pose, though: the first
    // frame drawn after it is where a snap shows.
    points = points.reduce(into: []) { kept, point in
      if kept.count > 1, let previous = kept.last, point.t - previous.t < 1000.0 / 120 {
        kept[kept.count - 1] = point
      } else {
        kept.append(point)
      }
    }
    guard let first = points.first, let last = points.last, points.count > 2 else { return (0, 0, 0, "no samples") }
    let direction: Double = last.y >= first.y ? 1 : -1
    var steps: [Double] = []
    // Whether a step is one drawn frame. The trace samples on the main
    // thread; when a commit waits on the GPU (a busy simulator host) it
    // misses frames the render server still drew, and the step across the
    // gap is an average of several frames, not a frame that stands out.
    var single: [Bool] = []
    var reversal = 0.0
    for (a, b) in zip(points, points.dropFirst()) where b.t > a.t {
      let step = b.y - a.y
      // Per 60 Hz frame, so a dropped frame doesn't read as a jump.
      steps.append(step / ((b.t - a.t) / (1000.0 / 60)))
      single.append(b.t - a.t <= 1.5 * 1000.0 / 60)
      if step * direction < 0 { reversal += abs(step) }
    }
    // At rest before and after. Every step that is one drawn frame is
    // judged against its neighbours that are too; a step across missed
    // frames is neither judged nor a neighbour.
    let padded = [0.0] + steps + [0.0]
    let frames = [true] + single + [true]
    var jump = 0.0
    var corner = 0.0
    for index in 1..<(padded.count - 1) where frames[index] {
      let neighbours = [index - 1, index + 1].filter { frames[$0] }.map { padded[$0] }
      guard !neighbours.isEmpty else { continue }
      jump = max(jump, abs(padded[index] - neighbours.reduce(0, +) / Double(neighbours.count)))
      if index + 1 < padded.count - 1, frames[index + 1] { corner = max(corner, abs(padded[index + 1] - padded[index])) }
    }
    let travel = last.y - first.y
    return (jump, corner, reversal, String(format: "travel %.1f, frames %d, peak %.1f pt/frame", travel, points.count, steps.map(abs).max() ?? 0))
  }
}
