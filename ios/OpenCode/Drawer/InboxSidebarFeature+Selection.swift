import ComposableArchitecture
import Foundation

/// The Inbox Sidebar's selection (experimental; Android's drawer selection,
/// opencode-android #55, adapted to iOS). Select in the header puts the list
/// in edit mode: a tap ticks a session, the header reads “N Selected” with
/// Cancel Selection, and the footer becomes the selection's actions: Mark as
/// Read (or Unread), Archive, Delete (“Delete N Sessions?” asks once), and
/// More with Select All and Mute. Each action ends the selection, as Cancel,
/// Escape and closing the drawer do. Nil while not selecting.
@ObservableState
struct InboxSidebarSelection: Equatable {
  var ids: Set<String> = []
  /// Delete asks first when several sessions are selected.
  var isConfirmingDelete = false
}

/// What the selection's bar shows: the count, and which way Read and Mute go.
nonisolated struct InboxSidebarSelectionSummary: Equatable, Sendable {
  var count = 0
  /// Sessions the inbox lists, for Select All or Deselect All.
  var total = 0
  /// Any selected session is unread: Mark as Read, else Mark as Unread.
  var anyUnread = false
  /// Every selected session is muted: Unmute, else Mute.
  var allMuted = false

  var allSelected: Bool { total > 0 && count == total }
}

extension InboxSidebarFeature {
  /// Requests a bulk action keeps in flight at once.
  nonisolated static let bulkConcurrency = 4
  /// One retry window for a whole bulk action: each request keeps its
  /// route's rules and retries within what's left of it.
  nonisolated static let bulkRetryBudget: Duration = .seconds(30)

  nonisolated struct BulkFailure: Equatable, Sendable {
    var sessionID: String
    var title: String
    var error: OpenCodeClientError
  }

  struct DeletionFailure: Equatable, Sendable {
    var backup: HomeFeature.DeletionBackup
    var error: OpenCodeClientError
  }

  @CasePathable
  enum SelectionAction: Equatable {
    case selectTapped
    /// Cancel Selection, Escape or VoiceOver's escape.
    case cancelTapped
    /// The drawer shut: the selection ends quietly.
    case ended
    /// The list's selection, as ticked.
    case changed(Set<String>)
    case selectAllTapped
    /// Mark as Read, or Mark as Unread when none is unread.
    case readTapped
    /// Mute, or Unmute when all are muted.
    case muteTapped
    case archiveTapped
    /// One session asks in the drawer's words; several ask once.
    case deleteTapped
    case deleteConfirmed
    case deleteCancelled
    case archiveFinished(archived: [String], failed: [BulkFailure])
    case deleteFinished(deleted: [String], failed: [DeletionFailure])
  }

  /// The selection itself. Its actions, which need Home's sessions, are
  /// Home's (`HomeFeature.reduceInboxSelection`), reduced first.
  func reduceSelection(into state: inout State, action: SelectionAction) -> Effect<Action> {
    switch action {
    case .selectTapped:
      guard state.status.selection == nil else { return .none }
      state.status.selection = InboxSidebarSelection()
      return .none

    case .cancelTapped:
      guard state.status.selection != nil else { return .none }
      state.status.selection = nil
      haptics.play(.cancel)
      return .none

    case .ended:
      guard state.status.selection != nil else { return .none }
      state.status.selection = nil
      return .none

    case let .changed(ids):
      guard let selection = state.status.selection, selection.ids != ids else { return .none }
      state.status.selection?.ids = ids
      haptics.play(.selection)
      return .none

    case .deleteCancelled:
      guard state.status.selection?.isConfirmingDelete == true else { return .none }
      state.status.selection?.isConfirmingDelete = false
      return .none

    case let .archiveFinished(archived, failures):
      for id in archived { state.status.archivedIDs.remove(id) }
      for failure in failures { state.status.archivedIDs.remove(failure.sessionID) }
      guard let first = failures.first else { return .none }
      AppLog.network.notice("Bulk archive failed count=\(failures.count) of=\(archived.count + failures.count): \(first.error.logSummary)")
      let message = failures.count == 1
        ? "Couldn’t archive “\(first.title)”. \(first.error.message)"
        : "Couldn’t archive \(failures.count) sessions. \(first.error.message)"
      return failed(&state, message)

    case .selectAllTapped, .readTapped, .muteTapped, .archiveTapped, .deleteTapped, .deleteConfirmed, .deleteFinished:
      return .none
    }
  }

