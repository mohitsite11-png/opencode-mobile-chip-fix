import Foundation
import Testing
@testable import OpenCode

nonisolated private func row(
  _ id: String,
  y: Double,
  h: Double = 44,
  alpha: Double = 1.0,
  kind: String = "markdown",
  animated: Bool = false,
  key: String? = nil
) -> MotionFrame.Row {
  MotionFrame.Row(id: id, y: y, h: h, alpha: alpha, kind: kind, animated: animated, key: key)
}

nonisolated private func frame(
  _ index: Int,
  wall: Int,
  offset: Double = 100,
  contentHeight: Double = 1_200,
  gesture: Bool = false,
  motions: [String] = [],
  phase: String = "live",
  session: String = "ses_test",
  rows: [MotionFrame.Row],
  events: [MotionFrame.Event] = []
) -> MotionFrame {
  MotionFrame(
    launch: "L1",
    index: index,
    sequence: index,
    elapsed: 1,
    wall: wall,
    offset: offset,
    insetTop: 80,
    insetBottom: 90,
    contentHeight: contentHeight,
    height: 956,
    cardX: 0,
    width: 440,
    gesture: gesture,
    motions: motions,
    phase: phase,
    reduceMotion: false,
    session: session,
    rows: rows,
    events: events
  )
}

struct MotionAuditDetectorTests {
  @Test func growingRowsSoftEdgeOnlyEverBrightens() {
    func growing(_ index: Int, h: Double, fade: Double?) -> MotionFrame {
      var f = frame(index, wall: 1_000 + 16 * index, motions: ["grow"], rows: [row("r1", y: 120, h: 60), row("r2", y: 200, h: h)])
      if let fade { f.growthFades = ["r2": fade] }
      return f
    }
    let open = frame(
      0, wall: 1_000,
      rows: [row("r1", y: 120, h: 60), row("r2", y: 200, h: 80)],
      events: [MotionFrame.Event(name: "apply", inserted: ["r1", "r2"], order: ["r1", "r2"], isInitial: true)]
    )
    // Widening with the growth, narrowing, and ending once it is thin read clean.
    let smooth = [open, growing(1, h: 82, fade: 2), growing(2, h: 86, fade: 6), growing(3, h: 88, fade: 3), growing(4, h: 89, fade: 0.6), growing(5, h: 89.4, fade: nil)]
    #expect(MotionAuditDetector.findings(in: smooth).filter { $0.kind == .maskJump }.isEmpty)
    // A new line arriving widens the edge at once: what was drawn dims.
    let widened = [open, growing(1, h: 82, fade: 2), growing(2, h: 83, fade: 20)]
    #expect(MotionAuditDetector.findings(in: widened).map(\.kind) == [.maskJump])
    // The row lands while its edge is still wide: it brightens at once.
    let dropped = [open, growing(1, h: 90, fade: 10), growing(2, h: 91, fade: nil)]
    #expect(MotionAuditDetector.findings(in: dropped).map(\.kind) == [.maskJump])
  }

  @Test func openingFramesSettleWithoutFalsePositives() {
    let f1 = frame(
      1, wall: 1_000, phase: "opening",
      rows: [row("r1", y: 120, h: 60), row("r2", y: 200, h: 80)],
      events: [MotionFrame.Event(name: "apply", inserted: ["r1", "r2"], order: ["r1", "r2"], isInitial: true)]
    )
    let f2 = frame(
      2, wall: 1_016, phase: "live",
      rows: [row("r1", y: 120, h: 60), row("r2", y: 200, h: 80)]
    )
    #expect(MotionAuditDetector.findings(in: [f1, f2]).isEmpty)
  }

