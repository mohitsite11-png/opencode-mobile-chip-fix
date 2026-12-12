import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct SessionSheetTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")

  private func session(_ id: String = "ses_sheet", title: String = "Sheet", parentID: String? = nil, cost: Double? = nil) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: title, projectID: "prj", directory: "/work/app",
      updatedAt: Date(timeIntervalSince1970: 100), parentID: parentID, cost: cost
    )
  }

  private func catalogModel(limit: Int?) -> OpenCodeModel {
    OpenCodeModel(modelID: model.id, providerID: model.providerID, name: "Fixture", contextLimit: limit)
  }

  private func sheetStore(
    session: OpenCodeSession? = nil,
    cachedItems: [OpenCodeTranscriptItem] = [],
    configure: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    TestStore(initialState: SessionFeature.State(server: server, session: session ?? self.session(), cachedItems: cachedItems)) {
      SessionFeature()
    } withDependencies: {
      configure(&$0)
    }
  }

  private func stubIdleRefresh(_ dependencies: inout DependencyValues, session: OpenCodeSession) {
    dependencies.date.now = Date(timeIntervalSince1970: 100)
    dependencies.openCodeClient.getSession = { _, _ in session }
    dependencies.openCodeClient.transcript = { _, _, _ in [] }
    dependencies.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
    dependencies.openCodeClient.runningShells = { _, _ in [] }
    dependencies.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
    dependencies.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    dependencies.openCodeClient.pendingInputs = { _, _ in [] }
  }

  // MARK: Context usage

  @Test func contextFractionUsesTheReplyModelsWindow() {
    var state = SessionFeature.State(server: server, session: session())
    #expect(state.contextFraction == nil)
    state.contextUsage = OpenCodeContextUsage(tokens: 128_000, model: model)
    #expect(state.contextFraction == nil, "No catalog yet: hide the ring")
    state.models = [catalogModel(limit: 400_000)]
    #expect(state.contextLimit == 400_000)
    #expect(state.contextFraction == 0.32)
    #expect(SessionContextText.summary(tokens: 128_000, limit: 400_000) == "32% of 400K")
    #expect(SessionContextText.summary(tokens: 53_200, limit: nil) == "53,200 tokens")

    // Message refs name the catalog key, which can differ from the API ID.
    state.models = [OpenCodeModel(modelID: "api-name", providerID: "fixture", name: "Fixture", contextLimit: 200_000, catalogID: model.id)]
    #expect(state.contextFraction == 0.64)
  }

  @Test(arguments: [(0.3, "neutral"), (0.79, "neutral"), (0.85, "orange"), (0.97, "red"), (1.2, "red")])
  func contextRingTintTracksTheThresholds(_ fraction: Double, _ expected: String) {
    let tint = SessionContextRing.tint(for: fraction)
    let name = tint == .red ? "red" : tint == .orange ? "orange" : "neutral"
    #expect(name == expected)
  }

  @Test func contextDecodingMatchesTheTUI() throws {
    func reading(_ messages: String, next: Bool = false) throws -> OpenCodeContextReading {
      let cursor = next ? #","cursor":{"next":"c1"}"# : ""
      return try OpenCodeClient.decodeContextUsage(Data(#"{"data":[\#(messages)]\#(cursor)}"#.utf8))
    }
    let tokens = #""tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":3000,"write":10}}"#
    let model = #""model":{"id":"fixture-model","providerID":"fixture"}"#
    // Newest first: a reply still streaming has no usage yet; the one before counts.
    #expect(try reading(#"{"type":"assistant",\#(model)},{"type":"user"},{"type":"assistant",\#(model),\#(tokens)}"#)
      == .measured(.init(tokens: 4_260, model: self.model)))
    // A completed compaction resets the window; a failed one does not.
    #expect(try reading(#"{"type":"compaction","status":"completed"},{"type":"assistant",\#(model),\#(tokens)}"#) == .empty)
    #expect(try reading(#"{"type":"compaction","status":"failed"},{"type":"assistant",\#(model),\#(tokens)}"#)
      == .measured(.init(tokens: 4_260, model: self.model)))
    // Zero usage reads as nothing, like the TUI's `tokens <= 0`.
    #expect(try reading(#"{"type":"assistant",\#(model),"tokens":{"input":0,"output":0,"reasoning":0,"cache":{"read":0,"write":0}}}"#) == .empty)
    // A window of user messages says nothing unless it reaches the start.
    #expect(try reading(#"{"type":"user"},{"type":"user"}"#, next: true) == .inconclusive)
    #expect(try reading(#"{"type":"user"}"#) == .empty)
    #expect(throws: OpenCodeClientError.self) { try OpenCodeClient.decodeContextUsage(Data("[]".utf8)) }
  }

  @Test func pageRefreshReadsContextAndInconclusiveReadsKeepIt() async {
    let session = session()
    let readings = LockIsolated<[OpenCodeContextReading]>([
      .measured(.init(tokens: 64_000, model: model)), .inconclusive, .empty,
    ])
    let store = sheetStore(session: session) {
      stubIdleRefresh(&$0, session: session)
      $0.openCodeClient.contextUsage = { _, _ in readings.withValue { $0.removeFirst() } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.refreshRequested(.open))
    await store.receive(\.refreshResponse) { $0.contextUsage = .init(tokens: 64_000, model: self.model) }
    await store.send(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)
    #expect(store.state.contextUsage?.tokens == 64_000)
    await store.send(.refreshRequested(.invalidation))
    await store.receive(\.refreshResponse) { $0.contextUsage = nil }
  }

  @Test func onlyAnEndedStepRereadsContextWithItsSettlement() async {
    let session = session()
    let reads = LockIsolated(0)
    let reply: [OpenCodeTranscriptItem] = [.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Done"))]
    let store = sheetStore(session: session, cachedItems: reply) {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.message = { _, _, _ in reply }
      $0.openCodeClient.contextUsage = { _, _ in
        reads.withValue { $0 += 1 }
        return .measured(.init(tokens: 90_000, model: self.model))
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(sessionID: session.id, events: [.textEnded(messageID: "msg_reply", ordinal: 0, text: "Done")]))
    await store.receive(\.refreshResponse)
    #expect(reads.value == 0, "A text boundary does not change usage")

    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Done"),
      .stepEnded(messageID: "msg_reply"),
    ])) { $0.contextNeedsRead = true }
    await store.receive(\.refreshResponse) {
      $0.contextUsage = .init(tokens: 90_000, model: self.model)
      $0.contextNeedsRead = false
    }
    #expect(reads.value == 1)
  }

  @Test func authoritativeRefreshDerivesContextUsageFromSingleTranscriptAndMessageReadsWithoutDuplicateMessageFetch() async {
    let session = session()
    let sessionJSON = #"{"data":{"id":"ses_sheet","projectID":"prj","title":"Sheet","time":{"created":1,"updated":100000},"location":{"directory":"/work/app"}}}"#
    let modelJSON = #""model":{"id":"fixture-model","providerID":"fixture"}"#
    let eightUsersThenPos9AssistantJSON = (
      (1...8).map { #"{"id":"msg_u_\#($0)","type":"user","text":"User \#($0)"}"# }
        + [
          #"{"id":"msg_a_pos9","type":"assistant",\#(modelJSON),"tokens":{"input":9000,"output":900,"reasoning":90,"cache":{"read":9,"write":0}},"content":[{"type":"text","text":"Ninth reply"}]}"#,
          #"{"id":"msg_a2","type":"assistant",\#(modelJSON),"tokens":{"input":3000,"output":500,"reasoning":100,"cache":{"read":600,"write":0}},"content":[{"type":"text","text":"After compaction"}]}"#,
          #"{"id":"msg_c_done","type":"compaction","status":"completed"}"#,
          #"{"id":"msg_a1","type":"assistant",\#(modelJSON),"tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":300,"write":10}},"content":[{"type":"text","text":"First reply"}]}"#,
          #"{"id":"msg_u1","type":"user","text":"Hello"}"#,
        ]
    ).joined(separator: ",")
    let pageBodies = LockIsolated<[String]>([
      #"{"data":[{"id":"msg_c_pending","type":"compaction","status":"running"},{"id":"msg_a1","type":"assistant",\#(modelJSON),"tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":300,"write":10}},"content":[{"type":"text","text":"First reply"}]},{"id":"msg_u1","type":"user","text":"Hello"}]}"#,
      #"{"data":[{"id":"msg_c_done","type":"compaction","status":"completed"},{"id":"msg_a1","type":"assistant",\#(modelJSON),"tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":300,"write":10}},"content":[{"type":"text","text":"First reply"}]}]}"#,
      #"{"data":[{"id":"msg_b2","type":"assistant",\#(modelJSON),"tokens":{"input":6000,"output":800,"reasoning":200,"cache":{"read":500,"write":0}},"content":[{"type":"reasoning","text":"Deep thought"}]},{"id":"msg_a2","type":"assistant",\#(modelJSON),"tokens":{"input":3000,"output":500,"reasoning":100,"cache":{"read":600,"write":0}},"content":[{"type":"text","text":"After compaction"}]}]}"#,
      #"{"data":[\#(eightUsersThenPos9AssistantJSON)]}"#,
    ])
    let settledMessageJSON = #"{"data":{"id":"msg_a2","type":"assistant",\#(modelJSON),"tokens":{"input":3000,"output":500,"reasoning":100,"cache":{"read":600,"write":0}},"content":[{"type":"text","text":"After compaction"}]}}"#

    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_sheet":
        return .json(status: 200, body: sessionJSON)
      case "GET /api/session/ses_sheet/message":
        return .json(status: 200, body: pageBodies.withValue { $0.removeFirst() })
      case "GET /api/session/ses_sheet/message/msg_a2":
        return .json(status: 200, body: settledMessageJSON)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }

    let store = TestStore(initialState: SessionFeature.State(server: fixture.server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient = .liveValue
    }

    let runningCompaction = OpenCodeCompaction(
      status: .running, isProvider: false, summary: [], errorMessage: nil, inputTokens: nil, outputTokens: nil
    )
    let completedCompaction = OpenCodeCompaction(
      status: .completed, isProvider: false, summary: [], errorMessage: nil, inputTokens: nil, outputTokens: nil
    )
    let openItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Hello"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First reply")),
      .compaction(id: "msg_c_pending", info: runningCompaction),
    ]
    let compactedItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Hello"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First reply")),
      .compaction(id: "msg_c_done", info: completedCompaction),
    ]
    let settledItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Hello"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First reply")),
      .compaction(id: "msg_c_done", info: completedCompaction),
      .assistantMarkdown(id: "msg_a2-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "After compaction")),
    ]
    let inconclusiveItems: [OpenCodeTranscriptItem] = settledItems + [
      .assistantMarkdown(id: "msg_a_pos9-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Ninth reply")),
    ] + (1...8).reversed().map { .userText(id: "msg_u_\($0)", text: "User \($0)") }

    // 1. Page refresh derives context usage from the single `initialFetchLimit`
    // transcript read (ignoring an unfinished compaction above the last
    // assistant message) and never issues a parallel `limit=8` message read.
    await store.send(.refreshRequested(.open)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .open)
    }
    await store.receive(\.refreshResponse) {
      $0.refresh = nil
      $0.initialTranscriptIsFresh = true
      $0.items = openItems
      $0.earlierHistory = .exhausted
      $0.contextUsage = .init(tokens: 1_560, model: self.model)
      $0.adoptServerModel(nil)
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: openItems))
    let openMessageReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message" }
    #expect(openMessageReads.count == 1)
    #expect(openMessageReads.first?.query?.contains("limit=\(SessionFeature.initialFetchLimit)") == true)
    #expect(openMessageReads.first?.query?.contains("limit=8") == false)

    // 2. A completed compaction newer than the assistant message clears context
    // usage from the single page refresh response.
    await store.send(.refreshRequested(.invalidation)) {
      $0.nextRefreshID = 2
      $0.refresh = .init(id: 2, reason: .invalidation)
    }
    await store.receive(\.refreshResponse) {
      $0.refresh = nil
      $0.items = compactedItems
      $0.contextUsage = nil
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: compactedItems))
    let afterCompactionReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message" }
    #expect(afterCompactionReads.count == 2)
    #expect(afterCompactionReads.allSatisfy { $0.query?.contains("limit=\(SessionFeature.initialFetchLimit)") == true })

    // 3. Settlement reads `/message/{id}` and `contextUsage` (`limit=8`), so a
    // newer reasoning-only step (`msg_b2`, 7,500 tokens) above the settled text
    // message (`msg_a2`, 4,200 tokens) is never missed.
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_a2", ordinal: 0, text: "After compaction"),
      .stepEnded(messageID: "msg_b2"),
    ])) {
      $0.streamIsHealthy = true
      $0.streamSupportsProjection = true
      $0.isExternallyActive = true
      $0.workingRun = .init(
        counter: 1,
        startID: 1,
        finale: nil,
        key: "ses_sheet",
        sawStart: true,
        startTurn: "msg_u1",
        baseline: "msg_a2-text-0",
        trailing: false
      )
      $0.projectedMessageIDs = ["msg_a2"]
      $0.lastProjectedMessageID = "msg_a2"
      $0.contextNeedsRead = true
      $0.items = settledItems
    }
    await store.receive(.refreshRequested(.settlement(messageID: "msg_a2"))) {
      $0.nextRefreshID = 3
      $0.refresh = .init(id: 3, reason: .settlement(messageID: "msg_a2"))
    }
    await store.receive(\.refreshResponse) {
      $0.refresh = nil
      $0.contextUsage = .init(tokens: 7_500, model: self.model)
      $0.contextNeedsRead = false
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: settledItems))
    #expect(fixture.requests.filter { $0.path == "/api/session/ses_sheet/message/msg_a2" }.count == 1)
    let contextReads = fixture.requests.filter { $0.path == "/api/session/ses_sheet/message" }
    #expect(contextReads.count == 3)
    #expect(contextReads.last?.query?.contains("limit=8") == true)

    // 4. Only the first 8 messages are inspected for context usage (matching the
    // old `limit=8` query): 8 user messages followed by an assistant message with
    // usage at position 9 yields `.inconclusive`, ignoring position 9 (9,999 tokens)
    // and keeping the 7,500-token reading.
    await store.send(.refreshRequested(.runState)) {
      $0.nextRefreshID = 4
      $0.refresh = .init(id: 4, reason: .runState)
    }
    await store.receive(\.refreshResponse) {
      $0.refresh = nil
      $0.items = inconclusiveItems
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: inconclusiveItems))
    #expect(store.state.contextUsage == .init(tokens: 7_500, model: self.model))
  }

  @Test func switchingFamilyMemberForgetsTheOtherSessionsContext() async {
    let root = session("ses_root")
    let child = session("ses_child", parentID: "ses_root")
    var state = SessionFeature.State(server: server, session: root, cachedItems: [])
    state.familySessions = [root, child]
    state.contextUsage = .init(tokens: 1, model: model)
    state.sessionSheet = SessionSheetFeature.State(server: server, sessionID: root.id)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, observedRoot in .init(sessions: [observedRoot], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.familyPicked(child.id))
    #expect(store.state.contextUsage == nil)
    #expect(store.state.sessionSheet == nil, "The sheet's in-flight work stays with the old session")
    await store.skipInFlightEffects()
  }

  @Test func rootCostIncludesSubagentsAndChildCostIsItsOwn() {
    var state = SessionFeature.State(server: server, session: session("ses_root", cost: 0.5))
    state.familySessions = [session("ses_root", cost: 0.5), session("ses_child", parentID: "ses_root", cost: 0.25)]
    #expect(state.sessionCost == 0.75)
    state.session = session("ses_child", parentID: "ses_root", cost: 0.25)
    #expect(state.sessionCost == 0.25)
    state.session = session("ses_free")
    state.familySessions = []
    #expect(state.sessionCost == nil)
  }

  // MARK: Sheet actions

  private func openSheet(_ store: TestStoreOf<SessionFeature>, sessionID: String = "ses_sheet") async {
    await store.send(.sessionInfoTapped) {
      $0.sessionSheet = SessionSheetFeature.State(server: self.server, sessionID: sessionID)
      $0.activePicker = .session
    }
  }

  private func beginRename(
    _ store: TestStoreOf<SessionFeature>,
    currentTitle: String = "Sheet",
    updatesOriginal: Bool = true
  ) async {
    await store.send(.sessionSheet(.renameTapped(currentTitle: currentTitle))) {
      $0.sessionSheet?.renameDraft = currentTitle
      if updatesOriginal {
        $0.sessionSheet?.renameOriginalTitle = currentTitle
      }
      $0.sessionSheet?.isRenaming = true
    }
  }

  private func assertAutoRenameFailsBriefly(
    renameSession: @escaping @Sendable (OpenCodeServer, String, String) async throws(OpenCodeClientError) -> Void
  ) async {
    let clock = TestClock()
    let session = session()
    let store = sheetStore(session: session) {
      $0.continuousClock = clock
      $0.openCodeClient.renameSession = renameSession
      $0.openCodeClient.getSession = { _, _ in session }
    }
    await openSheet(store)
    await beginRename(store, currentTitle: session.title)
    await store.send(.sessionSheet(.autoRenameTapped)) {
      $0.sessionSheet?.isRenaming = false
      $0.sessionSheet?.operation = .autoRenaming
    }
    await store.receive(\.sessionSheet.renameFinished) {
      $0.sessionSheet?.operation = nil
      $0.sessionSheet?.autoRenameFailed = true
    }
    #expect(store.state.sessionSheet?.failure == nil)
    #expect(store.state.session?.title == "Sheet")
    await clock.advance(by: .seconds(2.2))
    await store.receive(\.sessionSheet.autoRenameFailureCleared) { $0.sessionSheet?.autoRenameFailed = false }
  }

  @Test func renameTrimsPatchesAndUpdatesTheTitle() async {
    let session = session()
    let patched = LockIsolated<[String]>([])
    let store = sheetStore(session: session) {
      $0.openCodeClient.renameSession = { _, id, title in
        #expect(id == session.id)
        patched.withValue { $0.append(title) }
      }
    }
    await openSheet(store)
    await beginRename(store)
    await store.send(\.sessionSheet.binding.renameDraft, "  Ship the sheet \n") {
      $0.sessionSheet?.renameDraft = "  Ship the sheet \n"
    }
    await store.send(.sessionSheet(.renameSubmitted)) {
      $0.sessionSheet?.isRenaming = false
      $0.sessionSheet?.operation = .renaming
    }
    await store.receive(\.sessionSheet.renameFinished) { $0.sessionSheet?.operation = nil }
    await store.receive(\.sessionSheet.delegate.renamed)
    await store.receive(\.familySessionRenamed) {
      $0.session?.title = "Ship the sheet"
      $0.familySessions[0].title = "Ship the sheet"
    }
    #expect(patched.value == ["Ship the sheet"])

    // A blank title is not sent.
    await beginRename(store, currentTitle: "Ship the sheet")
    await store.send(\.sessionSheet.binding.renameDraft, "   ") { $0.sessionSheet?.renameDraft = "   " }
    await store.send(.sessionSheet(.renameSubmitted)) { $0.sessionSheet?.isRenaming = false }
    #expect(patched.value.count == 1)

    // Nor is the title it already has, padding aside.
    await beginRename(store, currentTitle: "Ship the sheet", updatesOriginal: false)
    await store.send(\.sessionSheet.binding.renameDraft, "Ship the sheet ") { $0.sessionSheet?.renameDraft = "Ship the sheet " }
    await store.send(.sessionSheet(.renameSubmitted)) { $0.sessionSheet?.isRenaming = false }
    #expect(patched.value.count == 1)
  }

  @Test func autoRenameAsksTheServerForATitleAndShowsIt() async {
    let session = session()
    let patched = LockIsolated<[String]>([])
    let store = sheetStore(session: session) {
      $0.openCodeClient.renameSession = { _, _, title in patched.withValue { $0.append(title) } }
      $0.openCodeClient.getSession = { _, _ in
        var generated = session
        generated.title = "Plan the boys’ dinner"
        return generated
      }
    }
    await openSheet(store)
    await beginRename(store)
    await store.send(.sessionSheet(.autoRenameTapped)) {
      $0.sessionSheet?.isRenaming = false
      $0.sessionSheet?.operation = .autoRenaming
    }
    await store.receive(\.sessionSheet.renameFinished) { $0.sessionSheet?.operation = nil }
    await store.receive(\.sessionSheet.delegate.renamed)
    await store.receive(\.familySessionRenamed) {
      $0.session?.title = "Plan the boys’ dinner"
      $0.familySessions[0].title = "Plan the boys’ dinner"
    }
    // The empty title is the server's cue to generate one.
    #expect(patched.value == [""])
  }

  /// The server keeps the old title and still answers 204 when its title
  /// model fails, so an unchanged title reads as a failed Auto Rename.
  @Test func autoRenameThatChangesNothingSaysSoBriefly() async {
    await assertAutoRenameFailsBriefly { _, _, _ in }
  }

  @Test func failedRenameKeepsTheTitleAndExplains() async {
    let store = sheetStore {
      $0.openCodeClient.renameSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await openSheet(store)
    await beginRename(store)
    await store.send(\.sessionSheet.binding.renameDraft, "New") { $0.sessionSheet?.renameDraft = "New" }
    await store.send(.sessionSheet(.renameSubmitted)) {
      $0.sessionSheet?.isRenaming = false
      $0.sessionSheet?.operation = .renaming
    }
    await store.receive(\.sessionSheet.renameFinished) {
      $0.sessionSheet?.operation = nil
      $0.sessionSheet?.failure = .init(title: "Couldn’t Rename Session", message: "Offline")
    }
    #expect(store.state.session?.title == "Sheet")
    await store.send(.sessionSheet(.failureDismissed)) { $0.sessionSheet?.failure = nil }
  }

  @Test func failedAutoRenameKeepsTheTitleAndSaysSoBriefly() async {
    await assertAutoRenameFailsBriefly { _, _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Offline")
    }
  }

  @Test func aRenameForAnotherSessionIsIgnored() async {
    let store = sheetStore()
    await openSheet(store)
    // Finished after the sheet moved to another session: it must not rename this one.
    await store.send(.sessionSheet(.renameFinished(title: "Somebody else's title", nil, sessionID: "ses_other")))
    #expect(store.state.session?.title == "Sheet")
  }

  @Test func compactQueuesThenClosesTheSheetToShowTheCompactionRow() async {
    let session = session()
    let compacted = LockIsolated(0)
    let store = sheetStore(session: session) {
      stubIdleRefresh(&$0, session: session)
      $0.openCodeClient.compactSession = { _, id in
        #expect(id == session.id)
        compacted.withValue { $0 += 1 }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [OpenCodePendingInput(id: "msg_compact", text: "", isCompaction: true)] }
    }
    await openSheet(store)
    await store.send(.sessionSheet(.compactTapped)) { $0.sessionSheet?.operation = .compacting }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.receive(\.sessionSheet.compactFinished) { $0.sessionSheet?.operation = nil }
    await store.receive(\.sessionSheet.delegate.compacted) { $0.activePicker = nil }
    await store.receive(\.inputQueueChanged)
    await store.receive(\.pendingInputsResponse)
    #expect(compacted.value == 1)
    #expect(store.state.queuedInputs.map(\.id) == ["msg_compact"])
  }

  /// Like the TUI, compaction applies a pick still waiting for the next send.
  @Test func compactionAppliesAWaitingPickFirst() async {
    let session = session()
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let calls = LockIsolated<[String]>([])
    let store = sheetStore(session: session) {
      stubIdleRefresh(&$0, session: session)
      $0.openCodeClient.switchModel = { _, id, ref in calls.withValue { $0.append("model \(id) \(ref.id)") } }
      $0.openCodeClient.compactSession = { _, id in calls.withValue { $0.append("compact \(id)") } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.modelPicked(fast))
    await store.send(.sessionInfoTapped)
    #expect(store.state.sessionSheet?.pendingModel == fast.ref)
    await store.send(.sessionSheet(.compactTapped))
    await store.receive(\.sessionSheet.delegate.compacted)
    #expect(calls.value == ["model \(session.id) fast-frank", "compact \(session.id)"])
    #expect(store.state.pendingModel == nil)
    #expect(store.state.sessionSheet?.pendingModel == nil)
  }

  @Test func failedCompactionStaysOpenWithAnError() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.compactSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Nothing to compact", statusCode: 400) }
    }
    await openSheet(store)
    await store.send(.sessionSheet(.compactTapped)) { $0.sessionSheet?.operation = .compacting }
    await store.receive(\.sessionSheet.compactFinished) {
      $0.sessionSheet?.operation = nil
      $0.sessionSheet?.failure = .init(title: "Couldn’t Compact Session", message: "Nothing to compact")
    }
    #expect(store.state.activePicker == .session)
  }

  @Test func forkOpensTheNewSession() async {
    let forked = session("ses_fork", title: "Sheet (fork)")
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.forkSession = { _, id in
        #expect(id == "ses_sheet")
        return forked
      }
    }
    await openSheet(store)
    await store.send(.sessionSheet(.forkTapped)) { $0.sessionSheet?.operation = .forking }
    await store.receive(\.sessionSheet.forkFinished) { $0.sessionSheet?.operation = nil }
    await store.receive(\.sessionSheet.delegate.forked) { $0.activePicker = nil }
    await store.receive(.delegate(.openSession(forked)))
  }

  @Test func failedForkStaysPut() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.forkSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Session not found", statusCode: 404) }
    }
    await openSheet(store)
    await store.send(.sessionSheet(.forkTapped)) { $0.sessionSheet?.operation = .forking }
    await store.receive(\.sessionSheet.forkFinished) {
      $0.sessionSheet?.operation = nil
      $0.sessionSheet?.failure = .init(title: "Couldn’t Fork Session", message: "Session not found")
    }
  }

  @Test(arguments: OpenCodeExportFormat.allCases)
  func exportWritesAShareableFile(_ format: OpenCodeExportFormat) async throws {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.exportSession = { _, _ in Data(Self.transfer.utf8) }
    }
    await openSheet(store)
    await store.send(.sessionSheet(.exportTapped(format, title: "Fix: the / sheet"))) {
      $0.sessionSheet?.operation = .exporting(format)
    }
    let url = FileManager.default.temporaryDirectory
      .appending(path: "Exports/00000000-0000-0000-0000-000000000000/Fix the sheet.\(format.fileExtension)")
    await store.receive(\.sessionSheet.exportFinished) {
      $0.sessionSheet?.operation = nil
      $0.sessionSheet?.exportedFile = .init(url: url)
    }
    let content = try String(contentsOf: url, encoding: .utf8)
    switch format {
    case .markdown:
      #expect(content.hasPrefix("# Export me\n\n**Session ID:** ses_sheet"))
      #expect(content.contains("## User\n\nPlease summarize"))
      #expect(content.contains("## Assistant\n\nHere it is.\n\n**Tool: read**"))
      #expect(!content.contains("private reasoning"))
    case .json:
      let object = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
      #expect((object["info"] as? [String: Any])?["id"] as? String == "ses_sheet")
      #expect((object["messages"] as? [Any])?.count == 2)
    }
    await store.send(.sessionSheet(.exportDismissed)) { $0.sessionSheet?.exportedFile = nil }
    await store.finish()
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test func exportFailuresExplain() async {
    let bodies = LockIsolated<[Result<Data, OpenCodeClientError>]>([
      .failure(OpenCodeClientError(message: "Offline")), .success(Data("{}".utf8)),
    ])
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.exportSession = { _, _ throws(OpenCodeClientError) in try bodies.withValue { $0.removeFirst() }.get() }
    }
    await openSheet(store)
    for message in ["Offline", "Couldn’t save export"] {
      await store.send(.sessionSheet(.exportTapped(.markdown, title: "Sheet"))) { $0.sessionSheet?.operation = .exporting(.markdown) }
      await store.receive(\.sessionSheet.exportFinished) {
        $0.sessionSheet?.operation = nil
        $0.sessionSheet?.failure = .init(title: "Couldn’t Export Session", message: message)
      }
      await store.send(.sessionSheet(.failureDismissed)) { $0.sessionSheet?.failure = nil }
    }
  }

  @Test func listActionsAndDeletionAreDelegatedToHome() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    }
    await openSheet(store)
    await store.send(.sessionSheet(.pinTapped))
    await store.receive(\.sessionSheet.delegate.togglePin)
    await store.receive(\.delegate.togglePin, "ses_sheet")
    await store.send(.sessionSheet(.readTapped))
    await store.receive(\.sessionSheet.delegate.toggleRead)
    await store.receive(\.delegate.toggleRead, "ses_sheet")
    await store.send(.sessionSheet(.muteTapped))
    await store.receive(\.sessionSheet.delegate.toggleMute)
    await store.receive(\.delegate.toggleMute, "ses_sheet")
    await store.send(.sessionSheet(.openAtLaunchTapped))
    await store.receive(\.sessionSheet.delegate.toggleOpenAtLaunch)
    await store.receive(\.delegate.toggleOpenAtLaunch, "ses_sheet")
    await store.send(.sessionSheet(.deleteTapped)) { $0.sessionSheet?.confirmsDeletion = true }
    await store.send(.sessionSheet(.deleteConfirmed)) { $0.sessionSheet?.confirmsDeletion = false }
    await store.receive(\.sessionSheet.delegate.deleteSession) { $0.activePicker = nil }
    await store.receive(\.delegate.deleteSession, "ses_sheet")
  }

  @Test func chooseModelSwapsTheSheetForThePicker() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [], defaultModel: nil) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await openSheet(store)
    await store.send(.modelButtonTapped) { $0.activePicker = .model }
  }

  // MARK: Home

  @Test func homeOpensForksAndRoutesSheetActionsThroughTheDrawerPaths() async {
    let open = session()
    let forked = session("ses_fork", title: "Sheet (fork)")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: open, cachedItems: [])
    state.markReadLocally(open)
    state.transcriptCache[forked.id] = []
    let deleted = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.deleteSession = { _, id in deleted.withValue { $0.append(id) } }
    }
    defer {
      store.state.$pinnedSessionKeys.withLock { $0 = [] }
      store.state.$manuallyUnreadSessionKeys.withLock { $0 = [] }
      store.state.$mutedSessionKeys.withLock { $0 = [] }
      store.state.$cachedHomeSnapshots.withLock { $0 = [:] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.delegate(.togglePin(open.id)))))
    await store.receive(\.togglePin)
    #expect(store.state.isPinned(open.id))
    await store.send(.sessionDetail(.presented(.delegate(.toggleRead(open.id)))))
    await store.receive(\.markUnread)
    #expect(store.state.isUnread(open))
    await store.send(.sessionDetail(.presented(.delegate(.toggleMute(open.id)))))
    await store.receive(\.toggleMute)
    #expect(store.state.isMuted(open.id))

    await store.send(.sessionDetail(.presented(.delegate(.openSession(forked)))))
    await store.receive(\.sessionTapped)
    #expect(store.state.sessions.map(\.id) == [forked.id, open.id])
    #expect(store.state.sessionDetail?.session?.id == forked.id)

    await store.send(.sessionDetail(.presented(.delegate(.deleteSession(forked.id)))))
    await store.receive(\.deleteSessionConfirmed)
    await store.receive(\.deleteSessionResponse)
    #expect(deleted.value == [forked.id])
    #expect(store.state.sessions.map(\.id) == [open.id])
    #expect(store.state.sessionDetail?.isDraft == true)
  }

  @Test func headerProjectSkipsTheGlobalProject() {
    let projects = [
      OpenCodeProject(id: "global", name: "Global", directory: "/"),
      OpenCodeProject(id: "prj", name: "opencode-ios", directory: "/work/app"),
    ]
    #expect(SessionListContext.project(for: session(), in: projects)?.name == "opencode-ios")
    var global = session()
    global.projectID = "global"
    #expect(SessionListContext.project(for: global, in: projects) == nil)
    #expect(SessionListContext.project(for: nil, in: projects) == nil)
  }

  // MARK: Wire

  @Test func sheetRoutesMatchTheV2Contract() async throws {
    let info = #"{"id":"ses_fork","projectID":"prj","title":"Forked","cost":1.5,"tokens":{"input":0,"output":0,"reasoning":0,"cache":{"read":0,"write":0}},"time":{"created":1,"updated":2},"location":{"directory":"/work/app"}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "PATCH /api/session/ses_1": .status(204)
      case "POST /api/session/ses_1/compact": .json(status: 200, body: #"{"data":{"id":"msg_c","sessionID":"ses_1","time":{"created":1},"type":"compaction","payload":{},"delivery":"steer"}}"#)
      case "POST /api/session/ses_1/fork": .json(status: 200, body: #"{"data":\#(info)}"#)
      case "GET /api/experimental/session/ses_1/export": .json(status: 200, body: Self.transfer)
      case "GET /api/session/ses_1/message": .json(status: 200, body: #"{"data":[{"type":"assistant","model":{"id":"m","providerID":"p"},"tokens":{"input":5,"output":1,"reasoning":0,"cache":{"read":4,"write":0}}}]}"#)
      default: .status(404)
      }
    }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    try await client.renameSession(fixture.server, "ses_1", "New title")
    try await client.compactSession(fixture.server, "ses_1")
    let forked = try await client.forkSession(fixture.server, "ses_1")
    let exported = try await client.exportSession(fixture.server, "ses_1")
    let context = try await client.contextUsage(fixture.server, "ses_1")

    #expect(forked.id == "ses_fork" && forked.cost == 1.5 && forked.directory == "/work/app")
    #expect(exported == Data(Self.transfer.utf8))
    #expect(context == .measured(.init(tokens: 10, model: .init(id: "m", providerID: "p"))))
    let requests = fixture.requests
    #expect(requests.map(\.route) == [
      "PATCH /api/session/ses_1", "POST /api/session/ses_1/compact", "POST /api/session/ses_1/fork",
      "GET /api/experimental/session/ses_1/export", "GET /api/session/ses_1/message",
    ])
    #expect(try requests[0].json() == ["title": "New title"] as NSDictionary)
    #expect(try requests[1].json() == [:] as NSDictionary)
    #expect(try requests[2].json() == [:] as NSDictionary)
    #expect(requests[4].queryValue("order") == "desc")
    #expect(requests[4].queryValue("limit") == "8")
  }

  @Test func alwaysNotifyMergesIntoTheSessionsMetadataAndDecodes() async throws {
    let current = #"{"data":{"id":"ses_1","projectID":"prj","time":{"created":1,"updated":2},"location":{"directory":"/w"},"metadata":{"anomaly.session":{"originSessionID":"ses_0"},"notification":{"always":true,"callbackURL":"https://old"}}}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session/ses_1": .json(status: 200, body: current)
      case "PATCH /api/session/ses_1": .status(204)
      default: .status(404)
      }
    }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    try await client.setAlwaysNotify(fixture.server, "ses_1", URL(string: "https://relay/v1/notify/abc"))
    try await client.setAlwaysNotify(fixture.server, "ses_1", nil)

    let patches = fixture.requests.filter { $0.route == "PATCH /api/session/ses_1" }
    #expect(try patches[0].json() == ["metadata": [
      "anomaly.session": ["originSessionID": "ses_0"],
      "notification": ["always": true, "callbackURL": "https://relay/v1/notify/abc"],
    ]] as NSDictionary)
    #expect(try patches[1].json() == ["metadata": ["anomaly.session": ["originSessionID": "ses_0"]]] as NSDictionary)
    let forked = #"{"id":"ses_f","projectID":"p","time":{"created":1,"updated":2},"location":{"directory":"/w"},"metadata":{"notification":{"always":true}}}"#
    let odd = #"{"id":"ses_g","projectID":"p","time":{"created":1,"updated":2},"location":{"directory":"/w"},"metadata":{"notification":"yes"}}"#
    let forkFixture = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_1/fork": .json(status: 200, body: #"{"data":\#(forked)}"#)
      case "POST /api/session/ses_2/fork": .json(status: 200, body: #"{"data":\#(odd)}"#)
      default: .status(404)
      }
    }
    defer { forkFixture.close() }
    #expect(try await client.forkSession(forkFixture.server, "ses_1").alwaysNotify)
    #expect(try await client.forkSession(forkFixture.server, "ses_2").alwaysNotify == false)
  }

  @Test func alwaysNotifyNeedsNotificationsAndUpdatesTheSession() async {
    let written = LockIsolated<[URL?]>([])
    let callback = LockIsolated<URL?>(nil)
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.setAlwaysNotify = { _, id, url in
        #expect(id == "ses_sheet")
        written.withValue { $0.append(url) }
      }
      $0.sessionNotifications.callbackURL = { _ in callback.value }
    }
    await openSheet(store)

    // Notifications off: nothing is written and the sheet says why.
    await store.send(.sessionSheet(.alwaysNotifyToggled(true))) { $0.sessionSheet?.alwaysNotifyPending = true }
    await store.receive(\.sessionSheet.alwaysNotifyFinished) {
      $0.sessionSheet?.alwaysNotifyPending = nil
      $0.sessionSheet?.failure = .init(title: "Couldn’t Turn On Always Notify", message: "Turn on notifications in Settings first.")
    }
    #expect(written.value.isEmpty)
    await store.send(.sessionSheet(.failureDismissed)) { $0.sessionSheet?.failure = nil }

    callback.setValue(URL(string: "https://relay/v1/notify/abc"))
    await store.send(.sessionSheet(.alwaysNotifyToggled(true))) { $0.sessionSheet?.alwaysNotifyPending = true }
    await store.receive(\.sessionSheet.alwaysNotifyFinished) { $0.sessionSheet?.alwaysNotifyPending = nil }
    await store.receive(\.sessionSheet.delegate.alwaysNotifyChanged) {
      $0.session?.alwaysNotify = true
      $0.familySessions[0].alwaysNotify = true
    }

    await store.send(.sessionSheet(.alwaysNotifyToggled(false))) { $0.sessionSheet?.alwaysNotifyPending = false }
    await store.receive(\.sessionSheet.alwaysNotifyFinished) { $0.sessionSheet?.alwaysNotifyPending = nil }
    await store.receive(\.sessionSheet.delegate.alwaysNotifyChanged) {
      $0.session?.alwaysNotify = false
      $0.familySessions[0].alwaysNotify = false
    }
    #expect(written.value == [URL(string: "https://relay/v1/notify/abc"), nil])
  }

  @Test func alwaysNotifyAsksForNotificationsWhenNeverAsked() async {
    // Until the app asks, iOS Settings has no Notifications row to turn on,
    // so "Turn on notifications in Settings first" would be a dead end.
    let permission = LockIsolated(NotificationPermission.notDetermined)
    let requests = LockIsolated(0)
    let written = LockIsolated<[URL?]>([])
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session(), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.setAlwaysNotify = { _, _, url in written.withValue { $0.append(url) } }
      $0.notificationPermission.status = { permission.value }
      $0.notificationPermission.request = {
        requests.withValue { $0 += 1 }
        permission.setValue(.enabled)
        return .enabled
      }
      $0.sessionNotifications.callbackURL = { _ in
        permission.value == .enabled ? URL(string: "https://relay/v1/notify/abc") : nil
      }
    }
    await openSheet(store)

    await store.send(.sessionSheet(.alwaysNotifyToggled(true))) { $0.sessionSheet?.alwaysNotifyPending = true }
    await store.receive(\.sessionSheet.alwaysNotifyFinished) { $0.sessionSheet?.alwaysNotifyPending = nil }
    await store.receive(\.sessionSheet.delegate.alwaysNotifyChanged) {
      $0.session?.alwaysNotify = true
      $0.familySessions[0].alwaysNotify = true
    }
    #expect(requests.value == 1)
    #expect(written.value == [URL(string: "https://relay/v1/notify/abc")])

    // Already decided: never prompts again.
    await store.send(.sessionSheet(.alwaysNotifyToggled(false))) { $0.sessionSheet?.alwaysNotifyPending = false }
    await store.receive(\.sessionSheet.alwaysNotifyFinished) { $0.sessionSheet?.alwaysNotifyPending = nil }
    await store.receive(\.sessionSheet.delegate.alwaysNotifyChanged) {
      $0.session?.alwaysNotify = false
      $0.familySessions[0].alwaysNotify = false
    }
    permission.setValue(.disabled)
    await store.send(.sessionSheet(.alwaysNotifyToggled(true))) { $0.sessionSheet?.alwaysNotifyPending = true }
    await store.receive(\.sessionSheet.alwaysNotifyFinished) {
      $0.sessionSheet?.alwaysNotifyPending = nil
      $0.sessionSheet?.failure = .init(title: "Couldn’t Turn On Always Notify", message: "Turn on notifications in Settings first.")
    }
    #expect(requests.value == 1)
  }

  @Test func copySessionIDMenuActionWritesToPasteboard() async {
    let copied = LockIsolated<[String]>([])
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session("ses_copy_target"), cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.pasteboard.setString = { string in copied.withValue { $0.append(string) } }
    }
    await store.send(.sessionMenu(.copySessionIDTapped)) {
      $0.sessionSheet = SessionSheetFeature.State(server: self.server, sessionID: "ses_copy_target")
    }
    await store.receive(\.sessionSheet.copySessionIDTapped)
    await store.finish()
    #expect(copied.value == ["ses_copy_target"])
  }

  @Test func modelCatalogCarriesTheContextWindow() async throws {
    let fixture = WireFixture { request in
      switch request.path {
      case "/api/model":
        .json(status: 200, body: #"{"data":[{"id":"alias","modelID":"api-model","providerID":"p","name":"Model","enabled":true,"status":"active","limit":{"context":400000,"output":32000}},{"id":"same","modelID":"same","providerID":"p","name":"Same","enabled":true,"status":"active","limit":{"context":0,"output":1}}]}"#)
      default:
        .json(status: 200, body: #"{"data":null}"#)
      }
    }
    defer { fixture.close() }
    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/app")
    #expect(catalog.models.map(\.contextLimit) == [400_000, nil])
    #expect(catalog.models.map(\.catalogID) == ["alias", nil])
    #expect(catalog.models[0].matches(.init(id: "alias", providerID: "p")))
    #expect(!catalog.models[0].matches(.init(id: "api-model", providerID: "p")))
    #expect(catalog.models.model(for: .init(id: "api-model", providerID: "p")) == nil)
    #expect(catalog.models.model(for: .init(id: "alias", providerID: "p")) == catalog.models[0])
    #expect(catalog.models.model(for: .init(id: "alias", providerID: "p"))?.contextLimit == 400_000)
    #expect(catalog.models[0].ref == .init(id: "alias", providerID: "p"))
    #expect(!catalog.models[0].matches(.init(id: "alias", providerID: "other")))
  }

  // MARK: What the sheet shows

  @Test(arguments: [
    ("/Users/kit/code/opencode-ios", "~/code/opencode-ios"),
    ("/home/dev/app", "~/app"),
    ("/root/work", "~/work"),
    ("/Users/kit", "~"),
    ("/fixture/approval-playground", "/fixture/approval-playground"),
    ("/Users", "/Users"),
  ])
  func homeDirectoriesReadAsTilde(directory: String, shown: String) {
    #expect(SessionSheetFormat.displayPath(directory) == shown)
  }

  @Test func levelBarsFillUpToTheChosenLevel() {
    let variants = ModelVariant.sorted(["high", "low", "max", "medium"])
    #expect(ModelLevelBars.filled(variants: variants, level: "high") == 3)
    #expect(ModelLevelBars.filled(variants: variants, level: "max") == 4)
    #expect(ModelLevelBars.filled(variants: variants, level: "unknown") == 0)
    #expect(ModelLevelBars.heights(count: 4).first == 5.0 / 13)
    #expect(ModelLevelBars.heights(count: 4).last == 1)
    #expect(ModelLevelBars.heights(count: 1) == [5.0 / 13])
  }

  /// The orb before the title: Idle at rest, Waiting for Input while a
  /// request waits, the live states while the session runs.
  @Test func statusOrbRestsIdleUnlessWaiting() {
    #expect(SubagentActivity(sessionID: "ses_sheet", phase: .idle).activity(at: 0) == .idle)
    #expect(SubagentActivity(sessionID: "ses_sheet", phase: .idle, needsInput: true).activity(at: 0) == .waiting)
    #expect(SubagentActivity(sessionID: "ses_sheet", phase: .running, needsInput: true).activity(at: 0) == .waiting)
  }

  nonisolated static let transfer = #"""
  {"data":{"info":{"id":"ses_sheet","title":"Export me","time":{"created":1000,"updated":2000}},"messages":[
    {"id":"msg_1","type":"user","text":"Please summarize"},
    {"id":"msg_2","type":"assistant","content":[
      {"type":"reasoning","text":"private reasoning"},
      {"type":"text","text":"Here it is."},
      {"type":"tool","name":"read","state":{"status":"completed","input":{"path":"a.swift"},"content":[{"type":"text","text":"ok"}]}}
    ]}
  ]}}
  """#
}