  /// Runs `operation` for each session, `bulkConcurrency` at a time, on one
  /// retry budget. Returns the failures by session ID.
  nonisolated static func eachSession(
    _ ids: [String],
    _ operation: @escaping @Sendable (String) async throws(OpenCodeClientError) -> Void
  ) async -> [String: OpenCodeClientError] {
    await NetworkRetry.$budget.withValue(RetryBudget(bulkRetryBudget)) {
      await withTaskGroup(of: (String, OpenCodeClientError?).self) { group in
        func start(_ id: String) {
          group.addTask {
            do throws(OpenCodeClientError) {
              try await operation(id)
              return (id, nil)
            } catch {
              return (id, error)
            }
          }
        }
        var waiting = ids.makeIterator()
        for _ in 0..<bulkConcurrency {
          guard let id = waiting.next() else { break }
          start(id)
        }
        var failures: [String: OpenCodeClientError] = [:]
        while let (id, error) = await group.next() {
          if let error { failures[id] = error }
          if let next = waiting.next() { start(next) }
        }
        return failures
      }
    }
  }
}

extension HomeFeature {
  func reduceInboxSelection(into state: inout State, action: InboxSidebarFeature.SelectionAction) -> Effect<Action> {
    switch action {
    case .selectAllTapped:
      guard let selection = state.inboxSidebarStatus.selection else { return .none }
      let all = Set(state.inboxSidebarSessions().map(\.id))
      let next: Set<String> = selection.ids.isSuperset(of: all) ? [] : all
      guard next != selection.ids else { return .none }
      state.inboxSidebarStatus.selection?.ids = next
      haptics.play(.selection)
      return .none

    case .readTapped:
      let selected = state.inboxSidebarSelectedSessions()
      guard !selected.isEmpty else { return .none }
      state.inboxSidebarStatus.selection = nil
      haptics.play(.selection)
      let status = state.statusSnapshot()
      let unread = selected.filter { status.isUnread($0) }
      guard unread.isEmpty else { return markReadTogether(unread, &state) }
      for session in selected { state.markUnreadLocally(session) }
      // Receipts still in flight would otherwise mark them read again.
      return .merge(selected.map { .cancel(id: CancelID.viewReceipt($0.id)) })

    case .muteTapped:
      let selected = state.inboxSidebarSelectedSessions()
      guard !selected.isEmpty else { return .none }
      state.inboxSidebarStatus.selection = nil
      haptics.play(.selection)
      let status = state.statusSnapshot()
      let keys = selected.map { state.sessionKey($0.id) }
      if selected.allSatisfy({ status.isMuted($0.id) }) {
        state.$mutedSessionKeys.withLock { $0.subtract(keys) }
      } else {
        state.$mutedSessionKeys.withLock { $0.formUnion(keys) }
      }
      // Muted cards leave the stack unless one is on screen.
      state.reconcileCatchUp()
      return .none

    case .archiveTapped:
      let selected = state.inboxSidebarSelectedSessions()
      guard !selected.isEmpty else { return .none }
      state.inboxSidebarStatus.selection = nil
      state.inboxSidebarStatus.archiveError = nil
      state.inboxSidebarStatus.archivedIDs.formUnion(selected.map(\.id))
      haptics.play(.tap)
      AppLog.network.info("bulk archive count=\(selected.count)")
      let targets = selected.map { (id: $0.id, title: $0.title) }
      let server = state.server
      let client = openCodeClient
      return .merge(
        .cancel(id: InboxSidebarFeature.CancelID.archiveError),
        .run { send in
          let failures = await InboxSidebarFeature.eachSession(targets.map(\.id)) { id throws(OpenCodeClientError) in
            try await client.archiveSession(server, id)
          }
          let archived = targets.map(\.id).filter { failures[$0] == nil }
          let failed = targets.compactMap { target in
            failures[target.id].map { InboxSidebarFeature.BulkFailure(sessionID: target.id, title: target.title, error: $0) }
          }
          await send(.inboxSidebar(.selection(.archiveFinished(archived: archived, failed: failed))))
        }
        .cancellable(id: InboxSidebarFeature.CancelID.bulkArchive)
      )

    case let .archiveFinished(archived, _):
      // As `archiveConfirmed` does for one, with the receipts a few at a time.
      let archivedAt = Int64(now.timeIntervalSince1970 * 1_000)
      var confirmed: [OpenCodeSession] = []
      for id in archived {
        guard let index = state.sessions.firstIndex(where: { $0.id == id }) else { continue }
        state.sessions[index].archivedMilliseconds = archivedAt
        state.inboxSidebarStatus.archived.insert(state.sessions[index])
        confirmed.append(state.sessions[index])
      }
      guard !confirmed.isEmpty else { return .none }
      return markReadTogether(confirmed, &state)

    case .deleteTapped:
      let selected = state.inboxSidebarSelectedSessions()
      guard let first = selected.first else { return .none }
      guard selected.count > 1 else {
        state.inboxSidebarStatus.selection = nil
        return reduceDrawer(into: &state, action: .deleteSessionTapped(first.id))
      }
      state.inboxSidebarStatus.selection?.ids = Set(selected.map(\.id))
      state.inboxSidebarStatus.selection?.isConfirmingDelete = true
      state.deletionError = nil
      return .none

    case .deleteConfirmed:
      guard state.inboxSidebarStatus.selection?.isConfirmingDelete == true else { return .none }
      return deleteSelected(&state)

    case let .deleteFinished(deleted, failures):
      for id in deleted { state.purgeSession(id) }
      if !deleted.isEmpty { shareInbox.removeSuggestions(state.server.persistenceID, deleted) }
      guard let first = failures.first else { return .none }
      AppLog.network.notice("Bulk delete failed count=\(failures.count) of=\(deleted.count + failures.count): \(first.error.logSummary)")
      // Back in the order they left, so each lands where it was.
      for failure in failures.reversed() {
        state.recentlyDeletedIDs.remove(failure.backup.session.id)
        restoreSession(&state, from: failure.backup)
      }
      state.deletionError = failures.count == 1
        ? "Couldn’t delete “\(first.backup.session.title)”. \(first.error.message)"
        : "Couldn’t delete \(failures.count) sessions. \(first.error.message)"
      haptics.play(.error)
      return .run { send in
        try await clock.sleep(for: .seconds(3))
        await send(.clearDeletionError)
      }
      .cancellable(id: CancelID.deletionError, cancelInFlight: true)

    case .selectTapped, .cancelTapped, .ended, .changed, .deleteCancelled:
      return .none
    }
  }

