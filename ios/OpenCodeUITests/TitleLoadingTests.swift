import XCTest

/// The session title while a read runs (D-48): it breathes once a resume's
/// read has run 350 ms, holds at least 900 ms, and back-to-back reads breathe
/// as one. Against `scripts/session-lab.py`, whose `/lab/latency` holds reads.
@MainActor
final class TitleLoadingTests: SessionLabUITestCase {
  private var title: XCUIElement { app.buttons["session-title"] }

  private func openLab() async throws {
    try await start(
      mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: ["-lab-interface-style", "dark"]
    )
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await Task.sleep(for: .seconds(1))
  }

  /// Leaves the app, holds reads `ms` (and the stream's handshake `eventMs`),
  /// comes back, and samples whether the title reads as syncing for `seconds`.
  private func resume(ms: Int, eventMs: Int = 0, watch seconds: TimeInterval) async throws -> [(at: TimeInterval, syncing: Bool)] {
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .milliseconds(800))
    _ = try await fixture(path: "/lab/latency", body: ["ms": ms, "eventMs": eventMs])
    let start = Date()
    app.activate()
    var samples: [(at: TimeInterval, syncing: Bool)] = []
    while Date().timeIntervalSince(start) < seconds {
      let syncing = (title.value as? String)?.contains("Syncing") == true
      samples.append((Date().timeIntervalSince(start), syncing))
    }
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    return samples
  }

  /// How many separate times the title read as syncing.
  private func cues(_ samples: [(at: TimeInterval, syncing: Bool)]) -> Int {
    zip([false] + samples.map(\.syncing), samples.map(\.syncing)).count { !$0 && $1 }
  }

  /// The brightest pixel of the title's line: its ink at the opacity drawn.
  private func titleInk() throws -> Double {
    let frame = title.frame
    let line = CGRect(x: frame.minX + 18, y: frame.minY + 3, width: frame.width - 36, height: 20)
    let pixels = try app.rgba(in: line)
    return stride(from: 0, to: pixels.count, by: 4).map { offset in
      0.299 * Double(pixels[offset]) + 0.587 * Double(pixels[offset + 1]) + 0.114 * Double(pixels[offset + 2])
    }.max() ?? 0
  }

  /// A quick read never shows the cue.
  func testQuickResumeNeverBreathes() async throws {
    try await openLab()
    let samples = try await resume(ms: 120, watch: 2)
    XCTAssertEqual(cues(samples), 0, "A quick sync shows nothing: \(samples)")
  }

  /// A slow read breathes: the title dims well below its resting ink and
  /// comes back to it once the read ends.
  func testSlowResumeBreathesAndSettlesToFull() async throws {
    try await openLab()
    let resting = try titleInk()
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .milliseconds(800))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 3_000])
    app.activate()
    try await waitUntil(timeout: 5) { (self.title.value as? String)?.contains("Syncing") == true }
    var inks: [Double] = []
    let start = Date()
    while Date().timeIntervalSince(start) < 2.2 { inks.append(try titleInk()) }
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await waitUntil(timeout: 8) { (self.title.value as? String)?.contains("Syncing") != true }
    try await Task.sleep(for: .milliseconds(600))
    let settled = try titleInk()
    XCTAssertLessThan(inks.min() ?? 255, resting * 0.75, "The title breathes down while syncing: \(inks), resting \(resting)")
    XCTAssertEqual(settled, resting, accuracy: resting * 0.05, "and comes back to full")
  }

  /// Switching to another session while the title breathes shows that
  /// session's title at once, and keeps showing it while its own read
  /// breathes: the old title never carries over.
  func testSwitchingMidBreathShowsTheNewSessionsTitle() async throws {
    try await openLab()
    _ = try await fixture(path: "/lab/other-session", body: ["action": "add"])
    try await Task.sleep(for: .seconds(1))
    try await switchTo("ses_lab_other_upload")
    try await waitUntil(timeout: 8) { self.title.label.hasPrefix("Upload tests") }
    try await switchTo("ses_approval_root")
    try await waitUntil(timeout: 8) { self.title.label.hasPrefix("Session rendering lab") }
    try await Task.sleep(for: .seconds(1))

    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .milliseconds(800))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 1_500])
    app.activate()
    try await waitUntil(timeout: 5) { (self.title.value as? String)?.contains("Syncing") == true }
    try await switchTo("ses_lab_other_upload")
    let tapped = Date()
    var samples: [(label: String, syncing: Bool)] = []
    while Date().timeIntervalSince(tapped) < 4 {
      samples.append((title.label, (title.value as? String)?.contains("Syncing") == true))
    }
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    XCTAssertTrue(samples.first?.label.hasPrefix("Upload tests") == true, "The switch shows the new title at once: \(samples)")
    XCTAssertTrue(samples.contains { $0.syncing }, "The new session's read breathes: \(samples)")
    XCTAssertTrue(samples.allSatisfy { $0.label.hasPrefix("Upload tests") }, "and never shows the last session's title: \(samples)")
  }

  private func switchTo(_ sessionID: String) async throws {
    let open = button("Open sessions")
    XCTAssertTrue(open.waitForExistence(timeout: 8))
    open.tapDrawn()
    let row = drawerRow(sessionID)
    try await waitUntil(timeout: 8) { row.exists }
    try await Task.sleep(for: .milliseconds(500))
    row.tapDrawn()
  }

  /// The resume's read ends before the stream connects, so the reconnect
  /// reads again at once: one continuous cue, not two.
  func testBackToBackReadsBreatheAsOne() async throws {
    try await openLab()
    let samples = try await resume(ms: 300, eventMs: 800, watch: 3.5)
    XCTAssertEqual(cues(samples), 1, "Back-to-back reads keep one cue: \(samples)")
  }

  /// D-54: each title loading style draws its own look while a slow read
  /// runs. Metal effects drew nothing on the title's glass, so D-54's first
  /// recordings showed every style as a plain dim.
  func testEachLoadingStyleDrawsItsOwnLook() async throws {
    let styles = ProcessInfo.processInfo.environment["TITLE_LOOK_STYLES"]?.split(separator: ",").map(String.init)
    for style in styles ?? ["breathing", "shimmer", "phosphor", "wave"] {
      try await start(
        mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab",
        launchArguments: ["-lab-interface-style", "dark", "-lab-title-loading-style", style]
      )
      try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
      try await Task.sleep(for: .seconds(1))
      let rest = try TitleLook.measure(title, in: app)
      XCUIDevice.shared.press(.home)
      try await Task.sleep(for: .milliseconds(800))
      _ = try await fixture(path: "/lab/latency", body: ["ms": 4_000])
      app.activate()
      try await waitUntil(timeout: 5) { (self.title.value as? String)?.contains("Syncing") == true }
      try await Task.sleep(for: .milliseconds(400))
      let look = try sampleTitleLook(title, rest: rest, for: 2.4)
      _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
      print("TITLE-LOOK \(style): \(look)")
      look.expect(style)
    }
  }

  /// Under Reduce Motion, a slow read eases to a steady dim and returns to full.
  func testReduceMotionDimsSteadilyAndSettlesToFull() async throws {
    try await start(
      mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: ["-lab-interface-style", "dark", "-lab-reduce-motion", "YES"]
    )
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await Task.sleep(for: .seconds(1))
    let resting = try titleInk()
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .milliseconds(800))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 2_500])
    app.activate()
    try await waitUntil(timeout: 5) { (self.title.value as? String)?.contains("Syncing") == true }
    try await Task.sleep(for: .milliseconds(500))
    let dimmed = try titleInk()
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await waitUntil(timeout: 8) { (self.title.value as? String)?.contains("Syncing") != true }
    try await Task.sleep(for: .milliseconds(600))
    let settled = try titleInk()
    XCTAssertLessThan(dimmed, resting * 0.75, "Reduce Motion dims the title while syncing: dimmed \(dimmed), resting \(resting)")
    XCTAssertEqual(settled, resting, accuracy: resting * 0.05, "and restores full ink when done")
  }
}

