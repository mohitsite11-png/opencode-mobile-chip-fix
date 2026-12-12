import AppIntents
import CoreSpotlight
import Foundation

// Compiled into the app and the widgets extension, whose controls choose a
// session. Queries read the `SessionDirectory` the app publishes (in the
// extension, its controls' copy: `SessionDirectory.forQueries()`), never the
// network.

/// A session, or one of two choices that aren't one yet: **Last Viewed
/// Session** and **New Session**. Real sessions are server-scoped
/// (`<serverKey>:<sessionID>`).
nonisolated struct SessionEntity: AppEntity, IndexedEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Session"
  static let defaultQuery = SessionQuery()

  static let lastViewedID = "last-viewed"
  static let newSessionID = "new-session"

  var id: String
  var title: String
  /// The project, or for a choice, what it currently means.
  var detail: String?

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(
      title: "\(title)",
      subtitle: detail.map { "\($0)" },
      image: .init(systemName: id == Self.newSessionID ? "square.and.pencil" : "bubble.left")
    )
  }

  /// Titles and project names only.
  var attributeSet: CSSearchableItemAttributeSet {
    let attributes = CSSearchableItemAttributeSet(contentType: .content)
    attributes.title = title
    attributes.displayName = title
    attributes.contentDescription = detail
    return attributes
  }

  init(id: String, title: String, detail: String?) {
    self.id = id
    self.title = title
    self.detail = detail
  }

  init(_ session: SessionDirectory.Session, serverKey: String) {
    self.init(id: ScopedID(serverKey: serverKey, id: session.id).rawValue, title: session.title, detail: session.projectName)
  }

  /// Last Viewed Session, naming the session it means today.
  static func lastViewed(in server: SessionDirectory.Server?) -> Self {
    Self(id: lastViewedID, title: "Last Viewed Session", detail: server?.lastViewed?.title)
  }

  /// New Session, naming the project it starts in.
  static func newSession(in server: SessionDirectory.Server?) -> Self {
    Self(id: newSessionID, title: "New Session", detail: server?.projects.first?.name)
  }

  /// Where choosing this takes you.
  func action(startsCall: Bool = false, origin: SystemAction.Origin = .other) -> SystemAction? {
    switch id {
    case Self.lastViewedID:
      return SystemAction(destination: .lastViewed, startsCall: startsCall, origin: origin)
    case Self.newSessionID:
      return SystemAction(destination: .draft(projectID: nil), startsCall: startsCall, origin: origin)
    default:
      guard let scoped = ScopedID(id) else { return nil }
      return SystemAction(serverKey: scoped.serverKey, destination: .session(scoped.id), startsCall: startsCall, origin: origin)
    }
  }
}

nonisolated struct SessionQuery: EntityStringQuery {
  func entities(for identifiers: [String]) async throws -> [SessionEntity] {
    SessionDirectory.forQueries().sessionEntities(for: identifiers)
  }

  func entities(matching string: String) async throws -> [SessionEntity] {
    SessionDirectory.forQueries().sessionEntities(matching: string)
  }

  func suggestedEntities() async throws -> [SessionEntity] {
    SessionDirectory.forQueries().suggestedSessionEntities()
  }

  func defaultResult() async -> SessionEntity? {
    .lastViewed(in: SessionDirectory.forQueries().current)
  }
}

nonisolated struct ProjectEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Project"
  static let defaultQuery = ProjectQuery()

  /// `<serverKey>:<projectID>`.
  var id: String
  var name: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(name)", image: .init(systemName: "folder"))
  }

  init(id: String, name: String) {
    self.id = id
    self.name = name
  }

  init(_ project: SessionDirectory.Project, serverKey: String) {
    self.init(id: ScopedID(serverKey: serverKey, id: project.id).rawValue, name: project.name)
  }
}

nonisolated struct ProjectQuery: EntityStringQuery {
  func entities(for identifiers: [String]) async throws -> [ProjectEntity] {
    SessionDirectory.forQueries().projectEntities(for: identifiers)
  }

  func entities(matching string: String) async throws -> [ProjectEntity] {
    SessionDirectory.forQueries().projectEntities(matching: string)
  }

  func suggestedEntities() async throws -> [ProjectEntity] {
    SessionDirectory.forQueries().projectEntities(matching: "")
  }
}

// MARK: Lookups

nonisolated extension SessionDirectory {
  /// Resolves stored IDs from any saved server, so a shortcut set up on one
  /// server keeps working after switching to another.
  func sessionEntities(for identifiers: [String]) -> [SessionEntity] {
    identifiers.compactMap { id in
      switch id {
      case SessionEntity.lastViewedID: return .lastViewed(in: current)
      case SessionEntity.newSessionID: return .newSession(in: current)
      default:
        guard let scoped = ScopedID(id), let server = servers[scoped.serverKey],
              let session = server.session(scoped.id) else { return nil }
        return SessionEntity(session, serverKey: server.key)
      }
    }
  }

  /// Last Viewed Session and New Session, then the current server's pinned
  /// and recent sessions in drawer order.
  func suggestedSessionEntities() -> [SessionEntity] {
    let choices: [SessionEntity] = [.lastViewed(in: current), .newSession(in: current)]
    guard let current else { return choices }
    return choices + (current.pinned + current.recents).map { SessionEntity($0, serverKey: current.key) }
  }

  /// The current server's sessions whose title or project contains `string`.
  func sessionEntities(matching string: String) -> [SessionEntity] {
    let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let current else { return [] }
    guard !query.isEmpty else { return suggestedSessionEntities() }
    return current.sessions
      .filter { $0.title.localizedStandardContains(query) || $0.projectName?.localizedStandardContains(query) == true }
      .map { SessionEntity($0, serverKey: current.key) }
  }

  func projectEntities(for identifiers: [String]) -> [ProjectEntity] {
    identifiers.compactMap { id in
      guard let scoped = ScopedID(id), let server = servers[scoped.serverKey],
            let project = server.project(scoped.id) else { return nil }
      return ProjectEntity(project, serverKey: server.key)
    }
  }

  func projectEntities(matching string: String) -> [ProjectEntity] {
    let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let current else { return [] }
    return current.projects
      .filter { query.isEmpty || $0.name.localizedStandardContains(query) }
      .map { ProjectEntity($0, serverKey: current.key) }
  }
}
