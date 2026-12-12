import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The New divider (an experiment): what arrived while the reader was away,
/// shown only when it doesn't fit on screen, and the reads that bring it
/// before they're back.
@MainActor
struct NewMessagesTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "", password: "")
  private func agent(_ id: String) -> OpenCodeTranscriptItem {
    .userText(id: id, text: id, source: .session(id: "ses_other"))
  }
  private func session(_ id: String) -> OpenCodeSession {
    .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
  }
  private func user(_ id: String) -> OpenCodeTranscriptItem { .userText(id: id, text: id) }
  private func reply(_ id: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(id)"))
  }

  /// A server that answers every read a screen makes, with `transcript`.
  private func stub(_ values: inout DependencyValues, transcript: @escaping @Sendable () -> [OpenCodeTranscriptItem]) {
    values.continuousClock = ImmediateClock()
    values.date.now = Date(timeIntervalSince1970: 100)
    values.uuid = .incrementing
    values.openCodeClient.transcript = { _, _, _ in transcript() }
    values.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
    values.openCodeClient.getSession = { _, id in .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10)) }
    values.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
    values.openCodeClient.runningShells = { _, _ in [] }
    values.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    values.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    values.openCodeClient.pendingInputs = { _, _ in [] }
    values.openCodeClient.contextUsage = { _, _ in .inconclusive }
    values.openCodeClient.viewSession = { _, _, _ in }
  }

  private func resumeStore(
    state: SessionFeature.State,
    transcript: @escaping @Sendable () -> [OpenCodeTranscriptItem]
  ) -> TestStoreOf<SessionFeature> {
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      stub(&$0, transcript: transcript)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func firstUnseenSkipsWhatWasOnScreenAndClientNotices() {
    let items = [user("m1"), reply("m2"), .info(id: "info-1", text: "Note"), reply("m3"), reply("m4")]
    #expect(NewMessagesMark.firstUnseen(in: items, seen: ["m1", "m2"]) == "m3")
    #expect(NewMessagesMark.firstUnseen(in: items, seen: ["m1", "m2", "m3", "m4"]) == nil)
    // Nothing to compare with: no divider.
    #expect(NewMessagesMark.firstUnseen(in: items, seen: []) == nil)
  }

  /// The reader's own messages never count, from this phone or another
  /// client, and sending one reads everything above it; a message an agent
  /// sent into the session is news.
  @Test func ownMessagesNeverCountAndReadWhatsAboveThem() {
    let seen: Set<String> = ["m1", "m2"]
    // Their own message (sent from the desktop while away), then its reply.
    #expect(NewMessagesMark.firstUnseen(in: [user("m1"), reply("m2"), user("m3"), reply("m4")], seen: seen) == "m4")
    // Only their own message: nothing new.
    #expect(NewMessagesMark.firstUnseen(in: [user("m1"), reply("m2"), user("m3")], seen: seen) == nil)
    // A reply they answered from another client was read there.
    #expect(NewMessagesMark.firstUnseen(in: [user("m1"), reply("m2"), reply("m3"), user("m4")], seen: seen) == nil)
    #expect(NewMessagesMark.firstUnseen(in: [user("m1"), reply("m2"), reply("m3"), user("m4"), reply("m5")], seen: seen) == "m5")
    // Images and files sent with their message are theirs too.
    let images = OpenCodeTranscriptItem.userImages(id: "m3-images", images: [])
    #expect(NewMessagesMark.firstUnseen(in: [user("m1"), reply("m2"), user("m3"), images], seen: seen) == nil)
    // Another session's agent forwarding a prompt is news.
    #expect(NewMessagesMark.firstUnseen(in: [user("m1"), reply("m2"), agent("m3"), reply("m4")], seen: seen) == "m3")
  }

  /// When the mark's row isn't among the entries, the divider sits above the
  /// next entry that holds something new.
  @Test func placementFallsToTheNextEntryWithNewItems() {
    let tool = OpenCodeTranscriptItem.notice(id: "n3", text: "Shell finished")
    let items = [user("m1"), reply("m2"), tool, reply("m4")]
    let entries = [TranscriptEntry.userGroup(id: "m1", items: [user("m1")], startsTurn: true), .single(reply("m2")), .single(reply("m4"))]
    let placement = NewMessagesPlacement.resolve(NewMessagesMark(itemID: "n3", generation: 3), items: items, entries: entries)
    #expect(placement == NewMessagesPlacement(entryID: "m4", generation: 3))
    #expect(NewMessagesPlacement.resolve(nil, items: items, entries: entries) == nil)
  }

  /// Back in the app: the read after the return puts the divider above the
  /// first row that wasn't on screen, and a later return with nothing new
  /// takes it away.
  @Test func theReadAfterAReturnPlacesTheDividerThenClearsIt() async {
    let away = [user("m1"), reply("m2")]
    let back = away + [reply("m3"), reply("m4")]
    let reads = LockIsolated([away, back, back])
    var state = SessionFeature.State(server: server, session: session("ses_new"), cachedItems: away)
    state.hasRenderedFirstContentFrame = true
    state.initialTranscriptIsFresh = true
    state.isVisible = true
    let store = resumeStore(state: state) {
      reads.withValue { $0.count > 1 ? $0.removeFirst() : $0[0] }
    }

    // A read while the reader is still here changes nothing.
    await store.send(.refreshRequested(.invalidation))
    await store.receive(\.refreshResponse, timeout: .seconds(1))
    #expect(store.state.newMessages == nil)

    await store.send(.visibilityChanged(false))
    #expect(store.state.newMessagesBaseline == ["m1", "m2"])
    await store.send(.visibilityChanged(true))
    await store.receive(\.refreshResponse, timeout: .seconds(1))
    #expect(store.state.newMessages == NewMessagesMark(itemID: "m3", lastItemID: "m4", generation: 1))
    #expect(store.state.newMessagesBaseline == nil)

    // Once read past, a quick trip away with nothing new shows nothing.
    await store.send(.newMessagesPassed(generation: 1))
    await store.send(.visibilityChanged(false))
    await store.send(.visibilityChanged(true))
    await store.receive(\.refreshResponse, timeout: .seconds(1))
    #expect(store.state.newMessages == nil)
  }

  /// Several messages that fit on screen show at the bottom with no divider:
  /// in front of the reader they're read, so only what comes after them can
  /// make one.
  @Test func messagesThatFitAreReadOnceShown() async {
    var state = SessionFeature.State(server: server, session: session("ses_fit"), cachedItems: [user("m1"), reply("m2"), reply("m3"), reply("m4"), reply("m5")])
    state.isVisible = true
    state.noteOpening(seen: ["m1", "m2"])
    #expect(state.newMessages?.itemID == "m3")
    let generation = state.newMessages?.generation ?? 0
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    // An older mark's answer changes nothing.
    await store.send(.newMessagesFit(generation: generation - 1))
    #expect(store.state.newMessages != nil)
    await store.send(.newMessagesFit(generation: generation))
    #expect(store.state.newMessages == nil)
    #expect(store.state.newMessagesBaseline == ["m1", "m2", "m3", "m4", "m5"])
    #expect(store.state.newMessagesFitThrough == nil)

    var after = store.state
    do {
      after.updateNewMessagesMark(settles: false)
      #expect(after.newMessages == nil, "nothing new since what fit")
      after.items.append(reply("m6"))
      after.updateNewMessagesMark(settles: true)
    }
    #expect(after.newMessages?.itemID == "m6")
  }

  /// Decided as the reader arrives, the divider stays as decided while the
  /// reply streams on in front of them: what fit is read and nothing that
  /// streams in after it makes a mark, and a divider that didn't fit keeps
  /// its place.
  @Test(arguments: [true, false])
  func theArrivalsDecisionHoldsWhileStreaming(_ fits: Bool) async throws {
    var state = SessionFeature.State(server: server, session: session("ses_decided"), cachedItems: [user("m1"), reply("m2"), reply("m3")])
    state.isVisible = true
    state.hasRenderedFirstContentFrame = true
    state.noteOpening(seen: ["m1", "m2"])
    let mark = try #require(state.newMessages)
    #expect(mark == NewMessagesMark(itemID: "m3", lastItemID: "m3", generation: 1))
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    if fits {
      // The list measured it all on screen.
      await store.send(.newMessagesFit(generation: mark.generation)) {
        $0.newMessages = nil
        $0.newMessagesBaseline = ["m1", "m2", "m3"]
      }
    }
    // An older mark's answer changes nothing.
    await store.send(.newMessagesFit(generation: mark.generation - 1))
    await store.send(.contentBatch(sessionID: "ses_decided", events: [
      .textDelta(messageID: "msg_live", ordinal: 0, delta: "Streaming reply"),
    ])) {
      self.applyLive(&$0, key: "ses_decided")
      $0.liveText = ["msg_live-text-0": "Streaming reply"]
      $0.items.append(.assistantMarkdown(id: "msg_live-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming reply"), inProgress: true))
      // In front of the reader: seen, whatever the read after it brings.
      $0.newMessagesWatched = ["msg_live-text-0"]
    }
    #expect(store.state.newMessages == (fits ? nil : mark))
  }

  /// Rows the stream brings while away are measured as a whole each time:
  /// rows that each fit can add up to a backlog that doesn't. What fit is
  /// read only once the reader is back in front of it.
  @Test func whatFitsWhileAwayIsMeasuredAgainAsMoreArrives() async {
    var state = SessionFeature.State(server: server, session: session("ses_away"), cachedItems: [user("m1"), reply("m2"), reply("m3")])
    state.noteOpening(seen: ["m1", "m2"])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.newMessagesFit(generation: store.state.newMessages?.generation ?? 0))
    #expect(store.state.newMessages == nil)
    #expect(store.state.newMessagesFitThrough == "m3")
    #expect(store.state.newMessagesBaseline == ["m1", "m2"], "not read while away")

    var away = store.state
    do {
      away.items.append(reply("m4"))
      away.updateNewMessagesMark(settles: false)
    }
    #expect(away.newMessages?.itemID == "m3", "the whole span, from the first row they missed")
    #expect(away.newMessagesFitThrough == nil)

    // Back in front of a span that fit: it's read.
    await store.send(.visibilityChanged(true))
    #expect(store.state.newMessagesBaseline == ["m1", "m2", "m3"])
    #expect(store.state.newMessagesFitThrough == nil)
  }

  /// A mark placed early (the drawer's copy, or the stream while away) is
  /// placed again when the read after the return brings more below it, so
  /// the list brings the reader to those rows too; leaving drops it.
  @Test func moreRowsUnderAnEarlyMarkMakeANewMark() {
    var state = SessionFeature.State(server: server, session: session("ses_more"), cachedItems: [user("m1"), reply("m2"), reply("m3")])
    state.noteOpening(seen: ["m1", "m2"])
    let early = state.newMessages
    #expect(early?.itemID == "m3")
    state.items.append(reply("m4"))
    state.updateNewMessagesMark(settles: true)
    #expect(state.newMessages?.itemID == "m3")
    #expect(state.newMessages?.generation != early?.generation)
    state.noteLeaving()
    #expect(state.newMessages == nil)
    #expect(state.newMessagesBaseline == ["m1", "m2"])
  }

  /// The divider's window keeps rows above it, short of every loaded row (a
  /// window over all of them asks for older history).
  @Test func theDividersWindowStopsShortOfEveryLoadedRow() {
    let items = (0..<30).map { reply("m\($0)") }
    var state = SessionFeature.State(server: server, session: session("ses_window"), cachedItems: items)
    state.noteOpening(seen: Set((0..<12).map { "m\($0)" }))
    #expect(state.newMessages?.itemID == "m12")
    #expect(state.visibleLimit == 29)
  }

  /// With every older row loaded, the window can reach the session's first
  /// row: nothing older is left to ask for.
  @Test func theDividersWindowReachesTheFirstRowOnceHistoryIsExhausted() {
    let items = (0..<30).map { reply("m\($0)") }
    var state = SessionFeature.State(server: server, session: session("ses_window_all"), cachedItems: items)
    state.earlierHistory = .exhausted
    state.noteOpening(seen: Set((0..<12).map { "m\($0)" }))
    #expect(state.newMessages?.itemID == "m12")
    #expect(state.visibleLimit == 30)
    #expect(state.visibleItems.first?.id == "m0")
  }

  private let liveID = "msg_live-text-0"
  private var liveRow: OpenCodeTranscriptItem {
    .assistantMarkdown(id: liveID, blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming reply"), inProgress: true)
  }
  private var liveDelta: SessionFeature.Action {
    .contentBatch(sessionID: "ses_live", events: [.textDelta(messageID: "msg_live", ordinal: 0, delta: "Streaming reply")])
  }
  private func pageRead(_ items: [OpenCodeTranscriptItem], id: Int = 1) -> SessionFeature.Action {
    .refreshResponse(sessionID: "ses_live", requestID: id, .success(.init(observed: session("ses_live"), items: items, scope: .page)))
  }
  /// On screen, back in a session whose return read (`reason`) is still out.
  private func watching(_ items: [OpenCodeTranscriptItem], reason: SessionFeature.RefreshReason = .resume) -> SessionFeature.State {
    var state = SessionFeature.State(server: server, session: session("ses_live"), cachedItems: items)
    state.isVisible = true
    state.hasRenderedFirstContentFrame = true
    state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: reason)
    return state
  }

  /// Kit's bug: rows that stream in front of the reader while the read
  /// after their return is out are seen, so that read never marks them;
  /// a row it brings from while they were away still is.
  @Test func liveStreamedRowsWhileOpenRefreshInFlightAreNotMarkedNew() async {
    var state = watching([user("m1"), reply("m2")])
    state.newMessagesBaseline = ["m1", "m2"]
    let store = resumeStore(state: state) { [] }
    await store.send(liveDelta)
    #expect(store.state.items.last?.id == liveID)
    #expect(store.state.newMessages == nil)
    await store.send(pageRead([user("m1"), reply("m2"), liveRow]))
    #expect(store.state.newMessages == nil, "streamed in front of them")
    #expect(store.state.newMessagesBaseline == nil)

    var away = watching([user("m1"), reply("m2")])
    away.newMessagesBaseline = ["m1", "m2"]
    let awayStore = resumeStore(state: away) { [] }
    await awayStore.send(liveDelta)
    await awayStore.send(pageRead([user("m1"), reply("m2"), reply("m3"), liveRow]))
    #expect(awayStore.state.newMessages?.itemID == "m3", "arrived while away, above what streamed")
  }

  /// A message's read already out with the return's page read queued after
  /// it: another message's read never takes the page read's place, so the
  /// return still settles.
  @Test func settlementRefreshDoesNotClobberPendingResumePageRefresh() async {
    var state = watching([user("m1"), reply("m2")], reason: .settlement(messageID: "m2"))
    state.refresh?.followup = .resume
    state.newMessagesBaseline = ["m1"]
    let store = resumeStore(state: state) { [] }
    await store.send(.refreshRequested(.settlement(messageID: "m3")))
    #expect(store.state.refresh?.followup == .resume)
  }

  /// What fit as the reader arrived is read; a reply that streams in under
  /// it afterwards is in front of them, so the read that follows doesn't
  /// put a divider above it.
  @Test func fittingMarkAbsorbedInFrontOfReaderDoesNotReappearOnSubsequentStreamRead() async throws {
    var state = watching([user("m1"), reply("m2"), reply("r1")], reason: .open)
    state.noteOpening(seen: ["m1", "m2"])
    let mark = try #require(state.newMessages)
    let store = resumeStore(state: state) { [] }
    await store.send(.newMessagesFit(generation: mark.generation))
    #expect(store.state.newMessages == nil)
    #expect(store.state.newMessagesBaseline == ["m1", "m2", "r1"])
    await store.send(liveDelta)
    await store.send(pageRead([user("m1"), reply("m2"), reply("r1"), liveRow]))
    #expect(store.state.newMessages == nil)
    #expect(store.state.newMessagesBaseline == nil)
  }

  private func tool(_ id: String) -> OpenCodeTranscriptItem {
    .tool(id: id, call: OpenCodeToolCall(callID: id, name: "read", status: .completed, input: .object([:]), output: [], error: nil, metadata: [:]))
  }

  /// Everything new joined a tool group the reader had on screen: there's
  /// no row to put the divider above, and no mark is left behind to wake on
  /// the reply that streams in next.
  @Test func midActivityGroupUnseenSettledDoesNotTriggerDividerOnNextLiveReply() {
    var state = SessionFeature.State(server: server, session: session("ses_group"), cachedItems: [user("u1"), tool("t1"), tool("t2")])
    state.newMessagesBaseline = ["u1", "t1"]
    state.updateNewMessagesMark(settles: true)
    #expect(state.newMessages == nil)
    state.items.append(reply("a1"))
    let entries = TranscriptEntry.build(from: state.items)
    #expect(NewMessagesPlacement.resolve(state.newMessages, items: state.items, entries: entries) == nil)
  }

  private func liveTool(_ toolID: String, _ events: (String) -> [OpenCodeLiveContentEvent]) -> SessionFeature.Action {
    .contentBatch(sessionID: "ses_away", events: events(toolID))
  }
  private func toolStarted(_ toolID: String) -> SessionFeature.Action {
    liveTool(toolID) { [.toolInputStarted(messageID: "msg_a", toolID: $0, name: "read")] }
  }
  private func toolTyped(_ toolID: String) -> SessionFeature.Action {
    liveTool(toolID) { [.toolInputDelta(messageID: "msg_a", toolID: $0, delta: "x")] }
  }

  /// Away, the stream marks what it brings: the first new row places the
  /// mark, rows after it only move its end, and a delta that adds no row
  /// changes nothing. Rows that join a group already on screen mark nothing.
  @Test func streamingWhileAwayMovesTheMarksEndAndFoldsIntoAGroupOnScreen() async {
    var state = SessionFeature.State(server: server, session: session("ses_away"), cachedItems: [user("u1"), tool("t1"), reply("a1")])
    state.noteOpening(seen: ["u1", "t1", "a1"])
    #expect(state.newMessages == nil)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    func row(_ toolID: String, input: String = "") -> OpenCodeTranscriptItem {
      .tool(id: "msg_a-tool-\(toolID)", call: OpenCodeToolCall(
        callID: toolID, messageID: "msg_a", name: "read", status: .streaming, input: .string(input), output: [], error: nil, metadata: [:]
      ))
    }
    await store.send(toolStarted("x1")) {
      self.applyLive(&$0, key: "ses_away", turn: "u1", message: "msg_a", baseline: "msg_a-tool-x1")
      $0.items.append(row("x1")); $0.newMessagesGeneration = 1
      $0.newMessages = NewMessagesMark(itemID: "msg_a-tool-x1", lastItemID: "msg_a-tool-x1", generation: 1)
    }
    await store.send(toolStarted("x2")) {
      $0.items.append(row("x2")); $0.newMessagesGeneration = 2
      $0.newMessages = NewMessagesMark(itemID: "msg_a-tool-x1", lastItemID: "msg_a-tool-x2", generation: 2)
    }
    await store.send(toolTyped("x2")) { $0.items[4] = row("x2", input: "x") }

    // New tools under the reader's own tool group: no row of their own.
    var folding = SessionFeature.State(server: server, session: session("ses_away"), cachedItems: [user("u1"), tool("t1")])
    folding.noteOpening(seen: ["u1", "t1"])
    let foldStore = TestStore(initialState: folding) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    await foldStore.send(toolStarted("x1")) {
      self.applyLive(&$0, key: "ses_away", turn: "u1", message: "msg_a", baseline: "msg_a-tool-x1")
      $0.items.append(row("x1"))
      $0.newMessagesFolded = NewMessagesFold(itemID: "msg_a-tool-x1", lastItemID: "msg_a-tool-x1", count: 3)
    }
    await foldStore.send(toolTyped("x1")) { $0.items[2] = row("x1", input: "x") }
  }

  /// A question waiting in the dock isn't in the transcript, so arriving
  /// away it marks nothing; answered elsewhere it joins as a row of its own,
  /// and that row is new, though no row was added.
  @Test func aQuestionAnsweredWhileAwayIsMarkedOnceItJoinsTheTranscript() async {
    func question(_ status: OpenCodeToolCall.Status) -> OpenCodeTranscriptItem {
      .tool(id: "msg_a-tool-q1", call: OpenCodeToolCall(
        callID: "q1", messageID: "msg_a", name: "question", status: status,
        input: .object(["questions": .array([.object(["question": .string("Continue?")])])]),
        output: [], error: nil, metadata: [:]
      ))
    }
    var state = SessionFeature.State(server: server, session: session("ses_away"), cachedItems: [user("u1"), tool("t1"), question(.running)])
    state.noteOpening(seen: ["u1", "t1"])
    #expect(state.newMessages == nil)
    #expect(state.newMessagesFolded == NewMessagesFold(itemID: "msg_a-tool-q1", lastItemID: "msg_a-tool-q1", count: 3))
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
    }
    await store.send(.contentBatch(sessionID: "ses_away", events: [.reasoningDelta(messageID: "msg_a", ordinal: 0)])) {
      $0.isExternallyActive = true; $0.streamIsHealthy = true; $0.streamSupportsProjection = true
      $0.workingRun = WorkingRun(counter: 1, startID: 1, key: "ses_away", sawStart: true, startTurn: "u1", baseline: "msg_a-tool-q1")
    }
    await store.send(.contentBatch(sessionID: "ses_away", events: [.toolSucceeded(messageID: "msg_a", toolID: "q1", output: [], metadata: [:])])) {
      $0.projectedMessageIDs = ["msg_a"]; $0.lastProjectedMessageID = "msg_a"; $0.items[2] = question(.completed)
      $0.newMessagesFolded = nil; $0.newMessagesGeneration = 1
      $0.newMessages = NewMessagesMark(itemID: "msg_a-tool-q1", lastItemID: "msg_a-tool-q1", generation: 1)
    }
    await store.receive(\.refreshRequested) { $0.nextRefreshID = 1; $0.refresh = .init(id: 1, reason: .settlement(messageID: "msg_a")) }
    await store.skipInFlightEffects()
  }

