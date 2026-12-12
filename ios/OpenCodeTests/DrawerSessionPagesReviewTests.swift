import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The drawer's older pages and server search at their edges (p244 review).
@MainActor
struct DrawerSessionPagesReviewTests {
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

  func searching(_ text: String) -> HomeFeature.Action {
    .binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed(text))
  }

  @Test func tryAgainRepeatsAFailedFirstSearch() async {
    let found = session("a", "Alpha", updated: 9)
    let fails = LockIsolated(true)
    let store = TestStore(initialState: state([], next: "c1")) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.haptics.play = { _ in }
      $0.openCodeClient.sessionPage = { _, request, _ throws(OpenCodeClientError) in
        #expect(request == .search("Alpha"))
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return OpenCodeSessionPage(sessions: [found], next: nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(searching("Alpha"))
    await store.receive(\.sessionPages.searchLoaded)
    #expect(store.state.drawerListFooter == .failed)
    fails.setValue(false)
    await store.send(.sessionPages(.retryTapped))
    await store.receive(\.sessionPages.searchLoaded)
    #expect(store.state.sessionPages.search?.results == [found])
    #expect(store.state.drawerListFooter == nil)
  }

  @Test func aPageThatAddsNoRowStillChangesTheList() async {
    let listed = session("a", "Alpha", updated: 9)
    let store = TestStore(initialState: state([listed], next: "c1")) { HomeFeature() } withDependencies: {
      $0.openCodeClient.sessionPage = { _, _, _ in OpenCodeSessionPage(sessions: [listed], next: "c2") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    func model() -> DrawerListModel {
      DrawerListModel.build(state: store.state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    }
    let before = model()
    await store.send(.sessionPages(.loadMoreRequested))
    await store.receive(\.sessionPages.olderLoaded)
    #expect(model() != before, "the list sees the answer and checks its footer for the next page")
  }

  @Test func aNewQueryDropsResultsThatDontMatchIt() async {
    let alpha = session("a", "Alpha", updated: 9)
    let alphaBeta = session("ab", "Alpha Beta", updated: 8)
    var initial = state([], next: "c1")
    initial.search = "Alpha"
    initial.sessionPages.search = SessionSearch(query: "Alpha", results: [alpha, alphaBeta])
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(searching("Beta"))
    #expect(store.state.recentSessions.map(\.id) == ["ab"])
    #expect(store.state.sessionPages.search?.results == [alphaBeta])
    await store.skipInFlightEffects()
  }

  @Test func aRefreshWhileTheFirstOlderPageIsReadKeepsTheBoundaryRow() async {
    let newest = session("new", updated: 40)
    let first = session("1", updated: 30)
    let boundary = session("2", updated: 20)
    var initial = state([first, boundary], next: "c1")
    initial.sessionPages.older.isLoading = true
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newest, first], activeSessionIDs: [], nextCursor: "n1")))
    #expect(store.state.sessions.map(\.id) == ["new", "1", "2"], "the page in flight continues after row 2")
    #expect(store.state.sessionPages.older.next == "c1")
    await store.skipInFlightEffects()
  }

  @Test func droppingAServerResultIntoPinnedPinsIt() async {
    let found = session("old", "Alpha", updated: 2)
    var initial = state([session("new", updated: 30)])
    initial.search = "Alpha"
    initial.sessionPages.search = SessionSearch(query: "Alpha", results: [found])
    let store = TestStore(initialState: initial) { HomeFeature() }
    defer { store.state.$pinnedSessionKeys.withLock { $0 = [] } }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.drawerRowDropped(sessionID: found.id, pinnedIndex: 0))
    #expect(store.state.isPinned(found.id))
  }

  @Test func aSearchResultMarkedUnreadSurvivesARefresh() async {
    let newest = session("new", updated: 30)
    let found = session("old", "Alpha", updated: 2)
    var initial = state([newest])
    initial.search = "Alpha"
    initial.sessionPages.search = SessionSearch(query: "Alpha", results: [found])
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.haptics.play = { _ in }
    }
    defer {
      store.state.$sessionReadDates.withLock { $0 = [:] }
      store.state.$manuallyUnreadSessionKeys.withLock { $0 = [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.markUnread(found.id))
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newest], activeSessionIDs: [])))
    #expect(store.state.sessions.map(\.id) == ["new", "old"])
    await store.skipInFlightEffects()
  }

  @Test func theFirstSnapshotsCursorPagesAtOnce() {
    let state = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: [session("a", updated: 1)], activeSessionIDs: [], nextCursor: "c1")
    )
    #expect(state.sessionPages.older.next == "c1")
    #expect(state.drawerListFooter == .loading)
  }

  @Test func aPageReadBeforeADeletionDoesntBringItBack() async {
    let newest = session("new", updated: 30)
    let deleted = session("gone", "Alpha gone", updated: 20)
    let archived = session("shelved", "Alpha shelved", updated: 10)
    var initial = state([newest], next: "c1")
    initial.sessionPages.older.isLoading = true
    initial.search = "Alpha"
    initial.sessionPages.search = SessionSearch(query: "Alpha", page: SessionPageCursor(isLoading: true))
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
      $0.openCodeClient.sessionPage = { _, _, _ in OpenCodeSessionPage(sessions: [], next: nil) }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Gone") }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.sessionDeleted(sessionID: deleted.id)))
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: archived.id, isArchived: true)))
    let stale = OpenCodeSessionPage(sessions: [deleted, archived], next: nil)
    await store.send(.sessionPages(.searchLoaded(query: "Alpha", appending: false, .success(stale))))
    await store.send(.sessionPages(.olderLoaded(.success(stale))))
    #expect(store.state.sessionPages.search?.results.isEmpty == true)
    #expect(store.state.sessions.map(\.id) == ["new"])
    await store.skipInFlightEffects()
  }

  @Test func aFreshReadBringsBackASessionUnarchivedElsewhere() async {
    let newest = session("new", "Alpha new", updated: 30)
    let back = session("back", "Alpha back", updated: 10)
    let store = TestStore(initialState: state([newest], next: "c1")) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [newest], activeSessionIDs: [], nextCursor: "c1") }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionPage = { _, request, _ in
        OpenCodeSessionPage(sessions: request == .search("Alpha") ? [newest, back] : [back], next: nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    // Archived here, then unarchived on another client while this phone was offline.
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: back.id, isArchived: true)))
    await store.skipReceivedActions(strict: false)
    await store.send(.sessionPages(.loadMoreRequested))
    await store.receive(\.sessionPages.olderLoaded)
    #expect(store.state.sessions.map(\.id) == ["new", "back"], "a page read after the archive is authoritative")
    await store.skipInFlightEffects()
  }
}
