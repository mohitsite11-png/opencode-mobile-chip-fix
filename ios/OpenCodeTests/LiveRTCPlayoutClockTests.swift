import Foundation
import Testing
@testable import OpenCode

struct LiveRTCPlayoutClockTests {
  private let rate = 24_000.0
  private var pullFrames: Int { Int(rate / 100) }

  /// Runs the playout loop's arithmetic on a fake clock: each wake lands
  /// `late(n)` nanoseconds after the boundary it slept for.
  private func run(seconds: Double, late: (Int) -> UInt64) -> (wakes: Int, chunks: [UInt64], frames: Int) {
    let end = UInt64(seconds * 1e9)
    var now: UInt64 = 0, pulled = 0, buffered = 0, wakes = 0
    var chunks: [UInt64] = []
    while now <= end {
      wakes += 1
      let due = LiveRTCPlayoutClock.due(elapsed: now, pulled: pulled, rate: rate, pullFrames: pullFrames)
      pulled = due.start
      for _ in 0..<due.frames {
        pulled += pullFrames
        buffered += pullFrames
        if buffered >= pullFrames * 4 {
          chunks.append(now)
          buffered = 0
        }
      }
      now += UInt64((LiveRTCPlayoutClock.sleep(elapsed: now) * 1e9).rounded()) + late(wakes)
    }
    return (wakes, chunks, pulled)
  }

  @Test func wakesFiftyTimesASecondAndHandsEachChunkOnWhenItsDue() {
    let result = run(seconds: 2) { _ in 0 }
    #expect(result.wakes == 101, "Was 401 at a 5 ms sleep")
    #expect(result.frames == Int(2 * rate))
    #expect(result.chunks.count == 50)
    // Chunk n's last frame is due at 40(n + 1) ms: it goes out then, not later.
    for (index, time) in result.chunks.enumerated() {
      #expect(time == UInt64(index + 1) * 40_000_000, "chunk \(index) at \(time)")
    }
  }

  @Test func lateWakesKeepTheChunkCadenceWithoutDrift() {
    // Timer slack: up to 3 ms late, never early.
    let result = run(seconds: 2) { UInt64(($0 * 7919) % 3_000_000) }
    #expect(result.wakes <= 101)
    #expect(result.chunks.count >= 49)
    for (index, time) in result.chunks.enumerated() {
      let due = UInt64(index + 1) * 40_000_000
      #expect(time >= due && time < due + 3_000_000, "chunk \(index) at \(time)")
    }
  }

  @Test func aLongStallSkipsAheadInsteadOfReplaying() {
    let pullFrames = pullFrames
    let due = LiveRTCPlayoutClock.due(elapsed: 5_000_000_000, pulled: 4_800, rate: rate, pullFrames: pullFrames)
    #expect(due.start == 120_000 - pullFrames)
    #expect(due.frames == 1)
    #expect(LiveRTCPlayoutClock.sleep(elapsed: 0) == 0.02)
    #expect(abs(LiveRTCPlayoutClock.sleep(elapsed: 39_999_000) - 0.000001) < 1e-9)
  }
}