#if DEBUG
  /// Away through a long turn, a delta reads none of the transcript again:
  /// a row joining the marked span rebuilds no turn, a delta that adds no
  /// row rebuilds nothing even when the rows fold into a group, and the
  /// stream never re-checks the span for the reader's own message.
  @Test func streamingWhileAwayReadsNoTurnPerDelta() async {
    let turn = [user("u1")] + (0..<300).map { tool("t\($0)") }
    let marked = NewMessagesMark.Tally()
    var state = SessionFeature.State(server: server, session: session("ses_away"), cachedItems: turn + [reply("a1")])
    state.noteOpening(seen: Set(state.items.map(\.id)))
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await NewMessagesMark.$tally.withValue(marked) {
      await store.send(toolStarted("x0"))
      let placed = marked.count
      #expect(placed == turn.count + 2, "placing the mark builds its turn once")
      for index in 1..<50 {
        await store.send(toolStarted("x\(index)"))
        await store.send(toolTyped("x\(index)"))
      }
      #expect(marked.count == placed, "rows under the mark read nothing")
    }
    #expect(store.state.newMessages?.itemID == "msg_a-tool-x0")
    #expect(store.state.newMessages?.lastItemID == "msg_a-tool-x49")

    let folded = NewMessagesMark.Tally()
    var folding = SessionFeature.State(server: server, session: session("ses_away"), cachedItems: turn)
    folding.noteOpening(seen: Set(folding.items.map(\.id)))
    let foldStore = TestStore(initialState: folding) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
    }
    foldStore.exhaustivity = .off(showSkippedAssertions: false)
    await NewMessagesMark.$tally.withValue(folded) {
      await foldStore.send(toolStarted("x0"))
      let found = folded.count
      #expect(found == turn.count + 1)
      for _ in 0..<50 { await foldStore.send(toolTyped("x0")) }
      #expect(folded.count == found, "a delta that adds no row rebuilds nothing")
    }
    #expect(foldStore.state.newMessages == nil)
  }
