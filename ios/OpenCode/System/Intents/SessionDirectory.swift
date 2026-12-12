import Foundation
import Synchronization

/// What Siri, Shortcuts, the Action button, quick actions and Spotlight know
/// about your sessions, so they can offer and resolve them without the
/// network. Home publishes it to the App Group as the list changes. It holds
/// titles and project names only: never message text or credentials.
/// The widgets extension has no App Group: its controls read a trimmed copy
/// the app keeps in a keychain group the two share (`forControls`,
/// `ControlDirectoryStore`).
nonisolated struct SessionDirectory: Codable, Equatable, Sendable {
  static let currentVersion = 1
  /// Recent sessions kept per server, besides pinned ones.
  static let maximumSessions = 100
  static let maximumProjects = 30

  /// No times: a server's `sessions` are in recency order, so a run's
  /// activity changes nothing here unless it moves a session up the list.
  struct Session: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var projectID: String
    /// Nil for sessions outside any project.
    var projectName: String?
  }

  struct Project: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    /// Where a session in it starts; Ask OpenCode creates one in the background.
    var directory: String
  }

  /// One saved server's sessions.
  struct Server: Codable, Equatable, Sendable {
    /// `SessionDirectory.serverKey(for:)` of the server's persistence ID.
    var key: String
    var name: String
    var lastViewedSessionID: String?
    /// In drawer order.
    var pinnedIDs: [String]
    /// Newest first, pinned ones included.
    var sessions: [Session]
    /// Most recently used first.
    var projects: [Project]

    func session(_ id: String) -> Session? { sessions.first { $0.id == id } }
    func project(_ id: String) -> Project? { projects.first { $0.id == id } }

    var pinned: [Session] { pinnedIDs.compactMap(session) }
    var recents: [Session] { sessions.filter { !pinnedIDs.contains($0.id) } }

    /// The session you'd see on opening the app: the last one viewed, else
    /// the newest.
    var lastViewed: Session? {
      lastViewedSessionID.flatMap(session) ?? sessions.first
    }
  }

  var version = Self.currentVersion
  /// The server the app last showed; choices without a server mean this one.
  var currentServerKey: String?
  var servers: [String: Server] = [:]

  var current: Server? { currentServerKey.flatMap { servers[$0] } }

  /// Records a server's sessions and makes it the current one. Returns the
  /// entry it replaced.
  @discardableResult
  mutating func publish(_ server: Server) -> Server? {
    currentServerKey = server.key
    return servers.updateValue(server, forKey: server.key)
  }

  @discardableResult
  mutating func removeServer(_ key: String) -> Server? {
    if currentServerKey == key { currentServerKey = nil }
    return servers.removeValue(forKey: key)
  }

  // The App Group file and its server keys are the app's; the widgets
  // extension only reads the controls' copy.
  #if !OPENCODE_WIDGETS
  /// A short, stable, non-reversible name for a saved server, so session
  /// IDs handed to the system never carry its address or username.
  static func serverKey(for persistenceID: String) -> String {
    ShareConversation.serverKey(for: persistenceID)
  }

  // MARK: Storage

  static var fileURL: URL {
    (AppGroup.containerURL ?? .cachesDirectory).appending(component: "system-sessions.json")
  }

  static func load(from url: URL = fileURL) -> Self? {
    guard let data = try? Data(contentsOf: url),
          let directory = try? JSONDecoder().decode(Self.self, from: data),
          directory.version == currentVersion else { return nil }
    return directory
  }

  static func loadOrEmpty(from url: URL = fileURL) -> Self {
    load(from: url) ?? Self()
  }

  func write(to url: URL = fileURL) {
    guard let data = try? JSONEncoder().encode(self) else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: [.atomic, .completeFileProtection])
  }
  #endif
}

// MARK: Controls

