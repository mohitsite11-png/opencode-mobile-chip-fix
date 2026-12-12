import ComposableArchitecture
import Foundation

/// The drawer's list beyond Home's snapshot page: older pages as the list
/// scrolls to its end, and a search the server runs over every session.
nonisolated struct SessionPages: Equatable, Sendable {
  var older = SessionPageCursor()
  /// Older pages appended so far. Once there are any, a snapshot keeps every
  /// session it doesn't list (deletion arrives as its own event).
  var olderPagesLoaded = 0
  /// The server's answer for the drawer's search, nil while it isn't searching.
  var search: SessionSearch?
  /// Page answers so far, read or failed: the list checks its footer again
  /// after each, even one that changed no row.
  var pagesRead = 0
  /// Search results the person acted on: listed like the snapshot's own
  /// sessions, they stay through later snapshots.
  var adoptedIDs: Set<String> = []
  /// Deleted or archived while an older page or a search page was being
  /// read: that answer may predate it, so it leaves them out. A read started
  /// afterwards is authoritative and starts with none.
  var olderGoneIDs: Set<String> = []
  var searchGoneIDs: Set<String> = []
}

nonisolated struct SessionPageCursor: Equatable, Sendable {
  /// The next page's cursor; nil at the end of the list (or before the first
  /// live snapshot says otherwise).
  var next: String?
  var isLoading = false
  /// The last read failed: the list waits for Try Again.
  var failed = false

  var canLoad: Bool { next != nil && !isLoading && !failed }
}

nonisolated struct SessionSearch: Equatable, Sendable {
  /// What the results answer, trimmed.
  var query: String
  /// Root sessions the server matched, newest first. Kept while a new query
  /// is read; the list shows only those that still match.
  var results: [OpenCodeSession] = []
  var page = SessionPageCursor()
}

/// What the drawer shows under its last row.
nonisolated enum DrawerListFooter: Equatable, Sendable {
  case loading
  case failed
}

extension HomeFeature {
  @CasePathable
  enum SessionPagesAction: Equatable {
    /// The list's last row came into view.
    case loadMoreRequested
    case retryTapped
    case olderLoaded(Result<OpenCodeSessionPage, OpenCodeClientError>)
    case searchLoaded(query: String, appending: Bool, Result<OpenCodeSessionPage, OpenCodeClientError>)
  }

  static let sessionPageSize = 50
  static let sessionSearchDebounce: Duration = .milliseconds(250)

  func reduceSessionPages(into state: inout State, action: SessionPagesAction) -> Effect<Action> {
    switch action {
    case .loadMoreRequested:
      return loadMoreSessions(&state)

    case .retryTapped:
      if let search = state.sessionPages.search {
        guard search.page.failed else { return .none }
        state.sessionPages.search?.page.failed = false
        if search.page.next == nil {
          // The first page failed: there's no cursor, so ask again.
          haptics.play(.tap)
          state.sessionPages.search?.page.isLoading = true
          state.sessionPages.searchGoneIDs = []
          return searchSessions(search.query, server: state.server, after: .zero)
        }
      } else {
        guard state.sessionPages.older.failed else { return .none }
        state.sessionPages.older.failed = false
      }
      haptics.play(.tap)
      return loadMoreSessions(&state)

    case let .olderLoaded(result):
      state.sessionPages.older.isLoading = false
      defer { state.sessionPages.olderGoneIDs = [] }
      state.sessionPages.pagesRead += 1
      switch result {
      case let .success(page):
        AppLog.network.info("drawer older sessions page count=\(page.sessions.count) more=\(page.next != nil)")
        state.sessionPages.older.next = page.next
        state.sessionPages.olderPagesLoaded += 1
        let gone = state.sessionPages.olderGoneIDs
        state.appendListedSessions(page.sessions.filter { !gone.contains($0.id) })
      case let .failure(error):
        AppLog.network.error("drawer older sessions failed \(error.logSummary)")
        state.sessionPages.older.failed = true
      }
      return .none

    case let .searchLoaded(query, appending, result):
      guard var search = state.sessionPages.search, search.query == query else { return .none }
      search.page.isLoading = false
      state.sessionPages.pagesRead += 1
      defer { state.sessionPages.searchGoneIDs = [] }
      switch result {
      case let .success(page):
        AppLog.network.info("drawer search page count=\(page.sessions.count) more=\(page.next != nil)")
        let gone = state.sessionPages.searchGoneIDs.union(state.recentlyDeletedIDs)
        let found = page.sessions.filter { !gone.contains($0.id) }
        state.seedReadDates(found)
        if appending {
          let known = Set(search.results.map(\.id))
          search.results += found.filter { !known.contains($0.id) }
        } else {
          search.results = found
        }
        search.page.next = page.next
      case let .failure(error):
        AppLog.network.error("drawer search failed \(error.logSummary)")
        // The last answer stays; the list offers Try Again.
        search.page.failed = true
        if !appending { search.page.next = nil }
      }
      state.sessionPages.search = search
      return .none
    }
  }

