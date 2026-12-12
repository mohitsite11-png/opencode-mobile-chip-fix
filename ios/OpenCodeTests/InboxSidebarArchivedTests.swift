import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The Inbox Sidebar's Archived page (Android parity): the server's
/// archived sessions behind a row under Catch Up, searched and paged on the
/// server, with Unarchive and Delete.
@MainActor
struct InboxSidebarArchivedTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let pageSize = InboxSidebarFeature.archivedPageSize

  private func session(_ id: String, _ title: String? = nil, updated: TimeInterval, archived: Int64? = nil) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: title ?? id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: 2_000, viewedMilliseconds: 2_000,
      archivedMilliseconds: archived
    )
  }

  private func shelved(_ id: String, _ title: String? = nil, updated: TimeInterval) -> OpenCodeSession {
    session(id, title, updated: updated, archived: Int64(updated * 1_000))
  }

  /// Two sessions in the inbox; `archived` already read when given.
  private func state(archived: [OpenCodeSession]? = nil, next: String? = nil, shown: Bool = false) -> HomeFeature.State {
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(
        projects: [OpenCodeProject(id: "p", name: "opencode", directory: "/project")],
        sessions: [session("live", updated: 500), session("older", updated: 100)],
        activeSessionIDs: []
      )
    )
    state.inboxSidebarStatus.archived.sessions = archived
    state.inboxSidebarStatus.archived.page.next = next
    state.inboxSidebarStatus.archived.isShown = shown
    return state
  }

  // MARK: The row and the list

  @Test func theRowCountsTheServersArchivedSessionsOnceTheyAreRead() async {
    let alpha = shelved("alpha", updated: 300)
    let beta = shelved("beta", updated: 200)
    // Restored on desktop since the server listed it: it's in the inbox, not counted.
    let restored = shelved("live", updated: 150)
    let requests = LockIsolated<[OpenCodeSessionPageRequest]>([])
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.archivedSessionPage = { _, request, limit in
        requests.withValue { $0.append(request) }
        #expect(limit == 50)
        return OpenCodeSessionPage(sessions: [alpha, beta, restored], next: "c1")
      }
    }
    #expect(store.state.inboxSidebarArchivedCount == nil, "no row before the server says")
    await store.send(.inboxSidebar(.archived(.listRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(next: "c1")
      $0.inboxSidebarStatus.archived.sessions = [alpha, beta, restored]
    }
    #expect(requests.value == [.search("")])
    #expect(store.state.inboxSidebarArchivedCount == "2+")
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["alpha", "beta"])
    #expect(store.state.inboxSidebarArchivedRows().allSatisfy { $0.project == "opencode" && !$0.unread && $0.line == .none })
    #expect(InboxSidebarArchivedRow.spokenCount("2+") == "More than 2 sessions")
    #expect(InboxSidebarArchivedRow.spokenCount("1") == "1 session")
    // Archived sessions stay out of the inbox and Catch Up.
    #expect(store.state.inboxSidebarRows().map(\.id) == ["live", "older"])
  }

  @Test func aFailedFirstReadIsNeverAnEmptyListAndTheOpenPageOffersTryAgain() async {
    let alpha = shelved("alpha", updated: 300)
    let fails = LockIsolated(true)
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.haptics.play = { _ in }
      $0.openCodeClient.archivedSessionPage = { _, _, _ throws(OpenCodeClientError) in
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return OpenCodeSessionPage(sessions: [alpha], next: nil)
      }
    }
    await store.send(.inboxSidebar(.archived(.listRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(failed: true)
    }
    #expect(store.state.inboxSidebarStatus.archived.sessions == nil)
    #expect(store.state.inboxSidebarArchivedCount == nil)

    // The page opened again reads again; a second failure waits for Try Again.
    await store.send(.inboxSidebar(.archived(.pageShown(true)))) {
      $0.inboxSidebarStatus.archived.isShown = true
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page.isLoading = false
    }
    #expect(store.state.inboxSidebarArchivedFooter == .failed)
    fails.setValue(false)
    await store.send(.inboxSidebar(.archived(.retryTapped))) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(isLoading: true)
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor()
      $0.inboxSidebarStatus.archived.sessions = [alpha]
    }
    #expect(store.state.inboxSidebarArchivedCount == "1")
    #expect(store.state.inboxSidebarArchivedFooter == nil)
  }

  @Test func aFailedRefreshKeepsWhatWasRead() async {
    let alpha = shelved("alpha", updated: 300)
    let store = TestStore(initialState: state(archived: [alpha])) { HomeFeature() } withDependencies: {
      $0.openCodeClient.archivedSessionPage = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await store.send(.inboxSidebar(.archived(.listRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page.isLoading = false
    }
    #expect(store.state.inboxSidebarArchivedCount == "1")
  }

  @Test func theOpenPageKeepsItsListAndReadsOlderPagesUntilTheEnd() async {
    let alpha = shelved("alpha", updated: 300)
    let beta = shelved("beta", updated: 200)
    let gamma = shelved("gamma", updated: 100)
    let fails = LockIsolated(true)
    let requests = LockIsolated<[OpenCodeSessionPageRequest]>([])
    let store = TestStore(initialState: state(archived: [alpha], next: "c1")) { HomeFeature() } withDependencies: {
      $0.haptics.play = { _ in }
      $0.openCodeClient.archivedSessionPage = { _, request, _ throws(OpenCodeClientError) in
        requests.withValue { $0.append(request) }
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return request == .after(cursor: "c1")
          ? OpenCodeSessionPage(sessions: [alpha, beta], next: "c2")
          : OpenCodeSessionPage(sessions: [gamma], next: nil)
      }
    }
    // Opening keeps what the row read; the drawer showing again doesn't reread under it.
    await store.send(.inboxSidebar(.archived(.pageShown(true)))) {
      $0.inboxSidebarStatus.archived.isShown = true
    }
    await store.send(.inboxSidebar(.archived(.listRequested)))
    #expect(store.state.inboxSidebarArchivedFooter == .loading)

    await store.send(.inboxSidebar(.archived(.loadMoreRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(next: "c1", failed: true)
    }
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["alpha"], "a failed page keeps the list")
    #expect(store.state.inboxSidebarArchivedFooter == .failed)
    // The footer showing again doesn't retry on its own.
    await store.send(.inboxSidebar(.archived(.loadMoreRequested)))

    fails.setValue(false)
    await store.send(.inboxSidebar(.archived(.retryTapped))) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(next: "c1", isLoading: true)
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor(next: "c2")
      $0.inboxSidebarStatus.archived.sessions = [alpha, beta]
    }
    await store.send(.inboxSidebar(.archived(.loadMoreRequested))) {
      $0.inboxSidebarStatus.archived.page.isLoading = true
    }
    await store.receive(\.inboxSidebar.archived.listLoaded) {
      $0.inboxSidebarStatus.archived.page = SessionPageCursor()
      $0.inboxSidebarStatus.archived.sessions = [alpha, beta, gamma]
    }
    #expect(store.state.inboxSidebarArchivedFooter == nil)
    #expect(store.state.inboxSidebarArchivedCount == "3")
    await store.send(.inboxSidebar(.archived(.loadMoreRequested)))
    #expect(requests.value == [.after(cursor: "c1"), .after(cursor: "c1"), .after(cursor: "c2")])

    // Back to the inbox: the next visit reads the first page again.
    await store.send(.inboxSidebar(.archived(.pageShown(false)))) {
      $0.inboxSidebarStatus.archived.isShown = false
    }
  }

  // MARK: Search

  @Test func searchAsksTheServerAfterAPauseAndCancelsWhatTypingReplaced() async {
    let clock = TestClock()
    let listed = shelved("listed", "Retry budget", updated: 300)
    let other = shelved("other", "Widget timeline", updated: 250)
    let found = shelved("found", "Retry the pairing", updated: 20)
    let requests = LockIsolated<[OpenCodeSessionPageRequest]>([])
    let store = TestStore(initialState: state(archived: [listed, other], next: "c1", shown: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.archivedSessionPage = { _, request, _ in
        requests.withValue { $0.append(request) }
        return OpenCodeSessionPage(sessions: [listed, found], next: nil)
      }
    }
    await store.send(.inboxSidebar(.archived(.searchChanged("Re")))) {
      $0.inboxSidebarStatus.archived.query = "Re"
      $0.inboxSidebarStatus.archived.search = SessionSearch(query: "Re", page: SessionPageCursor(isLoading: true))
    }
    await clock.advance(by: .milliseconds(100))
    await store.send(.inboxSidebar(.archived(.searchChanged("Retry ")))) {
      $0.inboxSidebarStatus.archived.query = "Retry "
      $0.inboxSidebarStatus.archived.search = SessionSearch(query: "Retry", page: SessionPageCursor(isLoading: true))
    }
    // What's loaded answers at once.
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["listed"])
    #expect(store.state.inboxSidebarArchivedFooter == .loading)
    await clock.advance(by: HomeFeature.sessionSearchDebounce)
    await store.receive(\.inboxSidebar.archived.searchLoaded) {
      $0.inboxSidebarStatus.archived.search = SessionSearch(query: "Retry", results: [listed, found])
    }
    #expect(requests.value == [.search("Retry")], "the replaced query never reached the server")
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["listed", "found"])
    #expect(store.state.inboxSidebarArchivedFooter == nil)
    // The row's count is the list's, not the search's.
    #expect(store.state.inboxSidebarArchivedCount == "2+")

    await store.send(.inboxSidebar(.archived(.searchChanged("")))) {
      $0.inboxSidebarStatus.archived.query = ""
      $0.inboxSidebarStatus.archived.search = nil
    }
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["listed", "other"])
  }

  @Test func searchingTheWholeListStaysLocal() async {
    let store = TestStore(initialState: state(archived: [shelved("a", "Alpha", updated: 2), shelved("b", "Beta", updated: 1)], shown: true)) {
      HomeFeature()
    }
    await store.send(.inboxSidebar(.archived(.searchChanged("alp")))) {
      $0.inboxSidebarStatus.archived.query = "alp"
    }
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["a"])
    #expect(store.state.inboxSidebarArchivedFooter == nil)
  }

  @Test func aFailedSearchKeepsWhatItShowsAndOffersTryAgain() async {
    let clock = TestClock()
    let found = shelved("found", "Retry", updated: 20)
    let fails = LockIsolated(true)
    let store = TestStore(initialState: state(archived: [], next: "c1", shown: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics.play = { _ in }
      $0.openCodeClient.archivedSessionPage = { _, _, _ throws(OpenCodeClientError) in
        if fails.value { throw OpenCodeClientError(message: "Offline") }
        return OpenCodeSessionPage(sessions: [found], next: nil)
      }
    }
    await store.send(.inboxSidebar(.archived(.searchChanged("Retry")))) {
      $0.inboxSidebarStatus.archived.query = "Retry"
      $0.inboxSidebarStatus.archived.search = SessionSearch(query: "Retry", page: SessionPageCursor(isLoading: true))
    }
    await clock.advance(by: HomeFeature.sessionSearchDebounce)
    await store.receive(\.inboxSidebar.archived.searchLoaded) {
      $0.inboxSidebarStatus.archived.search?.page = SessionPageCursor(failed: true)
    }
    #expect(store.state.inboxSidebarArchivedRows().isEmpty)
    fails.setValue(false)
    await store.send(.inboxSidebar(.archived(.retryTapped))) {
      $0.inboxSidebarStatus.archived.search?.page = SessionPageCursor(isLoading: true)
    }
    await store.receive(\.inboxSidebar.archived.searchLoaded) {
      $0.inboxSidebarStatus.archived.search = SessionSearch(query: "Retry", results: [found])
    }
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["found"])
  }

  @Test func closingThePageEndsItsSearch() async {
    let clock = TestClock()
    let store = TestStore(initialState: state(archived: [], next: "c1", shown: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.archivedSessionPage = { _, _, _ in
        Issue.record("the closed page's search never reaches the server")
        return OpenCodeSessionPage(sessions: [], next: nil)
      }
    }
    await store.send(.inboxSidebar(.archived(.searchChanged("Retry")))) {
      $0.inboxSidebarStatus.archived.query = "Retry"
      $0.inboxSidebarStatus.archived.search = SessionSearch(query: "Retry", page: SessionPageCursor(isLoading: true))
    }
    await store.send(.inboxSidebar(.archived(.pageShown(false)))) {
      $0.inboxSidebarStatus.archived.isShown = false
      $0.inboxSidebarStatus.archived.query = ""
      $0.inboxSidebarStatus.archived.search = nil
    }
    await clock.advance(by: .seconds(1))
  }

  // MARK: Unarchive

  @Test func unarchiveReturnsTheSessionToTheInboxAtOnce() async {
    let shelf = shelved("shelf", "Old pairing flow", updated: 50)
    let other = shelved("other", updated: 40)
    let unarchived = LockIsolated<[String]>([])
    let haptics = LockIsolated<[Haptic]>([])
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state(archived: [shelf, other], shown: true)) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.haptics.play = { haptic in haptics.withValue { $0.append(haptic) } }
      $0.openCodeClient.unarchiveSession = { _, id in
        unarchived.withValue { $0.append(id) }
        for await _ in gate.stream { break }
      }
    }
    await store.send(.inboxSidebar(.archived(.unarchiveSwiped(sessionID: "shelf")))) {
      $0.inboxSidebarStatus.archived.unarchivingIDs = ["shelf"]
    }
    // Off the page while the request is in flight; a second swipe does nothing.
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["other"])
    await store.send(.inboxSidebar(.archived(.unarchiveSwiped(sessionID: "shelf"))))
    gate.continuation.yield()
    var restored = shelf
    restored.archivedMilliseconds = nil
    restored.updatedAt = Date(timeIntervalSince1970: 1_000)
    await store.receive(\.inboxSidebar.archived.unarchiveResponse) {
      $0.sessions.append(restored)
      $0.sessionPages.adoptedIDs = ["shelf"]
      $0.inboxSidebarStatus.archived.unarchivingIDs = []
      $0.inboxSidebarStatus.archived.sessions = [other]
    }
    #expect(unarchived.value == ["shelf"])
    #expect(haptics.value == [.tap])
    // Back in the inbox, first, as the server's `time.updated` has it.
    #expect(store.state.inboxSidebarRows().map(\.id) == ["shelf", "live", "older"])
    #expect(store.state.inboxSidebarArchivedCount == "1")
    #expect(store.state.catchUpSessions.isEmpty, "a read session comes back read")
  }

  @Test func unarchivingASessionHomeAlreadyListsClearsItsArchive() async {
    // Archived from this phone: still in Home's list, stamped.
    var initial = state(shown: true)
    initial.sessions[1].archivedMilliseconds = 900_000
    initial.inboxSidebarStatus.archived.sessions = [initial.sessions[1]]
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.haptics.play = { _ in }
      $0.openCodeClient.unarchiveSession = { _, _ in }
    }
    #expect(store.state.inboxSidebarRows().map(\.id) == ["live"])
    await store.send(.inboxSidebar(.archived(.unarchiveSwiped(sessionID: "older")))) {
      $0.inboxSidebarStatus.archived.unarchivingIDs = ["older"]
    }
    await store.receive(\.inboxSidebar.archived.unarchiveResponse) {
      $0.sessions[1].archivedMilliseconds = nil
      $0.sessions[1].updatedAt = Date(timeIntervalSince1970: 1_000)
      $0.inboxSidebarStatus.archived.unarchivingIDs = []
      $0.inboxSidebarStatus.archived.sessions = []
    }
    #expect(store.state.inboxSidebarRows().map(\.id) == ["older", "live"])
    #expect(store.state.inboxSidebarArchivedCount == nil, "the row leaves with the last one")
  }

  @Test func aFailedUnarchiveKeepsItArchivedWithAnError() async {
    let clock = TestClock()
    let shelf = shelved("shelf", "Old pairing flow", updated: 50)
    let haptics = LockIsolated<[Haptic]>([])
    let store = TestStore(initialState: state(archived: [shelf], shown: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics.play = { haptic in haptics.withValue { $0.append(haptic) } }
      $0.openCodeClient.unarchiveSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await store.send(.inboxSidebar(.archived(.unarchiveSwiped(sessionID: "shelf")))) {
      $0.inboxSidebarStatus.archived.unarchivingIDs = ["shelf"]
    }
    await store.receive(\.inboxSidebar.archived.unarchiveResponse) {
      $0.inboxSidebarStatus.archived.unarchivingIDs = []
      $0.inboxSidebarStatus.archiveError = "Couldn’t unarchive “Old pairing flow”. Offline"
    }
    #expect(haptics.value == [.tap, .error])
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["shelf"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["live", "older"])
    await clock.advance(by: .seconds(3))
    await store.receive(\.inboxSidebar.archiveErrorCleared) {
      $0.inboxSidebarStatus.archiveError = nil
    }
  }

  // MARK: Open and Delete

  @Test func openingAnArchivedSessionListsItWithoutShowingItInTheInbox() async {
    let shelf = shelved("shelf", updated: 50)
    let store = TestStore(initialState: state(archived: [shelf], shown: true)) { HomeFeature() }
    await store.send(.inboxSidebar(.archived(.rowTapped(sessionID: "shelf")))) {
      $0.sessions.append(shelf)
      $0.sessionPages.adoptedIDs = ["shelf"]
    }
    // Listed for the open (`sessionTapped` finds it), still archived everywhere else.
    #expect(store.state.inboxSidebarRows().map(\.id) == ["live", "older"])
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["shelf"])
    #expect(store.state.catchUpSessions.isEmpty)
    // Tapping it again lists nothing more.
    await store.send(.inboxSidebar(.archived(.rowTapped(sessionID: "shelf"))))
  }

  @Test func deletingFromTheArchivedPageAsksFirstThenLeavesIt() async {
    let shelf = shelved("shelf", "Old pairing flow", updated: 50)
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state(archived: [shelf], shown: true)) { HomeFeature() } withDependencies: {
      $0.haptics.play = { _ in }
      $0.openCodeClient.deleteSession = { _, id in deleted.withValue { $0.append(id) } }
    }
    await store.send(.inboxSidebar(.archived(.deleteSwiped(sessionID: "shelf")))) {
      $0.sessions.append(shelf)
      $0.sessionPages.adoptedIDs = ["shelf"]
      $0.pendingDeletion = shelf
    }
    await store.send(.deleteSessionConfirmed) {
      $0.pendingDeletion = nil
      $0.sessions.removeLast()
      $0.recentlyDeletedIDs = ["shelf"]
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    #expect(store.state.inboxSidebarArchivedRows().isEmpty, "gone from the page at once")
    await store.receive(\.deleteSessionResponse) {
      $0.sessionPages.adoptedIDs = []
      $0.inboxSidebarStatus.archived.sessions = []
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    #expect(deleted.value == ["shelf"])
    #expect(store.state.inboxSidebarArchivedCount == nil)
  }

  // MARK: Events while the page is open

  @Test func eventsFromOtherClientsKeepThePageCurrent() async {
    let alpha = shelved("alpha", updated: 300)
    let beta = shelved("beta", updated: 200)
    let store = TestStore(initialState: state(archived: [alpha, beta], shown: true)) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    // Archived on desktop: first on the page.
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: "older", isArchived: true)))
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["older", "alpha", "beta"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["live"])
    // Unarchived on desktop: off the page.
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: "alpha", isArchived: false)))
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["older", "beta"])
    // Deleted on desktop: gone.
    await store.send(.serverEvent(.sessionDeleted(sessionID: "beta")))
    #expect(store.state.inboxSidebarArchivedRows().map(\.id) == ["older"])
    #expect(store.state.inboxSidebarStatus.archived.sessions?.map(\.id) == ["older"])
    await store.skipInFlightEffects()
  }

  @Test func aPageReadInFlightDoesNotBringBackWhatLeftMeanwhile() async {
    let alpha = shelved("alpha", updated: 300)
    let beta = shelved("beta", updated: 200)
    var initial = state(archived: [alpha, beta], next: "c1", shown: true)
    initial.inboxSidebarStatus.archived.page.isLoading = true
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: "alpha", isArchived: false)))
    #expect(store.state.inboxSidebarStatus.archived.goneIDs == ["alpha"])
    let stale = OpenCodeSessionPage(sessions: [alpha, beta, shelved("gamma", updated: 100)], next: nil)
    await store.send(.inboxSidebar(.archived(.listLoaded(appending: true, .success(stale)))))
    #expect(store.state.inboxSidebarStatus.archived.sessions?.map(\.id) == ["beta", "gamma"])
    #expect(store.state.inboxSidebarStatus.archived.goneIDs.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func archivingFromTheInboxListsItFirstOnTheArchivedPage() async {
    let alpha = shelved("alpha", updated: 300)
    let store = TestStore(initialState: state(archived: [alpha])) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.haptics.play = { _ in }
      $0.openCodeClient.archiveSession = { _, _ in }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "older", title: "older"))) {
      $0.inboxSidebarStatus.archivedIDs = ["older"]
    }
    var stamped = store.state.sessions[1]
    stamped.archivedMilliseconds = 1_000_000
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.sessions[1] = stamped
      $0.inboxSidebarStatus.archived.sessions = [stamped, alpha]
      $0.locallyViewedMilliseconds["older"] = 2_000
      $0.$sessionReadDates.withLock { $0["\(server.persistenceID)|older"] = Date(timeIntervalSince1970: 100) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "older")
    }
    #expect(store.state.inboxSidebarArchivedCount == "2")
    await store.finish()
  }
}

