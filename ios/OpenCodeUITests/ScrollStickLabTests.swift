// test-tier: transcript
import Foundation
import XCTest

/// The transcript at the bottom of a session: a swipe that starts just above
/// the composer scrolls it, and a streaming reply holds the bottom with the
/// Working row riding under its last line (`-lab-motion-trace`).
@MainActor
final class ScrollStickLabTests: SessionLabUITestCase {
  override var launchEnvironment: [String: String] {
    var environment = super.launchEnvironment
    environment["OPENCODE_LAB_MARKS_URL"] = serverURL + "/lab/mark"
    if let experiments { environment["OPENCODE_LAB_EXPERIMENTS"] = experiments }
    return environment
  }

  /// Experiments a phone runs that the lab's defaults don't.
  private var experiments: String?
  private var extraArguments: [String] = []
  private static let phoneExperiments = "composer-autocomplete,plus-menu-sheet,project-icons"

  private var composer: XCUIElement { app.descendants(matching: .any)["session-composer"] }

  private func open(_ checkpoint: String) async throws {
    try await start(
      mode: checkpoint, expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: interfaceStyleArguments("dark") + ["-lab-motion-trace"] + extraArguments
    )
    XCTAssertTrue(transcriptList.waitForExistence(timeout: 10))
    XCTAssertTrue(composer.waitForExistence(timeout: 10))
    try await Task.sleep(for: .seconds(1.5))
    try await waitUntilStill([composer])
  }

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

  /// A slow drag that starts `above` points over the composer's
  /// top scrolls the transcript there, at the leading edge, the middle and
  /// the trailing edge.
  func testSwipeJustAboveTheComposerScrollsTheTranscript() async throws {
    try await open("long")
    try await sweepBand(above: [6, 14, 24, 36, 50, 70], fractions: [0.15, 0.5, 0.85], distance: 160)
  }

  /// The same while a reply streams in under Working, swiping back into the
  /// history.
  func testSwipeJustAboveTheComposerScrollsWhileStreaming() async throws {
    try await open("playground")
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-long", "delayMs": 200, "tps": 12])
    try await Task.sleep(for: .seconds(2))
    try await sweepBand(above: [6, 20, 40, 60], fractions: [0.5, 0.85], distance: 160)
  }

  /// With a phone's experiments on, keyboard down and up.
  func testSwipeJustAboveTheComposerScrollsWithExperiments() async throws {
    experiments = Self.phoneExperiments
    try await open("long")
    try await sweepBand(above: [6, 24, 50], fractions: [0.5, 0.85], distance: 160)
    let root = app.coordinate(withNormalizedOffset: .zero)
    root.withOffset(CGVector(dx: composer.frame.midX, dy: composer.frame.midY)).tap()
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    try await Task.sleep(for: .seconds(0.8))
    try await sweepBand(above: [6, 24, 50], fractions: [0.5, 0.85], distance: 160) {
      if !self.app.keyboards.firstMatch.exists {
        root.withOffset(CGVector(dx: self.composer.frame.midX, dy: self.composer.frame.midY)).tap()
        _ = self.app.keyboards.firstMatch.waitForExistence(timeout: 5)
        try await Task.sleep(for: .seconds(0.8))
      }
    }
  }

  /// The same while a reply streams, with a phone's experiments on.
  func testSwipeJustAboveTheComposerScrollsWhileStreamingWithExperiments() async throws {
    experiments = Self.phoneExperiments
    try await open("playground")
    _ = try await fixture(path: "/lab/play", body: ["action": "reply-long", "delayMs": 200, "tps": 12])
    try await Task.sleep(for: .seconds(2))
    try await sweepBand(above: [6, 20, 40, 60], fractions: [0.5, 0.85], distance: 160)
  }

  private func sweepBand(
    above distances: [CGFloat], fractions: [CGFloat], distance: CGFloat, before: () async throws -> Void = {}
  ) async throws {
    let jump = button("Scroll to latest")
    var dead: [String] = []
    for above in distances {
      for fraction in fractions {
        try await before()
        let top = composer.frame.minY
        let start = CGPoint(x: app.frame.width * fraction, y: top - above)
        let root = app.coordinate(withNormalizedOffset: .zero)
        let started = Date()
        root.withOffset(CGVector(dx: start.x, dy: start.y)).press(
          forDuration: 0.05,
          thenDragTo: root.withOffset(CGVector(dx: start.x, dy: start.y + distance)),
          withVelocity: .slow,
          thenHoldForDuration: 0.2
        )
        try await Task.sleep(for: .seconds(0.4))
        let frames = try await motionFrames(since: started)
        let offsets = frames.map(\.offset)
        let moved = (offsets.max() ?? 0) - (offsets.min() ?? 0)
        let label = String(format: "%.0fpt above at x %.0f%% (moved %.1f, gesture frames %d)", above, fraction * 100, moved, frames.filter(\.gesture).count)
        print("scroll-stick band: \(label)\(app.keyboards.firstMatch.exists ? " keys up" : "")")
        if moved < 20 || frames.filter(\.gesture).count < 3 { dead.append(label) }
        // Pulled up past the end, the list springs back to rest by itself.
        if jump.exists { tap(jump) }
        try await Task.sleep(for: .seconds(0.6))
      }
    }
    XCTAssertTrue(dead.isEmpty, "Swipes just above the composer didn't scroll the transcript:\n" + dead.joined(separator: "\n"))
  }

