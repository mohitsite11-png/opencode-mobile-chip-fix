import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The drawer's older pages and its search over every session (p244).
@MainActor
struct DrawerSessionPagesTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  func session(_ id: String, _ title: String? = nil, updated: TimeInterval) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: title ?? id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: 1_000, viewedMilliseconds: 1_000
    )
  }

  func state(_ sessions: [OpenCodeSession], next: String? = nil) -> HomeFeature.State {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.sessionPages.older.next = next
    return state
  }

  // MARK: Older pages

  @Test func scrollingToTheEndReadsOlderPagesUntilTheListEnds() async {
    let newest = session("new", updated: 30)
    let older = session("old", updated: 20)
    let oldest = session("oldest", updated: 10)
    let requests = LockIsolated<[OpenCodeSessionPageRequest]>([])
    let store = TestStore(initialState: state([newest], next: "c1")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.sessionPage = { _, request, limit in
        requests.withValue { $0.append(request) }
        #expect(limit == HomeFeature.sessionPageSize)
        return request == .after(cursor: "c1")
          ? OpenCodeSessionPage(sessions: [older], next: "c2")
          : OpenCodeSessionPage(sessions: [oldest], next: nil)
      }
    }
    #expect(store.state.drawerListFooter == .loading)

    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.older.isLoading = true }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.older = SessionPageCursor(next: "c2")
      $0.sessionPages.olderPagesLoaded = 1
      $0.sessions = [newest, older]
    }
    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.older.isLoading = true }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 2
      $0.sessionPages.older = SessionPageCursor(next: nil)
      $0.sessionPages.olderPagesLoaded = 2
      $0.sessions = [newest, older, oldest]
    }
    #expect(store.state.drawerListFooter == nil)
    #expect(store.state.recentSessions.map(\.id) == ["new", "old", "oldest"])
    // The end of the list reads nothing more.
    await store.send(.sessionPages(.loadMoreRequested))
    #expect(requests.value == [.after(cursor: "c1"), .after(cursor: "c2")])
  }

  @Test func aPageBeingReadIsNotAskedForTwice() async {
    var initial = state([session("new", updated: 30)], next: "c1")
    initial.sessionPages.older.isLoading = true
    let store = TestStore(initialState: initial) { HomeFeature() }
    await store.send(.sessionPages(.loadMoreRequested))
  }

  @Test func searchingAListThatHoldsEverySessionStaysLocal() async {
    let store = TestStore(initialState: state([session("a", "Alpha", updated: 2)])) { HomeFeature() }
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("Alpha"))) { $0.search = "Alpha" }
    #expect(store.state.recentSessions.map(\.id) == ["a"])
    #expect(store.state.drawerListFooter == nil)
  }

  @Test func aSessionAlreadyListedKeepsItsFresherCopy() async {
    let listed = session("a", "Renamed", updated: 50)
    let stale = session("a", "Old title", updated: 5)
    let older = session("b", updated: 4)
    let store = TestStore(initialState: state([listed], next: "c1")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.sessionPage = { _, _, _ in OpenCodeSessionPage(sessions: [stale, older], next: nil) }
    }
    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.older.isLoading = true }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.older = SessionPageCursor(next: nil)
      $0.sessionPages.olderPagesLoaded = 1
      $0.sessions = [listed, older]
    }
  }

  @Test func aFailedPageKeepsTheListAndWaitsForTryAgain() async {
    let newest = session("new", updated: 30)
    let older = session("old", updated: 20)
    let fails = LockIsolated(true)
    let store = TestStore(initialState: state([newest], next: "c1")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.sessionPage = { _, _, _ throws(OpenCodeClientError) in
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return OpenCodeSessionPage(sessions: [older], next: nil)
      }
      $0.haptics.play = { _ in }
    }
    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.older.isLoading = true }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.older.isLoading = false
      $0.sessionPages.older.failed = true
    }
    #expect(store.state.sessions == [newest], "a failure never empties the list")
    #expect(store.state.drawerListFooter == .failed)
    // Scrolling back to the footer doesn't retry on its own.
    await store.send(.sessionPages(.loadMoreRequested))

    fails.setValue(false)
    await store.send(.sessionPages(.retryTapped)) {
      $0.sessionPages.older.failed = false
      $0.sessionPages.older.isLoading = true
    }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 2
      $0.sessionPages.older = SessionPageCursor(next: nil)
      $0.sessionPages.olderPagesLoaded = 1
      $0.sessions = [newest, older]
    }
  }

  @Test func tryAgainPlaysATap() async {
    let played = LockIsolated<[Haptic]>([])
    var initial = state([session("new", updated: 30)], next: "c1")
    initial.sessionPages.older.failed = true
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.openCodeClient.sessionPage = { _, _, _ in OpenCodeSessionPage(sessions: [], next: nil) }
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    await store.send(.sessionPages(.retryTapped)) {
      $0.sessionPages.older.failed = false
      $0.sessionPages.older.isLoading = true
    }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.older = SessionPageCursor(next: nil)
      $0.sessionPages.olderPagesLoaded = 1
    }
    #expect(played.value == [.tap])
  }

  @Test func olderPagesSurviveASnapshotAndOnlyTheFirstPageSetsTheCursor() async {
    let newest = session("new", updated: 30)
    let older = session("old", updated: 20)
    let store = TestStore(initialState: state([newest])) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionPage = { _, _, _ in OpenCodeSessionPage(sessions: [older], next: "c2") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newest], activeSessionIDs: [], nextCursor: "c1")))
    #expect(store.state.sessionPages.older.next == "c1")
    await store.send(.sessionPages(.loadMoreRequested))
    await store.receive(\.sessionPages.olderLoaded)
    #expect(store.state.sessions.map(\.id) == ["new", "old"])

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newest], activeSessionIDs: [], nextCursor: "c1")))
    #expect(store.state.sessions.map(\.id) == ["new", "old"], "an older page isn't dropped by the next snapshot")
    #expect(store.state.sessionPages.older.next == "c2", "paging goes on from the last page read")
    await store.skipInFlightEffects()
  }

  @Test func olderPagesStartRead() async {
    let stale = OpenCodeSession(id: "legacy", title: "Legacy", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 5))
    let newest = session("new", updated: 30)
    let store = TestStore(initialState: state([newest], next: "c1")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.sessionPage = { _, _, _ in OpenCodeSessionPage(sessions: [stale], next: nil) }
    }
    defer { store.state.$sessionReadDates.withLock { $0 = [:] } }
    let key = store.state.sessionKey(stale.id)
    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.older.isLoading = true }
    await store.receive(\.sessionPages.olderLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.older = SessionPageCursor(next: nil)
      $0.sessionPages.olderPagesLoaded = 1
      $0.$sessionReadDates.withLock { $0[key] = stale.updatedAt }
      $0.sessions = [newest, stale]
    }
    #expect(!store.state.isUnread(stale))
  }

  // MARK: Search

  @Test func searchAsksTheServerAfterAPauseAndCancelsWhatTypingReplaced() async {
    let clock = TestClock()
    let listed = session("new", "Drawer polish", updated: 30)
    let found = session("old", "Drawer search", updated: 2)
    let queries = LockIsolated<[OpenCodeSessionPageRequest]>([])
    let store = TestStore(initialState: state([listed], next: "c1")) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.sessionPage = { _, request, _ in
        queries.withValue { $0.append(request) }
        return OpenCodeSessionPage(sessions: [found], next: "s2")
      }
    }

    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("Dra"))) {
      $0.search = "Dra"
      $0.sessionPages.search = SessionSearch(query: "Dra", page: SessionPageCursor(isLoading: true))
    }
    #expect(store.state.drawerListFooter == .loading)
    await clock.advance(by: .milliseconds(100))
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("Drawer "))) {
      $0.search = "Drawer "
      $0.sessionPages.search = SessionSearch(query: "Drawer", page: SessionPageCursor(isLoading: true))
    }
    // Local matches show at once, before the server answers.
    #expect(store.state.recentSessions.map(\.id) == ["new"])
    await clock.advance(by: HomeFeature.sessionSearchDebounce)
    await store.receive(\.sessionPages.searchLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.search = SessionSearch(query: "Drawer", results: [found], page: SessionPageCursor(next: "s2"))
    }
    #expect(queries.value == [.search("Drawer")], "the replaced query never reached the server")
    #expect(store.state.recentSessions.map(\.id) == ["new", "old"])
    #expect(store.state.drawerListFooter == .loading)

    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed(""))) {
      $0.search = ""
      $0.sessionPages.search = nil
    }
    #expect(store.state.recentSessions.map(\.id) == ["new"], "results leave with the search")
    #expect(store.state.drawerListFooter == .loading, "the list's own paging is back")
  }

  /// A server that answers search with a subagent's session still only
  /// offers roots: the drawer opens a subagent from its parent.
  @Test func aServersSearchMatchesNeverListSubagents() {
    let root = session("root", "Drawer polish", updated: 30)
    var child = session("child", "Drawer search", updated: 20)
    child.parentID = root.id
    var home = state([root])
    home.search = "Drawer"
    home.sessionPages.search = SessionSearch(query: "Drawer", results: [child])
    #expect(home.visibleSessions.map(\.id) == ["root"])
  }

  @Test func searchResultsPageAndEnd() async {
    let clock = TestClock()
    let first = session("a", "Alpha one", updated: 9)
    let second = session("b", "Alpha two", updated: 3)
    let store = TestStore(initialState: state([], next: "c1")) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.sessionPage = { _, request, _ in
        request == .search("Alpha")
          ? OpenCodeSessionPage(sessions: [first], next: "s2")
          : OpenCodeSessionPage(sessions: [second, first], next: nil)
      }
    }
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("Alpha"))) {
      $0.search = "Alpha"
      $0.sessionPages.search = SessionSearch(query: "Alpha", page: SessionPageCursor(isLoading: true))
    }
    await clock.advance(by: HomeFeature.sessionSearchDebounce)
    await store.receive(\.sessionPages.searchLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.search = SessionSearch(query: "Alpha", results: [first], page: SessionPageCursor(next: "s2"))
    }
    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.search?.page.isLoading = true }
    await store.receive(\.sessionPages.searchLoaded) {
      $0.sessionPages.pagesRead = 2
      $0.sessionPages.search = SessionSearch(query: "Alpha", results: [first, second], page: SessionPageCursor(next: nil))
    }
    #expect(store.state.drawerListFooter == nil)
    #expect(store.state.recentSessions.map(\.id) == ["a", "b"])
  }

  @Test func aFailedSearchKeepsWhatItShowsAndOffersTryAgain() async {
    let clock = TestClock()
    let found = session("a", "Alpha", updated: 9)
    let fails = LockIsolated(false)
    let store = TestStore(initialState: state([], next: "c1")) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics.play = { _ in }
      $0.openCodeClient.sessionPage = { _, _, _ throws(OpenCodeClientError) in
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return OpenCodeSessionPage(sessions: [found], next: "s2")
      }
    }
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("Alpha"))) {
      $0.search = "Alpha"
      $0.sessionPages.search = SessionSearch(query: "Alpha", page: SessionPageCursor(isLoading: true))
    }
    await clock.advance(by: HomeFeature.sessionSearchDebounce)
    await store.receive(\.sessionPages.searchLoaded) {
      $0.sessionPages.pagesRead = 1
      $0.sessionPages.search = SessionSearch(query: "Alpha", results: [found], page: SessionPageCursor(next: "s2"))
    }
    fails.setValue(true)
    await store.send(.sessionPages(.loadMoreRequested)) { $0.sessionPages.search?.page.isLoading = true }
    await store.receive(\.sessionPages.searchLoaded) {
      $0.sessionPages.pagesRead = 2
      $0.sessionPages.search?.page.isLoading = false
      $0.sessionPages.search?.page.failed = true
    }
    #expect(store.state.recentSessions == [found], "a failed page leaves the results")
    #expect(store.state.drawerListFooter == .failed)

    fails.setValue(false)
    await store.send(.sessionPages(.retryTapped)) {
      $0.sessionPages.search?.page.failed = false
      $0.sessionPages.search?.page.isLoading = true
    }
    await store.receive(\.sessionPages.searchLoaded) {
      $0.sessionPages.pagesRead = 3
      $0.sessionPages.search = SessionSearch(query: "Alpha", results: [found], page: SessionPageCursor(next: "s2"))
    }
  }

  @Test func aLateAnswerForAnEndedSearchIsDropped() async {
    let found = session("a", "Alpha", updated: 9)
    let store = TestStore(initialState: state([])) { HomeFeature() }
    await store.send(.sessionPages(.searchLoaded(query: "Alpha", appending: false, .success(OpenCodeSessionPage(sessions: [found], next: nil)))))
    #expect(store.state.sessionPages.search == nil)
  }

  @Test func openingASearchResultBringsItIntoTheList() async {
    let found = session("old", "Alpha", updated: 2)
    var initial = state([session("new", updated: 30)])
    initial.search = "Alpha"
    initial.sessionPages.search = SessionSearch(query: "Alpha", results: [found])
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.openCodeClient.getSession = { _, _ in found }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped(found.id))
    #expect(store.state.sessions.contains(found))
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.sessionDetail?.session?.id == found.id)
  }

  @Test func deletedAndArchivedResultsLeaveTheSearch() async {
    let a = session("a", "Alpha", updated: 2)
    let b = session("b", "Alpha two", updated: 1)
    var initial = state([])
    initial.search = "Alpha"
    initial.sessionPages.search = SessionSearch(query: "Alpha", results: [a, b])
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.sessionDeleted(sessionID: a.id)))
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: b.id, isArchived: true)))
    #expect(store.state.sessionPages.search?.results.isEmpty == true)
    await store.skipInFlightEffects()
  }
}