  @Test func catchesPopInPopOutSnapOffsetJumpAndHeightSnap() {
    let open = frame(
      1, wall: 1_000,
      rows: [row("r1", y: 120, h: 60, kind: "user"), row("r2", y: 200, h: 80, kind: "markdown")],
      events: [MotionFrame.Event(name: "apply", inserted: ["r1", "r2"], order: ["r1", "r2"], isInitial: true)]
    )
    // r3 pops in mid-screen at full opacity and height with no animation.
    let popIn = frame(
      2, wall: 1_016,
      rows: [
        row("r1", y: 120, h: 60, kind: "user"),
        row("r2", y: 200, h: 80, kind: "markdown"),
        row("r3", y: 300, h: 52, alpha: 1.0, kind: "tools", animated: false),
      ],
      events: [MotionFrame.Event(name: "apply", inserted: ["r3"], order: ["r1", "r2", "r3"])]
    )
    // r3 pops out in one frame with no exit snapshot.
    let popOut = frame(
      3, wall: 1_032,
      rows: [row("r1", y: 120, h: 60, kind: "user"), row("r2", y: 200, h: 80, kind: "markdown")],
      events: [MotionFrame.Event(name: "apply", removed: ["r3"], order: ["r1", "r2"])]
    )
    // Offset jumps by +30 pt with no running motion, moving all rows uniformly by -30 pt.
    let offsetJump = frame(
      4, wall: 1_048, offset: 130,
      rows: [row("r1", y: 90, h: 60, kind: "user"), row("r2", y: 170, h: 80, kind: "markdown")]
    )
    // r1 grows by +24 pt in one frame with no growth/disclosure motion, pushing r2 down by 24 pt.
    let heightAndSnap = frame(
      5, wall: 1_064, offset: 130,
      rows: [row("r1", y: 90, h: 84, kind: "user"), row("r2", y: 194, h: 80, kind: "markdown")]
    )

    let findings = MotionAuditDetector.findings(in: [open, popIn, popOut, offsetJump, heightAndSnap])
    #expect(findings.map(\.kind) == [.popIn, .popOut, .offsetJump, .snap, .heightSnap])
    #expect(findings[0].rows == ["r3"])
    #expect(findings[1].rows == ["r3"])
    #expect(findings[2].rows == ["r1", "r2"])
    #expect(findings[3].rows == ["r2"])
    #expect(findings[4].rows == ["r1"])
  }

  /// Bottom chrome moves as one: a reader at the end rides the composer's
  /// drawn top in the frame it moves (a new line, attachments easing in).
  @Test func rowsRidingTheComposersDrawnTopAreNotAnOffsetJump() {
    // Each frame: its wall time, and how far the composer's top has risen.
    func track(_ frames: [(wall: Int, rise: Double)], listRise: [Double]? = nil, measured: Bool = true, elapsed: [Int: Int] = [:]) -> [MotionFrame] {
      frames.enumerated().map { index, sample in
        let offset = 100 + (listRise?[index] ?? sample.rise)
        var f = frame(index, wall: 1_000 + sample.wall, offset: offset, rows: [
          row("r1", y: 700 - (offset - 100), h: 60, kind: "user"), row("r2", y: 780 - (offset - 100), h: 80, kind: "markdown"),
        ], events: index == 0 ? [MotionFrame.Event(name: "apply", inserted: ["r1", "r2"], order: ["r1", "r2"], isInitial: true)] : [])
        f.composerTop = measured ? 866 - sample.rise : nil
        f.elapsed = elapsed[index] ?? 1
        return f
      }
    }
    func frames(_ rises: [Double]) -> [(wall: Int, rise: Double)] {
      rises.enumerated().map { (wall: 17 * $0, rise: $1) }
    }
    // A new line on its spring: 22 pt over a few frames, the rows riding it.
    let newLine = track(frames([0, 2, 6.5, 11.5, 15.5, 18.5, 20.3, 21.3, 21.8, 22]))
    #expect(MotionAuditDetector.findings(in: newLine).isEmpty)
    #expect(MotionFrame(newLine[1].dictionary)?.composerTop == 864)
    // Attachments ease in on the composer's spring, a stall merging four
    // frames into one 64 pt step.
    let stalled = track([(0, 0), (17, 4.3), (34, 12), (101, 76), (118, 86), (135, 91), (152, 93)], elapsed: [3: 4])
    #expect(MotionAuditDetector.findings(in: stalled).isEmpty)
    // A spring that's a frame along when it's first drawn starts with a
    // large step from rest, and keeps gliding.
    let fromRest = track(frames([0, 11.7, 25, 35.4, 49.4, 59, 67, 72.4, 78.7, 82.7, 86, 88, 90.4, 91.7, 93, 94, 94.7]))
    #expect(MotionAuditDetector.findings(in: fromRest).isEmpty)
    // Composer and rows snapping together are a jump, not a ride: the
    // composer stopping dead after its step gives the snap away.
    let snap = track(frames([0, 22, 22]))
    #expect(MotionAuditDetector.findings(in: snap).map(\.kind) == [.offsetJump])
    // The trace skips ticks that draw nothing new: the next line's snap,
    // 300 ms on, gives the first one away.
    let snaps = track([(0, 0), (17, 22), (300, 44)])
    #expect(MotionAuditDetector.findings(in: snaps).map(\.kind) == [.offsetJump])
    // A stall merging frames doesn't excuse a snap: the composer stops dead.
    let stalledSnap = track([(0, 0), (17, 0), (67, 22), (84, 22)], elapsed: [2: 3])
    #expect(MotionAuditDetector.findings(in: stalledSnap).map(\.kind) == [.offsetJump])
    // As does a merged step the stall can't account for.
    let unaccounted = track([(0, 0), (17, 4.3), (34, 12), (101, 76)])
    #expect(MotionAuditDetector.findings(in: unaccounted).map(\.kind) == [.offsetJump])
    let leap = track(frames([0, 8, 34, 51]))
    #expect(MotionAuditDetector.findings(in: leap).map(\.kind) == [.offsetJump])
    // The rows jumping while the composer stays put is still a jump.
    let alone = track(frames([0, 0]), listRise: [0, 22])
    #expect(MotionAuditDetector.findings(in: alone).map(\.kind) == [.offsetJump])
    // So is a list that moves farther than the composer did.
    let farther = track(frames([0, 2, 6.5]), listRise: [0, 2, 24])
    #expect(MotionAuditDetector.findings(in: farther).map(\.kind) == [.offsetJump])
    // And a frame with no composer measured.
    let unmeasured = track(frames([0, 2, 6.5]), measured: false)
    #expect(MotionAuditDetector.findings(in: unmeasured).map(\.kind) == [.offsetJump, .offsetJump])
  }