/// One frame of the title's line while it loads, measured from the screen:
/// each D-54 style has its own mark (Breathing dims evenly, Shimmer and Letter
/// Wave move light across it, Phosphor tints it), so a recording can prove
/// which style drew rather than trust the option it asked for.
struct TitleLook {
  /// The brightest pixel's luminance: the ink at the opacity drawn.
  var ink: Double
  /// Mean max−min channel spread over the glyphs: how tinted they are.
  var chroma: Double
  /// Ink across the line in 12 columns, above the background, as fractions of the brightest.
  var profile: [Double]

  /// The largest change in how ink spreads across the line from `rest`: an
  /// even dim leaves it, a moving highlight or wave doesn't.
  func spread(from rest: TitleLook) -> Double {
    zip(profile, rest.profile).map { abs($0 - $1) }.max() ?? 0
  }

  static func measure(_ title: XCUIElement, in app: XCUIApplication) throws -> TitleLook {
    let frame = title.frame
    let line = CGRect(x: frame.minX + 18, y: frame.minY + 2, width: frame.width - 36, height: 22)
    let pixels = try app.rgba(in: line)
    let count = pixels.count / 4
    // The crop's pixel rows: the divisor of the pixel count nearest the line's shape.
    let estimate = (Double(count) * Double(line.height) / Double(line.width)).squareRoot()
    let rows = (max(1, Int(estimate) - 4)...Int(estimate) + 4)
      .filter { count % $0 == 0 }
      .min { abs(Double($0) - estimate) < abs(Double($1) - estimate) } ?? max(1, Int(estimate))
    let columns = max(1, count / rows)
    var luminance = [Double](repeating: 0, count: count)
    var spreadSum = 0.0, spreadCount = 0.0
    for i in 0..<count {
      let r = Double(pixels[i * 4]), g = Double(pixels[i * 4 + 1]), b = Double(pixels[i * 4 + 2])
      luminance[i] = 0.299 * r + 0.587 * g + 0.114 * b
    }
    let sorted = luminance.sorted()
    let background = sorted[count / 10]
    let ink = sorted.last ?? 0
    for i in 0..<count where luminance[i] > background + 50 {
      let r = Double(pixels[i * 4]), g = Double(pixels[i * 4 + 1]), b = Double(pixels[i * 4 + 2])
      spreadSum += max(r, g, b) - min(r, g, b)
      spreadCount += 1
    }
    var profile: [Double] = []
    for bin in 0..<12 {
      let x0 = bin * columns / 12, x1 = max(x0 + 1, (bin + 1) * columns / 12)
      var column: [Double] = []
      for y in 0..<rows { for x in x0..<x1 where y * columns + x < count { column.append(luminance[y * columns + x]) } }
      column.sort()
      let top = column.suffix(max(1, column.count / 10))
      profile.append(max(0, top.reduce(0, +) / Double(top.count) - background))
    }
    let peak = max(1, profile.max() ?? 1)
    return TitleLook(ink: ink, chroma: spreadCount > 0 ? spreadSum / spreadCount : 0, profile: profile.map { $0 / peak })
  }
}

