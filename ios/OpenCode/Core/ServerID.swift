import Foundation
import Synchronization

/// IDs in the server's own shape (packages/schema/src/identifier.ts
/// `create`): a prefix (`msg_`, `ses_`), 12 lowercase hex characters of
/// milliseconds × 0x1000 plus a counter that restarts each millisecond, then
/// 14 random base62 characters. Ascending IDs sort as text in the order they
/// were made, next to the server's and desktop's; descending ones (sessions)
/// invert the time so the newest sorts first.
///
/// Foundation only: the share extension mints its IDs here too.
nonisolated enum ServerID {
  static let randomLength = 14
  private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)

  /// The 12 hex characters for one tick. Like the server, a counter past
  /// 0xfff carries into the time and the value keeps its low 48 bits.
  static func timePart(milliseconds: UInt64, counter: UInt64, descending: Bool) -> String {
    let current = milliseconds &* 0x1000 &+ counter
    let value = descending ? ~current : current
    return (0..<6).map { String(format: "%02x", (value >> UInt64(40 - 8 * $0)) & 0xff) }.joined()
  }

  /// One base62 character per byte, `byte % 62` as the server does.
  static func randomPart(_ bytes: some Sequence<UInt8>) -> String {
    String(decoding: bytes.map { alphabet[Int($0 % 62)] }, as: UTF8.self)
  }

  static func milliseconds(_ date: Date) -> UInt64 {
    UInt64(max(0, date.timeIntervalSince1970 * 1000))
  }

  /// A client-made session ID (`ses_`, descending time, and the last 14
  /// letters and digits of `entropy`), so sessions created on this phone sort
  /// among the server's own and a retried create finds the one it already made.
  static func newSessionID(at date: Date = Date(), entropy: String = UUID().uuidString) -> String {
    let time = timePart(milliseconds: milliseconds(date), counter: 1, descending: true)
    let random = entropy.split(separator: "_").last.map(String.init) ?? entropy
    let tail = String(random.filter { $0.isLetter || $0.isNumber }.suffix(randomLength))
    return "ses_" + time + tail.padding(toLength: randomLength, withPad: "0", startingAt: 0)
  }

  /// Mints IDs from a clock and random bytes, holding the server's
  /// last-millisecond counter so IDs made in the same millisecond still
  /// ascend. Ascending and descending IDs share the counter, as there.
  final class Generator: Sendable {
    private let tick = Mutex<(milliseconds: UInt64, counter: UInt64)>((0, 0))
    private let now: @Sendable () -> UInt64
    private let randomBytes: @Sendable (Int) -> [UInt8]

    init(now: @escaping @Sendable () -> UInt64, randomBytes: @escaping @Sendable (Int) -> [UInt8]) {
      self.now = now
      self.randomBytes = randomBytes
    }

    func next(_ prefix: String, descending: Bool = false) -> String {
      let milliseconds = now()
      let counter = tick.withLock { tick in
        if tick.milliseconds != milliseconds {
          tick = (milliseconds, 0)
        }
        tick.counter += 1
        return tick.counter
      }
      return prefix
        + ServerID.timePart(milliseconds: milliseconds, counter: counter, descending: descending)
        + ServerID.randomPart(randomBytes(ServerID.randomLength))
    }

    static let live = Generator(
      now: { ServerID.milliseconds(Date()) },
      randomBytes: { count in (0..<count).map { _ in UInt8.random(in: .min ... .max) } }
    )
  }
}