#endif

  private func applyLive(_ state: inout SessionFeature.State, key: String = "ses_live", turn: String = "m1", message: String = "msg_live", baseline: String? = nil) {
    state.isExternallyActive = true
    state.workingRun = WorkingRun(counter: 1, startID: 1, key: key, sawStart: true, startTurn: turn, baseline: baseline ?? liveID)
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    state.projectedMessageIDs = [message]
    state.lastProjectedMessageID = message
  }

  /// Fix 1: An inactive foreground scene (`!isSceneActive`) does not absorb streamed rows as seen.
  @Test func inactiveSceneDoesNotAbsorbStreamedRowsAsSeen() async {
    let m1 = user("m1"), m2 = reply("m2"), live = liveRow
    do {
      let store = TestStore(initialState: watching([m1, m2])) { SessionFeature() } withDependencies: { stub(&$0) { [m1, m2, live] } }
      await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
      await store.send(liveDelta) {
        self.applyLive(&$0)
        $0.liveText = [self.liveID: "Streaming reply"]
        $0.items.append(live)
        $0.newMessagesBaseline = ["m1", "m2"]
        $0.newMessagesGeneration = 1
        $0.newMessages = NewMessagesMark(itemID: self.liveID, lastItemID: self.liveID, generation: 1)
      }
      await store.send(.sceneActiveChanged(true)) { $0.isSceneActive = true }
      await store.send(pageRead([m1, m2, live])) {
        $0.refresh = nil; $0.initialTranscriptIsFresh = true; $0.newMessagesBaseline = nil
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_live", items: [m1, m2, live]))
    }
  }

  /// The reader's own message, spoken on a call or sent from another
  /// client, reads what's above it: the divider goes, as after a send here.
  @Test func voicePromptAdmittedClearsNewMessagesDivider() async {
    var state = watching([user("m1"), reply("m2"), reply("m3")])
    state.refresh = nil
    state.newMessages = NewMessagesMark(itemID: "m3", lastItemID: "m3", generation: 1)
    let store = resumeStore(state: state) { [] }
    await store.send(.voicePromptAdmitted(sessionID: "ses_live"))
    #expect(store.state.newMessages == nil)

    var remote = watching([user("m1"), reply("m2"), reply("m3")])
    remote.newMessages = NewMessagesMark(itemID: "m3", lastItemID: "m3", generation: 1)
    let remoteStore = resumeStore(state: remote) { [] }
    await remoteStore.send(pageRead([user("m1"), reply("m2"), reply("m3"), user("m4")]))
    #expect(remoteStore.state.newMessages == nil, "their prompt from the desktop")
  }

  /// A subagent pushed over the parent covers its transcript: what arrives
  /// in the parent meanwhile is new when the reader pops back.
  @Test func coveredBySubagentOrBrowserMarksLeavingAndRestoresDividerOnPop() async throws {
    let root = session("ses_live"), child = OpenCodeSession(id: "child", title: "child", projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), parentID: "ses_live")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: root, cachedItems: [user("m1")])
    home.sessionDetail?.familySessions = [root, child]
    home.sessionDetail?.familyTranscriptCache[child.id] = [user("c1")]
    home.sessionDetail?.isVisible = true
    home.sessionDetail?.hasRenderedFirstContentFrame = true
    // Its open read settled: in front of the reader, nothing's pending.
    home.sessionDetail?.newMessagesBaseline = nil
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      stub(&$0) { [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.subagentTapped("child"))))
    await store.receive(\.sessionDetail.presented.delegate.openSubagent)
    #expect(store.state.subagentStack.count == 1)
    #expect(store.state.sessionDetail?.newMessagesBaseline == ["m1"], "covered is away")
    await store.send(.sessionDetail(.presented(liveDelta)))
    #expect(store.state.sessionDetail?.newMessages?.itemID == liveID)
    await store.send(.subagentsPopped(toDepth: 0))
    #expect(store.state.subagentStack.isEmpty)
    #expect(store.state.sessionDetail?.newMessages?.itemID == liveID, "back in front of what arrived")
    #expect(store.state.sessionDetail?.newMessagesBaseline == nil)
    await store.skipInFlightEffects()
  }

  /// Switching in place to another session of the family compares with
  /// what the reader saw there last.
  @Test func pickingAFamilySessionMarksWhatArrivedSinceItWasSeen() async throws {
    let root = session("ses_live"), child = OpenCodeSession(id: "child", title: "child", projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), parentID: "ses_live")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    var seenChild = SessionFeature.State(server: server, session: child, cachedItems: [user("c1"), reply("c2")])
    seenChild.familySessions = [root, child]
    home.sessionSnapshots[child.id] = .init(seenChild)
    home.sessionSnapshotOrder = [child.id]
    home.sessionDetail = home.makeDetail(for: root, cachedItems: [user("m1")])
    home.sessionDetail?.familySessions = [root, child]
    home.sessionDetail?.familyTranscriptCache[child.id] = [user("c1"), reply("c2"), reply("c3")]
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      stub(&$0) { [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.familyPicked("child"))))
    #expect(store.state.sessionDetail?.session?.id == "child")
    #expect(store.state.sessionDetail?.newMessages?.itemID == "c3")
    await store.skipInFlightEffects()
  }

  /// First open this run: the copy it would have opened with is what's
  /// compared, even when a background read replaced it before the tap.
  @Test func aReadBeforeTheFirstTapStillMarksWhatItBrought() async {
    let open = session("open"), other = session("other")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: []))
    state.transcriptCache = [other.id: [user("o1")]]
    state.sessionDetail = state.makeDetail(for: open, cachedItems: [user("m1")])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      stub(&$0) { [.userText(id: "o1", text: "o1"), .assistantMarkdown(id: "o2", blocks: OpenCodeMarkdownBlock.blocks(from: "o2"))] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.drawerRowPressed(other.id))
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.transcriptCache[other.id]?.map(\.id) == ["o1", "o2"])
    await store.send(.sessionTapped(other.id))
    #expect(store.state.sessionDetail?.session?.id == other.id)
    #expect(store.state.sessionDetail?.newMessages?.itemID == "o2")
    await store.skipInFlightEffects()
  }

  /// A Catch Up card kept unread leaves what it showed new: opened later,
  /// the session marks it again.
  @Test func catchUpKeepUnreadPreservesUnseenBaselineForLaterOpen() async {
    func unread(_ id: String, updated: TimeInterval, idle: Int64 = 2_000) -> OpenCodeSession {
      .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: idle, viewedMilliseconds: 1_000)
    }
    let newer = unread("newer", updated: 20), older = unread("older", updated: 10), read = unread("read", updated: 40, idle: 1_000)
    let state = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [older, read, newer], activeSessionIDs: []))
      home.sessionSnapshots[newer.id] = .init(SessionFeature.State(server: server, session: newer, cachedItems: [user("n1")]))
      home.sessionSnapshotOrder = [newer.id]
      home.transcriptCache = [newer.id: [user("n1")], older.id: []]
      home.sessionDetail = home.makeDetail(for: read, cachedItems: [])
      return home
    }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      stub(&$0) { [.userText(id: "n1", text: "n1"), .assistantMarkdown(id: "n2", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply n2"))] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.catchUpTapped)
    #expect(store.state.sessionDetail?.session?.id == newer.id)
    #expect(store.state.sessionDetail?.newMessagesBaseline == ["n1"])
    // The card in front of the reader reads what arrived.
    await store.send(.sessionDetail(.presented(.visibilityChanged(true))))
    await store.send(.sessionDetail(.presented(.refreshRequested(.open))))
    await store.receive(\.sessionDetail.presented.refreshResponse, timeout: .seconds(1))
    #expect(store.state.sessionDetail?.newMessages?.itemID == "n2")
    await store.send(.catchUpCardDismissed(sessionID: newer.id, .keepUnread))
    #expect(store.state.sessionDetail?.session?.id == older.id)
    #expect(store.state.sessionSnapshots[newer.id]?.seenItemIDs == ["n1"])
    await store.skipInFlightEffects()
    await store.send(.sessionTapped(newer.id))
    #expect(store.state.sessionDetail?.newMessages?.itemID == "n2")
    await store.skipInFlightEffects()
  }

  /// The next Catch Up card previews marked as it will open, so it doesn't
  /// jump to a divider once it's promoted.
  @Test func catchUpPreviewMarksWhatArrivedLikeTheOpenCard() {
    let next = session("next"), copy = session("copy")
    let previews = CatchUpPreviewStores()
    let (marked, unopened, opened) = withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [next, copy], activeSessionIDs: []))
      home.sessionSnapshots[next.id] = .init(SessionFeature.State(server: server, session: next, cachedItems: [user("n1")]))
      home.transcriptCache = [next.id: [user("n1"), reply("n2")], copy.id: [user("c1"), reply("c2")]]
      home.unopenedSeen[copy.id] = ["c1"]
      let marked = previews.store(for: next, in: home).newMessages?.itemID
      let unopened = previews.store(for: copy, in: home).newMessages?.itemID
      let opened = home.makeDetail(for: next, cachedItems: home.transcriptCache[next.id]).newMessages?.itemID
      return (marked, unopened, opened)
    }
    #expect(opened == "n2")
    #expect(marked == opened)
    #expect(unopened == "c2")
  }

  @Test func olderRowsPagedInAboveWhatWasSeenArentNew() {
    let items = [user("old1"), reply("old2"), user("m1"), reply("m2"), reply("m3")]
    #expect(NewMessagesMark.firstUnseen(in: items, seen: ["m1", "m2"]) == "m3")
    #expect(NewMessagesMark.firstUnseen(in: Array(items.prefix(4)), seen: ["m1", "m2"]) == nil)
  }

  /// A group or joined reply the reader already had stays above the divider,
  /// and Messages' time stays with the message it dates.
  @Test func placementSkipsRowsTheReaderHadAndKeepsATimeWithItsMessage() {
    let t1 = OpenCodeTranscriptItem.notice(id: "t1", text: "Shell finished")
    let t2 = OpenCodeTranscriptItem.notice(id: "t2", text: "Shell finished")
    let items = [user("m1"), t1, t2, reply("m3")]
    let entries = [TranscriptEntry.userGroup(id: "m1", items: [user("m1")], startsTurn: true), .toolGroup(id: "t1", tools: [t1, t2]), .single(reply("m3"))]
    #expect(NewMessagesPlacement.resolve(NewMessagesMark(itemID: "t2", generation: 1), items: items, entries: entries)?.entryID == "m3")
    let stamp = TranscriptEntry.single(.info(id: TranscriptTimeStamps.prefix + "m4", text: "9:41"))
    let dated = [TranscriptEntry.single(reply("m3")), stamp, .userGroup(id: "m4", items: [user("m4")], startsTurn: true)]
    #expect(NewMessagesPlacement.resolve(NewMessagesMark(itemID: "m4", generation: 1), items: [reply("m3"), user("m4")], entries: dated)?.entryID == stamp.id)
  }

  /// Back while a message's read started in the background is still out:
  /// the return's page read follows it, and a failed one forgets the baseline.
  @Test func theReturnAlwaysReadsThePage() async {
    var state = SessionFeature.State(server: server, session: session("ses_settle"), cachedItems: [user("m1")])
    state.hasRenderedFirstContentFrame = true; state.newMessagesBaseline = ["m1"]; state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: .settlement(messageID: "m2"))
    let store = resumeStore(state: state) { [.userText(id: "m1", text: "m1")] }
    await store.send(.visibilityChanged(true))
    await store.receive(\.refreshRequested)
    #expect(store.state.refresh?.followup == .resume)
    await store.send(.refreshResponse(sessionID: "ses_settle", requestID: 1, .failure(OpenCodeClientError(message: "offline"))))
    #expect(store.state.newMessagesBaseline == ["m1"], "the page read still follows")
  }

  @Test func aFailedReadAfterTheReturnForgetsTheBaseline() async {
    var state = SessionFeature.State(server: server, session: session("ses_fail"), cachedItems: [user("m1")])
    state.isVisible = true; state.newMessagesBaseline = ["m1"]; state.refresh = .init(id: 1, reason: .resume)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(sessionID: "ses_fail", requestID: 1, .failure(OpenCodeClientError(message: "offline"))))
    #expect(store.state.newMessagesBaseline == nil)
  }

  @Test func aGlanceAtControlCenterIsntLeaving() async {
    var state = SessionFeature.State(server: server, session: session("ses_glance"), cachedItems: [user("m1")])
    state.hasRenderedFirstContentFrame = true; state.isVisible = true
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sceneActiveChanged(false))
    await store.send(.visibilityChanged(false))
    #expect(store.state.newMessagesBaseline == nil)
    await store.send(.sceneEnteredBackground)
    #expect(store.state.newMessagesBaseline == ["m1"])
  }

  @Test func sendingClearsTheDivider() async {
    var state = SessionFeature.State(server: server, session: session("ses_send"), cachedItems: [user("m1"), reply("m2"), reply("m3")])
    state.newMessages = NewMessagesMark(itemID: "m3", generation: 1)
    state.newMessagesBaseline = ["m1", "m2"]; state.draft = "Thanks"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in let (stream, _) = AsyncStream<Void>.makeStream(); for await _ in stream {} }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    #expect(store.state.newMessages == nil && store.state.newMessagesBaseline == nil)
    await store.skipInFlightEffects()
  }

  @Test func passingTheDividerClearsOnlyItsOwnMark() async {
    var state = SessionFeature.State(server: server, session: session("ses_pass"), cachedItems: [user("m1")])
    state.newMessages = NewMessagesMark(itemID: "m1", generation: 2)
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.newMessagesPassed(generation: 1))
    await store.send(.newMessagesPassed(generation: 2)) { $0.newMessages = nil }
  }

  @Test func openingFromAFresherCopyPlacesTheDividerInTheFirstFrame() {
    let seen = (0..<4).map { "m\($0)" }, items = [user("m0")] + (1..<30).map { reply("m\($0)") }
    var detail = SessionFeature.State(server: server, session: session("ses_open"), cachedItems: items)
    detail.noteOpening(seen: Set(seen))
    #expect(detail.newMessages?.itemID == "m4" && detail.visibleItems.contains { $0.id == "m4" } && detail.visibleItems.first?.id == "m1")
    var fresh = SessionFeature.State(server: server, session: session("ses_fresh"), cachedItems: items)
    fresh.noteOpening(seen: nil)
    #expect(fresh.newMessages == nil)
  }

  @Test func switchingBackMarksWhatArrivedSince() {
    let first = session("first"), second = session("second")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: first, cachedItems: [user("m1"), reply("m2")])
    home.sessionDetail = home.makeDetail(for: second, cachedItems: [user("s1")])
    let back = home.makeDetail(for: first, cachedItems: [user("m1"), reply("m2"), reply("m3")])
    #expect(back.newMessages?.itemID == "m3")
  }

  @Test func revealsBrowseFromTheDividerOrFollowAtTheEnd() {
    var behavior = TranscriptScrollBehavior()
    #expect(behavior.handle(.revealBegan).isEmpty && behavior.mode == .browsing)
    #expect(behavior.handle(.revealEnded(atEnd: false)) == [.showJumpButton(true)] && behavior.showsJumpButton)
    _ = behavior.handle(.revealBegan)
    #expect(behavior.handle(.revealEnded(atEnd: true)) == [.showJumpButton(false)] && behavior.mode == .following)
  }

  @Test func landingAtTheDividerDoesntPageInHistory() {
    var behavior = TranscriptScrollBehavior()
    let top = TranscriptScrollBehavior.Viewport(offsetY: 0, contentHeight: 3000, visibleHeight: 700, trailingSpace: 0, canRequestEarlierHistory: true)
    _ = behavior.handle(.revealBegan); _ = behavior.handle(.revealEnded(atEnd: false))
    #expect(!behavior.handle(.layoutChanged(top)).contains(.requestEarlierHistory))
    _ = behavior.handle(.dragBegan(top))
    #expect(behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
  }

  @Test func theDrawerReadsLikelySessionsBeforeATap() async {
    let open = session("open"), other = session("other")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: []))
    state.transcriptCache = [other.id: [user("o1")]]; state.sessionDetail = state.makeDetail(for: open, cachedItems: [user("m1")])
    let reads = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100); $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }; return [.userText(id: "o1", text: "o1"), .userText(id: "o2", text: "o2")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDrawerArrived(isOpen: true))
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(reads.value == ["other"] && store.state.transcriptCache[other.id]?.map(\.id) == ["o1", "o2"])
    await store.send(.drawerRowPressed(other.id))
    await store.send(.drawerRowPressed(open.id))
    #expect(reads.value == ["other"])
    await store.skipInFlightEffects()
  }

  @Test func leavingTheAppHoldsTheStreamUntilTheReturn() async {
    let held = LockIsolated<[Double]>([])
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.backgroundTime.hold = { _, seconds in held.withValue { $0.append(seconds) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sceneEnteredBackground)
    await store.finish(timeout: .seconds(1))
    #expect(held.value == [HomeFeature.liveUpdatesAfterLeaving])
  }

  private func timedID(_ milliseconds: Int64, counter: UInt64 = 1) -> String {
    let value = (UInt64(bitPattern: milliseconds) &* 0x1000 &+ counter) & 0xFFFF_FFFF_FFFF
    return "msg_" + String(format: "%012llx", value) + "NewMessagesFix"
  }
  private func timedSession(_ id: String, updated: TimeInterval = 20, idle: Int64 = 2_000, viewed: Int64 = 1_000) -> OpenCodeSession {
    .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: idle, viewedMilliseconds: viewed)
  }
  private func select(_ id: String, cached: [OpenCodeTranscriptItem], in state: inout HomeFeature.State) {
    let session = state.sessions.first { $0.id == id }!
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = session.id }
    state.markReadLocally(session)
    state.sessionDetail = state.makeDetail(for: session, cachedItems: cached)
  }

  /// Truth table #1 & #3: First open of an unread session seeds the unseen boundary from `viewedMilliseconds`.
  @Test func firstOpenOfUnreadSessionSeedsBaselineFromViewedMilliseconds() async {
    let u1 = user(timedID(900)), a1 = reply(timedID(1_000)), ag2 = agent(timedID(1_500)), a2 = reply(timedID(2_000))
    let items = [u1, a1, ag2, a2], current = timedSession("ses_open", updated: 30, idle: 1_000), unread = timedSession("ses_unread")
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [current, unread], activeSessionIDs: []))
      home.markReadLocally(unread)
      let detailStore = TestStore(initialState: home.makeDetail(for: unread, externalTranscript: true)) { SessionFeature() } withDependencies: { stub(&$0) { items } }
      await detailStore.send(.transcriptResponse(sessionID: unread.id, .success(items), pageCursor: nil)) {
        $0.initialTranscriptRequestIsExternal = false; $0.initialTranscriptIsFresh = true; $0.isLoading = false
        $0.items = items; $0.newMessagesGeneration = 1
        $0.newMessages = NewMessagesMark(itemID: ag2.id, lastItemID: a2.id, generation: 1)
      }
      await detailStore.receive(.acceptedTranscriptUpdated(sessionID: unread.id, items: items))
      await detailStore.send(.visibilityChanged(true)) {
        $0.isVisible = true; $0.newMessagesBaseline = nil; $0.newMessagesBaselineTimestamp = nil; $0.newMessagesUnread = false
      }
    }
  }

  /// Truth table #2: Cold launch with a session open on screen marks replies that arrived while terminated.
  @Test func coldLaunchMarksRepliesThatArrivedWhileTerminated() async {
    let u1 = user(timedID(900)), a1 = reply(timedID(1_000)), a2 = reply(timedID(2_000)), remembered = timedSession("ses_cold")
    do {
      @Shared(.lastViewedSessionIDs) var lastViewed
      $lastViewed.withLock { $0[server.persistenceID] = remembered.id }
      @Shared(.sessionSeenWatermarks) var seenBySession
      $seenBySession.withLock { $0.set(SessionSeenWatermark(itemID: a1.id, viewedMilliseconds: 1_000), for: "\(server.persistenceID)|\(remembered.id)") }
      let coldState = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [remembered], activeSessionIDs: []))
      var detail = try! #require(coldState.sessionDetail)
      detail.isVisible = true; detail.hasRenderedFirstContentFrame = true; detail.nextRefreshID = 1; detail.refresh = .init(id: 1, reason: .open)
      let store = TestStore(initialState: detail) { SessionFeature() } withDependencies: { stub(&$0) { [u1, a1, a2] } }
      await store.send(.refreshResponse(sessionID: remembered.id, requestID: 1, .success(.init(observed: remembered, items: [u1, a1, a2], scope: .page)))) {
        $0.refresh = nil; $0.isLoading = false; $0.initialTranscriptIsFresh = true; $0.items = [u1, a1, a2]
        $0.newMessagesBaseline = nil; $0.newMessagesBaselineTimestamp = nil; $0.newMessagesUnread = false
        $0.newMessagesGeneration = 1; $0.newMessages = NewMessagesMark(itemID: a2.id, lastItemID: a2.id, generation: 1); $0.session = remembered
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: remembered.id, items: [u1, a1, a2]))
      await store.receive(.viewAcknowledged(sessionID: remembered.id, idle: 2_000)) {
        $0.viewedIdle[remembered.id] = 2_000; $0.session?.viewedMilliseconds = 2_000
      }
    }
  }

  /// Truth table #4: Backgrounding freezes the watermark so background streaming is marked New on return.
  @Test func backgroundingFreezesWatermarkForForegroundReturn() async {
    let m1 = user("m1"), m2 = reply("m2"), live = liveRow
    do {
      let store = TestStore(initialState: watching([m1, m2])) { SessionFeature() } withDependencies: {
        stub(&$0) { [m1, m2, live] }
        // The return restarts the pending-work poll; its request read stays out.
        $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
          try? await Task.sleep(for: .seconds(3600))
          throw OpenCodeClientError(message: "Held")
        }
      }
      await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
      await store.send(.sceneEnteredBackground) { $0.isBackgrounded = true; $0.newMessagesBaseline = ["m1", "m2"] }
      await store.send(liveDelta) {
        self.applyLive(&$0)
        $0.liveText = [self.liveID: "Streaming reply"]
        $0.items.append(live); $0.newMessagesGeneration = 1
        $0.newMessages = NewMessagesMark(itemID: self.liveID, lastItemID: self.liveID, generation: 1)
      }
      await store.send(.sceneActiveChanged(true)) { $0.isSceneActive = true; $0.isBackgrounded = false; $0.pendingWorkPollSeconds = 12 }
      await store.receive(\.pendingInputsResponse)
      await store.send(pageRead([m1, m2, live])) {
        $0.refresh = nil; $0.initialTranscriptIsFresh = true; $0.newMessagesBaseline = nil
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_live", items: [m1, m2, live]))
      await store.skipInFlightEffects(strict: false)
    }
  }

  /// Truth table #8, #9, #10, #11: Desktop `session.viewed`, Mark as Read, and Mark as Unread align with the divider.
  @Test func readAndUnreadActionsAlignWithNewMessagesDivider() async {
    let current = timedSession("ses_current", updated: 30, idle: 1_000), target = timedSession("ses_target")
    let items = [user("u1"), reply("a1"), user("u2"), reply("a2")]
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [current, target], activeSessionIDs: []))
      home.transcriptCache = [current.id: [user("c1")], target.id: items]
      home.unopenedSeen[target.id] = ["u1", "a1"]
      home.sessionDetail = home.makeDetail(for: current, cachedItems: [user("c1")])
      let store = TestStore(initialState: home) { HomeFeature() } withDependencies: { stub(&$0) { items } }
      await store.send(.serverEvent(.sessionViewChanged(sessionID: target.id, idle: 2_000))) {
        $0.sessions[1].viewedMilliseconds = 2_000; $0.clearUnseenBaseline(for: target.id)
      }
      await store.send(.sessionTapped(target.id)) { self.select(target.id, cached: items, in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: target.id, idle: 2_000))
      #expect(store.state.sessionDetail?.newMessages == nil)
      await store.send(.sessionTapped(current.id)) { self.select(current.id, cached: [self.user("c1")], in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: current.id, idle: 1_000))
      await store.send(.markUnread(target.id)) { $0.markUnreadLocally($0.sessions[1]) }
      await store.send(.sessionTapped(target.id)) { self.select(target.id, cached: items, in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: target.id, idle: 2_000))
      #expect(store.state.sessionDetail?.newMessages == NewMessagesMark(itemID: "a2", lastItemID: "a2", generation: 1))
      await store.send(.sessionTapped(current.id)) { self.select(current.id, cached: [self.user("c1")], in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: current.id, idle: 1_000))
      await store.send(.markUnread(target.id)) { $0.markUnreadLocally($0.sessions[1]) }
      await store.send(.markRead(target.id)) { $0.markReadLocally($0.sessions[1]); $0.clearUnseenBaseline(for: target.id) }
      await store.receive(.viewAcknowledged(sessionID: target.id, idle: 2_000))
      await store.send(.sessionTapped(target.id)) { self.select(target.id, cached: items, in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: target.id, idle: 2_000))
      #expect(store.state.sessionDetail?.newMessages == nil)
    }
  }

  /// Truth table #12: Catch Up Keep Unread preserves the divider even when the transcript first loaded inside Catch Up.
  @Test func catchUpKeepUnreadWithoutPriorCacheStillMarksDividerOnLaterOpen() async {
    let older = timedSession("ses_older", updated: 10), read = timedSession("ses_read", updated: 30, idle: 1_000), unread = timedSession("ses_catch", updated: 20)
    let items = [user(timedID(900)), reply(timedID(1_000)), user(timedID(1_500)), reply(timedID(2_000))]
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [older, read, unread], activeSessionIDs: []))
      home.transcriptCache = [read.id: [user(timedID(900))], unread.id: [], older.id: []]
      home.sessionDetail = home.makeDetail(for: read, cachedItems: [user(timedID(900))])
      let store = TestStore(initialState: home) { HomeFeature() } withDependencies: { stub(&$0) { items } }
      await store.send(.catchUp(.tapped)) {
        $0.isDrawerOpen = false
        $0.catchUp = HomeFeature.CatchUp(queue: [unread.id, older.id], returnSessionID: read.id)
        $0.openCatchUpCard()
      }
      await store.send(.sessionDetail(.presented(.transcriptResponse(sessionID: unread.id, .success(items), pageCursor: nil)))) {
        $0.sessionDetail?.isLoading = false; $0.sessionDetail?.items = items; $0.sessionDetail?.newMessagesGeneration = 1
        $0.sessionDetail?.newMessages = NewMessagesMark(itemID: items[3].id, lastItemID: items[3].id, generation: 1)
        $0.publishTranscript(sessionID: unread.id, items: items); $0.persistTranscriptCache(including: unread.id); $0.transcriptCache[unread.id] = []
      }
      await store.receive(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: unread.id, items: items)))) {
        $0.publishTranscript(sessionID: unread.id, items: items)
      }
      await store.send(.catchUp(.cardDismissed(sessionID: unread.id, .keepUnread))) {
        $0.catchUp?.dismissFront(session: unread, disposition: .keepUnread, neededAttention: false)
        $0.openCatchUpCard(); $0.sessionSnapshots[unread.id]?.seenItemIDs = []
      }
      await store.send(.sessionTapped(unread.id)) { $0.leaveCatchUp(); self.select(unread.id, cached: items, in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: unread.id, idle: 2_000))
      #expect(store.state.sessionDetail?.newMessages == NewMessagesMark(itemID: items[3].id, lastItemID: items[3].id, generation: 1))
    }
  }

  /// Truth table #15: When >80 unseen items overflow the tail window, paging in earlier history recomputes the mark.
  @Test func earlierHistoryResponseRecomputesMarkWhenSeenBoundaryPagesIn() async {
    let seenItems = [user("m1"), reply("m2")], earlyUnseen = [reply("early1"), reply("early2")]
    let tailWindow = (0..<80).map { reply("r\($0)") }, olderPage = seenItems + earlyUnseen + [reply("r0")], merged = seenItems + earlyUnseen + tailWindow
    do {
      var state = SessionFeature.State(server: server, session: session("ses_overflow"), cachedItems: tailWindow)
      state.isVisible = true; state.hasRenderedFirstContentFrame = true; state.initialTranscriptIsFresh = true
      state.earlierHistory = .paging(cursor: "cursor_1"); state.earlierHistoryInsertionID = "r0"
      state.newMessagesBaseline = ["m1", "m2"]; state.updateNewMessagesMark(settles: true)
      #expect(state.newMessages == NewMessagesMark(itemID: "r0", lastItemID: "r79", generation: 1))
      let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { $0.openCodeClient.historyPage = { _, _, _ in .init(items: olderPage, next: nil) } }
      await store.send(.showEarlierTapped) {
        $0.visibleLimit += 40; $0.earlierHistory = .loading(cursor: "cursor_1", reachedLoadedItems: true)
      }
      await store.receive(.earlierHistoryResponse(sessionID: "ses_overflow", generation: 0, cursor: "cursor_1", .success(.init(items: olderPage, next: nil)))) {
        $0.items = merged; $0.earlierHistoryInsertionID = "m1"; $0.earlierHistory = .exhausted
        $0.newMessagesGeneration = 2; $0.newMessages = NewMessagesMark(itemID: "early1", lastItemID: "r79", generation: 2); $0.newMessagesEarlierBaseline = nil
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_overflow", items: merged))
    }
  }

  /// Fix 2: Desktop `session.viewed` clears a stale New divider on the open session even when opening already set `locallyViewedMilliseconds = idle`, while `OpenCodeClient` consumes only iOS's own `POST /view` echo.
  @Test func desktopSessionViewedClearsDividerOnOpenSession() async {
    let open = timedSession("ses_open", updated: 20, idle: 2_000, viewed: 1_000), items = [user("u1"), reply("a1"), user("u2"), reply("a2")]
    let receipts = SelfViewReceipts()
    receipts.answered(receipts.begin(serverID: server.persistenceID, sessionID: open.id, idle: 2_000))
    #expect(receipts.consumeEcho(serverID: server.persistenceID, sessionID: open.id, idle: 2_000))
    #expect(!receipts.consumeEcho(serverID: server.persistenceID, sessionID: open.id, idle: 2_000))
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open], activeSessionIDs: []))
      home.transcriptCache = [open.id: items]; home.markReadLocally(open)
      var detail = home.makeDetail(for: open, cachedItems: items)
      detail.newMessagesBaseline = nil; detail.newMessagesBaselineTimestamp = nil; detail.newMessagesUnread = false
      detail.newMessagesGeneration = 1; detail.newMessages = NewMessagesMark(itemID: "a2", lastItemID: "a2", generation: 1)
      home.sessionDetail = detail
      let store = TestStore(initialState: home) { HomeFeature() } withDependencies: { stub(&$0) { items } }
      await store.send(.serverEvent(.sessionViewChanged(sessionID: open.id, idle: 2_000))) { $0.clearUnseenBaseline(for: open.id) }
      #expect(store.state.sessionDetail?.newMessages == nil)
    }
  }

  /// Fix 3: On relaunch, a newer server `viewedMilliseconds` overrides an older persisted local watermark.
  @Test func newerServerViewedWatermarkOverridesStalePersistedWatermarkOnRelaunch() async {
    let u1 = user(timedID(900)), a1 = reply(timedID(1_000)), a2 = reply(timedID(2_000)), a3 = reply(timedID(3_000))
    let fullyReadOnDesktop = timedSession("ses_desktop_read", updated: 20, idle: 2_000, viewed: 2_000)
    let partiallyReadOnDesktop = timedSession("ses_desktop_partial", updated: 30, idle: 3_000, viewed: 2_000)
    do {
      @Shared(.lastViewedSessionIDs) var lastViewed
      $lastViewed.withLock { $0[server.persistenceID] = fullyReadOnDesktop.id }
      @Shared(.sessionSeenWatermarks) var watermarks
      $watermarks.withLock {
        $0.set(SessionSeenWatermark(itemID: a1.id, viewedMilliseconds: 1_000), for: "\(server.persistenceID)|\(fullyReadOnDesktop.id)")
        $0.set(SessionSeenWatermark(itemID: a1.id, viewedMilliseconds: 1_000), for: "\(server.persistenceID)|\(partiallyReadOnDesktop.id)")
      }
      var coldState = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [fullyReadOnDesktop, partiallyReadOnDesktop], activeSessionIDs: []))
      var detail = try! #require(coldState.sessionDetail)
      detail.isVisible = true; detail.hasRenderedFirstContentFrame = true; detail.nextRefreshID = 1; detail.refresh = .init(id: 1, reason: .open)
      let store = TestStore(initialState: detail) { SessionFeature() } withDependencies: { stub(&$0) { [u1, a1, a2] } }
      await store.send(.refreshResponse(sessionID: fullyReadOnDesktop.id, requestID: 1, .success(.init(observed: fullyReadOnDesktop, items: [u1, a1, a2], scope: .page)))) {
        $0.refresh = nil; $0.isLoading = false; $0.initialTranscriptIsFresh = true; $0.items = [u1, a1, a2]; $0.session = fullyReadOnDesktop
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: fullyReadOnDesktop.id, items: [u1, a1, a2]))
      #expect(store.state.newMessages == nil)
      coldState.markReadLocally(partiallyReadOnDesktop)
      let partialDetail = coldState.makeDetail(for: partiallyReadOnDesktop, cachedItems: [u1, a1, a2, a3])
      #expect(partialDetail.newMessages == NewMessagesMark(itemID: a3.id, lastItemID: a3.id, generation: 1))
    }
  }

  /// Fix 4: Switching away or leaving while an unread `newMessages` divider is up preserves the unread boundary across switches and cold relaunches.
  @Test func leavingOrSwitchingAwayWithUnreadDividerKeepsUnreadBoundary() async {
    let first = timedSession("ses_first", updated: 20, idle: 2_000, viewed: 1_000), second = timedSession("ses_second", updated: 30, idle: 1_000, viewed: 1_000)
    let items = [user("u1"), reply("a1"), reply("a2")]
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
      home.transcriptCache = [first.id: items, second.id: [user("s1")]]; home.markReadLocally(first)
      var detail = home.makeDetail(for: first, cachedItems: items)
      detail.isVisible = true; detail.hasRenderedFirstContentFrame = true; detail.newMessagesBaseline = ["u1", "a1"]
      detail.updateNewMessagesMark(settles: true)
      #expect(detail.newMessagesBaseline == nil && detail.newMessages == NewMessagesMark(itemID: "a2", lastItemID: "a2", generation: 2))
      home.sessionDetail = detail
      let store = TestStore(initialState: home) { HomeFeature() } withDependencies: { stub(&$0) { items } }
      await store.send(.sessionTapped(second.id)) { self.select(second.id, cached: [self.user("s1")], in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: second.id, idle: 1_000))
      #expect(store.state.sessionSnapshots[first.id]?.seenItemIDs == ["u1", "a1"])
      #expect(store.state.sessionSeenWatermarks[store.state.sessionKey(first.id)] == SessionSeenWatermark(itemID: "a1", viewedMilliseconds: nil, acknowledgedViewedMilliseconds: 2_000))
      await store.send(.sessionTapped(first.id)) { self.select(first.id, cached: items, in: &$0) }
      await store.receive(.viewAcknowledged(sessionID: first.id, idle: 2_000))
      #expect(store.state.sessionDetail?.newMessages == NewMessagesMark(itemID: "a2", lastItemID: "a2", generation: 1))
    }
  }

  /// Fix 4b: Cold relaunch after backgrounding with an unread divider preserves the pre-divider boundary despite iOS's opening receipt (`viewedMilliseconds = idle`).
  @Test func relaunchingWithUnreadDividerPreservesBoundaryDespiteOpenReceipt() async {
    let u1 = user(timedID(900)), a1 = reply(timedID(1_000)), a2 = reply(timedID(2_000)), items = [u1, a1, a2]
    let opened = timedSession("ses_relaunch_unread", updated: 20, idle: 2_000, viewed: 1_000)
    let afterReceipt = timedSession("ses_relaunch_unread", updated: 20, idle: 2_000, viewed: 2_000)
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [opened], activeSessionIDs: []))
      home.transcriptCache = [opened.id: items]; home.markReadLocally(opened)
      var detail = home.makeDetail(for: opened, cachedItems: items)
      detail.isVisible = true; detail.hasRenderedFirstContentFrame = true; detail.newMessagesBaseline = nil
      detail.newMessagesBaselineTimestamp = 1_000; detail.newMessagesUnread = false; detail.newMessagesGeneration = 1
      detail.newMessages = NewMessagesMark(itemID: a2.id, lastItemID: a2.id, generation: 1)
      let leavingStore = TestStore(initialState: detail) { SessionFeature() }
      await leavingStore.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
      await leavingStore.send(.sceneEnteredBackground) {
        $0.isBackgrounded = true; $0.newMessages = nil; $0.newMessagesBaseline = [u1.id, a1.id]; $0.newMessagesBaselineTimestamp = nil
      }
      home.sessionDetail = leavingStore.state
      home.syncSeenItemsFromOpenDetail(sessionID: opened.id)
      #expect(home.sessionSeenWatermarks[home.sessionKey(opened.id)] == SessionSeenWatermark(itemID: a1.id, viewedMilliseconds: nil, acknowledgedViewedMilliseconds: 2_000))
      @Shared(.lastViewedSessionIDs) var lastViewed
      $lastViewed.withLock { $0[server.persistenceID] = afterReceipt.id }
      let coldHome = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [afterReceipt], activeSessionIDs: []))
      var coldDetail = try! #require(coldHome.sessionDetail)
      coldDetail.isVisible = true; coldDetail.hasRenderedFirstContentFrame = true; coldDetail.nextRefreshID = 1; coldDetail.refresh = .init(id: 1, reason: .open)
      let store = TestStore(initialState: coldDetail) { SessionFeature() } withDependencies: { stub(&$0) { items } }
      await store.send(.refreshResponse(sessionID: afterReceipt.id, requestID: 1, .success(.init(observed: afterReceipt, items: items, scope: .page)))) {
        $0.refresh = nil; $0.isLoading = false; $0.initialTranscriptIsFresh = true; $0.items = items; $0.session = afterReceipt
        $0.newMessagesBaseline = nil; $0.newMessagesBaselineTimestamp = nil; $0.newMessagesUnread = false
        $0.newMessagesGeneration = 1; $0.newMessages = NewMessagesMark(itemID: a2.id, lastItemID: a2.id, generation: 1)
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: afterReceipt.id, items: items))
    }
  }

  /// Fix 5: Persisted watermarks store a single compact entry per session, evict LRU past the cap, and purge on delete.
  @Test func persistedSeenWatermarksStoreCompactEntryAndEvictLRUAndDeletedSessions() async {
    let s1 = timedSession("ses_1", updated: 10, idle: 1_000, viewed: 1_000), s2 = timedSession("ses_2", updated: 20, idle: 2_000, viewed: 2_000)
    do {
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [s1, s2], activeSessionIDs: []))
      home.transcriptCache = [s1.id: [user("u1"), reply("a1"), reply("a2")], s2.id: [user("u2")]]
      home.sessionDetail = home.makeDetail(for: s2, cachedItems: [user("u2")])
      for index in 0..<SessionSeenWatermarks.maximumEntries {
        home.setSeenWatermark(SessionSeenWatermark(itemID: "item_\(index)", viewedMilliseconds: Int64(index + 1)), for: "evict_\(index)")
      }
      #expect(home.sessionSeenWatermarks.order.count == SessionSeenWatermarks.maximumEntries)
      let store = TestStore(initialState: home) { HomeFeature() } withDependencies: { stub(&$0) { [] } }
      await store.send(.markRead(s1.id)) { $0.markReadLocally(s1); $0.clearUnseenBaseline(for: s1.id) }
      await store.receive(.viewAcknowledged(sessionID: s1.id, idle: 1_000))
      #expect(store.state.sessionSeenWatermarks.order.count == SessionSeenWatermarks.maximumEntries)
      #expect(store.state.sessionSeenWatermarks[store.state.sessionKey("evict_0")] == nil)
      #expect(store.state.sessionSeenWatermarks[store.state.sessionKey(s1.id)] == SessionSeenWatermark(itemID: "a2", viewedMilliseconds: 1_000))
      await store.send(.serverEvent(.sessionDeleted(sessionID: s1.id))) {
        $0.purgeSession(s1.id); $0.persistSnapshot(at: Date(timeIntervalSince1970: 0))
      }
      #expect(store.state.sessionSeenWatermarks[store.state.sessionKey(s1.id)] == nil)
    }
  }

  /// Fix 6: Streaming batches while waiting on the return snapshot record only the batch's inserted item IDs in O(batch).
  @Test func streamingWhileWaitingForReturnSnapshotTracksWatchedInOBatch() async {
    let m1 = user("m1"), m2 = reply("m2")
    var state = watching([m1, m2]); state.newMessagesBaseline = ["m1", "m2"]
    let batch: [OpenCodeLiveContentEvent] = [
      .textStarted(messageID: "msg_live", ordinal: 0), .textDelta(messageID: "msg_live", ordinal: 0, delta: "Hello"),
      .textDelta(messageID: "msg_live", ordinal: 0, delta: " world"), .toolInputStarted(messageID: "msg_live", toolID: "t1", name: "bash"),
      .toolInputDelta(messageID: "msg_live", toolID: "t1", delta: "ls"),
    ]
    let expectedText = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_live-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello world"), inProgress: true)
    let startedTool = OpenCodeTranscriptItem.tool(id: "msg_live-tool-t1", call: OpenCodeToolCall(callID: "t1", messageID: "msg_live", name: "bash", status: .streaming, input: .string(""), output: [], error: nil, metadata: [:]))
    let expectedTool = OpenCodeTranscriptItem.tool(id: "msg_live-tool-t1", call: OpenCodeToolCall(callID: "t1", messageID: "msg_live", name: "bash", status: .streaming, input: .string("ls"), output: [], error: nil, metadata: [:]))
    do {
      let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { stub(&$0) { [m1, m2, expectedText, startedTool] } }
      await store.send(.contentBatch(sessionID: "ses_live", events: batch)) {
        self.applyLive(&$0, baseline: "msg_live-tool-t1")
        $0.liveText = ["msg_live-text-0": "Hello world"]; $0.items = [m1, m2, expectedText, expectedTool]
        $0.newMessagesWatched = ["msg_live-text-0", "msg_live-tool-t1"]
        $0.refresh?.racedEvents = [.textStarted(messageID: "msg_live", ordinal: 0), .toolInputStarted(messageID: "msg_live", toolID: "t1", name: "bash"), .toolInputDelta(messageID: "msg_live", toolID: "t1", delta: "ls")]
      }
      await store.send(pageRead([m1, m2, expectedText, startedTool])) {
        $0.refresh = nil; $0.initialTranscriptIsFresh = true; $0.newMessagesBaseline = nil; $0.newMessagesWatched = []
      }
      await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_live", items: [m1, m2, expectedText, expectedTool]))
    }
  }
}
