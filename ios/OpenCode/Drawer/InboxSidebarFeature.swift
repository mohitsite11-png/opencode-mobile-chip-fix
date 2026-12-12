import ComposableArchitecture
import Foundation

/// Inbox Sidebar (experimental): the drawer as an inbox, one item per
/// session, sorted Needs your input, then unread, then newest. Rows come from
/// Home's state (`HomeFeature.State.inboxSidebarRows`); this reducer owns
/// Archive and the Archived page (`InboxSidebarFeature+Archived.swift`:
/// the server's archived sessions, searched and paged, and Unarchive), which
/// Home doesn't already have, and the selection for bulk actions
/// (`InboxSidebarFeature+Selection.swift`).
@Reducer
struct InboxSidebarFeature {
  @ObservableState
  struct Status: Equatable {
    /// Archives in flight: hidden at once. Once the server confirms, Home
    /// stamps the session's `time.archived` and the ID goes, so snapshots
    /// decide from then on (a session restored on desktop comes back).
    var archivedIDs: Set<String> = []
    /// A failed Archive or Unarchive, for a few seconds.
    var archiveError: String?
    /// The Archived page and the list behind its row.
    var archived = ArchivedSessions()
    /// Selecting sessions for a bulk action (`InboxSidebarFeature+Selection.swift`).
    var selection: InboxSidebarSelection?
  }

  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var status = Status()
  }

  enum Action: Equatable {
    case archiveTapped(sessionID: String, title: String)
    case archiveResponse(sessionID: String, title: String, error: OpenCodeClientError?)
    case archiveErrorCleared
    case archived(ArchivedAction)
    case selection(SelectionAction)
  }

  @Dependency(\.continuousClock) var clock
  @Dependency(\.haptics) var haptics
  @Dependency(\.openCodeClient) var openCodeClient

  nonisolated enum CancelID: Hashable {
    case archive(String)
    case archiveError
    case archivedList
    case archivedSearch
    case unarchive(String)
    case bulkArchive
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .archiveTapped(sessionID, title):
        guard state.status.archivedIDs.insert(sessionID).inserted else { return .none }
        state.status.archiveError = nil
        haptics.play(.tap)
        let server = state.server
        return .merge(
          .cancel(id: CancelID.archiveError),
          .run { send in
            do throws(OpenCodeClientError) {
              try await openCodeClient.archiveSession(server, sessionID)
              await send(.archiveResponse(sessionID: sessionID, title: title, error: nil))
            } catch {
              await send(.archiveResponse(sessionID: sessionID, title: title, error: error))
            }
          }
          .cancellable(id: CancelID.archive(sessionID), cancelInFlight: true)
        )

      case let .archiveResponse(sessionID, title, error):
        state.status.archivedIDs.remove(sessionID)
        guard let error else { return .none }
        AppLog.network.notice("Archive failed: \(error.logSummary)")
        return failed(&state, "Couldn’t archive “\(title)”. \(error.message)")

      case .archiveErrorCleared:
        state.status.archiveError = nil
        return .none

      case let .archived(action):
        return reduceArchived(into: &state, action: action)

      case let .selection(action):
        return reduceSelection(into: &state, action: action)
      }
    }
  }

  /// Shows `message` over the list for a few seconds.
  func failed(_ state: inout State, _ message: String) -> Effect<Action> {
    state.status.archiveError = message
    haptics.play(.error)
    return .run { send in
      try await clock.sleep(for: .seconds(3))
      await send(.archiveErrorCleared)
    }
    .cancellable(id: CancelID.archiveError, cancelInFlight: true)
  }
}

/// One session as the Inbox Sidebar shows it.
nonisolated struct InboxSidebarRow: Equatable, Identifiable, Sendable {
  enum Line: Equatable, Sendable {
    case needsInput
    case working
    /// The latest reply's opening prose, on one line.
    case reply(String)
    case none
  }

  var id: String
  var title: String
  var project: String?
  var line: Line
  var unread: Bool
  var updatedAt: Date
}