  @Test func workingToReplyEndHandoffInPlaceIsNotAPopInOrPopOut() {
    let f1 = frame(
      1, wall: 1_000,
      rows: [row("r1", y: 200, h: 60), row("working", y: 276, h: 28, kind: "working")],
      events: [MotionFrame.Event(name: "apply", inserted: ["r1", "working"], order: ["r1", "working"], isInitial: true)]
    )
    let f2 = frame(
      2, wall: 1_016,
      rows: [row("r1", y: 200, h: 60), row("reply-end:msg_1", y: 276, h: 28, kind: "reply-end")],
      events: [MotionFrame.Event(name: "apply", inserted: ["reply-end:msg_1"], removed: ["working"], order: ["r1", "reply-end:msg_1"])]
    )
    #expect(MotionAuditDetector.findings(in: [f1, f2]).isEmpty)
  }

  @Test func catchesDuplicateAndOutOfOrderRows() {
    let f1 = frame(
      1, wall: 1_000,
      rows: [row("r1", y: 120, h: 60, key: "msg_1"), row("r2", y: 200, h: 60, key: "msg_2")],
      events: [MotionFrame.Event(name: "apply", inserted: ["r1", "r2"], order: ["r1", "r2"], isInitial: true)]
    )
    // Pending row and delivered row showing msg_1 at the same time, and r2 drawn above r1.
    let f2 = frame(
      2, wall: 1_016,
      rows: [
        row("r2", y: 120, h: 60, key: "msg_2"),
        row("r1", y: 200, h: 60, key: "msg_1"),
        row("pending:msg_1", y: 280, h: 60, kind: "pending", key: "msg_1"),
      ]
    )
    let kinds = MotionAuditDetector.findings(in: [f1, f2]).map(\.kind)
    #expect(kinds.contains(.duplicate))
    #expect(kinds.contains(.order))
  }

