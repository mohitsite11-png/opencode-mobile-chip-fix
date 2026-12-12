import Dependencies
import Foundation
import Synchronization

/// The read receipts (`POST /view`) this client has in flight or just sent,
/// so the event stream can drop their `session.viewed` echo: only another
/// client's read clears New on the phone.
///
/// The server's echo carries only the session and idle (`session.viewed`
/// has no request ID, and `/view` takes only `idle`), so a receipt matches
/// by server, session and idle. A receipt that can't echo any more goes at
/// once, so it never swallows a desktop read at the same idle: one whose
/// POST failed, or one already answered when the stream (re)connects, since
/// its echo went out on the stream that dropped.
nonisolated final class SelfViewReceipts: Sendable {
  private struct Receipt: Sendable {
    var id: UUID
    var serverID: String
    var sessionID: String
    var idle: Int64
    var deadline: ContinuousClock.Instant
    var answered = false
  }

  private let receipts = Mutex<[Receipt]>([])
  private let now: @Sendable () -> ContinuousClock.Instant

  init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
    self.now = now
  }

  /// Receipts still waiting for their echo, for tests and diagnostics.
  var pendingCount: Int {
    let now = self.now()
    return receipts.withLock { $0.count { $0.deadline > now } }
  }

  /// A receipt about to be sent; its echo may beat the POST's response.
  func begin(serverID: String, sessionID: String, idle: Int64) -> UUID {
    let now = self.now()
    let id = UUID()
    receipts.withLock { receipts in
      receipts.removeAll { $0.deadline <= now }
      receipts.append(Receipt(id: id, serverID: serverID, sessionID: sessionID, idle: idle, deadline: now.advanced(by: .seconds(10))))
    }
    return id
  }

  /// The server answered: its echo, published before the answer, gets a
  /// moment more to arrive.
  func answered(_ id: UUID) {
    let now = self.now()
    let grace = now.advanced(by: .milliseconds(500))
    receipts.withLock { receipts in
      receipts.removeAll { $0.deadline <= now }
      guard let index = receipts.firstIndex(where: { $0.id == id }) else { return }
      receipts[index].answered = true
      receipts[index].deadline = min(receipts[index].deadline, grace)
    }
  }

  /// The POST failed: nothing will echo.
  func failed(_ id: UUID) {
    receipts.withLock { receipts in receipts.removeAll { $0.id == id } }
  }

  /// A new event stream to `serverID` is open: answered receipts' echoes
  /// went out before it, on the stream that dropped. Receipts still in
  /// flight may echo on this one.
  func streamConnected(serverID: String) {
    let now = self.now()
    receipts.withLock { receipts in
      receipts.removeAll { $0.deadline <= now || $0.serverID == serverID && $0.answered }
    }
  }

  /// Whether a `session.viewed` is this client's own echo; it's consumed.
  func consumeEcho(serverID: String, sessionID: String, idle: Int64) -> Bool {
    let now = self.now()
    return receipts.withLock { receipts in
      receipts.removeAll { $0.deadline <= now }
      guard let index = receipts.firstIndex(where: {
        $0.serverID == serverID && $0.sessionID == sessionID && $0.idle == idle
      }) else { return false }
      receipts.remove(at: index)
      return true
    }
  }
}

nonisolated extension SelfViewReceipts: DependencyKey {
  fileprivate static let shared = SelfViewReceipts()
  static var liveValue: SelfViewReceipts { shared }
  static var testValue: SelfViewReceipts { SelfViewReceipts() }
}

nonisolated extension DependencyValues {
  var selfViewReceipts: SelfViewReceipts {
    get { self[SelfViewReceipts.self] }
    set { self[SelfViewReceipts.self] = newValue }
  }
}