/// What a loading title's samples show, against the title at rest.
struct TitleLookSummary: CustomStringConvertible {
  var restInk: Double
  var minInk: Double
  var chromaRise: Double
  var spread: Double

  init(rest: TitleLook, samples: [TitleLook]) {
    restInk = rest.ink
    minInk = samples.map(\.ink).min() ?? rest.ink
    chromaRise = (samples.map(\.chroma).max() ?? rest.chroma) - rest.chroma
    spread = samples.map { $0.spread(from: rest) }.max() ?? 0
  }

  var description: String {
    String(format: "ink %.0f→%.0f, tint +%.1f, spread %.2f", restInk, minInk, chromaRise, spread)
  }

  /// Fails unless the samples carry `style`'s mark (`nil` is Today: Breathing).
  func expect(_ style: String?, file: StaticString = #filePath, line: UInt = #line) {
    switch style ?? "breathing" {
    case "breathing":
      XCTAssertLessThan(minInk, restInk * 0.85, "Breathing dims the title: \(self)", file: file, line: line)
      XCTAssertLessThan(chromaRise, 6, "Breathing doesn't tint: \(self)", file: file, line: line)
      XCTAssertLessThan(spread, 0.15, "Breathing dims the whole line evenly: \(self)", file: file, line: line)
    case "phosphor":
      XCTAssertGreaterThan(chromaRise, 10, "Phosphor Pulse tints the title: \(self)", file: file, line: line)
    case "shimmer", "wave":
      XCTAssertGreaterThan(spread, 0.25, "\(style!) moves light across the title: \(self)", file: file, line: line)
    default:
      XCTFail("Unknown title loading style \(style!)", file: file, line: line)
    }
  }
}

extension SessionLabUITestCase {
  /// Samples the loading title for `seconds` against its look at `rest`.
  func sampleTitleLook(_ title: XCUIElement, rest: TitleLook, for seconds: TimeInterval) throws -> TitleLookSummary {
    var samples: [TitleLook] = []
    let start = Date()
    while Date().timeIntervalSince(start) < seconds { samples.append(try TitleLook.measure(title, in: app)) }
    return TitleLookSummary(rest: rest, samples: samples)
  }
}

/// The title's loading look for `scripts/lab-compare.sh`, unchanged on both
/// builds: a session coming back with a slow read, a quick one, back-to-back
/// reads, then Auto Rename.
@MainActor
final class TitleLoadingCompareTests: SessionLabUITestCase {
  override func setUp() async throws {
    guard LabCompare.isRecording else { throw XCTSkip("Recorded by scripts/lab-compare.sh") }
    try await super.setUp()
  }