  @Test func scalesLeapThresholdsForProMotion120HzAndSlowMotionAndCatchesKeyboardPops() {
    // 1. At 120 Hz (periodMs = 8.33 ms):
    // - A 60 Hz producer (`motionLink` stepping up to 18 pt every 16.67 ms) sampled at 120 Hz
    //   must NOT false-flag in either every-tick capture (alternating hold ticks) or changed-only
    //   trace mode (odd callbacks skipped).
    // - A true 120 Hz producer moving on back-to-back 8.33 ms ticks passes at ~9 pt/tick and
    //   flags `.snap` when leaping > 12 pt on consecutive 120 Hz ticks.
    func proMotionFrame(_ index: Int, seq: Int? = nil, y: Double) -> MotionFrame {
      var f = frame(
        index, wall: 1_000 + Int((Double(index) * (1_000.0 / 120.0)).rounded()), motions: ["arrival"],
        rows: [row("r1", y: y, h: 60)],
        events: index == 0 ? [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)] : []
      )
      f.sequence = seq ?? index
      f.periodMs = 1_000.0 / 120.0
      return f
    }
    let producer60EveryTick = [300.0, 282, 282, 265, 265, 250, 250, 238].enumerated().map { idx, y in
      proMotionFrame(idx, y: y)
    }
    #expect(MotionAuditDetector.findings(in: producer60EveryTick).isEmpty)

    let producer60ChangedOnly = [
      proMotionFrame(0, seq: 0, y: 300),
      proMotionFrame(1, seq: 1, y: 282),
      proMotionFrame(3, seq: 2, y: 265),
      proMotionFrame(5, seq: 3, y: 250),
      proMotionFrame(7, seq: 4, y: 238),
    ]
    #expect(MotionAuditDetector.findings(in: producer60ChangedOnly).isEmpty)

    #expect(MotionAuditDetector.findings(in: [proMotionFrame(0, y: 300), proMotionFrame(1, y: 291), proMotionFrame(2, y: 283)]).isEmpty)
    #expect(
      MotionAuditDetector.findings(in: [proMotionFrame(0, y: 300), proMotionFrame(1, y: 291), proMotionFrame(2, y: 274)])
        .filter(\.kind.isError)
        .map(\.kind) == [.snap]
    )

    // 2. At 0.25× slow motion (60 Hz), a 10 pt single-frame step exceeds the 6 pt/frame virtual budget.
    func slowFrame(_ index: Int, y: Double) -> MotionFrame {
      var f = frame(
        index, wall: 1_000 + index * 17, motions: ["follow"],
        rows: [row("r1", y: y, h: 60)],
        events: index == 0 ? [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)] : []
      )
      f.timeScale = 0.25
      return f
    }
    #expect(MotionAuditDetector.findings(in: [slowFrame(0, y: 300), slowFrame(1, y: 296)]).isEmpty)
    #expect(MotionAuditDetector.findings(in: [slowFrame(0, y: 300), slowFrame(1, y: 288)]).map(\.kind) == [.snap])

    // 3. Render-server disclosure spring across a 3-frame hitch records `.hitch`, not a false `.snap`.
    let d0 = frame(0, wall: 1_000, motions: ["disclosure"], rows: [row("r1", y: 300, h: 60)],
                   events: [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)])
    var d1 = frame(1, wall: 1_050, motions: ["disclosure"], rows: [row("r1", y: 255, h: 60)])
    d1.elapsed = 3
    let hitchFindings = MotionAuditDetector.findings(in: [d0, d1])
    #expect(hitchFindings.map(\.kind) == [.hitch])
    #expect(hitchFindings.filter(\.kind.isError).isEmpty)

    // 4. Keyboard transition: a smooth multi-frame curve passes, while a 1-frame pop that stops dead fails.
    let kbSmooth = [300.0, 278, 244, 212, 188, 173, 165, 161, 160].enumerated().map { idx, y in
      frame(idx, wall: 1_000 + idx * 17, offset: 400 - y, motions: ["keyboard"], rows: [row("r1", y: y, h: 60)],
            events: idx == 0 ? [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)] : [])
    }
    #expect(MotionAuditDetector.findings(in: kbSmooth).filter(\.kind.isError).isEmpty)

    let kbPop = [300.0, 272.0, 272.0].enumerated().map { idx, y in
      frame(idx, wall: 1_000 + idx * 17, offset: 400 - y, motions: ["keyboard"], rows: [row("r1", y: y, h: 60)],
            events: idx == 0 ? [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)] : [])
    }
    #expect(MotionAuditDetector.findings(in: kbPop).map(\.kind) == [.offsetJump])
  }

  /// The keyboard's first frame carries the composer, and the rows riding
  /// it, past the 60 pt keyboard limit (67.9 pt in testKeyboardShowsAndHides,
  /// then 41.8, 40.8 … as it glides). Riding the composer and gliding on
  /// isn't a jump; the same step without the composer, or one both stop dead
  /// after, still is (p142).
  @Test func rowsRidingTheKeyboardsFirstFrameAreNotAJump() {
    func keyboard(_ steps: [(row: Double, composer: Double?)]) -> [MotionFrame] {
      // A resting frame first: the first frame that draws rows is the opening.
      let start = steps.first?.row ?? 445.3
      let open = frame(0, wall: 1_000, rows: [row("r1", y: start, h: 109)],
                       events: [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)])
      var frames = [open]
      for (index, step) in steps.enumerated() {
        var f = frame(index + 1, wall: 1_017 + index * 17, offset: 2_191.4 + start - step.row, motions: ["keyboard"],
                      rows: [row("r1", y: step.row, h: 109)])
        f.composerTop = step.composer
        frames.append(f)
      }
      frames[0].composerTop = steps.first?.composer
      return frames
    }
    let rows = [445.3, 377.4, 335.6, 294.8, 256.5, 223.4, 195.6, 173.3, 156.1, 142.5, 132.1, 124.8]
    let composer = [773.3, 705.4, 663.6, 622.8, 584.5, 551.4, 523.6, 501.3, 484.1, 470.5, 460.1, 452.8]
    let glide = keyboard(zip(rows, composer).map { ($0, $1) })
    #expect(MotionAuditDetector.findings(in: glide).filter(\.kind.isError).isEmpty)
    // As recorded: a 4.7 pt first tick, then the 67.9 pt frame.
    let ticked = keyboard(zip([450] + rows, [778] + composer).map { ($0, $1) })
    #expect(MotionAuditDetector.findings(in: ticked).filter(\.kind.isError).isEmpty)

    // The same 67.9 pt step with the composer standing still is a snap.
    let alone = keyboard(rows.prefix(3).map { ($0, 773.3) })
    #expect(MotionAuditDetector.findings(in: alone).filter(\.kind.isError).map(\.kind) == [.offsetJump])

    // Riding the composer, but both stop dead after: a pop.
    let pop = keyboard([(445.3, 773.3), (377.4, 705.4), (377.4, 705.4), (377.4, 705.4)])
    #expect(MotionAuditDetector.findings(in: pop).filter(\.kind.isError).map(\.kind) == [.offsetJump])

    // Riding the composer up to a ceiling: a 120 pt leap is still a jump.
    let leap = keyboard([(445.3, 773.3), (325.3, 653.3), (300.3, 628.3)])
    #expect(MotionAuditDetector.findings(in: leap).filter(\.kind.isError).map(\.kind) == [.offsetJump])

    // Only the first step from rest: an 80 pt leap mid-glide is a jump.
    let midGlide = keyboard([(445.3, 773.3), (425.3, 753.3), (345.3, 673.3), (345.3, 673.3), (345.3, 673.3)])
    #expect(MotionAuditDetector.findings(in: midGlide).filter(\.kind.isError).map(\.kind).contains(.offsetJump))
  }
}

