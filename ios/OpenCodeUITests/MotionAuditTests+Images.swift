import Foundation
import XCTest

/// Images arriving in the transcript: tool rows, named images with previews,
/// bentos, and how soon each image's shape is known on fast and slow links.
extension MotionAuditTests {
  /// A read tool's images arriving in its row.
  func testImagesArriveInAToolRow() async throws {
    try await audit("tool-images") {
      try await self.open("long", $0)
    } scenario: {
      _ = try await self.fixture(path: "/lab/live-tool", body: ["durationMs": 2500, "withImage": true])
      try await self.waitForLabStreamToEnd(timeout: 20)
      try await Task.sleep(for: .seconds(2.5))
    }
  }

  /// Named images in a reply, audited from just after the opening lands (the
  /// opening itself, a catch-up of tall rows, is the list's own and audited by
  /// the opening scenarios): previews whose pixels land fast, trickle in, or take 10 s at the
  /// shape their header gave, one outside the project loaded by a tap, and
  /// then a new reply naming images never seen, on a 50 ms link: each held out
  /// until its shape is known and entering once at its size, and one on a
  /// server that answers nothing for 3 s standing in at a guessed shape
  /// before taking its own.
  func testNamedImagesWithPreviewsOn() async throws {
    var replied = Date()
    try await audit("images-on", auditsSetup: false) {
      try await self.open("images", $0, landedOn: "The palette notes")
    } scenario: {
      try await Task.sleep(for: .seconds(11))
      let outside = self.app.buttons["agent-image-outside"]
      if outside.exists, outside.isHittable {
        outside.tapDrawn()
      } else {
        XCTFail("No Tap to load card on screen")
      }
      try await Task.sleep(for: .seconds(2))
      replied = Date()
      _ = try await self.fixture(path: "/lab/files", body: ["latencyMs": 50])
      _ = try await self.fixture(path: "/lab/image-reply", body: [:])
      try await Task.sleep(for: .seconds(5))
    }
    _ = try await shapeLatency(since: replied, name: "50ms")
  }

  /// Opening a session whose replies name images, Image Previews on: their
  /// shapes arrive while it opens (one only at the 700 ms deadline, above the
  /// screen), and the reader stays on the end throughout.
  func testOpeningASessionWithImagePreviews() async throws {
    try await audit("images-opening") {
      try await self.open("images", $0)
    } scenario: {
      try await Task.sleep(for: .seconds(1))
      XCTAssertFalse(self.button("Scroll to latest").exists, "Still following after the images entered")
    }
  }

  /// The image comparison's timing: fresh replies 3 s after the session
  /// opens (on 50 ms, then 180 ms), while its own slow reads still hold
  /// every pixel slot.
  func testFreshImagesSoonAfterOpening() async throws {
    try await audit("images-soon", auditsSetup: false) {
      try await self.open("images", $0, landedOn: "The palette notes")
    } scenario: {
      try await Task.sleep(for: .seconds(2.5))
      for latency in [50, 180] {
        _ = try await self.fixture(path: "/lab/files", body: ["latencyMs": latency])
        _ = try await self.fixture(path: "/lab/image-reply", body: [:])
        try await Task.sleep(for: .seconds(5))
      }
    }
  }

  /// A reply naming images never seen arrives on a 180 ms link: the same
  /// motion, and the time each image's shape took (a header probe), attached.
  func testNamedImagesOnASlowLink() async throws {
    var started = Date()
    try await audit("images-slow-link", auditsSetup: false) {
      try await self.open("images", $0, landedOn: "The palette notes")
    } scenario: {
      started = Date()
      _ = try await self.fixture(path: "/lab/files", body: ["latencyMs": 180])
      _ = try await self.fixture(path: "/lab/image-reply", body: [:])
      try await Task.sleep(for: .seconds(5))
    }
    let (probes, overdue, summary) = try await shapeLatency(since: started, name: "180ms")
    // Of the three new images, only the one on the 3 s server needs a placeholder.
    XCTAssertLessThanOrEqual(overdue, 1, summary)
    // The other two have their shapes well inside the 700 ms deadline.
    XCTAssertGreaterThanOrEqual(probes.filter { $0 < 700 }.count, 2, summary)
  }

  /// Round 3's bentos (R-72) on a fast link: a reply naming four images
  /// never seen, then one naming three, each opening its row on the spring
  /// through the soft edge with its tiles at their final frames: no pops,
  /// snaps or reversals on the rows or the tiles.
  func testImageBentoOnAFastLink() async throws {
    try await audit("images-bento-fast", auditsSetup: false, checksImages: true) {
      try await self.open("images-bento", $0, landedOn: "Here are all 6")
      // The opening's own galleries settle first (`testOpeningASessionWithImagePreviews`).
      try await Task.sleep(for: .seconds(2))
    } scenario: {
      _ = try await self.fixture(path: "/lab/files", body: ["latencyMs": 20])
      for count in [4, 3] {
        _ = try await self.fixture(path: "/lab/image-reply", body: ["count": count])
        try await Task.sleep(for: .seconds(3))
      }
    }
  }