  /// While a reply streams to a reader at the bottom: the distance to the
  /// bottom never grows from one frame to the next, and the Working row
  /// under the last line never reverses.
  func testStreamingHoldsTheBottomAndTheWorkingRow() async throws {
    try await assertPinned("stream-text steady", checkpoint: "stream-text") {
      try await self.streamText(cadence: "steady")
    }
  }

  func testBurstyStreamingHoldsTheBottomAndTheWorkingRow() async throws {
    try await assertPinned("stream-text bursty", checkpoint: "stream-text") {
      try await self.streamText(cadence: "bursty")
    }
  }

  func testTurnHoldsTheBottomAndTheWorkingRow() async throws {
    try await assertPinned("turn", checkpoint: "long") {
      _ = try await self.fixture(path: "/lab/turn", body: ["intervalMs": 700])
      try await Task.sleep(for: .seconds(14))
    }
  }

  /// A reply whose Markdown reflows as it completes: list items, a code
  /// fence opening and closing, a table's header row, headings.
  func testMarkdownStreamingHoldsTheBottomAndTheWorkingRow() async throws {
    try await assertPinned("stream-text markdown", checkpoint: "stream-text") {
      try await self.streamText(cadence: "steady", content: "markdown")
    }
  }

  func testBurstyMarkdownStreamingHoldsTheBottomAndTheWorkingRow() async throws {
    try await assertPinned("stream-text markdown bursty", checkpoint: "stream-text") {
      try await self.streamText(cadence: "bursty", content: "markdown")
    }
  }

  /// Half-speed animation time: each 60 Hz frame steps the motion 1/120 s,
  /// as a ProMotion phone does, against text arriving at full speed.
  func testMarkdownStreamingAtProMotionSteps() async throws {
    extraArguments = ["-lab-time-scale", "0.5"]
    experiments = Self.phoneExperiments
    try await assertPinned("markdown 120", checkpoint: "stream-text") {
      try await self.streamText(cadence: "bursty", content: "markdown")
    }
  }

  func testProseStreamingAtProMotionSteps() async throws {
    extraArguments = ["-lab-time-scale", "0.5"]
    try await assertPinned("prose 120", checkpoint: "stream-text") {
      try await self.streamText(cadence: "steady")
    }
  }

  func testMarkdownStreamingWithExperiments() async throws {
    experiments = Self.phoneExperiments
    try await assertPinned("markdown experiments", checkpoint: "stream-text") {
      try await self.streamText(cadence: "steady", content: "markdown")
    }
  }

  private func streamText(cadence: String, content: String = "prose") async throws {
    let response = try JSONSerialization.jsonObject(
      with: await fixture(path: "/lab/stream-text", body: ["cadence": cadence, "paragraphs": 2, "scale": 1.0, "content": content])
    ) as? [String: Any]
    let duration = (response?["durationMs"] as? Double ?? 0) / 1000
    try await Task.sleep(for: .seconds(duration + 1.5))
  }

  private func assertPinned(_ name: String, checkpoint: String, scenario: () async throws -> Void) async throws {
    try await open(checkpoint)
    let started = Date()
    try await scenario()
    try await Task.sleep(for: .seconds(1))
    let frames = try await motionFrames(since: started).filter { !$0.browsing && !$0.gesture && $0.cardX < 1 }
    XCTAssertGreaterThan(frames.count, 30, "No motion trace; was the app launched with -lab-motion-trace?")
    let report = ScrollStickReport(frames: frames)
    var motionCounts: [String: Int] = [:]
    for frame in frames { for motion in frame.motions { motionCounts[motion, default: 0] += 1 } }
    let heights = frames.map(\.contentHeight)
    print("scroll-stick \(name) motions \(motionCounts.sorted { $0.key < $1.key }) content \(heights.first ?? 0)→\(heights.last ?? 0) phases \(Set(frames.map(\.phase)))")
    let attachment = XCTAttachment(string: report.summary)
    attachment.name = "scroll-stick-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    print("scroll-stick \(name): \(report.summary.replacingOccurrences(of: "\n", with: "\nscroll-stick   "))")
    XCTAssertEqual(report.distanceGrowths, 0, "\(name): the distance to the bottom grew while pinned:\n\(report.summary)")
    XCTAssertEqual(report.workingReversals, 0, "\(name): the Working row reversed:\n\(report.summary)")
  }
}

