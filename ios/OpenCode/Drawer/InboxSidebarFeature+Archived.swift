import ComposableArchitecture
import Foundation

/// The Inbox Sidebar's Archived page (as desktop's Archived list and
/// Android's Archived page): the server's archived root sessions, newest
/// first, 50 a page, searched on the server. Its row under Catch Up shows
/// while there are any. A session opens from it as any session does;
/// swiping is Unarchive or Delete.
nonisolated struct ArchivedSessions: Equatable, Sendable {
  /// Archived roots as far as read, newest first. Nil until the first page
  /// lands: a failed first read is never an empty list.
  var sessions: [OpenCodeSession]?
  var page = SessionPageCursor()
  /// The page is pushed over the inbox.
  var isShown = false
  /// The page's search field, as typed.
  var query = ""
  /// The server's matches for the query, nil while the loaded list answers it.
  var search: SessionSearch?
  /// Unarchives in flight: off the page at once.
  var unarchivingIDs: Set<String> = []
  /// Unarchived or deleted while a read was in flight: that answer may
  /// predate it, so it leaves them out.
  var goneIDs: Set<String> = []

  /// The query, trimmed.
  var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Every archived session read so far, the server's matches included.
  func session(_ id: String) -> OpenCodeSession? {
    sessions?.first { $0.id == id } ?? search?.results.first { $0.id == id }
  }

  /// Archived (here or on another client): first on the page, once its list is read.
  mutating func insert(_ session: OpenCodeSession) {
    goneIDs.remove(session.id)
    guard sessions != nil, sessions?.contains(where: { $0.id == session.id }) == false else { return }
    sessions?.insert(session, at: 0)
  }

  /// Unarchived or deleted: off the page, and out of answers still in flight.
  mutating func remove(_ id: String) {
    sessions?.removeAll { $0.id == id }
    search?.results.removeAll { $0.id == id }
    if page.isLoading || search?.page.isLoading == true { goneIDs.insert(id) }
  }
}

extension InboxSidebarFeature {
  static let archivedPageSize = 50

  @CasePathable
  enum ArchivedAction: Equatable {
    /// The drawer showed: read the first page again, so the row's count is
    /// current. Not while the page is open, which keeps what it has read.
    case listRequested
    case pageShown(Bool)
    case searchChanged(String)
    /// The page's last row came into view.
    case loadMoreRequested
    case retryTapped
    case listLoaded(appending: Bool, Result<OpenCodeSessionPage, OpenCodeClientError>)
    case searchLoaded(query: String, appending: Bool, Result<OpenCodeSessionPage, OpenCodeClientError>)
    /// Home lists the session (still archived, so no list shows it) for the
    /// open that follows.
    case rowTapped(sessionID: String)
    /// Home lists the session and asks to confirm, as the drawer's Delete does.
    case deleteSwiped(sessionID: String)
    case unarchiveSwiped(sessionID: String)
    case unarchiveResponse(OpenCodeSession, error: OpenCodeClientError?)
  }

