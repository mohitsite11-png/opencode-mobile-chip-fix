import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The drawer's running indicators, matched to the TUI and the desktop app: a
/// root shows Working while it or any session in its family runs (subagents
/// run their own sessions); shells don't count.
@MainActor
struct DrawerActivityTests {
  private let server = OpenCodeServer(url: "https://drawer.example", username: "", password: "")

  private func session(_ id: String, parent: String? = nil, directory: String = "/app", idle: Int64? = nil) -> OpenCodeSession {
    .init(
      id: id, title: id, projectID: directory, directory: directory,
      updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: idle, parentID: parent
    )
  }

  /// A refresh that waits for the test to answer it.
  private final class GatedSnapshots: Sendable {
    let requests = LockIsolated(0)
    private let stream = AsyncStream<OpenCodeHomeSnapshot>.makeStream()

    func answer(_ snapshot: OpenCodeHomeSnapshot) { stream.continuation.yield(snapshot) }

    func next() async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot {
      requests.withValue { $0 += 1 }
      for await snapshot in stream.stream { return snapshot }
      throw OpenCodeClientError(message: "Closed")
    }
  }

  @Test func switchingAwayKeepsTheOpenSessionsSubagentRunning() async {
    let parent = session("ses_parent"), other = session("ses_other", directory: "/api")
    let child = session("ses_child", parent: parent.id)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [parent, other], activeSessionIDs: [parent.id]))
    state.transcriptCache = [parent.id: [], other.id: []]
    state.sessionDetail = state.makeDetail(for: parent, cachedItems: [])
    state.sessionDetail?.familySessions = [parent, child]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // The subagent starts while its parent is open.
    await store.send(.serverEvent(.executionStarted(sessionID: child.id)))
    #expect(store.state.activeSessionParents[child.id] == parent.id)
    #expect(store.state.indicator(for: parent) == .running)

    await store.send(.sessionTapped(other.id))
    #expect(store.state.sessionDetail?.session?.id == other.id)
    #expect(store.state.indicator(for: parent) == .running, "The parent stays Working after a switch away")
    #expect(store.state.indicator(for: other) == .none)
    await store.skipInFlightEffects()
  }

  @Test func runsOfSubagentsNoOpenFamilyHasListedYetReachEveryScreen() async {
    let parent = session("ses_parent"), child = session("ses_child", parent: "ses_parent")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [parent], activeSessionIDs: [parent.id]))
    state.sessionDetail = state.makeDetail(for: parent, cachedItems: [])
    state.sessionDetail?.familySessions = [parent, child]
    state.pushSubagent(child)
    let pushed = state.subagentStack.last!.id
    let snapshots = GatedSnapshots()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      // Unattributed, it asks for a list; that read isn't under test.
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in try await snapshots.next() }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Created, then started before the family read that lists it replies.
    await store.send(.serverEvent(.executionStarted(sessionID: "ses_new")))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.sessionDetail?.familyRunChanges == ["ses_new": true])
    #expect(store.state.subagentStack[id: pushed]?.familyRunChanges == ["ses_new": true])
    await store.send(.serverEvent(.executionEnded(sessionID: "ses_new")))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.sessionDetail?.familyRunChanges == ["ses_new": false])
    #expect(store.state.subagentStack[id: pushed]?.familyRunChanges == ["ses_new": false])
    await store.skipInFlightEffects(strict: false)
  }

  /// Its family read took its active status before the start, so the read's
  /// ancestry pass never followed it: every screen whose family it joins by
  /// Home's links reads again. Listed and unrelated starts don't.
  @Test func anUnlistedSubagentStartingRereadsEveryFamilyItJoins() async {
    let parent = session("ses_parent"), child = session("ses_child", parent: "ses_parent")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [parent], activeSessionIDs: [parent.id]))
    state.sessionDetail = state.makeDetail(for: parent, cachedItems: [])
    state.sessionDetail?.familyRootID = parent.id
    state.sessionDetail?.familySessions = [parent, child]
    state.pushSubagent(child)
    // From `session.created`, as Home records it.
    state.activeSessionParents["ses_grand"] = child.id
    let reads = LockIsolated<[String]>([])
    let continuations = LockIsolated<[AsyncStream<Void>.Continuation]>([])
    @Sendable func never<T>() async throws(OpenCodeClientError) -> T {
      let (stream, continuation) = AsyncStream<Void>.makeStream()
      continuations.withValue { $0.append(continuation) }
      for await _ in stream {}
      throw OpenCodeClientError(message: "Closed")
    }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in try await never() }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        reads.withValue { $0.append(root.id) }
        return try await never()
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in try await never() }
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in try await never() }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionStarted(sessionID: "ses_grand")))
    for _ in 0..<100 where reads.value.count < 2 { await Task.yield() }
    #expect(reads.value.sorted() == [child.id, parent.id], "The open session and the pushed subagent read again")

    await store.send(.serverEvent(.executionStarted(sessionID: child.id)))
    await store.send(.serverEvent(.executionStarted(sessionID: "ses_elsewhere")))
    for _ in 0..<100 { await Task.yield() }
    #expect(reads.value.count == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aSubagentThatStartsMidRefreshKeepsItsRootRunningWhenTheSnapshotLands() async {
    let root = session("ses_root"), child = session("ses_child", parent: "ses_root")
    var state = HomeFeature.State(server: server, snapshot: .init(
      projects: [], sessions: [root], activeSessionIDs: [], activeSessionParents: ["ses_earlier": root.id]
    ))
    state.sessionDetail = nil
    let snapshots = GatedSnapshots()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in try await snapshots.next() }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // A new root asks for the list; its `/api/session/active` is read now.
    await store.send(.serverEvent(.sessionCreated(sessionID: "ses_new", parentID: nil)))
    #expect(await eventually { snapshots.requests.value == 1 })
    // Then a subagent is created and starts. Its parent arrived with it, so
    // nothing cancels the request in flight.
    await store.send(.serverEvent(.sessionCreated(sessionID: child.id, parentID: root.id)))
    await store.send(.serverEvent(.executionStarted(sessionID: child.id)))
    #expect(store.state.indicator(for: root) == .running)
    #expect(snapshots.requests.value == 1)

    // The snapshot read before the start: no subagent, no ancestry.
    snapshots.answer(.init(projects: [], sessions: [root], activeSessionIDs: []))
    await store.receive(\.snapshotRefreshed) {
      $0.activeSessionIDs = [child.id]
      $0.runChangesDuringRefresh = [:]
    }
    #expect(store.state.activeSessionParents == [child.id: root.id, "ses_earlier": root.id], "Links merge, never replaced")
    #expect(store.state.indicator(for: root) == .running)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func aSubagentWithUnknownAncestryIsLookedUpAgainAfterAStaleSnapshot() async {
    let root = session("ses_root")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    state.sessionDetail = nil
    let snapshots = GatedSnapshots()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in try await snapshots.next() }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Started before this stream saw it created: its parent is unknown.
    await store.send(.serverEvent(.executionStarted(sessionID: "ses_child")))
    #expect(await eventually { snapshots.requests.value == 1 })
    snapshots.answer(.init(projects: [], sessions: [root], activeSessionIDs: []))
    await store.receive(\.snapshotRefreshed)
    #expect(store.state.activeSessionIDs == ["ses_child"])
    #expect(await eventually { snapshots.requests.value == 2 }, "The stale snapshot didn't look the subagent up")
    snapshots.answer(.init(projects: [], sessions: [root], activeSessionIDs: ["ses_child"], activeSessionParents: ["ses_child": root.id]))
    await store.receive(\.snapshotRefreshed)
    #expect(store.state.indicator(for: root) == .running)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(snapshots.requests.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func sessionViewedUpdatesUnreadInPlaceWithoutRefreshing() async {
    let viewed = session("ses_viewed", idle: 2_000)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [viewed], activeSessionIDs: []))
    state.sessionDetail = nil
    state.runChangesDuringRefresh = ["ses_elsewhere": true]
    #expect(state.indicator(for: viewed) == .unread)
    // Exhaustive: no refresh effect, and the recorded run change survives.
    let store = TestStore(initialState: state) { HomeFeature() }

    await store.send(.serverEvent(.sessionViewChanged(sessionID: viewed.id, idle: 2_000))) {
      $0.sessions[0].viewedMilliseconds = 2_000
      $0.setSeenWatermark(SessionSeenWatermark(itemID: nil, viewedMilliseconds: 2_000), for: viewed.id)
    }
    #expect(store.state.indicator(for: store.state.sessions[0]) == .none)
    // An older watermark never makes it unread again.
    await store.send(.serverEvent(.sessionViewChanged(sessionID: viewed.id, idle: 1_000)))
  }

  @Test func backgroundSubagentsKeepTheirRootRunningButShellsDont() async {
    let root = session("ses_root"), shellOwner = session("ses_shell", directory: "/api")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, shellOwner], activeSessionIDs: [root.id]))
    state.sessionDetail = nil
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in
        // The root's own run ended after moving its subagent to the
        // background; the subagent's session keeps running.
        .init(projects: [], sessions: [root, shellOwner], activeSessionIDs: ["ses_child"], activeSessionParents: ["ses_child": root.id])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: root.id)))
    await store.receive(\.snapshotRefreshed)
    #expect(store.state.indicator(for: root) == .running, "A background subagent keeps its root Working")

    // A background shell is not a run, here or in the TUI.
    await store.send(.serverEvent(.shellStarted(.init(id: "sh_1", command: "bun dev", sessionID: shellOwner.id, isUserCommand: true))))
    #expect(store.state.indicator(for: shellOwner) == .none)

    await store.send(.serverEvent(.executionEnded(sessionID: "ses_child")))
    #expect(store.state.indicator(for: root) == .none)
    await store.skipInFlightEffects()
  }

  @Test func aNewStepMarksASessionRunningLikeTheTUI() async {
    let root = session("ses_root")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    state.sessionDetail = nil
    let store = TestStore(initialState: state) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Its start came before this stream connected.
    await store.send(.serverEvent(.contentBatch(sessionID: root.id, events: [.stepStarted(messageID: "msg_1")])))
    #expect(store.state.activeSessionIDs == [root.id])
    #expect(store.state.indicator(for: root) == .running)
    await store.send(.serverEvent(.contentBatch(sessionID: root.id, events: [.textDelta(messageID: "msg_1", ordinal: 0, delta: "Hi")])))
    #expect(store.state.runChangesDuringRefresh == [root.id: true])
  }

  @Test func aFailedSnapshotRetriesWithoutBlankingALiveDrawer() async {
    let root = session("ses_root")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: [root.id]))
    state.sessionDetail = nil
    state.isEventStreamLive = true
    let attempts = LockIsolated(0)
    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        attempts.withValue { $0 += 1 }
        return .init(projects: [], sessions: [root], activeSessionIDs: [root.id])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotFailed) {
      $0.snapshotFailures = 1
    }
    #expect(store.state.connectionStatus == .connected)
    #expect(store.state.indicator(for: root) == .running)
    await store.send(.snapshotFailed) {
      $0.snapshotFailures = 2
    }
    // The second failure backs off 2 s, then retries.
    await clock.advance(by: .seconds(1))
    #expect(attempts.value == 0)
    await clock.advance(by: .seconds(1))
    await store.receive(\.snapshotRetryRequested)
    await clock.advance(by: .milliseconds(250))
    await store.receive(\.snapshotRefreshed) {
      $0.snapshotFailures = 0
    }
    #expect(attempts.value == 1)
    await store.skipInFlightEffects()
  }

  @Test(arguments: [10.0, 300.0])
  func aRelaunchShowsCachedRunningStateOnlyWhileItIsFresh(age: TimeInterval) throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let saved = OpenCodeServer(url: "https://relaunch.example", username: "kit", password: "secret")
    let root = session("ses_root"), other = session("ses_other", directory: "/api")
    let cache = CachedHomeSnapshot(
      serverID: saved.persistenceID,
      snapshot: .init(projects: [], sessions: [root, other], activeSessionIDs: ["ses_child"], activeSessionParents: ["ses_child": root.id]),
      capturedAt: now.addingTimeInterval(-age)
    )
    let app = withDependencies { $0.homeSnapshotDate = .constant(now) } operation: { () -> AppFeature.State in
      let persisted = AppFeature.State()
      persisted.$savedServer.withLock { $0 = saved }
      persisted.$cachedHomeSnapshots.withLock { $0[saved.persistenceID] = cache }
      return AppFeature.State()
    }
    let home = try #require(app.home)
    #expect(home.connectionStatus == .reconnecting)
    #expect(home.indicator(for: root) == (age < HomeFeature.lastKnownActivityLifetime ? .running : .none))
    #expect(home.indicator(for: other) != .running)
  }

  @Test func theSingleCacheOfEarlierBuildsMovesIntoPerServerCaches() {
    let saved = OpenCodeServer(url: "https://legacy.example", username: "kit", password: "secret")
    let cache = CachedHomeSnapshot(
      serverID: saved.persistenceID,
      snapshot: .init(projects: [], sessions: [session("ses_legacy")], activeSessionIDs: [])
    )
    let persisted = AppFeature.State()
    persisted.$savedServer.withLock { $0 = saved }
    @Shared(.legacyCachedHomeSnapshot) var legacy: CachedHomeSnapshot?
    $legacy.withLock { $0 = cache }

    let app = AppFeature.State()
    #expect(app.home?.sessions.map(\.id) == ["ses_legacy"])
    #expect(app.cachedHomeSnapshots[saved.persistenceID] == cache)
    #expect(legacy == nil)
  }

  @Test func multiHopKnownParentsAndListedSubagentsUpdateObservedBusySet() async {
    let now = Date(timeIntervalSince1970: 100)
    let root = session("ses_root")
    let listedSub = session("ses_listed_sub", parent: root.id)
    let child = session("ses_child", parent: root.id)
    let grandchild = session("ses_grandchild", parent: child.id)

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root, listedSub], activeSessionIDs: [])
    )
    state.markReadLocally(root)
    state.markReadLocally(listedSub)
    state.transcriptCache = [root.id: [], listedSub.id: []]
    state.sessionDetail = state.makeDetail(for: root, cachedItems: [])
    // Multi-hop ancestry known via familySessions (and remembered in sessionSnapshots on switch),
    // not yet in activeSessionParents.
    state.sessionDetail?.familySessions = [root, listedSub, child, grandchild]

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(now)
      $0.homeSnapshotDate = .constant(now)
    }

    // 1. A 2-hop grandchild starting walks the full knownParents chain, copies both
    //    hops into activeSessionParents, and updates observed busy state for root.
    let observedRootBusy = LockIsolated(false)
    _ = withObservationTracking {
      store.state.busySessionIDs
    } onChange: {
      observedRootBusy.setValue(true)
    }

    await store.send(.serverEvent(.executionStarted(sessionID: grandchild.id))) {
      $0.activeSessionParents = [
        grandchild.id: child.id,
        child.id: root.id,
      ]
      $0.activeSessionIDs = [grandchild.id]
      $0.runChangesDuringRefresh[grandchild.id] = true
      $0.persistSnapshot(at: now)
    }
    await store.receive(.sessionDetail(.presented(.familyRunStateChanged(sessionID: grandchild.id, isRunning: true)))) {
      $0.sessionDetail?.familyRunChanges[grandchild.id] = true
      $0.sessionDetail?.activeFamilySessionIDs.insert(grandchild.id)
    }
    #expect(observedRootBusy.value)
    #expect(store.state.indicator(for: root) == .running)
    #expect(store.state.indicator(for: listedSub) == .none)

    // 2. Starting a subagent row that is itself listed in state.sessions updates
    //    observed busy state even though its parent root is already busy.
    let observedListedSubStart = LockIsolated(false)
    _ = withObservationTracking {
      store.state.busySessionIDs
    } onChange: {
      observedListedSubStart.setValue(true)
    }

    await store.send(.serverEvent(.executionStarted(sessionID: listedSub.id))) {
      $0.activeSessionParents[listedSub.id] = root.id
      $0.activeSessionIDs.insert(listedSub.id)
      $0.runChangesDuringRefresh[listedSub.id] = true
      $0.persistSnapshot(at: now)
    }
    await store.receive(.sessionDetail(.presented(.familyRunStateChanged(sessionID: listedSub.id, isRunning: true)))) {
      $0.sessionDetail?.familyRunChanges[listedSub.id] = true
      $0.sessionDetail?.activeFamilySessionIDs.insert(listedSub.id)
    }
    #expect(observedListedSubStart.value)
    #expect(store.state.indicator(for: listedSub) == .running)
  }

  @Test func familyResponseAndDeletionResyncObservedBusySetWhenChildWasAlreadyBusy() async {
    let now = Date(timeIntervalSince1970: 100)
    let root = session("ses_root")
    let child = session("ses_child", parent: root.id)
    let grandchild = session("ses_grandchild", parent: child.id)

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root], activeSessionIDs: [grandchild.id])
    )
    state.markReadLocally(root)
    state.transcriptCache = [root.id: []]
    var detail = state.makeDetail(for: root, cachedItems: [])
    detail.requestsConnectionIsAvailable = false
    state.sessionDetail = detail
    #expect(state.indicator(for: root) == .none)

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = TestClock()
      $0.date = .constant(now)
      $0.homeSnapshotDate = .constant(now)
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }

    let observedRootBusy = LockIsolated(false)
    _ = withObservationTracking {
      store.state.busySessionIDs
    } onChange: {
      observedRootBusy.setValue(true)
    }

    await store.send(.sessionDetail(.presented(.familyResponse(.success(.init(
      sessions: [root, child, grandchild],
      activeSessionIDs: [grandchild.id]
    )))))) {
      $0.sessionDetail?.familyReadAt = now
      $0.sessionDetail?.familySessions = [root, child, grandchild]
      $0.sessionDetail?.activeFamilySessionIDs = [grandchild.id]
      $0.activeSessionParents = [
        grandchild.id: child.id,
        child.id: root.id,
      ]
    }
    #expect(observedRootBusy.value)
    #expect(store.state.indicator(for: root) == .running)
    let observedAfterDelete = LockIsolated(false)
    _ = withObservationTracking {
      store.state.busySessionIDs
    } onChange: {
      observedAfterDelete.setValue(true)
    }

    let deletion = await store.send(.sessionDetail(.presented(.familySessionDeleted(grandchild.id)))) {
      $0.sessionDetail?.familySessions = [root, child]
      $0.sessionDetail?.activeFamilySessionIDs = []
      // The server isn't answering: no poll until Home hears from it.
      $0.activeSessionParents.removeValue(forKey: grandchild.id)
    }
    #expect(observedAfterDelete.value)
    #expect(store.state.indicator(for: root) == .none)
    // This test covers the synchronous busy-set observation; the deletion's
    // effects are cancelled and joined before draining.
    await deletion.cancel()
    await store.skipReceivedActions(strict: false)
  }

  @Test func archivingElsewhereDropsTheSessionFromRecentsButKeepsItOpen() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let open = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
    let other = OpenCodeSession(id: "ses_other", title: "Bench run", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 20))
    let back = OpenCodeSession(id: "ses_back", title: "Back", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 30))
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [other, open], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: open, cachedItems: [])
    // The server: `back` starts archived; snapshots list what isn't.
    let archived = LockIsolated<Set<String>>([back.id])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, _ in open }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.homeSnapshot = { _ in
        let hidden = archived.value
        return .init(projects: [], sessions: [back, other, open].filter { !hidden.contains($0.id) }, activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    func change(_ id: String, archive: Bool) async {
      archived.withValue { if archive { $0.insert(id) } else { $0.remove(id) } }
      await store.send(.serverEvent(.sessionArchiveChanged(sessionID: id, isArchived: archive)))
    }

    await change(other.id, archive: true)
    #expect(store.state.recentSessions.map(\.id) == [open.id], "Hidden at once, before the refresh")
    #expect(store.state.catchUpSessions.allSatisfy { $0.id != other.id })
    await store.receive(\.snapshotRefreshed)
    #expect(store.state.recentSessions.map(\.id) == [open.id])

    await change(open.id, archive: true)
    #expect(store.state.recentSessions.isEmpty)
    await store.receive(\.snapshotRefreshed)
    #expect(store.state.recentSessions.isEmpty)
    #expect(store.state.sessionDetail?.session?.id == open.id, "The reader stays in a session archived from another client")

    // One unarchived that this page never listed comes back with the refresh.
    await change(back.id, archive: false)
    await store.receive(\.snapshotRefreshed)
    #expect(store.state.recentSessions.map(\.id) == [back.id])
    #expect(store.state.sessionDetail?.session?.id == open.id)
    await store.skipInFlightEffects()
  }

  /// A subagent's session reaches the drawer's state (a created event, a
  /// family refresh) but lists only under its parent, not in Recents
  /// (TestFlight build 682).
  @Test func recentsListOnlyRootSessions() {
    let root = session("ses_root")
    let child = session("ses_child", parent: "ses_root")
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [child, root], activeSessionIDs: []))
    #expect(state.recentSessions.map(\.id) == ["ses_root"])
    #expect(state.visibleSessions.map(\.id) == ["ses_root"])
  }
}

