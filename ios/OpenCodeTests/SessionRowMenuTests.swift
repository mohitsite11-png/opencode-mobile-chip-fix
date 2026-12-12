import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The session rows' press-and-hold menu (`SessionRowMenu`), shared by the
/// drawer and the Inbox Sidebar, and its Archive; the session header's
/// Archive; the drawer's Archived row.
@MainActor
struct SessionRowMenuTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let session = OpenCodeSession(
    id: "ses_a", title: "Audit fixes", projectID: "p", directory: "/project",
    updatedAt: Date(timeIntervalSince1970: 500), idleMilliseconds: 2_000, viewedMilliseconds: 2_000
  )
  private let other = OpenCodeSession(
    id: "ses_b", title: "Other", projectID: "p", directory: "/project",
    updatedAt: Date(timeIntervalSince1970: 400), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
  )

  private func home() -> HomeFeature.State {
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [OpenCodeProject(id: "p", name: "opencode", directory: "/project")], sessions: [session, other], activeSessionIDs: [])
    )
    state.hasConnected = true
    return state
  }

  private func list(_ state: HomeFeature.State) -> DrawerListModel {
    let inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    return DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
  }

  private func rows(_ state: HomeFeature.State) -> [DrawerListItem] {
    (list(state).sections[.pinned] ?? []) + (list(state).sections[.recents] ?? [])
  }

  // MARK: The menu

  /// Archive sits after Hide and before Delete, and isn't destructive; the
  /// Inbox Sidebar (no pins) leaves Pin out; Multiple Windows leads.
  @Test func oneMenuForBothListsWithArchiveBeforeDelete() {
    let state = home()
    #expect(state.sessionRowMenu(other, isPinned: false, opensWindows: false) == [[
      .pin(isPinned: false), .read(isUnread: true), .mute(isMuted: false), .hide(isHidden: false), .archive, .delete,
    ]])
    #expect(state.sessionRowMenu(session, isPinned: nil, opensWindows: false) == [[
      .read(isUnread: false), .mute(isMuted: false), .hide(isHidden: false), .archive, .delete,
    ]])
    #expect(state.sessionRowMenu(session, isPinned: true, opensWindows: true) == [
      [.openInNewWindow],
      [.pin(isPinned: true), .read(isUnread: false), .mute(isMuted: false), .hide(isHidden: false), .archive, .delete],
    ])
    #expect(SessionRowMenuItem.archive.title == "Archive")
    #expect(SessionRowMenuItem.archive.systemImage == "archivebox")
    #expect(!SessionRowMenuItem.archive.isDestructive)
    #expect(SessionRowMenuItem.delete.isDestructive)
    #expect(SessionRowMenuItem.archive.action(for: session) == .inboxSidebar(.archiveTapped(sessionID: "ses_a", title: "Audit fixes")))
    #expect(SessionRowMenuItem.delete.action(for: session) == .deleteSessionTapped("ses_a"))
    #expect(SessionRowMenuItem.read(isUnread: true).action(for: other) == .markRead("ses_b"))
    #expect(SessionRowMenuItem.openInNewWindow.action(for: session) == nil)
  }

  /// The menu's Archive: the row leaves the drawer at once, the server
  /// archives it, and it stays gone.
  @Test func menuArchiveArchivesOnTheServerAndRemovesTheRow() async {
    let archived = LockIsolated<[String]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, id in archived.withValue { $0.append(id) } }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    #expect(rows(store.state).contains(.session("ses_a")))
    await store.send(SessionRowMenuItem.archive.action(for: session)!) {
      $0.inboxSidebarStatus.archivedIDs = ["ses_a"]
    }
    #expect(!rows(store.state).contains(.session("ses_a")))
    #expect(!store.state.visibleSessions.contains { $0.id == "ses_a" })
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.sessions[0].archivedMilliseconds = 1_000_000
      $0.$sessionReadDates.withLock { $0["\(server.persistenceID)|ses_a"] = Date(timeIntervalSince1970: 500) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "ses_a")
      $0.locallyViewedMilliseconds["ses_a"] = 2_000
    }
    #expect(archived.value == ["ses_a"])
    #expect(!rows(store.state).contains(.session("ses_a")))
    #expect(rows(store.state).contains(.session("ses_b")))
    await store.finish()
  }

  /// A refused archive puts the row back and says so above the list.
  @Test func aFailedMenuArchiveRestoresTheRowWithANotice() async {
    let clock = TestClock()
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.archiveSession = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    await store.send(SessionRowMenuItem.archive.action(for: session)!) {
      $0.inboxSidebarStatus.archivedIDs = ["ses_a"]
    }
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.inboxSidebarStatus.archiveError = "Couldn’t archive “Audit fixes”. Offline"
    }
    let model = list(store.state)
    #expect(rows(store.state).contains(.session("ses_a")))
    #expect(model.sections[.top]?.contains(.deletionError) == true)
    #expect(model.deletionError == "Couldn’t archive “Audit fixes”. Offline")
    await clock.advance(by: .seconds(3))
    await store.receive(\.inboxSidebar.archiveErrorCleared) {
      $0.inboxSidebarStatus.archiveError = nil
    }
    #expect(list(store.state).sections[.top]?.contains(.deletionError) == false)
  }

  /// Archiving the Open at Launch session lets it go back to what it
  /// replaced, as deleting it does.
  @Test func archivingTheOpenAtLaunchSessionClearsIt() async {
    var state = home()
    let serverID = server.persistenceID
    state.$openAtLaunchChoices.withLock { $0[serverID] = .session("ses_a", unchecked: .newSession) }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, _ in }
      $0.openCodeClient.viewSession = { _, _, _ in }
    }
    store.exhaustivity = .off
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "ses_b", title: "Other")))
    await store.receive(\.inboxSidebar.archiveResponse)
    #expect(store.state.openAtLaunch == .session("ses_a", unchecked: .newSession))
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "ses_a", title: "Audit fixes")))
    await store.receive(\.inboxSidebar.archiveResponse)
    #expect(store.state.openAtLaunch == .newSession)
    #expect(store.state.openAtLaunchTitle == nil)
    await store.finish()
    store.state.$openAtLaunchChoices.withLock { $0[serverID] = nil }
  }

  // MARK: The session header

  /// The header's ⋯ Archive reaches Home's Archive through the session's
  /// delegate; the open session stays open.
  @Test func theSessionMenuArchivesTheSession() async {
    var state = home()
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "ses_a" }
    state.restoreInitialSession()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, _ in }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.sessionMenu(.archiveTapped))))
    await store.receive(\.sessionDetail.presented.delegate.archiveSession, "ses_a")
    await store.receive(\.inboxSidebar.archiveTapped)
    await store.receive(\.inboxSidebar.archiveResponse)
    #expect(store.state.sessions.first { $0.id == "ses_a" }?.isArchived == true)
    #expect(store.state.sessionDetail?.session?.id == "ses_a")
    await store.skipInFlightEffects()
    store.state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = nil }
  }

  // MARK: The drawer's Archived row

  /// After the last row once every page is read, never while searching or
  /// while more can load.
  @Test func theDrawerEndsWithTheArchivedRow() {
    var state = home()
    #expect(list(state).sections[.recents]?.last == .archived)
    state.sessionPages.older.next = "cursor"
    #expect(list(state).sections[.recents]?.last == .footer)
    #expect(list(state).sections[.recents]?.contains(.archived) == false)
    state.sessionPages.older.next = nil
    state.search = "Audit"
    #expect(list(state).sections[.recents]?.contains(.archived) == false)
    state.search = ""
    state.sessions = []
    #expect(list(state).sections[.recents] == [.empty, .archived])
  }
}