  func reduceArchived(into state: inout State, action: ArchivedAction) -> Effect<Action> {
    switch action {
    case .listRequested:
      guard !state.status.archived.isShown else { return .none }
      return readArchivedList(&state)

    case let .pageShown(shown):
      guard state.status.archived.isShown != shown else { return .none }
      state.status.archived.isShown = shown
      if shown {
        // The row only shows once a read landed; a later failure keeps it.
        guard state.status.archived.sessions == nil, !state.status.archived.page.isLoading else { return .none }
        return readArchivedList(&state)
      }
      state.status.archived.query = ""
      state.status.archived.search = nil
      return .cancel(id: CancelID.archivedSearch)

    case let .searchChanged(text):
      state.status.archived.query = text
      return archivedSearchChanged(&state)

    case .loadMoreRequested:
      return loadMoreArchived(&state)

    case .retryTapped:
      let archived = state.status.archived
      if let search = archived.search {
        guard search.page.failed else { return .none }
        haptics.play(.tap)
        state.status.archived.search?.page.failed = false
        guard search.page.next != nil else {
          state.status.archived.search?.page.isLoading = true
          return searchArchived(search.query, server: state.server, after: .zero)
        }
        return loadMoreArchived(&state)
      }
      guard archived.page.failed else { return .none }
      haptics.play(.tap)
      state.status.archived.page.failed = false
      return archived.sessions == nil ? readArchivedList(&state) : loadMoreArchived(&state)

    case let .listLoaded(appending, result):
      state.status.archived.page.isLoading = false
      defer { state.status.archived.goneIDs = [] }
      switch result {
      case let .success(page):
        AppLog.network.info("archived sessions page count=\(page.sessions.count) more=\(page.next != nil)")
        let gone = state.status.archived.goneIDs
        let listed = page.sessions.filter { !gone.contains($0.id) }
        if appending, let sessions = state.status.archived.sessions {
          let known = Set(sessions.map(\.id))
          state.status.archived.sessions = sessions + listed.filter { !known.contains($0.id) }
        } else {
          state.status.archived.sessions = listed
        }
        state.status.archived.page.next = page.next
        state.status.archived.page.failed = false
      case let .failure(error):
        AppLog.network.error("archived sessions failed \(error.logSummary)")
        // What's listed stays; a first read that failed offers Try Again.
        if appending || state.status.archived.sessions == nil { state.status.archived.page.failed = true }
      }
      return .none

    case let .searchLoaded(query, appending, result):
      guard var search = state.status.archived.search, search.query == query else { return .none }
      search.page.isLoading = false
      defer { state.status.archived.goneIDs = [] }
      switch result {
      case let .success(page):
        AppLog.network.info("archived search page count=\(page.sessions.count) more=\(page.next != nil)")
        let gone = state.status.archived.goneIDs
        let found = page.sessions.filter { !gone.contains($0.id) }
        if appending {
          let known = Set(search.results.map(\.id))
          search.results += found.filter { !known.contains($0.id) }
        } else {
          search.results = found
        }
        search.page.next = page.next
      case let .failure(error):
        AppLog.network.error("archived search failed \(error.logSummary)")
        // The last answer stays; the page offers Try Again.
        search.page.failed = true
        if !appending { search.page.next = nil }
      }
      state.status.archived.search = search
      return .none

    case .rowTapped, .deleteSwiped:
      return .none

    case let .unarchiveSwiped(sessionID):
      guard let session = state.status.archived.session(sessionID),
            state.status.archived.unarchivingIDs.insert(sessionID).inserted
      else { return .none }
      state.status.archiveError = nil
      haptics.play(.tap)
      let server = state.server
      return .merge(
        .cancel(id: CancelID.archiveError),
        .run { send in
          do throws(OpenCodeClientError) {
            try await openCodeClient.unarchiveSession(server, sessionID)
            await send(.archived(.unarchiveResponse(session, error: nil)))
          } catch {
            await send(.archived(.unarchiveResponse(session, error: error)))
          }
        }
        .cancellable(id: CancelID.unarchive(sessionID), cancelInFlight: true)
      )

    case let .unarchiveResponse(session, error):
      state.status.archived.unarchivingIDs.remove(session.id)
      guard let error else {
        state.status.archived.remove(session.id)
        return .none
      }
      AppLog.network.notice("Unarchive failed: \(error.logSummary)")
      return failed(&state, "Couldn’t unarchive “\(session.title)”. \(error.message)")
    }
  }

  private func readArchivedList(_ state: inout State) -> Effect<Action> {
    state.status.archived.page.isLoading = true
    state.status.archived.goneIDs = []
    return archivedPage(.search(""), server: state.server, appending: false)
  }

  private func loadMoreArchived(_ state: inout State) -> Effect<Action> {
    let archived = state.status.archived
    if let search = archived.search {
      guard search.page.canLoad, let cursor = search.page.next else { return .none }
      state.status.archived.search?.page.isLoading = true
      state.status.archived.goneIDs = []
      let query = search.query
      let client = openCodeClient
      let server = state.server
      return .run { send in
        let result: Result<OpenCodeSessionPage, OpenCodeClientError>
        do throws(OpenCodeClientError) {
          result = .success(try await client.archivedSessionPage(server, .after(cursor: cursor), Self.archivedPageSize))
        } catch {
          result = .failure(error)
        }
        await send(.archived(.searchLoaded(query: query, appending: true, result)))
      }
      .cancellable(id: CancelID.archivedSearch, cancelInFlight: true)
    }
    guard archived.trimmedQuery.isEmpty, archived.sessions != nil, archived.page.canLoad,
          let cursor = archived.page.next else { return .none }
    state.status.archived.page.isLoading = true
    state.status.archived.goneIDs = []
    return archivedPage(.after(cursor: cursor), server: state.server, appending: true)
  }

  private func archivedPage(_ request: OpenCodeSessionPageRequest, server: OpenCodeServer, appending: Bool) -> Effect<Action> {
    let client = openCodeClient
    return .run { send in
      let result: Result<OpenCodeSessionPage, OpenCodeClientError>
      do throws(OpenCodeClientError) {
        result = .success(try await client.archivedSessionPage(server, request, Self.archivedPageSize))
      } catch {
        result = .failure(error)
      }
      await send(.archived(.listLoaded(appending: appending, result)))
    }
    .cancellable(id: CancelID.archivedList, cancelInFlight: true)
  }