struct MotionWatchTests {
  @Test func offByDefaultAndZeroCostWhenDisabled() throws {
    let suite = "motion-watch-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let watch = MotionWatch(defaults: defaults, recorder: recorder)
    #expect(!watch.isEnabled)
    #expect(!watch.isActive)

    // Ingesting while off records nothing.
    watch.ingest(frame(1, wall: 1_000, rows: [row("r1", y: 120)]))
    watch.ingest(frame(2, wall: 1_016, rows: [row("r1", y: 200)]))
    #expect(watch.snapshot().isEmpty)
    #expect(recorder.snapshot().isEmpty)
  }

  @Test func capturesTwoSecondWindowAroundJumpWithoutMessageContentAndAttachesToBundle() throws {
    let suite = "motion-watch-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let watch = MotionWatch(
      enabled: true,
      defaults: defaults,
      recorder: recorder,
      monotonicNow: { 42.5 },
      wallNow: { Date(timeIntervalSince1970: 2_000) }
    )
    #expect(watch.isActive)

    // Pre-history before the 2 s window (at t = 500 ms, outside [1000, 3000]).
    watch.ingest(
      frame(
        1, wall: 500,
        rows: [row("msg_1", y: 120, h: 60, kind: "user"), row("prt_1", y: 200, h: 80, kind: "markdown")],
        events: [MotionFrame.Event(name: "apply", inserted: ["msg_1", "prt_1"], order: ["msg_1", "prt_1"], isInitial: true)]
      )
    )
    // Pre-frames inside [-1000 ms, 0 ms] of the jump at wall = 2_000 ms.
    watch.ingest(frame(2, wall: 1_200, rows: [row("msg_1", y: 120, h: 60, kind: "user"), row("prt_1", y: 200, h: 80, kind: "markdown")]))
    watch.ingest(frame(3, wall: 1_800, rows: [row("msg_1", y: 120, h: 60, kind: "user"), row("prt_1", y: 200, h: 80, kind: "markdown")]))

