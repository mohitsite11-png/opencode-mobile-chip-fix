import AppIntents
import ComposableArchitecture
import CoreSpotlight
import Foundation
import Synchronization
import UIKit
import WidgetKit

/// The app's side of the system integrations: where intents, quick actions
/// and Spotlight taps arrive, and where Home publishes the sessions they offer.
nonisolated struct SystemIntegrationClient: Sendable {
  /// Every action from an intent or quick action, starting with any that
  /// arrived before the app listened.
  var actions: @Sendable () -> AsyncStream<SystemAction>
  /// Publishes a server's sessions: the App Group directory, Spotlight and
  /// quick actions. Coalesces bursts, then builds the directory entry once,
  /// off the main actor.
  var publish: @Sendable (_ publication: SystemPublication) -> Void
  /// Forgets a server that is no longer saved.
  var removeServer: @Sendable (_ serverKey: String) -> Void
}

nonisolated extension SystemIntegrationClient: DependencyKey {
  static let liveValue: Self = {
    let publisher = SystemIntegrationPublisher(perform: SystemIntegrationEffects.perform)
    return Self(
      actions: { SystemActionInbox.shared.actions() },
      publish: { publication in
        let key = SessionDirectory.serverKey(for: publication.serverID)
        publisher.schedule(key: key, voiceAvailable: publication.voiceAvailable) { publication.directoryEntry }
      },
      removeServer: { key in publisher.remove(key) }
    )
  }()

  static let testValue = Self(
    actions: { AsyncStream { $0.finish() } },
    publish: { _ in },
    removeServer: { _ in }
  )
}

nonisolated extension DependencyValues {
  var systemIntegration: SystemIntegrationClient {
    get { self[SystemIntegrationClient.self] }
    set { self[SystemIntegrationClient.self] = newValue }
  }
}

extension HomeFeature.State {
  /// What Home publishes from; compared after every action, so it stays
  /// cheap (arrays compare by identity first). The publisher skips a
  /// directory entry that came out the same.
  var systemPublication: SystemPublication {
    SystemPublication(
      server: server,
      loaded: snapshotLoaded,
      sessions: sessions,
      projects: projects,
      pinnedSessionKeys: pinnedSessionKeys,
      lastViewedSessionIDs: lastViewedSessionIDs,
      voiceAvailable: systemVoiceAvailable
    )
  }
}

/// The inputs to the server's directory entry, for change detection; the
/// publisher builds the entry from them once a burst settles.
/// The server and the last-viewed table go in whole: deriving the server's
/// ID costs more than comparing them while they're unchanged.
nonisolated struct SystemPublication: Equatable, Sendable {
  var server: OpenCodeServer
  var loaded: Bool
  var sessions: [OpenCodeSession]
  var projects: [OpenCodeProject]
  var pinnedSessionKeys: [String]
  var lastViewedSessionIDs: [String: String]
  var voiceAvailable: Bool

  var serverID: String { server.persistenceID }
  var lastViewedSessionID: String? { lastViewedSessionIDs[serverID] }

  static func == (lhs: Self, rhs: Self) -> Bool {
    let sameServer = lhs.server == rhs.server
    // A rename in place keeps the ID but changes the name the directory lists
    // (`friendlyName`: the name, else one of the ID's addresses).
    return (sameServer
      || (lhs.serverID == rhs.serverID && lhs.server.name == rhs.server.name && lhs.server.url == rhs.server.url))
      && lhs.loaded == rhs.loaded
      && ((sameServer && lhs.lastViewedSessionIDs == rhs.lastViewedSessionIDs)
        || lhs.lastViewedSessionID == rhs.lastViewedSessionID)
      && lhs.voiceAvailable == rhs.voiceAvailable
      && lhs.pinnedSessionKeys == rhs.pinnedSessionKeys
      && lhs.projects == rhs.projects
      && lhs.sessions.hasSameDirectoryMetadata(as: rhs.sessions)
  }

  /// This server's entry in the `SessionDirectory`: titles and project names,
  /// pins and the last-viewed session; never message text.
  var directoryEntry: SessionDirectory.Server {
    let serverID = serverID
    let projectsByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    func entry(_ session: OpenCodeSession) -> SessionDirectory.Session {
      .init(
        id: session.id,
        title: session.title,
        projectID: session.projectID,
        projectName: session.projectID == SessionListContext.globalProjectID ? nil : projectsByID[session.projectID]?.name
      )
    }
    let prefix = serverID + "|"
    let pinnedIDs = pinnedSessionKeys.compactMap { key -> String? in
      key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
    }
    let roots = sessions.filter { $0.parentID == nil && !$0.isArchived }.sorted { $0.updatedAt > $1.updatedAt }
    var kept = Array(roots.prefix(SessionDirectory.maximumSessions))
    let keptIDs = Set(kept.map(\.id))
    kept += roots.filter { pinnedIDs.contains($0.id) && !keptIDs.contains($0.id) }
    let listed = Set(kept.map(\.id))
    return .init(
      key: SessionDirectory.serverKey(for: serverID),
      name: server.friendlyName,
      lastViewedSessionID: lastViewedSessionIDs[serverID].flatMap { listed.contains($0) ? $0 : nil },
      pinnedIDs: pinnedIDs.filter(listed.contains),
      sessions: kept.map(entry),
      projects: projects.byRecency(of: sessions)
        .filter { $0.id != SessionListContext.globalProjectID }
        .prefix(SessionDirectory.maximumProjects)
        .map { .init(id: $0.id, name: $0.name, directory: $0.directory) }
    )
  }
}

