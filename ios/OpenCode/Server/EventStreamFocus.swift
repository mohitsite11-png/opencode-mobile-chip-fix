import ComposableArchitecture
import Foundation
import Synchronization

/// The sessions on screen, which the event stream must never shed deltas for
/// (`EventBatcher`). Each window publishes its own set under its
/// `SceneWindow` id, so on iPad a session counts while any window shows it.
/// A window that closes without clearing its set only keeps those sessions
/// whole, never the other way round.
nonisolated struct EventStreamFocusClient: Sendable {
  var publish: @Sendable (_ owner: UUID, _ sessionIDs: Set<String>) -> Void
  var contains: @Sendable (_ sessionID: String) -> Bool

  /// One process-wide store; tests make their own.
  static func inMemory() -> Self {
    let store = Mutex([UUID: Set<String>]())
    return Self(
      publish: { owner, sessionIDs in
        store.withLock { $0[owner] = sessionIDs.isEmpty ? nil : sessionIDs }
      },
      contains: { sessionID in
        store.withLock { $0.values.contains { $0.contains(sessionID) } }
      }
    )
  }
}

nonisolated extension EventStreamFocusClient: DependencyKey {
  static let liveValue = inMemory()
  /// Every session counts as on screen, so tests shed nothing unless they
  /// install their own.
  static let testValue = Self(publish: { _, _ in }, contains: { _ in true })
}

nonisolated extension DependencyValues {
  var eventStreamFocus: EventStreamFocusClient {
    get { self[EventStreamFocusClient.self] }
    set { self[EventStreamFocusClient.self] = newValue }
  }
}