/// Per-frame numbers for a pinned streaming reply.
struct ScrollStickReport {
  /// Space between the content's drawn end (the last row's bottom) and the
  /// composer's top, per frame.
  var gaps: [Double] = []
  var workingY: [Double] = []
  var maxGapGrowth = 0.0
  /// Distance from the offset to the list's bottom-most offset, per frame.
  var distances: [Double] = []
  var distanceGrowths = 0
  var maxDistanceGrowth = 0.0
  var workingReversals = 0
  var largestReversal = 0.0
  var detail: [String] = []

  init(frames: [MotionFrame]) {
    var previousFrame: MotionFrame?
    func rows(_ frame: MotionFrame?) -> String {
      guard let frame else { return "-" }
      let tail = frame.rows.filter { $0.alpha > 0.01 }.sorted { $0.y < $1.y }.suffix(3)
      return String(format: "off %.1f ch %.1f ", frame.offset, frame.contentHeight)
        + tail.map { String(format: "%@[%@] y%.1f h%.1f a%.2f", $0.id.suffix(10).description, $0.kind, $0.y, $0.h, $0.alpha) }.joined(separator: " | ")
    }
    var previousGap: Double?
    var previousY: Double?
    var direction = 0.0
    var previousDistance: Double?
    var previous: MotionFrame?
    for frame in frames {
      let distance = max(-frame.insetTop, frame.contentHeight + frame.insetBottom - frame.height) - frame.offset
      distances.append(distance)
      if let previousDistance, distance - previousDistance > 0.5 {
        distanceGrowths += 1
        maxDistanceGrowth = max(maxDistanceGrowth, distance - previousDistance)
        detail.append(String(format: "distance %.1f→%.1f at frame %d motions %@", previousDistance, distance, frame.index, frame.motions.joined(separator: ",")))
      }
      if let previousFrame = previous, frame.motions.isEmpty, abs(frame.offset - previousFrame.offset) > 2 {
        detail.append(String(format: "offset %.1f→%.1f with no motion at frame %d (ch %.1f→%.1f, inset %.1f→%.1f, trailing %.1f→%.1f, events %@)",
          previousFrame.offset, frame.offset, frame.index, previousFrame.contentHeight, frame.contentHeight,
          previousFrame.insetBottom, frame.insetBottom, previousFrame.trailingSpace, frame.trailingSpace,
          frame.events.map { "\($0.name) +\($0.inserted) -\($0.removed)" }.joined(separator: ";")))
        let after = frames.drop { $0.index <= frame.index }.prefix(12)
        detail.append("  next " + after.map { String(format: "%.0f/%.0f/%@", $0.offset, $0.contentHeight, $0.motions.joined(separator: "+")) }.joined(separator: " "))
      }
      previous = frame
      previousDistance = distance
      let visible = frame.rows.filter { $0.alpha > 0.01 && $0.kind != "leaving" }
      guard let last = visible.max(by: { $0.bottom < $1.bottom }) else { continue }
      let gap = frame.visibleBottom - last.bottom
      gaps.append(gap)
      if let previousGap, gap - previousGap > maxGapGrowth {
        maxGapGrowth = gap - previousGap
        detail.append(String(format: "gap %.1f→%.1f at frame %d motions %@", previousGap, gap, frame.index, frame.motions.joined(separator: ",")))
      }
      previousGap = gap
      if let working = frame.rows.first(where: { $0.id == "working" }), working.alpha > 0.5 {
        if let previousY {
          let step = working.y - previousY
          if abs(step) > 0.5 {
            if direction != 0, step * direction < 0 {
              workingReversals += 1
              largestReversal = max(largestReversal, abs(step))
              detail.append(String(format: "working %.1f→%.1f at frame %d motions %@", previousY, working.y, frame.index, frame.motions.joined(separator: ",")))
              detail.append("  before " + rows(previousFrame))
              detail.append("  after  " + rows(frame))
            }
            direction = step
          }
        }
        previousY = working.y
        workingY.append(working.y)
        previousFrame = frame
      } else {
        previousY = nil
        direction = 0
      }
    }
  }

  var summary: String {
    var lines = [String(
      format: "distance max %.1f, grew in %d frames (largest %.1f pt); frames %d, gap min %.1f max %.1f, max gap growth %.1f pt, working samples %d, reversals %d (largest %.1f pt)",
      distances.max() ?? 0, distanceGrowths, maxDistanceGrowth, gaps.count, gaps.min() ?? 0, gaps.max() ?? 0, maxGapGrowth, workingY.count, workingReversals, largestReversal
    )]
    if let low = workingY.min(), let high = workingY.max() {
      lines.append(String(format: "working y %.1f…%.1f", low, high))
    }
    lines += detail.prefix(80)
    return lines.joined(separator: "\n")
  }
}