nonisolated extension [OpenCodeProject] {
  /// Ordered by the newest of `sessions` each contains.
  func byRecency(of sessions: [OpenCodeSession]) -> Self {
    guard count > 1 else { return self }
    var lastUsed: [String: Date] = [:]
    lastUsed.reserveCapacity(count)
    for session in sessions {
      let projectID = session.projectID
      if let existing = lastUsed[projectID], existing >= session.updatedAt { continue }
      lastUsed[projectID] = session.updatedAt
    }
    return sorted { (lastUsed[$0.id] ?? .distantPast) > (lastUsed[$1.id] ?? .distantPast) }
  }
}

nonisolated extension [OpenCodeSession] {
  func hasSameDirectoryMetadata(as other: Self) -> Bool {
    guard count == other.count else { return false }
    if self == other { return true }
    return zip(self, other).allSatisfy { a, b in
      a.id == b.id && a.title == b.title && a.projectID == b.projectID
        && a.directory == b.directory && a.updatedAt == b.updatedAt && a.parentID == b.parentID
        && a.isArchived == b.isArchived
    }
  }
}

/// Serializes publishes and removals, debounced per server: each server's
/// latest publish runs half a second after its last change, and removing a
/// server cancels its pending publish, so a deleted server is never
/// published again. A publish that comes out the same as the last job
/// (a run's activity that moved nothing) is dropped: it would change
/// nothing in the directory, Spotlight, Siri, the controls or quick actions.
nonisolated final class SystemIntegrationPublisher: Sendable {
  enum Job: Equatable, Sendable {
    case publish(SessionDirectory.Server, voiceAvailable: Bool)
    case remove(String)
  }

  private struct Pending {
    var id: UUID
    var task: Task<Void, Never>
  }

  private struct State {
    var pending: [String: Pending] = [:]
    var last: Job?
  }

  private let state = Mutex(State())
  private let jobs: AsyncStream<Job>.Continuation
  private let delay: Duration

  /// `perform` runs one job at a time, in order.
  init(delay: Duration = .milliseconds(500), perform: @escaping @Sendable (Job) async -> Void) {
    let (stream, continuation) = AsyncStream<Job>.makeStream()
    jobs = continuation
    self.delay = delay
    Task.detached(priority: .utility) {
      for await job in stream { await perform(job) }
    }
  }

  /// `entry` builds the server's directory entry (keyed `key`) once the
  /// debounce has passed, on this task rather than the caller's actor.
  func schedule(key: String, voiceAvailable: Bool, entry: @escaping @Sendable () -> SessionDirectory.Server) {
    let id = UUID(), delay = delay
    state.withLock { state in
      state.pending[key]?.task.cancel()
      let task = Task.detached(priority: .utility) { [weak self] in
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        self?.enqueue(.publish(entry(), voiceAvailable: voiceAvailable), key: key, id: id)
      }
      state.pending[key] = Pending(id: id, task: task)
    }
  }

  func remove(_ key: String) {
    state.withLock { state in
      state.pending.removeValue(forKey: key)?.task.cancel()
      state.last = .remove(key)
      jobs.yield(.remove(key))
    }
  }

  /// Under the same lock as `remove`, so a removal either cancels this
  /// publish or is queued after it.
  private func enqueue(_ job: Job, key: String, id: UUID) {
    state.withLock { state in
      guard state.pending[key]?.id == id else { return }
      state.pending[key] = nil
      guard state.last != job else { return }
      state.last = job
      jobs.yield(job)
    }
  }
}

