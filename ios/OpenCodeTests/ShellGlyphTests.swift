import Foundation
import Testing
import UIKit
@testable import OpenCode

/// The shell glyph's physics (R1 Glide), fed as the app feeds it: a byte rate
/// becomes Poisson chunks, stepped at a fixed rate.
struct ShellGlyphTests {
  /// Runs `segments` of (seconds, bytes per second) and records when each lap completes.
  private struct Run {
    let glyph = ShellPromptGlyph(.output)
    var feed = ShellOutputFeed(seed: 11)
    var t = 0.0
    var lapTimes: [Double] = []
    var peakSpeed = 0.0
    var phases: [(t: Double, phase: ShellPromptGlyph.Phase)] = []

    mutating func play(_ seconds: Double, bytesPerSecond: Double) {
      let dt = ShellGlyphModel.step
      let rate = ShellOutputFeed.chunkRate(bytesPerSecond: bytesPerSecond)
      let end = t + seconds
      while t < end - 1e-9 {
        let before = glyph.travelled
        for w in feed.chunks(rate: rate, dt: dt) { glyph.event(w) }
        glyph.step(dt)
        t += dt
        if (glyph.travelled / ShellPromptGlyph.lap).rounded(.down) > (before / ShellPromptGlyph.lap).rounded(.down) {
          lapTimes.append(t)
        }
        peakSpeed = max(peakSpeed, glyph.v)
        if phases.last?.phase != glyph.phase { phases.append((t, glyph.phase)) }
      }
    }
  }

  @Test func steadyOutputLapsAboutOnceEveryOneAndAHalfSeconds() {
    var run = Run()
    run.play(30, bytesPerSecond: 800)
    // Past the spin-up, the lap time settles around 1.5 s.
    let settled = run.lapTimes.filter { $0 > 5 }
    let laps = zip(settled.dropFirst(), settled).map { $0 - $1 }
    let mean = laps.reduce(0, +) / Double(laps.count)
    #expect(laps.count >= 12)
    #expect(abs(mean - 1.5) < 0.25, "Mean lap \(mean) s")
    #expect(abs(ShellOutputFeed.chunkRate(bytesPerSecond: 800) - 4.11) < 0.05)
  }

