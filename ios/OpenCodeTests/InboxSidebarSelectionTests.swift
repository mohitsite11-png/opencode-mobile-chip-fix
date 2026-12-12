import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The Inbox Sidebar's selection: Select, ticks, Select All, and each bulk
/// action with its partial failures (`InboxSidebarFeature+Selection.swift`).
@MainActor
struct InboxSidebarSelectionTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String, updated: TimeInterval, unread: Bool = false, archived: Int64? = nil) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: "Title \(id)", projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: 2_000, viewedMilliseconds: unread ? 1_000 : 2_000,
      archivedMilliseconds: archived
    )
  }

  private func state(selecting ids: Set<String>? = nil) -> HomeFeature.State {
    let sessions = [
      session("a", updated: 500),
      session("b", updated: 400, unread: true),
      session("c", updated: 300),
      session("d", updated: 200, unread: true),
      session("gone", updated: 600, archived: 1_789_440_124_000),
    ]
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [OpenCodeProject(id: "p", name: "opencode", directory: "/project")], sessions: sessions, activeSessionIDs: [])
    )
    for session in sessions { state.transcriptCache[session.id] = [] }
    if let ids { state.inboxSidebarStatus.selection = InboxSidebarSelection(ids: ids) }
    return state
  }

  private func store(
    _ initial: HomeFeature.State,
    haptics: LockIsolated<[String]> = LockIsolated([]),
    _ dependencies: @escaping (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<HomeFeature> {
    TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.haptics = .recording(haptics)
      dependencies(&$0)
    }
  }

  /// Mark as Read's receipts settle in whatever order they finish; each
  /// clears its own backup.
  private func settleReceipts(_ store: TestStoreOf<HomeFeature>) async {
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.finish()
    await store.skipReceivedActions()
    store.exhaustivity = .on
    #expect(store.state.markAllReceipts.isEmpty)
  }

  private static let snapshotDate = Date(timeIntervalSince1970: 0)

  private func backup(viewed: Int64?) -> HomeFeature.ReadBackup {
    HomeFeature.ReadBackup(idle: 2_000, viewedMilliseconds: viewed, locallyViewedMilliseconds: nil, readDate: nil, wasManuallyUnread: false)
  }

  private func index(_ id: String, in state: HomeFeature.State) -> Int {
    state.sessions.firstIndex { $0.id == id }!
  }

  // MARK: Entering, ticking, leaving

  @Test func selectTicksAndCancelEndsWithACancelHaptic() async {
    let haptics = LockIsolated<[String]>([])
    let store = store(state(), haptics: haptics)
    await store.send(.inboxSidebar(.selection(.selectTapped))) {
      $0.inboxSidebarStatus.selection = InboxSidebarSelection()
    }
    // Select again changes nothing.
    await store.send(.inboxSidebar(.selection(.selectTapped)))
    #expect(haptics.value == [], "Entering plays nothing, as opening search doesn't")
    #expect(store.state.inboxSidebarSelectionSummary == InboxSidebarSelectionSummary(count: 0, total: 4))

    await store.send(.inboxSidebar(.selection(.changed(["a"])))) { $0.inboxSidebarStatus.selection?.ids = ["a"] }
    await store.send(.inboxSidebar(.selection(.changed(["a", "b"])))) { $0.inboxSidebarStatus.selection?.ids = ["a", "b"] }
    // The same set again is no tick.
    await store.send(.inboxSidebar(.selection(.changed(["a", "b"]))))
    await store.send(.inboxSidebar(.selection(.changed(["b"])))) { $0.inboxSidebarStatus.selection?.ids = ["b"] }
    #expect(haptics.value == ["selection", "selection", "selection"])
    #expect(store.state.inboxSidebarSelectionSummary == InboxSidebarSelectionSummary(count: 1, total: 4, anyUnread: true))

    await store.send(.inboxSidebar(.selection(.cancelTapped))) { $0.inboxSidebarStatus.selection = nil }
    #expect(haptics.value.last == "cancel")
    // Ticks after it ended are ignored.
    await store.send(.inboxSidebar(.selection(.changed(["a"]))))
    await store.send(.inboxSidebar(.selection(.cancelTapped)))
    #expect(haptics.value.count == 4)
  }

  @Test func closingTheDrawerEndsTheSelectionQuietly() async {
    let haptics = LockIsolated<[String]>([])
    let store = store(state(selecting: ["a", "c"]), haptics: haptics)
    await store.send(.inboxSidebar(.selection(.ended))) { $0.inboxSidebarStatus.selection = nil }
    await store.send(.inboxSidebar(.selection(.ended)))
    #expect(haptics.value == [])
  }

  @Test func selectAllTakesEveryListedSessionThenDeselectsThem() async {
    let haptics = LockIsolated<[String]>([])
    let store = store(state(selecting: ["a"]), haptics: haptics)
    await store.send(.inboxSidebar(.selection(.selectAllTapped))) {
      // The archived session isn't listed, so it isn't selected.
      $0.inboxSidebarStatus.selection?.ids = ["a", "b", "c", "d"]
    }
    #expect(store.state.inboxSidebarSelectionSummary?.allSelected == true)
    await store.send(.inboxSidebar(.selection(.selectAllTapped))) { $0.inboxSidebarStatus.selection?.ids = [] }
    #expect(haptics.value == ["selection", "selection"])
  }

  @Test func actionsWithNothingSelectedDoNothing() async {
    let haptics = LockIsolated<[String]>([])
    // A session that left the list since it was ticked doesn't count.
    let store = store(state(selecting: ["gone"]), haptics: haptics)
    for action: InboxSidebarFeature.SelectionAction in [.readTapped, .muteTapped, .archiveTapped, .deleteTapped] {
      await store.send(.inboxSidebar(.selection(action)))
    }
    // Like the drawer's Delete, a confirmation saves the list, even one that deleted nothing.
    await store.send(.inboxSidebar(.selection(.deleteConfirmed))) { $0.persistSnapshot(at: Self.snapshotDate) }
    #expect(store.state.sessions == state().sessions)
    #expect(store.state.inboxSidebarSelectionSummary?.count == 0)
    #expect(haptics.value == [])
    // Not selecting at all: Select All and the rest are no-ops too.
    let idle = self.store(state(), haptics: haptics)
    await idle.send(.inboxSidebar(.selection(.selectAllTapped)))
    await idle.send(.inboxSidebar(.selection(.readTapped)))
    await idle.send(.inboxSidebar(.selection(.deleteCancelled)))
    #expect(haptics.value == [])
  }

  // MARK: Mark as Read / Unread

  @Test func markAsReadReadsTheUnreadOnesAndSendsTheirReceipts() async {
    let viewed = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let initial = state(selecting: ["a", "b", "d"])
    let store = store(initial, haptics: haptics) {
      $0.openCodeClient.viewSession = { _, id, _ in viewed.withValue { $0.append(id) } }
    }
    #expect(store.state.inboxSidebarSelectionSummary?.anyUnread == true)
    let b = index("b", in: initial), d = index("d", in: initial)
    await store.send(.inboxSidebar(.selection(.readTapped))) {
      $0.inboxSidebarStatus.selection = nil
      for (id, i) in [("b", b), ("d", d)] {
        $0.sessions[i].viewedMilliseconds = 2_000
        $0.locallyViewedMilliseconds[id] = 2_000
        $0.$sessionReadDates.withLock { $0[initial.sessionKey(id)] = initial.sessions[i].updatedAt }
        $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: id)
        $0.markAllReceipts[id] = backup(viewed: 1_000)
      }
    }
    #expect(haptics.value == ["selection"])
    await settleReceipts(store)
    #expect(Set(viewed.value) == ["b", "d"], "Only the unread ones get a receipt")
    #expect(store.state.inboxSidebarRows().filter(\.unread).isEmpty)
  }

  @Test func aRefusedReceiptPutsThatSessionBackUnread() async {
    let initial = state(selecting: ["b"])
    let store = store(initial) {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    let b = index("b", in: initial)
    await store.send(.inboxSidebar(.selection(.readTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.sessions[b].viewedMilliseconds = 2_000
      $0.locallyViewedMilliseconds["b"] = 2_000
      $0.$sessionReadDates.withLock { $0[initial.sessionKey("b")] = Date(timeIntervalSince1970: 400) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "b")
      $0.markAllReceipts["b"] = backup(viewed: 1_000)
    }
    await store.receive(\.catchUp.markAllReceiptResponse) {
      $0.markAllReceipts = [:]
      $0.sessions[b].viewedMilliseconds = 1_000
      $0.locallyViewedMilliseconds["b"] = nil
      $0.$sessionReadDates.withLock { $0[initial.sessionKey("b")] = nil }
    }
    #expect(store.state.isUnread(store.state.sessions[b]))
  }

  @Test func markAsUnreadWhenNoneIsUnread() async {
    let haptics = LockIsolated<[String]>([])
    let initial = state(selecting: ["a", "c"])
    defer { initial.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    let store = store(initial, haptics: haptics)
    #expect(store.state.inboxSidebarSelectionSummary?.anyUnread == false)
    await store.send(.inboxSidebar(.selection(.readTapped))) {
      $0.inboxSidebarStatus.selection = nil
      for id in ["a", "c"] {
        let updated = initial.sessions[index(id, in: initial)].updatedAt
        $0.$sessionReadDates.withLock { $0[initial.sessionKey(id)] = updated.addingTimeInterval(-1) }
        $0.$manuallyUnreadSessionKeys.withLock { _ = $0.insert(initial.sessionKey(id)) }
      }
    }
    #expect(haptics.value == ["selection"])
    #expect(store.state.inboxSidebarRows().filter(\.unread).map(\.id).sorted() == ["a", "b", "c", "d"])
  }

  // MARK: Mute

  @Test func muteMutesThemAllAndUnmuteOnlyWhenAllAreMuted() async {
    let haptics = LockIsolated<[String]>([])
    var initial = state(selecting: ["a", "b"])
    initial.$mutedSessionKeys.withLock { $0 = [initial.sessionKey("a")] }
    let store = store(initial, haptics: haptics)
    #expect(store.state.inboxSidebarSelectionSummary?.allMuted == false)
    await store.send(.inboxSidebar(.selection(.muteTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.$mutedSessionKeys.withLock { $0 = [initial.sessionKey("a"), initial.sessionKey("b")] }
    }
    await store.send(.inboxSidebar(.selection(.selectTapped))) { $0.inboxSidebarStatus.selection = InboxSidebarSelection() }
    await store.send(.inboxSidebar(.selection(.changed(["a", "b"])))) { $0.inboxSidebarStatus.selection?.ids = ["a", "b"] }
    #expect(store.state.inboxSidebarSelectionSummary?.allMuted == true)
    await store.send(.inboxSidebar(.selection(.muteTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.$mutedSessionKeys.withLock { $0 = [] }
    }
    #expect(haptics.value == ["selection", "selection", "selection"])
  }

  // MARK: Archive

  @Test func archiveHidesThemAtOnceAndArchivesEachOnTheServer() async {
    let archived = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let initial = state(selecting: ["a", "c", "d"])
    let store = store(initial, haptics: haptics) {
      $0.openCodeClient.archiveSession = { _, id in archived.withValue { $0.append(id) } }
      $0.openCodeClient.viewSession = { _, _, _ in }
    }
    await store.send(.inboxSidebar(.selection(.archiveTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.inboxSidebarStatus.archivedIDs = ["a", "c", "d"]
    }
    #expect(haptics.value == ["tap"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["b"])
    let d = index("d", in: initial)
    await store.receive(\.inboxSidebar.selection.archiveFinished) {
      $0.inboxSidebarStatus.archivedIDs = []
      for id in ["a", "c", "d"] {
        let i = initial.sessions.firstIndex { $0.id == id }!
        $0.sessions[i].archivedMilliseconds = 1_000_000
        $0.locallyViewedMilliseconds[id] = 2_000
        $0.$sessionReadDates.withLock { $0[initial.sessionKey(id)] = initial.sessions[i].updatedAt }
        $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: id)
        $0.markAllReceipts[id] = backup(viewed: initial.sessions[i].viewedMilliseconds)
      }
      $0.sessions[d].viewedMilliseconds = 2_000
    }
    await settleReceipts(store)
    #expect(Set(archived.value) == ["a", "c", "d"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["b"])
  }

  @Test func aPartlyFailedArchiveBringsBackWhatFailedAndSaysHowMany() async {
    let clock = TestClock()
    let haptics = LockIsolated<[String]>([])
    let initial = state(selecting: ["a", "b", "c"])
    let store = store(initial, haptics: haptics) {
      $0.continuousClock = clock
      $0.openCodeClient.archiveSession = { _, id throws(OpenCodeClientError) in
        if id != "a" { throw OpenCodeClientError(message: "Offline") }
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
    }
    await store.send(.inboxSidebar(.selection(.archiveTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.inboxSidebarStatus.archivedIDs = ["a", "b", "c"]
    }
    let a = index("a", in: initial)
    await store.receive(\.inboxSidebar.selection.archiveFinished) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.inboxSidebarStatus.archiveError = "Couldn’t archive 2 sessions. Offline"
      $0.sessions[a].archivedMilliseconds = 1_000_000
      $0.locallyViewedMilliseconds["a"] = 2_000
      $0.$sessionReadDates.withLock { $0[initial.sessionKey("a")] = Date(timeIntervalSince1970: 500) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "a")
      $0.markAllReceipts["a"] = backup(viewed: 2_000)
    }
    await store.receive(\.catchUp.markAllReceiptResponse) { $0.markAllReceipts = [:] }
    #expect(haptics.value == ["tap", "error"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["b", "d", "c"])
    await clock.advance(by: .seconds(3))
    await store.receive(\.inboxSidebar.archiveErrorCleared) { $0.inboxSidebarStatus.archiveError = nil }
  }

  @Test func oneFailedArchiveNamesTheSession() async {
    let clock = TestClock()
    let store = store(state(selecting: ["c"])) {
      $0.continuousClock = clock
      $0.openCodeClient.archiveSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await store.send(.inboxSidebar(.selection(.archiveTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.inboxSidebarStatus.archivedIDs = ["c"]
    }
    await store.receive(\.inboxSidebar.selection.archiveFinished) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.inboxSidebarStatus.archiveError = "Couldn’t archive “Title c”. Offline"
    }
    await clock.advance(by: .seconds(3))
    await store.receive(\.inboxSidebar.archiveErrorCleared) { $0.inboxSidebarStatus.archiveError = nil }
  }

  // MARK: Delete

  @Test func deletingOneAsksInTheDrawersWords() async {
    let initial = state(selecting: ["c"])
    let store = store(initial)
    await store.send(.inboxSidebar(.selection(.deleteTapped))) {
      $0.inboxSidebarStatus.selection = nil
      $0.pendingDeletion = initial.sessions[index("c", in: initial)]
    }
  }

  @Test func deletingSeveralAsksOnceAndCancelKeepsTheSelection() async {
    let haptics = LockIsolated<[String]>([])
    let store = store(state(selecting: ["a", "c", "gone"]), haptics: haptics)
    await store.send(.inboxSidebar(.selection(.deleteTapped))) {
      // Only what's still listed is asked about.
      $0.inboxSidebarStatus.selection = InboxSidebarSelection(ids: ["a", "c"], isConfirmingDelete: true)
    }
    #expect(store.state.presentsOverHome)
    await store.send(.inboxSidebar(.selection(.deleteCancelled))) {
      $0.inboxSidebarStatus.selection?.isConfirmingDelete = false
    }
    // Confirming after cancelling deletes nothing.
    await store.send(.inboxSidebar(.selection(.deleteConfirmed))) { $0.persistSnapshot(at: Self.snapshotDate) }
    #expect(store.state.inboxSidebarStatus.selection == InboxSidebarSelection(ids: ["a", "c"]))
    #expect(haptics.value == [])
  }

  @Test func confirmingDeletesThemAllWithOneConfirmHaptic() async {
    let deleted = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let initial = state(selecting: ["a", "c"])
    let store = store(initial, haptics: haptics) {
      $0.openCodeClient.deleteSession = { _, id in deleted.withValue { $0.append(id) } }
      $0.shareInbox.removeSuggestions = { _, _ in }
    }
    await store.send(.inboxSidebar(.selection(.deleteTapped))) {
      $0.inboxSidebarStatus.selection?.isConfirmingDelete = true
    }
    await store.send(.inboxSidebar(.selection(.deleteConfirmed))) {
      $0.inboxSidebarStatus.selection = nil
      $0.sessions.removeAll { $0.id == "a" || $0.id == "c" }
      $0.recentlyDeletedIDs = ["a", "c"]
      $0.persistSnapshot(at: Self.snapshotDate)
    }
    #expect(haptics.value == ["confirm"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["b", "d"])
    await store.receive(\.inboxSidebar.selection.deleteFinished) {
      $0.purgeSession("a")
      $0.purgeSession("c")
      $0.persistSnapshot(at: Self.snapshotDate)
    }
    #expect(Set(deleted.value) == ["a", "c"])
  }

  @Test func aPartlyFailedDeleteRestoresWhatFailedInPlace() async {
    let clock = TestClock()
    let haptics = LockIsolated<[String]>([])
    let initial = state(selecting: ["a", "b", "c"])
    let store = store(initial, haptics: haptics) {
      $0.continuousClock = clock
      $0.openCodeClient.deleteSession = { _, id throws(OpenCodeClientError) in
        if id != "b" { throw OpenCodeClientError(message: "Offline") }
      }
      $0.shareInbox.removeSuggestions = { _, _ in }
    }
    await store.send(.inboxSidebar(.selection(.deleteTapped))) {
      $0.inboxSidebarStatus.selection?.isConfirmingDelete = true
    }
    await store.send(.inboxSidebar(.selection(.deleteConfirmed))) {
      $0.inboxSidebarStatus.selection = nil
      $0.sessions.removeAll { ["a", "b", "c"].contains($0.id) }
      $0.recentlyDeletedIDs = ["a", "b", "c"]
      $0.persistSnapshot(at: Self.snapshotDate)
    }
    await store.receive(\.inboxSidebar.selection.deleteFinished) {
      $0.purgeSession("b")
      // Back where each was.
      $0.sessions = initial.sessions.filter { $0.id != "b" }
      $0.recentlyDeletedIDs = ["b"]
      $0.deletionError = "Couldn’t delete 2 sessions. Offline"
      $0.persistSnapshot(at: Self.snapshotDate)
    }
    #expect(haptics.value == ["confirm", "error"])
    await clock.advance(by: .seconds(3))
    await store.receive(\.clearDeletionError) { $0.deletionError = nil }
  }

  // MARK: Bulk requests

  @Test func bulkRequestsRunFourAtATimeAndReportEachFailure() async {
    let running = LockIsolated(0)
    let most = LockIsolated(0)
    let ids = (1...10).map { "s\($0)" }
    let failures = await InboxSidebarFeature.eachSession(ids) { id throws(OpenCodeClientError) in
      running.withValue { $0 += 1 }
      most.withValue { $0 = max($0, running.value) }
      for _ in 0..<5 { await Task.yield() }
      running.withValue { $0 -= 1 }
      if id == "s3" || id == "s8" { throw OpenCodeClientError(message: "Offline") }
    }
    #expect(Set(failures.keys) == ["s3", "s8"])
    #expect(most.value <= InboxSidebarFeature.bulkConcurrency)
    #expect(running.value == 0)
  }
}