/// Writes the directory and the controls' copy, then brings Spotlight and the
/// quick actions in line with it.
nonisolated private enum SystemIntegrationEffects {
  static func perform(_ job: SystemIntegrationPublisher.Job) async {
    switch job {
    case let .publish(server, voiceAvailable):
      var directory = SessionDirectory.loadOrEmpty()
      let previous = directory.servers[server.key]
      if previous != server || directory.currentServerKey != server.key {
        directory.publish(server)
        directory.write()
        await index(server, previous: previous)
        // Siri's phrases offer the sessions and projects, not their order.
        if previous.map({ Set($0.sessions) }) != Set(server.sessions) || previous?.projects != server.projects {
          OpenCodeShortcuts.updateAppShortcutParameters()
        }
      }
      updateControls(directory)
      await setQuickActions(SystemQuickAction.items(for: server, voiceAvailable: voiceAvailable))
    case let .remove(key):
      guard var directory = SessionDirectory.load() else { return }
      let wasCurrent = directory.currentServerKey == key
      directory.removeServer(key)
      directory.write()
      updateControls(directory)
      try? await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [key])
      if wasCurrent { await setQuickActions([]) }
    }
  }
  /// The controls' copy, read from the keychain once per launch.
  static let controlsStore = ControlDirectoryStore.remembering(.live)

  /// Brings the controls' copy in line (written on first publish too, so an
  /// upgrade fills it) and redraws the controls that name a session.
  static func updateControls(_ directory: SessionDirectory, store: ControlDirectoryStore = controlsStore) {
    let controls = directory.forControls
    guard store.load() != controls else { return }
    store.save(controls)
    for kind in OpenCodeControlKind.sessionControls {
      ControlCenter.shared.reloadControls(ofKind: kind)
    }
  }

  /// Indexes what changed and removes what left the list (a deletion, or a
  /// session that aged out of it).
  static func index(_ server: SessionDirectory.Server, previous: SessionDirectory.Server?) async {
    let index = CSSearchableIndex.default()
    let current = Set(server.sessions.map(\.id))
    let removed = (previous?.sessions ?? []).map(\.id).filter { !current.contains($0) }
    if !removed.isEmpty {
      try? await index.deleteSearchableItems(withIdentifiers: removed.map { ScopedID(serverKey: server.key, id: $0).rawValue })
    }
    let unchanged = Set(previous?.sessions ?? [])
    let changed = server.sessions.filter { !unchanged.contains($0) }
    guard !changed.isEmpty else { return }
    try? await index.indexSearchableItems(changed.map { searchableItem($0, serverKey: server.key) })
  }

  static func searchableItem(_ session: SessionDirectory.Session, serverKey: String) -> CSSearchableItem {
    let entity = SessionEntity(session, serverKey: serverKey)
    let attributes = entity.attributeSet
    attributes.associateAppEntity(entity)
    return CSSearchableItem(uniqueIdentifier: entity.id, domainIdentifier: serverKey, attributeSet: attributes)
  }

  @MainActor
  static func setQuickActions(_ items: [SystemQuickAction]) {
    let shortcutItems = items.map(UIApplicationShortcutItem.init)
    guard UIApplication.shared.shortcutItems != shortcutItems else { return }
    UIApplication.shared.shortcutItems = shortcutItems
  }
}
