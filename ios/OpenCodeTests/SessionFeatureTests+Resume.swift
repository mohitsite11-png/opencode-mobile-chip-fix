import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test func cachedReplySurvivesAnOmittingOpenReadBeforeItsFirstDelta() async throws {
    let session = testSession(id: "ses_cached", title: "Cached reply")
    let user = OpenCodeTranscriptItem.userText(id: "prompt", text: "Go")
    let stale = OpenCodeTranscriptItem.assistantMarkdown(id: "reply-text-0", blocks: [])
    let previous = TestStore(initialState: makeState(session: session, cachedItems: [user, stale])) { SessionFeature() }
    previous.exhaustivity = .off(showSkippedAssertions: false)
    await previous.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "reply", ordinal: 1, delta: "First words"),
    ]))

    // Home stores the cacheable rows, including their rendered Markdown;
    // the new visit has neither the old raw text nor its projection IDs.
    let saved = try JSONEncoder().encode(previous.state.cacheableItems)
    let cached = try JSONDecoder().decode([OpenCodeTranscriptItem].self, from: saved)
    let partial = try #require(cached.last)
    #expect(partial.isInProgressText)
    let store = TestStore(initialState: SessionFeature.State(server: testServer, session: session, cachedItems: cached, isRunning: true)) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.transcriptResponse(sessionID: session.id, .success([user])))
    #expect(store.state.items == [user, partial])
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "reply", ordinal: 1, delta: " tail after gap"),
    ]))
    #expect(store.state.items == [user, partial])
    #expect(store.state.liveText.isEmpty)
    let final = OpenCodeTranscriptItem.assistantMarkdown(id: partial.id, blocks: OpenCodeMarkdownBlock.blocks(from: "First words, middle, tail after gap"))
    await store.send(.transcriptResponse(sessionID: session.id, .success([user, final])))
    #expect(store.state.items == [user, final])
  }

  @Test func streamGapRejectsPreGapReadAndReconnectRefetchesWithoutDuplicatingText() async {
    let session = testSession(id: "ses_gap", title: "Gap")
    let partial = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello"))
    let complete = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello world"))
    var state = makeState(session: session, cachedItems: [partial])
    state.streamIsHealthy = true
    state.isExternallyActive = true
    state.liveText = ["msg_reply-text-0": "Hello"]
    state.projectedMessageIDs = ["msg_reply"]
    state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: .watchdog)
    state.refresh?.racedEvents = [.textStarted(messageID: "msg_reply", ordinal: 0)]
    let reads = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        reads.withValue { $0 += 1 }
        return [complete]
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    await store.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.streamIsHealthy = false
      $0.requestFailureAwaitingReconnect = true
      $0.liveText = [:]
      $0.refresh = nil
    }
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: [partial], scope: .page))))
    // Reconnect must not join the old watchdog read. Keep the full refresh
    // machinery; incidental family/cache publications are covered elsewhere.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.eventStreamConnected(testServer))
    await store.receive(.refreshRequested(.reconnect))
    await store.receive(\.refreshResponse)
    await store.finish()
    #expect(reads.value == 1)
    #expect(store.state.items == [complete])
    #expect(store.state.liveText.isEmpty)
  }

  /// A reconnect mid-reply loses the deltas sent during the gap (`/api/event`
  /// has no resume). The row keeps what it showed rather than restarting
  /// from the first post-gap delta, and the part's end brings the whole text
  /// once.
  @Test func reconnectMidReplyKeepsTheRowUntilItsTextEnds() async {
    let session = testSession(id: "ses_gap", title: "Gap")
    let id = "msg_reply-text-0"
    let shown = OpenCodeTranscriptItem.assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: "The first half of a long"))
    let whole = OpenCodeTranscriptItem.assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: "The first half of a long reply, and its end."))
    var state = makeState(session: session, cachedItems: [shown])
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    state.isExternallyActive = true
    state.liveText = [id: "The first half of a long"]
    state.projectedMessageIDs = ["msg_reply"]
    state.lastProjectedMessageID = "msg_reply"
    // The reconnect's REST read is in flight (REST omits the unfinished part).
    state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: .reconnect)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.runningShells = { _, _ in [] }
    }

    await store.send(.eventStreamConnected(testServer)) {
      $0.streamSupportsProjection = false
      $0.liveText = [:]
      $0.lastProjectedMessageID = nil
    }
    // A new stream relists shells: an exit may have been missed.
    await store.receive(\.shellsResponse)
    await store.receive(\.jobsResponse)
    // " reply, and" was sent during the gap; the first delta after it
    // must neither replace the row nor append past the hole.
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_reply", ordinal: 0, delta: " its"),
    ])) {
      $0.streamSupportsProjection = true
      $0.lastProjectedMessageID = "msg_reply"
    }
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_reply", ordinal: 0, delta: " end."),
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "The first half of a long reply, and its end."),
    ])) {
      $0.items = [whole]
      $0.refresh?.racedEvents = [.textEnded(messageID: "msg_reply", ordinal: 0, text: "The first half of a long reply, and its end.")]
    }
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply"))) {
      $0.refresh?.followup = .settlement(messageID: "msg_reply")
    }
    #expect(store.state.items.filter { $0.id == id } == [whole])
  }

  @Test func mergeDropsHeldRowsThatTheWindowAlsoContains() {
    // A restored snapshot can hold a row *before* the window start that the
    // fresh window also contains (history rewritten under the same session).
    // The window wins; the transcript must never carry the id twice.
    let stale = OpenCodeTranscriptItem.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: "old"))
    let existing: [OpenCodeTranscriptItem] = [
      .userText(id: "u0", text: "old"), stale, .userText(id: "w1", text: "w1"), .userText(id: "w2", text: "w2"),
    ]
    let fetched: [OpenCodeTranscriptItem] = [
      .userText(id: "w1", text: "w1"), .userText(id: "w2", text: "w2"),
      .userText(id: "u9", text: "new"), .assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: "new")),
    ]
    let merged = SessionFeature.mergeTranscript(fetched: fetched, into: existing)
    #expect(merged.map(\.id) == ["u0", "w1", "w2", "u9", "reply"])
    #expect(merged.last == .assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: "new")))
  }

  @Test func replayedOlderPageNeverDuplicatesTranscriptIDs() async {
    let session = testSession(id: "ses_history", title: "History", updatedAt: .distantPast)
    let older = OpenCodeTranscriptItem.userText(id: "m1", text: "Older")
    let latest = OpenCodeTranscriptItem.userText(id: "m2", text: "Latest")
    var state = makeState(session: session, cachedItems: [older, latest])
    state.earlierHistory = .loading(cursor: "c1", reachedLoadedItems: true)
    let store = TestStore(initialState: state) { SessionFeature() }
    // A page whose rows already arrived (overlapping paging, replayed cursor)
    // must not prepend them a second time: the list keys its snapshot on ids.
    await store.send(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: "c1", .success(.init(items: [older], next: nil)))) {
      $0.earlierHistory = .exhausted
      $0.earlierHistoryInsertionID = older.id
    }
    #expect(Set(store.state.items.map(\.id)).count == store.state.items.count)
    await store.finish()
  }

  @Test func switchingSessionsCancelsHistoryAndRejectsOldVisitResponses() async {
    let root = testSession(id: "ses_root", title: "Root", updatedAt: .distantPast)
    let child = testSession(id: "ses_child", title: "Child", updatedAt: .distantPast, parentID: root.id)
    let item = OpenCodeTranscriptItem.userText(id: "latest", text: "Latest")
    var state = makeState(session: root, cachedItems: [item], hasRenderedFirstContentFrame: true)
    state.initialTranscriptIsFresh = true
    state.familySessions = [root, child]
    state.earlierHistory = .paging(cursor: "older")
    let (pages, continuation) = AsyncStream<OpenCodeTranscriptPage>.makeStream()
    defer { continuation.finish() }
    let cancelled = LockIsolated(false)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, _ throws(OpenCodeClientError) in
        for await page in pages { return page }
        cancelled.setValue(Task.isCancelled)
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let history = await store.send(.showEarlierTapped)
    await store.send(.familyPicked(child.id))
    await history.finish()
    #expect(cancelled.value)
    #expect(!store.state.isLoadingEarlier)
    #expect(store.state.earlierHistory == .unknownEdge)
    await store.send(.familyPicked(root.id))
    await store.send(.earlierHistoryResponse(sessionID: root.id, generation: 0, cursor: "older", .success(.init(items: [.userText(id: "stale", text: "Old visit")], next: nil))))
    #expect(store.state.items == [item])
    #expect(store.state.earlierHistory == .unknownEdge)
    await store.skipInFlightEffects()
  }

  @Test(arguments: [false, true])
  func newestWindowJumpReopensExhaustedHistoryAndCursorFillsInteriorGap(splitAcrossPages: Bool) async {
    let session = testSession(id: "ses_root", title: "Root")
    let first = OpenCodeTranscriptItem.userText(id: "msg_first", text: "First")
    let missing = OpenCodeTranscriptItem.userText(id: "msg_middle", text: "Originally queued")
    let later = OpenCodeTranscriptItem.userText(id: "msg_later", text: "After the prompt")
    let last = OpenCodeTranscriptItem.userText(id: "msg_last", text: "Newest authoritative text")
    var state = makeState(session: session, cachedItems: [first])
    state.earlierHistory = .exhausted
    state.initialTranscriptIsFresh = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, cursor in
        switch cursor {
        case nil: .init(items: [later, .userText(id: "msg_last", text: "Stale page text")], next: splitAcrossPages ? "middle" : "oldest")
        case "middle": .init(items: [missing], next: "oldest")
        default: .init(items: splitAcrossPages ? [first] : [first, missing], next: nil)
        }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.transcriptResponse(sessionID: session.id, .success([last])))
    #expect(store.state.earlierHistory == .unknownEdge)
    #expect(store.state.items == [first, last])
    #expect(store.state.historyGeneration == 0, "Repairing a gap must not reset the reader's viewport")
    await store.send(.showEarlierTapped)
    await store.receive(\.earlierHistoryResponse)
    await store.receive(\.earlierHistoryResponse)
    if splitAcrossPages { await store.receive(\.earlierHistoryResponse) }
    await store.finish()
    #expect(store.state.items == [first, missing, later, last])
    #expect(store.state.earlierHistory == .exhausted)
  }

  @Test func historyGapRepairRejectsCursorResponsesFromBeforeTheGap() async {
    let session = testSession(id: "ses_root", title: "Root")
    var state = makeState(session: session)
    state.earlierHistoryGeneration = 1
    state.earlierHistory = .loading(cursor: nil, reachedLoadedItems: false)
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: nil, .success(.init(items: [], next: nil))))
    #expect(store.state.isLoadingEarlier)
  }

  @Test
  func returningToAlreadyViewedSessionStillLoadsLatestTranscript() async {
    let session = testSession(id: "ses_resume", title: "Resume", updatedAt: .distantPast, idleMilliseconds: 1234, viewedMilliseconds: 1234)
    let items: [OpenCodeTranscriptItem] = [.assistantMarkdown(id: "final", blocks: OpenCodeMarkdownBlock.blocks(from: "Finished while away"))]
    let store = TestStore(initialState: makeState(session: session, cachedItems: items)) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in items }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in Issue.record("Already viewed completion needs no new receipt") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.visibilityChanged(true))
    await store.send(.firstContentFrameRendered)
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.items == items)
    await store.finish()
  }

  func makeResumeStore(
    clock: TestClock<Duration>,
    gate: AsyncStream<Void>,
    cachedItems: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Ready")],
    transcriptResult: Result<[OpenCodeTranscriptItem], OpenCodeClientError>? = nil
  ) -> TestStoreOf<SessionFeature> {
    let session = testSession(id: "ses_resume", title: "Resume")
    var state = makeState(session: session, cachedItems: cachedItems)
    state.hasRenderedFirstContentFrame = true
    let result = transcriptResult ?? .success(cachedItems)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        for await _ in gate { break }
        return try result.get()
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// A read that ends within 350 ms (a quick sync) never shows the cue.
  @Test
  func quickResumeRefreshNeverShowsSyncCue() async {
    let clock = TestClock()
    let gate = AsyncStream<Void>.makeStream()
    let store = makeResumeStore(clock: clock, gate: gate.stream)

    await store.send(.visibilityChanged(true))
    #expect(!store.state.isResyncing)
    await clock.advance(by: .milliseconds(349))
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(!store.state.isResyncing)
    await store.receive(\.acceptedTranscriptUpdated)
    await clock.advance(by: .seconds(2))
    #expect(!store.state.isResyncing)
    await store.finish()
  }

  /// Once shown, the cue holds 900 ms even when the read ends just after.
  @Test
  func slowResumeRefreshHoldsCueForItsMinimum() async {
    let clock = TestClock()
    let gate = AsyncStream<Void>.makeStream()
    let store = makeResumeStore(clock: clock, gate: gate.stream)

    await store.send(.visibilityChanged(true))
    await clock.advance(by: .milliseconds(349))
    #expect(!store.state.isResyncing)
    await clock.advance(by: .milliseconds(1))
    await store.receive(.resyncDelayElapsed(refreshID: 1))
    #expect(store.state.isResyncing)
    await clock.advance(by: .milliseconds(50))
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    await clock.advance(by: .milliseconds(849))
    #expect(store.state.isResyncing)
    await clock.advance(by: .milliseconds(1))
    await store.receive(.resyncMinimumElapsed)
    #expect(!store.state.isResyncing)
    await store.finish()
  }

  /// A read longer than the minimum keeps the cue until it ends, then lets
  /// it go at once.
  @Test
  func longResumeRefreshShowsCueUntilItsResponse() async {
    let clock = TestClock()
    let gate = AsyncStream<Void>.makeStream()
    let store = makeResumeStore(clock: clock, gate: gate.stream)

    await store.send(.visibilityChanged(true))
    await clock.advance(by: .milliseconds(350))
    await store.receive(.resyncDelayElapsed(refreshID: 1))
    await clock.advance(by: .milliseconds(900))
    await store.receive(.resyncMinimumElapsed)
    #expect(store.state.isResyncing)
    await clock.advance(by: .seconds(1))
    #expect(store.state.isResyncing)
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(!store.state.isResyncing)
    await store.finish()
  }

  /// Back-to-back reads (the resume's, then the reconnect's) keep one cue:
  /// the second neither hides it nor waits out the delay again, and the
  /// minimum counts from when it first showed.
  @Test
  func backToBackReadsKeepOneContinuousCue() async {
    let clock = TestClock()
    let gate = AsyncStream<Void>.makeStream()
    let store = makeResumeStore(clock: clock, gate: gate.stream)

    await store.send(.visibilityChanged(true))
    await clock.advance(by: .milliseconds(350))
    await store.receive(.resyncDelayElapsed(refreshID: 1))
    await clock.advance(by: .milliseconds(150))
    gate.continuation.yield()
    await store.receive(\.refreshResponse)
    #expect(store.state.isResyncing)

    await store.send(.eventStreamConnected(testServer))
    await store.receive(\.refreshRequested)
    #expect(store.state.refresh?.id == 2)
    #expect(store.state.isResyncing)
    #expect(store.state.resync?.refreshID == 2)
    await clock.advance(by: .milliseconds(749))
    #expect(store.state.isResyncing)
    await clock.advance(by: .milliseconds(1))
    await store.receive(.resyncMinimumElapsed)
    // The minimum passed during the second read: it waits for that read.
    #expect(store.state.isResyncing)
    await clock.advance(by: .milliseconds(300))
    #expect(store.state.isResyncing)
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(!store.state.isResyncing)
    await store.finish()
  }

  /// Flapping reads: a quick read just after the cue lets go starts over,
  /// unshown, and stays hidden when it ends within the delay.
  @Test
  func aQuickReadAfterTheCueEndsStaysHidden() async {
    let clock = TestClock()
    let gate = AsyncStream<Void>.makeStream()
    let store = makeResumeStore(clock: clock, gate: gate.stream)

    await store.send(.visibilityChanged(true))
    await clock.advance(by: .milliseconds(350))
    await store.receive(.resyncDelayElapsed(refreshID: 1))
    await clock.advance(by: .milliseconds(1_000))
    await store.receive(.resyncMinimumElapsed)
    gate.continuation.yield()
    await store.receive(\.refreshResponse)
    #expect(!store.state.isResyncing)

    await store.send(.eventStreamConnected(testServer))
    await store.receive(\.refreshRequested)
    #expect(!store.state.isResyncing)
    await clock.advance(by: .milliseconds(200))
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    await clock.advance(by: .seconds(1))
    #expect(!store.state.isResyncing)
    await store.finish()
  }

  @Test func failedResumeKeepsCachedRowsAndSettlesIntoLastKnownState() async {
    let clock = TestClock()
    let cached: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Cached")]
    let gate = AsyncStream<Void>.makeStream()
    let store = makeResumeStore(
      clock: clock,
      gate: gate.stream,
      cachedItems: cached,
      transcriptResult: .failure(OpenCodeClientError(message: "Offline"))
    )

    await store.send(.visibilityChanged(true))
    await clock.advance(by: .milliseconds(350))
    await store.receive(.resyncDelayElapsed(refreshID: 1))
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(store.state.items == cached)
    #expect(store.state.refreshFailed)
    #expect(store.state.isResyncing)
    await clock.advance(by: .milliseconds(900))
    await store.receive(.resyncMinimumElapsed)
    #expect(!store.state.isResyncing)
    await store.finish()
  }

  @Test func duplicateVisibleNotificationDoesNotRestartFreshness() async {
    let session = testSession(id: "ses_resume", title: "Resume")
    var state = makeState(session: session, cachedItems: [.userText(id: "m1", text: "Cached")])
    state.hasRenderedFirstContentFrame = true
    let gate = AsyncStream<Void>.makeStream()
    let reads = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        reads.withValue { $0 += 1 }
        for await _ in gate.stream { break }
        return []
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.visibilityChanged(true))
    await store.send(.visibilityChanged(true))
    #expect(reads.value == 1)
    gate.continuation.finish()
    await store.skipInFlightEffects()
  }

  @Test
  func visibleSessionAcknowledgesOnlyObservedIdleAfterLoadingItsTranscript() async {
    let observed = testSession(id: "ses_view", title: "Viewed", updatedAt: .distantPast, idleMilliseconds: 1234, viewedMilliseconds: 1000)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "message", text: "Loaded result")]
    let store = TestStore(initialState: makeState(session: observed, cachedItems: items)) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, id in #expect(id == observed.id); return observed }
      $0.openCodeClient.transcript = { _, id, _ in #expect(id == observed.id); return items }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.viewSession = { _, id, idle in #expect(id == observed.id); #expect(idle == 1234) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.visibilityChanged(true)) { $0.isVisible = true }
    await store.send(.firstContentFrameRendered)
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    await store.receive(.viewAcknowledged(sessionID: observed.id, idle: 1234)) {
      $0.viewedIdle[observed.id] = 1234
      $0.session?.viewedMilliseconds = 1234
    }
    await store.send(.visibilityChanged(false)) { $0.isVisible = false }
    // A response from before the screen was hidden cannot acknowledge a newer idle.
    var newer = observed
    newer.idleMilliseconds = 2000
    await store.send(.refreshResponse(
      sessionID: observed.id, requestID: 1,
      .success(.init(observed: newer, items: items, scope: .page))
    ))
    await store.finish()
  }

  @Test
  func catchUpCardShowsTheSessionWithoutSendingAReadReceipt() async {
    let observed = testSession(id: "ses_card", title: "Card", updatedAt: .distantPast, idleMilliseconds: 1234, viewedMilliseconds: 1000)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "message", text: "Loaded result")]
    var state = makeState(session: observed, cachedItems: items)
    state.readsOnView = false
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in observed }
      $0.openCodeClient.transcript = { _, _, _ in items }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in Issue.record("Only the reader's swipe marks a catch-up card read") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.visibilityChanged(true)) { $0.isVisible = true }
    await store.send(.firstContentFrameRendered)
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    await store.send(.visibilityChanged(false))
    await store.finish()
    #expect(store.state.viewedIdle.isEmpty)
  }
}
