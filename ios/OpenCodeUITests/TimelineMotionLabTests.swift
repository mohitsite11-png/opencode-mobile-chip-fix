// test-tier: transcript
import Foundation
import XCTest

/// The transcript's motion under what happens around a streaming reply: the
/// pill row above the composer coming and going, a request docking, the
/// keyboard and a steering send, Stop, very fast and very slow streams,
/// Reduce Motion, ProMotion steps and large text. Each scenario records what
/// the app drew frame by frame (`-lab-motion-trace`) and fails on any jump
/// `MotionAuditDetector` finds, on the bottom drifting away from a pinned
/// reader, and on Working changing direction.
@MainActor
final class TimelineMotionLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    return environment
  }

  private var extraArguments: [String] = []
  private var backgroundHistory = false

  override func reset(mode: String, emitEvent: Bool = true) async throws {
    try await super.reset(mode: mode, emitEvent: emitEvent)
    if backgroundHistory, mode == "background-work" {
      _ = try await fixture(path: "/lab/background-work", body: ["history": true])
    }
  }
  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }

  private func open(_ checkpoint: String, appearance: String = "dark") async throws {
    try await start(
      mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments(appearance) + ["-lab-motion-trace", "-lab-scroll-trace"] + extraArguments
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    XCTAssertTrue(composer.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    try await waitUntilStill([composer])
  }

  private func play(_ action: String, tps: Int = 60) async throws {
    _ = try await fixture(path: "/lab/play", body: ["action": action, "delayMs": 300, "tps": tps])
  }

  /// Waits for the playground's actions to finish: a server runs one turn at
  /// a time, so two replies streaming at once aren't a real session.
  private func waitForPlayground(timeout: Duration = .seconds(20)) async throws {
    let deadline = ContinuousClock.now + timeout
    // The action starts on the lab's own thread.
    try await Task.sleep(for: .milliseconds(500))
    while ContinuousClock.now < deadline {
      let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
      let playground = state?["playground"] as? [String: Any]
      if (playground?["active"] as? Int ?? 0) == 0 { return }
      try await Task.sleep(for: .milliseconds(250))
    }
    XCTFail("The playground was still playing after \(timeout)")
  }

  // MARK: Chrome above the composer

  /// A subagent starting and finishing in a turn: the background-work pill
  /// row comes and goes above the composer, and the reader at the end rides
  /// its height on a curve, never a whole row in one frame.
  func testASubagentsPillRowComesAndGoesWhileFollowing() async throws {
    try await audit("subagent-pills", maxComposerStep: 16) {
      try await self.open("playground")
    } scenario: {
      try await self.play("subagent")
      try await Task.sleep(for: .seconds(12))
    }
  }

  func testASubagentsPillRowComesAndGoesInLight() async throws {
    try await audit("subagent-pills-light", maxComposerStep: 16) {
      try await self.open("playground", appearance: "light")
    } scenario: {
      try await self.play("subagent")
      try await Task.sleep(for: .seconds(12))
    }
  }

  /// The same stepped as a 120 Hz phone steps it.
  func testASubagentsPillRowAtProMotionSteps() async throws {
    extraArguments = ["-lab-time-scale", "0.5"]
    try await audit("subagent-pills-120", maxComposerStep: 16) {
      try await self.open("playground")
    } scenario: {
      try await self.play("subagent")
      try await Task.sleep(for: .seconds(12))
    }
  }

  /// A long reply streaming at a 120 Hz phone's steps.
  func testAReplyFollowsAtProMotionSteps() async throws {
    extraArguments = ["-lab-time-scale", "0.5"]
    try await audit("reply-120") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 30)
      try await Task.sleep(for: .seconds(8))
    }
  }

  /// With large text the pills stack (`ViewThatFits`).
  func testASubagentsPillRowWithLargeText() async throws {
    extraArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    try await audit("subagent-pills-large-text", maxComposerStep: 16) {
      try await self.open("playground")
    } scenario: {
      try await self.play("subagent")
      try await Task.sleep(for: .seconds(12))
    }
  }

  /// Work coming and going on an idle session with a long thread: the pill
  /// row appears with one subagent, steps its count, and leaves.
  func testThePillRowComesAndGoesOnALongThread() async throws {
    backgroundHistory = true
    try await audit("pills-come-and-go", maxComposerStep: 16) {
      try await self.open("background-work")
      _ = try await self.fixture(path: "/lab/background-work", body: ["counts": [0, 0]])
      try await Task.sleep(for: .seconds(1.5))
    } scenario: {
      for counts in [[1, 0], [2, 1], [0, 0], [1, 0], [0, 0]] {
        _ = try await self.fixture(path: "/lab/background-work", body: ["counts": counts])
        try await Task.sleep(for: .seconds(1.4))
        print("timeline-motion pills \(counts): capsule \(self.app.buttons["background-activity"].exists)")
      }
    }
  }

  /// A permission request docking above the composer mid-reply.
  func testARequestDocksWhileAReplyStreams() async throws {
    try await audit("request-docks-streaming") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 30)
      try await Task.sleep(for: .seconds(1.5))
      try await self.play("permission")
      try await Task.sleep(for: .seconds(5))
    }
  }

  // MARK: Streaming speeds

  func testAVeryFastReplyFollows() async throws {
    try await audit("reply-very-fast") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 400)
      try await Task.sleep(for: .seconds(5))
    }
  }

  func testAVerySlowReplyFollows() async throws {
    try await audit("reply-very-slow") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 5)
      try await Task.sleep(for: .seconds(8))
    }
  }

  func testAReplyFollowsUnderReduceMotion() async throws {
    extraArguments = ["-lab-reduce-motion", "YES"]
    try await audit("reply-reduce-motion", landsAtOnce: true) {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 40)
      try await Task.sleep(for: .seconds(7))
    }
  }

  /// Tables, code, an image, a burst of tools and a subagent, one after
  /// another, to a reader following at the end.
  func testMixedContentFollows() async throws {
    try await audit("mixed-content") {
      try await self.open("playground")
    } scenario: {
      for action in ["reply-table", "reply-code", "tool-burst", "reply-image", "subagent"] {
        try await self.play(action, tps: 80)
        try await self.waitForPlayground()
        try await Task.sleep(for: .seconds(1.5))
      }
    }
  }

  /// Compaction, then a turn that fails, then a short reply.
  func testCompactionAndAnErrorFollow() async throws {
    try await audit("compaction-error") {
      try await self.open("playground")
    } scenario: {
      for action in ["compaction", "error", "reply-short"] {
        try await self.play(action)
        try await Task.sleep(for: .seconds(3))
      }
    }
  }

  /// A fling up mid-reply, the list coasting while rows grow below, then
  /// Jump to latest.
  func testFlingWhileAReplyStreams() async throws {
    try await audit("fling-streaming") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 30)
      try await Task.sleep(for: .seconds(2))
      let root = self.app.coordinate(withNormalizedOffset: .zero)
      let mid = CGVector(dx: self.app.frame.width / 2, dy: self.app.frame.height * 0.4)
      root.withOffset(mid).press(forDuration: 0.02, thenDragTo: root.withOffset(CGVector(dx: mid.dx, dy: mid.dy + 220)), withVelocity: .fast, thenHoldForDuration: 0)
      try await Task.sleep(for: .seconds(2))
      let jump = self.button("Scroll to latest")
      if jump.exists { self.tap(jump) }
      try await Task.sleep(for: .seconds(3))
    }
  }

  // MARK: Actions mid-stream

  /// The keyboard rising mid-reply, the composer growing a line at a time,
  /// and a steering send, all while the reply streams.
  func testKeyboardTypingAndASteeringSendWhileAReplyStreams() async throws {
    try await audit("keyboard-steer-streaming") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 20)
      try await Task.sleep(for: .seconds(1.5))
      self.tap(self.answerField(named: "Message"))
      // A tap landing as a row reflows under it can miss: once more.
      if !self.app.keyboards.firstMatch.waitForExistence(timeout: 3) {
        self.tap(self.answerField(named: "Message"))
      }
      XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5), "The keyboard came up")
      try await Task.sleep(for: .seconds(1))
      for chunk in ["Also check the drawer\n", "and the header\n", "please"] {
        self.app.typeText(chunk)
        try await Task.sleep(for: .milliseconds(500))
      }
      let send = self.button("Send message")
      XCTAssertTrue(send.waitForExistence(timeout: 5))
      send.tapDrawn()
      try await Task.sleep(for: .seconds(4))
    }
  }

  /// Stop mid-reply: Stopping…, the reply ending Interrupted.
  func testStopMidReply() async throws {
    try await audit("stop-mid-reply") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 20)
      try await Task.sleep(for: .seconds(2))
      let stop = self.button("Stop")
      XCTAssertTrue(stop.waitForExistence(timeout: 5))
      stop.tapDrawn()
      try await Task.sleep(for: .seconds(3))
    }
  }

  /// Background and back while a reply streams.
  func testBackgroundAndBackWhileAReplyStreams() async throws {
    try await audit("background-streaming") {
      try await self.open("playground")
    } scenario: {
      try await self.play("reply-long", tps: 25)
      try await Task.sleep(for: .seconds(1.5))
      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .seconds(1.5))
      self.app.activate()
      try await Task.sleep(for: .seconds(5))
    }
  }

  // MARK: The band above the composer

  /// With background work running, the pill row stands above the composer:
  /// a slow drag starting on it, between the capsule and the jump button, or
  /// just above it scrolls the transcript.
  func testSwipeOnThePillRowScrollsTheTranscript() async throws {
    backgroundHistory = true
    try await open("background-work")
    XCTAssertTrue(app.buttons["background-activity"].waitForExistence(timeout: 10))
    var dead: [String] = []
    for above in [6, 20, 34, 50, 70] as [CGFloat] {
      for fraction in [0.5, 0.7] as [CGFloat] {
        let top = composer.frame.minY
        let start = CGPoint(x: app.frame.width * fraction, y: top - above)
        let root = app.coordinate(withNormalizedOffset: .zero)
        let started = Date()
        // One mark: both builds run the same swipes, and a flash mid-drag
        // can drop from the recording.
        if above == 6, fraction == 0.5 { try await markSyncPoint(.now) }
        root.withOffset(CGVector(dx: start.x, dy: start.y)).press(
          forDuration: 0.05,
          thenDragTo: root.withOffset(CGVector(dx: start.x, dy: start.y + 160)),
          withVelocity: .slow,
          thenHoldForDuration: 0.2
        )
        try await Task.sleep(for: .seconds(0.4))
        let frames = try await motionFrames(since: started)
        let offsets = frames.map(\.offset)
        let moved = (offsets.max() ?? 0) - (offsets.min() ?? 0)
        let errors = MotionAuditDetector.findings(in: frames).filter(\.kind.isError)
        let label = String(format: "%.0fpt above at x %.0f%% (moved %.1f, gesture frames %d, motion errors %d)", above, fraction * 100, moved, frames.filter(\.gesture).count, errors.count)
        print("timeline-motion band: \(label)")
        if moved < 20 || frames.filter(\.gesture).count < 3 || !errors.isEmpty { dead.append(label) }
        let jump = button("Scroll to latest")
        if jump.exists { tap(jump) }
        try await Task.sleep(for: .seconds(0.8))
      }
    }
    try await markSyncEnd()
    guard !LabCompare.isRecording else { return }
    XCTAssertTrue(dead.isEmpty, "Swipes on the pill row didn't scroll the transcript:\n" + dead.joined(separator: "\n"))
  }

  /// Browsing, a drag on Jump to latest scrolls (and flings) the list; a
  /// tap on it still jumps.
  func testDragOnJumpToLatestScrollsTheTranscript() async throws {
    try await open("long")
    let root = app.coordinate(withNormalizedOffset: .zero)
    let mid = CGVector(dx: app.frame.width / 2, dy: app.frame.height / 2)
    root.withOffset(mid).press(forDuration: 0.05, thenDragTo: root.withOffset(CGVector(dx: mid.dx, dy: mid.dy + 300)), withVelocity: .fast, thenHoldForDuration: 0.1)
    let jump = button("Scroll to latest")
    XCTAssertTrue(jump.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(1.5))
    for (name, distance, velocity) in [("down slow", 160.0, XCUIGestureVelocity.slow), ("up fling", -220.0, .fast)] {
      let start = jump.frame
      let started = Date()
      root.withOffset(CGVector(dx: start.midX, dy: start.midY)).press(
        forDuration: 0.05,
        thenDragTo: root.withOffset(CGVector(dx: start.midX, dy: start.midY + distance)),
        withVelocity: velocity,
        thenHoldForDuration: 0
      )
      try await Task.sleep(for: .seconds(2.5))
      let frames = try await motionFrames(since: started)
      let offsets = frames.map(\.offset)
      let moved = (offsets.max() ?? 0) - (offsets.min() ?? 0)
      let errors = MotionAuditDetector.findings(in: frames).filter(\.kind.isError)
      print(String(format: "timeline-motion jump drag %@: moved %.1f, gesture frames %d, motion errors %d", name, moved, frames.filter(\.gesture).count, errors.count))
      XCTAssertGreaterThan(moved, 40, "A drag on Jump to latest (\(name)) didn't scroll")
      XCTAssertTrue(errors.isEmpty, MotionAuditDetector.report(scenario: "jump drag \(name)", frames: frames, findings: errors))
    }
    if !jump.exists {
      root.withOffset(mid).press(forDuration: 0.05, thenDragTo: root.withOffset(CGVector(dx: mid.dx, dy: mid.dy + 300)), withVelocity: .fast, thenHoldForDuration: 0.1)
      XCTAssertTrue(jump.waitForExistence(timeout: 5))
      try await Task.sleep(for: .seconds(1.5))
    }
    tap(jump)
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(jump.exists, "A tap on Jump to latest still jumps")
  }

  // MARK: Audit

  private func motionFrames(since start: Date) async throws -> [MotionFrame] {
    let state = try JSONSerialization.jsonObject(with: await fixture(path: "/lab/state")) as? [String: Any]
    let since = Int(start.timeIntervalSince1970 * 1000)
    let marks = state?["windowMarks"] as? [[String: Any]] ?? []
    return marks
      .filter { $0["name"] as? String == "motion_trace" }
      .flatMap { $0["frames"] as? [[String: Any]] ?? [] }
      .filter { ($0["w"] as? Int ?? 0) >= since }
      .compactMap(MotionFrame.init)
      .sorted { ($0.wall, $0.index) < ($1.wall, $1.index) }
  }

  private func audit(
    _ name: String,
    maxComposerStep: Double? = nil,
    landsAtOnce: Bool = false,
    setup: () async throws -> Void,
    scenario: () async throws -> Void
  ) async throws {
    try await setup()
    let started = Date()
    try await markSyncPoint(.now)
    try await scenario()
    try await Task.sleep(for: .seconds(1))
    try await markSyncEnd()
    let frames = try await motionFrames(since: started)
    let findings = MotionAuditDetector.findings(in: frames)
    // Under Reduce Motion rows take their new height at once (transcript.md).
    let errors = findings.filter { $0.kind.isError && !(landsAtOnce && [.snap, .heightSnap].contains($0.kind)) }
    let pinned = ScrollStickReport(frames: frames.filter { !$0.browsing && !$0.gesture && $0.cardX < 1 })
    var report = MotionAuditDetector.report(scenario: name, frames: frames, findings: findings)
    report += "  pinned: " + pinned.summary.replacingOccurrences(of: "\n", with: "\n    ") + "\n"
    report += "  composer: " + Self.composerSummary(frames) + "\n"
    let bounce = Self.workingBounce(frames.filter { !$0.browsing && !$0.gesture && $0.cardX < 1 })
    report += String(format: "  working bounce %.1f pt at frame %d\n", bounce.size, bounce.frame)
    // Rows other than the last two (the growing end) changing height.
    for (previous, frame) in zip(frames, frames.dropFirst()) where previous.launch == frame.launch {
      for event in frame.events where event.name == "land" {
        report += String(format: "    land f%d %@\n", frame.index, event.targetID ?? "")
      }
      let rows = frame.rows.filter { $0.alpha > 0.5 }.sorted { $0.y < $1.y }.dropLast(2)
      for row in rows {
        guard let old = previous.row(row.id), abs(row.h - old.h) > 0.5 else { continue }
        report += String(format: "    resize f%d %@[%@] h %.1f→%.1f [%@]\n", frame.index, String(row.id.suffix(24)), row.kind, old.h, row.h,
                         frame.motions.joined(separator: ","))
      }
    }
    // Every drawn row around each failure, to read what moved.
    for index in Set(errors.map(\.frame)).sorted() {
      for frame in frames where (index - 3...index + 1).contains(frame.index) {
        report += String(format: "    @f%d wall %d off %.1f ch %.1f composer %.1f ", frame.index, frame.wall, frame.offset, frame.contentHeight, frame.composerTop ?? -1)
          + frame.rows.filter { $0.alpha > 0.01 }.sorted { $0.y < $1.y }
          .map { String(format: "%@[%@] y%.1f h%.1f a%.2f", String($0.id.suffix(14)), $0.kind, $0.y, $0.h, $0.alpha) }
          .joined(separator: " | ") + " [" + frame.motions.joined(separator: ",") + "]\n"
      }
    }
    if pinned.workingReversals > 0 {
      // Working and the two rows above it, every frame, to read the reversal.
      for frame in frames {
        let rows = frame.rows.filter { $0.alpha > 0.01 }.sorted { $0.y < $1.y }
        guard let index = rows.lastIndex(where: { $0.kind == "working" }) else { continue }
        let near = rows[max(0, index - 2)...min(rows.count - 1, index + 1)]
        report += String(format: "    f%d off %.1f ", frame.index, frame.offset)
          + near.map { String(format: "%@ y%.1f h%.1f a%.2f", $0.kind, $0.y, $0.h, $0.alpha) }.joined(separator: " | ")
          + " [" + frame.motions.joined(separator: ",") + "]\n"
      }
    }
    let attachment = XCTAttachment(string: report)
    attachment.name = "timeline-motion-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    print("timeline-motion \(name):\n\(report)")
    // A before/after recording shows both builds; the before one fails by design.
    guard !LabCompare.isRecording else { return }
    // The trace records only frames where something moved.
    XCTAssertFalse(frames.isEmpty, "\(name): no motion trace")
    XCTAssertTrue(errors.isEmpty, "\(name): motion jumps:\n\(report)")
    if landsAtOnce {
      XCTAssertLessThanOrEqual(pinned.distances.max() ?? 0, 1, "\(name): the end left the bottom:\n\(pinned.summary)")
    }
    // Two motions meeting on Working (a promotion and the follower) can turn
    // it back by a point; a bounce is a line.
    XCTAssertLessThanOrEqual(bounce.size, 2, "\(name): Working bounced \(bounce.size) pt at frame \(bounce.frame):\n\(pinned.summary)")
    if let maxComposerStep {
      let step = Self.largestComposerStep(frames)
      XCTAssertLessThanOrEqual(abs(step.size), maxComposerStep, "\(name): the composer's top moved \(step.size) pt in one frame (\(step.frame))")
    }
  }

  /// How far Working turned back: at each change of direction, the smaller
  /// of the moves on either side (a 54 pt drop and return is 54; a point of
  /// wobble in a long glide is 1). A move after Working held still for
  /// `restMs` (or across a relaunch) starts over: a reply that grew for
  /// seconds and a keyboard rising later aren't one bounce.
  static func workingBounce(_ frames: [MotionFrame], restMs: Int = 200) -> (size: Double, frame: Int) {
    var largest = (size: 0.0, frame: -1)
    var runs: [(size: Double, frame: Int)] = []
    var previousY: Double?
    var lastMove: (launch: String, wall: Int)?
    var previousOffset: Double?
    var pushedByKeyboard = false
    func close() {
      for (before, after) in zip(runs, runs.dropFirst()) where min(abs(before.size), abs(after.size)) > largest.size {
        largest = (min(abs(before.size), abs(after.size)), after.frame)
      }
      runs = []
    }
    for frame in frames {
      // The keyboard reaching a short thread and pushing it up is the
      // reader's own action: rows growing down it before then aren't a bounce.
      let pushed = frame.motions.contains("keyboard") && previousOffset.map { abs(frame.offset - $0) > 0.5 } == true
      previousOffset = frame.offset
      guard let working = frame.rows.first(where: { $0.id == "working" }), working.alpha > 0.5 else {
        close()
        previousY = nil
        continue
      }
      if let previousY, abs(working.y - previousY) > 0.5 {
        let step = working.y - previousY
        if let lastMove, lastMove.launch != frame.launch || frame.wall - lastMove.wall > restMs { close() }
        if pushed != pushedByKeyboard { close() }
        pushedByKeyboard = pushed
        lastMove = (frame.launch, frame.wall)
        if let last = runs.last, last.size * step > 0 {
          runs[runs.count - 1].size += step
        } else {
          runs.append((step, frame.index))
        }
      }
      previousY = working.y
    }
    close()
    return largest
  }

  /// The composer's drawn top's largest move per display frame. The trace
  /// records only frames where something moved, so a move across skipped
  /// frames is spread over them.
  static func largestComposerStep(_ frames: [MotionFrame]) -> (size: Double, frame: Int) {
    var largest = (size: 0.0, frame: -1)
    var previous: MotionFrame?
    for frame in frames {
      if let top = frame.composerTop, let previous, let before = previous.composerTop, previous.launch == frame.launch {
        // Unrounded: a late frame (1.4 periods) otherwise reads as one.
        let spanned = max(1, Double(frame.wall - previous.wall) / max(1, frame.periodMs))
        let step = (top - before) / spanned
        if abs(step) > abs(largest.size) { largest = (step, frame.index) }
      }
      previous = frame
    }
    return largest
  }

  /// The composer's drawn top: its range and largest step in one frame.
  static func composerSummary(_ frames: [MotionFrame]) -> String {
    let step = largestComposerStep(frames)
    let tops = frames.compactMap(\.composerTop)
    return String(format: "top %.1f…%.1f, largest step %.1f pt at frame %d", tops.min() ?? 0, tops.max() ?? 0, step.size, step.frame)
  }
}
