import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test
  func failedTranscriptDoesNotAcknowledgeViewedState() async {
    let session = testSession(id: "ses_view", title: "Viewed", updatedAt: .distantPast, idleMilliseconds: 1234)
    let store = TestStore(initialState: makeState(
      session: session,
      cachedItems: [.userText(id: "stale", text: "Stale")]
    )) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in Issue.record("Failed transcript must not be marked viewed") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.visibilityChanged(true)) { $0.isVisible = true }
    await store.send(.firstContentFrameRendered)
    await store.finish()
    #expect(store.state.viewedIdle.isEmpty)
  }

  @Test
  func deliveredPromptOutsideNewestWindowLeavesQueueWithoutMovingToTail() async {
    let session = testSession(directory: "/tmp/demo")
    let latest: [OpenCodeTranscriptItem] = [.userText(id: "msg_newer", text: "Sent later")]
    var state = makeState(session: session, cachedItems: latest)
    state.queuedInputs = [.init(id: "msg_old", text: "Sent first")]
    state.promptStates["msg_old"] = .init(requestEpoch: 1, admission: .admitted)
    state.optimisticPromptIDs = ["msg_old"]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, sessionID, messageID in
        #expect(sessionID == "ses_1")
        #expect(messageID == "msg_old")
        return [.userText(id: "msg_old", text: "Sent first")]
      }
    }
    await store.send(.pendingInputsResponse(sessionID: session.id, []))
    await store.receive(.promptEchoResponse(sessionID: session.id, messageID: "msg_old", requestEpoch: 1, items: [.userText(id: "msg_old", text: "Sent first")])) {
      $0.queuedInputs = []
      $0.promptStates = [:]
      $0.optimisticPromptIDs = []
      $0.promotedPromptIDs = ["msg_old"]
      $0.runWorkGeneration = 1
    }
    #expect(store.state.items == latest)
    // A late inbox response must not resurrect the already-delivered row.
    await store.send(.pendingInputsResponse(sessionID: session.id, [.init(id: "msg_old", text: "Sent first")]))
    await store.finish()
  }

  static let noticeReply = OpenCodeTranscriptItem.assistantMarkdown(
    id: "msg_0-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "I started a subagent on the small fixes.")
  )
  static let pendingNotice = OpenCodeTranscriptItem.notice(
    id: "msg_notice", text: "General finished · Small fixes: labels, rename test, awake"
  )
  static func noticeTool(_ id: String, messageID: String = "msg_0") -> OpenCodeTranscriptItem {
    .tool(id: "\(messageID)-tool-\(id)", call: OpenCodeToolCall(
      callID: id, messageID: messageID, name: "shell", status: .completed,
      input: .object(["command": .string("swift build")]), output: [], error: nil, metadata: [:]
    ))
  }

  /// A parent busy on its own step, with a subagent's completion in its inbox.
  func noticeStore(
    items: [OpenCodeTranscriptItem], configure: (inout SessionFeature.State) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    let session = testSession(id: "ses_parent", title: "Parent")
    var state = makeState(session: session, cachedItems: items, isRunning: true)
    configure(&state)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  func inbox(_ store: TestStoreOf<SessionFeature>, _ inputs: [OpenCodePendingInput]) async {
    await store.send(.pendingInputsResponse(sessionID: "ses_parent", inputs))
  }

  func history(_ store: TestStoreOf<SessionFeature>, _ items: [OpenCodeTranscriptItem]) async {
    await store.send(.transcriptResponse(sessionID: "ses_parent", .success(items)))
  }

  var pendingNoticeInput: OpenCodePendingInput {
    OpenCodePendingInput(id: "msg_notice", text: "", notice: Self.pendingNotice)
  }

  /// TestFlight 203: a subagent's completion waited in the parent's inbox
  /// (about 30 s on a live server) and showed as a bare “Agent finished” row
  /// under the reply. Like the desktop's compact timeline, it rides at the
  /// end of the turn it arrived in: in a quiet group of its own after a reply,
  /// inside the Used N group after tools, never as its own row.
  @Test(arguments: ["afterReply", "afterTools"])
  func pendingCompletionNoticeFoldsIntoTheTurn(tail: String) async {
    let items = tail == "afterReply" ? [Self.noticeReply] : [Self.noticeReply, Self.noticeTool("1")]
    let store = noticeStore(items: items)
    let steer = OpenCodePendingInput(id: "msg_steer", text: "Also check the header", delivery: .steer)

    await inbox(store, [pendingNoticeInput, steer])

    #expect(store.state.items == items + [Self.pendingNotice])
    #expect(store.state.queuedInputRows.map(\.id) == ["msg_steer"], "Only the steering message is a pending row")
    let entries = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    #expect(entries.contains(.single(Self.noticeReply)), "The agent's reply still shows")
    #expect(!entries.contains(.single(Self.pendingNotice)), "The notice never stands alone")
    if tail == "afterReply" {
      #expect(entries.last == .toolGroup(id: "msg_notice", tools: [Self.pendingNotice]))
      #expect(TranscriptEntryView.toolGroupLabel([Self.pendingNotice]).text == "General finished", "A lone notice says what it was")
    } else {
      #expect(entries.last == .toolGroup(id: "msg_0-tool-1", tools: [Self.noticeTool("1"), Self.pendingNotice]))
      #expect(TranscriptEntryView.toolGroupLabel([Self.noticeTool("1"), Self.pendingNotice]).text == "Used 1 tool", "Notices don't inflate the count")
    }
  }

  /// The inbox read after delivery can land before the history refresh.
  /// The notice stays where it is until history has it, under the same ID.
  @Test func deliveredNoticeStaysWhenTheInboxEmptiesBeforeHistory() async {
    let store = noticeStore(items: [Self.noticeReply])
    await inbox(store, [pendingNoticeInput])
    let shown = store.state.items

    await inbox(store, [])
    #expect(store.state.items == shown, "An empty inbox alone doesn't remove it")

    let followUp = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "The fixes are in."))
    await history(store, [Self.noticeReply, Self.pendingNotice, followUp])
    #expect(store.state.items == [Self.noticeReply, Self.pendingNotice, followUp])
    #expect(store.state.pendingNoticeIDs.isEmpty)
  }

  /// History can deliver the notice first; an inbox read that started
  /// before delivery must not add it again at the tail.
  @Test(arguments: [true, false])
  func staleInboxNeverReaddsADeliveredNotice(wasPending: Bool) async {
    let store = noticeStore(items: [Self.noticeReply])
    if wasPending { await inbox(store, [pendingNoticeInput]) }
    let followUp = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "The fixes are in."))
    await history(store, [Self.noticeReply, Self.pendingNotice, followUp])

    await inbox(store, [pendingNoticeInput])

    #expect(store.state.items == [Self.noticeReply, Self.pendingNotice, followUp])
    #expect(store.state.pendingNoticeIDs.isEmpty)
  }

  /// The next step can stream over SSE before REST has the delivered
  /// notice. The notice stays above the new reply through a page captured
  /// before delivery, and through the page that delivers it.
  @Test func nextStepStreamedBeforeRESTStaysBelowTheNotice() async {
    let store = noticeStore(items: [Self.noticeReply])
    await inbox(store, [pendingNoticeInput])
    await inbox(store, [])
    await store.send(.contentBatch(sessionID: "ses_parent", events: [
      .textDelta(messageID: "msg_1", ordinal: 0, delta: "The fixes are in."),
    ]))
    let streamed = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "The fixes are in."), inProgress: true)
    #expect(store.state.items == [Self.noticeReply, Self.pendingNotice, streamed])

    await history(store, [Self.noticeReply])
    #expect(store.state.items == [Self.noticeReply, Self.pendingNotice, streamed], "A page from before delivery keeps the order")

    await history(store, [Self.noticeReply, Self.pendingNotice, streamed])
    #expect(store.state.items == [Self.noticeReply, Self.pendingNotice, streamed])
    let entries = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    #expect(entries.map(\.id) == ["msg_0-text-0", "group-msg_notice", "msg_1-text-0"])
  }

  /// When a tool joins the open Updates group ahead of the notice, the
  /// group's entry ID changes but its row identity, which keys disclosure,
  /// doesn't, so the reader's open group stays open.
  @Test func updatesGroupKeepsItsRowIdentityWhenAToolJoinsAhead() async {
    let store = noticeStore(items: [Self.noticeReply])
    await inbox(store, [pendingNoticeInput])
    let before = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    #expect(before.last?.id == "group-msg_notice")

    await history(store, [Self.noticeReply, Self.noticeTool("1"), Self.pendingNotice])
    let after = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    #expect(after.last == .toolGroup(id: "msg_0-tool-1", tools: [Self.noticeTool("1"), Self.pendingNotice]))
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: before, previousQueued: [],
      previousEntryStableIDs: Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0.id) }), previousQueuedStableIDs: [:],
      entries: after, queued: []
    )
    #expect(plan.entryStableIDs["group-msg_0-tool-1"] == "group-msg_notice")
  }

  /// A shell's notice arrives after a read and the next paragraph streams
  /// below it. When the read's message settles, the notice stays in the
  /// read's Used N group: it never drops below the paragraph as its own
  /// Updates row, which left again a moment later when the page read put it
  /// ahead of the read.
  @Test(arguments: [false, true])
  func noticeInsideAToolGroupStaysThereWhenItsMessageSettles(delivered: Bool) async {
    let read = Self.noticeTool("read", messageID: "msg_1")
    let store = noticeStore(items: [Self.noticeReply, read]) {
      // The read arrived over SSE; its message's text will end it.
      $0.projectedMessageIDs = ["msg_1"]
      $0.refresh = .init(id: 1, reason: .settlement(messageID: "msg_1"))
    }
    await inbox(store, [pendingNoticeInput])
    #expect(store.state.items == [Self.noticeReply, read, Self.pendingNotice])
    if delivered {
      await inbox(store, [])
      await history(store, [Self.noticeReply, Self.pendingNotice])
      #expect(store.state.pendingNoticeIDs.isEmpty)
    }
    await store.send(.contentBatch(sessionID: "ses_parent", events: [
      .textDelta(messageID: "msg_1", ordinal: 0, delta: "The screenshot matches."),
    ]))
    let text = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "The screenshot matches."), inProgress: true)
    #expect(store.state.items == [Self.noticeReply, read, Self.pendingNotice, text])
    let shown = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    #expect(shown.map(\.id) == ["msg_0-text-0", "group-msg_1-tool-read", "msg_1-text-0"])

    await store.send(.refreshResponse(
      sessionID: "ses_parent", requestID: 1,
      .success(.init(observed: testSession(id: "ses_parent", title: "Parent"), items: [read, text], scope: .message("msg_1")))
    ))
    #expect(store.state.items == [Self.noticeReply, read, Self.pendingNotice, text])
    let entries = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    #expect(entries.map(\.id) == ["msg_0-text-0", "group-msg_1-tool-read", "msg_1-text-0"], "No Updates row of its own")
    #expect(entries[1] == .toolGroup(id: "msg_1-tool-read", tools: [read, Self.pendingNotice]))
    #expect(TranscriptEntryView.toolGroupLabel([read, Self.pendingNotice]).text == "Used 1 tool", "Notices don't inflate the count")
  }

  @Test func cancelledPendingNoticeLeavesTheTranscript() async {
    let store = noticeStore(items: [Self.noticeReply])
    await inbox(store, [pendingNoticeInput])
    await store.send(.inputCancelled("msg_notice"))
    #expect(store.state.items == [Self.noticeReply])
    #expect(store.state.pendingNoticeIDs.isEmpty)
  }

  @Test func pendingFailureNoticeKeepsItsCueWhileCollapsed() async {
    let store = noticeStore(items: [Self.noticeReply])
    let failed = OpenCodeTranscriptItem.notice(id: "msg_failed", text: "Subagent failed · Review", isError: true)
    await inbox(store, [OpenCodePendingInput(id: "msg_failed", text: "", notice: failed)])
    guard case let .toolGroup(_, tools)? = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true).last else {
      Issue.record("Expected the failure in a group")
      return
    }
    #expect(TranscriptEntryView.toolGroupFailedNotices(tools) == "Subagent failed")
  }

  @Test(arguments: ["typed", "sendNow", "voice"])
  func pendingPromotionSurvivesInboxBeforeHistory(source: String) async {
    let session = testSession(id: "ses_promotion", title: "Promotion")
    let first = OpenCodeTranscriptItem.userText(id: "msg_first", text: "First")
    let id = "msg_11111111111111111111111111111111"
    let text = source == "voice"
      ? "Voice delegation. Instruction is the cleaned interpretation of the user's request.\n{\"instruction\":\"Check the build\",\"transcript_delta\":[\"user: check it\"]}"
      : "Check the build"
    let input = OpenCodePendingInput(id: id, text: text, delivery: source == "sendNow" ? .queue : .steer)
    var state = makeState(session: session, cachedItems: [first])
    state.isExternallyActive = true
    if source != "voice" { state.promptStates[id] = .init(requestEpoch: 1, admission: .admitted) }
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, _, messageID in
        #expect(messageID == id)
        for await _ in gate.stream { break }
        return [.userText(id: id, text: text)]
      }
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [.init(id: id, text: text, delivery: .steer)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [input]))
    if source == "sendNow" {
      await store.send(.pendingInputSendNowTapped(id))
      await store.receive(\.pendingInputsResponse)
    }
    let pending = store.state.queuedInputRows
    #expect(pending.map(\.id) == [id])
    await store.send(.pendingInputsResponse(sessionID: session.id, []))
    #expect(store.state.queuedInputRows == pending, "An inbox omission is not a rendered promotion")
    gate.continuation.yield(); gate.continuation.finish()
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.items == [first, .userText(id: id, text: text)])
    #expect(store.state.queuedInputs.isEmpty)
    let entries = TranscriptEntry.build(from: store.state.items, isRunning: true)
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: TranscriptEntry.build(from: [first]), previousQueued: pending,
      previousEntryStableIDs: ["user-msg_first": "user-msg_first"], previousQueuedStableIDs: [id: id],
      entries: entries, queued: store.state.queuedInputRows
    )
    #expect(plan.entryStableIDs["user-\(id)"] == id)
    #expect(plan.promotedEntryIDs == ["user-\(id)"])
    // A page read captured before delivery must not erase the targeted echo.
    await store.send(.transcriptResponse(sessionID: session.id, .success([first])))
    #expect(store.state.items == [first, .userText(id: id, text: text)])
    // A newer page can omit it too, but it must stay before that page, never
    // stick below later replies as if it were still an undelivered prompt.
    let later = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_later-text-0", blocks: [])
    await store.send(.transcriptResponse(sessionID: session.id, .success([later])))
    #expect(store.state.items.firstIndex { $0.id == id }! < store.state.items.firstIndex { $0.id == later.id }!)
    await store.send(.transcriptResponse(sessionID: session.id, .success([first, .userText(id: id, text: text)])))
    #expect(store.state.optimisticPromptIDs.isEmpty)
    #expect(store.state.echoedPromptIDs.isEmpty)
    await store.finish()
  }

  /// Move to Queue on a waiting steering message: it leaves the transcript
  /// for the queued pill at once, the server is asked to queue it, and a
  /// failure puts it back as steering.
  @Test(arguments: [false, true])
  func steeringMessageMovesToTheQueue(fails: Bool) async {
    let session = testSession(id: "ses_queue", title: "Queue")
    let steering = OpenCodePendingInput(id: "msg_steer", text: "Use the staging bucket", delivery: .steer)
    let later = OpenCodePendingInput(id: "msg_later", text: "And keep retries at 3", delivery: .steer)
    var state = makeState(session: session, cachedItems: [.userText(id: "msg_first", text: "First")])
    state.isExternallyActive = true
    state.queuedInputs = [steering, later]
    state.pendingPromptPositions[steering.id] = .init(precedingPromptIDs: ["msg_first"], precedingMessageIDs: [], requestEpoch: 1)
    let calls = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.setPendingInputDelivery = { _, sessionID, id, delivery throws(OpenCodeClientError) in
        #expect(sessionID == session.id)
        calls.withValue { $0.append((id, delivery)) }
        if fails { throw OpenCodeClientError(message: "The server returned HTTP 409.", statusCode: 409) }
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        fails ? [steering, later] : [.init(id: steering.id, text: steering.text, delivery: .queue), later]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputMoveToQueueTapped(steering.id)) {
      $0.queuedInputs[0].delivery = .queue
    }
    #expect(store.state.queuedInputRows.first?.waitsInQueuedPill == true, "It waits in the pill now")
    #expect(store.state.pendingPromptPositions[steering.id]?.precedingPromptIDs.contains(later.id) == true,
            "Queued, the steering message sent after it may overtake it")
    if fails {
      await store.receive(\.pendingInputUpdateFailed) {
        $0.queuedInputs[0].delivery = .steer
      }
    }
    await store.receive(\.pendingInputsRequested)
    await store.receive(\.pendingInputsResponse)
    #expect(calls.value.map(\.0) == [steering.id])
    #expect(calls.value.map(\.1) == [.queue])
    #expect(store.state.queuedInputs.map(\.delivery) == [fails ? .steer : .queue, .steer])
    #expect(store.state.items.contains { if case .info = $0 { true } else { false } } == fails)

    // Only a waiting steering message moves: a queued one is already there.
    if !fails {
      await store.send(.pendingInputMoveToQueueTapped(steering.id))
      #expect(calls.value.count == 1)
    }
    await store.finish()
  }

  /// An inbox read that started before Move to Queue (or Send Now) lists the
  /// old delivery; it must not move the message back while the switch is on
  /// its way, and the server's confirmation retires the override.
  @Test(arguments: [OpenCodeDelivery.steer, .queue])
  func anInboxReadFromBeforeADeliveryChangeDoesNotBounceIt(from: OpenCodeDelivery) async {
    let session = testSession(id: "ses_bounce", title: "Bounce")
    let to: OpenCodeDelivery = from == .steer ? .queue : .steer
    let input = OpenCodePendingInput(id: "msg_bounce", text: "Check the logs", delivery: from)
    var state = makeState(session: session, cachedItems: [.userText(id: "msg_first", text: "First")])
    state.isExternallyActive = true
    state.queuedInputs = [input]
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, _ in
        for await _ in gate.stream { break }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [.init(id: input.id, text: input.text, delivery: to)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(from == .steer ? .pendingInputMoveToQueueTapped(input.id) : .pendingInputSendNowTapped(input.id))
    await store.send(.pendingInputsResponse(sessionID: session.id, [input]))
    #expect(store.state.queuedInputs.map(\.delivery) == [to], "The stale read leaves it where it was moved")
    #expect(store.state.deliveryOverrides[input.id] == to)
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.pendingInputsRequested)
    await store.receive(\.pendingInputsResponse)
    #expect(store.state.queuedInputs.map(\.delivery) == [to])
    #expect(store.state.deliveryOverrides.isEmpty, "Confirmed by the server")
    await store.finish()
  }

  /// Move to Queue and Delete while the message's send is still in flight:
  /// the row changes at once, an inbox read from before the change doesn't
  /// move it back, and the server hears about it once the send is admitted.
  @Test(arguments: ["moveToQueue", "delete", "deleteThenFails"])
  func changesWhileTheSendIsInFlightReachTheServerOnAdmission(change: String) async {
    let session = testSession(id: "ses_flight", title: "Flight")
    let id = "msg_flight"
    let steering = OpenCodePendingInput(id: id, text: "Use the staging bucket", delivery: .steer)
    var state = makeState(session: session, cachedItems: [.userText(id: "msg_first", text: "First")])
    state.isExternallyActive = true
    state.isAwaitingReply = true
    state.queuedInputs = [steering]
    state.promptStates[id] = .init(requestEpoch: 1)
    state.sentDeliveries[id] = .steer
    state.optimisticPromptIDs = [id]
    let deliveries = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let cancelled = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, delivery in deliveries.withValue { $0.append((id, delivery)) } }
      $0.openCodeClient.cancelPendingInput = { _, _, id in cancelled.withValue { $0.append(id) } }
      $0.openCodeClient.pendingInputs = { _, _ in
        change == "moveToQueue" ? [.init(id: id, text: steering.text, delivery: .queue)] : []
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    if change == "moveToQueue" {
      await store.send(.pendingInputMoveToQueueTapped(id)) {
        $0.queuedInputs[0].delivery = .queue
        $0.deliveryOverrides[id] = .queue
      }
      // The server still lists it as steering until the deferred change.
      await store.send(.pendingInputsResponse(sessionID: session.id, [steering]))
      #expect(store.state.queuedInputs.map(\.delivery) == [.queue], "An older read doesn't bounce it back")
    } else {
      await store.send(.pendingInputCancelTapped(id)) {
        $0.queuedInputs = []
        $0.cancelledInputIDs = [id]
        $0.optimisticPromptIDs = []
      }
      #expect(store.state.promptStates[id]?.admission == .sent, "Kept until the send settles")
      await store.send(.pendingInputsResponse(sessionID: session.id, [steering]))
      #expect(store.state.queuedInputs.isEmpty)
    }
    #expect(deliveries.value.isEmpty && cancelled.value.isEmpty, "Nothing reaches the server before admission")

    if change == "deleteThenFails" {
      let pending = SessionFeature.PendingPrompt(messageID: id, text: steering.text, attachments: [], wasRunning: true, delivery: .steer, requestEpoch: 1)
      await store.send(.promptFailed(sessionID: session.id, OpenCodeClientError(message: "The server returned HTTP 502.", statusCode: 502), pending))
      #expect(store.state.failedSends.isEmpty, "A deleted message's failed send isn't offered for retry")
      #expect(store.state.items == [.userText(id: "msg_first", text: "First")])
      #expect(store.state.promptStates[id] == nil)
    } else {
      await store.send(.promptAdmitted(sessionID: session.id, messageID: id, requestEpoch: 1))
      await store.receive(\.pendingInputsRequested)
      if change == "moveToQueue" {
        #expect(deliveries.value.map(\.0) == [id])
        #expect(deliveries.value.map(\.1) == [.queue])
        #expect(cancelled.value.isEmpty)
      } else {
        #expect(cancelled.value == [id])
        #expect(deliveries.value.isEmpty)
        #expect(store.state.promptStates[id] == nil)
      }
      #expect(store.state.sentDeliveries[id] == nil)
    }
    await store.finish()
  }

  /// Delete on a waiting steering message cancels it on the server and
  /// takes its row out at once, like Cancel in the queued sheet.
  @Test
  func steeringMessageDeletes() async {
    let session = testSession(id: "ses_delete", title: "Delete")
    let steering = OpenCodePendingInput(id: "msg_steer", text: "Never mind", delivery: .steer)
    var state = makeState(session: session, cachedItems: [.userText(id: "msg_first", text: "First")])
    state.isExternallyActive = true
    state.queuedInputs = [steering]
    let cancelled = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelPendingInput = { _, sessionID, id in
        #expect(sessionID == session.id)
        cancelled.withValue { $0.append(id) }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [steering] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputCancelTapped(steering.id)) {
      $0.queuedInputs = []
      $0.cancelledInputIDs = [steering.id]
    }
    await store.receive(\.pendingInputsRequested)
    await store.receive(\.pendingInputsResponse)
    #expect(cancelled.value == [steering.id])
    #expect(store.state.queuedInputs.isEmpty, "A read from before the cancel doesn't bring it back")
    await store.finish()
  }

  @Test(arguments: [false, true])
  func cancelledPromotionRejectsItsLateEcho(remote: Bool) async {
    let session = testSession(id: "ses_cancel", title: "Cancel")
    let first = OpenCodeTranscriptItem.userText(id: "first", text: "First")
    let input = OpenCodePendingInput(id: "msg_cancel", text: "Cancel me")
    var state = makeState(session: session, cachedItems: [first])
    if !remote { state.promptStates[input.id] = .init(requestEpoch: 1, admission: .admitted) }
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, _, _ in
        for await _ in gate.stream { break }
        return [.userText(id: input.id, text: input.text)]
      }
      $0.openCodeClient.cancelPendingInput = { _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [input]))
    await store.send(.pendingInputsResponse(sessionID: session.id, []))
    #expect(store.state.queuedInputs == [input])
    await store.send(remote ? .inputCancelled(input.id) : .pendingInputCancelTapped(input.id))
    gate.continuation.yield(); gate.continuation.finish()
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.pendingPromptPositions.isEmpty)
    #expect(store.state.items == [first])
    await store.send(.pendingInputsResponse(sessionID: session.id, [input]))
    #expect(store.state.queuedInputs.isEmpty)
  }

  @Test(arguments: [404, 500])
  func remotePromptLookupOnlyRetiresAuthoritativeAbsence(status: Int) async {
    let session = testSession(id: "ses_lookup", title: "Lookup")
    let input = OpenCodePendingInput(id: "msg_remote", text: "From voice")
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Read failed", statusCode: status)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [input]))
    await store.send(.pendingInputsResponse(sessionID: session.id, []))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.queuedInputs == (status == 404 ? [] : [input]))
    #expect(!store.state.cancelledInputIDs.contains(input.id), "A 404 is not an explicit cancellation")
    await store.send(.pendingInputsResponse(sessionID: session.id, [input]))
    #expect(store.state.queuedInputs == [input], "An authoritative inbox read can restore a remote prompt")
  }

  @Test(arguments: ["steer", "sendNow", "cancelFirst", "voice"])
  func promotionDoesNotDependOnAnUndeliveredPredecessor(path: String) async {
    let session = testSession(id: "ses_order", title: "Order")
    let first = OpenCodeTranscriptItem.userText(id: "msg_first", text: "First")
    let queued = OpenCodePendingInput(id: "msg_queued", text: "Later", delivery: .queue)
    let second = OpenCodePendingInput(
      id: "msg_second", text: path == "voice" ? "Voice delegation" : "Do this now",
      delivery: path == "sendNow" ? .queue : .steer
    )
    var state = makeState(session: session, cachedItems: [first])
    state.isExternallyActive = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [queued, .init(id: second.id, text: second.text, delivery: .steer)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [queued]))
    await store.send(.pendingInputsResponse(sessionID: session.id, [queued, second]))
    if path == "sendNow" {
      await store.send(.pendingInputSendNowTapped(second.id))
      await store.receive(\.pendingInputsResponse)
    }
    if path == "cancelFirst" { await store.send(.inputCancelled(queued.id)) }
    let epoch = store.state.pendingPromptPositions[second.id]!.requestEpoch
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: second.id, requestEpoch: epoch, items: [.userText(id: second.id, text: second.text)]))
    #expect(store.state.items.map(\.id) == [first.id, second.id])
    #expect(!store.state.queuedInputs.contains { $0.id == second.id })
    if path != "cancelFirst" {
      let epoch = store.state.pendingPromptPositions[queued.id]!.requestEpoch
      await store.send(.promptEchoResponse(sessionID: session.id, messageID: queued.id, requestEpoch: epoch, items: [.userText(id: queued.id, text: queued.text)]))
      #expect(store.state.items.map(\.id) == [first.id, second.id, queued.id], "The queued prompt delivers after the steering prompt")
    }
    await store.finish()
  }

  @Test(arguments: ["info", "notice", "projection"])
  func promotionSurvivesATransientLastRow(kind: String) async {
    let session = testSession(id: "ses_transient", title: "Transient")
    let first = OpenCodeTranscriptItem.userText(id: "msg_first", text: "First")
    let transient: OpenCodeTranscriptItem = switch kind {
    case "info": .info(id: "transient", text: "Temporary")
    case "notice": .notice(id: "transient", text: "Temporary")
    default: .assistantMarkdown(id: "msg_reply-text-0", blocks: [])
    }
    let initial = kind == "projection" ? [transient] : [first, transient]
    let refreshed: [OpenCodeTranscriptItem] = kind == "projection"
      ? [.assistantMarkdown(id: "msg_reply-text-1", blocks: [])] : [first]
    let store = TestStore(initialState: makeState(session: session, cachedItems: initial)) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.message = { _, _, _ in refreshed }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [.init(id: "msg_next", text: "Next")]))
    if kind == "projection" {
      await store.send(.refreshRequested(.settlement(messageID: "msg_reply")))
      await store.receive(\.refreshResponse)
    } else {
      await store.send(.transcriptResponse(sessionID: session.id, .success(refreshed)))
    }
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_next", requestEpoch: 1, items: [.userText(id: "msg_next", text: "Next")]))
    #expect(store.state.items.map(\.id) == refreshed.map(\.id) + ["msg_next"])
    await store.finish()
  }

  @Test func newerInboxFetchWinsOverALateEmptyRead() async {
    let session = testSession(id: "ses_inbox", title: "Inbox")
    let input = OpenCodePendingInput(id: "msg_voice", text: "From voice")
    let old = AsyncStream<[OpenCodePendingInput]>.makeStream()
    let new = AsyncStream<[OpenCodePendingInput]>.makeStream()
    let started = AsyncStream<Int>.makeStream()
    var starts = started.stream.makeAsyncIterator()
    let count = LockIsolated(0)
    let lookups = LockIsolated(0)
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.pendingInputs = { _, _ in
        let index = count.withValue { $0 += 1; return $0 }
        started.continuation.yield(index)
        for await inputs in index == 1 ? old.stream : new.stream { return inputs }
        return []
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        lookups.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "Not delivered", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.inputEnqueued(nil))
    #expect(await starts.next() == 1)
    await store.send(.inputEnqueued(nil))
    #expect(await starts.next() == 2)
    new.continuation.yield([input]); new.continuation.finish()
    await store.receive(\.pendingInputsResponse)
    old.continuation.yield([]); old.continuation.finish()
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(lookups.value == 0, "The cancelled older inbox read must not trigger a message lookup")
    #expect(store.state.queuedInputs == [input])
    #expect(store.state.cancelledInputIDs.isEmpty)
    started.continuation.finish()
  }

  @Test func composerSendCarriesThisPhonesNotificationCallback() async {
    let session = testSession(id: "ses_notify", title: "Notify")
    var state = makeState(session: session, cachedItems: [])
    state.draft = "Fix the bug"
    let callback = URL(string: "https://relay.example/v1/notify/sealed")!
    let seen = LockIsolated<[URL?]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.sessionNotifications.callbackURL = { _ in callback }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        seen.withValue { $0.append(PromptNotification.callbackURL) }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(60)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    await store.skipInFlightEffects()
    #expect(seen.value == [callback])
    #expect(PromptNotification.callbackURL == nil, "The callback must not leak beyond the send")
  }

  /// A send from a reader browsing a long session lets go of the rows they
  /// were reading in the send's own update, so the list applies one
  /// snapshot rather than trimming them a frame into its glide to the end.
  @Test func sendingWhileBrowsingALongSessionReturnsTheWindowToTheEndAtOnce() async {
    let session = testSession(id: "ses_long", title: "Long")
    let items: [OpenCodeTranscriptItem] = (0..<30).map { .userText(id: "msg_\($0)", text: "Message \($0)") }
    var state = makeState(session: session, cachedItems: items)
    state.draft = "Back to the end"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(60)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.transcriptBrowsingChanged(true))
    let readingStart = store.state.visibleItems.first?.id
    #expect(readingStart == "msg_10")
    #expect(store.state.browsingWindowStartID == readingStart)
    await store.send(.sendTapped) {
      $0.browsingWindowStartID = nil
    }
    #expect(store.state.visibleItems.count == store.state.visibleLimit)
    #expect(store.state.visibleItems.last?.id == store.state.lastSentItemID)
    await store.skipInFlightEffects()
  }

  @Test func typedSteeringOvertakesAQueuedPrompt() async {
    let session = testSession(id: "ses_typed", title: "Typed")
    let queued = OpenCodePendingInput(id: "msg_queued", text: "Later", delivery: .queue)
    let id = "msg_00000000000100000000000000"
    var state = makeState(session: session, cachedItems: [.userText(id: "msg_first", text: "First")])
    state.isExternallyActive = true
    state.draft = "Now"
    let wait = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, messageID, delivery in
        #expect(messageID == id)
        #expect(delivery == .steer)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [queued, .init(id: id, text: "Now")] }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        for await _ in wait.stream { break }
        throw OpenCodeClientError(message: "Disconnected")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [queued]))
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    await store.receive(\.pendingInputsResponse)
    let epoch = store.state.promptStates[id]!.requestEpoch
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: id, requestEpoch: epoch, items: [.userText(id: id, text: "Now")]))
    #expect(store.state.items.map(\.id) == ["msg_first", id])
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: queued.id, requestEpoch: 1, items: [.userText(id: queued.id, text: queued.text)]))
    #expect(store.state.items.map(\.id) == ["msg_first", id, queued.id])
    wait.continuation.yield(); wait.continuation.finish()
    await store.finish()
  }

  @Test func deliveredPromptBehindANewerAssistantWindowDoesNotBecomeTheTail() async {
    let session = testSession(id: "ses_window", title: "Window")
    let first = OpenCodeTranscriptItem.userText(id: "msg_first", text: "First")
    let later = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_later-text-0", blocks: [])
    let store = TestStore(initialState: makeState(session: session, cachedItems: [first])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, [.init(id: "msg_pending", text: "Earlier")]))
    // The newest page has moved beyond the prompt, even though it contains
    // only assistant messages and therefore adds no new prompt IDs.
    await store.send(.transcriptResponse(sessionID: session.id, .success([later])))
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_pending", requestEpoch: 1, items: [.userText(id: "msg_pending", text: "Earlier")]))
    #expect(store.state.items == [first, later])
    #expect(store.state.queuedInputs.isEmpty)
    await store.finish()
  }

  @Test(arguments: [false, true])
  func lateFirstPromptEchoRespectsInboxOrder(firstIsQueued: Bool) async {
    let session = testSession(id: "ses_order", title: "Order")
    let first = OpenCodeTranscriptItem.userText(id: "msg_a", text: "First")
    let second = OpenCodeTranscriptItem.userText(id: "msg_b", text: "Second")
    let inputs: [OpenCodePendingInput] = [
      .init(id: first.id, text: "First", delivery: firstIsQueued ? .queue : .steer),
      .init(id: second.id, text: "Second", delivery: .steer),
    ]
    var state = makeState(session: session, cachedItems: [])
    state.earlierHistory = .loading(cursor: nil, reachedLoadedItems: false)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, inputs))
    // Repeated reads must preserve the same predecessor ordering too.
    await store.send(.pendingInputsResponse(sessionID: session.id, inputs))
    await store.send(.transcriptResponse(sessionID: session.id, .success([second])))
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: first.id, requestEpoch: 1, items: [first]))
    #expect(store.state.queuedInputs.isEmpty)
    if firstIsQueued {
      #expect(store.state.items == [second, first], "Steering can overtake a queued prompt")
    } else {
      #expect(store.state.items == [second], "The earlier steer must not append after the later one")
      await store.send(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: nil, .success(.init(items: [first, second], next: nil))))
      #expect(store.state.items == [first, second], "Paged history restores the earlier steer before its successor")
    }
    await store.finish()
  }

  @Test func oneMissingPendingPromptDoesNotReorderItsSiblings() async {
    let session = testSession(id: "ses_order", title: "Order")
    let inputs = [OpenCodePendingInput(id: "msg_a", text: "First"), .init(id: "msg_b", text: "Second")]
    let store = TestStore(initialState: makeState(session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputsResponse(sessionID: session.id, inputs))
    await store.send(.pendingInputsResponse(sessionID: session.id, [inputs[1]]))
    #expect(store.state.queuedInputs == inputs)
    await store.finish()
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_a", requestEpoch: 1, items: [.userText(id: "msg_a", text: "First")]))
    await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_b", requestEpoch: 2, items: [.userText(id: "msg_b", text: "Second")]))
    #expect(store.state.items.map(\.id) == ["msg_a", "msg_b"])
    #expect(store.state.queuedInputs.isEmpty)
  }

  @Test
  func failedPromptLookupKeepsQueueAndLateInboxCannotDuplicateRemotePrompt() async {
    let session = testSession(directory: "/tmp/demo")
    var state = makeState(session: session, cachedItems: [.userText(id: "msg_remote", text: "Other client")])
    state.queuedInputs = [.init(id: "msg_pending", text: "Still pending")]
    state.promptStates["msg_pending"] = .init(requestEpoch: 1, admission: .admitted)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await store.send(.pendingInputsResponse(sessionID: session.id, [.init(id: "msg_remote", text: "Other client")]))
    await store.finish()
    #expect(store.state.queuedInputs.map(\.id) == ["msg_pending"])
  }

  @Test func switchingSessionsCancelsPromptLookupAndRejectsItsLateEcho() async {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_child", title: "Child", parentID: root.id)
    var state = makeState(session: root, cachedItems: [])
    state.familySessions = [root, child]
    state.queuedInputs = [.init(id: "msg_pending", text: "Root prompt")]
    state.promptStates["msg_pending"] = .init(requestEpoch: 1, admission: .admitted)
    let (responses, continuation) = AsyncStream<[OpenCodeTranscriptItem]>.makeStream()
    defer { continuation.finish() }
    let cancelled = LockIsolated(false)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        for await items in responses { return items }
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
    let lookup = await store.send(.pendingInputsResponse(sessionID: root.id, []))
    await store.send(.familyPicked(child.id))
    await lookup.finish()
    #expect(cancelled.value)
    await store.send(.promptEchoResponse(sessionID: root.id, messageID: "msg_pending", requestEpoch: 1, items: [.userText(id: "msg_pending", text: "Root prompt")]))
    #expect(store.state.items.isEmpty)
    #expect(store.state.promotedPromptIDs.isEmpty)
    await store.skipInFlightEffects()
  }
}