    // Jump at wall = 2_000 ms: tool-group:prt_2 pops in at full opacity/height.
    watch.ingest(
      frame(
        4, wall: 2_000,
        rows: [
          row("msg_1", y: 120, h: 60, kind: "user"),
          row("prt_1", y: 200, h: 80, kind: "markdown"),
          row("tool-group:prt_2", y: 300, h: 44, alpha: 1.0, kind: "tools", animated: false),
        ],
        events: [MotionFrame.Event(name: "apply", inserted: ["tool-group:prt_2"], order: ["msg_1", "prt_1", "tool-group:prt_2"])]
      )
    )

    // Post-frames inside [0 ms, +1000 ms] and completion at wall = 3_050 ms.
    watch.ingest(
      frame(
        5, wall: 2_500,
        rows: [
          row("msg_1", y: 120, h: 60, kind: "user"),
          row("prt_1", y: 200, h: 80, kind: "markdown"),
          row("tool-group:prt_2", y: 300, h: 44, kind: "tools"),
        ]
      )
    )
    watch.ingest(
      frame(
        6, wall: 3_050,
        rows: [
          row("msg_1", y: 120, h: 60, kind: "user"),
          row("prt_1", y: 200, h: 80, kind: "markdown"),
          row("tool-group:prt_2", y: 300, h: 44, kind: "tools"),
        ]
      )
    )

    let jumps = watch.snapshot()
    #expect(jumps.count == 1)
    let jump = try #require(jumps.first)
    #expect(jump.kind == .popIn)
    #expect(jump.rowKinds == ["tools"])
    #expect(jump.rows == ["tool-group:prt_2"])
    #expect(jump.sessionID == "ses_test")
    // Frame 1 (at 500 ms) and frame 6 (at 3_050 ms) are outside the
    // [-1000 ms, +1000 ms] window around 2000 ms; frame 6 finalizes the capture.
    #expect(jump.frames.map(\.index) == [2, 3, 4, 5])

    // Diagnostics timeline recorded the jump mark and highlights include it.
    let timeline = recorder.snapshot()
    #expect(timeline.count == 1)
    #expect(timeline.first?.name == "motion_jump_pop_in")
    #expect(timeline.first?.reason?.contains("kinds=tools rows=tool-group:prt_2") == true)

    let device = ProblemReportDevice(appVersion: "0.2.0", build: "329", distribution: "TestFlight", system: "iOS 27.0", model: "iPhone18,2")
    let bundle = ProblemReportBuilder.make(
      id: UUID(),
      context: ProblemReportContext(sessionID: "ses_test", serverID: "srv_test", screen: "Session"),
      device: device,
      now: Date(timeIntervalSince1970: 2_000),
      events: timeline,
      screenshot: nil,
      motionJumps: jumps
    )
    #expect(bundle.report.highlights.first?.contains("motion_jump_pop_in") == true)
    #expect(bundle.files[ProblemReportBundle.File.motionJumps] != nil)
    #expect(bundle.files[ProblemReportBundle.File.motionJumpsText] != nil)
    let text = String(decoding: bundle.files[ProblemReportBundle.File.motionJumpsText] ?? Data(), as: UTF8.self)
    #expect(text.contains("pop-in [ses_test] (tools: tool-group:prt_2)"))

    // Symmetric trimming keeps the jump frame itself (f4) when fitting a tighter budget.
    let fullSize = MotionWatch.exportJSON(jumps).count
    let trimmedData = ProblemReportBuilder.boundedMotionJumpsJSON(jumps, limit: fullSize / 2)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode([MotionWatchEvent].self, from: trimmedData)
    #expect(decoded.first?.frames.contains { $0.index == 4 } == true)
    #expect((decoded.first?.frames.count ?? 4) < 4)

