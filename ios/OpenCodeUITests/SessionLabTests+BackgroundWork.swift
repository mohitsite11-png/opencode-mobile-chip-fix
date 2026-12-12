import Foundation
import XCTest
import UIKit

extension SessionLabTests {
  /// The capsule's glass becomes the panel's and back: one shape whose
  /// frames, as `-lab-glass-trace` follows them, start on the capsule and
  /// end on the panel, then return.
  func testBackgroundWorkCapsuleMorphsIntoThePanel() async throws {
    for appearance in ["light", "dark"] {
      try await startLab("background-work", launchArguments: interfaceStyleArguments(appearance) + ["-lab-glass-trace"])
      let capsule = app.buttons["background-activity"]
      XCTAssertTrue(capsule.waitForExistence(timeout: 8))
      try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
      // The capsule resizes to its new label; measure it once it rests.
      try await waitUntilStill([capsule])
      let pill = capsule.frame
      let trace = app.descendants(matching: .any)["background-work-glass-trace"]
      capture("background-work-capsule-\(appearance)")

      tap(capsule)
      // Accessibility queries stall the app's main thread, and with it the
      // trace's display link: keep out of the way while the glass grows.
      try await Task.sleep(for: .seconds(1.2))
      let panel = app.descendants(matching: .any)["background-work-panel"]
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 3) { self.morph("open", in: trace)?.count ?? 0 > 0 }
      let opened = try XCTUnwrap(morph("open", in: trace), "No open trace")
      let target = panel.frame
      let openTrace = XCTAttachment(string: "pill \(pill) panel \(target)\n\(trace.value as? String ?? "")")
      openTrace.name = "glass-open-trace-\(appearance)"
      openTrace.lifetime = .keepAlways
      add(openTrace)
      assertGrows(opened, from: pill, to: target, appearance: appearance)
      XCTAssertEqual(target.minX, app.windows.firstMatch.frame.minX + 20, accuracy: 2)
      assertRooted(opened, target: target, on: pill, appearance: appearance)
      XCTAssertGreaterThan(try app.inkFraction(in: app.buttons["background-shell-sh_lab_dev"].frame), 0.005)
      capture("background-work-panel-\(appearance)")

      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await Task.sleep(for: .seconds(1.2))
      try await waitUntil(timeout: 3) { !panel.exists }
      try await waitUntil(timeout: 3) { self.morph("close", in: trace)?.count ?? 0 > 0 }
      let closed = try XCTUnwrap(morph("close", in: trace), "No close trace")
      assertGrows(Array(closed.reversed()), from: pill, to: target, appearance: appearance)
      try await waitUntil(timeout: 2) { capsule.isHittable }
      try await waitUntilStill([capsule])
      XCTAssertEqual(capsule.frame, pill)
      XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005, "The capsule is back")
      let attachment = XCTAttachment(string: trace.value as? String ?? "")
      attachment.name = "glass-morph-trace-\(appearance)"
      attachment.lifetime = .keepAlways
      add(attachment)

