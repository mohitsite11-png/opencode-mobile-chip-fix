import Dependencies
import Foundation
import Synchronization

/// Messages whose send failed, kept for the app's lifetime until Retry, Edit,
/// or Delete resolves them, or the server turns out to have them. A screen
/// that opens on their session (or the next draft, for a failed create)
/// shows them again as failed bubbles, so a send is never silently dropped.
nonisolated final class UndeliveredPrompts: Sendable {
  struct Entry: Equatable, Sendable {
    var pending: SessionFeature.PendingPrompt
    var reason: String
  }

  private struct Storage {
    var entries: [String: [Entry]] = [:]
    var resolvedIDs: Set<String> = []
    var seededKeys: Set<String> = []
    var persistence: ComposerPersistence?
  }

  private let storage = Mutex(Storage())

  func bind(_ persistence: ComposerPersistence) {
    storage.withLock { storage in
      if storage.persistence?.identity != persistence.identity {
        storage.seededKeys.removeAll()
      }
      storage.persistence = persistence
    }
  }

  /// `sessionID` is nil when the session itself couldn't be created. Keeping a
  /// message again (a retry that failed, a draft's new session) moves it.
  func keep(_ pending: SessionFeature.PendingPrompt, reason: String, serverKey: String, sessionID: String?) {
    let persistence = storage.withLock { storage -> ComposerPersistence? in
      storage.resolvedIDs.remove(pending.messageID)
      Self.remove([pending.messageID], from: &storage.entries)
      storage.entries[Self.key(serverKey: serverKey, sessionID: sessionID), default: []]
        .append(Entry(pending: pending, reason: reason))
      return storage.persistence
    }
    persistence?.markUndelivered(pending, reason, serverKey, sessionID)
  }

  /// In the order they failed.
  func entries(serverKey: String, sessionID: String?) -> [Entry] {
    let key = Self.key(serverKey: serverKey, sessionID: sessionID)
    let persistence = storage.withLock { storage -> ComposerPersistence? in
      guard !storage.seededKeys.contains(key) else { return nil }
      return storage.persistence
    }
    let persisted = persistence?.loadUndelivered(serverKey, sessionID) ?? []
    return storage.withLock { storage in
      if persistence != nil, !storage.seededKeys.contains(key) {
        storage.seededKeys.insert(key)
        if !persisted.isEmpty {
          var existing = storage.entries[key] ?? []
          let knownIDs = Set(existing.map(\.pending.messageID)).union(storage.resolvedIDs)
          let restored = persisted.filter { !knownIDs.contains($0.pending.messageID) }
          existing.insert(contentsOf: restored, at: 0)
          storage.entries[key] = existing
        }
      }
      return storage.entries[key] ?? []
    }
  }

  func resolve(messageIDs: Set<String>) {
    guard !messageIDs.isEmpty else { return }
    let persistence = storage.withLock { storage -> ComposerPersistence? in
      storage.resolvedIDs.formUnion(messageIDs)
      Self.remove(messageIDs, from: &storage.entries)
      return storage.persistence
    }
    persistence?.settlePrompts(messageIDs)
  }

  private static func remove(_ messageIDs: Set<String>, from entries: inout [String: [Entry]]) {
    guard !entries.isEmpty else { return }
    for key in entries.keys {
      entries[key]?.removeAll { messageIDs.contains($0.pending.messageID) }
      if entries[key]?.isEmpty == true { entries[key] = nil }
    }
  }

  private static func key(serverKey: String, sessionID: String?) -> String {
    "\(serverKey)|\(sessionID ?? "new-session")"
  }
}

nonisolated extension UndeliveredPrompts: DependencyKey {
  static let liveValue = UndeliveredPrompts()
  static var testValue: UndeliveredPrompts { UndeliveredPrompts() }
}

nonisolated extension DependencyValues {
  var undeliveredPrompts: UndeliveredPrompts {
    get { self[UndeliveredPrompts.self] }
    set { self[UndeliveredPrompts.self] = newValue }
  }
}