nonisolated extension SessionDirectory {
  /// Recent sessions a control can offer per server, besides pinned ones.
  static let maximumControlSessions = 50

  /// What the widgets extension gets: every server's pinned sessions, its
  /// newest recents and the last viewed one, with project names but not
  /// their folders or the server's name.
  var forControls: Self {
    var copy = self
    copy.servers = servers.mapValues { server in
      var server = server
      // Controls never show it, and an unnamed server's name can be its address.
      server.name = ""
      let kept = Set(server.pinnedIDs)
        .union(server.recents.prefix(Self.maximumControlSessions).map(\.id))
        .union(server.lastViewedSessionID.map { [$0] } ?? [])
      server.sessions = server.sessions.filter { kept.contains($0.id) }
      server.projects = server.projects.map { Project(id: $0.id, name: $0.name, directory: "") }
      return server
    }
    return copy
  }

  /// What the intents' queries offer: the App Group's directory in the app,
  /// the controls' copy in the widgets extension, where the system runs a
  /// control's configuration.
  static func forQueries() -> Self {
    #if OPENCODE_WIDGETS
    ControlDirectoryStore.live.load() ?? Self()
    #else
    loadOrEmpty()
    #endif
  }
}

/// The controls' copy of the directory: one keychain item in an access group
/// only the app and the widgets extension have (both provisioning profiles
/// already allow any of the team's groups, so this needs no App Group or
/// capability for the extension). Kept after first unlock, so a Lock Screen
/// control still reads it.
nonisolated struct ControlDirectoryStore: Sendable {
  var load: @Sendable () -> SessionDirectory?
  var save: @Sendable (SessionDirectory) -> Void

  static let accessGroup = "5NZ4Q7NXJ4.ai.opencode.mobilecode.controls"
  static let live = Self.keychain(service: "ai.opencode.mobilecode.controls", accessGroup: accessGroup)

  static func keychain(service: String, accessGroup: String?) -> Self {
    backed(by: .deviceOnly(service: service, accessGroup: accessGroup))
  }

  static func inMemory() -> Self {
    backed(by: .inMemory())
  }

  /// Reads `store` once, then answers from what it last read or saved, so
  /// comparing before a save costs no keychain read. Only the app writes
  /// the item; the widgets extension only reads it.
  static func remembering(_ store: Self) -> Self {
    // Nil until the first read; then the item's value, itself possibly nil.
    let known = Mutex<SessionDirectory??>(nil)
    return Self(
      load: {
        if let directory = known.withLock({ $0 }) { return directory }
        let directory = store.load()
        known.withLock { $0 = .some(directory) }
        return directory
      },
      save: { directory in
        store.save(directory)
        known.withLock { $0 = .some(directory) }
      }
    )
  }

  private static func backed(by store: KeychainStorage) -> Self {
    Self(
      load: {
        guard let data = store.data(for: "directory"),
              let directory = try? JSONDecoder().decode(SessionDirectory.self, from: data),
              directory.version == SessionDirectory.currentVersion else { return nil }
        return directory
      },
      save: { directory in
        guard let data = try? JSONEncoder().encode(directory) else { return }
        store.set(data, for: "directory")
      }
    )
  }
}

/// A server-scoped session or project reference, as the system stores it:
/// `<serverKey>:<id>`.
nonisolated struct ScopedID: Hashable, Sendable {
  var serverKey: String
  var id: String

  init(serverKey: String, id: String) {
    self.serverKey = serverKey
    self.id = id
  }

  init?(_ raw: String) {
    guard let colon = raw.firstIndex(of: ":") else { return nil }
    let key = raw[..<colon], id = raw[raw.index(after: colon)...]
    guard !key.isEmpty, !id.isEmpty else { return nil }
    serverKey = String(key)
    self.id = String(id)
  }

  var rawValue: String { "\(serverKey):\(id)" }
}

nonisolated extension SystemAction {
  /// Spotlight items are identified by their session's scoped ID.
  init?(spotlightIdentifier: String) {
    guard let scoped = ScopedID(spotlightIdentifier) else { return nil }
    self.init(serverKey: scoped.serverKey, destination: .session(scoped.id))
  }
}
