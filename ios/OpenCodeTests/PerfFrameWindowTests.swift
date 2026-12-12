#if DEBUG || PERF
import Foundation
import QuartzCore
import Testing
import UIKit
@testable import OpenCode

/// `PerfFrameClock` and `PerfFrameWindow`: the smoothness suite counts only
/// callbacks that came past their deadline, whatever rate the display ran.
struct PerfFrameWindowTests {
  /// Feeds callbacks at `timestamps`, each scheduled for the next by
  /// `periods` (seconds), and sums every frame after the first.
  private func window(_ timestamps: [CFTimeInterval], periods: [CFTimeInterval]) -> (PerfFrameWindow, [PerfFrameClock.Frame]) {
    var clock = PerfFrameClock()
    var window = PerfFrameWindow()
    var frames: [PerfFrameClock.Frame] = []
    for (timestamp, period) in zip(timestamps, periods) {
      if let frame = clock.tick(timestamp: timestamp, target: timestamp + period) {
        window.add(frame)
        frames.append(frame)
      }
    }
    return (window, frames)
  }

  /// Callbacks on every refresh of `period`, starting at `start`.
  private func steady(_ count: Int, period: CFTimeInterval, from start: CFTimeInterval = 100) -> [CFTimeInterval] {
    (0..<count).map { start + Double($0) * period }
  }

  @Test func onTimeFramesCountNothing() {
    let period = 1.0 / 60
    let (window, _) = window(steady(31, period: period), periods: Array(repeating: period, count: 31))
    #expect(window.frames == 30)
    #expect(window.long == 0 && window.dropped == 0 && window.hitchMs == 0)
    #expect(window.stalls == [0, 0, 0])
    #expect(abs(window.spanMs - 500) < 0.01)
  }

  @Test func sixtyToOneTwentyIsNoDrop() {
    let slow = 1.0 / 60, fast = 1.0 / 120
    let timestamps = steady(10, period: slow) + steady(20, period: fast, from: 100 + 10 * slow)
    let periods = Array(repeating: slow, count: 10) + Array(repeating: fast, count: 20)
    let (window, frames) = window(timestamps, periods: periods)
    #expect(window.long == 0 && window.dropped == 0 && window.stalls == [0, 0, 0])
    #expect(frames.allSatisfy { $0.lateMs == 0 })
  }

  @Test func oneTwentyToSixtyIsNoDrop() {
    let slow = 1.0 / 60, fast = 1.0 / 120
    let timestamps = steady(20, period: fast) + steady(10, period: slow, from: 100 + 20 * fast)
    let periods = Array(repeating: fast, count: 20) + Array(repeating: slow, count: 10)
    let (window, _) = window(timestamps, periods: periods)
    #expect(window.long == 0 && window.dropped == 0 && window.stalls == [0, 0, 0])
  }

  @Test func aSteadyThirtyOrTwentyHertzCadenceIsNoStall() {
    for period in [1.0 / 30, 0.05] {
      let (window, _) = window(steady(20, period: period), periods: Array(repeating: period, count: 20))
      #expect(window.long == 0 && window.dropped == 0, "\(period)")
      #expect(window.stalls == [0, 0, 0], "a 50 ms cadence isn't a 50 ms stall")
      #expect(window.maxLateMs == 0)
    }
  }

  @Test func aLateCallbackCountsItsLatenessAndTheFramesItDropped() {
    let period = 1.0 / 60
    // Due at 100 + 2p; the main thread was busy and it came four refreshes later.
    let timestamps = [100, 100 + period, 100 + 6 * period, 100 + 7 * period]
    let (window, frames) = window(timestamps, periods: Array(repeating: period, count: 4))
    #expect(abs(frames[1].lateMs - 4_000 * period) < 0.01)
    #expect(abs(frames[1].intervalMs - 5_000 * period) < 0.01)
    #expect(window.long == 1 && window.dropped == 4)
    #expect(abs(window.hitchMs - 4_000 * period) < 0.01)
    #expect(window.stalls == [1, 0, 0])
  }

  @Test func stallsCountAgainstEveryThresholdTheyPass() {
    let period = 1.0 / 60
    var window = PerfFrameWindow()
    let stalled = [40.0, 50, 120, 300].map {
      window.add(PerfFrameClock.Frame(intervalMs: $0 + 1_000 * period, periodMs: 1_000 * period, lateMs: $0))
    }
    #expect(stalled == [false, true, true, true])
    #expect(window.stalls == [3, 2, 1])
    #expect(window.maxLateMs == 300)
  }