/// The Archived page's routes (`GET /api/session?archived=true`, `PATCH {archived: false}`).
struct ArchivedSessionsClientTests {
  /// The Archived page asks for archived roots, newest first, searched on
  /// the server; a cursor carries the filters, and a short page ends the
  /// list. Unarchive patches `archived: false`.
  @Test func archivedPagesListSearchPageAndUnarchive() async throws {
    let archived: @Sendable (String) -> String = { id in
      #"{"id":"\#(id)","projectID":"p","title":"Old \#(id)","location":{"directory":"/project"},"time":{"updated":2000,"archived":1500}}"#
    }
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session" where request.queryValue("cursor") != nil:
        .json(status: 200, body: "{\"data\":[\(archived("ses_c"))],\"cursor\":{\"next\":\"c2\"}}")
      case "GET /api/session":
        // A server that ignored `archived=true` would add live and child sessions.
        .json(status: 200, body: "{\"data\":[\(archived("ses_a")),\(archived("ses_b")),{\"id\":\"ses_live\",\"projectID\":\"p\",\"title\":\"Live\",\"location\":{\"directory\":\"/project\"},\"time\":{\"updated\":1000}}],\"cursor\":{\"next\":\"c1\"}}")
      case "PATCH /api/session/ses_a": .status(204)
      default: .status(404)
      }
    }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    let first = try await client.archivedSessionPage(fixture.server, .search(""), 3)
    #expect(first.sessions.map(\.id) == ["ses_a", "ses_b"])
    #expect(first.sessions.allSatisfy { $0.isArchived })
    #expect(first.next == "c1", "a full page may have more")
    let list = fixture.requests[0]
    #expect(list.queryValue("archived") == "true")
    #expect(list.queryValue("parentID") == "null")
    #expect(list.queryValue("order") == "desc")
    #expect(list.queryValue("limit") == "3")
    #expect(list.queryValue("search") == nil)

    let found = try await client.archivedSessionPage(fixture.server, .search("old"), 50)
    #expect(found.next == nil, "a short page ends the list")
    #expect(fixture.requests[1].queryValue("search") == "old")
    #expect(fixture.requests[1].queryValue("archived") == "true")

    let more = try await client.archivedSessionPage(fixture.server, .after(cursor: "c1"), 50)
    #expect(more.sessions.map(\.id) == ["ses_c"])
    #expect(more.next == nil)
    #expect(fixture.requests[2].queryItems.map(\.name).sorted() == ["cursor", "limit"])

    try await client.unarchiveSession(fixture.server, "ses_a")
    #expect(fixture.requests[3].route == "PATCH /api/session/ses_a")
    #expect(try fixture.requests[3].json() == ["archived": false] as NSDictionary)
  }
}