  private var title: XCUIElement { app.buttons["session-title"] }

  /// Out of the app and back, with reads held `ms` and the stream's handshake `eventMs`.
  /// Marked as it leaves: the marker only draws in the app, and not while
  /// activation zooms it in.
  private func resume(ms: Int, eventMs: Int = 0, hold: TimeInterval) async throws {
    try await markSyncPoint(.now)
    try await Task.sleep(for: .milliseconds(300))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .milliseconds(900))
    _ = try await fixture(path: "/lab/latency", body: ["ms": ms, "eventMs": eventMs])
    app.activate()
    try await Task.sleep(for: .seconds(hold))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    try await Task.sleep(for: .seconds(1))
  }

  /// D-54's options, Today beside one style on the same build:
  /// `--test TitleLoadingCompareTests/testTitleLoadingOptions --env
  /// LAB_COMPARE_AFTER_TITLE_STYLE=<style>` gives the after side that style
  /// and leaves the before side at Today. A long sync, then Auto Rename; the
  /// look is measured on screen during the sync, so each side proves its style.
  func testTitleLoadingOptions() async throws {
    let afterStyle = ProcessInfo.processInfo.environment["LAB_COMPARE_AFTER_TITLE_STYLE"]
    let style = LabCompare.side == "after" ? afterStyle : nil
    try await start(
      mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab",
      launchArguments: style.map { ["-lab-title-loading-style", $0] } ?? []
    )
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await waitUntilStill([title])
    try await Task.sleep(for: .seconds(1))
    let rest = try TitleLook.measure(title, in: app)

    // A slow sync: reads held 4.5 s.
    try await markSyncPoint(.now)
    try await Task.sleep(for: .milliseconds(300))
    XCUIDevice.shared.press(.home)
    try await Task.sleep(for: .milliseconds(900))
    _ = try await fixture(path: "/lab/latency", body: ["ms": 4_500])
    app.activate()
    try await waitUntil(timeout: 5) { (self.title.value as? String)?.contains("Syncing") == true }
    try await Task.sleep(for: .milliseconds(500))
    let look = try sampleTitleLook(title, rest: rest, for: 2.5)
    try await waitUntil(timeout: 8) { (self.title.value as? String)?.contains("Syncing") != true }
    _ = try await fixture(path: "/lab/latency", body: ["ms": 0])
    print("TITLE-LOOK \(LabCompare.side ?? "-") \(style ?? "today"): \(look)")
    look.expect(style)
    try await Task.sleep(for: .seconds(1.2))

    // Auto Rename: the lab takes 2 s to write the title.
    try await markSyncPoint()
    let menu = app.buttons["session-menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    menu.tapDrawn()
    let rename = app.buttons["Rename"]
    XCTAssertTrue(rename.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    try await markSyncPoint()
    rename.tapDrawn()
    let auto = app.buttons["Auto Rename"]
    XCTAssertTrue(auto.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    try await markSyncPoint()
    auto.tapDrawn()
    try await waitUntil(timeout: 8) { self.title.label.hasPrefix("Fix the flaky upload test") }
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }

  func testTitleLoading() async throws {
    try await start(mode: "complete", expectsReview: false, sessionTitle: "Session rendering lab")
    try await waitUntil(timeout: 10) { self.title.label.hasPrefix("Session rendering lab") }
    try await waitUntilStill([title])
    try await Task.sleep(for: .seconds(1))

    try await resume(ms: 1_500, hold: 3)
    // Two reads in a row at 90 ms: about 200 ms, past today's 150 ms delay.
    try await resume(ms: 90, hold: 1.5)
    try await resume(ms: 300, eventMs: 800, hold: 3)

    // Auto Rename: the lab takes 2 s to write the title.
    try await markSyncPoint()
    let menu = app.buttons["session-menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    menu.tapDrawn()
    let rename = app.buttons["Rename"]
    XCTAssertTrue(rename.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    try await markSyncPoint()
    rename.tapDrawn()
    let auto = app.buttons["Auto Rename"]
    XCTAssertTrue(auto.waitForExistence(timeout: 5))
    try await Task.sleep(for: .milliseconds(600))
    try await markSyncPoint()
    auto.tapDrawn()
    try await waitUntil(timeout: 8) { self.title.label.hasPrefix("Fix the flaky upload test") }
    try await Task.sleep(for: .seconds(1.5))
    try await markSyncEnd()
  }
}