  @Test func infoPlistEnablesProMotion120HzOnPhone() {
    let enabled = Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool
    #expect(enabled == true)
  }

  @MainActor
  @Test func proMotion120HzFrameRateRangeAndClockIntervals() async {
    let range = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    final class Probe: NSObject {
      var samples: [(timestamp: CFTimeInterval, target: CFTimeInterval)] = []
      var continuation: CheckedContinuation<Void, Never>?
      @objc func tick(_ link: CADisplayLink) {
        samples.append((link.timestamp, link.targetTimestamp))
        if samples.count >= 12 {
          link.invalidate()
          continuation?.resume()
          continuation = nil
        }
      }
    }
    let probe = Probe()
    let link = CADisplayLink(target: probe, selector: #selector(Probe.tick(_:)))
    link.preferredFrameRateRange = range
    #expect(link.preferredFrameRateRange.minimum == 80)
    #expect(link.preferredFrameRateRange.maximum == 120)
    #expect(link.preferredFrameRateRange.preferred == 120)

    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      probe.continuation = continuation
      link.add(to: .main, forMode: .common)
    }

    var clock = PerfFrameClock()
    var frames: [PerfFrameClock.Frame] = []
    for sample in probe.samples {
      if let frame = clock.tick(timestamp: sample.timestamp, target: sample.target) {
        frames.append(frame)
      }
    }
    #expect(frames.count == 11)
    let meanPeriodMs = frames.map(\.periodMs).reduce(0, +) / Double(frames.count)
    let meanIntervalMs = frames.map(\.intervalMs).reduce(0, +) / Double(frames.count)
    let screenMaxFps = UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }
      .first ?? 60
    NSLog(
      "[ProMotionTrace] screenMaxFps=%d preferredRange=80..120(120) meanPeriodMs=%.3f meanIntervalMs=%.3f samples=%d",
      screenMaxFps, meanPeriodMs, meanIntervalMs, frames.count
    )
    // A preferred rate is a request, not a callback deadline guarantee. Shared
    // simulator workers can miss refreshes or run at a lower display cadence.
    // Check that the clock preserves their elapsed time rather than enforcing
    // a host-speed budget; the deterministic cadence checks below own 120 Hz.
    #expect(frames.allSatisfy { $0.periodMs.isFinite && $0.periodMs > 0 })
    #expect(frames.allSatisfy { $0.intervalMs.isFinite && $0.intervalMs > 0 })
    let observedSpanMs = (probe.samples[11].timestamp - probe.samples[0].timestamp) * 1_000
    #expect(abs(frames.map(\.intervalMs).reduce(0, +) - observedSpanMs) < 0.001)

    // Verify 120 Hz (8.33 ms) cadence through PerfFrameClock and AnimationTimeScale.sample.
    let proMotionPeriod = 1.0 / 120.0
    let (_, proMotionFrames) = window(
      steady(25, period: proMotionPeriod),
      periods: Array(repeating: proMotionPeriod, count: 25)
    )
    #expect(proMotionFrames.count == 24)
    #expect(proMotionFrames.allSatisfy { abs($0.periodMs - 8.3333) < 0.01 && abs($0.intervalMs - 8.3333) < 0.01 && $0.lateMs == 0 })