  /// Several sessions leave at once, as one Delete each would take them,
  /// and are deleted a few at a time.
  private func deleteSelected(_ state: inout State) -> Effect<Action> {
    let selected = state.inboxSidebarSelectedSessions()
    state.inboxSidebarStatus.selection = nil
    let backups = selected.compactMap { hideSession(&state, session: $0) }
    guard !backups.isEmpty else { return .none }
    state.deletionError = nil
    haptics.play(.confirm)
    AppLog.network.info("bulk delete count=\(backups.count)")
    let ids = backups.map(\.session.id)
    var cancelSelected = backups.contains { $0.replacementDraftID != nil }
    if let fetch = state.selectedTranscriptFetch, ids.contains(fetch.sessionID) {
      state.selectedTranscriptFetch = nil
      cancelSelected = true
    }
    let server = state.server
    let client = openCodeClient
    let deletion = Effect<Action>.run { send in
      let failures = await InboxSidebarFeature.eachSession(ids) { id throws(OpenCodeClientError) in
        try await client.deleteSession(server, id)
      }
      let deleted = ids.filter { failures[$0] == nil }
      let failed = backups.compactMap { backup in
        failures[backup.session.id].map { InboxSidebarFeature.DeletionFailure(backup: backup, error: $0) }
      }
      await send(.inboxSidebar(.selection(.deleteFinished(deleted: deleted, failed: failed))))
    }
    .cancellable(id: CancelID.bulkDelete)
    return .merge(
      .cancel(id: CancelID.prefetch),
      cancelSelected ? .cancel(id: CancelID.selectedTranscript) : .none,
      deletion
    )
  }

  /// Reads `sessions` locally at once and sends their receipts a few at a
  /// time; a receipt the server refuses puts its session back (Catch Up's
  /// Mark All as Read and the selection's Mark as Read).
  func markReadTogether(_ sessions: [OpenCodeSession], _ state: inout State) -> Effect<Action> {
    var receipts: [(sessionID: String, idle: Int64)] = []
    var backups: [String: ReadBackup] = [:]
    for session in sessions {
      if let idle = session.idleMilliseconds {
        backups[session.id] = state.readBackup(session, idle: idle)
        receipts.append((session.id, idle))
      }
      state.markReadLocally(session)
      state.clearUnseenBaseline(for: session.id)
    }
    state.markAllReceipts.merge(backups) { _, new in new }
    state.reconcileCatchUp()
    return CatchUpFeature.acknowledgeViews(
      receipts,
      server: state.server,
      openCodeClient: openCodeClient
    )
    .map(Action.catchUp)
  }
}

extension HomeFeature.State {
  /// The sessions the Inbox Sidebar lists: the drawer's, less archived ones
  /// and archives in flight.
  func inboxSidebarSessions() -> [OpenCodeSession] {
    let archiving = inboxSidebarStatus.archivedIDs
    return visibleSessions.filter { !$0.isArchived && !archiving.contains($0.id) }
  }

  /// The selected sessions the inbox still lists, in its sessions' order.
  func inboxSidebarSelectedSessions() -> [OpenCodeSession] {
    guard let ids = inboxSidebarStatus.selection?.ids, !ids.isEmpty else { return [] }
    return inboxSidebarSessions().filter { ids.contains($0.id) }
  }

  /// The bar's count and labels; nil while not selecting.
  var inboxSidebarSelectionSummary: InboxSidebarSelectionSummary? {
    guard let ids = inboxSidebarStatus.selection?.ids else { return nil }
    let listed = inboxSidebarSessions()
    let selected = listed.filter { ids.contains($0.id) }
    let status = statusSnapshot()
    return InboxSidebarSelectionSummary(
      count: selected.count,
      total: listed.count,
      anyUnread: selected.contains { status.isUnread($0) },
      allMuted: !selected.isEmpty && selected.allSatisfy { status.isMuted($0.id) }
    )
  }
}
