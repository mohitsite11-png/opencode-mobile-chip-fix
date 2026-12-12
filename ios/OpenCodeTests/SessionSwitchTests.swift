import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct SessionSwitchTests {
  private let server = OpenCodeServer(url: "https://switch.example", username: "", password: "")
  private func session(_ id: String, parent: String? = nil) -> OpenCodeSession {
    .init(id: id, title: id, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), parentID: parent)
  }

  private func state(listed: Bool = true) -> HomeFeature.State {
    let root = session("root"), other = session("other"), child = session("child", parent: "root")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, other], activeSessionIDs: [child.id]))
    home.transcriptCache = [root.id: [.userText(id: "message", text: "Inspect the build")], other.id: []]
    home.sessionDetail = home.makeDetail(for: root, cachedItems: home.transcriptCache[root.id])
    home.sessionDetail?.familySessions = [root, child]
    home.sessionDetail?.activeFamilySessionIDs = [child.id]
    home.sessionDetail?.shells = [.init(id: "shell", command: "bun run preview", sessionID: root.id, isUserCommand: true, isListed: listed)]
    let model = OpenCodeModel(modelID: "example-model", providerID: "example", name: "Example", contextLimit: 100_000)
    home.sessionDetail?.models = [model]
    home.sessionDetail?.contextUsage = .init(tokens: 80_000, model: model.ref)
    home.sessionDetail?.queuedInputs = [.init(id: "queued", text: "Check the result", delivery: .queue)]
    home.sessionDetail?.hasLoadedPendingRequests = true
    home.sessionDetail?.permissionRequests = [.init(id: "permission", sessionID: root.id, action: "read", resources: ["/project/file"])]
    return home
  }

  @Test(arguments: [true, false])
  func switchBackSeedsFirstStateAndAuthoritativeRefreshRemovesEndedWork(listed: Bool) async {
    let store = TestStore(initialState: state(listed: listed)) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let firstID = store.state.sessionDetail?.navigationID
    await store.send(.sessionTapped("other"))
    #expect(store.state.sessionDetail?.hasBackgroundWork == false)
    await store.send(.sessionTapped("root"))
    // No task, frame callback, or response has run for this new visit.
    #expect(store.state.sessionDetail?.navigationID != firstID)
    #expect(store.state.sessionDetail?.activeSubagents.map(\.id) == ["child"])
    #expect(store.state.sessionDetail?.backgroundShells.map(\.id) == ["shell"])
    #expect(store.state.sessionDetail?.contextFraction == 0.8)
    #expect(store.state.sessionDetail?.queuedInputs.map(\.id) == ["queued"])
    #expect(store.state.sessionDetail?.permissionRequests.map(\.id) == ["permission"])
    #expect(store.state.sessionDetail?.hasRenderedFirstContentFrame == false)
    await store.send(.sessionDetail(.presented(.shellsResponse(sessionID: "root", .failure(.init(message: "offline"))))))
    #expect(store.state.sessionDetail?.backgroundShells.count == 1)
    await store.send(.sessionDetail(.presented(.shellsResponse(sessionID: "root", .success([])))))
    #expect(store.state.sessionDetail?.backgroundShells.isEmpty == true)
    await store.send(.sessionDetail(.presented(.familyResponse(.success(.init(sessions: [session("root")], activeSessionIDs: []))))))
    #expect(store.state.sessionDetail?.hasBackgroundWork == false)
    await store.skipInFlightEffects()
  }

  @Test func offscreenShellExitAndQueueCancellationDoNotResurrectOnReturn() async {
    let store = TestStore(initialState: state()) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    await store.send(.serverEvent(.shellEnded(shellID: "shell")))
    await store.send(.serverEvent(.inputCancelled(sessionID: "root", inputID: "queued")))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.backgroundShells.isEmpty == true)
    #expect(store.state.sessionDetail?.queuedInputs.isEmpty == true)
    await store.skipInFlightEffects()
  }

  @Test func offscreenHistoryRefreshKeepsTheUnfinishedReplyForReopening() async throws {
    var home = state()
    home.activeSessionIDs.insert("root")
    let user = OpenCodeTranscriptItem.userText(id: "message", text: "Inspect the build")
    let stale = OpenCodeTranscriptItem.assistantMarkdown(id: "reply-text-0", blocks: [])
    let partial = OpenCodeTranscriptItem.assistantMarkdown(id: "reply-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Checking"), inProgress: true)
    home.sessionDetail?.items = [user, stale, partial]
    home.sessionDetail = home.makeDetail(for: session("other"), cachedItems: [])
    #expect(home.transcriptCache["root"] == [user, stale, partial])
    home.refreshingTranscripts.insert("root")
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.cachedTranscriptRefreshed(sessionID: "root", items: [user]))
    #expect(!store.state.refreshingTranscripts.contains("root"))
    await store.send(.sessionTapped("root"))
    let reopened = try #require(store.state.sessionDetail)
    #expect(reopened.items == [user, partial])
    await store.skipInFlightEffects()
  }

  private func form(_ id: String = "form", owner: String = "root") throws -> OpenCodeFormRequest {
    try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"\#(id)","sessionID":"\#(owner)","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"first","type":"string","title":"First"},{"key":"second","type":"string","title":"Second"}]}"#.utf8))
  }

  @Test(arguments: [true, false])
  func restoredFormsAcceptEditsImmediatelyAndKeepPartialAnswers(partial: Bool) async throws {
    var home = state()
    let request = try form()
    home.sessionDetail?.formRequests = [request]
    if partial {
      home.sessionDetail?.formAnswers[request.id] = ["first": .string("In progress")]
      home.sessionDetail?.questionPageIndices[request.id] = 1
    }
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.formAnswers[request.id] == (partial ? ["first": .string("In progress")] : request.defaultAnswers))
    #expect(store.state.sessionDetail?.questionPageIndices[request.id] == (partial ? 1 : nil))
    await store.send(.sessionDetail(.presented(.formValueChanged(formID: request.id, key: "second", value: .string("Edited before refresh")))))
    #expect(store.state.sessionDetail?.formAnswers[request.id]?["second"] == .string("Edited before refresh"))
    await store.send(.sessionTapped("other"))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.formAnswers[request.id]?["second"] == .string("Edited before refresh"))
    await store.skipInFlightEffects()
  }

  @Test func switchingAwayKeepsTheBarsWordsForEachRequest() async throws {
    var home = state()
    let request = try form()
    home.sessionDetail?.formRequests = [request]
    home.sessionDetail?.answerDrafts = ["\(request.id)/second": "Half typed"]
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.answerDrafts == ["\(request.id)/second": "Half typed"])
    await store.skipInFlightEffects()
  }

  @Test(arguments: [true, false])
  func attentionRefreshClearsSettledOffscreenRequestsButKeepsGlobalForms(stillPending: Bool) async throws {
    var home = state()
    home.sessionDetail?.formRequests = [try form(), try form("global-form", owner: "global")]
    // A cached child must use its family's root when checking attention.
    var child = home.sessionDetail!
    child.session = session("child", parent: "root")
    home.sessionSnapshots["child"] = .init(child)
    home.sessionSnapshotOrder = ["child"]
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    await store.send(.attentionRefreshed(stillPending ? ["root"] : []))
    for id in ["root", "child"] {
      #expect(store.state.sessionSnapshots[id]?.permissions.count == (stillPending ? 1 : 0))
      #expect(store.state.sessionSnapshots[id]?.forms.map(\.id) == (stillPending ? ["form", "global-form"] : ["global-form"]))
    }
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.permissionRequests.count == (stillPending ? 1 : 0))
    #expect(store.state.sessionDetail?.formRequests.map(\.id) == (stillPending ? ["form", "global-form"] : ["global-form"]))
    await store.skipInFlightEffects()
  }

  @Test func leavingAChildUpdatesTheCachedRootsFamilyRequests() async throws {
    var home = state()
    home.sessionDetail?.formRequests = [try form()]
    home.rememberSession()
    home.sessionDetail?.session = session("child", parent: "root")
    home.sessionDetail?.familyRootID = "root"
    home.sessionDetail?.completedRequestIDs = ["permission", "form"]
    let freshFamily = [session("root"), session("child", parent: "root"), session("new-child", parent: "root")]
    home.sessionDetail?.familySessions = freshFamily
    home.sessionDetail?.familyReadAt = Date(timeIntervalSince1970: 200)
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    // The authoritative family read settles requests while viewing the child.
    await store.send(.sessionDetail(.presented(.pendingRequestsResponse(sessionID: "child", .success(.init(permissions: [], forms: []))))))
    await store.send(.sessionTapped("other"))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.permissionRequests.isEmpty == true)
    #expect(store.state.sessionDetail?.formRequests.isEmpty == true)
    #expect(store.state.sessionDetail?.completedRequestIDs == ["permission", "form"])
    #expect(store.state.sessionDetail?.familySessions == freshFamily)
    #expect(store.state.sessionDetail?.familyReadAt == Date(timeIntervalSince1970: 200))
    #expect(store.state.sessionDetail?.hasLoadedPendingRequests == true)
    await store.skipInFlightEffects()
  }

  @Test(arguments: [true, false])
  func returningToAChildDoesNotRestorePromotedQueuedInputs(inTranscript: Bool) async {
    var home = state()
    var child = home.sessionDetail!
    child.session = session("child", parent: "root")
    child.queuedInputs.append(.init(id: "still-queued", text: "Later", delivery: .queue))
    for id in ["queued", "still-queued"] {
      child.pendingPromptPositions[id] = .init(precedingPromptIDs: [], precedingMessageIDs: [], requestEpoch: 1)
    }
    home.sessionSnapshots["child"] = .init(child)
    home.sessionSnapshotOrder = ["child"]
    home.sessionDetail?.familyTranscriptCache["child"] = inTranscript ? [.userText(id: "queued", text: "Check the result")] : []
    home.sessionDetail?.promotedPromptIDs = inTranscript ? [] : ["queued"]
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.getSession = { _, id in await self.session(id, parent: "root") }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.familyPicked("child"))))
    #expect(store.state.sessionDetail?.queuedInputs.map(\.id) == ["still-queued"])
    #expect(Set(store.state.sessionDetail?.pendingPromptPositions.keys.map { $0 } ?? []) == ["still-queued"])
    await store.skipInFlightEffects()
  }

  @Test func switchingBackKeepsThePickedModel() async {
    let model = OpenCodeModel(modelID: "picked-model", providerID: "example", name: "Picked")
    let store = TestStore(initialState: state()) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.modelPicked(model))))
    await store.send(.sessionTapped("other"))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.currentModel == model.ref)
    #expect(store.state.sessionDetail?.pendingModel == model.ref, "Still waiting for the next send")
    await store.skipInFlightEffects()
  }

  /// A pick heard for a session whose screen hasn't opened yet (the voice
  /// delegator's new session, refused its model) is where that screen starts.
  @Test func aPickHeardBeforeItsSessionOpensIsWhereItsScreenStarts() async {
    let model = OpenCodeModelRef(id: "picked-model", providerID: "example")
    var home = state()
    var voice = VoiceFeature.State(server: server, session: session("root"))
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.voice(.presented(.delegate(.pickWaiting(sessionID: "other", model)))))))
    #expect(store.state.sessionDetail?.pendingModel == nil, "Not this screen's")
    await store.send(.sessionTapped("other"))
    #expect(store.state.sessionDetail?.session?.id == "other")
    #expect(store.state.sessionDetail?.currentModel == model)
    #expect(store.state.sessionDetail?.pendingModel == model)
    #expect(store.state.waitingPicks.isEmpty)
    #expect(store.state.sessionDetail?.voice?.pendingModel == model, "The call follows with it")
    await store.skipInFlightEffects()
  }

  /// The voice delegator switching a session visited before (whose pick was
  /// waiting) replaces the pick in its snapshot and any pick waiting for a
  /// screen that hasn't opened.
  @Test func aDelegatorSwitchReachesOffScreenSessions() async {
    @Shared(.recentModelIDs) var recents
    defer { $recents.withLock { $0 = [] } }
    let picked = OpenCodeModel(modelID: "picked-model", providerID: "example", name: "Picked")
    let switched = OpenCodeModelRef(id: "switched-model", providerID: "example")
    let waiting = OpenCodeModelRef(id: "waiting-model", providerID: "example")
    var home = state()
    var voice = VoiceFeature.State(server: server, session: session("root"))
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.voiceCall.retarget = {}
      $0.voiceCall.updateInstructions = { _, _ in }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.modelPicked(picked))))
    await store.send(.sessionTapped("other"))
    #expect(store.state.sessionSnapshots["root"]?.pendingModel == picked.ref)
    await store.send(.sessionDetail(.presented(.voice(.presented(.delegate(.modelSwitched(sessionID: "root", switched)))))))
    await store.send(.sessionDetail(.presented(.voice(.presented(.delegate(.pickWaiting(sessionID: "new", waiting)))))))
    await store.send(.sessionDetail(.presented(.voice(.presented(.delegate(.modelSwitched(sessionID: "new", switched)))))))
    #expect(store.state.waitingPicks.isEmpty)
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.currentModel == switched)
    #expect(store.state.sessionDetail?.pendingModel == nil)
    await store.skipInFlightEffects()
  }

  /// A model a send applied reaches the list's copy of its session.
  @Test func anAppliedModelReachesTheList() async {
    let model = OpenCodeModelRef(id: "picked-model", providerID: "example")
    let store = TestStore(initialState: state()) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.modelApplied(sessionID: "root", model))))
    #expect(store.state.sessions.first { $0.id == "root" }?.model == model)
  }

  @Test func aPinnedRequestKeepsItsPinAcrossASwitch() async throws {
    var home = state()
    home.sessionDetail?.formRequests = [try form()]
    home.sessionDetail?.selectedRequestID = "permission"
    #expect(home.sessionDetail?.dockRequestID == "permission")
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    #expect(store.state.sessionSnapshots["root"]?.selectedRequest == "permission")
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.selectedRequestID == "permission")
    #expect(store.state.sessionDetail?.dockRequestID == "permission")
    await store.skipInFlightEffects()
  }

  @Test func aPinRestoresOnlyWhileItsRequestIsCached() async throws {
    var home = state()
    home.sessionDetail?.formRequests = [try form()]
    home.sessionDetail?.selectedRequestID = "permission"
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    // Off screen, the root stopped waiting: its cached requests and pin go.
    await store.send(.attentionRefreshed([]))
    #expect(store.state.sessionSnapshots["root"]?.selectedRequest == nil)
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.selectedRequestID == nil)
    await store.skipInFlightEffects()
  }

  @Test func aChildsPinSyncsToTheCachedRoot() async throws {
    var home = state()
    home.sessionDetail?.formRequests = [try form()]
    home.rememberSession()
    home.sessionDetail?.session = session("child", parent: "root")
    home.sessionDetail?.familyRootID = "root"
    home.sessionDetail?.selectedRequestID = "permission"
    home.rememberSession()
    #expect(home.sessionSnapshots["root"]?.selectedRequest == "permission")
  }

  @Test func deletingASubagentClearsItsCachedRequestsAndPin() async throws {
    var home = state()
    home.sessionDetail?.permissionRequests.append(.init(id: "child-permission", sessionID: "child", action: "shell", resources: ["ls"]))
    home.sessionDetail?.formRequests = [try form("child-form", owner: "child")]
    home.sessionDetail?.formAnswers["child-form"] = ["first": .string("Draft")]
    home.sessionDetail?.selectedRequestID = "child-permission"
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    // Cached while another session is open.
    await store.send(.sessionTapped("other"))
    #expect(store.state.sessionSnapshots["root"]?.selectedRequest == "child-permission")
    await store.send(.serverEvent(.sessionDeleted(sessionID: "child")))
    let cached = try #require(store.state.sessionSnapshots["root"])
    #expect(cached.permissions.map(\.id) == ["permission"])
    #expect(cached.forms.isEmpty)
    #expect(cached.formAnswers.isEmpty)
    #expect(cached.selectedRequest == nil)
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.dockRequestID == "permission")
    await store.skipInFlightEffects()
  }

  @Test func deletingAnUnlistedSubagentThatAsksReachesTheOpenSession() async throws {
    var home = state()
    // The child asked before the family read listed it.
    home.sessionDetail?.familySessions = [session("root")]
    home.sessionDetail?.permissionRequests.append(.init(id: "late-permission", sessionID: "late-child", action: "shell", resources: ["ls"]))
    home.sessionDetail?.selectedRequestID = "late-permission"
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.sessionDeleted(sessionID: "late-child")))
    await store.receive(\.sessionDetail.presented.familySessionDeleted)
    #expect(store.state.sessionDetail?.permissionRequests.map(\.id) == ["permission"])
    #expect(store.state.sessionDetail?.selectedRequestID == nil)
    await store.skipInFlightEffects()
  }

  @Test func deletedChildLeavesEveryCachedFamily() async {
    let store = TestStore(initialState: state()) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionTapped("other"))
    await store.send(.serverEvent(.sessionDeleted(sessionID: "child")))
    await store.send(.sessionTapped("root"))
    #expect(store.state.sessionDetail?.familySessions.map(\.id) == ["root"])
    #expect(store.state.sessionDetail?.activeSubagents.isEmpty == true)
    await store.skipInFlightEffects()
  }

  @Test func openingASubagentAndReturningKeepsTheParentsChrome() async {
    var home = state()
    home.sessionDetail?.familyTranscriptCache["child"] = []
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.getSession = { _, id in await self.session(id, parent: "root") }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.contextUsage = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.familyPicked("child"))))
    #expect(store.state.sessionSnapshots["root"]?.shells.count == 1)
    await store.send(.sessionDetail(.presented(.familyPicked("root"))))
    #expect(store.state.sessionDetail?.backgroundShells.count == 1)
    #expect(store.state.sessionDetail?.contextFraction == 0.8)
    await store.skipInFlightEffects()
  }

  @Test func catchUpAndItsPreviewUseTheSameCachedChrome() async {
    var home = state()
    defer { home.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    home.sessionDetail = home.makeDetail(for: session("other"), cachedItems: [])
    home.markUnreadLocally(session("root"))
    home.connectionStatus = .reconnecting
    home.lastKnownActivityDeadline = .distantFuture
    home.markReadLocally(session("other"))
    home.activeSessionIDs = []
    let preview = CatchUpPreviewStores().store(for: session("root"), in: home)
    #expect(preview.backgroundShells.count == 1)
    #expect(preview.contextFraction == 0.8)
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.catchUpTapped)
    #expect(store.state.sessionDetail?.session?.id == "root")
    #expect(store.state.sessionDetail?.backgroundShells.count == 1)
    #expect(store.state.sessionDetail?.contextFraction == 0.8)
    #expect(store.state.sessionDetail?.readsOnView == false)
    await store.skipInFlightEffects()
  }

  @Test func cacheIsBoundedAndDoesNotCrossDirectoriesOrServers() {
    var home = state()
    for index in 0..<12 {
      let next = session("session-\(index)")
      home.sessions.append(next)
      home.sessionDetail = home.makeDetail(for: next, cachedItems: [])
    }
    #expect(home.sessionSnapshots.count == HomeFeature.transcriptMemoryLimit)
    #expect(home.sessionSnapshots["root"] == nil)
    let current = home.sessionDetail!.session!
    home.rememberSession()
    var moved = current
    moved.directory = "/another-project"
    let detail = home.makeDetail(for: moved, cachedItems: [])
    #expect(detail.familyReadAt == nil)
    let fresh = HomeFeature.State(server: .init(url: "https://other.example", username: "", password: ""), snapshot: .init(projects: [], sessions: [current], activeSessionIDs: []))
    #expect(fresh.sessionSnapshots.isEmpty)
  }

  @Test(arguments: [2.0, 6.0])
  func recentFamilyAndModelCatalogAreReusedButShellsAlwaysRelist(age: TimeInterval) async {
    var home = state()
    home.sessionDetail?.familyReadAt = Date(timeIntervalSince1970: 100)
    home.sessionDetail = home.makeDetail(for: session("other"), cachedItems: [])
    var detail = home.makeDetail(for: session("root"), cachedItems: [])
    detail.initialTranscriptIsFresh = true
    let families = LockIsolated(0), shells = LockIsolated(0)
    let store = TestStore(initialState: detail) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100 + age)
      $0.dictation.prepare = {}
      $0.openCodeClient.sessionFamily = { _, root in
        families.withValue { $0 += 1 }
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, directory in
        #expect(directory == "/project")
        shells.withValue { $0 += 1 }
        return []
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in
        Issue.record("A warm visit must reuse the catalog")
        return .init(models: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.firstContentFrameRendered)
    await store.receive(\.shellsResponse)
    if age >= 5 { await store.receive(\.familyResponse) }
    #expect(families.value == (age < 5 ? 0 : 1))
    #expect(shells.value == 1)
    await store.skipInFlightEffects()
  }

  @Test func catchUpOrASidebarTakingOverTheOpenDrawerLetsNoticesShowAgain() async {
    var home = state()
    defer { home.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    home.sessionDetail = home.makeDetail(for: session("other"), cachedItems: [])
    home.markUnreadLocally(session("root"))
    home.markReadLocally(session("other"))
    home.activeSessionIDs = []
    home.isDrawerOpen = true
    let store = TestStore(initialState: home) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.catchUpTapped)
    #expect(store.state.catchUp != nil)
    #expect(!store.state.isDrawerOpen, "Catch Up closes the drawer without it arriving shut")
    await store.skipInFlightEffects()

    let sidebar = TestStore(initialState: HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))) {
      HomeFeature()
    }
    await sidebar.send(.sessionDrawerArrived(isOpen: true)) { $0.isDrawerOpen = true }
    await sidebar.send(.drawerLabelAvailabilityChanged(false)) {
      $0.showsDrawerLabel = false
      $0.isDrawerOpen = false
    }
  }
}
