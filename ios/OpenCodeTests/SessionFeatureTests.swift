import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct SessionFeatureTests {
  @Test func workingDescendantsRemainVisibleAfterParentSettles() async {
    let root = testSession(id: "root", title: "Main")
    let child = testSession(id: "child", title: "Research", parentID: root.id)
    let nested = testSession(id: "nested", title: "Check sources", parentID: child.id)
    let unrelated = testSession(id: "other", title: "Other session")
    var state = SessionFeature.State(server: testServer, session: root)
    state.familySessions = [root, child, nested, unrelated]
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.familyRunStateChanged(sessionID: nested.id, isRunning: true)) {
      $0.activeFamilySessionIDs = [nested.id]
      $0.familyRunChanges = [nested.id: true]
    }
    #expect(store.state.activeSubagents == [nested])
    #expect(store.state.isBusy)
    #expect(!store.state.isRunning, "Do not offer to interrupt an idle parent's run")
    await store.send(.familyRunStateChanged(sessionID: unrelated.id, isRunning: true)) {
      $0.activeFamilySessionIDs.insert(unrelated.id)
      $0.familyRunChanges[unrelated.id] = true
    }
    #expect(store.state.activeSubagents == [nested])
    await store.send(.familyRunStateChanged(sessionID: nested.id, isRunning: false)) {
      $0.activeFamilySessionIDs.remove(nested.id)
      $0.familyRunChanges[nested.id] = false
    }
    #expect(store.state.activeSubagents.isEmpty)
    #expect(!store.state.isBusy)
  }

  /// A family read's active status is taken when it starts. A subagent that
  /// starts (or ends) before its reply lands must not be reverted by it,
  /// even when the read is the one that first lists that subagent.
  @Test func runChangesDuringAFamilyReadSurviveItsOlderActiveStatus() async {
    let root = testSession(id: "root", title: "Main")
    let early = testSession(id: "early", title: "Plan", parentID: root.id)
    let late = testSession(id: "late", title: "Dungeon", parentID: root.id)
    var state = SessionFeature.State(server: testServer, session: root)
    state.familyRootID = root.id
    state.familySessions = [root, early]
    state.activeFamilySessionIDs = [early.id]
    state.familyRunChanges = ["stale": true]
    let family = AsyncStream<OpenCodeSessionFamily>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in
        for await value in family.stream { return value }
        throw OpenCodeClientError(message: "Closed")
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyRefreshRequested) {
      $0.familyRunChanges = [:]
    }
    // Home forwards both, though `late` isn't listed yet.
    await store.send(.familyRunStateChanged(sessionID: late.id, isRunning: true))
    await store.send(.familyRunStateChanged(sessionID: early.id, isRunning: false))
    family.continuation.yield(.init(sessions: [root, early, late], activeSessionIDs: [early.id]))
    family.continuation.finish()
    await store.receive(\.familyResponse) {
      $0.familySessions = [root, early, late]
      $0.activeFamilySessionIDs = [late.id]
    }
    #expect(store.state.activeSubagents == [late])
    await store.skipInFlightEffects()
  }

  @Test func backgroundShellsAreThoseThatOutliveTheirToolCall() {
    let root = testSession(id: "root", title: "Main")
    func tool(_ shellID: String, _ status: OpenCodeToolCall.Status) -> OpenCodeTranscriptItem {
      .tool(id: "m-tool-\(shellID)", call: OpenCodeToolCall(
        callID: shellID, name: "shell", status: status, input: .object([:]), output: [], error: nil,
        metadata: ["shellID": .string(shellID)]
      ))
    }
    let justStarted = OpenCodeShell(id: "sh_new", command: "ls", sessionID: root.id)
    let foreground = OpenCodeShell(id: "sh_fg", command: "bun test", sessionID: root.id, isListed: true)
    let backgrounded = OpenCodeShell(id: "sh_bg", command: "bun dev", sessionID: root.id)
    let predating = OpenCodeShell(id: "sh_old", command: "tail -f log", sessionID: root.id, isListed: true)
    let userCommand = OpenCodeShell(id: "sh_user", command: "make", sessionID: root.id, isUserCommand: true)
    let otherSession = OpenCodeShell(id: "sh_other", command: "sleep 9", sessionID: "child", isListed: true)
    var state = SessionFeature.State(
      server: testServer,
      session: root,
      cachedItems: [tool("sh_fg", .running), tool("sh_bg", .completed)]
    )
    state.shells = [justStarted, foreground, backgrounded, predating, userCommand, otherSession]

    // A live shell waits for its tool call's verdict, so a quick command
    // never flashes the indicator before its progress event arrives.
    #expect(state.backgroundShells.map(\.id) == ["sh_bg", "sh_old", "sh_user"])
  }

  @Test func shellEventsAndListingsTrackOnlyTheSelectedSession() async {
    let root = testSession(id: "root", title: "Main")
    let store = TestStore(initialState: SessionFeature.State(server: testServer, session: root)) { SessionFeature() }
    let dev = OpenCodeShell(id: "sh_dev", command: "bun dev", sessionID: root.id)
    let exited = OpenCodeShell(id: "sh_done", command: "ls", sessionID: root.id, isListed: true)
    let listed = OpenCodeShell(id: "sh_log", command: "tail -f log", sessionID: root.id, isListed: true)
    let foreign = OpenCodeShell(id: "sh_x", command: "sleep 9", sessionID: "elsewhere", isListed: true)

    await store.send(.shellStarted(dev)) { $0.shells = [dev] }
    await store.send(.shellStarted(foreign))
    await store.send(.shellEnded("sh_done")) { $0.endedShellIDs = ["sh_done"] }
    // The list was requested before sh_done exited and before sh_dev started.
    await store.send(.shellsResponse(sessionID: root.id, .success([exited, listed, foreign]))) {
      $0.shells = [listed, dev]
    }
    await store.send(.shellsResponse(sessionID: "stale", .success([])))
    await store.send(.shellEnded("sh_dev")) {
      $0.shells = [listed]
      $0.endedShellIDs.insert("sh_dev")
    }
  }

  var testServer: OpenCodeServer {
    OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  }

  nonisolated func testSession(
    id: String = "ses_1",
    title: String = "Chat",
    directory: String = "/project",
    updatedAt: Date = .now,
    model: OpenCodeModelRef? = nil,
    parentID: String? = nil,
    agent: String? = nil,
    idleMilliseconds: Int64? = nil,
    viewedMilliseconds: Int64? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: title,
      projectID: "p",
      directory: directory,
      updatedAt: updatedAt,
      idleMilliseconds: idleMilliseconds,
      viewedMilliseconds: viewedMilliseconds,
      model: model,
      parentID: parentID,
      agent: agent
    )
  }

  func makeState(
    session: OpenCodeSession? = nil,
    cachedItems: [OpenCodeTranscriptItem] = [],
    initialTranscriptRequestIsExternal: Bool = false,
    isRunning: Bool = false,
    draft: String = "",
    hasRenderedFirstContentFrame: Bool? = nil
  ) -> SessionFeature.State {
    var state = SessionFeature.State(
      server: testServer,
      session: session ?? testSession(),
      cachedItems: cachedItems,
      initialTranscriptRequestIsExternal: initialTranscriptRequestIsExternal,
      isRunning: isRunning
    )
    state.draft = draft
    state.hasRenderedFirstContentFrame = hasRenderedFirstContentFrame ?? cachedItems.isEmpty
    return state
  }

  @Test func textDeltaBatchProjectsWithoutREST() async {
    let session = testSession(id: "ses_stream", title: "Stream")
    let reads = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.transcript = { _, _, _ in reads.withValue { $0 += 1 }; return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_reply", ordinal: 0, delta: "Hel"),
      .textDelta(messageID: "msg_reply", ordinal: 0, delta: "lo"),
    ]))
    #expect(store.state.items == [
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello"), inProgress: true),
    ])
    #expect(store.state.liveText["msg_reply-text-0"] == "Hello")
    #expect(reads.value == 0)
  }

  @Test func openingMidReplyProjectsThePrefixIncludingShedDeltas() async throws {
    let session = testSession(id: "ses_stream", title: "Stream")
    let focused = LockIsolated(false)
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 4, isFocused: { _ in focused.value })
    func flush(_ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: session.id, events: events))
      await batcher.flush()
    }
    await batcher.receive(.connected)
    await flush([.textStarted(messageID: "m", ordinal: 0), .textDelta(messageID: "m", ordinal: 0, delta: "One")])
    // Half the buffer is occupied, so the next off-screen batch is shed.
    await flush([.textDelta(messageID: "m", ordinal: 0, delta: " two")])
    focused.withValue { $0 = true }
    await flush([.textDelta(messageID: "m", ordinal: 0, delta: " th"), .textDelta(messageID: "m", ordinal: 0, delta: "ree")])
    await flush([.textDelta(messageID: "m", ordinal: 0, delta: "!")])
    pair.continuation.finish()
    var iterator = pair.stream.makeAsyncIterator()
    _ = try await iterator.next() // Connection and first batch predate opening the detail.
    _ = try await iterator.next()
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    for expected in ["One two three", "One two three!"] {
      guard case let .contentBatch(_, events)? = try await iterator.next() else {
        Issue.record("Missing focused text batch")
        return
      }
      await store.send(.contentBatch(sessionID: session.id, events: events))
      #expect(store.state.items == [.assistantMarkdown(id: "m-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: expected), inProgress: true)])
    }
  }

  @Test func aRunningMessagesNewPartsStayAheadOfAModelSwitchRecordedMidStep() async {
    // A steering send applied a model while msg_1a… was under way: history
    // keeps that message's parts together before the switch, and a later
    // step's message goes below it.
    let session = testSession(id: "ses_stream", title: "Stream")
    let model = OpenCodeModelRef(id: "pro", providerID: "fixture", variant: "high")
    let switched = OpenCodeTranscriptItem.modelSwitch(id: "msg_1b", model: model, previous: OpenCodeModelRef(id: "pro", providerID: "fixture"))
    let prompt = OpenCodeTranscriptItem.userText(id: "msg_19", text: "Go")
    let store = TestStore(initialState: makeState(session: session, cachedItems: [prompt, switched], isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_1a", ordinal: 0, delta: "First part"),
      .toolInputStarted(messageID: "msg_1a", toolID: "call_1", name: "read"),
      .textDelta(messageID: "msg_1c", ordinal: 0, delta: "Next step"),
    ]))
    #expect(store.state.items.map(\.id) == ["msg_19", "msg_1a-text-0", "msg_1a-tool-call_1", "msg_1b", "msg_1c-text-0"])
  }

  @Test func endedBoundaryReplacesDeltaTextAndSettlesOnce() async {
    let session = testSession(id: "ses_stream", title: "Stream")
    let pageReads = LockIsolated(0)
    let messageReads = LockIsolated(0)
    let settled: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Server value")),
    ]
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in pageReads.withValue { $0 += 1 }; return settled }
      $0.openCodeClient.message = { _, _, messageID in
        #expect(messageID == "msg_reply")
        messageReads.withValue { $0 += 1 }
        return settled
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_reply", ordinal: 0, delta: "Client"),
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Ended value"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.receive(\.refreshResponse)
    #expect(pageReads.value == 0)
    #expect(messageReads.value == 1)
    #expect(store.state.items == settled)
  }

  @Test func completedReadToolImageSettlesIntoTheOpenTranscript() async {
    let session = testSession(id: "ses_image", title: "Image")
    let image = OpenCodeImageAttachment(id: "msg_reply-tool-call_read-image-1", data: Data([1, 2, 3]))
    let settled: [OpenCodeTranscriptItem] = [.tool(
      id: "msg_reply-tool-call_read",
      call: OpenCodeToolCall(
        callID: "call_read", messageID: "msg_reply", name: "read", status: .completed,
        input: .object(["path": .string("preview.png")]),
        output: ["Image read successfully"], error: nil, metadata: [:], images: [image]
      )
    )]
    let messageReads = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.message = { _, _, messageID in
        #expect(messageID == "msg_reply")
        messageReads.withValue { $0 += 1 }
        return settled
      }
      $0.openCodeClient.transcript = { _, _, _ in Issue.record("Image settlement must read only the message"); return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .toolInputStarted(messageID: "msg_reply", toolID: "call_read", name: "read"),
      .toolSucceeded(messageID: "msg_reply", toolID: "call_read", output: ["Image read successfully"], metadata: [:]),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.receive(\.refreshResponse)
    #expect(messageReads.value == 1)
    #expect(store.state.items == settled)
    #expect(store.state.items.compactMap { item -> Int? in
      guard case let .tool(_, call) = item else { return nil }
      return call.imageAttachments.count
    } == [1])
  }

  @Test func nearbySettlementsForOneMessageCoalesceIntoOneRead() async {
    let clock = TestClock()
    let session = testSession(id: "ses_stream", title: "Stream")
    let reads = LockIsolated(0)
    let settled: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Done")),
    ]
    let store = TestStore(initialState: makeState(session: session, cachedItems: settled)) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.message = { _, _, _ in reads.withValue { $0 += 1 }; return settled }
      $0.openCodeClient.transcript = { _, _, _ in Issue.record("Settlement must not read a page"); return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Done"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await clock.advance(by: .milliseconds(100))
    await store.send(.contentBatch(sessionID: session.id, events: [
      .stepEnded(messageID: "msg_reply"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await clock.advance(by: .milliseconds(100))
    await store.receive(\.refreshResponse)
    #expect(reads.value == 1)
  }

  @Test func settlementOutsideCurrentWindowFallsBackToPage() async {
    let session = testSession(id: "ses_stream", title: "Stream")
    let pageReads = LockIsolated(0)
    let store = TestStore(
      initialState: makeState(session: session, cachedItems: [.userText(id: "msg_user", text: "Hello")])
    ) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.message = { _, _, _ in Issue.record("Unknown message must use overlap-safe page reconciliation"); return [] }
      $0.openCodeClient.transcript = { _, _, _ in pageReads.withValue { $0 += 1 }; return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [.stepEnded(messageID: "msg_missing")]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_missing")))
    await store.receive(\.refreshResponse)
    #expect(pageReads.value == 1)
  }

  @Test func pendingWorkPollSlowsOnceAnAlreadyConnectedStreamProvesHealthy() async {
    // Home reports `eventStreamConnected` only when the server connects, so a
    // session opened on an established stream starts its poll unhealthy.
    let session = testSession(id: "ses_poll", title: "Poll")
    let reads = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: session)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        reads.withValue { $0 += 1 }
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyResponse(.failure(OpenCodeClientError(message: "offline")))) {
      $0.pendingWorkPollSeconds = 2
    }
    await store.receive(\.pendingRequestsResponse)
    await store.send(.contentBatch(sessionID: session.id, events: [.stepStarted(messageID: "msg_1")])) {
      $0.streamIsHealthy = true
      $0.streamSupportsProjection = true
      $0.pendingWorkPollSeconds = 12
    }
    await store.receive(\.pendingRequestsResponse)
    #expect(reads.value == 2)
    await store.skipInFlightEffects()
  }

  @Test func staleMessageResponseCannotOverwriteNewerPageGeneration() async {
    let session = testSession(id: "ses_stream", title: "Stream")
    let old: [OpenCodeTranscriptItem] = [.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Old"))]
    let fresh: [OpenCodeTranscriptItem] = [.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Fresh"))]
    var state = makeState(session: session, cachedItems: fresh)
    state.refresh = .init(id: 2, reason: .open)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.refreshResponse(
      sessionID: session.id,
      requestID: 1,
      .success(.init(observed: session, items: old, scope: .message("msg_reply")))
    ))
    #expect(store.state.items == fresh)
    await store.send(.refreshResponse(
      sessionID: session.id,
      requestID: 2,
      .success(.init(observed: session, items: fresh, scope: .page))
    ))
    #expect(store.state.items == fresh)
  }

  @Test func messageSettlementKeepsLaterRowsAndRacedLiveContent() async {
    let session = testSession(id: "ses_settle", title: "Settle", idleMilliseconds: 2000, viewedMilliseconds: 1000)
    let first = OpenCodeTranscriptItem.userText(id: "msg_a", text: "First")
    let draft = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_b-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Draft"))
    let later = OpenCodeTranscriptItem.userText(id: "msg_c", text: "Later")
    let settled = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_b-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Final"))
    let streaming = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_d-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming"), inProgress: true)
    let tool = OpenCodeTranscriptItem.tool(id: "msg_d-tool-t1", call: OpenCodeToolCall(
      callID: "t1", messageID: "msg_d", name: "tool", status: .running, input: .object([:]), output: [], error: nil, metadata: [:]
    ))
    var state = makeState(session: session, cachedItems: [first, draft, later])
    state.isVisible = true
    let gate = AsyncStream<Void>.makeStream()
    let receipts = LockIsolated<[Int64]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.message = { _, _, messageID in
        #expect(messageID == "msg_b")
        for await _ in gate.stream { break }
        return [settled]
      }
      $0.openCodeClient.transcript = { _, _, _ in Issue.record("A message settlement must not read a page"); return [] }
      $0.openCodeClient.viewSession = { _, _, idle in receipts.withValue { $0.append(idle) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_b", ordinal: 0, text: "Final"),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_b")))
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textDelta(messageID: "msg_d", ordinal: 0, delta: "Streaming"),
      .toolProgress(messageID: "msg_d", toolID: "t1", metadata: [:]),
    ]))
    gate.continuation.yield()
    gate.continuation.finish()

    let expected = [first, settled, later, streaming, tool]
    await store.receive(\.refreshResponse)
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: expected))
    await store.receive(.viewAcknowledged(sessionID: session.id, idle: 2000))
    await store.finish()
    #expect(store.state.items == expected)
    #expect(store.state.liveText["msg_d-text-0"] == "Streaming")
    #expect(receipts.value == [2000])
  }

  @Test(arguments: [true, false])
  func siblingSettlementDoesNotEraseAnUnfinishedTool(whileRunning: Bool) async {
    let session = testSession(id: "ses_parts", title: "Parts")
    let text = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Checking now"))
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: OpenCodeToolCall(
      callID: "call", messageID: "msg_reply", name: "shell", status: .running,
      input: .object([:]), output: [], error: nil, metadata: [:]
    ))
    var state = makeState(session: session, cachedItems: [text, tool])
    state.isExternallyActive = whileRunning
    state.projectedMessageIDs = ["msg_reply"]
    state.refresh = .init(id: 1, reason: .settlement(messageID: "msg_reply"))
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // text.ended is durable for the text, not every sibling part. The tool
    // started before the read, so it is not in racedEvents either.
    await store.send(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: [text], scope: .message("msg_reply")))
    ))
    #expect(store.state.items == (whileRunning ? [text, tool] : [text]))
  }

  @Test func reconnectKeepsLiveRowsUntilRESTCanEchoThem() async {
    let session = testSession(id: "ses_reconnect", title: "Reconnect")
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "Check")
    let text = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Checking"))
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: .test(name: "shell"))
    var state = makeState(session: session, cachedItems: [user, text, tool])
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    state.refresh = .init(id: 1, reason: .resume)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.eventStreamConnected(testServer))
    await store.send(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: [user], scope: .page))
    ))
    #expect(store.state.items == [user, text, tool])
    await store.finish()
  }

  @Test(arguments: [false, true])
  func retainedToolDoesNotReplayItsInputDeltaTwice(toolIsInSnapshot: Bool) async {
    let session = testSession(id: "ses_input", title: "Input")
    let text = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Checking"))
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: OpenCodeToolCall(
      callID: "call", messageID: "msg_reply", name: "shell", status: .streaming,
      input: .string("{"), output: [], error: nil, metadata: [:]
    ))
    var state = makeState(session: session, cachedItems: [text, tool])
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    state.refresh = .init(id: 1, reason: .settlement(messageID: "msg_reply"))
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.contentBatch(sessionID: session.id, events: [
      .toolInputDelta(messageID: "msg_reply", toolID: "call", delta: "\"command\":"),
    ]))
    let projected = store.state.items
    await store.send(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: toolIsInSnapshot ? [text, tool] : [text], scope: .message("msg_reply")))
    ))
    #expect(store.state.items == projected)
  }

  @Test func refreshKeepsProjectedPartsBeforeLaterSteeringEchoes() async {
    let session = testSession(id: "ses_order", title: "Order")
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "First")
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: .test(name: "subagent"))
    let steer = OpenCodeTranscriptItem.userText(id: "msg_steer", text: "Also check this")
    var state = makeState(session: session, cachedItems: [user, tool])
    state.queuedInputs = [.init(id: "msg_steer", text: "Also check this")]
    state.promptStates["msg_steer"] = .init(requestEpoch: 1, admission: .admitted)
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    state.refresh = .init(id: 1, reason: .runState)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: [user, steer], scope: .page))
    ))
    #expect(store.state.items == [user, tool, steer])
  }

  @Test func queuedSendRefreshKeepsCurrentLiveToolUntilRestEchoesIt() async {
    let session = testSession(id: "ses_steer", title: "Steer")
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "First prompt")
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: .test(name: "shell"))
    var state = makeState(session: session, cachedItems: [user, tool])
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    state.refresh = .init(id: 1, reason: .runState)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.refreshResponse(
      sessionID: session.id, requestID: 1,
      .success(.init(observed: session, items: [user], scope: .page))
    ))
    #expect(store.state.items == [user, tool])
  }

  @Test func invalidationDuringRefreshQueuesExactlyOneFollowup() async {
    let session = testSession(id: "ses_refresh", title: "Refresh")
    let reads = LockIsolated(0)
    let first = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        let number = reads.withValue { value in value += 1; return value }
        if number == 1 { for await _ in first.stream { break } }
        return []
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.refreshRequested(.open))
    await store.send(.refreshRequested(.snapshot))
    await store.send(.refreshRequested(.invalidation))
    #expect(reads.value == 1)
    first.continuation.yield(); first.continuation.finish()
    await store.receive(\.refreshResponse)
    await store.receive(.refreshRequested(.invalidation))
    await store.receive(\.refreshResponse)
    #expect(reads.value == 2)
  }

  @Test func streamReconnectCoalescesWithResumeRead() async {
    let session = testSession(id: "ses_resume", title: "Resume")
    let reads = LockIsolated(0)
    let gate = AsyncStream<Void>.makeStream()
    let server = testServer.at(url: "http://alternate.test")
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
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

    await store.send(.refreshRequested(.resume))
    await store.send(.eventStreamConnected(server))
    #expect(reads.value == 1)
    #expect(store.state.server == server)
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(reads.value == 1)
    await store.skipReceivedActions()
  }

  /// Without a healthy stream, reconciliation is the only content path, so a
  /// running session the server answers for falls back to the short cadence;
  /// a healthy projecting stream only needs a slow watchdog. (A server that
  /// isn't answering gets none: SessionFeatureTests+QuietPolling.)
  @Test func watchdogCadenceFollowsStreamHealth() async {
    let session = testSession(id: "ses_watchdog", title: "Watchdog")
    let clock = TestClock()
    let reads = LockIsolated(0)
    var state = SessionFeature.State(server: testServer, session: session, cachedItems: [.userText(id: "m1", text: "Hi")], isRunning: true)
    state.requestsConnectionIsAvailable = false
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        reads.withValue { $0 += 1 }
        return [.userText(id: "m1", text: "Hi")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Home hears from the server before the stream proves itself: the
    // watchdog runs at the running cadence (3 s; jitter is 0 at 3 s).
    await store.send(.requestsConnectionChanged(true))
    await clock.advance(by: .seconds(4))
    await store.receive(\.refreshRequested)
    await store.receive(\.refreshResponse)
    #expect(reads.value == 1)
    await clock.advance(by: .seconds(4))
    await store.receive(\.refreshRequested)
    await store.receive(\.refreshResponse)
    #expect(reads.value == 2)
    await store.skipInFlightEffects()
  }

  @Test
  func pastedAttachmentCanBeAddedAndRemoved() async {
    let attachment = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
      data: Data([1, 2, 3]),
      mime: "image/jpeg"
    )
    let store = TestStore(initialState: makeState(session: testSession(id: "ses_paste", title: "Paste test"))) {
      SessionFeature()
    }

    await store.send(.attachmentAdded(attachment)) {
      $0.pendingAttachments = [attachment]
    }
    await store.send(.attachmentRemoved(0)) {
      $0.pendingAttachments = []
    }
  }

  @Test
  func imageImportDecodesImagesAndRejectsOversizedSources() async throws {
    let source = try #require(UIImage(systemName: "photo")?.pngData())
    let attachment = try #require(await ImageAttachmentImporter.process(source))
    #expect(attachment.mime == "image/jpeg")
    #expect(!attachment.data.isEmpty)

    let oversized = Data(count: ImageAttachmentImporter.maxSourceBytes + 1)
    #expect(await ImageAttachmentImporter.process(oversized) == nil)
  }

  @Test
  func requestFailureWaitsForReconnectRetryBeforeBecomingVisible() async {
    let session = testSession(id: "ses_requests", title: "Requests")
    let error = OpenCodeClientError(message: "Could not reach the OpenCode server")
    var state = makeState(session: session)
    state.requestLoadAttempt = .initial
    let clock = TestClock()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.requestRetry = true
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw error }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in throw error }
    }

    await store.send(.pendingRequestsResponse(sessionID: session.id, .failure(error))) {
      $0.requestLoadAttempt = nil
      $0.requestFailureAwaitingReconnect = true
    }
    #expect(store.state.settledRequestLoadError == nil)

    // One automatic retry while still connected; only its failure is settled.
    // Let the reducer effect register its injected TestClock sleep before the
    // clock advances; this keeps the assertion independent of suite load.
    await Task.yield()
    await clock.advance(by: .seconds(2))
    await store.receive(\.requestsAutoRetry) {
      $0.requestLoadAttempt = .reconnect
      $0.pendingWorkPollSeconds = 2
    }
    await assertReconnectFailureSettlesAndClearsOnDisconnect(store, sessionID: session.id, error: error)
  }

  @Test
  func disconnectCancelsThePendingAutomaticRetry() async {
    let session = testSession(id: "ses_requests", title: "Requests")
    let error = OpenCodeClientError(message: "Could not reach the OpenCode server")
    var state = makeState(session: session)
    state.requestLoadAttempt = .initial
    let clock = TestClock()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.requestRetry = true
    }

    await store.send(.pendingRequestsResponse(sessionID: session.id, .failure(error))) {
      $0.requestLoadAttempt = nil
      $0.requestFailureAwaitingReconnect = true
    }
    await store.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
    }
    #expect(store.state.settledRequestLoadError == nil)
  }

  @Test
  func failedReconnectRetryBecomesVisibleOnlyAfterItSettles() async {
    let session = testSession(id: "ses_requests", title: "Requests")
    let error = OpenCodeClientError(message: "Could not reach the OpenCode server")
    var state = makeState(session: session)
    state.requestsConnectionIsAvailable = false
    state.requestFailureAwaitingReconnect = true
    let clock = TestClock()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw error }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in throw error }
    }

    await store.send(.requestsConnectionChanged(true)) {
      $0.requestsConnectionIsAvailable = true
      $0.requestLoadAttempt = .reconnect
      $0.pendingWorkPollSeconds = 2
    }
    await assertReconnectFailureSettlesAndClearsOnDisconnect(store, sessionID: session.id, error: error)
  }

  func assertReconnectFailureSettlesAndClearsOnDisconnect(
    _ store: TestStoreOf<SessionFeature>,
    sessionID: String,
    error: OpenCodeClientError
  ) async {
    #expect(store.state.settledRequestLoadError == nil)
    await store.receive(.pendingRequestsResponse(sessionID: sessionID, .failure(error))) {
      $0.requestLoadAttempt = nil
      $0.requestLoadError = error.message
    }
    #expect(store.state.settledRequestLoadError == error.message)
    await store.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.requestLoadError = nil
      $0.pendingWorkPollSeconds = nil
    }
    #expect(store.state.settledRequestLoadError == nil)
    // The poll loop is cancelled by the disconnect; give the sleeping task a beat to unwind.
    await store.finish(timeout: .seconds(2))
  }

  @Test
  func laterRequestSnapshotClearsSettledFailure() async {
    let session = testSession(id: "ses_requests", title: "Requests")
    var state = makeState(session: session)
    state.requestFailureAwaitingReconnect = true
    state.requestLoadError = "Could not reach the OpenCode server"
    let store = TestStore(initialState: state) { SessionFeature() }

    await store.send(.pendingRequestsResponse(
      sessionID: session.id,
      .success(.init(permissions: []))
    )) {
      $0.requestArrivalsAreLive = true
      $0.requestFailureAwaitingReconnect = false
      $0.requestLoadError = nil
    }
    #expect(store.state.settledRequestLoadError == nil)
  }

  @Test
  func initialContentOwnsTheCriticalLaneUntilItsFirstFrame() async {
    let session = testSession(id: "ses_critical", title: "Critical")
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: SessionFeature.State(
      server: testServer,
      session: session,
      cachedItems: [.userText(id: "m1", text: "Ready")],
      initialTranscriptRequestIsExternal: true
    )) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.modelCatalog = { _, _ in calls.withValue { $0.append("models") }; return .init(models: []) }
      $0.openCodeClient.sessionFamily = { _, root in calls.withValue { $0.append("family") }; return .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in calls.withValue { $0.append("requests") }; return .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in calls.withValue { $0.append("inbox") }; return [] }
      $0.openCodeClient.getSession = { _, _ in calls.withValue { $0.append("metadata") }; return session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    await store.send(.visibilityChanged(true))
    #expect(calls.value.isEmpty)

    await store.send(.firstContentFrameRendered)
    for _ in 0..<10 where calls.value.count < 5 { await Task.yield() }
    #expect(Set(calls.value).isSuperset(of: ["models", "family", "requests", "inbox", "metadata"]))
    await store.skipInFlightEffects()
  }
}
