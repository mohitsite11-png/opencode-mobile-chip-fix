import Foundation

/// What the app icon's badge counts, left in the App Group for the
/// notification service extension. The app writes it whenever the count
/// changes; a push arriving while the app isn't live adds its session, so the
/// badge stays close to Catch Up until the app opens and counts again.
/// Session IDs, a hash of the server's identity, and its random notification
/// `ref` only: no titles, usernames, addresses, or credentials.
nonisolated struct AppBadgeLedger: Codable, Equatable, Sendable {
  /// The server whose sessions are counted: `ShareConversation.serverKey(for:)`
  /// of its persistence ID, never the ID itself.
  var serverKey: String
  /// That server's notification `ref`; pushes carrying another are left alone.
  var ref: String?
  /// The sessions the badge counts: Catch Up's.
  var sessionIDs: [String]
  /// Muted sessions, which never count.
  var mutedSessionIDs: [String]
  /// Sessions on screen in the foreground, already being read.
  var viewingSessionIDs: [String]

  var count: Int { sessionIDs.count }

  /// The badge after a push for `sessionID`, minted under `ref`; nil leaves
  /// the badge as it is. Records the session so a second push doesn't count
  /// it again.
  mutating func badge(afterPushFor sessionID: String, ref: String) -> Int? {
    guard let ownRef = self.ref, ownRef == ref,
          !mutedSessionIDs.contains(sessionID), !viewingSessionIDs.contains(sessionID) else { return nil }
    if !sessionIDs.contains(sessionID) { sessionIDs.append(sessionID) }
    return count
  }

  /// A server key as `ShareConversation.serverKey(for:)` makes it: twelve
  /// lowercase hex digits. Anything else (the plaintext persistence ID an
  /// early build stored) is never kept.
  static func isHashedKey(_ key: String) -> Bool {
    key.utf8.count == 12 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

nonisolated extension AppBadgeLedger {
  static let key = "app-badge-ledger"

  /// The App Group's defaults, or nil when this build has no App Group (an
  /// unsigned simulator build, as lab-compare makes by default): the ledger
  /// is then never read or written, and the badge still shows.
  static var groupDefaults: UserDefaults? {
    groupDefaults(groupAvailable: AppGroup.containerURL != nil)
  }

  static func groupDefaults(groupAvailable: Bool) -> UserDefaults? {
    groupAvailable ? UserDefaults(suiteName: AppGroup.identifier) : nil
  }

  /// The saved ledger. One whose server key isn't a hash is removed.
  static func load(from defaults: UserDefaults? = groupDefaults) -> AppBadgeLedger? {
    guard let defaults, let data = defaults.data(forKey: key) else { return nil }
    guard let ledger = try? JSONDecoder().decode(AppBadgeLedger.self, from: data), isHashedKey(ledger.serverKey) else {
      defaults.removeObject(forKey: key)
      return nil
    }
    return ledger
  }

  func save(to defaults: UserDefaults? = Self.groupDefaults) {
    guard Self.isHashedKey(serverKey), let data = try? JSONEncoder().encode(self) else { return }
    defaults?.set(data, forKey: Self.key)
  }

  static func remove(from defaults: UserDefaults? = groupDefaults) {
    defaults?.removeObject(forKey: key)
  }
}