  /// The page's search changed: the loaded list answers at once and, when
  /// it isn't the whole list, the server after a pause, as desktop's does.
  private func archivedSearchChanged(_ state: inout State) -> Effect<Action> {
    let archived = state.status.archived
    let query = archived.trimmedQuery
    let complete = archived.sessions != nil && archived.page.next == nil && !archived.page.failed
    guard !query.isEmpty, !complete else {
      guard archived.search != nil else { return .none }
      state.status.archived.search = nil
      return .cancel(id: CancelID.archivedSearch)
    }
    guard archived.search?.query != query else { return .none }
    // Earlier results stay only where they match this query too.
    let kept = (archived.search?.results ?? []).filter { $0.title.localizedCaseInsensitiveContains(query) }
    state.status.archived.search = SessionSearch(query: query, results: kept, page: SessionPageCursor(isLoading: true))
    state.status.archived.goneIDs = []
    return searchArchived(query, server: state.server, after: HomeFeature.sessionSearchDebounce)
  }

  private func searchArchived(_ query: String, server: OpenCodeServer, after delay: Duration) -> Effect<Action> {
    let client = openCodeClient
    let clock = clock
    return .run { send in
      if delay > .zero { try await clock.sleep(for: delay) }
      let result: Result<OpenCodeSessionPage, OpenCodeClientError>
      do throws(OpenCodeClientError) {
        result = .success(try await client.archivedSessionPage(server, .search(query), Self.archivedPageSize))
      } catch {
        result = .failure(error)
      }
      await send(.archived(.searchLoaded(query: query, appending: false, result)))
    }
    .cancellable(id: CancelID.archivedSearch, cancelInFlight: true)
  }
}

extension HomeFeature {
  /// The server unarchived it: back in the inbox at once, at the top as the
  /// server's `time.updated` puts it, until the next snapshot decides.
  func unarchiveConfirmed(_ state: inout State, session: OpenCodeSession) -> Effect<Action> {
    let restoredAt = max(session.updatedAt, now)
    if let index = state.sessions.firstIndex(where: { $0.id == session.id }) {
      state.sessions[index].archivedMilliseconds = nil
      state.sessions[index].updatedAt = max(state.sessions[index].updatedAt, restoredAt)
    } else {
      var restored = session
      restored.archivedMilliseconds = nil
      restored.updatedAt = restoredAt
      // Off the snapshot's page until it refreshes: kept like a search
      // result the person acted on.
      state.appendListedSessions([restored])
      state.sessionPages.adoptedIDs.insert(session.id)
    }
    state.sessionPages.olderGoneIDs.remove(session.id)
    state.sessionPages.searchGoneIDs.remove(session.id)
    return .none
  }
}

extension HomeFeature.State {
  /// An archived session from the page joins `sessions` (still archived, so
  /// no list shows it) for Home's open or Delete, and stays through
  /// snapshots like a search result the person acted on.
  mutating func listArchivedSession(_ sessionID: String) {
    guard !sessions.contains(where: { $0.id == sessionID }),
          let session = inboxSidebarStatus.archived.session(sessionID) else { return }
    sessions.append(session)
    sessionPages.adoptedIDs.insert(sessionID)
  }

  /// The Archived page's rows: the archived sessions read so far (or those
  /// matching its search, the server's matches among them), newest first,
  /// less any being unarchived or deleted, or back in the inbox.
  func inboxSidebarArchivedRows() -> [InboxSidebarRow] {
    let archived = inboxSidebarStatus.archived
    let query = archived.trimmedQuery
    var listed = archived.sessions ?? []
    if !query.isEmpty {
      listed = listed.filter { $0.title.localizedCaseInsensitiveContains(query) }
      if let search = archived.search {
        let known = Set(listed.map(\.id))
        let current = search.query == query
        listed += search.results.filter { !known.contains($0.id) && (current || $0.title.localizedCaseInsensitiveContains(query)) }
        listed.sort { $0.updatedAt > $1.updatedAt }
      }
    }
    return archivedRows(listed)
  }

  /// The Archived row's count, "+" while there are more to read; nil while
  /// the server has none (or none are known yet), so the row stays away.
  var inboxSidebarArchivedCount: String? {
    let archived = inboxSidebarStatus.archived
    let count = archivedRows(archived.sessions ?? []).count
    guard count > 0 else { return nil }
    return archived.page.next == nil ? "\(count)" : "\(count)+"
  }

  private func archivedRows(_ listed: [OpenCodeSession]) -> [InboxSidebarRow] {
    let archived = inboxSidebarStatus.archived
    let live = Set(sessions.lazy.filter { !$0.isArchived }.map(\.id))
    var seen = Set<String>()
    return listed.compactMap { session in
      guard !archived.unarchivingIDs.contains(session.id), !recentlyDeletedIDs.contains(session.id),
            !live.contains(session.id), seen.insert(session.id).inserted else { return nil }
      let project = OpenCodeProject.resolved(for: session, in: projects).name
      return InboxSidebarRow(
        id: session.id,
        title: session.title,
        project: project.isEmpty ? nil : project,
        line: .none,
        unread: false,
        updatedAt: session.updatedAt
      )
    }
  }
}