  /// The same on a cellular link (350 ms round trips, 250 KB/s): six images,
  /// whose shapes take a header probe each and whose pixels land late.
  func testImageBentoOnACellularLink() async throws {
    try await audit("images-bento-cellular", auditsSetup: false, checksImages: true) {
      try await self.open("images-bento", $0, landedOn: "Here are all 6")
      // The opening's own galleries settle first (`testOpeningASessionWithImagePreviews`).
      try await Task.sleep(for: .seconds(2))
    } scenario: {
      _ = try await self.fixture(path: "/lab/files", body: ["latencyMs": 350, "bytesPerSecond": 250_000])
      _ = try await self.fixture(path: "/lab/image-reply", body: ["count": 6])
      try await Task.sleep(for: .seconds(6))
    }
  }

  /// Image tiles (the trace's `image` boxes) never pop in or out mid-screen,
  /// never change size or jump inside their row once laid out, and neither
  /// they nor the rows' heights move back on themselves: an image row only
  /// ever opens, and its tiles only ever ride the view.
  nonisolated static func imageFindings(in frames: [MotionFrame], reverseAt reverse: Double = 2) -> [MotionFinding] {
    var findings: [MotionFinding] = []
    let start = frames.first?.wall ?? 0
    func finding(_ kind: MotionFinding.Kind, _ frame: MotionFrame, _ id: String, _ detail: String) {
      findings.append(MotionFinding(kind: kind, frame: frame.index, time: frame.wall - start, rows: [id], detail: detail))
    }
    /// Per series: the travel of the current run and of the run before it,
    /// and when it last moved. One motion ends at a rest of 200 ms: a later
    /// one the other way is another motion, not a turn.
    var travel: [String: (run: Double, previous: Double, wall: Int)] = [:]
    func track(_ key: String, _ step: Double, _ frame: MotionFrame, _ label: String) {
      guard abs(step) >= 0.01 else { return }
      var state = travel[key] ?? (0, 0, frame.wall)
      if frame.wall - state.wall > 200 { state = (0, 0, frame.wall) }
      state.wall = frame.wall
      if state.run == 0 || step.sign == state.run.sign {
        state.run += step
      } else {
        state.previous = state.run
        state.run = step
      }
      if abs(state.previous) >= reverse, abs(state.run) >= reverse {
        finding(.reversal, frame, key, String(format: "%@ moved %.1f pt, then %.1f pt back", label, state.previous, state.run))
        state.previous = 0
      }
      travel[key] = state
    }
    var previous: MotionFrame?
    for frame in frames {
      defer { previous = frame }
      // A finger owns the view: its motion is the reader's.
      guard !frame.gesture, let before = previous, !before.gesture else {
        travel = [:]
        continue
      }
      let tiles = Dictionary(frame.boxes.filter { $0.kind == "image" }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      let earlier = Dictionary(before.boxes.filter { $0.kind == "image" }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      func inside(_ box: MotionFrame.Box, _ frame: MotionFrame) -> Bool {
        box.y > frame.visibleTop + 20 && box.y + box.h < frame.visibleBottom - 20
      }
      for (id, tile) in tiles {
        guard let was = earlier[id] else {
          if tile.alpha >= 0.9, inside(tile, frame) { finding(.popIn, frame, id, String(format: "image tile drawn at once at y %.0f, %.0f × %.0f", tile.y, tile.w, tile.h)) }
          continue
        }
        if abs(tile.w - was.w) > 0.5 || abs(tile.h - was.h) > 0.5 {
          finding(.snap, frame, id, String(format: "image tile reshaped %.0f × %.0f → %.0f × %.0f", was.w, was.h, tile.w, tile.h))
        }
        let row = frame.rows.first { tile.y >= $0.y - 0.5 && tile.y < $0.bottom }
        let rowBefore = row.flatMap { before.row($0.id) }
        if let row, let rowBefore, abs((tile.y - row.y) - (was.y - rowBefore.y)) > 24 {
          finding(.snap, frame, id, String(format: "image tile jumped %.0f pt in its row", (tile.y - row.y) - (was.y - rowBefore.y)))
        }
        track(id, tile.y - was.y, frame, "image tile")
      }
      for (id, was) in earlier where tiles[id] == nil {
        if was.alpha >= 0.9, inside(was, before) { finding(.popOut, frame, id, String(format: "image tile gone at once from y %.0f", was.y)) }
      }
      for row in frame.rows {
        if let was = before.row(row.id) { track("height:" + row.id, row.h - was.h, frame, "row height") }
      }
    }
    return findings
  }

  /// The header probes since `start`, attached: their times, and how many
  /// images needed a placeholder.
  private func shapeLatency(since start: Date, name: String) async throws -> (probes: [Int], overdue: Int, summary: String) {
    let (_, raw, _) = try await motionFrames(since: start)
    let events = raw.flatMap { $0["e"] as? [[String: Any]] ?? [] }
    let probes = events.filter { $0["n"] as? String == "image-probe" }.compactMap { $0["ms"] as? Int }.sorted()
    let shapes = events.filter { $0["n"] as? String == "image-shape" }
    let late = shapes.filter { $0["late"] as? Bool == true }.count
    let overdue = events.filter { $0["n"] as? String == "image-overdue" }.count
    let summary = "\(name): probes \(probes.count): \(probes.map(String.init).joined(separator: ", ")) ms; shapes \(shapes.count), after a placeholder \(late); placeholders \(overdue)"
    let attachment = XCTAttachment(string: summary)
    attachment.name = "image-shape-latency-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
    return (probes, overdue, summary)
  }
}
