import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

// Client-made IDs share the server's time-sortable shape
// (packages/schema/src/identifier.ts), so desktop's text order puts an
// iPhone message where it was sent.

@Suite nonisolated struct ServerIDTests {
  /// 1_800_000_000_000 ms; vectors from identifier.ts `create(_, timestamp)`.
  static let t: UInt64 = 1_800_000_000_000

  /// Real IDs minted by a V2 server.
  static let serverMessageIDs = [
    "msg_15cb96740001QQuLgSGsIe7ZHF",
    "msg_15cb9756c0013ejzKF7iwmJ5Uu",
    "msg_15cb958ee001VUzU2UovIT3oNL",
    "msg_11a3e095b001b2ncKsYKEYDBv2",
  ]
  static let serverSessionIDs = ["ses_ea349f5a5ffetR02vVNOiuDVWu", "ses_ecbf5e0b9ffeIrOHT5OMg2FT62"]

  static func matches(_ id: String, prefix: String) -> Bool {
    id.wholeMatch(of: /(msg|ses)_[0-9a-f]{12}[0-9A-Za-z]{14}/) != nil && id.hasPrefix(prefix)
  }

  final class Clock: Sendable {
    let milliseconds: LockIsolated<UInt64>
    init(_ milliseconds: UInt64) { self.milliseconds = LockIsolated(milliseconds) }
  }

  static func generator(_ clock: Clock) -> ServerID.Generator {
    ServerID.Generator(now: { clock.milliseconds.value }, randomBytes: { (0..<$0).map { _ in .random(in: .min ... .max) } })
  }

  @Test func matchesTheServersTimeVectors() {
    let clock = Clock(Self.t)
    let generator = Self.generator(clock)
    #expect(generator.next("msg_").prefix(16) == "msg_3185c5000001")
    #expect(generator.next("msg_").prefix(16) == "msg_3185c5000002")
    clock.milliseconds.setValue(Self.t + 1)
    #expect(generator.next("ses_", descending: true).prefix(16) == "ses_ce7a3affeffe")
  }

  @Test func overflowingTheCounterCarriesIntoTheTimeLikeTheServer() {
    let generator = Self.generator(Clock(Self.t + 2))
    let ids = (0..<4096).map { _ in generator.next("msg_") }
    #expect(ids[4093].prefix(16) == "msg_3185c5002ffe")
    #expect(ids[4094].prefix(16) == "msg_3185c5002fff")
    #expect(ids[4095].prefix(16) == "msg_3185c5003000")
    #expect(ids == ids.sorted())
  }

  @Test func idsMadeInSequenceSortAsText() {
    let clock = Clock(Self.t)
    let generator = Self.generator(clock)
    var ids: [String] = []
    for millisecond in 0..<5 {
      clock.milliseconds.setValue(Self.t + UInt64(millisecond))
      for _ in 0..<500 { ids.append(generator.next("msg_")) }
    }
    #expect(Set(ids).count == ids.count)
    #expect(ids == ids.sorted(), "Same-millisecond and cross-millisecond IDs ascend as plain strings")

    clock.milliseconds.setValue(Self.t + 10)
    let sessions = (0..<3).map { _ in generator.next("ses_", descending: true) }
    clock.milliseconds.setValue(Self.t + 11)
    let newer = generator.next("ses_", descending: true)
    #expect(sessions == sessions.sorted(by: >), "Sessions descend")
    #expect(newer < sessions.last!, "A newer session sorts first")
  }

  @Test func liveIDsHaveTheServersShapeAndSortAfterOlderServerIDs() {
    let client = ServerIDClient.liveValue
    let messages = (0..<200).map { _ in client.messageID() }
    let session = client.sessionID()
    for id in messages { #expect(Self.matches(id, prefix: "msg_") && id.count == 30) }
    #expect(Self.matches(session, prefix: "ses_") && session.count == 30)
    for id in Self.serverMessageIDs { #expect(Self.matches(id, prefix: "msg_")) }
    for id in Self.serverSessionIDs { #expect(Self.matches(id, prefix: "ses_")) }
    #expect(messages == messages.sorted())
    for id in Self.serverMessageIDs { #expect(id < messages[0], "Made now, after every older server message") }
    for id in Self.serverSessionIDs { #expect(session < id, "Made now, so it sorts before older sessions") }
    let now = Date()
    let made = TranscriptTimeStamps.date(ofID: messages[0], now: now)
    #expect(made.map { abs($0.timeIntervalSince(now)) < 5 } == true, "The time part reads back as now")
  }

  @Test func randomCharactersFollowTheServersAlphabet() {
    #expect(ServerID.randomPart([0, 9, 10, 35, 36, 61, 62, 255]) == "09AZaz07")
  }

  @Test func incrementingIsDeterministic() {
    let client = ServerIDClient.incrementing
    #expect(client.messageID() == "msg_00000000000100000000000000")
    #expect(client.messageID() == "msg_00000000000200000000000000")
    #expect(client.sessionID() == "ses_fffffffffffc00000000000000")
  }

  @Test func shareSheetIDsUseTheSameShape() {
    let first = ShareSendRequest.newMessageID()
    let second = ShareSendRequest.newMessageID()
    #expect(Self.matches(first, prefix: "msg_") && first < second)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    // The session's randomness is the message ID's random tail, not its time.
    #expect(ServerID.newSessionID(at: date, entropy: "msg_15cb96740001QQuLgSGsIe7ZHF") == "ses_ce7a3afffffeQQuLgSGsIe7ZHF")
  }
}