  @Test func aBurstSpinsItUpThenItCoastsHome() {
    var run = Run()
    run.play(1, bytesPerSecond: 0)
    #expect(run.glyph.phase == .rest)
    run.play(2.4, bytesPerSecond: 30_000)
    // Whipped round about three times a second.
    #expect(run.peakSpeed > 18, "Peak \(run.peakSpeed) cells/s")
    #expect(run.glyph.phase == .lap)
    let lapsInBurst = run.lapTimes.count
    #expect(lapsInBurst >= 4)

    run.play(8, bytesPerSecond: 0)
    // It coasts on for a lap or two after the output stops, slowing down,
    // and lands forward on the prompt.
    let coasting = run.lapTimes.count - lapsInBurst
    #expect((1...3).contains(coasting), "\(coasting) laps while coasting")
    let coastedAt = run.phases.first { $0.phase == .coast && $0.t > 3.4 }?.t
    let restedAt = run.phases.last { $0.phase == .rest }?.t
    #expect(coastedAt != nil)
    if let coastedAt, let restedAt { #expect(restedAt > coastedAt && restedAt - 3.4 < 4) }
    #expect(run.glyph.phase == .rest)
    #expect(abs(run.glyph.offset) < 0.01)
  }

  @Test func noOutputRestsOnThePrompt() {
    var run = Run()
    run.glyph.set(.idle, immediate: true)
    run.play(6, bytesPerSecond: 0)
    #expect(run.glyph.phase == .rest)
    #expect(run.glyph.travelled == 0)
    #expect(run.glyph.offset == 0)
    #expect(run.lapTimes.isEmpty)
  }

  @Test func aTrickleOnlyNudgesIt() {
    var run = Run()
    run.play(10, bytesPerSecond: 100)
    #expect(run.lapTimes.isEmpty)
    #expect(run.glyph.phase == .rest)
  }

  @Test func reduceMotionHoldsTheStillPrompt() {
    let glyph = ShellPromptGlyph(.output, reduceMotion: true)
    for _ in 0..<600 {
      glyph.event(1.4)
      glyph.step(ShellGlyphModel.step)
    }
    #expect(glyph.phase == .rest && glyph.travelled == 0 && glyph.offset == 0)
    let cells = GyroCell.seven
    let field = glyph.fill(cells)
    #expect(field.dots.count == cells.count)
    // The `>` is lit, centred in the disc: its tip and its arms' ends. No cursor.
    let lit = { (column: Int, row: Int) in field.dots[cells.firstIndex { $0.column == column && $0.row == row }!].light }
    #expect(lit(4, 3) > 0.9 && lit(2, 1) > 0.9 && lit(2, 5) > 0.9)
    // The rest is the orb's resting grid: drawn, well under the chevron.
    #expect(lit(4, 6) < 0.6 && lit(5, 1) < 0.6 && lit(4, 6) > 0.05)
  }

  @Test func theMeterTurnsSizesIntoARateThatGoesStale() {
    let meter = ShellOutputMeter()
    meter.record("sh_a", size: 1_000, at: 100)
    #expect(meter.reading(["sh_a"], at: 100) == .init(bytesPerSecond: 0, isOutput: false))
    #expect(!meter.needsProbe("sh_a", at: 100.5))
    meter.record("sh_a", size: 1_800, at: 101)
    meter.record("sh_b", size: 50, at: 101)
    meter.record("sh_b", size: 450, at: 102)
    #expect(meter.reading(["sh_a"], at: 101.5) == .init(bytesPerSecond: 800, isOutput: true))
    #expect(meter.reading(["sh_a", "sh_b"], at: 102) == .init(bytesPerSecond: 1_200, isOutput: true))
    // Two readers a moment apart: the first read stands.
    meter.record("sh_a", size: 1_810, at: 101.1)
    #expect(meter.reading(["sh_a"], at: 101.5).bytesPerSecond == 800)
    #expect(meter.needsProbe("sh_a", at: 102))
    #expect(meter.reading(["sh_a"], at: 104.5) == .init(bytesPerSecond: 0, isOutput: false))
  }

  @MainActor @Test func theModelLapsWhileTheMeterReadsSteadyOutput() {
    let meter = ShellOutputMeter()
    let model = ShellGlyphModel()
    model.meter = meter
    var size = 0
    meter.record("sh_dev", size: size, at: 0)
    var lapped = false
    for frame in 1...(60 * 12) {
      let now = Double(frame) / 60
      if frame % 60 == 0 {
        size += 800
        meter.record("sh_dev", size: size, at: now)
      }
      _ = model.advance(to: now, shellIDs: ["sh_dev"], reduceMotion: false)
      lapped = lapped || model.isLapping
    }
    #expect(lapped)
  }

  // MARK: Rest and wake (an idle dev server stops its timeline and its probe slows)

  /// Advances `model` at 60 Hz from `start` for `seconds`, returning when it first rested.
  @MainActor private func play(
    _ model: ShellGlyphModel, from start: Double, for seconds: Double, ids: [String] = ["sh_dev"],
    each: (Double) -> Void = { _ in }
  ) -> (restedAt: Double?, field: GyroField?) {
    var restedAt: Double?, field: GyroField?
    for frame in 1...Int(seconds * 60) {
      let now = start + Double(frame) / 60
      each(now)
      field = model.advance(to: now, shellIDs: ids, reduceMotion: false)
      if restedAt == nil, model.isResting(at: now, shellIDs: ids) { restedAt = now }
    }
    return (restedAt, field)
  }

  @MainActor @Test func anIdleShellRestsAtOnceAndSteppingOnDrawsNothingNew() throws {
    let meter = ShellOutputMeter()
    let model = ShellGlyphModel()
    model.meter = meter
    meter.record("sh_dev", size: 4_096, at: 0)
    let (restedAt, rested) = play(model, from: 0, for: 1)
    // First sight is settled: it needs only its phosphor to land.
    let at = try #require(restedAt)
    #expect(at < 0.5, "Rested at \(at) s")
    // What the paused timeline would have drawn over the next 10 s, with the
    // probe finding the size unchanged: the same field, so pausing is invisible.
    var size = 4_096
    let (_, later) = play(model, from: 1, for: 10) { now in
      if Int((now * 60).rounded()) % 60 == 0 { meter.record("sh_dev", size: size, at: now) }
    }
    #expect(model.isResting(at: 11, shellIDs: ["sh_dev"]))
    let before = try #require(rested), after = try #require(later)
    #expect(zip(before.dots, after.dots).allSatisfy { abs($0.light - $1.light) < 0.002 && $0.fresh == $1.fresh })
    #expect(abs(before.glow - after.glow) < 0.002)
    // Output growing wakes it on the read that sees it.
    size += 800
    meter.record("sh_dev", size: size, at: 11.5)
    #expect(!model.isResting(at: 11.5, shellIDs: ["sh_dev"]))
  }

  @MainActor @Test func afterABurstItRestsOnlyOnceHomeAndDrained() throws {
    let meter = ShellOutputMeter()
    let model = ShellGlyphModel()
    model.meter = meter
    var size = 0
    meter.record("sh_dev", size: size, at: 0)
    _ = play(model, from: 0, for: 3) { now in
      if Int((now * 60).rounded()) % 60 == 0 { size += 30_000; meter.record("sh_dev", size: size, at: now) }
    }
    #expect(model.isLapping)
    #expect(!model.isResting(at: 3, shellIDs: ["sh_dev"]))
    let (restedAt, _) = play(model, from: 3, for: 15)
    // Still: it never woke on its own.
    #expect(model.isResting(at: 18, shellIDs: ["sh_dev"]))
    let at = try #require(restedAt)
    // Not while it coasts, lands or the flow meter drains; well before forever.
    #expect(at > 6 && at < 17, "Rested at \(at) s")
    #expect(!model.isLapping)
  }

  @Test func theProbeSlowsOnlyOnceEveryShellSitsUnchanged() {
    let meter = ShellOutputMeter()
    #expect(meter.probeInterval(["sh_a"], at: 0) == .seconds(1), "Never read: read it now")
    meter.record("sh_a", size: 100, at: 0)
    meter.record("sh_a", size: 100, at: 29)
    #expect(meter.probeInterval(["sh_a"], at: 29.5) == .seconds(1))
    meter.record("sh_a", size: 100, at: 30)
    #expect(meter.probeInterval(["sh_a"], at: 30) == ShellOutputMeter.idleProbeInterval)
    // Another shell still growing keeps the pace.
    meter.record("sh_b", size: 0, at: 10)
    meter.record("sh_b", size: 50, at: 25)
    #expect(meter.probeInterval(["sh_a", "sh_b"], at: 40) == .seconds(1))
    // Growth puts it straight back to a second.
    meter.record("sh_a", size: 900, at: 40)
    #expect(meter.probeInterval(["sh_a"], at: 40) == .seconds(1))
  }

  @MainActor private final class PollScript {
    var t = 0.0
    var sleeps: [Duration] = []
    var reads: [String: [Double]] = [:]
    var wakes: [Double] = []
    let stopAfter: Int
    init(stopAfter: Int) { self.stopAfter = stopAfter }

    /// 500 bytes until t = 40, then 800 B/s for 5 s, then still.
    func size(_ id: String) throws -> Int {
      reads[id, default: []].append(t)
      if id == "sh_gone" { throw OpenCodeClientError(message: "Not found", statusCode: 404) }
      return 500 + Int(800 * min(max(t - 40, 0), 5))
    }

    func sleep(_ duration: Duration) {
      sleeps.append(duration)
      t += Double(duration.components.seconds)
      if sleeps.count == stopAfter { withUnsafeCurrentTask { $0?.cancel() } }
    }
  }

  @MainActor @Test func thePollCountsItsReadsAndWakesTheGlyphOnceWhenOutputStarts() async throws {
    let meter = ShellOutputMeter()
    let script = PollScript(stopAfter: 60)
    await Task { @MainActor in
      await ShellGlyphPoll.run(
        shellIDs: ["sh_dev", "sh_gone"], meter: meter,
        now: { script.t }, sleep: { script.sleep($0) },
        size: { try script.size($0) }, onOutput: { script.wakes.append(script.t) }
      )
    }.value
    // A shell the server no longer has is asked once.
    #expect(script.reads["sh_gone"]?.count == 1)
    let reads = script.reads["sh_dev"] ?? []
    // Every second for the first 30 s, then every 3 s while it sits unchanged.
    #expect(reads.filter { $0 < 30 }.count == 30)
    #expect(reads.filter { $0 >= 30 && $0 < 40 }.count == 4, "\(reads)")
    // Output starting again is seen within the slower pace and wakes the glyph
    // once; the probe is back to a second while it grows.
    #expect(script.wakes.count == 1)
    let wake = try #require(script.wakes.first)
    #expect(wake >= 40 && wake <= 40 + 3)
    #expect(reads.contains(wake + 1) && reads.contains(wake + 2))
  }

  // MARK: Covered sessions

  @MainActor private final class Reported {
    var values: [Bool] = []
  }

  @MainActor @Test func theDrawnProbeFollowsHiddenAncestorsAndCoveringScreens() async throws {
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    defer { window.isHidden = true }
    window.isHidden = false
    let page = UIView(), probe = DrawnProbe.ProbeView()
    let reported = Reported()
    probe.onChange = { reported.values.append($0) }
    var reports: [Bool] { reported.values }
    page.addSubview(probe)
    window.addSubview(page)
    #expect(await eventually { reports == [true] })
    // The page stack hides a covered page at rest.
    page.isHidden = true
    #expect(await eventually { reports == [true, false] })
    page.isHidden = false
    #expect(await eventually { reports == [true, false, true] })
    // Settings over Home.
    page.traitOverrides.isScreenCovered = true
    page.layoutIfNeeded()
    #expect(await eventually { reports == [true, false, true, false] })
    page.traitOverrides.isScreenCovered = false
    page.layoutIfNeeded()
    #expect(await eventually { reports == [true, false, true, false, true] })
  }
}
