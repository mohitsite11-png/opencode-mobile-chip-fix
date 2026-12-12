import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Counts the requests the common flows send: a return or reroute never sends
/// a read on the pool it's about to replace, the drawer reads each likely
/// session at most once, nothing speculative reads
/// while the server is away, a burst of subagents walks the family twice, and
/// attention asks its hot directories at once and only when the set changes.
@MainActor
struct RequestWaterfallTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(
    _ id: String, directory: String = "/project", updated: TimeInterval = 10, parentID: String? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: directory,
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: 1_000, viewedMilliseconds: 1_000, parentID: parentID
    )
  }

  /// A read that waits for `release`, counting starts and cancellations.
  nonisolated private final class HeldReads: @unchecked Sendable {
    let started = LockIsolated<[String]>([])
    let cancelled = LockIsolated<[String]>([])
    private let gates = LockIsolated<[AsyncStream<Void>.Continuation]>([])

    func hold(_ key: String) async {
      started.withValue { $0.append(key) }
      let stream = AsyncStream<Void> { continuation in gates.withValue { $0.append(continuation) } }
      await withTaskCancellationHandler {
        for await _ in stream { break }
      } onCancel: {
        cancelled.withValue { $0.append(key) }
      }
    }

    /// Lets the oldest held read answer.
    func releaseFirst() {
      let gate = gates.withValue { $0.isEmpty ? nil : $0.removeFirst() }
      gate?.yield()
      gate?.finish()
    }

    func count(_ key: String) -> Int { started.value.filter { $0 == key }.count }
  }

  // MARK: Starting connections over

  /// The reset happens while the action is reduced, before any effect runs:
  /// an open screen's resume reads (started in the same turn) and Home's
  /// snapshot are sent on the fresh pools, never interrupted into a retry.
  @Test(arguments: [
    (HomeConnectionFeature.Action.networkRerouted, ServerLinkReset.reroute),
    (HomeConnectionFeature.Action.retryConnectionTapped, ServerLinkReset.retry),
    (HomeConnectionFeature.Action.sceneBecameActive, ServerLinkReset.foreground),
  ])
  func connectionsStartOverBeforeAnyReadOfTheTurnRuns(_ action: HomeConnectionFeature.Action, _ reason: ServerLinkReset) {
    let calls = LockIsolated<[String]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isInBackground = action == .sceneBecameActive
    withDependencies {
      $0.serverLink.resetConnections = { received in calls.withValue { $0.append("reset \(received.rawValue)") } }
      $0.serverLink.invalidate = { _, failing in calls.withValue { $0.append("forget \(failing ?? "any")") } }
      $0.openCodeClient.events = { _ in
        Issue.record("The stream's effect never runs here")
        return AsyncThrowingStream { $0.finish() }
      }
    } operation: {
      // The effect is dropped unrun: only what reducing did counts.
      _ = HomeConnectionFeature().reduce(into: &state, action: action)
    }
    #expect(calls.value == ["reset \(reason.rawValue)", "forget any"])
  }

  // MARK: The drawer's reads

  private func drawerState(cached: Bool = true) -> HomeFeature.State {
    let open = session("open", updated: 30), other = session("other", updated: 20)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: []))
    state.connectionStatus = .connected
    state.sessionDetail = state.makeDetail(for: open, cachedItems: [.userText(id: "m1", text: "Open")])
    if cached { state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")] }
    return state
  }

  /// The drawer opening reads `other`; a finger on its row ~100 ms later joins
  /// that read instead of cancelling it and sending the same GET again.
  @Test func pressingARowJoinsTheReadTheDrawerStarted() async {
    let reads = HeldReads()
    let store = TestStore(initialState: drawerState()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o1", text: "Other"), .userText(id: "o2", text: "New")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    #expect(await eventually { reads.count("other") == 1 })
    await store.send(.drawerRowPressed("other"))
    await store.send(.drawerRowPressed("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("other") == 1)
    #expect(reads.cancelled.value.isEmpty)

    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.transcriptCache["other"]?.map(\.id) == ["o1", "o2"])
    #expect(reads.started.value == ["other"])
  }

  /// A read still waiting out its delay (live events' 2 s pause) is replaced
  /// by the press with one now, as before.
  @Test func pressingARowStillReplacesADelayedRead() async {
    let reads = HeldReads()
    let clock = TestClock()
    let store = TestStore(initialState: drawerState()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = clock
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.contentBatch(sessionID: "other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "A")])))
    #expect(store.state.refreshingTranscripts == ["other"])
    #expect(store.state.fetchingTranscripts.isEmpty)
    await store.send(.drawerRowPressed("other"))
    #expect(store.state.fetchingTranscripts == ["other"])
    #expect(await eventually { reads.count("other") == 1 })
    await clock.advance(by: HomeFeature.cachedTranscriptRefreshDelay)
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("other") == 1, "The delayed read was replaced, not run as well")
    await store.skipInFlightEffects()
  }

  /// A message invalidated off screen marks a cached copy dirty, so it's
  /// read again before it's trusted.
  @Test func anInvalidatedCopyIsMarkedDirty() async {
    let store = TestStore(initialState: drawerState()) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.messageInvalidated(sessionID: "other")))
    #expect(store.state.dirtyCachedTranscriptIDs == ["other"])
  }

  /// Offline, the drawer marks what it would read and reads none of it, for
  /// the reconnect's snapshot to drain.
  @Test func speculativeReadsWaitForTheServer() async {
    let reads = LockIsolated<[String]>([])
    var state = drawerState()
    state.connectionStatus = .reconnecting
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    await store.send(.drawerRowPressed("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.value.isEmpty)
    #expect(store.state.dirtyCachedTranscriptIDs == ["other"])
    await store.skipInFlightEffects()
  }

  /// Losing the connection cancels a speculative read in flight rather than
  /// leaving it to retry against a server that's gone, and marks it dirty.
  @Test func losingTheConnectionCancelsSpeculativeReads() async {
    let reads = HeldReads()
    let store = TestStore(initialState: drawerState()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      // The reconnect's timers wait; only the read matters here.
      $0.continuousClock = TestClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 1 })
    await store.send(.connectionLost)
    #expect(await eventually { reads.cancelled.value == ["other"] })
    #expect(store.state.refreshingTranscripts.isEmpty)
    #expect(store.state.fetchingTranscripts.isEmpty)
    #expect(store.state.dirtyCachedTranscriptIDs == ["other"])
    await store.skipInFlightEffects()
  }

  // MARK: Attention

  /// Two hot directories trading recency order ask nothing new; a new hot
  /// directory does.
  @Test func attentionReadsOnlyWhenItsDirectoriesChange() async {
    let a = session("a", directory: "/a", updated: 20), b = session("b", directory: "/b", updated: 10)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [a, b], activeSessionIDs: ["a", "b"]))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.noticeReadiness = .settled
    let asked = LockIsolated<[[String]]>([])
    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = clock
      $0.openCodeClient.homeAttention = { _, _, directories in
        asked.withValue { $0.append(directories) }
        return []
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    var reordered = a, newer = b
    reordered.updatedAt = Date(timeIntervalSince1970: 10)
    newer.updatedAt = Date(timeIntervalSince1970: 20)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newer, reordered], activeSessionIDs: ["a", "b"])))
    #expect(HomeFeature.attentionDirectories(store.state) == ["/b", "/a"])
    await clock.advance(by: .seconds(1))
    #expect(asked.value.isEmpty)

    let c = session("c", directory: "/c", updated: 30)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [c, newer, reordered], activeSessionIDs: ["a", "b", "c"])))
    await clock.advance(by: .seconds(1))
    #expect(await eventually { asked.value.count == 1 })
    #expect(Set(asked.value.first ?? []) == ["/a", "/b", "/c"])
    await store.skipInFlightEffects()
  }

  /// Hot directories are asked at once, four at a time, so one booting its
  /// service graph doesn't hold up the rest.
  @Test func attentionAsksItsDirectoriesAtOnceFourAtATime() async throws {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    let directories = (1...6).map { "/dir\($0)" }
    let read = Task { try await OpenCodeClient.requestHomeAttention(fixture.server, roots: [], directories: directories) }
    defer { read.cancel() }

    // Serially, the second directory waited for the first's answer, which never comes.
    #expect(await eventually(wallClock: true) { fixture.requests.count == 8 })
    for _ in 0..<50 { await Task.yield() }
    #expect(fixture.requests.count == 8, "Two requests for each of four directories, no more")
    let asked = Set(fixture.requests.compactMap { $0.queryValue("location[directory]") })
    #expect(asked.count == OpenCodeClient.concurrentAttentionDirectories)
    #expect(Set(fixture.requests.map(\.path)) == ["/api/permission/request", "/api/form"])
  }

  /// Every directory's answer counts, whichever order they arrive in.
  @Test func attentionUnionsEveryDirectorysRequests() async throws {
    let fixture = WireFixture { request in
      let directory = request.queryValue("location[directory]") ?? ""
      let owner = "ses_\(directory.dropFirst())"
      if request.path == "/api/permission/request" {
        return .json(status: 200, body: #"{"data":[{"id":"per_\#(owner)","sessionID":"\#(owner)","action":"shell","resources":["ls"]}]}"#)
      }
      return .json(status: 200, body: #"{"data":[]}"#)
    }
    defer { fixture.close() }
    let roots = (1...6).map { session("ses_d\($0)", directory: "/d\($0)") }
    let attention = try await OpenCodeClient.requestHomeAttention(fixture.server, roots: roots, directories: roots.map(\.directory))
    #expect(attention == Set(roots.map(\.id)))
  }

  // MARK: Family discovery

  /// Subagents starting in a burst each ask for the family: the walk in
  /// flight finishes and one more follows it, and nobody lists shells.
  @Test func aBurstOfSubagentsWalksTheFamilyTwice() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.familyRootID = root.id
    state.familySessions = [root]
    let reads = HeldReads()
    let shells = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        await reads.hold("family")
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in shells.withValue { $0 += 1 }; return [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    for _ in 0..<10 { await store.send(.familyRefreshRequested) }
    #expect(await eventually { reads.count("family") == 1 })
    #expect(store.state.familyRead.isQueued)

    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    #expect(await eventually { reads.count("family") == 2 })
    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("family") == 2)
    #expect(reads.cancelled.value.isEmpty)
    #expect(!store.state.familyRead.isInFlight)
    #expect(shells.value == 0)
    await store.skipInFlightEffects()
  }

  /// An answer with a read queued behind it doesn't make the family fresh:
  /// only the last one does, so coming back within the freshness window
  /// still reads the family rather than trusting a walk that missed members.
  @Test func onlyTheLastQueuedFamilyAnswerMakesItFresh() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.familyRootID = root.id
    state.familySessions = [root]
    let reads = HeldReads()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        await reads.hold("family")
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyRefreshRequested)
    await store.send(.familyRefreshRequested)
    #expect(await eventually { reads.count("family") == 1 })
    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    #expect(store.state.familyReadAt == nil)
    #expect(await eventually { reads.count("family") == 2 })
    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    #expect(store.state.familyReadAt == Date(timeIntervalSince1970: 100))
    await store.skipInFlightEffects()
  }

  /// Leaving the screen cancels the walk and what was queued behind it, so
  /// the next ask starts a read rather than waiting on one that's gone.
  @Test func leavingTheScreenForgetsTheFamilyWalk() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.familyRootID = root.id
    state.familySessions = [root]
    state.isVisible = true
    let reads = HeldReads()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        await reads.hold("family")
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyRefreshRequested)
    await store.send(.familyRefreshRequested)
    #expect(await eventually { reads.count("family") == 1 })
    await store.send(.visibilityChanged(false))
    #expect(await eventually { reads.cancelled.value == ["family"] })
    #expect(!store.state.familyRead.isInFlight && !store.state.familyRead.isQueued)
    await store.send(.familyRefreshRequested)
    #expect(await eventually { reads.count("family") == 2 })
    await store.skipInFlightEffects()
  }

  /// A new stream relists shells itself (an exit may have been missed), now
  /// that family reads don't.
  @Test func aNewStreamRelistsShells() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.refresh = .init(id: 1, reason: .open)
    let shells = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = TestClock()
      $0.openCodeClient.runningShells = { _, _ in shells.withValue { $0 += 1 }; return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.eventStreamConnected(server))
    await store.receive(\.shellsResponse, timeout: .seconds(1))
    #expect(shells.value == 1)
  }
}