    watch.setEnabled(false)
    #expect(!watch.isActive)
    #expect(watch.snapshot().isEmpty)
  }

  @Test func isolatedJumpSynthesizesSettledEndpointFrameOnSettle() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let watch = MotionWatch(enabled: true, defaults: nil, recorder: recorder)
    watch.ingest(
      frame(
        1, wall: 1_000,
        rows: [row("r1", y: 120, h: 60)],
        events: [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)]
      )
    )
    watch.ingest(
      frame(
        2, wall: 1_500, offset: 140,
        rows: [row("r1", y: 80, h: 60)]
      )
    )
    watch.settle(atWallMs: 2_600)
    let jump = try #require(watch.snapshot().first)
    #expect(jump.kind == .offsetJump)
    #expect(jump.magnitudePt == 40.0)
    #expect(jump.frames.map(\.wall) == [1_000, 1_500, 2_500])
    #expect(jump.frames.last?.elapsed == 60)

    // A 120 Hz recorded frame carries periodMs = 8.33 ms and synthesizes 120 elapsed frames over the 1,000 ms post-window.
    watch.clear()
    var open120 = frame(
      1, wall: 3_000,
      rows: [row("r1", y: 120, h: 60)],
      events: [MotionFrame.Event(name: "apply", inserted: ["r1"], order: ["r1"], isInitial: true)]
    )
    open120.periodMs = 1_000.0 / 120.0
    var jump120 = frame(
      2, wall: 3_500, offset: 140,
      rows: [row("r1", y: 80, h: 60)]
    )
    jump120.periodMs = 1_000.0 / 120.0
    watch.ingest(open120)
    watch.ingest(jump120)
    watch.settle(atWallMs: 4_600)
    let settled120 = try #require(watch.snapshot().first)
    #expect(settled120.frames.last?.elapsed == 120)

    // Decoding an old full-format export JSON without `periodMs` defaults `periodMs` to 16.667 ms.
    let legacyFrameJSON = """
    {
      "launch": "L1",
      "index": 1,
      "sequence": 1,
      "elapsed": 1,
      "wall": 1000,
      "offset": 100,
      "insetTop": 80,
      "insetBottom": 90,
      "contentHeight": 1200,
      "height": 956,
      "cardX": 0,
      "width": 440,
      "gesture": false,
      "motions": ["arrival"],
      "phase": "live",
      "reduceMotion": false,
      "session": "ses_legacy",
      "rows": []
    }
    """
    let decodedLegacy = try JSONDecoder().decode(MotionFrame.self, from: Data(legacyFrameJSON.utf8))
    #expect(abs(decodedLegacy.periodMs - 1_000.0 / 60.0) < 0.001)
    #expect(decodedLegacy.session == "ses_legacy")
  }

  @Test func recordsReplayContextRunningMotionsAndNeverEncodesMessageText() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    let watch = MotionWatch(enabled: true, defaults: nil, recorder: recorder)
    watch.replayContext = PlaygroundReplayContext(
      playground: "transcript",
      preset: "streaming",
      action: "promote",
      timeScale: 0.25
    )

    watch.ingest(
      frame(
        1, wall: 1_000, motions: ["promotion"],
        rows: [row("msg_pg_steer_1", y: 300, h: 52, kind: "user")],
        events: [MotionFrame.Event(name: "apply", inserted: ["msg_pg_steer_1"], order: ["msg_pg_steer_1"], isInitial: true)]
      )
    )
    watch.ingest(
      frame(
        2, wall: 1_016, motions: ["promotion"],
        rows: [row("msg_pg_steer_1", y: 268, h: 52, kind: "user", animated: false)]
      )
    )

    let jump = try #require(watch.snapshot().first)
    #expect(jump.kind == .snap)
    #expect(jump.magnitudePt == 32.0)
    #expect(jump.runningMotions == ["promotion"])
    #expect(jump.replayContext == PlaygroundReplayContext(playground: "transcript", preset: "streaming", action: "promote", timeScale: 0.25))

    let jsonString = String(decoding: MotionWatch.exportJSON([jump]), as: UTF8.self)
    #expect(jsonString.contains("msg_pg_steer_1"))
    #expect(jsonString.contains("\"magnitudePt\" : 32"))
    #expect(jsonString.contains("\"action\" : \"promote\""))
    #expect(!jsonString.contains("Promote this bubble"))
  }
}