extension HomeFeature {
  /// The server archived it: mirror `time.archived` until the next snapshot
  /// replaces it, read it, so it leaves Catch Up and the unread count, and
  /// list it first on the Archived page. Open at Launch lets it go, as for
  /// a deleted session.
  func archiveConfirmed(_ state: inout State, sessionID: String) -> Effect<Action> {
    state.sessionPages.search?.results.removeAll { $0.id == sessionID }
    state.markGone(sessionID)
    if state.isOpenAtLaunch(sessionID) { state.setOpenAtLaunch(state.openAtLaunch.base.choice) }
    guard let index = state.sessions.firstIndex(where: { $0.id == sessionID }) else { return .none }
    state.sessions[index].archivedMilliseconds = Int64(now.timeIntervalSince1970 * 1_000)
    let session = state.sessions[index]
    state.inboxSidebarStatus.archived.insert(session)
    state.markReadLocally(session)
    state.clearUnseenBaseline(for: sessionID)
    return acknowledgeView(session, server: state.server)
  }
}

extension HomeFeature.State {
  var inboxSidebar: InboxSidebarFeature.State {
    get { InboxSidebarFeature.State(server: server, status: inboxSidebarStatus) }
    set { inboxSidebarStatus = newValue.status }
  }

  /// Every listed session except archived ones: Needs your input first, then
  /// unread, then most recent.
  func inboxSidebarRows() -> [InboxSidebarRow] {
    let status = statusSnapshot()
    let rows = inboxSidebarSessions().map { session -> InboxSidebarRow in
      let indicator = status.indicator(for: session)
      let line: InboxSidebarRow.Line = switch indicator {
      case .attention: .needsInput
      case .running: .working
      case .unread, .none:
        cachedTranscriptItems(for: session).flatMap(InboxSidebarRow.replySnippet).map { .reply($0) } ?? .none
      }
      let project = OpenCodeProject.resolved(for: session, in: projects).name
      return InboxSidebarRow(
        id: session.id,
        title: session.title,
        project: project.isEmpty ? nil : project,
        line: line,
        unread: status.isUnread(session) && !status.isMuted(session.id),
        updatedAt: session.updatedAt
      )
    }
    return rows.sorted { a, b in
      let aInput = a.line == .needsInput, bInput = b.line == .needsInput
      if aInput != bInput { return aInput }
      if a.unread != b.unread { return a.unread }
      return a.updatedAt > b.updatedAt
    }
  }
}

extension InboxSidebarRow {
  /// The newest reply's first prose block, flattened to one line.
  static func replySnippet(_ items: [OpenCodeTranscriptItem]) -> String? {
    for item in items.reversed() {
      guard case let .assistantMarkdown(_, blocks, _) = item else { continue }
      for block in blocks {
        switch block.kind {
        case let .paragraph(text), let .listItem(_, _, text), let .numberedItem(_, text),
             let .blockquote(text), let .heading(_, text):
          let line = String(text.characters)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
          if !line.isEmpty { return String(line.prefix(200)) }
        case .code, .table, .image, .pullRequest, .divider, .files, .math, .mermaid:
          continue
        }
      }
    }
    return nil
  }

  /// A short age: “now”, “5m”, “3h”, “2d”, then the date.
  static func age(of date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .autoupdatingCurrent) -> String {
    let seconds = max(now.timeIntervalSince(date), 0)
    switch seconds {
    case ..<60: return String(localized: "now", locale: locale)
    case ..<3_600: return "\(Int(seconds / 60))m"
    case ..<86_400: return "\(Int(seconds / 3_600))h"
    case ..<604_800: return "\(Int(seconds / 86_400))d"
    default:
      var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
      style.locale = locale
      style.calendar = calendar
      style.timeZone = calendar.timeZone
      return date.formatted(style)
    }
  }
}