/// The drawer's pan beside a page pushed in it.
@Suite struct ArchivedPageGestureTests {
  /// A page pushed in the drawer (the Inbox Sidebar's Archived page) keeps
  /// rightward drags for its back swipe, from its bar and gaps too; leftward
  /// ones still close the drawer, and its rows keep their swipes.
  @Test func aPagePushedInTheDrawerKeepsItsBackSwipe() {
    let decide = { (origin: DirectionalPanGestureRecognizer.TouchOrigin, dx: CGFloat) in
      DirectionalPanGestureRecognizer.decision(origin: origin, presented: true, rowsOwnSwipes: true, onDrawerPage: true, dx: dx, dy: 1)
    }
    #expect(decide(.drawerChrome, 20) == .fail)
    #expect(decide(.drawerList, 20) == .fail)
    #expect(decide(.drawerRow, 20) == .fail)
    #expect(decide(.drawerRow, -20) == .fail)
    #expect(decide(.drawerChrome, -20) == .begin)
    #expect(decide(.drawerList, -20) == .begin)
  }

  /// Reached from the default drawer (no Inbox Sidebar), the page's rows
  /// still keep their swipes: a leftward drag on one reveals Unarchive
  /// rather than closing the drawer.
  @Test func aPagePushedInTheDefaultDrawerKeepsItsRowSwipes() {
    let decide = { (origin: DirectionalPanGestureRecognizer.TouchOrigin, dx: CGFloat) in
      DirectionalPanGestureRecognizer.decision(origin: origin, presented: true, rowsOwnSwipes: false, onDrawerPage: true, dx: dx, dy: 1)
    }
    #expect(decide(.drawerRow, -20) == .fail)
    #expect(decide(.drawerRow, 20) == .fail)
    #expect(decide(.drawerList, -20) == .begin)
    // Off the page, a drawer row's leftward drag still closes the drawer.
    #expect(DirectionalPanGestureRecognizer.decision(origin: .drawerRow, presented: true, dx: -20, dy: 1) == .begin)
  }
}