      // Opened from the keyboard, the composer settles while the glass grows.
      tap(answerField(named: "Message"))
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
      tap(capsule)
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      try await waitUntil(timeout: 3) { !self.app.keyboards.firstMatch.exists }
      // The composer and the glass follow the keyboard down; compare at rest.
      try await waitUntilStill([panel])
      XCTAssertEqual(panel.frame.minX, target.minX, accuracy: 2)
      XCTAssertEqual(panel.frame.maxY, target.maxY, accuracy: 2)
      // The glass came down with it: the panel's rows are drawn where the
      // panel rests. (The trace can't follow the glass here: the keyboard
      // carries it farther in a frame than the trace's step.)
      XCTAssertGreaterThan(try app.inkFraction(in: app.buttons["background-shell-sh_lab_dev"].frame), 0.005, "The glass follows the composer down")
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await waitUntil(timeout: 3) { !panel.exists }
    }
  }

  /// Under Reduce Motion the panel and capsule cross-fade in place: no glass
  /// travels between them.
  func testBackgroundWorkCrossFadesUnderReduceMotion() async throws {
    try await startLab("background-work", launchArguments: interfaceStyleArguments("dark") + ["-lab-glass-trace", "-lab-reduce-motion", "YES"])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
    try await waitUntilStill([capsule])
    let pill = capsule.frame
    let trace = app.descendants(matching: .any)["background-work-glass-trace"]
    tap(capsule)
    let panel = app.descendants(matching: .any)["background-work-panel"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    try await waitUntil(timeout: 3) { (trace.value as? String ?? "").contains("open:") }
    XCTAssertFalse((morph("open", in: trace) ?? []).isEmpty, "The glass was traced")
    for frame in morph("open", in: trace) ?? [] {
      XCTAssertLessThan(frame.height, pill.height + 8, "Glass grew out of the capsule under Reduce Motion: \(frame)")
    }
    XCTAssertEqual(panel.frame.minX, app.windows.firstMatch.frame.minX + 20, accuracy: 2)
    XCTAssertEqual(panel.frame.maxY, pill.maxY - Self.capsuleInset, accuracy: 1, "The panel stands on the capsule's bottom")
    capture("background-work-panel-reduce-motion")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
    try await waitUntil(timeout: 3) { !panel.exists }
    try await waitUntil(timeout: 2) { capsule.isHittable }
    try await waitUntilStill([capsule])
    XCTAssertEqual(capsule.frame, pill)
    XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005, "The capsule is back")
  }

  /// Work that ends with the panel open, or while it shrinks back, leaves
  /// nothing standing in for the capsule: the glass fades where it is and
  /// the capsule shows again when work returns.
  func testBackgroundWorkEndingClosesThePanel() async throws {
    for midClose in [false, true] {
      let capsule = try await openBackgroundWorkLab()
      let pill = capsule.frame
      tap(capsule)
      let panel = app.descendants(matching: .any)["background-work-panel"]
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      if midClose {
        // The fixture ends the work the moment the app reports the close.
        _ = try await fixture(path: "/lab/background-work", body: ["end": "onMark", "mark": "background_work_close"])
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      } else {
        _ = try await fixture(path: "/lab/background-work", body: ["end": "now"])
      }
      try await waitUntil(timeout: 5) { !panel.exists && !capsule.exists }
      try await waitUntil(timeout: 3) { self.backgroundWorkStages().last == "closed" }
      // Without a capsule to land in, the panel's glass leaves in place
      // (`fade`), its frame and rows kept until it has gone.
      let expected = midClose ? ["panel", "capsule", "fade", "closed"] : ["panel", "fade", "capsule", "closed"]
      XCTAssertEqual(Array(backgroundWorkStages().suffix(expected.count)), expected, "\(backgroundWorkStages())")
      capture("background-work-ended-\(midClose ? "mid-close" : "open")")

      // Work returns: the capsule is back, visible, and opens again.
      _ = try await fixture(path: "/lab/select", body: ["checkpoint": "background-work"])
      XCTAssertTrue(capsule.waitForExistence(timeout: 8))
      try await waitUntil(timeout: 3) { capsule.isHittable }
      XCTAssertEqual(capsule.frame.minY, pill.minY, accuracy: 1)
      XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005, "The capsule shows again")
      tap(capsule)
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await waitUntil(timeout: 3) { !panel.exists && self.backgroundWorkStages().last == "closed" }
    }
  }

  /// Opening a subagent from the panel pushes it mid-close; the subagent's
  /// own background work starts from a closed, unmeasured panel of its own.
  func testSessionSwitchMidCloseResetsTheBackgroundWorkPanel() async throws {
    let capsule = try await openBackgroundWorkLab()
    tap(capsule)
    let panel = app.descendants(matching: .any)["background-work-panel"]
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    let rootPanel = panel.frame
    tap(app.buttons["background-subagent-ses_approval_child"])
    XCTAssertTrue(app.buttons["subagent-back"].waitForExistence(timeout: 5))
    try await waitUntil(timeout: 8) { capsule.exists && capsule.label == "1 shell" }
    try await waitUntil(timeout: 3) { capsule.isHittable }
    // A screen of its own: its panel never opened, so it has no stages yet.
    XCTAssertFalse(backgroundWorkStages().contains("panel"), "\(backgroundWorkStages())")
    XCTAssertGreaterThan(try app.inkFraction(in: capsule.frame), 0.005, "The subagent's capsule shows")
    capture("background-work-switched-session")

    let childPill = capsule.frame
    tap(capsule)
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["background-shell-sh_lab_child"].waitForExistence(timeout: 3))
    XCTAssertFalse(app.buttons["background-shell-sh_lab_dev"].exists)
    try await Task.sleep(for: .seconds(0.6))
    // The panel still stands on the capsule's bottom.
    XCTAssertEqual(panel.frame.maxY, childPill.maxY - Self.capsuleInset, accuracy: 1)
    XCTAssertLessThan(panel.frame.height, rootPanel.height - 40, "Measured for its own rows, not the last session's")
    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
    try await waitUntil(timeout: 3) { !panel.exists && self.backgroundWorkStages().last == "closed" }
  }

  /// Not a check: drives the panel open and closed with five subagents, in
  /// dark mode, while a script records the simulator. `TEST_RUNNER_BGWORK_RECORD`
  /// is the animation slow-down (1 for real time); lab marks bracket the takes.
  func testRecordBackgroundWorkOpenAndClose() async throws {
    guard let factor = ProcessInfo.processInfo.environment["BGWORK_RECORD"].flatMap(Double.init) else {
      throw XCTSkip("Recording only")
    }
    let slow = factor > 1 ? ["-UIAnimationDragCoefficient", String(factor)] : []
    try await startLab("background-work", launchArguments: interfaceStyleArguments("dark") + slow)
    _ = try await fixture(path: "/lab/background-work", body: ["subagents": 5, "shells": false])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "5 subagents" }
    try await waitUntilStill([capsule])
    try await Task.sleep(for: .seconds(1))
    // Lab marks answer 204, which `fixture` rejects.
    let mark: (String) async throws -> Void = { name in
      var request = URLRequest(url: try XCTUnwrap(URL(string: self.serverURL + "/lab/mark")))
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "t": Date().timeIntervalSince1970 * 1000])
      _ = try await URLSession.shared.data(for: request)
    }
    try await mark("bgwork_record_start")
    let panel = app.descendants(matching: .any)["background-work-panel"]
    for _ in 0..<2 {
      tap(capsule)
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      try await Task.sleep(for: .seconds(1.4 * factor))
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await waitUntil(timeout: 5) { !panel.exists }
      try await Task.sleep(for: .seconds(1.4 * factor))
    }
    try await mark("bgwork_record_end")
  }

  /// The capsule and the panel are one piece of Liquid Glass: opening and
  /// closing, every frame shows glass where the morph happens, never less
  /// than half the capsule's own (no frame where the glass leaves and comes
  /// back), and the glass settles on the panel, then back on the capsule.
  /// The orbs and shell glyphs keep moving through both morphs. Five
  /// subagents, opened after the panel last showed different work, then
  /// again unchanged.
  func testBackgroundWorkGlassStaysThroughTheMorph() async throws {
    try await startLab("background-work", launchArguments: interfaceStyleArguments("dark") + ["-lab-glass-trace"])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
    try await waitUntilStill([capsule])
    let trace = app.descendants(matching: .any)["background-work-glass-trace"]
    let panel = app.descendants(matching: .any)["background-work-panel"]
    var report: [String] = []
    var failures: [String] = []

    func morph(_ take: String) async throws {
      try await waitUntilStill([capsule])
      let pill = capsule.frame
      let glass = pill.insetBy(dx: 0, dy: Self.capsuleInset)
      try await markSyncPoint()
      tap(capsule)
      // Accessibility queries stall the app's main thread, and with it the
      // trace's display link: keep out of the way while the glass grows.
      try await Task.sleep(for: .seconds(2.2))
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      let target = panel.frame
      let value = { trace.value as? String ?? "" }
      let opened = try XCTUnwrap(GlassMotion.frames("open", in: value()), "No open trace")
      let openCoverage = GlassMotion.coverage("open", in: value())
      let openGlyphs = GlassMotion.glyphs("open", in: value())
      try await markSyncPoint()
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await Task.sleep(for: .seconds(2.2))
      try await waitUntil(timeout: 3) { !panel.exists }
      let closed = try XCTUnwrap(GlassMotion.frames("close", in: value()), "No close trace")
      let closeCoverage = GlassMotion.coverage("close", in: value())
      let closeGlyphs = GlassMotion.glyphs("close", in: value())
      for (phase, glyphs) in [("open", openGlyphs), ("close", closeGlyphs)] {
        guard let glyphs else {
          failures.append("\(take) \(phase): no glyph steps traced")
          continue
        }
        report.append("\(take) \(phase) glyphs: the stillest group stepped on \(glyphs.moved) of \(glyphs.callbacks) callbacks, still for \(glyphs.stillMs) ms at most")
        // The orbs never freeze while the glass moves: the longest still
        // stretch is a hitch or two, never the morph's 340 ms.
        if glyphs.stillMs > 150 { failures.append("\(take) \(phase): the orbs held still for \(glyphs.stillMs) ms") }
      }
      for (phase, frames, end, coverage) in [("open", opened, target, openCoverage), ("close", closed, glass, closeCoverage)] {
        report.append("\(take) \(phase) (\(frames.count) frames, pill \(glass), panel \(target), coverage \(coverage.map { "\($0.min) pt² over \($0.frames) frames from \($0.foundAt)" } ?? "none")):")
        report.append("  frames: " + frames.map { f in
          String(format: "%.1f,%.1f,%.1f,%.1f", f.rect.minX, f.rect.minY, f.rect.width, f.rect.height) + (f.time.map { String(format: "@%.1f", $0) } ?? "")
        }.joined(separator: " "))
        report += GlassMotion(frames: frames).edges.map { "  \($0)" }
        guard let coverage else {
          failures.append("\(take) \(phase): no coverage traced")
          continue
        }
        if coverage.foundAt < 0 || coverage.foundAt > 3 { failures.append("\(take) \(phase): the glass was first found on callback \(coverage.foundAt)") }
        if coverage.frames < 30 { failures.append("\(take) \(phase): only \(coverage.frames) frames traced") }
        // The glass followed from one shape to the other: no frame that
        // jumps, no snap into rest, no overshoot past it. (The system draws
        // the morph, and its commits land a frame early or late under load:
        // a speed-up after slowing is reported, not failed, and a landing
        // step fails only past 2 pt.)
        let start = phase == "open" ? glass : target
        if frames.count < 8 { failures.append("\(take) \(phase): only \(frames.count) glass frames followed") }
        if let first = frames.first?.rect, abs(first.width - start.width) > 6 || abs(first.height - start.height) > 6 {
          failures.append("\(take) \(phase): the glass set out from \(first), not \(start)")
        }
        let tolerance = 2 * GlassMotion(frames: frames).precision + 0.5
        for edge in GlassMotion(frames: frames).edges {
          if edge.jump > 0.12 { failures.append("\(take) \(phase) \(edge.name): a frame jumped \(edge.jump)×travel") }
          if edge.snap > max(tolerance, 2) { failures.append("\(take) \(phase) \(edge.name): snapped \(edge.landing) pt into rest") }
          if edge.overshoot > 2 { failures.append("\(take) \(phase) \(edge.name): overshot by \(edge.overshoot) pt") }
        }
        let floor = glass.width * glass.height / 2
        if coverage.min < floor {
          failures.append("\(take) \(phase): a frame showed \(coverage.min) pt² of glass, under half the capsule's \(floor * 2): the glass left mid-morph")
        }
        // Rooted: the bottom-leading corner is the capsule's throughout,
        // give or take the interactive glass's swell under the finger.
        for frame in frames.map(\.rect) where abs(frame.maxY - glass.maxY) > 4 || abs(frame.minX - glass.minX) > 4 {
          failures.append("\(take) \(phase): the glass left the capsule's bottom-leading corner: \(frame)")
          break
        }
        if let last = frames.last?.rect {
          for (a, b, side) in [(last.minY, end.minY, "top"), (last.maxX, end.maxX, "trailing"), (last.maxY, end.maxY, "bottom"), (last.minX, end.minX, "leading")] where abs(a - b) > 1.5 {
            failures.append("\(take) \(phase): the glass's \(side) rests at \(a), not \(b)")
          }
        }
      }
    }

    // The panel measures its rows for one subagent and two shells; then the
    // work changes while it's closed, as subagents come and go.
    try await morph("first")
    _ = try await fixture(path: "/lab/background-work", body: ["subagents": 5, "shells": false])
    try await waitUntil(timeout: 8) { capsule.label == "5 subagents" }
    try await morph("changed")
    try await morph("again")
    try await markSyncEnd()

    let attachment = XCTAttachment(string: report.joined(separator: "\n") + "\n\n" + (trace.value as? String ?? ""))
    attachment.name = "glass-motion"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertTrue(failures.isEmpty, (failures + report.filter { !$0.hasPrefix("  frames:") }).joined(separator: "\n"))
  }

  /// Dragging down on the open background-work panel tracks the finger
  /// (translating and scaling slightly toward the capsule), springs back open
  /// when released above the threshold, and morphs continuously from the
  /// dragged position into the capsule when released past distance or velocity.
  func testBackgroundWorkPanelDragsDownAndMorphsBackIntoCapsule() async throws {
    let isRecording = LabCompare.isRecording
    let isBefore = LabCompare.side == "before"
    let scale = max(0.1, LabCompare.configuredTimeScale)
    let traceArgs = isRecording ? [] : ["-lab-glass-trace"]
    try await startLab("background-work", launchArguments: interfaceStyleArguments("dark") + traceArgs)
    _ = try await fixture(path: "/lab/background-work", body: ["subagents": 5, "shells": false])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "5 subagents" }
    try await waitUntilStill([capsule])
    let pill = capsule.frame
    let glass = pill.insetBy(dx: 0, dy: Self.capsuleInset)
    let trace = app.descendants(matching: .any)["background-work-glass-trace"]
    let panel = app.descendants(matching: .any)["background-work-panel"]
    let origin = app.coordinate(withNormalizedOffset: .zero)
    let capsulePoint = origin.withOffset(CGVector(dx: pill.midX, dy: pill.midY))
    var report: [String] = []
    var failures: [String] = []

    tap(capsule)
    XCTAssertTrue(panel.waitForExistence(timeout: 5))
    try await waitUntilStill([panel])
    let target = panel.frame
    try await Task.sleep(for: .seconds(0.8 / scale))

    // 1. Slow downward drag below the threshold, then release: springs back open.
    let dragStart = origin.withOffset(CGVector(dx: target.midX, dy: target.minY + 44))
    let returnEnd = origin.withOffset(CGVector(dx: target.midX, dy: target.minY + 44 + 42))
    try await markMoment("return", at: .nextTouch, pre: 0.15, post: 1.5)
    dragStart.press(forDuration: 0.06, thenDragTo: returnEnd, withVelocity: .slow, thenHoldForDuration: 0.18)
    try await Task.sleep(for: .seconds(1.5 / scale))
    if !isBefore && !isRecording {
      XCTAssertTrue(panel.exists, "Releasing above the threshold keeps the panel open")
      try await waitUntilStill([panel])
      XCTAssertEqual(panel.frame.minY, target.minY, accuracy: 1.5)
      XCTAssertEqual(panel.frame.maxY, target.maxY, accuracy: 1.5)
      XCTAssertEqual(panel.frame.width, target.width, accuracy: 1.5)
      let value = trace.value as? String ?? ""
      if let dragFrames = GlassMotion.frames("drag", in: value), dragFrames.count >= 8 {
        let lowestMinY = dragFrames.map(\.rect.minY).max() ?? target.minY
        let narrowestWidth = dragFrames.map(\.rect.width).min() ?? target.width
        report.append("return (\(dragFrames.count) frames, peak minY +\(String(format: "%.1f", lowestMinY - target.minY)) pt, min width \(String(format: "%.1f", narrowestWidth)) of \(String(format: "%.1f", target.width))):")
        if lowestMinY < target.minY + 18 {
          failures.append("return: panel top only moved down \(lowestMinY - target.minY) pt during drag")
        }
        if narrowestWidth >= target.width - 0.5 {
          failures.append("return: panel width did not scale down toward capsule (\(narrowestWidth) vs \(target.width))")
        }
        if let first = dragFrames.first?.rect, abs(first.minY - target.minY) > 1.5 {
          failures.append("return: grab jumped from \(target.minY) to \(first.minY)")
        }
        if let last = dragFrames.last?.rect, abs(last.minY - target.minY) > 1.5 || abs(last.width - target.width) > 1.5 {
          failures.append("return: settled at \(last), not \(target)")
        }
        for edge in GlassMotion(frames: dragFrames).edges {
          report.append("  return \(edge)")
          if edge.snap > 1.5 {
            failures.append("return \(edge.name): snapped \(edge.snap) pt into rest")
          }
        }
      } else {
        failures.append("return: missing or short drag trace in \(value)")
      }
    }

    // 2. Drag down past the threshold and release: morphs from the dragged position into the capsule.
    let dismissEnd = origin.withOffset(CGVector(dx: target.midX, dy: target.minY + 44 + 104))
    try await markMoment("dismiss", at: .nextTouch, pre: 0.15, post: 1.6)
    dragStart.press(forDuration: 0.06, thenDragTo: dismissEnd, withVelocity: .default, thenHoldForDuration: 0.12)
    try await Task.sleep(for: .seconds(1.6 / scale))
    if !isRecording {
      try await waitUntil(timeout: 5) { !panel.exists }
      try await waitUntil(timeout: 3) { capsule.isHittable }
      try await waitUntilStill([capsule])
    }
    if !isBefore && !isRecording {
      let value = trace.value as? String ?? ""
      let closeFrames = try XCTUnwrap(GlassMotion.frames("close", in: value), "No close trace on drag dismiss")
      let closeCoverage = GlassMotion.coverage("close", in: value)
      let dragFrames = try XCTUnwrap(GlassMotion.frames("drag", in: value), "No drag trace on drag dismiss")
      report.append("dismiss (\(dragFrames.count) drag frames, \(closeFrames.count) close frames):")
      if let closeFirst = closeFrames.first?.rect {
        if closeFirst.minY < target.minY + 40 {
          failures.append("dismiss: close morph snapped back to \(closeFirst.minY) instead of starting from dragged position (> \(target.minY + 40))")
        }
      }
      if let closeLast = closeFrames.last?.rect {
        for (a, b, side) in [(closeLast.minY, glass.minY, "top"), (closeLast.maxX, glass.maxX, "trailing"), (closeLast.maxY, glass.maxY, "bottom"), (closeLast.minX, glass.minX, "leading")] where abs(a - b) > 1.5 {
          failures.append("dismiss: close \(side) settled at \(a), not \(b)")
        }
      }
      let floor = glass.width * glass.height / 2
      if let closeCoverage, closeCoverage.min < floor {
        failures.append("dismiss: glass coverage dropped to \(closeCoverage.min) pt² (< \(floor))")
      }
      for edge in GlassMotion(frames: closeFrames).edges {
        report.append("  dismiss close \(edge)")
        if edge.snap > 1.5 {
          failures.append("dismiss close \(edge.name): snapped \(edge.snap) pt into rest")
        }
      }
    }

    // 3. Re-open and flick down quickly: velocity dismisses into the capsule.
    capsulePoint.tap()
    if !isRecording {
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      try await waitUntilStill([panel])
    }
    try await Task.sleep(for: .seconds(1.2 / scale))
    let flickEnd = origin.withOffset(CGVector(dx: target.midX, dy: target.minY + 44 + 78))
    try await markMoment("flick", at: .nextTouch, pre: 0.15, post: 1.5)
    dragStart.press(forDuration: 0.04, thenDragTo: flickEnd, withVelocity: .fast, thenHoldForDuration: 0)
    try await Task.sleep(for: .seconds(1.6 / scale))
    if !isRecording {
      try await waitUntil(timeout: 5) { !panel.exists }
      try await waitUntil(timeout: 3) { capsule.isHittable }
    }
    try await markSyncEnd()

    if !isBefore && !isRecording {
      // 4. The capsule is tappable while closing (`stage == .capsule`): tapping it
      // mid-close re-opens the panel instead of being eaten by an overlay.
      tap(capsule)
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      try await waitUntilStill([panel])
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await Task.sleep(for: .milliseconds(100))
      capsulePoint.tap()
      XCTAssertTrue(panel.waitForExistence(timeout: 5), "Tapping the capsule while closing re-opens the panel")
      try await waitUntilStill([panel])

      // 5. Grabbing during the open morph starts at offset 0 with no jump and no stuck drag.
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
      try await waitUntil(timeout: 5) { !panel.exists }
      try await waitUntil(timeout: 3) { capsule.isHittable }
      capsulePoint.tap()
      try await Task.sleep(for: .milliseconds(80))
      dragStart.press(forDuration: 0.04, thenDragTo: returnEnd, withVelocity: .slow, thenHoldForDuration: 0.12)
      try await Task.sleep(for: .seconds(1.2))
      XCTAssertTrue(panel.waitForExistence(timeout: 5))
      try await waitUntilStill([panel])
      XCTAssertEqual(panel.frame.minY, target.minY, accuracy: 1.5, "Drag during open morph settled back without sticking")
      if let openGrabFrames = GlassMotion.frames("drag", in: trace.value as? String ?? ""),
         let first = openGrabFrames.first?.rect {
        if abs(first.minY - target.minY) > 1.5 {
          failures.append("open-grab: jumped from \(target.minY) to \(first.minY) on grab during open morph")
        }
      } else {
        failures.append("open-grab: missing drag trace on grab during open morph")
      }

      // 6. Tapping a subagent row on a short list opens its subagent (and proves `isDragging` is not stuck).
      tap(app.buttons["background-subagent-ses_approval_child"])
      XCTAssertTrue(app.buttons["subagent-back"].waitForExistence(timeout: 5), "Row tap opens subagent on a short list")

      let attachment = XCTAttachment(string: report.joined(separator: "\n") + "\n\n" + (trace.value as? String ?? ""))
      attachment.name = "background-work-drag-trace"
      attachment.lifetime = .keepAlways
      add(attachment)
      XCTAssertTrue(failures.isEmpty, (failures + report).joined(separator: "\n"))
    }
  }

  /// As subagents and shells come and go, the capsule's glass resizes to its
  /// new words on one spring: every traced frame moves its trailing edge one
  /// way only, from the last width to the new one, without a jump, with its
  /// leading edge and height still, its glass never thinner than the smaller
  /// of the two, and its words never past it. Then changes arriving a few
  /// frames apart carry on from where the glass is; under Reduce Motion the
  /// words cross-fade without passing the glass either.
  func testBackgroundWorkCapsuleResizesSmoothlyAsCountsChange() async throws {
    func summary(_ counts: [Int]) -> String {
      [
        counts[0] == 0 ? nil : counts[0] == 1 ? "1 subagent" : "\(counts[0]) subagents",
        counts[1] == 0 ? nil : counts[1] == 1 ? "1 shell" : "\(counts[1]) shells",
      ].compactMap { $0 }.joined(separator: " · ")
    }
    var failures: [String] = []
    var report: [String] = []

    for reduceMotion in [false, true] {
      let take = reduceMotion ? "reduce-motion" : "motion"
      try await startLab("background-work", launchArguments: interfaceStyleArguments("dark") + ["-lab-glass-trace", "-lab-count-trace"] + (reduceMotion ? ["-lab-reduce-motion", "YES"] : []))
      let capsule = app.buttons["background-activity"]
      let trace = app.descendants(matching: .any)["background-work-glass-trace"]
      XCTAssertTrue(capsule.waitForExistence(timeout: 8))
      try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [0, 0]])
      try await waitUntil(timeout: 5) { !capsule.exists }

      // A change can arrive as more than one (two shells ending a frame
      // apart): each step reads the `count-<n>` phases traced since the
      // last, once they've finished (the trace follows each for 2 s).
      var seen = 0
      func phases() async throws -> (frames: [GlassMotion.Frame], ink: Double?, coverage: CGFloat?, names: [String]) {
        try await Task.sleep(for: .seconds(2.2))
        let value = trace.value as? String ?? ""
        let indices = value.split(separator: "|").compactMap { entry -> Int? in
          guard entry.hasPrefix("count-"), let colon = entry.firstIndex(of: ":") else { return nil }
          return Int(entry[entry.index(entry.startIndex, offsetBy: 6)..<colon])
        }.filter { $0 > seen }.sorted()
        seen = indices.last ?? seen
        // `<value>,<frames>[,…]`; a change superseded within a frame
        // traces none, and says nothing.
        func number(_ suffix: String, _ index: Int) -> Double? {
          let fields = value.split(separator: "|").first { $0.hasPrefix("count-\(index)-\(suffix):") }?
            .split(separator: " ").last?.split(separator: ",").compactMap { Double($0) } ?? []
          return fields.count >= 2 && fields[1] > 0 ? fields[0] : nil
        }
        return (
          indices.flatMap { GlassMotion.frames("count-\($0)", in: value) ?? [] },
          indices.compactMap { number("ink", $0) }.max(),
          indices.compactMap { number("coverage", $0) }.min().map { CGFloat($0) },
          indices.map { "count-\($0)" }
        )
      }
      _ = try await phases()

      var resting: CGRect?
      let sequence: [[Int]] = reduceMotion
        ? [[0, 1], [1, 1], [1, 2], [0, 2], [0, 0]]
        : [[0, 1], [1, 1], [1, 2], [2, 2], [2, 3], [2, 1], [1, 1], [0, 1], [0, 2], [0, 0]]
      for counts in sequence {
        _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
        // Accessibility queries stall the main thread, and with it the
        // trace's display link: keep out of the way while the glass moves.
        let traced = try await phases()
        let from = resting
        var to: CGRect?
        if counts == [0, 0] {
          try await waitUntil(timeout: 5) { !capsule.exists }
        } else {
          try await waitUntil(timeout: 5) { capsule.exists && capsule.label == summary(counts) }
          try await waitUntilStill([capsule])
          to = capsule.frame.insetBy(dx: 0, dy: Self.capsuleInset)
          if capsule.label != summary(counts) { failures.append("\(counts): VoiceOver reads “\(capsule.label)”") }
        }
        resting = to
        let name = "\(take) \(counts) (\(traced.names.joined(separator: ",")))"
        let frames = traced.frames
        report.append("\(name) \(from.map { "\($0.width)" } ?? "–") → \(to.map { "\($0.width)" } ?? "–"): \(frames.count) frames, words past glass \(traced.ink.map { String(format: "%.1f", $0) } ?? "–")")
        report.append("  widths: " + frames.map { String(format: "%.1f", $0.rect.width) + ($0.time.map { String(format: "@%.0f", $0) } ?? "") }.joined(separator: " "))
        if let ink = traced.ink, ink > 1.5 { failures.append("\(name): the words reached \(ink) pt past the glass") }
        // The capsule leaving: under Reduce Motion it's gone at once.
        if traced.ink == nil, to != nil || !reduceMotion { failures.append("\(name): no words probed") }
        guard let from, let to else { continue }
        guard frames.count >= (reduceMotion ? 3 : 8), let first = frames.first?.rect, let last = frames.last?.rect else {
          failures.append("\(name): only \(frames.count) glass frames followed")
          continue
        }
        if abs(first.width - from.width) > 3 { failures.append("\(name): the glass set out at \(first.width), not \(from.width)") }
        if abs(last.width - to.width) > 2 { failures.append("\(name): the glass rests at \(last.width), not \(to.width)") }
        let direction: CGFloat = to.width >= from.width ? 1 : -1
        for (a, b) in zip(frames, frames.dropFirst()) where (b.rect.width - a.rect.width) * direction < -0.5 {
          failures.append("\(name): the glass turned back from \(a.rect.width) to \(b.rect.width)")
          break
        }
        for frame in frames.map(\.rect) where abs(frame.minX - from.minX) > 2 || abs(frame.height - from.height) > 2 || abs(frame.minY - from.minY) > 2 {
          failures.append("\(name): the glass left its leading edge, top or height: \(frame)")
          break
        }
        let floor = min(from.width, to.width) * from.height * 0.9
        if let coverage = traced.coverage, coverage < floor { failures.append("\(name): a frame showed \(coverage) pt² of glass, under \(floor)") }
        if !reduceMotion {
          // Resized over a spring, not snapped: no step takes over a
          // quarter of the change, and it takes a while to land.
          let travel = abs(to.width - from.width)
          let largest = zip(frames, frames.dropFirst()).map { abs($1.rect.width - $0.rect.width) }.max() ?? 0
          if travel > 4, largest > travel * 0.25 { failures.append("\(name): one frame moved \(largest) of \(travel) pt") }
          let moving = frames.filter { abs($0.rect.width - to.width) > 0.5 }.compactMap(\.time)
          if travel > 4, (moving.max() ?? 0) - (moving.min() ?? 0) < 150 { failures.append("\(name): resized in under 150 ms") }
        }
      }

      // Changes a few frames apart carry on from one another: once the
      // capsule is up, the glass only grows as the work does, never past
      // where it lands, and the words stay inside.
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [0, 1]])
      _ = try await phases()
      try await waitUntil(timeout: 5) { capsule.exists && capsule.label == "1 shell" }
      let rapid = [[1, 1], [1, 2], [2, 2], [3, 4]]
      for counts in rapid {
        _ = try await fixture(path: "/lab/background-work", body: ["counts": counts])
        try await Task.sleep(for: .milliseconds(120))
      }
      let traced = try await phases()
      try await waitUntil(timeout: 5) { capsule.label == summary([3, 4]) }
      try await waitUntilStill([capsule])
      let landed = capsule.frame.insetBy(dx: 0, dy: Self.capsuleInset)
      let widths = traced.frames.map(\.rect.width)
      report.append("\(take) rapid (\(traced.names.joined(separator: ","))) → \(landed.width), words past glass \(traced.ink.map { String(format: "%.1f", $0) } ?? "–"): " + widths.map { String(format: "%.1f", $0) }.joined(separator: " "))
      if widths.count < 8 { failures.append("\(take) rapid: only \(widths.count) glass frames followed") }
      for (a, b) in zip(widths, widths.dropFirst()) where b < a - 0.5 {
        failures.append("\(take) rapid: the glass shrank from \(a) to \(b) while the work only grew")
        break
      }
      if let peak = widths.max(), peak > landed.width + 1.5 { failures.append("\(take) rapid: the glass reached \(peak), past \(landed.width)") }
      if let ink = traced.ink, ink > 1.5 { failures.append("\(take) rapid: the words reached \(ink) pt past the glass") }

      // Carry across 9 -> 10 -> 9 shells on the capsule.
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 9]])
      _ = try await phases()
      try await waitUntil(timeout: 5) { capsule.exists && capsule.label == summary([1, 9]) }
      try await waitUntilStill([capsule])
      let w9 = capsule.frame.insetBy(dx: 0, dy: Self.capsuleInset).width
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 10]])
      let carryUp = try await phases()
      try await waitUntil(timeout: 5) { capsule.label == summary([1, 10]) }
      try await waitUntilStill([capsule])
      let w10 = capsule.frame.insetBy(dx: 0, dy: Self.capsuleInset).width
      if w10 <= w9 + 4 { failures.append("\(take) carry [1, 10]: width \(w10) did not grow from \(w9)") }
      if let ink = carryUp.ink, ink > 1.5 { failures.append("\(take) carry [1, 10]: words reached \(ink) pt past glass") }
      _ = try await fixture(path: "/lab/background-work", body: ["counts": [1, 9]])
      let carryDown = try await phases()
      try await waitUntil(timeout: 5) { capsule.label == summary([1, 9]) }
      try await waitUntilStill([capsule])
      if let ink = carryDown.ink, ink > 1.5 { failures.append("\(take) carry [1, 9]: words reached \(ink) pt past glass") }

      capture("background-work-counts-\(take)")
      let attachment = XCTAttachment(string: report.joined(separator: "\n") + "\n\n" + (trace.value as? String ?? ""))
      attachment.name = "capsule-counts-\(take)"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    XCTAssertTrue(failures.isEmpty, (failures + [""] + report).joined(separator: "\n"))
  }

  /// The capsule's slim glass sits this far inside its 44 pt target.
  private static let capsuleInset: CGFloat = 5

  /// Rooted on the capsule: the panel's bottom and leading edges are the
  /// capsule glass's at rest and on every traced frame between. The capsule's
  /// label is laid out on that corner, so it holds still while it fades.
  private func assertRooted(_ frames: [CGRect], target: CGRect, on pill: CGRect, appearance: String, file: StaticString = #filePath, line: UInt = #line) {
    let glass = pill.insetBy(dx: 0, dy: Self.capsuleInset)
    XCTAssertEqual(target.maxY, glass.maxY, accuracy: 1, "\(appearance): the panel's bottom is the capsule's", file: file, line: line)
    XCTAssertEqual(target.minX, glass.minX, accuracy: 1, "\(appearance): the panel's leading edge is the capsule's", file: file, line: line)
    // Interactive glass swells a few points under the finger as it's
    // tapped; past that, the corner holds.
    for frame in frames {
      XCTAssertEqual(frame.maxY, glass.maxY, accuracy: 4, "\(appearance): the glass, and the label on its corner, left the capsule's bottom: \(frame)", file: file, line: line)
      XCTAssertEqual(frame.minX, glass.minX, accuracy: 4, "\(appearance): the glass, and the label on its corner, left the capsule's leading edge: \(frame)", file: file, line: line)
    }
  }

  /// The lab's background work, traced, with its capsule settled.
  private func openBackgroundWorkLab() async throws -> XCUIElement {
    try await startLab("background-work", launchArguments: interfaceStyleArguments("light") + ["-lab-glass-trace"])
    let capsule = app.buttons["background-activity"]
    XCTAssertTrue(capsule.waitForExistence(timeout: 8))
    try await waitUntil(timeout: 8) { capsule.label == "1 subagent · 2 shells" }
    try await Task.sleep(for: .seconds(0.5))
    return capsule
  }

  /// Traced glass frames for one phase, oldest first.
  private func morph(_ phase: String, in trace: XCUIElement) -> [CGRect]? {
    guard trace.exists, let value = trace.value as? String else { return nil }
    return GlassMotion.frames(phase, in: value)?.map(\.rect)
  }

  /// The glass starts on the capsule's slim glass, grows without jumping,
  /// and settles on the panel.
  private func assertGrows(_ frames: [CGRect], from pill: CGRect, to panel: CGRect, appearance: String, file: StaticString = #filePath, line: UInt = #line) {
    guard let first = frames.first, let last = frames.last else { return XCTFail("Empty trace", file: file, line: line) }
    XCTAssertGreaterThanOrEqual(frames.count, 8, "\(appearance): too few frames to be a morph", file: file, line: line)
    XCTAssertTrue(first.intersects(pill), "\(appearance): \(first) does not start on the capsule \(pill)", file: file, line: line)
    XCTAssertLessThan(first.height, pill.height + 4, "\(appearance): the glass starts at the capsule's height", file: file, line: line)
    XCTAssertLessThan(first.width, panel.width * 0.75, "\(appearance): the glass starts at the capsule's width", file: file, line: line)
    for (rect, expected) in [(last.minX, panel.minX), (last.maxX, panel.maxX), (last.minY, panel.minY), (last.maxY, panel.maxY)] {
      XCTAssertEqual(rect, expected, accuracy: 3, "\(appearance): \(last) does not settle on the panel \(panel)", file: file, line: line)
    }
    // One continuous shape: no frame-to-frame jump of more than a third of the travel.
    let travel = panel.height - first.height
    for (a, b) in zip(frames, frames.dropFirst()) {
      XCTAssertLessThan(abs(b.height - a.height), travel / 3, "\(appearance): the glass jumped from \(a) to \(b)", file: file, line: line)
    }
  }
}
