import Foundation

/// When `LiveRTCAudioDevice`'s playout thread wakes and what's due then. It
/// pulls WebRTC's 10 ms frames as real time passes and hands on 40 ms
/// chunks, so it wakes on 20 ms boundaries since playout began: each wake
/// finds two frames due, and every other one completes a chunk the moment
/// its last frame is due, as early as waking every 5 ms would.
nonisolated enum LiveRTCPlayoutClock {
  static let wake: UInt64 = 20_000_000

  /// Seconds from `elapsed` (nanoseconds since playout began) to the next
  /// boundary.
  static func sleep(elapsed: UInt64) -> TimeInterval {
    let next = (elapsed / wake + 1) * wake
    return Double(next - elapsed) / 1e9
  }

  /// Where the frames due at `elapsed` start and how many to pull, after
  /// `pulled` samples so far. More than a second behind (the app was
  /// suspended), it skips ahead rather than replay the backlog.
  static func due(elapsed: UInt64, pulled: Int, rate: Double, pullFrames: Int) -> (start: Int, frames: Int) {
    // Whole microseconds, in integers: a boundary never reads a hair early.
    let due = Int(elapsed / 1_000 * UInt64(rate) / 1_000_000)
    let start = due - pulled > Int(rate) ? due - pullFrames : pulled
    return (start, max(0, (due - start) / pullFrames))
  }
}
