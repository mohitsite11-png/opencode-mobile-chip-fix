import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct InboxSidebarTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String, updated: TimeInterval, unread: Bool = false, archived: Int64? = nil) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: 2_000, viewedMilliseconds: unread ? 1_000 : 2_000,
      archivedMilliseconds: archived
    )
  }

  private func reply(_ text: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: "reply", blocks: [
      OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: "x", language: nil))),
      OpenCodeMarkdownBlock(id: 1, kind: .paragraph(AttributedString(text))),
    ])
  }

  private func state() -> HomeFeature.State {
    let sessions = [
      session("read_old", updated: 100),
      session("unread_new", updated: 400, unread: true),
      session("waiting", updated: 50),
      session("working", updated: 300),
      session("newest_read", updated: 500),
      session("archived", updated: 600, unread: true, archived: 1_789_440_124_000),
      session("unread_old", updated: 200, unread: true),
    ]
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(
        projects: [OpenCodeProject(id: "p", name: "opencode", directory: "/project")],
        sessions: sessions,
        activeSessionIDs: ["working"]
      )
    )
    state.attentionSessionIDs = ["waiting"]
    for session in sessions { state.transcriptCache[session.id] = [] }
    state.transcriptCache["newest_read"] = [.userText(id: "ask", text: "Fix it"), reply("Fixed the   login\nflow.")]
    return state
  }

  @Test func needsYourInputThenUnreadThenNewestAndArchivedLeftOut() {
    let rows = state().inboxSidebarRows()
    #expect(rows.map(\.id) == ["waiting", "unread_new", "unread_old", "newest_read", "working", "read_old"])
    #expect(rows.first { $0.id == "waiting" }?.line == .needsInput)
    #expect(rows.first { $0.id == "working" }?.line == .working)
    #expect(rows.first { $0.id == "newest_read" }?.line == .reply("Fixed the login flow."))
    #expect(rows.first { $0.id == "read_old" }?.line == InboxSidebarRow.Line.none)
    #expect(rows.allSatisfy { $0.project == "opencode" })
    #expect(rows.filter(\.unread).map(\.id) == ["unread_new", "unread_old"])
  }

  @Test func markAsReadMovesTheSessionAmongTheReadOnes() async {
    let initial = state()
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    let index = initial.sessions.firstIndex { $0.id == "unread_new" }!
    await store.send(.markRead("unread_new")) {
      $0.sessions[index].viewedMilliseconds = 2_000
      $0.locallyViewedMilliseconds["unread_new"] = 2_000
      $0.$sessionReadDates.withLock { $0[initial.sessionKey("unread_new")] = Date(timeIntervalSince1970: 400) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "unread_new")
    }
    #expect(store.state.inboxSidebarRows().map(\.id) == ["waiting", "unread_old", "newest_read", "unread_new", "working", "read_old"])
    await store.finish()
  }

  @Test func archiveHidesTheSessionAndPatchesTheServer() async {
    let archived = LockIsolated<[String]>([])
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, id in archived.withValue { $0.append(id) } }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    let index = store.state.sessions.firstIndex { $0.id == "newest_read" }!
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "newest_read", title: "newest_read"))) {
      $0.inboxSidebarStatus.archivedIDs = ["newest_read"]
    }
    #expect(!store.state.inboxSidebarRows().map(\.id).contains("newest_read"))
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.sessions[index].archivedMilliseconds = 1_000_000
      $0.locallyViewedMilliseconds["newest_read"] = 2_000
      $0.$sessionReadDates.withLock { $0["\(server.persistenceID)|newest_read"] = Date(timeIntervalSince1970: 500) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: "reply", viewedMilliseconds: 2_000), for: "newest_read")
    }
    #expect(archived.value == ["newest_read"])
    #expect(store.state.inboxSidebarRows().map(\.id) == ["waiting", "unread_new", "unread_old", "working", "read_old"])
    await store.finish()
  }

  @Test func archivingAnUnreadSessionTakesItOutOfCatchUp() async {
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, _ in for await _ in gate.stream { break } }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    #expect(store.state.catchUpSessions.map(\.id) == ["waiting", "unread_new", "unread_old"])
    let index = store.state.sessions.firstIndex { $0.id == "unread_new" }!
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "unread_new", title: "unread_new"))) {
      $0.inboxSidebarStatus.archivedIDs = ["unread_new"]
    }
    // Gone from Catch Up while the request is in flight…
    #expect(store.state.catchUpSessions.map(\.id) == ["waiting", "unread_old"])
    gate.continuation.yield()
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.sessions[index].archivedMilliseconds = 1_000_000
      $0.sessions[index].viewedMilliseconds = 2_000
      $0.locallyViewedMilliseconds["unread_new"] = 2_000
      $0.$sessionReadDates.withLock { $0["\(server.persistenceID)|unread_new"] = Date(timeIntervalSince1970: 400) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "unread_new")
    }
    // …and after: read, so nothing counts it or reopens it.
    #expect(store.state.catchUpSessions.map(\.id) == ["waiting", "unread_old"])
    #expect(!store.state.isUnread(store.state.sessions[index]))
    await store.finish()
  }

  @Test func theServersSnapshotDecidesOnceTheArchiveLands() async {
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, _ in }
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "read_old", title: "read_old")))
    await store.receive(\.inboxSidebar.archiveResponse)
    #expect(store.state.inboxSidebarStatus.archivedIDs.isEmpty)
    #expect(!store.state.inboxSidebarRows().map(\.id).contains("read_old"))

    // The server reports it archived: still hidden, with nothing kept locally.
    var snapshot = OpenCodeHomeSnapshot(projects: store.state.projects, sessions: store.state.sessions, activeSessionIDs: ["working"])
    let index = snapshot.sessions.firstIndex { $0.id == "read_old" }!
    snapshot.sessions[index].archivedMilliseconds = 1_789_440_124_000
    await store.send(.snapshotRefreshed(snapshot))
    #expect(!store.state.inboxSidebarRows().map(\.id).contains("read_old"))

    // Restored on desktop: the next snapshot brings it back.
    snapshot.sessions[index].archivedMilliseconds = nil
    await store.send(.snapshotRefreshed(snapshot))
    #expect(store.state.inboxSidebarRows().map(\.id).contains("read_old"))
    #expect(store.state.inboxSidebarStatus.archivedIDs.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func aSnapshotMidArchiveDoesNotBringItBack() async {
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.archiveSession = { _, _ in for await _ in gate.stream { break } }
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "read_old", title: "read_old")))
    let snapshot = OpenCodeHomeSnapshot(projects: store.state.projects, sessions: store.state.sessions, activeSessionIDs: ["working"])
    await store.send(.snapshotRefreshed(snapshot))
    #expect(!store.state.inboxSidebarRows().map(\.id).contains("read_old"))
    await store.skipInFlightEffects()
  }

  @Test func aFailedArchiveBringsTheSessionBackWithAnError() async {
    let clock = TestClock()
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.archiveSession = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "working", title: "Working title"))) {
      $0.inboxSidebarStatus.archivedIDs = ["working"]
    }
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.inboxSidebarStatus.archiveError = "Couldn’t archive “Working title”. Offline"
    }
    #expect(store.state.inboxSidebarRows().contains { $0.id == "working" })
    await clock.advance(by: .seconds(3))
    await store.receive(\.inboxSidebar.archiveErrorCleared) {
      $0.inboxSidebarStatus.archiveError = nil
    }
  }

  @Test func aSecondSwipeWhileArchivingDoesNothing() async {
    let clock = TestClock()
    let requests = LockIsolated(0)
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.openCodeClient.archiveSession = { _, _ in
        requests.withValue { $0 += 1 }
        try? await clock.sleep(for: .seconds(1))
      }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    let index = store.state.sessions.firstIndex { $0.id == "read_old" }!
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "read_old", title: "read_old"))) {
      $0.inboxSidebarStatus.archivedIDs = ["read_old"]
    }
    await store.send(.inboxSidebar(.archiveTapped(sessionID: "read_old", title: "read_old")))
    await clock.advance(by: .seconds(1))
    await store.receive(\.inboxSidebar.archiveResponse) {
      $0.inboxSidebarStatus.archivedIDs = []
      $0.sessions[index].archivedMilliseconds = 1_000_000
      $0.locallyViewedMilliseconds["read_old"] = 2_000
      $0.$sessionReadDates.withLock { $0["\(server.persistenceID)|read_old"] = Date(timeIntervalSince1970: 100) }
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: "read_old")
    }
    #expect(requests.value == 1)
    await store.finish()
  }

  @Test func ageIsShort() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    #expect(InboxSidebarRow.age(of: now.addingTimeInterval(-20), now: now) == "now")
    #expect(InboxSidebarRow.age(of: now.addingTimeInterval(-300), now: now) == "5m")
    #expect(InboxSidebarRow.age(of: now.addingTimeInterval(-3 * 3_600), now: now) == "3h")
    #expect(InboxSidebarRow.age(of: now.addingTimeInterval(-2 * 86_400), now: now) == "2d")
  }

  /// A hidden drawer's inbox doesn't wake every minute: one entry, then none.
  @Test func clockTicksEachMinuteOnlyWhileShown() {
    let start = Date(timeIntervalSince1970: 1_000_030)
    let hidden = Array(InboxSidebarClock(isPaused: true).entries(from: start, mode: .normal).prefix(5))
    #expect(hidden == [start])
    let shown = Array(InboxSidebarClock(isPaused: false).entries(from: start, mode: .normal).prefix(3))
    #expect(shown == Array(EveryMinuteTimelineSchedule().entries(from: start, mode: .normal).prefix(3)))
    #expect(shown.count == 3)
    #expect(shown[2].timeIntervalSince(shown[1]) == 60)
  }
}
