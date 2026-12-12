import ComposableArchitecture
import Foundation

/// Settings › Sessions › Open at Launch: what the app shows when it opens,
/// or comes back after `HomeFeature.newSessionAfterAway`. One per server.
/// Anything opened on the way in (a notification, a link, an intent) wins
/// over every choice.
nonisolated enum OpenAtLaunch: Codable, Hashable, Sendable {
  /// A new session after an hour away, and on a launch with nothing remembered.
  case newSession
  /// The last viewed session, however long the app was away.
  case lastSession
  /// The session chosen from its ⋯ menu. `unchecked` is what unchecking it
  /// (or the session going away) returns to.
  case session(String, unchecked: Base)

  nonisolated enum Base: String, Codable, Hashable, Sendable {
    case newSession, lastSession

    var choice: OpenAtLaunch { self == .newSession ? .newSession : .lastSession }
  }

  /// What a server opens to until someone chooses. `.newSession` brings back
  /// #381's default (a new session after an hour away) for everyone who
  /// hasn't chosen.
  static let defaultBase: Base = .lastSession

  var sessionID: String? {
    if case let .session(id, _) = self { return id }
    return nil
  }

  /// This choice without its session.
  var base: Base {
    switch self {
    case .newSession: .newSession
    case .lastSession: .lastSession
    case let .session(_, unchecked): unchecked
    }
  }

  /// The choice saved for `serverID`. #381 saved a bare session ID; it reads
  /// as that session until the server's choice is next written.
  @MainActor static func stored(serverID: String) -> OpenAtLaunch {
    @Shared(.openAtLaunchChoices) var choices
    @Shared(.openAtLaunchSessionIDs) var legacy
    if let choice = choices[serverID] { return choice }
    if let id = legacy[serverID] { return .session(id, unchecked: defaultBase) }
    return defaultBase.choice
  }

  /// Saves `next` for `serverID` and drops #381's entry. Reducers only.
  @MainActor static func store(_ next: OpenAtLaunch, serverID: String) {
    @Shared(.openAtLaunchChoices) var choices
    @Shared(.openAtLaunchSessionIDs) var legacy
    if legacy[serverID] != nil { $legacy.withLock { $0[serverID] = nil } }
    guard choices[serverID] != next else { return }
    $choices.withLock { $0[serverID] = next }
  }
}

extension HomeFeature.State {
  /// Read through Home's own `@Shared` keys, so the screens observe it.
  var openAtLaunch: OpenAtLaunch {
    let serverID = server.persistenceID
    if let choice = openAtLaunchChoices[serverID] { return choice }
    if let id = openAtLaunchSessionIDs[serverID] { return .session(id, unchecked: OpenAtLaunch.defaultBase) }
    return OpenAtLaunch.defaultBase.choice
  }

  func isOpenAtLaunch(_ sessionID: String) -> Bool { openAtLaunch.sessionID == sessionID }

  /// The chosen session's title, for Settings › Sessions.
  var openAtLaunchTitle: String? {
    guard let id = openAtLaunch.sessionID else { return nil }
    let title = sessions.first { $0.id == id }?.title ?? ""
    return title.isEmpty ? "Session" : title
  }

  mutating func setOpenAtLaunch(_ next: OpenAtLaunch) {
    OpenAtLaunch.store(next, serverID: server.persistenceID)
  }

  /// The ⋯ menu's toggle: checking chooses the session (moving it from any
  /// other); unchecking returns to the choice it replaced.
  mutating func toggleOpenAtLaunch(_ sessionID: String) {
    let current = openAtLaunch
    setOpenAtLaunch(current.sessionID == sessionID ? current.base.choice : .session(sessionID, unchecked: current.base))
  }

  /// The chosen session, if there is one and it's still listed. One the
  /// loaded list no longer has, or that's archived, is cleared quietly back
  /// to the choice it replaced; an unloaded list can't say it's gone.
  mutating func openAtLaunchSession() -> OpenCodeSession? {
    let choice = openAtLaunch
    guard let id = choice.sessionID else { return nil }
    if let session = sessions.first(where: { $0.id == id }), !session.isArchived { return session }
    if snapshotLoaded || sessions.contains(where: { $0.id == id }) {
      AppLog.app.info("open at launch session is gone; cleared session=\(id)")
      setOpenAtLaunch(choice.base.choice)
    }
    return nil
  }

  /// A launch's first screen: the chosen session, if there is one.
  mutating func openAtLaunchDetail(reason: String) -> SessionFeature.State? {
    guard let session = openAtLaunchSession() else { return nil }
    if lastViewedSessionIDs[server.persistenceID] != session.id {
      $lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    }
    markReadLocally(session)
    return makeDetail(for: session, cachedItems: cachedTranscriptItems(for: session), reason: reason)
  }
}

extension HomeFeature {
  /// Back from the background (`returnedToApp`): after a long absence the
  /// chosen session opens through the drawer's path, its read acknowledged
  /// as a tap's would be.
  func returnToApp(_ state: inout State) -> Effect<Action> {
    guard let session = state.returnedToApp(now: appAwayDate.now) else { return .none }
    return openViewedSession(
      session,
      cachedItems: state.cachedTranscriptItems(for: session),
      reason: "you came back after a while",
      into: &state
    )
  }
}