  /// The drawer's search text changed: after a pause, ask the server.
  func sessionSearchChanged(_ state: inout State) -> Effect<Action> {
    let query = state.search.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else {
      guard state.sessionPages.search != nil else { return .none }
      state.sessionPages.search = nil
      return .cancel(id: CancelID.sessionSearch)
    }
    guard state.sessionPages.search?.query != query else { return .none }
    // With no older page left to read the drawer already holds every
    // session, and its own filter answers.
    guard state.sessionPages.older.next != nil || state.sessionPages.older.failed else {
      guard state.sessionPages.search != nil else { return .none }
      state.sessionPages.search = nil
      return .cancel(id: CancelID.sessionSearch)
    }
    // Earlier results stay only where they match this query too.
    let kept = (state.sessionPages.search?.results ?? []).filter { $0.title.localizedCaseInsensitiveContains(query) }
    var search = SessionSearch(query: query, results: kept)
    search.page.isLoading = true
    state.sessionPages.search = search
    state.sessionPages.searchGoneIDs = []
    return searchSessions(query, server: state.server, after: Self.sessionSearchDebounce)
  }

  /// The first page of a search, after `delay`.
  private func searchSessions(_ query: String, server: OpenCodeServer, after delay: Duration) -> Effect<Action> {
    let client = openCodeClient
    let clock = clock
    return .run { send in
      if delay > .zero { try await clock.sleep(for: delay) }
      let result: Result<OpenCodeSessionPage, OpenCodeClientError>
      do throws(OpenCodeClientError) {
        result = .success(try await client.sessionPage(server, .search(query), Self.sessionPageSize))
      } catch {
        result = .failure(error)
      }
      await send(.sessionPages(.searchLoaded(query: query, appending: false, result)))
    }
    .cancellable(id: CancelID.sessionSearch, cancelInFlight: true)
  }

  private func loadMoreSessions(_ state: inout State) -> Effect<Action> {
    let server = state.server
    let client = openCodeClient
    if let search = state.sessionPages.search {
      guard search.page.canLoad, let cursor = search.page.next else { return .none }
      state.sessionPages.search?.page.isLoading = true
      state.sessionPages.searchGoneIDs = []
      let query = search.query
      return .run { send in
        let result: Result<OpenCodeSessionPage, OpenCodeClientError>
        do throws(OpenCodeClientError) {
          result = .success(try await client.sessionPage(server, .after(cursor: cursor), Self.sessionPageSize))
        } catch {
          result = .failure(error)
        }
        await send(.sessionPages(.searchLoaded(query: query, appending: true, result)))
      }
      .cancellable(id: CancelID.sessionSearch, cancelInFlight: true)
    }
    guard state.search.isEmpty, state.sessionPages.older.canLoad, let cursor = state.sessionPages.older.next else { return .none }
    state.sessionPages.older.isLoading = true
    state.sessionPages.olderGoneIDs = []
    return .run { send in
      let result: Result<OpenCodeSessionPage, OpenCodeClientError>
      do throws(OpenCodeClientError) {
        result = .success(try await client.sessionPage(server, .after(cursor: cursor), Self.sessionPageSize))
      } catch {
        result = .failure(error)
      }
      await send(.sessionPages(.olderLoaded(result)))
    }
    .cancellable(id: CancelID.olderSessions)
  }
}

extension HomeFeature.State {
  /// What the drawer shows under its last row: a spinner while there's more
  /// to read (reading starts as it comes into view), or Try Again.
  var drawerListFooter: DrawerListFooter? {
    if !search.isEmpty {
      guard let found = sessionPages.search else { return nil }
      if found.page.failed { return .failed }
      return found.page.isLoading || found.page.next != nil ? .loading : nil
    }
    if sessionPages.older.failed { return .failed }
    return sessionPages.older.next != nil ? .loading : nil
  }

  /// Sessions from an older page, or a search result the person acted on,
  /// joining the list. Sessions already listed keep their fresher copy.
  mutating func appendListedSessions(_ listed: [OpenCodeSession]) {
    let known = Set(sessions.map(\.id))
    let new = listed.filter { !known.contains($0.id) && !recentlyDeletedIDs.contains($0.id) && !$0.isArchived }
    guard !new.isEmpty else { return }
    seedReadDates(new)
    sessions += new
  }

  /// Sessions older than the first page were there when the inbox began:
  /// without the server's idle time, they start read, as the first page did.
  mutating func seedReadDates(_ listed: [OpenCodeSession]) {
    let missing = listed.filter { $0.idleMilliseconds == nil && sessionReadDates[sessionKey($0.id)] == nil }
    guard !missing.isEmpty else { return }
    let keys = missing.map { (sessionKey($0.id), $0.updatedAt) }
    $sessionReadDates.withLock { dates in
      for (key, date) in keys { dates[key] = date }
    }
  }

  /// A search result the person acts on (opens, pins, marks) joins the list,
  /// so the drawer's actions find it.
  mutating func adoptSearchResult(_ sessionID: String) {
    guard !sessions.contains(where: { $0.id == sessionID }),
          let found = sessionPages.search?.results.first(where: { $0.id == sessionID }) else { return }
    appendListedSessions([found])
    if sessions.contains(where: { $0.id == sessionID }) { sessionPages.adoptedIDs.insert(sessionID) }
  }

  /// Deleted or archived: answers to page reads already in flight leave it out.
  mutating func markGone(_ sessionID: String) {
    if sessionPages.older.isLoading { sessionPages.olderGoneIDs.insert(sessionID) }
    if sessionPages.search?.page.isLoading == true { sessionPages.searchGoneIDs.insert(sessionID) }
  }
}
