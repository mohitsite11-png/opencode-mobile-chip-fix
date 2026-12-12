import ComposableArchitecture
import Foundation

/// Mints server-schema IDs (`ServerID`) for what the app creates: message
/// IDs (ascending) and session IDs (descending). Local UI identities stay on
/// `uuid`.
nonisolated struct ServerIDClient: Sendable {
  var ascending: @Sendable (_ prefix: String) -> String
  var descending: @Sendable (_ prefix: String) -> String

  init(
    ascending: @escaping @Sendable (_ prefix: String) -> String,
    descending: @escaping @Sendable (_ prefix: String) -> String
  ) {
    self.ascending = ascending
    self.descending = descending
  }

  init(_ generator: ServerID.Generator) {
    self.init(
      ascending: { generator.next($0) },
      descending: { generator.next($0, descending: true) }
    )
  }

  /// A new message ID, `msg_` and an ascending ID.
  func messageID() -> String { ascending("msg_") }

  /// A new session ID, `ses_` and a descending ID.
  func sessionID() -> String { descending("ses_") }

  /// A new message ID from the current dependency, for code outside a reducer.
  static func currentMessageID() -> String {
    @Dependency(\.serverID) var serverID
    return serverID.messageID()
  }

  /// IDs at millisecond 0 with zero randomness, counting up from 1:
  /// `msg_00000000000100000000000000`, `msg_00000000000200000000000000`, …
  static var incrementing: Self {
    Self(ServerID.Generator(now: { 0 }, randomBytes: { Array(repeating: 0, count: $0) }))
  }
}

nonisolated extension ServerIDClient: DependencyKey {
  static let liveValue = Self(.live)
  static var testValue: Self { .incrementing }
}

nonisolated extension DependencyValues {
  var serverID: ServerIDClient {
    get { self[ServerIDClient.self] }
    set { self[ServerIDClient.self] = newValue }
  }
}
