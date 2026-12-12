import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Tapping an uncached session reads its transcript (`CancelID.selectedTranscript`),
/// riding out drops for up to the request policy's window. Leaving it for
/// anywhere else ends that read, and a late answer never lands on where the
/// reader went instead.
@MainActor
struct SelectedTranscriptCancellationTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String, updated: TimeInterval, idle: Int64 = 1_000, viewed: Int64 = 1_000) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: idle, viewedMilliseconds: viewed
    )
  }

  /// `slow` is uncached and read; `other` is unread, so Catch Up has a card;
  /// `home` is on screen.
  private func state() -> HomeFeature.State {
    let sessions = [
      session("other", updated: 30, idle: 2_000),
      session("slow", updated: 20),
      session("home", updated: 10),
    ]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.connectionStatus = .connected
    state.sessionDetail = state.makeDetail(for: sessions[2], cachedItems: [])
    state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")]
    return state
  }

  /// The tap's read of `slow` hangs until cancelled, and records that.
  nonisolated private final class Reads: @unchecked Sendable {
    let started = LockIsolated(0)
    let cancelled = LockIsolated(0)
  }

  nonisolated private static func wait(
    on gate: LockIsolated<AsyncStream<Void>.Continuation?>,
    onCancel: @Sendable () -> Void = {}
  ) async {
    let stream = AsyncStream<Void> { gate.setValue($0) }
    await withTaskCancellationHandler {
      for await _ in stream { break }
    } onCancel: {
      onCancel()
      gate.value?.finish()
    }
  }

  nonisolated private static func release(_ gate: LockIsolated<AsyncStream<Void>.Continuation?>) {
    gate.value?.yield()
    gate.value?.finish()
  }

  private func tapUncached(_ session: OpenCodeSession, in store: TestStoreOf<HomeFeature>) async {
    await store.send(.sessionTapped(session.id)) {
      let transition = $0.detailGeneration
      $0.$lastViewedSessionIDs.withLock { $0[self.server.persistenceID] = session.id }
      $0.markReadLocally(session)
      $0.selectedTranscriptFetch = .init(sessionID: session.id, transition: transition)
    }
    await store.receive(.sessionNavigationReady(session.id)) {
      $0.sessionDetail = $0.makeDetail(for: session, externalTranscript: true)
      let transition = $0.detailGeneration
      $0.selectedTranscriptFetch?.transition = transition
    }
    await store.receive(.viewAcknowledged(sessionID: session.id, idle: session.idleMilliseconds ?? 1_000))
  }

  private func receiveUncachedTranscript(
    _ sessionID: String,
    items: [OpenCodeTranscriptItem],
    in store: TestStoreOf<HomeFeature>
  ) async {
    await store.receive(.selectedTranscriptResponse(sessionID: sessionID, .success(items))) {
      $0.selectedTranscriptFetch = nil
      $0.publishTranscript(sessionID: sessionID, items: items)
      $0.persistTranscriptCache(including: sessionID)
      $0.setSeenWatermark(SessionSeenWatermark(itemID: items.last?.id, viewedMilliseconds: 1_000), for: sessionID)
    }
    await store.receive(.sessionDetail(.presented(.transcriptResponse(sessionID: sessionID, .success(items))))) {
      $0.sessionDetail?.initialTranscriptRequestIsExternal = false
      $0.sessionDetail?.initialTranscriptIsFresh = true
      $0.sessionDetail?.isLoading = false
      $0.sessionDetail?.items = items
    }
    await store.receive(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: sessionID, items: items))))
  }

  private func receiveDrainedRefresh(
    _ id: String,
    remaining: inout Set<String>,
    in store: TestStoreOf<HomeFeature>
  ) async {
    let freshItems: [OpenCodeTranscriptItem] = [.userText(id: "\(id)-1", text: "Fresh \(id)")]
    remaining.remove(id)
    let expectedRemaining = remaining
    await store.receive(.cachedTranscriptRefreshed(sessionID: id, items: freshItems)) {
      $0.refreshingTranscripts = expectedRemaining
      $0.transcriptReadAt[id] = Date(timeIntervalSince1970: 500)
      $0.noteUnopenedCopy(sessionID: id)
      $0.publishTranscript(sessionID: id, items: freshItems)
      $0.persistTranscriptCache(including: id)
    }
  }

  private func store(_ reads: Reads) -> TestStoreOf<HomeFeature> {
    let store = TestStore(initialState: state()) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, sessionID, _ in
        guard sessionID == "slow" else { return [] }
        reads.started.withValue { $0 += 1 }
        await withTaskCancellationHandler {
          try? await Task.sleep(for: .seconds(60))
        } onCancel: {
          reads.cancelled.withValue { $0 += 1 }
        }
        return [.userText(id: "late", text: "Late")]
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, id in await self.session(id, updated: 20) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.deleteSession = { _, _ in try? await Task.sleep(for: .seconds(60)) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// Taps `slow`, then leaves it by `route`; the read must stop, and its
  /// answer (were it to arrive) must not touch the destination.
  private func leaving(_ route: (TestStoreOf<HomeFeature>) async -> Void, check destination: (HomeFeature.State) -> Void) async {
    let reads = Reads()
    let store = store(reads)
    await store.send(.sessionTapped("slow"))
    await store.receive(\.sessionNavigationReady)
    #expect(store.state.sessionDetail?.session?.id == "slow")
    #expect(await eventually { reads.started.value == 1 })

    await route(store)
    #expect(store.state.selectedTranscriptFetch == nil)
    #expect(await eventually { reads.cancelled.value == 1 }, "Leaving must cancel the read and its retries")

    // A late answer for `slow` never replaces where the reader went.
    let before = store.state.sessionDetail
    await store.send(.selectedTranscriptResponse(sessionID: "slow", .success([.userText(id: "late", text: "Late")])))
    #expect(store.state.sessionDetail?.navigationID == before?.navigationID)
    #expect(store.state.sessionDetail?.items.contains { $0.id == "late" } != true)
    #expect(store.state.transcriptCache["slow"] == nil)
    destination(store.state)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func newSessionEndsTheRead() async {
    await leaving({ await $0.send(.newSessionTapped) }) { #expect($0.sessionDetail?.isDraft == true) }
  }

  @Test func aVoiceDraftEndsTheRead() async {
    await leaving({ await $0.send(.sessionDetail(.presented(.delegate(.openDraft(nil))))) }) {
      #expect($0.sessionDetail?.isDraft == true)
    }
  }

  @Test func catchUpEndsTheRead() async {
    await leaving({ await $0.send(.catchUpTapped) }) {
      #expect($0.catchUp != nil)
      #expect($0.sessionDetail?.session?.id == "other")
    }
  }

  @Test func deletingTheSessionEndsTheRead() async {
    await leaving({ store in
      await store.send(.deleteSessionTapped("slow"))
      await store.send(.deleteSessionConfirmed)
    }) {
      #expect($0.sessionDetail?.isDraft == true)
      #expect(!$0.sessions.contains { $0.id == "slow" })
    }
  }

  @Test func anotherSessionEndsTheRead() async {
    await leaving({ await $0.send(.sessionTapped("other")) }) { #expect($0.sessionDetail?.session?.id == "other") }
  }

  @Test func theReadStillLandsOnTheSessionItOpened() async {
    var initial = state()
    initial.sessionDetail = initial.makeDetail(for: initial.sessions[2], cachedItems: [])
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in [.userText(id: "u1", text: "Loaded")] }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, id in await self.session(id, updated: 20) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("slow"))
    await store.receive(\.sessionNavigationReady)
    await store.receive(\.selectedTranscriptResponse)
    #expect(store.state.transcriptCache["slow"]?.map(\.id) == ["u1"])
    #expect(store.state.selectedTranscriptFetch == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// Foreground transcript starts (`sessionTapped`, Catch Up entry/advance,
  /// subagent push, and `.open`/`.resume`/`.reconnect` refreshes) cancel
  /// in-flight prefetch, cached refreshes, and active ancestry without
  /// scheduling a resume, and suppress natural background triggers while
  /// `isInitialTranscriptInFlight` is true.
  @Test func foregroundStartCancelsPrefetchRefreshAndAncestryWithoutAutoResume() async {
    let homeSession = session("home", updated: 40)
    let otherSession = session("other", updated: 30, idle: 2_000, viewed: 1_000)
    let uncachedSession = session("uncached", updated: 20, idle: 2_000, viewed: 1_000)
    let childSession = OpenCodeSession(
      id: "child", title: "Child", projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 25), parentID: "home"
    )
    let snapshot = OpenCodeHomeSnapshot(
      projects: [],
      sessions: [homeSession, otherSession, uncachedSession],
      activeSessionIDs: ["ses_subagent"]
    )
    var initial = HomeFeature.State(server: server, snapshot: snapshot)
    initial.connectionStatus = .connected
    initial.sessionDetail = nil
    initial.transcriptCache["home"] = [.userText(id: "h0", text: "Home")]
    initial.transcriptCache["other"] = [.userText(id: "o0", text: "Other")]

    let refreshedItems: [OpenCodeTranscriptItem] = [
      .userText(id: "h0", text: "Home"),
      .userText(id: "h1", text: "Refreshed"),
    ]
    let otherRefreshed: [OpenCodeTranscriptItem] = [.userText(id: "o1", text: "Other refreshed")]
    let uncachedItems: [OpenCodeTranscriptItem] = [.userText(id: "u1", text: "Uncached loaded")]
    let transcriptGate = LockIsolated<[String: AsyncStream<Void>.Continuation]>([:])
    let startedTranscripts = LockIsolated<[String]>([])
    let cancelledTranscripts = LockIsolated<[String]>([])
    let startedAncestry = LockIsolated(0)
    let cancelledAncestry = LockIsolated(0)
    let ancestryGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)

    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.openCodeClient.getSession = { _, id in
        id == "other" ? otherSession : id == "uncached" ? uncachedSession : id == "child" ? childSession : homeSession
      }
      $0.openCodeClient.transcript = { _, sessionID, _ throws(OpenCodeClientError) in
        startedTranscripts.withValue { $0.append(sessionID) }
        let stream = AsyncStream<Void> { continuation in
          transcriptGate.withValue { $0[sessionID] = continuation }
        }
        await withTaskCancellationHandler {
          for await _ in stream { break }
        } onCancel: {
          cancelledTranscripts.withValue { $0.append(sessionID) }
          transcriptGate.withValue { $0[sessionID]?.finish() }
        }
        guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
        return switch sessionID {
        case "other": otherRefreshed
        case "uncached": uncachedItems
        default: refreshedItems
        }
      }
      $0.openCodeClient.activeSessionParents = { _, _, _ throws(OpenCodeClientError) in
        startedAncestry.withValue { $0 += 1 }
        await Self.wait(on: ancestryGate) {
          cancelledAncestry.withValue { $0 += 1 }
        }
        guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
        return ["ses_subagent": "home"]
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }

    // 1. Start prefetch ("uncached"), active ancestry ("ses_subagent"), and a
    // cached drawer refresh ("other") in parallel.
    await store.send(.snapshotRefreshed(snapshot)) {
      $0.noticeReadiness = .listed
      $0.$sessionReadDates.withLock {
        $0[initial.sessionKey("home")] = homeSession.updatedAt
        $0[initial.sessionKey("other")] = otherSession.updatedAt
        $0[initial.sessionKey("uncached")] = uncachedSession.updatedAt
      }
      $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = CachedHomeSnapshot(serverID: server.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
    await store.receive(.attentionRefreshed([])) {
      $0.noticeReadiness = .settled
    }
    await store.send(.drawerRowPressed("other")) {
      $0.refreshingTranscripts = ["other"]
      $0.fetchingTranscripts = ["other"]
    }
    #expect(await eventually {
      Set(startedTranscripts.value) == ["uncached", "other"] && startedAncestry.value == 1
    })

    // 2. Tapping cached "home" cancels in-flight prefetch, cached refresh, and
    // active ancestry immediately, recording "other" in `dirtyCachedTranscriptIDs`.
    await store.send(.sessionTapped("home")) {
      $0.refreshingTranscripts = []
      $0.fetchingTranscripts = []
      $0.dirtyCachedTranscriptIDs = ["other"]
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "home" }
      $0.markReadLocally(homeSession)
      $0.sessionDetail = $0.makeDetail(for: homeSession, cachedItems: [.userText(id: "h0", text: "Home")])
    }
    await store.receive(.viewAcknowledged(sessionID: "home", idle: 1_000))
    #expect(await eventually {
      Set(cancelledTranscripts.value) == ["uncached", "other"] && cancelledAncestry.value == 1
    })

    // 3. Start another cached refresh ("other"), then start a foreground `.reconnect`
    // refresh on "home": it cancels "other" and sets `isInitialTranscriptInFlight`.
    await store.send(.drawerRowPressed("other")) {
      $0.dirtyCachedTranscriptIDs = []
      $0.refreshingTranscripts = ["other"]
      $0.fetchingTranscripts = ["other"]
    }
    #expect(await eventually {
      startedTranscripts.value.filter { $0 == "other" }.count == 2
    })
    await store.send(.sessionDetail(.presented(.refreshRequested(.reconnect)))) {
      $0.refreshingTranscripts = []
      $0.fetchingTranscripts = []
      $0.dirtyCachedTranscriptIDs = ["other"]
      $0.sessionDetail?.nextRefreshID = 1
      $0.sessionDetail?.refresh = .init(id: 1, reason: .reconnect)
    }
    #expect(store.state.isInitialTranscriptInFlight)
    #expect(await eventually {
      cancelledTranscripts.value.filter { $0 == "other" }.count == 2
    })

    // 4. While `isInitialTranscriptInFlight` is true, natural background triggers
    // (`.contentBatch` and `.sessionDrawerArrived(isOpen: true)`) do not start
    // background reads.
    await store.send(.serverEvent(.contentBatch(
      sessionID: "other",
      events: [.textDelta(messageID: "m_other", ordinal: 0, delta: "New")]
    )))
    await store.send(.sessionDrawerArrived(isOpen: true)) {
      $0.isDrawerOpen = true
    }
    #expect(store.state.refreshingTranscripts.isEmpty)
    #expect(store.state.dirtyCachedTranscriptIDs == ["other"])
    #expect(startedTranscripts.value == ["uncached", "other", "other", "home"])

    // 5. Completing the foreground refresh clears `isInitialTranscriptInFlight`,
    // re-triggers `resolveActiveAncestry` once for unresolved "ses_subagent", and
    // drains `dirtyCachedTranscriptIDs` ("other") once before `acceptedTranscriptUpdated`
    // runs `prefetchTranscripts` for "uncached".
    transcriptGate.withValue {
      $0["home"]?.yield()
      $0["home"]?.finish()
    }
    await store.receive(\.sessionDetail.refreshResponse) {
      $0.setSeenWatermark(SessionSeenWatermark(itemID: "h0", viewedMilliseconds: 1_000), for: "home")
      $0.sessionDetail?.refresh = nil
      $0.sessionDetail?.initialTranscriptIsFresh = true
      $0.sessionDetail?.items = refreshedItems
      $0.dirtyCachedTranscriptIDs = []
      $0.refreshingTranscripts = ["other"]
      $0.$cachedTranscriptSnapshots.withLock {
        $0.replaceEntries(for: server.persistenceID, with: [
          .init(serverID: server.persistenceID, sessionID: "home", updatedAt: homeSession.updatedAt, items: refreshedItems),
        ])
      }
    }
    #expect(!store.state.isInitialTranscriptInFlight)
    await store.receive(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: "home", items: refreshedItems)))) {
      $0.transcriptCache["home"] = refreshedItems
    }
    #expect(await eventually {
      startedTranscripts.value.filter { $0 == "uncached" }.count == 2
        && startedTranscripts.value.filter { $0 == "other" }.count == 3
        && startedAncestry.value == 2
    })

    // 6. Catch Up entry cancels the in-flight prefetch, cached refresh ("other"),
    // and active ancestry; subagent push cancels a newly started cached refresh.
    await store.send(.catchUpTapped) {
      $0.isDrawerOpen = false
      $0.refreshingTranscripts = []
      $0.catchUp = HomeFeature.CatchUp(queue: ["other", "uncached"], returnSessionID: "home", returnComposer: .init())
      $0.openCatchUpCard()
    }
    #expect(await eventually {
      cancelledTranscripts.value.filter { $0 == "uncached" }.count == 2
        && cancelledTranscripts.value.filter { $0 == "other" }.count == 3
        && cancelledAncestry.value == 2
    })
    await store.send(.catchUpExitTapped) {
      $0.returnFromCatchUp()
      if $0.showsDrawerLabel { $0.isDrawerOpen = true }
    }

    await store.send(.drawerRowPressed("other")) {
      $0.refreshingTranscripts = ["other"]
      $0.fetchingTranscripts = ["other"]
    }
    #expect(await eventually {
      startedTranscripts.value.filter { $0 == "other" }.count == 4
    })
    await store.send(.sessionDetail(.presented(.delegate(.openSubagent(childSession))))) {
      $0.refreshingTranscripts = []
      $0.fetchingTranscripts = []
      $0.dirtyCachedTranscriptIDs = ["other"]
      $0.pushSubagent(childSession)
      $0.syncTranscriptCover()
      _ = $0.syncPollingPause()
    }
    #expect(await eventually {
      cancelledTranscripts.value.filter { $0 == "other" }.count == 4
    })
    // The parent under the subagent stops its timers.
    await store.skipReceivedActions(strict: false)
  }

  /// Verifies that `isInitialTranscriptInFlight` clears on every completion,
  /// failure, cancellation, `visibilityChanged(false)`, and deletion path so
  /// natural background triggers are never permanently blocked.
  @Test func inFlightFlagClearsAcrossSuccessFailureCancelVisibilityAndDeletion() async {
    let first = session("first", updated: 30)
    let second = session("second", updated: 20)
    let cached = session("cached", updated: 10)
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [first, second, cached], activeSessionIDs: [])
    var initial = HomeFeature.State(server: server, snapshot: snapshot)
    initial.connectionStatus = .connected
    initial.sessionDetail = initial.makeDetail(for: cached, cachedItems: [.userText(id: "c0", text: "Cached")])
    initial.sessionDetail?.isVisible = true
    initial.transcriptCache["cached"] = [.userText(id: "c0", text: "Cached")]

    let gate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let gateCached = LockIsolated(false)
    let shouldFail = LockIsolated(false)
    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.openCodeClient.getSession = { _, id in
        id == "first" ? first : id == "second" ? second : cached
      }
      $0.openCodeClient.transcript = { _, sessionID, _ throws(OpenCodeClientError) in
        if sessionID == "first" || sessionID == "second" || (sessionID == "cached" && gateCached.value) {
          await Self.wait(on: gate)
        }
        if shouldFail.value {
          throw OpenCodeClientError(message: "Failed")
        }
        return [.userText(id: "\(sessionID)-1", text: sessionID)]
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.deleteSession = { _, _ in }
      $0.openCodeClient.sessionFamily = { _, root in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.runningJobs = { _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
    }

    // 1. Uncached tap -> failure clears `isInitialTranscriptInFlight`.
    shouldFail.setValue(true)
    await tapUncached(first, in: store)
    #expect(store.state.isInitialTranscriptInFlight)
    await store.send(.playgroundReplaceState({
      var copy = store.state
      copy.sessionDetail?.hasRenderedFirstContentFrame = true
      return copy
    }())) {
      $0.sessionDetail?.hasRenderedFirstContentFrame = true
    }
    Self.release(gate)
    await store.receive(.selectedTranscriptResponse(sessionID: "first", .failure(OpenCodeClientError(message: "Failed")))) {
      $0.selectedTranscriptFetch = nil
    }
    await store.receive(.sessionDetail(.presented(.transcriptResponse(sessionID: "first", .failure(OpenCodeClientError(message: "Failed")))))) {
      $0.sessionDetail?.initialTranscriptRequestIsExternal = false
      $0.sessionDetail?.isLoading = false
      $0.sessionDetail?.errorMessage = "Failed"
    }
    await store.receive(.sessionDetail(.presented(.firstContentFrameRendered)))
    #expect(!store.state.isInitialTranscriptInFlight)

    // 2. Uncached tap -> `visibilityChanged(false)` clears `isInitialTranscriptInFlight`
    // and cancels `selectedTranscriptFetch`.
    shouldFail.setValue(false)
    await tapUncached(second, in: store)
    #expect(store.state.isInitialTranscriptInFlight)
    await store.send(.sessionDetail(.presented(.visibilityChanged(false)))) {
      $0.selectedTranscriptFetch = nil
      $0.sessionDetail?.isVisible = false
      $0.sessionDetail?.initialTranscriptRequestIsExternal = false
      $0.sessionDetail?.isLoading = false
    }
    #expect(store.state.selectedTranscriptFetch == nil)
    #expect(!store.state.isInitialTranscriptInFlight)

    // 3. Uncached tap -> server deletion while `selectedTranscriptFetch` is in flight
    // clears `isInitialTranscriptInFlight`.
    await tapUncached(first, in: store)
    #expect(store.state.isInitialTranscriptInFlight)
    await store.send(.serverEvent(.sessionDeleted(sessionID: "first"))) {
      $0.selectedTranscriptFetch = nil
      $0.purgeSession("first")
      $0.recentlyDeletedIDs.remove("first")
      $0.sessionDetail = $0.makeDraft(reason: "the session went away on the server")
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    #expect(store.state.selectedTranscriptFetch == nil)
    #expect(!store.state.isInitialTranscriptInFlight)

    // 4. `SessionFeature` `.open` refresh -> failure clears `isInitialTranscriptInFlight`,
    // and `.resume` refresh -> `visibilityChanged(false)` clears `isInitialTranscriptInFlight`.
    await store.send(.sessionTapped("cached")) {
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "cached" }
      $0.markReadLocally(cached)
      $0.sessionDetail = $0.makeDetail(for: cached, cachedItems: [.userText(id: "c0", text: "Cached")])
    }
    await store.receive(.viewAcknowledged(sessionID: "cached", idle: 1_000))
    shouldFail.setValue(true)
    await store.send(.sessionDetail(.presented(.refreshRequested(.open)))) {
      $0.sessionDetail?.nextRefreshID = 1
      $0.sessionDetail?.refresh = .init(id: 1, reason: .open)
    }
    #expect(store.state.isInitialTranscriptInFlight)
    await store.receive(\.sessionDetail.refreshResponse) {
      $0.sessionDetail?.refresh = nil
      $0.sessionDetail?.refreshFailed = true
    }
    #expect(!store.state.isInitialTranscriptInFlight)

    gateCached.setValue(true)
    await store.send(.sessionDetail(.presented(.visibilityChanged(true)))) {
      $0.sessionDetail?.isVisible = true
    }
    await store.send(.sessionDetail(.presented(.refreshRequested(.resume)))) {
      $0.sessionDetail?.nextRefreshID = 2
      $0.sessionDetail?.refresh = .init(id: 2, reason: .resume)
      $0.sessionDetail?.resync = .init(refreshID: 2, isShown: false, responseReceived: false, minimumElapsed: false)
    }
    #expect(store.state.isInitialTranscriptInFlight)
    await store.send(.sessionDetail(.presented(.visibilityChanged(false)))) {
      $0.sessionDetail?.isVisible = false
      $0.sessionDetail?.refresh = nil
      $0.sessionDetail?.resync = nil
    }
    #expect(!store.state.isInitialTranscriptInFlight)

    // 5. After clearing, a natural drawer trigger starts a background refresh normally.
    gateCached.setValue(false)
    shouldFail.setValue(false)
    await tapUncached(second, in: store)
    Self.release(gate)
    let secondItems: [OpenCodeTranscriptItem] = [.userText(id: "second-1", text: "second")]
    await receiveUncachedTranscript("second", items: secondItems, in: store)
    #expect(!store.state.isInitialTranscriptInFlight)
    let cachedItems: [OpenCodeTranscriptItem] = [.userText(id: "cached-1", text: "cached")]
    await store.send(.drawerRowPressed("cached")) {
      $0.refreshingTranscripts = ["cached"]
      $0.fetchingTranscripts = ["cached"]
    }
    await store.receive(.cachedTranscriptRefreshed(sessionID: "cached", items: cachedItems)) {
      $0.refreshingTranscripts = []
      $0.fetchingTranscripts = []
      $0.transcriptReadAt["cached"] = Date(timeIntervalSince1970: 100)
      $0.noteUnopenedCopy(sessionID: "cached")
      $0.publishTranscript(sessionID: "cached", items: cachedItems)
      $0.persistTranscriptCache(including: "cached")
    }
    #expect(store.state.transcriptCache["cached"] == cachedItems)
  }

  /// `snapshotRefreshed` publishes roots and `activeSessionIDs` immediately,
  /// then resolves unknown active ancestry asynchronously and retries transient
  /// failures under `RetryPolicy.request`.
  @Test func snapshotPublishesBeforeAncestryAndRetriesTransientAncestryFailures() async {
    let root = session("root", updated: 20)
    let snapshot = OpenCodeHomeSnapshot(
      projects: [],
      sessions: [root],
      activeSessionIDs: ["ses_subagent"]
    )
    var initial = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    initial.connectionStatus = .connected
    initial.sessionDetail = nil
    initial.transcriptCache["root"] = [.userText(id: "r0", text: "Root")]

    let clock = TestClock()
    let attempts = LockIsolated(0)
    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.activeSessionParents = { _, activeIDs, roots throws(OpenCodeClientError) in
        #expect(activeIDs == ["ses_subagent"])
        #expect(roots == ["root"])
        let attempt = attempts.withValue {
          $0 += 1
          return $0
        }
        if attempt == 1 {
          throw OpenCodeClientError(message: "Temporary failure", statusCode: 503)
        }
        return ["ses_subagent": "root"]
      }
    }

    await NetworkRetry.$policy.withValue(.request) {
      await store.send(.snapshotRefreshed(snapshot)) {
        $0.noticeReadiness = .listed
        $0.activeSessionIDs = ["ses_subagent"]
        $0.$sessionReadDates.withLock { $0[initial.sessionKey("root")] = root.updatedAt }
        $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
        $0.$cachedHomeSnapshots.withLock {
          $0[server.persistenceID] = CachedHomeSnapshot(serverID: server.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
        }
      }
      #expect(store.state.indicator(for: root) == .none, "Root indicator waits for async ancestry while snapshot is already published")
      await clock.advance(by: .milliseconds(150))
      await store.receive(.attentionRefreshed([])) {
        $0.noticeReadiness = .settled
      }
      await clock.advance(by: .seconds(2))
      await store.receive(.activeAncestryResolved(["ses_subagent": "root"])) {
        $0.activeSessionParents = ["ses_subagent": "root"]
        $0.$cachedHomeSnapshots.withLock {
          $0[server.persistenceID] = CachedHomeSnapshot(
            serverID: server.persistenceID,
            snapshot: .init(projects: [], sessions: [root], activeSessionIDs: ["ses_subagent"], activeSessionParents: ["ses_subagent": "root"]),
            capturedAt: Date(timeIntervalSince1970: 0)
          )
        }
      }
      await clock.advance(by: .milliseconds(150))
      await store.receive(.attentionRefreshed([]))
      #expect(attempts.value == 2)
      #expect(store.state.indicator(for: root) == .running)
    }
  }

  /// When an in-flight `resolveActiveAncestry` discovery is cancelled by a
  /// foreground transcript load, `resolveActiveAncestry` is called once when
  /// the foreground load ends (cancellation, removal, failure, or success).
  @Test func activeAncestryRetriggersOnceWhenForegroundLoadingEnds() async {
    let root = session("root", updated: 30)
    let uncached = session("uncached", updated: 20)
    let snapshot = OpenCodeHomeSnapshot(
      projects: [],
      sessions: [root, uncached],
      activeSessionIDs: ["ses_subagent"]
    )
    var initial = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, uncached], activeSessionIDs: []))
    initial.connectionStatus = .connected
    initial.sessionDetail = nil
    initial.transcriptCache["root"] = [.userText(id: "r0", text: "Root")]

    let transcriptGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let ancestryGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let ancestryStarts = LockIsolated(0)
    let ancestryCancels = LockIsolated(0)

    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, sessionID, _ throws(OpenCodeClientError) in
        if sessionID == "uncached" {
          await Self.wait(on: transcriptGate)
        }
        return [.userText(id: "\(sessionID)-1", text: sessionID)]
      }
      $0.openCodeClient.activeSessionParents = { _, activeIDs, roots throws(OpenCodeClientError) in
        #expect(activeIDs == ["ses_subagent"])
        #expect(Set(roots) == ["root", "uncached"])
        ancestryStarts.withValue { $0 += 1 }
        await Self.wait(on: ancestryGate) {
          ancestryCancels.withValue { $0 += 1 }
        }
        guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
        return ["ses_subagent": "root"]
      }
    }

    // 1. Snapshot starts active ancestry discovery (#1) and prefetch for "uncached"
    // (which suspends on `transcriptGate`).
    await store.send(.snapshotRefreshed(snapshot)) {
      $0.noticeReadiness = .listed
      $0.activeSessionIDs = ["ses_subagent"]
      $0.$sessionReadDates.withLock {
        $0[initial.sessionKey("root")] = root.updatedAt
        $0[initial.sessionKey("uncached")] = uncached.updatedAt
      }
      $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = CachedHomeSnapshot(serverID: server.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
    await store.receive(.attentionRefreshed([])) {
      $0.noticeReadiness = .settled
    }
    #expect(await eventually { ancestryStarts.value == 1 })

    // 2. Tap "uncached": cancels in-flight prefetch and ancestry discovery (#1).
    await tapUncached(uncached, in: store)
    #expect(await eventually { ancestryCancels.value == 1 })

    // 3. Completing the foreground load re-triggers `resolveActiveAncestry`
    // exactly once (#2) and resolves "ses_subagent" -> "root".
    Self.release(transcriptGate)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "uncached-1", text: "uncached")]
    await receiveUncachedTranscript("uncached", items: items, in: store)
    #expect(await eventually { ancestryStarts.value == 2 })
    #expect(ancestryCancels.value == 1, "acceptedTranscriptUpdated must not cancel and restart the settled ancestry read")

    Self.release(ancestryGate)
    await store.receive(.activeAncestryResolved(["ses_subagent": "root"])) {
      $0.activeSessionParents = ["ses_subagent": "root"]
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    #expect(store.state.indicator(for: root) == .running)
  }

  /// Cancelled and skipped cached session refreshes are recorded in
  /// `dirtyCachedTranscriptIDs` (bounded to 16, dropping oldest), drained once
  /// with `main`'s 500 ms staggered pacing when foreground loading settles, and
  /// cleared immediately.
  @Test func cancelledAndSkippedCachedRefreshesDrainOnceAfterSettleAndStayBounded() async {
    let home = session("home", updated: 100)
    let cachedSessions = (1...18).map { index in
      session("s\(index)", updated: TimeInterval(90 - index))
    }
    let snapshot = OpenCodeHomeSnapshot(
      projects: [],
      sessions: [home] + cachedSessions,
      activeSessionIDs: []
    )
    var initial = HomeFeature.State(server: server, snapshot: snapshot)
    initial.connectionStatus = .connected
    initial.sessionDetail = initial.makeDetail(for: home, cachedItems: [.userText(id: "h0", text: "Home")])
    initial.transcriptCache["home"] = [.userText(id: "h0", text: "Home")]
    initial.persistTranscriptCache(including: "home")
    for s in cachedSessions {
      initial.transcriptCache[s.id] = [.userText(id: "\(s.id)-0", text: "Old \(s.id)")]
      initial.persistTranscriptCache(including: s.id)
    }

    let clock = TestClock()
    let homeGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let refreshedOrder = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(Date(timeIntervalSince1970: 500))
      $0.openCodeClient.getSession = { _, _ in home }
      $0.openCodeClient.transcript = { _, sessionID, _ in
        if sessionID == "home" {
          await Self.wait(on: homeGate)
          return [.userText(id: "h0", text: "Home")]
        }
        refreshedOrder.withValue { $0.append(sessionID) }
        return [.userText(id: "\(sessionID)-1", text: "Fresh \(sessionID)")]
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }

    // 1. Start a cached refresh on "s1", then cancel it by starting a foreground
    // `.open` refresh on "home": "s1" enters `dirtyCachedTranscriptIDs`.
    await store.send(.serverEvent(.contentBatch(
      sessionID: "s1",
      events: [.textDelta(messageID: "m1", ordinal: 0, delta: "A")]
    ))) {
      $0.refreshingTranscripts = ["s1"]
    }
    await store.send(.sessionDetail(.presented(.refreshRequested(.open)))) {
      $0.refreshingTranscripts = []
      $0.dirtyCachedTranscriptIDs = ["s1"]
      $0.sessionDetail?.nextRefreshID = 1
      $0.sessionDetail?.refresh = .init(id: 1, reason: .open)
    }
    #expect(store.state.isInitialTranscriptInFlight)

    // 2. While `isInitialTranscriptInFlight` is true, skip refreshes for "s2"..."s18".
    // The dirty set caps at 16 (`dirtyCachedTranscriptLimit`), dropping the oldest ("s1", "s2").
    for index in 2...18 {
      let id = "s\(index)"
      await store.send(.serverEvent(.contentBatch(
        sessionID: id,
        events: [.textDelta(messageID: "m\(index)", ordinal: 0, delta: "B")]
      ))) {
        $0.noteDirtyCachedTranscript(id)
      }
    }
    let expectedDirty = (3...18).map { "s\($0)" }
    #expect(store.state.dirtyCachedTranscriptIDs.count == HomeFeature.State.dirtyCachedTranscriptLimit)
    #expect(store.state.dirtyCachedTranscriptIDs == expectedDirty)

    // 3. When "home"'s foreground refresh settles, `dirtyCachedTranscriptIDs` is
    // cleared and the 16 retained cached sessions are scheduled once with 500 ms
    // staggered delays (`500 ms * (index + 1)`).
    Self.release(homeGate)
    let homeFresh: [OpenCodeTranscriptItem] = [
      .userText(id: "h0", text: "Home"),
    ]
    await store.receive(\.sessionDetail.refreshResponse) {
      $0.setSeenWatermark(SessionSeenWatermark(itemID: "h0", viewedMilliseconds: 1_000), for: "home")
      $0.sessionDetail?.refresh = nil
      $0.sessionDetail?.initialTranscriptIsFresh = true
      $0.dirtyCachedTranscriptIDs = []
      $0.refreshingTranscripts = Set(expectedDirty)
    }
    await store.receive(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: "home", items: homeFresh))))

    // 4. Advance the clock in 500 ms steps: each dirty cached session refreshes in order.
    var remaining = Set(expectedDirty)
    for id in expectedDirty {
      await clock.advance(by: .milliseconds(500))
      await receiveDrainedRefresh(id, remaining: &remaining, in: store)
    }
    #expect(refreshedOrder.value == expectedDirty)
    #expect(store.state.dirtyCachedTranscriptIDs.isEmpty)
    #expect(store.state.refreshingTranscripts.isEmpty)
  }

  /// Reopening the session already on screen (such as from a notification,
  /// deep link, or repeated row tap) starts no foreground load and must not
  /// cancel in-flight active ancestry or cached transcript refreshes.
  @Test func reopeningAlreadyOpenSessionDoesNotCancelAncestryOrCachedRefreshes() async {
    let home = session("home", updated: 30)
    let cached = session("cached", updated: 20)
    let snapshot = OpenCodeHomeSnapshot(
      projects: [],
      sessions: [home, cached],
      activeSessionIDs: ["ses_subagent"]
    )
    var initial = HomeFeature.State(server: server, snapshot: snapshot)
    initial.connectionStatus = .connected
    initial.sessionDetail = initial.makeDetail(for: home, cachedItems: [.userText(id: "h0", text: "Home")])
    initial.sessionDetail?.streamIsHealthy = true
    initial.transcriptCache["home"] = [.userText(id: "h0", text: "Home")]
    initial.transcriptCache["cached"] = [.userText(id: "c0", text: "Old cached")]
    initial.persistTranscriptCache(including: "home")
    initial.persistTranscriptCache(including: "cached")

    let ancestryStarts = LockIsolated(0)
    let ancestryCancels = LockIsolated(0)
    let ancestryGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let cachedStarts = LockIsolated(0)
    let cachedCancels = LockIsolated(0)
    let cachedGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)

    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 200))
      $0.openCodeClient.activeSessionParents = { _, _, _ in
        ancestryStarts.withValue { $0 += 1 }
        await Self.wait(on: ancestryGate) {
          ancestryCancels.withValue { $0 += 1 }
        }
        return Task.isCancelled ? [:] : ["ses_subagent": "cached"]
      }
      $0.openCodeClient.transcript = { _, sessionID, _ in
        cachedStarts.withValue { $0 += 1 }
        await Self.wait(on: cachedGate) {
          cachedCancels.withValue { $0 += 1 }
        }
        return [.userText(id: "\(sessionID)-1", text: "Fresh \(sessionID)")]
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, id in await self.session(id, updated: 20) }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }

    // 1. Start active ancestry discovery and a cached refresh on "cached".
    await store.send(.snapshotRefreshed(snapshot)) {
      $0.noticeReadiness = .listed
      $0.activeSessionIDs = ["ses_subagent"]
      $0.$sessionReadDates.withLock {
        $0[initial.sessionKey("home")] = home.updatedAt
        $0[initial.sessionKey("cached")] = cached.updatedAt
      }
      $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    // The open screen hears what runs through its reducer.
    await store.receive(.sessionDetail(.presented(.activeSessionsRead(["ses_subagent"])))) {
      $0.sessionDetail?.activeFamilySessionIDs = ["ses_subagent"]
    }
    await store.receive(.sessionDetail(.presented(.sessionSnapshotUpdated(home))))
    await store.receive(.attentionRefreshed([])) {
      $0.noticeReadiness = .settled
    }
    await store.send(.drawerRowPressed("cached")) {
      $0.refreshingTranscripts = ["cached"]
      $0.fetchingTranscripts = ["cached"]
    }
    #expect(await eventually { ancestryStarts.value == 1 && cachedStarts.value == 1 })

    // 2. Reopen "home" (already on screen) and pick "home" in its own family:
    // no foreground load starts, so neither ancestry nor "cached" is cancelled.
    await store.send(.sessionTapped("home")) {
      $0.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "home" }
      $0.markReadLocally(home)
    }
    await store.receive(.viewAcknowledged(sessionID: "home", idle: 1_000))
    await store.send(.sessionDetail(.presented(.familyPicked("home")))) {
      $0.rememberSession()
    }
    #expect(ancestryCancels.value == 0)
    #expect(cachedCancels.value == 0)
    #expect(store.state.refreshingTranscripts == ["cached"])
    #expect(store.state.dirtyCachedTranscriptIDs.isEmpty)

    // 3. Both in-flight background reads finish normally.
    Self.release(ancestryGate)
    await store.receive(.activeAncestryResolved(["ses_subagent": "cached"])) {
      $0.activeSessionParents = ["ses_subagent": "cached"]
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    let freshCached: [OpenCodeTranscriptItem] = [.userText(id: "cached-1", text: "Fresh cached")]
    Self.release(cachedGate)
    await store.receive(.cachedTranscriptRefreshed(sessionID: "cached", items: freshCached)) {
      $0.refreshingTranscripts = []
      $0.fetchingTranscripts = []
      $0.transcriptReadAt["cached"] = Date(timeIntervalSince1970: 200)
      $0.noteUnopenedCopy(sessionID: "cached")
      $0.publishTranscript(sessionID: "cached", items: freshCached)
      $0.persistTranscriptCache(including: "cached")
    }
    #expect(store.state.indicator(for: cached) == .running)
    #expect(store.state.transcriptCache["cached"] == freshCached)
  }

  /// If a foreground transcript load settles while Home is `.reconnecting`,
  /// `dirtyCachedTranscriptIDs` stays retained and drains as soon as
  /// `snapshotRefreshed` restores `.connected` (behind `!isInitialTranscriptInFlight`).
  @Test func dirtyCachedRefreshesSettledWhileReconnectingDrainWhenSnapshotRestoresConnection() async {
    let home = session("home", updated: 30)
    let s1 = session("s1", updated: 20)
    let s2 = session("s2", updated: 10)
    let snapshot = OpenCodeHomeSnapshot(
      projects: [],
      sessions: [home, s1, s2],
      activeSessionIDs: []
    )
    var initial = HomeFeature.State(server: server, snapshot: snapshot)
    initial.connectionStatus = .reconnecting
    initial.sessionDetail = initial.makeDetail(for: home, cachedItems: [.userText(id: "h0", text: "Home")])
    initial.sessionDetail?.streamIsHealthy = true
    // About the cache drain: the open session's polls on reconnect are
    // covered by SessionFeatureTests+QuietPolling.
    initial.sessionDetail?.requestsConnectionIsAvailable = true
    initial.transcriptCache["home"] = [.userText(id: "h0", text: "Home")]
    initial.transcriptCache["s1"] = [.userText(id: "s1-0", text: "Old s1")]
    initial.transcriptCache["s2"] = [.userText(id: "s2-0", text: "Old s2")]
    initial.persistTranscriptCache(including: "home")
    initial.persistTranscriptCache(including: "s1")
    initial.persistTranscriptCache(including: "s2")

    let clock = TestClock()
    let homeGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let refreshedOrder = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(Date(timeIntervalSince1970: 500))
      $0.openCodeClient.getSession = { _, _ in home }
      $0.openCodeClient.transcript = { _, sessionID, _ in
        if sessionID == "home" {
          await Self.wait(on: homeGate)
          return [.userText(id: "h0", text: "Home")]
        }
        refreshedOrder.withValue { $0.append(sessionID) }
        return [.userText(id: "\(sessionID)-1", text: "Fresh \(sessionID)")]
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }

    // 1. While `.reconnecting`, live events mark "s1" for later instead of
    // reading it (nothing speculative reads before the server answers), and a
    // foreground `.open` refresh on "home" starts; "s2" waits the same way.
    await store.send(.serverEvent(.contentBatch(
      sessionID: "s1",
      events: [.textDelta(messageID: "m1", ordinal: 0, delta: "A")]
    ))) {
      $0.dirtyCachedTranscriptIDs = ["s1"]
    }
    await store.send(.sessionDetail(.presented(.refreshRequested(.open)))) {
      $0.sessionDetail?.nextRefreshID = 1
      $0.sessionDetail?.refresh = .init(id: 1, reason: .open)
    }
    await store.send(.serverEvent(.contentBatch(
      sessionID: "s2",
      events: [.textDelta(messageID: "m2", ordinal: 0, delta: "B")]
    ))) {
      $0.dirtyCachedTranscriptIDs = ["s1", "s2"]
    }

    // 2. "home"'s foreground load settles while Home is still `.reconnecting`:
    // `dirtyCachedTranscriptIDs` remains ["s1", "s2"] until connection readiness returns.
    Self.release(homeGate)
    let homeFresh: [OpenCodeTranscriptItem] = [.userText(id: "h0", text: "Home")]
    await store.receive(\.sessionDetail.refreshResponse) {
      $0.setSeenWatermark(SessionSeenWatermark(itemID: "h0", viewedMilliseconds: 1_000), for: "home")
      $0.sessionDetail?.refresh = nil
      $0.sessionDetail?.initialTranscriptIsFresh = true
    }
    await store.receive(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: "home", items: homeFresh))))
    #expect(!store.state.isInitialTranscriptInFlight)
    #expect(!store.state.isConnected)
    #expect(store.state.dirtyCachedTranscriptIDs == ["s1", "s2"])
    #expect(store.state.refreshingTranscripts.isEmpty)

    // 3. `snapshotRefreshed` marks the connection `.connected` (even with unchanged
    // `updatedAt` timestamps) and drains ["s1", "s2"] behind `!isInitialTranscriptInFlight`.
    await store.send(.snapshotRefreshed(snapshot)) {
      $0.noticeReadiness = .listed
      $0.connectionStatus = .connected
      $0.dirtyCachedTranscriptIDs = []
      $0.refreshingTranscripts = ["s1", "s2"]
      $0.$sessionReadDates.withLock {
        $0[initial.sessionKey("home")] = home.updatedAt
        $0[initial.sessionKey("s1")] = s1.updatedAt
        $0[initial.sessionKey("s2")] = s2.updatedAt
      }
      $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
      $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    }
    await store.receive(.sessionDetail(.presented(.sessionSnapshotUpdated(home))))
    await store.receive(.sessionDetail(.presented(.requestsConnectionChanged(true))))
    await clock.advance(by: .milliseconds(150))
    await store.receive(.attentionRefreshed([])) {
      $0.noticeReadiness = .settled
    }

    // 4. Advance the clock to 500 ms and 1000 ms: "s1" then "s2" refresh in order.
    var remaining: Set<String> = ["s1", "s2"]
    for (index, id) in ["s1", "s2"].enumerated() {
      await clock.advance(by: .milliseconds(index == 0 ? 350 : 500))
      await receiveDrainedRefresh(id, remaining: &remaining, in: store)
    }
    #expect(refreshedOrder.value == ["s1", "s2"])
    #expect(store.state.dirtyCachedTranscriptIDs.isEmpty)
    #expect(store.state.refreshingTranscripts.isEmpty)
  }
}
