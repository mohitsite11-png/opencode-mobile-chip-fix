import ComposableArchitecture
import SwiftUI

/// Inbox Sidebar (experimental, docs/experiments.md): the drawer's sessions
/// as an inbox in a plain `List`, one item per session. Tapping opens the
/// session; swipes Mark as Read and Archive; a hold opens the drawer row's
/// menu (`SessionRowMenu`), without Pin. While the server has archived
/// sessions, an Archived row under Catch Up opens their page
/// (`ArchivedSessionsPage`). Select puts the list in edit mode, where a tap
/// ticks a session (`InboxSidebarSelection`).
struct InboxSidebarList: View {
  let store: StoreOf<HomeFeature>
  let selectedSessionID: String?
  /// The drawer shows: ages tick each minute only then.
  let isVisible: Bool
  let headerScroll: DrawerHeaderScrollState
  let select: (String) -> Void
  let openCatchUp: () -> Void

  var body: some View {
    let rows = store.state.inboxSidebarRows()
    let catchUpCount = store.state.catchUpSessions.count
    let archivedCount = store.state.inboxSidebarArchivedCount
    let selecting = store.inboxSidebarStatus.selection != nil
    TimelineView(InboxSidebarClock(isPaused: !isVisible)) { context in
      List(selection: selection) {
        if let error = store.inboxSidebarStatus.archiveError ?? store.deletionError {
          Text(error)
            .font(.footnote)
            .foregroundStyle(.red)
            .listRowBackground(Color.clear)
        }
        if catchUpCount > 0 {
          Button(action: openCatchUp) {
            HStack {
              Label("Catch Up", systemImage: "rectangle.stack")
                .foregroundStyle(.primary)
              Spacer()
              Text(catchUpCount, format: .number)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
          }
          .listRowBackground(Color.clear)
          .disabled(selecting)
          .opacity(selecting ? 0.4 : 1)
          .accessibilityValue(catchUpCount == 1 ? "1 session" : "\(catchUpCount) sessions")
          .accessibilityIdentifier("inbox-catch-up")
        }
        if let archivedCount {
          InboxSidebarArchivedRow(count: archivedCount) {
            store.send(.inboxSidebar(.archived(.pageShown(true))))
          }
          .disabled(selecting)
          .opacity(selecting ? 0.4 : 1)
        }
        ForEach(rows) { row in
          Button { select(row.id) } label: {
            InboxSidebarRowView(row: row, now: context.date)
          }
          .tag(row.id)
          .listRowBackground(row.id == selectedSessionID && !selecting ? Color.primary.opacity(0.08) : Color.clear)
          .contextMenu { if !selecting { InboxSidebarRowMenu(store: store, sessionID: row.id) } }
          .swipeActions(edge: .leading) {
            if row.unread {
              Button("Mark as Read", systemImage: "envelope.open") {
                store.send(.markRead(row.id))
              }
              .tint(.blue)
            }
          }
          .swipeActions(edge: .trailing) {
            Button("Archive", systemImage: "archivebox") {
              store.send(.inboxSidebar(.archiveTapped(sessionID: row.id, title: row.title)))
            }
            .tint(.indigo)
          }
          .accessibilityIdentifier("inbox-row-\(row.id)")
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .environment(\.editMode, editMode)
      .overlay {
        if rows.isEmpty, store.snapshotLoaded {
          ContentUnavailableView("No Sessions", systemImage: "tray")
        }
      }
    }
    .accessibilityAction(.escape) {
      if selecting { store.send(.inboxSidebar(.selection(.cancelTapped))) }
    }
    // Each visit reads the archived list again, so the row's count follows
    // archiving on other clients.
    .onChange(of: isVisible, initial: true) { _, visible in
      if visible { store.send(.inboxSidebar(.archived(.listRequested))) }
    }
    .onScrollGeometryChange(for: CGFloat.self) { geometry in
      geometry.contentOffset.y + geometry.contentInsets.top
    } action: { _, scrolled in
      let fade = max(DrawerTunables.fade.value, 1)
      headerScroll.update((min(max(scrolled, 0), fade) * 2).rounded() / 2)
    }
  }
}

extension InboxSidebarList {
  /// Edit mode while selecting, the reducer's to decide.
  private var editMode: Binding<EditMode> {
    Binding(
      get: { store.inboxSidebarStatus.selection != nil ? .active : .inactive },
      set: { if $0 == .inactive { store.send(.inboxSidebar(.selection(.ended))) } }
    )
  }

  /// The ticked sessions while selecting; nothing is selectable otherwise.
  private var selection: Binding<Set<String>> {
    Binding(
      get: { store.inboxSidebarStatus.selection?.ids ?? [] },
      set: { store.send(.inboxSidebar(.selection(.changed($0)))) }
    )
  }
}

/// A row's hold menu: the drawer's, less Pin (the inbox has no pins).
private struct InboxSidebarRowMenu: View {
  let store: StoreOf<HomeFeature>
  let sessionID: String

  var body: some View {
    let state = store.state
    if let session = state.sessions.first(where: { $0.id == sessionID })
      ?? state.sessionPages.search?.results.first(where: { $0.id == sessionID }) {
      SessionRowMenuItems(menu: SessionRowMenu(store: store, session: session, isPinned: nil))
    }
  }
}

/// The rows' ages: every minute while the drawer shows, still while it's
/// hidden. Showing again starts from now, so the ages are current.
struct InboxSidebarClock: TimelineSchedule, Equatable {
  var isPaused: Bool

  func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
    guard !isPaused else { return AnyIterator(CollectionOfOne(startDate).makeIterator()) }
    var minutes = EveryMinuteTimelineSchedule().entries(from: startDate, mode: mode).makeIterator()
    return AnyIterator { minutes.next() }
  }
}

struct InboxSidebarRowView: View {
  let row: InboxSidebarRow
  let now: Date

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Circle()
        .fill(row.unread ? Color.accentColor : .clear)
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline) {
          Text(row.title)
            .font(.body.weight(row.unread ? .semibold : .regular))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Spacer(minLength: 8)
          Text(InboxSidebarRow.age(of: row.updatedAt, now: now))
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        if let project = row.project {
          Text(project)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        lastLine
      }
    }
    .padding(.vertical, 2)
    .contentShape(.rect)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(row.title)
    .accessibilityValue(accessibilityValue)
  }

  @ViewBuilder private var lastLine: some View {
    switch row.line {
    case .needsInput:
      HStack(spacing: 4) {
        Image(systemName: "exclamationmark.circle.fill")
          .foregroundStyle(.orange)
        Text("Needs your input")
          .foregroundStyle(.primary)
      }
      .font(.subheadline.weight(.medium))
    case .working:
      Text("Working")
        .font(.subheadline)
        .foregroundStyle(.secondary)
    case let .reply(text):
      Text(text)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(2)
    case .none:
      EmptyView()
    }
  }

  private var accessibilityValue: String {
    var parts: [String] = []
    if let project = row.project { parts.append(project) }
    switch row.line {
    case .needsInput: parts.append("Needs your input")
    case .working: parts.append("Working")
    case let .reply(text): parts.append(text)
    case .none: break
    }
    if row.unread { parts.append("Unread") }
    parts.append(InboxSidebarRow.age(of: row.updatedAt, now: now))
    return parts.joined(separator: ", ")
  }
}