@MainActor
struct DrawerDotTests {
  private let server = OpenCodeServer(url: "https://drawer-dot.example", username: "", password: "")

  private func session(_ id: String, idle: Int64? = nil, viewed: Int64? = nil) -> OpenCodeSession {
    .init(
      id: id, title: id, projectID: "/app", directory: "/app",
      updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: idle, viewedMilliseconds: viewed
    )
  }

  /// Restoring AppFeature from a fresh cached snapshot with an unread session
  /// elsewhere shows the dot from the first frame (`DrawerBadgeDot` arrives
  /// on `Motion.microIn` only when it appears on screen later).
  @Test func restoredSnapshotShowsTheDotAtOnce() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let saved = OpenCodeServer(url: "https://restore-dot.example", username: "kit", password: "secret")
    let open = session("ses_open", idle: 1_000, viewed: 1_000)
    let otherUnread = session("ses_other", idle: 2_000, viewed: 1_000)
    let cache = CachedHomeSnapshot(
      serverID: saved.persistenceID,
      snapshot: .init(projects: [], sessions: [open, otherUnread], activeSessionIDs: []),
      capturedAt: now.addingTimeInterval(-5)
    )
    let app = withDependencies { $0.homeSnapshotDate = .constant(now) } operation: { () -> AppFeature.State in
      let persisted = AppFeature.State()
      persisted.$savedServer.withLock { $0 = saved }
      persisted.$cachedHomeSnapshots.withLock { $0[saved.persistenceID] = cache }
      persisted.$lastViewedSessionIDs.withLock { $0[saved.persistenceID] = open.id }
      return AppFeature.State()
    }
    let home = try #require(app.home)
    #expect(home.drawerBadge(excluding: open.id) == .unread)
  }

  /// The dot appears once per run of unread or waiting sessions elsewhere,
  /// changes colour in place, and goes once they're all read.
  @Test func badgeAppearsOncePerRunAndChangesColourInPlace() {
    let open = session("ses_open", idle: 1_000, viewed: 1_000)
    let s1 = session("ses_1", idle: 1_000, viewed: 1_000)
    let s2 = session("ses_2", idle: 1_000, viewed: 1_000)
    let s3 = session("ses_3", idle: 1_000, viewed: 1_000)
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, s1, s2, s3], activeSessionIDs: [])
    )
    var badges: [DrawerBadge?] = [state.drawerBadge(excluding: open.id)]
    func record() { badges.append(state.drawerBadge(excluding: open.id)) }

    state.sessions[1].idleMilliseconds = 2_000
    record()
    state.sessions[2].idleMilliseconds = 3_000
    record()
    state.attentionSessionIDs = [s2.id]
    record()
    state.attentionSessionIDs = []
    record()
    for i in 1...3 { state.sessions[i].viewedMilliseconds = state.sessions[i].idleMilliseconds }
    record()
    state.sessions[3].idleMilliseconds = 5_000
    record()

    #expect(badges == [nil, .unread, .unread, .attention, .unread, nil, .unread])
  }
}
