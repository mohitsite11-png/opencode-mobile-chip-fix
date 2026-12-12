import Foundation

/// Notices when the call's audio can't get out: a microphone chunk's send
/// that takes over a second means the connection is backing up, and the
/// capture stream starts dropping speech (Kit's call: sends of 1–11 s, ~90%
/// of chunks dropped, while the call looked fine). Poor until sends have
/// been quick again for a few seconds, so it doesn't flicker.
nonisolated struct VoiceUplinkWatch: Equatable, Sendable {
  /// A send this slow, finished or still going, makes the connection poor.
  static let poorAfter: TimeInterval = 1.0
  /// Sends quicker than this count as healthy again.
  static let healthyUnder: TimeInterval = 0.4
  /// How long sends must stay healthy before it recovers.
  static let recoverAfter: TimeInterval = 3.0

  private(set) var isPoor = false
  private var inFlightSince: Date?
  private var lastSlowAt: Date?

  mutating func sendStarted(at now: Date) {
    inFlightSince = now
  }

  /// Returns a change of state, if the send settles it.
  mutating func sendFinished(at now: Date) -> Bool? {
    guard let started = inFlightSince else { return nil }
    inFlightSince = nil
    return evaluateElapsed(now.timeIntervalSince(started), at: now)
  }

  /// Checked on a timer: a send stuck in flight makes it poor before it
  /// returns; quiet, quick sends let it recover.
  mutating func check(at now: Date) -> Bool? {
    if let started = inFlightSince {
      return evaluateElapsed(now.timeIntervalSince(started), at: now)
    }
    if isPoor, let lastSlowAt, now.timeIntervalSince(lastSlowAt) >= Self.recoverAfter {
      isPoor = false
      return false
    }
    return nil
  }

  private mutating func evaluateElapsed(_ elapsed: TimeInterval, at now: Date) -> Bool? {
    if elapsed >= Self.healthyUnder { lastSlowAt = now }
    if elapsed >= Self.poorAfter, !isPoor {
      isPoor = true
      return true
    }
    return nil
  }
}