    // Compare DrawerSpring (0 -> 330 pt) sampled at 60 Hz (16.67 ms) vs 120 Hz (8.33 ms).
    func runDrawerTrace(period: CFTimeInterval) -> (frames: Int, maxStepPt: CGFloat, arrivedMs: Double) {
      let clock = AnimationTimeScale()
      var prevTarget: CFTimeInterval = 0
      var t: CFTimeInterval = 100
      var spring = DrawerSpring(position: 0, velocity: 0, target: 330, bounds: 0...330)
      var frames = 0
      var maxStep: CGFloat = 0
      var arrivedMs = 0.0
      for i in 1...120 {
        let prevPos = spring.position
        let sample = clock.sample(timestamp: t, targetTimestamp: t + period, previousTargetTimestamp: &prevTarget, maxFrames: 1)
        t += period
        let events = spring.step(CGFloat(sample.dt))
        frames = i
        maxStep = max(maxStep, abs(spring.position - prevPos))
        if events.contains(.arrived), arrivedMs == 0 {
          arrivedMs = Double(i) * period * 1_000
        }
        if events.contains(.settled) { break }
      }
      return (frames, maxStep, arrivedMs)
    }
    let trace60 = runDrawerTrace(period: 1.0 / 60.0)
    let trace120 = runDrawerTrace(period: 1.0 / 120.0)
    NSLog(
      "[ProMotionSpringTrace] 60Hz(dt=16.67ms): frames=%d maxStepPt=%.2f arrivedMs=%.1f | 120Hz(dt=8.33ms): frames=%d maxStepPt=%.2f arrivedMs=%.1f",
      trace60.frames, trace60.maxStepPt, trace60.arrivedMs, trace120.frames, trace120.maxStepPt, trace120.arrivedMs
    )
    #expect(trace120.frames > trace60.frames)
    #expect(trace120.maxStepPt < trace60.maxStepPt * 0.6)
    #expect(abs(trace120.arrivedMs - trace60.arrivedMs) < 17)
  }

  @Test @MainActor
  func transcriptFollowerDisplayLinkDoesNotRequestAbove60Hz() {
    let link = DisplayLinkTarget.link { _ in }
    defer { link.invalidate() }
    let range = link.preferredFrameRateRange
    #expect(range.maximum <= 60)
    #expect((range.preferred ?? 0) <= 60)
  }

  @Test func transitionTrackerWaitsForCommitAndCountsFrameZeroStalls() {
    let p = 1.0 / 60.0

    // 1. Pre-commit tick 0.3 ms after tap must not record a bogus 0 ms firstFrameMs;
    // the 150 ms SwiftUI commit stall that follows is captured in both firstFrameMs and maxStallMs.
    var preCommit = PerfTransitionTracker()
    let began1 = preCommit.begin("picker_open", at: 100.002, windowMs: 300)
    #expect(began1)
    // Display link fires before Core Animation commit at 100.0023:
    let earlyTick = preCommit.tick(timestamp: 100.0023, targetTimestamp: 100.0023 + p)
    #expect(earlyTick.isEmpty)
    // SwiftUI body + layout commits at 100.152:
    preCommit.noteCommitted(at: 100.152)
    // Next callback arrives late at 100.169 (150 ms past 100.019 deadline):
    let postCommitTick = preCommit.tick(timestamp: 100.169, targetTimestamp: 100.169 + p)
    #expect(postCommitTick.isEmpty)
    // Steady frames finish out the 300 ms window:
    var out1: [PerfTransitionTracker.Sample] = []
    var t = 100.169 + p
    while out1.isEmpty {
      out1 = preCommit.tick(timestamp: t, targetTimestamp: t + p)
      t += p
    }
    #expect(out1.count == 1)
    #expect(out1[0].firstFrameMs >= 180 && out1[0].firstFrameMs <= 190)
    #expect(out1[0].maxStallMs >= 148 && out1[0].maxStallMs <= 152)
    #expect(out1[0].hitchMs == out1[0].maxStallMs)

    // 2. Synchronous stall inside the tap handler before the woken link's very first tick
    // is still counted in maxStallMs and hitchMs instead of dropped.
    var syncStall = PerfTransitionTracker()
    let began2 = syncStall.begin("picker_open", at: 200.0, windowMs: 300)
    #expect(began2)
    syncStall.noteCommitted(at: 200.140)
    // First tick after waking from paused arrives 140 ms after start (~123 ms past first period):
    let firstSyncTick = syncStall.tick(timestamp: 200.140, targetTimestamp: 200.140 + p)
    #expect(firstSyncTick.isEmpty)
    var out2: [PerfTransitionTracker.Sample] = []
    t = 200.140 + p
    while out2.isEmpty {
      out2 = syncStall.tick(timestamp: t, targetTimestamp: t + p)
      t += p
    }
    #expect(out2.count == 1)
    #expect(out2[0].firstFrameMs >= 155 && out2[0].firstFrameMs <= 160)
    #expect(out2[0].maxStallMs >= 122 && out2[0].maxStallMs <= 125)
    #expect(out2[0].hitchMs == out2[0].maxStallMs)

    // 3. Fast hitch-free transition reports real ~25 ms display latency and 0 stall.
    var fast = PerfTransitionTracker()
    let began3 = fast.begin("picker_close", at: 300.002, windowMs: 200)
    #expect(began3)
    fast.noteCommitted(at: 300.005)
    var out3: [PerfTransitionTracker.Sample] = []
    t = 300.010
    while out3.isEmpty {
      out3 = fast.tick(timestamp: t, targetTimestamp: t + p)
      t += p
    }
    #expect(out3.count == 1)
    #expect(out3[0].firstFrameMs >= 20 && out3[0].firstFrameMs <= 30)
    #expect(out3[0].maxStallMs == 0)
    #expect(out3[0].hitchMs == 0)
  }
}
#endif
