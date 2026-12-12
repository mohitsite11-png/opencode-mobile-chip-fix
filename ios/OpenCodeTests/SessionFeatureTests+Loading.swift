import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  func holdPendingWork(_ dependencies: inout DependencyValues, on hold: AsyncStream<Void>) {
    dependencies.openCodeClient.familyPendingRequests = { _, _, _ in
      for await _ in hold { break }
      return .init(permissions: [])
    }
    dependencies.openCodeClient.pendingInputs = { _, _ in
      for await _ in hold { break }
      return []
    }
  }
  /// A running session opened from its cached window must read the live
  /// transcript at once, not after the poll's first sleep.
  @Test
  func openingRunningSessionFromCacheReadsTranscriptImmediately() async {
    let session = testSession(id: "running", title: "Running")
    let transcriptReads = LockIsolated(0)
    var state = SessionFeature.State(server: testServer, session: session, cachedItems: [.userText(id: "m1", text: "Cached")], isRunning: true)
    state.isVisible = false
    let store = TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.transcript = { _, _, _ in
        transcriptReads.withValue { $0 += 1 }
        return [.userText(id: "m1", text: "Cached"), .assistantMarkdown(id: "m2", blocks: OpenCodeMarkdownBlock.blocks(from: "Live"))]
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: [root.id]) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.getSession = { _, _ in session }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.firstContentFrameRendered)
    await store.receive(\.refreshResponse, timeout: .seconds(1)) {
      $0.items = [.userText(id: "m1", text: "Cached"), .assistantMarkdown(id: "m2", blocks: OpenCodeMarkdownBlock.blocks(from: "Live"))]
    }
    #expect(transcriptReads.value == 1)
    await store.skipInFlightEffects()
  }

  @Test
  func firstPendingRequestReadWaitsForFamilyDiscovery() async {
    let root = testSession(id: "root", title: "Root")
    let child = testSession(id: "child", title: "Child", parentID: root.id)
    let family = AsyncStream<OpenCodeSessionFamily>.makeStream()
    let requestedSessionIDs = LockIsolated<[[String]]>([])
    let store = TestStore(initialState: makeState(session: root, cachedItems: [.userText(id: "m1", text: "Ready")], hasRenderedFirstContentFrame: false)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.sessionFamily = { _, _ in
        for await value in family.stream { return value }
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.familyPendingRequests = { _, ids, _ in
        requestedSessionIDs.withValue { $0.append(ids) }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.getSession = { _, _ in root }
      $0.openCodeClient.transcript = { _, _, _ in [.userText(id: "m1", text: "Ready")] }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.firstContentFrameRendered)
    for _ in 0..<10 { await Task.yield() }
    #expect(requestedSessionIDs.value.isEmpty)
    family.continuation.yield(.init(sessions: [root, child], activeSessionIDs: []))
    family.continuation.finish()
    await store.receive(\.familyResponse)
    await store.receive(\.pendingRequestsResponse)
    #expect(requestedSessionIDs.value == [[root.id, child.id]])
    await store.skipInFlightEffects()
  }

  @Test
  func inboxReadDoesNotWaitForLocationScopedPendingRequests() async {
    let session = testSession(id: "root", title: "Root")
    let location = AsyncStream<Void>.makeStream()
    let inboxReads = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        for await _ in location.stream { break }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in inboxReads.withValue { $0 += 1 }; return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyResponse(.success(.init(sessions: [session], activeSessionIDs: []))))
    for _ in 0..<20 where inboxReads.value == 0 { await Task.yield() }
    #expect(inboxReads.value == 1)
    location.continuation.yield()
    location.continuation.finish()
    await store.receive(\.pendingRequestsResponse)
    await store.skipInFlightEffects()
  }

  @Test
  func refreshedVisibleSessionSnapshotReobservesItsIdleWatermark() async {
    let old = testSession(id: "root", title: "Root", updatedAt: .distantPast, idleMilliseconds: 1, viewedMilliseconds: 1)
    let refreshed = testSession(id: old.id, title: old.title, idleMilliseconds: 2, viewedMilliseconds: 1)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Ready")]
    var state = makeState(session: old, cachedItems: items)
    state.isVisible = true
    state.hasRenderedFirstContentFrame = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in refreshed }
      $0.openCodeClient.transcript = { _, _, _ in items }
      $0.openCodeClient.viewSession = { _, id, idle in
        #expect(id == refreshed.id)
        #expect(idle == 2)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionSnapshotUpdated(refreshed)) {
      $0.session = refreshed
      $0.familySessions = [refreshed]
    }
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    await store.receive(.viewAcknowledged(sessionID: refreshed.id, idle: 2))
    #expect(store.state.viewedIdle[refreshed.id] == 2)
  }

  @Test func failedEarlierHistoryFetchRemainsRetryable() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let items = (0..<30).map { OpenCodeTranscriptItem.userText(id: "message-\($0)", text: "Message \($0)") }
    let requests = LockIsolated(0)
    let error = OpenCodeClientError(message: "The server returned HTTP 504.", statusCode: 504)
    let store = TestStore(initialState: makeState(session: session, cachedItems: items)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, _ throws(OpenCodeClientError) in
        requests.withValue { $0 += 1 }
        throw error
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.showEarlierTapped)
    await store.receive(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: nil, .failure(error)))
    #expect(store.state.earlierHistory == .seekingOverlap(cursor: nil))
    #expect(store.state.hasEarlierItems)
    #expect(store.state.earlierHistoryError == error.message)
    #expect(!store.state.isLoadingEarlier)
    await store.send(.showEarlierTapped)
    await store.receive(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: nil, .failure(error)))
    await store.finish()
    #expect(requests.value == 2)
  }

  @Test func restoredCacheWaitsForFreshOverlapBeforeStartingCursorHistory() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let stale = (0..<30).map { OpenCodeTranscriptItem.userText(id: "stale-\($0)", text: "Stale \($0)") }
    let fresh = (0..<30).map { OpenCodeTranscriptItem.userText(id: "fresh-\($0)", text: "Fresh \($0)") }
    var state = makeState(session: session, cachedItems: stale, hasRenderedFirstContentFrame: true)
    state.visibleLimit = stale.count
    state.isVisible = true
    state.refresh = .init(id: 1, reason: .open)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    #expect(!store.state.hasEarlierItems)
    await store.send(.showEarlierTapped)
    #expect(!store.state.isLoadingEarlier)

    await store.send(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: fresh, scope: .page))
    ))
    #expect(store.state.initialTranscriptIsFresh)
    #expect(store.state.hasEarlierItems)
  }

  @Test func unreachableEarlierHistoryStaysQuietAndPagesAgainOnReconnect() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let items = (0..<30).map { OpenCodeTranscriptItem.userText(id: "message-\($0)", text: "Message \($0)") }
    let older = OpenCodeTranscriptItem.userText(id: "message-older", text: "Older")
    let unreachable = OpenCodeClientError(message: "Could not reach the OpenCode server.")
    let reachable = LockIsolated(false)
    let store = TestStore(initialState: makeState(session: session, cachedItems: items)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, _ throws(OpenCodeClientError) in
        guard reachable.value else { throw unreachable }
        return .init(items: [older] + items, next: nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // The automatic page fails because the server is down: no error banner,
    // just a note to try again when it is back.
    await store.send(.showEarlierTapped)
    await store.receive(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: nil, .failure(unreachable)))
    #expect(store.state.earlierHistoryError == nil)
    #expect(store.state.earlierHistoryRetriesOnReconnect)
    #expect(store.state.hasEarlierItems)

    reachable.setValue(true)
    await store.send(.requestsConnectionChanged(false))
    await store.send(.requestsConnectionChanged(true))
    await store.receive(.showEarlierTapped)
    await store.receive(\.earlierHistoryResponse)
    #expect(!store.state.earlierHistoryRetriesOnReconnect)
    #expect(store.state.earlierHistory == .exhausted)
    #expect(store.state.items.first == older)
    await store.skipInFlightEffects()
  }

  @Test func failedInitialLoadHealsWhenTheConnectionReturns() async {
    let session = testSession(id: "ses_cold", title: "Cold", updatedAt: .distantPast)
    let unreachable = OpenCodeClientError(message: "Could not reach the OpenCode server.")
    let item = OpenCodeTranscriptItem.userText(id: "message-1", text: "Hello")
    let reachable = LockIsolated(false)
    let state = makeState(session: session, initialTranscriptRequestIsExternal: true, hasRenderedFirstContentFrame: false)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.prepare = {}
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        guard reachable.value else { throw unreachable }
        return [item]
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw unreachable }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.transcriptResponse(sessionID: session.id, .failure(unreachable)))
    #expect(store.state.errorMessage == unreachable.message)

    reachable.setValue(true)
    await store.send(.requestsConnectionChanged(false))
    await store.send(.requestsConnectionChanged(true))
    #expect(store.state.errorMessage == nil)
    #expect(store.state.isLoading)
    await store.receive(\.refreshResponse)
    #expect(store.state.items == [item])
    #expect(!store.state.isLoading)
    #expect(store.state.errorMessage == nil)
    await store.skipInFlightEffects()
  }

  @Test func earlierHistoryAllowsOnlyOneInFlightPage() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let items = (0..<30).map { OpenCodeTranscriptItem.userText(id: "message-\($0)", text: "Message \($0)") }
    let requests = LockIsolated(0)
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: makeState(session: session, cachedItems: items)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, _ in
        requests.withValue { $0 += 1 }
        for await _ in gate.stream { break }
        return .init(items: items, next: nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.showEarlierTapped)
    await store.send(.showEarlierTapped)
    #expect(requests.value == 1)
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.earlierHistoryResponse)
    await store.finish()
  }

  @Test func draftSessionHasNoEarlierHistory() {
    let project = OpenCodeProject(id: "p", name: "Project", directory: "/project")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    #expect(state.isDraft)
    #expect(state.earlierHistory == .exhausted)
    #expect(!state.hasEarlierItems)
    #expect(!state.isTranscriptLoading)
    #expect(!state.showsEmptyState)
  }

  @Test func emptyStateWaitsForFreshSnapshotAndHistoryLoad() async {
    let session = testSession(id: "ses_empty", title: "Empty", updatedAt: .distantPast)
    let refreshGate = AsyncStream<Void>.makeStream()
    let historyGate = AsyncStream<Void>.makeStream()
    let hold = AsyncStream<Void>.makeStream()
    let now = Date(timeIntervalSince1970: 100)
    var initial = makeState(session: session, hasRenderedFirstContentFrame: false)
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.date.now = now
      $0.dictation.prepare = {}
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        for await _ in refreshGate.stream { break }
        return []
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in
        .init(sessions: [root], activeSessionIDs: [])
      }
      holdPendingWork(&$0, on: hold.stream)
      $0.openCodeClient.historyPage = { _, _, _ in
        for await _ in historyGate.stream { break }
        return .init(items: [], next: nil)
      }
    }

    // Before any REST snapshot succeeds, an empty cached array is still loading.
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    await store.send(.task)
    await store.receive(.refreshRequested(.open)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .open)
    }
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // The top history cell starts paging while the transcript is still empty.
    await store.send(.showEarlierTapped) {
      $0.visibleLimit = 60
      $0.earlierHistory = .loading(cursor: nil, reachedLoadedItems: false)
    }
    #expect(store.state.isLoadingEarlier)
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // Even after the page refresh returns [], the empty state waits while the
    // earlier-history spinner is still in flight.
    refreshGate.continuation.yield()
    refreshGate.continuation.finish()
    await store.receive(.refreshResponse(
      sessionID: session.id,
      requestID: 1,
      .success(.init(observed: session, items: [], scope: .page, context: .empty, observedIsRead: true))
    )) {
      $0.refresh = nil
      $0.initialTranscriptIsFresh = true
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: []))
    await store.receive(.firstContentFrameRendered) {
      $0.hasRenderedFirstContentFrame = true
      $0.requestLoadAttempt = .initial
    }
    await store.receive(.jobsResponse(sessionID: session.id, .success([])))
    await store.receive(.shellsResponse(sessionID: session.id, .success([])))
    await store.receive(.familyResponse(.success(.init(sessions: [session], activeSessionIDs: [])))) {
      $0.familyReadAt = now
      $0.pendingWorkPollSeconds = 2
    }
    #expect(store.state.isLoadingEarlier)
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // Once the history page also confirms zero messages, the empty state shows.
    historyGate.continuation.yield()
    historyGate.continuation.finish()
    await store.receive(.earlierHistoryResponse(
      sessionID: session.id,
      generation: 0,
      cursor: nil,
      .success(.init(items: [], next: nil))
    )) {
      $0.earlierHistory = .exhausted
    }
    // An empty page changes nothing Home keeps: not published.
    #expect(!store.state.isLoadingEarlier)
    #expect(!store.state.hasEarlierItems)
    #expect(!store.state.isTranscriptLoading)
    #expect(store.state.showsEmptyState)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func slowLoadAndFailedLoadNeverShowEmptyState() async {
    let session = testSession(id: "ses_kit_motion", title: "KIT MOTION", updatedAt: .distantPast)
    let timeoutError = OpenCodeClientError(message: "Couldn’t load the session transcript.")
    let loadedItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_1", text: "Audit the spring curves across the drawer and transcript"),
      .assistantMarkdown(id: "msg_2-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Checked `BottomSpring` and `DrawerGeometry`.")),
    ]
    let shouldFail = LockIsolated(true)
    let refreshGate = AsyncStream<Void>.makeStream()

    var initial = makeState(session: session, initialTranscriptRequestIsExternal: true)
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.dictation.prepare = {}
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        for await _ in refreshGate.stream { break }
        if shouldFail.value { throw timeoutError }
        return loadedItems
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
    }

    // 1. Slow initial load in flight: only loading treatment, never empty state.
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // 2. Initial external load fails: error state is set, never empty state.
    await store.send(.transcriptResponse(sessionID: session.id, .failure(timeoutError))) {
      $0.initialTranscriptRequestIsExternal = false
      $0.isLoading = false
      $0.errorMessage = timeoutError.message
    }
    await store.receive(.firstContentFrameRendered)
    #expect(store.state.errorMessage == timeoutError.message)
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // 3. Retry (.task) starts a slow refresh: loading treatment returns, never empty state.
    await store.send(.task) {
      $0.isLoading = true
      $0.errorMessage = nil
    }
    await store.receive(.refreshRequested(.open)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .open)
    }
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // 4. Slow refresh fails: error state returns, never empty state.
    refreshGate.continuation.yield()
    await store.receive(.refreshResponse(sessionID: session.id, requestID: 1, .failure(timeoutError))) {
      $0.refresh = nil
      $0.isLoading = false
      $0.errorMessage = timeoutError.message
    }
    #expect(store.state.errorMessage == timeoutError.message)
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    // 5. Retry succeeds after a slow load: messages appear, empty state never showed.
    shouldFail.setValue(false)
    await store.send(.task) {
      $0.isLoading = true
      $0.errorMessage = nil
    }
    await store.receive(.refreshRequested(.open)) {
      $0.nextRefreshID = 2
      $0.refresh = .init(id: 2, reason: .open)
    }
    #expect(store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    refreshGate.continuation.yield()
    refreshGate.continuation.finish()
    await store.receive(.refreshResponse(
      sessionID: session.id,
      requestID: 2,
      .success(.init(observed: session, items: loadedItems, scope: .page, context: .empty, observedIsRead: true))
    )) {
      $0.refresh = nil
      $0.initialTranscriptIsFresh = true
      $0.isLoading = false
      $0.items = loadedItems
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: loadedItems))
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)
    await store.finish()
  }

  @Test func draftBecomingSessionMarksTranscriptFreshAndShowsEmptyStateWhenCleared() async {
    let project = OpenCodeProject(id: "p", name: "Project", directory: "/project")
    let created = testSession(id: "ses_from_draft", title: "New session", updatedAt: .distantPast)
    let hold = AsyncStream<Void>.makeStream()

    var initial = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      holdPendingWork(&$0, on: hold.stream)
    }

    #expect(store.state.isDraft)
    #expect(!store.state.initialTranscriptIsFresh)
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    await store.send(.sessionCreated(created)) {
      $0.draftBecameSessionID = created.id
      $0.initialTranscriptIsFresh = true
      $0.session = created
      $0.familySessions = [created]
      $0.familyRootID = created.id
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }
    #expect(!store.state.isDraft)
    #expect(store.state.initialTranscriptIsFresh)
    #expect(!store.state.isTranscriptLoading)
    #expect(store.state.showsEmptyState)

    await store.skipInFlightEffects(strict: false)
  }

  @Test func failedRefreshPreservesEmptyOrActiveSessionAndSendOrContentClearsError() async {
    let session = testSession(id: "ses_guard", title: "Guard", updatedAt: .distantPast)
    let loadError = OpenCodeClientError(message: "Couldn’t load the session transcript.")
    let gate = AsyncStream<Void>.makeStream()

    var initial = makeState(session: session, initialTranscriptRequestIsExternal: true)
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    initial.initialTranscriptIsFresh = true
    initial.isLoading = false
    initial.earlierHistory = .exhausted

    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        for await _ in gate.stream { break }
        throw loadError
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        for await _ in gate.stream { break }
      }
    }

    // 1. A session already showing its empty state keeps it when a later refresh fails.
    #expect(store.state.showsEmptyState)
    await store.send(.refreshRequested(.invalidation)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .invalidation)
    }
    #expect(!store.state.isTranscriptLoading)
    #expect(store.state.showsEmptyState)

    gate.continuation.yield()
    await store.receive(.refreshResponse(sessionID: session.id, requestID: 1, .failure(loadError))) {
      $0.refresh = nil
    }
    #expect(store.state.errorMessage == nil)
    #expect(store.state.showsEmptyState)

    // 2. A session with a queued/steering input or Working never gets replaced by "Couldn't Load Session".
    var queuedState = initial
    queuedState.initialTranscriptIsFresh = false
    queuedState.initialTranscriptRequestIsExternal = true
    queuedState.isLoading = true
    queuedState.queuedInputs = [OpenCodePendingInput(id: "msg_q", text: "Queued prompt", delivery: .queue)]
    await store.send(.previewStateReplaced(queuedState)) {
      $0 = queuedState
    }
    await store.send(.transcriptResponse(sessionID: session.id, .failure(loadError))) {
      $0.initialTranscriptRequestIsExternal = false
      $0.isLoading = false
      $0.loadError = loadError.message
    }
    await store.receive(.firstContentFrameRendered)
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)

    var runningState = initial
    runningState.initialTranscriptIsFresh = false
    runningState.initialTranscriptRequestIsExternal = false
    runningState.isExternallyActive = true
    await store.send(.previewStateReplaced(runningState)) {
      $0 = runningState
      $0.workingRun = WorkingRun(counter: 1, startID: 1, key: session.id, sawStart: true)
    }
    await store.send(.refreshRequested(.runState)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .runState)
    }
    gate.continuation.yield()
    await store.receive(.refreshResponse(sessionID: session.id, requestID: 1, .failure(loadError))) {
      $0.refresh = nil
      $0.loadError = loadError.message
    }
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)

    // 3. When idle and uncached, a failed read sets errorMessage, and arriving live content clears it.
    var coldFailed = initial
    coldFailed.initialTranscriptIsFresh = false
    coldFailed.initialTranscriptRequestIsExternal = false
    coldFailed.errorMessage = loadError.message
    await store.send(.previewStateReplaced(coldFailed)) {
      $0 = coldFailed
    }
    #expect(store.state.errorMessage == loadError.message)
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_live", ordinal: 0, delta: "Streaming reply"),
    ])) {
      $0.isExternallyActive = true
      $0.workingRun = WorkingRun(counter: 1, startID: 1, key: session.id, sawStart: true, baseline: "msg_live-text-0")
      $0.streamIsHealthy = true
      $0.streamSupportsProjection = true
      $0.projectedMessageIDs = ["msg_live"]
      $0.lastProjectedMessageID = "msg_live"
      $0.liveText = ["msg_live-text-0": "Streaming reply"]
      $0.items = [
        .assistantMarkdown(
          id: "msg_live-text-0",
          blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming reply"), inProgress: true
        ),
      ]
    }
    #expect(store.state.errorMessage == nil)

    // 4. Reset to an idle cold-load error and verify sending from the composer clears errorMessage.
    var sendFailed = initial
    sendFailed.initialTranscriptIsFresh = false
    sendFailed.initialTranscriptRequestIsExternal = false
    sendFailed.errorMessage = loadError.message
    sendFailed.draft = "Start anyway"
    await store.send(.previewStateReplaced(sendFailed)) {
      $0 = sendFailed
    }
    #expect(store.state.errorMessage == loadError.message)
    await store.send(.sendTapped) {
      $0.draftState = .init()
      $0.runWorkGeneration = 1
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates = ["msg_00000000000100000000000000": .init(requestEpoch: 1)]
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "Start anyway")]
      $0.lastSentItemID = "msg_00000000000100000000000000"
      $0.sendGeneration = 1
      $0.workingRun.counter = 1
      $0.workingRun.startID = 1
      $0.workingRun.sawStart = true
      $0.workingRun.startTurn = "msg_00000000000100000000000000"
      $0.workingRun.key = session.id
    }
    #expect(store.state.errorMessage == nil)

    await store.skipInFlightEffects(strict: false)
  }

  @Test func draftCreatedSessionHiddenAndShownAgainKeepsEmptyState() async {
    let project = OpenCodeProject(id: "p", name: "Project", directory: "/project")
    let created = testSession(id: "ses_from_draft", title: "New session", updatedAt: .distantPast)
    let hold = AsyncStream<Void>.makeStream()

    var initial = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    initial.isVisible = true
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      holdPendingWork(&$0, on: hold.stream)
    }

    await store.send(.sessionCreated(created)) {
      $0.draftBecameSessionID = created.id
      $0.initialTranscriptIsFresh = true
      $0.session = created
      $0.familySessions = [created]
      $0.familyRootID = created.id
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }
    #expect(store.state.showsEmptyState)
    #expect(!store.state.isTranscriptLoading)

    await store.send(.visibilityChanged(false)) {
      $0.isVisible = false
    }
    #expect(store.state.initialTranscriptIsFresh)
    #expect(!store.state.isTranscriptLoading)
    #expect(store.state.showsEmptyState)

    await store.send(.visibilityChanged(true)) {
      $0.isVisible = true
    }
    #expect(store.state.initialTranscriptIsFresh)
    #expect(!store.state.isTranscriptLoading)
    #expect(store.state.showsEmptyState)
    #expect(store.state.errorMessage == nil)

    await store.skipInFlightEffects(strict: false)
  }

  @Test func failedSendDeletedAfterClearingLoadErrorRestoresErrorWithoutSpinner() async {
    let session = testSession(id: "ses_send_fail", title: "Send Fail", updatedAt: .distantPast)
    let loadError = OpenCodeClientError(message: "Couldn’t load the session transcript.")
    let sendError = OpenCodeClientError(message: "Couldn’t send prompt.")
    let messageID = "msg_00000000000100000000000000"

    var initial = makeState(session: session, initialTranscriptRequestIsExternal: true, draft: "Start anyway")
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]

    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        throw sendError
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }

    await store.send(.transcriptResponse(sessionID: session.id, .failure(loadError))) {
      $0.initialTranscriptRequestIsExternal = false
      $0.isLoading = false
      $0.loadError = loadError.message
    }
    await store.receive(.firstContentFrameRendered)
    #expect(store.state.errorMessage == loadError.message)
    #expect(!store.state.isTranscriptLoading)

    await store.send(.sendTapped) {
      $0.draftState = .init()
      $0.runWorkGeneration = 1
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates = [messageID: .init(requestEpoch: 1)]
      $0.optimisticPromptIDs = [messageID]
      $0.items = [.userText(id: messageID, text: "Start anyway")]
      $0.lastSentItemID = messageID
      $0.sendGeneration = 1
      $0.workingRun.counter = 1
      $0.workingRun.startID = 1
      $0.workingRun.sawStart = true
      $0.workingRun.startTurn = messageID
      $0.workingRun.key = session.id
    }
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)

    let pending = SessionFeature.PendingPrompt(
      messageID: messageID,
      text: "Start anyway",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 1,
      model: nil
    )
    await store.receive(.promptFailed(sessionID: session.id, sendError, pending)) {
      $0.isAwaitingReply = false
      $0.promptStates = [:]
      $0.failedSends = [.init(pending: pending, reason: sendError.message)]
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: []))
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)

    await store.send(.failedSendDeleteTapped(messageID)) {
      $0.failedSends = []
      $0.items = []
      $0.optimisticPromptIDs = []
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: []))
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)
    #expect(store.state.errorMessage == loadError.message)
  }

  @Test func cancellingQueuedInputAfterFailedLoadShowsErrorWithoutSpinner() async {
    let session = testSession(id: "ses_queued_fail", title: "Queued Fail", updatedAt: .distantPast)
    let loadError = OpenCodeClientError(message: "Couldn’t load the session transcript.")

    var initial = makeState(session: session, initialTranscriptRequestIsExternal: true)
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    initial.queuedInputs = [OpenCodePendingInput(id: "msg_q", text: "Queued prompt", delivery: .queue)]

    let store = TestStore(initialState: initial) { SessionFeature() }

    await store.send(.transcriptResponse(sessionID: session.id, .failure(loadError))) {
      $0.initialTranscriptRequestIsExternal = false
      $0.isLoading = false
      $0.loadError = loadError.message
    }
    await store.receive(.firstContentFrameRendered)
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)

    await store.send(.inputCancelled("msg_q")) {
      $0.queuedInputs = []
      $0.cancelledInputIDs = ["msg_q"]
    }
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)
    #expect(store.state.errorMessage == loadError.message)
  }

  @Test func failedInitialLoadWhileRunningOrQueuedFiresFirstContentFrameRendered() async {
    let session = testSession(id: "ses_cold_poll", title: "Cold Poll", updatedAt: .distantPast)
    let loadError = OpenCodeClientError(message: "Couldn’t load the session transcript.")
    let model = OpenCodeModel(modelID: "m", providerID: "p", name: "Model")
    let now = Date(timeIntervalSince1970: 100)
    let hold = AsyncStream<Void>.makeStream()

    var initial = makeState(session: session, initialTranscriptRequestIsExternal: true, isRunning: true, hasRenderedFirstContentFrame: false)
    initial.queuedInputs = [OpenCodePendingInput(id: "msg_q", text: "Queued prompt", delivery: .queue)]

    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.date.now = now
      $0.dictation.prepare = {}
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [model]) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in
        .init(sessions: [root], activeSessionIDs: [root.id])
      }
      holdPendingWork(&$0, on: hold.stream)
    }

    await store.send(.transcriptResponse(sessionID: session.id, .failure(loadError))) {
      $0.initialTranscriptRequestIsExternal = false
      $0.isLoading = false
      $0.loadError = loadError.message
    }
    await store.receive(.firstContentFrameRendered) {
      $0.hasRenderedFirstContentFrame = true
      $0.isLoadingModels = true
      $0.requestLoadAttempt = .initial
      // The catalogue answer lands before this receive is checked, and shared state is live.
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [model]) }
    }
    await store.receive(.modelsResponse(.success(.init(models: [model])))) {
      $0.isLoadingModels = false
      $0.models = [model]
    }
    await store.receive(.jobsResponse(sessionID: session.id, .success([])))
    await store.receive(.shellsResponse(sessionID: session.id, .success([])))
    await store.receive(.familyResponse(.success(.init(sessions: [session], activeSessionIDs: [session.id])))) {
      $0.familyReadAt = now
      $0.pendingWorkPollSeconds = 2
    }
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)

    await store.skipInFlightEffects(strict: false)
  }

  @Test func failedSendDeletedDuringInitialLoadSettlesWithoutPermanentSpinner() async {
    let session = testSession(id: "ses_restored_fail", title: "Restored Fail", updatedAt: .distantPast)
    let loadError = OpenCodeClientError(message: "Couldn’t load the session transcript.")
    let messageID = "msg_failed_restored"
    let now = Date(timeIntervalSince1970: 100)
    let refreshGate = AsyncStream<Void>.makeStream()
    let hold = AsyncStream<Void>.makeStream()
    let pending = SessionFeature.PendingPrompt(
      messageID: messageID,
      text: "Restored failed prompt",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 0,
      model: nil
    )

    var initial = makeState(session: session, hasRenderedFirstContentFrame: false)
    initial.models = [OpenCodeModel(modelID: "m", providerID: "p", name: "Model")]
    initial.failedSends = [.init(pending: pending, reason: "Couldn’t send prompt.")]
    initial.optimisticPromptIDs = [messageID]
    initial.items = [.userText(id: messageID, text: pending.text)]

    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.date.now = now
      $0.continuousClock = TestClock()
      $0.dictation.prepare = {}
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        for await _ in refreshGate.stream { break }
        throw loadError
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in
        .init(sessions: [root], activeSessionIDs: [])
      }
      holdPendingWork(&$0, on: hold.stream)
    }

    // 1. Visibility starts `.open` because `cacheableItems` is empty even with a restored failed send.
    await store.send(.visibilityChanged(true)) {
      $0.isVisible = true
    }
    await store.receive(.refreshRequested(.open)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .open)
      $0.resync = .init(refreshID: 1)
    }

    // 2. Deleting the failed send while the initial refresh is in flight shows loading until it settles,
    // then `.refreshResponse` fires `.firstContentFrameRendered` and surfaces the load error.
    await store.send(.failedSendDeleteTapped(messageID)) {
      $0.failedSends = []
      $0.items = []
      $0.optimisticPromptIDs = []
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: []))
    #expect(store.state.isTranscriptLoading)

    refreshGate.continuation.yield()
    refreshGate.continuation.finish()
    await store.receive(.refreshResponse(sessionID: session.id, requestID: 1, .failure(loadError))) {
      $0.refresh = nil
      $0.resync = nil
      $0.loadError = loadError.message
    }
    await store.receive(.firstContentFrameRendered) {
      $0.hasRenderedFirstContentFrame = true
      $0.requestLoadAttempt = .initial
    }
    await store.receive(.jobsResponse(sessionID: session.id, .success([])))
    await store.receive(.shellsResponse(sessionID: session.id, .success([])))
    await store.receive(.familyResponse(.success(.init(sessions: [session], activeSessionIDs: [])))) {
      $0.familyReadAt = now
      $0.pendingWorkPollSeconds = 2
    }
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)
    #expect(store.state.errorMessage == loadError.message)

    // 3. When an external initial transcript fails while a restored failed send is still on screen,
    // `loadError` is recorded so deleting the failed send later reveals the error instead of a spinner.
    var externalState = initial
    externalState.hasRenderedFirstContentFrame = true
    externalState.initialTranscriptRequestIsExternal = true
    externalState.isLoading = true
    await store.send(.previewStateReplaced(externalState)) {
      $0 = externalState
    }
    await store.send(.transcriptResponse(sessionID: session.id, .failure(loadError))) {
      $0.initialTranscriptRequestIsExternal = false
      $0.isLoading = false
      $0.loadError = loadError.message
    }
    #expect(store.state.errorMessage == nil)
    #expect(!store.state.isTranscriptLoading)

    await store.send(.failedSendDeleteTapped(messageID)) {
      $0.failedSends = []
      $0.items = []
      $0.optimisticPromptIDs = []
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: []))
    #expect(!store.state.isTranscriptLoading)
    #expect(!store.state.showsEmptyState)
    #expect(store.state.errorMessage == loadError.message)

    await store.skipInFlightEffects(strict: false)
  }

  @Test func earlierHistoryPagesBeyondTwoHundredMessages() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let items = (0..<240).map { OpenCodeTranscriptItem.userText(id: "message-\($0)", text: "Message \($0)") }
    let requests = LockIsolated<[String?]>([])
    let store = TestStore(initialState: makeState(session: session, cachedItems: Array(items.suffix(30)))) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, cursor throws(OpenCodeClientError) in
        requests.withValue { $0.append(cursor) }
        let end = cursor.flatMap(Int.init) ?? items.count
        let start = max(0, end - 40)
        return OpenCodeTranscriptPage(items: Array(items[start..<end]), next: start > 0 ? String(start) : nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    for (index, end) in stride(from: 240, through: 40, by: -40).enumerated() {
      let start = end - 40
      let cursor = end == 240 ? nil : String(end)
      let page = OpenCodeTranscriptPage(items: Array(items[start..<end]), next: start > 0 ? String(start) : nil)
      if index == 0 {
        await store.send(.showEarlierTapped)
      } else if index == 1 {
        await store.receive(.fillEarlierHistory)
      } else {
        await store.send(.showEarlierTapped)
      }
      await store.receive(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: cursor, .success(page)))
    }
    await store.send(.showEarlierTapped)
    #expect(store.state.items == items)
    #expect(store.state.earlierHistory == .exhausted)
    #expect(!store.state.hasEarlierItems)
    #expect(requests.value == [nil, "200", "160", "120", "80", "40"])
    await store.finish()
  }

  @Test func latestSnapshotDoesNotFinishEarlierHistoryRequest() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let item = OpenCodeTranscriptItem.userText(id: "message", text: "Latest")
    var state = makeState(session: session, cachedItems: [item])
    state.earlierHistory = .loading(cursor: nil, reachedLoadedItems: false)
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.transcriptResponse(sessionID: session.id, .success([item])))
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.isLoadingEarlier)
    // A page of rows already loaded changes nothing Home keeps: not published.
    await store.send(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: nil, .success(.init(items: [item], next: nil)))) {
      $0.earlierHistory = .exhausted
      $0.earlierHistoryInsertionID = item.id
    }
    await store.finish()
  }
}
