import AVFoundation
import ComposableArchitecture
import Foundation
import Speech
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  @Test
  func sendingWhileRunningQueuesOptimisticallyAndSurvivesStalePolls() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [.userText(id: "m1", text: "first")])
    state.isExternallyActive = true
    state.draft = "second"
    let localID = "msg_00000000000100000000000000"

    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      // Hold the send open so the poll below is genuinely stale.
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, messageID, delivery in
        #expect(messageID == localID)
        #expect(delivery == .steer)
        try? await Task.sleep(for: .milliseconds(400))
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [.userText(id: "m1", text: "first")] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Not promoted") }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [OpenCodePendingInput(id: localID, text: "second")] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped) {
      $0.optimisticPromptIDs = [localID]
      // Mid-run sends render as pending from the start, below Working, and
      // a steering one flies off the composer into its dim bubble.
      $0.items = [.userText(id: "m1", text: "first")]
      $0.queuedInputs = [OpenCodePendingInput(id: localID, text: "second")]
      $0.lastSentItemID = localID
      $0.sendGeneration = 1
    }
    // A poll that predates the server's admission must not blink the row out.
    await store.send(.pendingInputsResponse(sessionID: "ses_1", []))
    #expect(store.state.queuedInputs.map(\.text) == ["second"])
    await store.receive(\.promptAdmitted, timeout: .seconds(2)) {
      $0.promptStates[localID]?.admission = .admitted
    }
    #expect(!store.state.isSubmittingPrompt)
    // A read that started before admission can complete afterwards. Admission
    // alone does not retire the client-ID row.
    await store.send(.pendingInputsResponse(sessionID: "ses_1", []))
    #expect(store.state.queuedInputs.map(\.id) == [localID])
    // The server's echo retires the optimistic row.
    await store.send(.pendingInputsResponse(sessionID: "ses_1", [OpenCodePendingInput(id: localID, text: "second")])) {
      $0.queuedInputs = [OpenCodePendingInput(id: localID, text: "second")]
    }
    await store.finish(timeout: .seconds(2))
  }

  @Test
  func queuedSendWithImagesKeepsImagesThroughEchoAndPromotion() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let data = Data([1, 2, 3])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [], isRunning: true)
    state.draft = "Look"
    state.pendingAttachments = [.init(data: data, mime: "image/png")]
    let messageID = "msg_00000000000100000000000000"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in try? await Task.sleep(for: .seconds(10)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    #expect(store.state.queuedInputs.map(\.id) == [messageID])
    #expect(store.state.queuedInputRows.first?.images.map(\.data) == [data])

    await store.send(.pendingInputsResponse(
      sessionID: session.id,
      [OpenCodePendingInput(id: messageID, text: "Look")]
    ))
    #expect(store.state.queuedInputRows.first?.images.map(\.data) == [data])

    let promoted: [OpenCodeTranscriptItem] = [
      .userImages(id: "\(messageID)-images", images: [.init(id: "server-image", data: data)]),
      .userText(id: messageID, text: "Look"),
    ]
    await store.send(.transcriptResponse(sessionID: session.id, .success(promoted)))
    #expect(store.state.items == promoted)
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.queuedInputImages.isEmpty)

    // A pre-promotion inbox response landing late cannot resurrect the row.
    await store.send(.pendingInputsResponse(
      sessionID: session.id,
      [OpenCodePendingInput(id: messageID, text: "Look")]
    ))
    #expect(store.state.queuedInputs.isEmpty)

    await store.send(.promptAdmitted(sessionID: session.id, messageID: messageID, requestEpoch: 1))
    await store.send(.pendingInputsResponse(sessionID: session.id, []))
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.queuedInputImages.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func sendingMessageDeliversPromptAndLoadsReply() async {
    let replied: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_00000000000100000000000000", text: "hello"),
      .assistantMarkdown(id: "m2-0", blocks: OpenCodeMarkdownBlock.blocks(from: "hi!")),
    ]

    let session = testSession()
    let store = TestStore(initialState: makeState(session: session, draft: "hello")) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, sessionID, text, _, _, messageID, _ in
        #expect(sessionID == "ses_1")
        #expect(text == "hello")
        #expect(messageID == "msg_00000000000100000000000000")
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in replied }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }

    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    #expect(store.state.isSubmittingPrompt)
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: "msg_00000000000100000000000000", requestEpoch: 1)) {
      $0.promptStates["msg_00000000000100000000000000"]?.admission = .admitted
    }
    #expect(!store.state.isSubmittingPrompt)
    await store.receive(.replyCompleted(sessionID: "ses_1"))
    await store.receive(.externalRunStateChanged(isRunning: false)) {
      $0.isAwaitingReply = false
      $0.runWorkGeneration = 2
      // Nothing new yet: Working waits for the settlement read.
      $0.workingRun.counter = 2
      $0.workingRun.finale = .init(id: 2, kind: .pending, turn: "msg_00000000000100000000000000")
    }
    await store.receive(.refreshRequested(.runState)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .runState)
    }
    await store.receive(\.refreshResponse) {
      $0.refresh = nil
      $0.initialTranscriptIsFresh = true
      $0.optimisticPromptIDs = []
      $0.promptStates = [:]
      $0.promotedPromptIDs = ["msg_00000000000100000000000000"]
      $0.items = replied
      // The read brought the reply: Done.
      $0.workingRun.counter = 3
      $0.workingRun.finale = .init(id: 3, kind: .done, turn: "msg_00000000000100000000000000")
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_1", items: replied))
  }

  @Test func queueIsOneShotAndTheNextSendSteers() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    var state = makeState(session: testSession(id: "ses_root", title: "Root"))
    state.isExternallyActive = true
    state.draft = "Do this afterwards"
    let deliveries = LockIsolated<[OpenCodeDelivery]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, delivery in
        deliveries.withValue { $0.append(delivery) }
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(60)) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queueTapped)
    #expect(store.state.queuedInputs.last?.delivery == .queue)
    // Queued or steering, a send flies from the composer: into the pill, or its dim bubble.
    #expect(store.state.lastSentItemID == store.state.queuedInputs.last?.id)
    #expect(store.state.sendGeneration == 1)
    await store.receive(\.promptAdmitted)
    await store.send(\.binding.draft, "Actually, use this approach\n")
    await store.send(.returnKeyTapped)
    await store.receive(\.sendTapped)
    #expect(store.state.queuedInputs.last?.delivery == .steer)
    #expect(store.state.lastSentItemID == store.state.queuedInputs.last?.id)
    #expect(store.state.sendGeneration == 2)
    await store.receive(\.promptAdmitted)
    #expect(deliveries.value == [.queue, .steer])
    await store.skipInFlightEffects()
  }

  @Test
  func acceptedPromptWithLostResponseReconcilesSameClientID() async {
    let session = testSession()
    let messageID = "msg_00000000000100000000000000"
    let echoed: [OpenCodeTranscriptItem] = [.userText(id: messageID, text: "hello")]
    let store = TestStore(initialState: makeState(session: session, draft: "hello")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "The response was lost.")
      }
      $0.openCodeClient.message = { _, _, id in
        #expect(id == messageID)
        return echoed
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in echoed }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    await store.receive(.promptAdmitted(sessionID: session.id, messageID: messageID, requestEpoch: 1))
    await store.receive(.replyCompleted(sessionID: session.id))
    await store.receive(\.refreshResponse)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.failedSends.isEmpty)
  }

  @Test
  func firstSendInDraftCreatesSessionThenDelivers() async {
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo", updatedAt: Date(timeIntervalSince1970: 2_000))
    let replied: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_00000000000100000000000000", text: "hello"),
      .assistantMarkdown(id: "m2-0", blocks: OpenCodeMarkdownBlock.blocks(from: "hi!")),
    ]

    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.draft = "hello"

    let store = TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.createSession = { _, directory, _ in
        #expect(directory == "/tmp/demo")
        return created
      }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, sessionID, text, _, _, _, _ in
        #expect(sessionID == "ses_new")
        #expect(text == "hello")
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in replied }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped) {
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.draft = ""
      $0.isAwaitingReply = true
      $0.items = [.userText(id: "msg_00000000000100000000000000", text: "hello")]
      $0.lastSentItemID = "msg_00000000000100000000000000"
      $0.sendGeneration = 1
    }
    await store.receive(\.sessionCreated) {
      $0.session = created
    }
    await store.receive(.replyCompleted(sessionID: "ses_new"))
    await store.receive(.externalRunStateChanged(isRunning: false)) {
      $0.isAwaitingReply = false
    }
    await store.receive(\.refreshResponse) {
      $0.items = replied
    }
    await store.skipInFlightEffects()
  }

  // MARK: Working line

  func workingRunStore(_ state: SessionFeature.State, transcript: [OpenCodeTranscriptItem] = []) -> TestStoreOf<SessionFeature> {
    let session = state.session ?? testSession()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in transcript }
      $0.openCodeClient.message = { _, _, _ in transcript }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// The view's `onChange` ran after `body`, so the first frame after a run's
  /// end dropped Working and showed the reply's end, then swapped back for
  /// the finale. The reducer records both in the action that flips the run.
  @Test(arguments: [false, true])
  func aRunsStartAndEndReachTheWorkingLineInTheSameAction(fails: Bool) async {
    let session = testSession()
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "Check")
    var answered: [OpenCodeTranscriptItem] = [user, .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Checked"))]
    if fails { answered.append(.info(id: "msg_reply-error", text: "Run failed: ProviderError — overloaded")) }
    let store = workingRunStore(makeState(session: session, cachedItems: [user]), transcript: answered)

    await store.send(.externalRunStateChanged(isRunning: true))
    #expect(store.state.workingRun.startID == 1, "Starting Up from the run's first frame")
    #expect(store.state.workingRun.key == session.id)
    await store.send(.workingRunElapsed(1))
    #expect(store.state.workingRun.startID == nil)
    await store.send(.transcriptResponse(sessionID: session.id, .success(answered)))

    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.workingRun.finale == WorkingRun.Finale(id: 2, kind: fails ? .failed : .done, turn: user.id), "The finale from the run's last frame")
    // The run's own last events mark it running again for a moment: the flash plays on.
    await store.send(.contentBatch(sessionID: session.id, events: [.textEnded(messageID: "msg_reply", ordinal: 0, text: "Checked")]))
    #expect(store.state.isRunning)
    #expect(store.state.workingRun.finale?.id == 2)
    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.workingRun.finale?.id == 2)
    await store.send(.workingRunElapsed(2))
    #expect(store.state.workingRun.finale == nil, "Played once; a remount doesn't replay it")
  }

  @Test
  func stoppingARunLeavesNoFinale() async {
    let session = testSession()
    let answered: [OpenCodeTranscriptItem] = [.userText(id: "msg_user", text: "Check"), .assistantMarkdown(id: "msg_reply-text-0", blocks: [])]
    let store = workingRunStore(makeState(session: session, cachedItems: [answered[0]]), transcript: answered)
    store.dependencies.openCodeClient.interrupt = { _, _ in true }
    // The stream reports the end before any read of Stop's own.
    store.dependencies.openCodeClient.isSessionActive = { _, _ in try? await Task.sleep(for: .seconds(60)); return true }
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.send(.transcriptResponse(sessionID: session.id, .success(answered)))
    await store.send(.interruptTapped)
    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.workingRun.finale == nil)
  }

  /// Home swaps details under one `SessionView`, and each detail numbers its
  /// runs from 1, so a token from the number alone collided: the next
  /// session's Starting Up and finale read the last one's times and skipped.
  @Test
  func twoSessionsInARowEachGetStartingUpAndAFinale() async {
    let first = testSession(id: "ses_a", title: "A")
    let second = testSession(id: "ses_b", title: "B")
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
    var tokens: [Set<String>] = []
    func run(_ detail: SessionFeature.State, session: OpenCodeSession) async -> SessionFeature.State {
      let user = OpenCodeTranscriptItem.userText(id: "msg_user_\(session.id)", text: "Check")
      let answered = [user, .assistantMarkdown(id: "msg_reply_\(session.id)-text-0", blocks: [])]
      var detail = detail
      detail.items = [user]
      let store = workingRunStore(detail, transcript: answered)
      await store.send(.externalRunStateChanged(isRunning: true))
      let start = store.state.workingRun.startID
      #expect(start != nil, "\(session.title): Starting Up")
      await store.send(.transcriptResponse(sessionID: session.id, .success(answered)))
      await store.send(.externalRunStateChanged(isRunning: false))
      let finale = store.state.workingRun.finale
      #expect(finale?.kind == .done, "\(session.title): a finale")
      tokens.append(Set([start, finale?.id].compactMap { $0 }.map { WorkingRun.token(navigationID: store.state.navigationID, id: $0) }))
      return store.state
    }

    home.sessionDetail = home.makeDetail(for: first, cachedItems: [])
    home.sessionDetail = await run(home.sessionDetail!, session: first)
    home.sessionDetail = home.makeDetail(for: second, cachedItems: [])
    home.sessionDetail = await run(home.sessionDetail!, session: second)
    #expect(tokens[0].isDisjoint(with: tokens[1]), "Each session's runs time themselves")

    // A call keeps the detail's identity across the switch; the numbers carry on.
    home.sessionDetail?.voice = VoiceFeature.State(server: testServer, session: second)
    let kept = home.sessionDetail!.navigationID
    home.sessionDetail = home.makeDetail(for: first, cachedItems: [])
    #expect(home.sessionDetail?.navigationID == kept)
    home.sessionDetail?.voice = nil
    _ = await run(home.sessionDetail!, session: first)
    #expect(tokens[2].isDisjoint(with: tokens[1]), "A detail that kept its identity still names new runs")
  }

  /// A queued message is delivered as the last run ends: the server starts
  /// its run before the message is in the transcript, during the flash. That
  /// is a new run, not the last one's trailing events.
  @Test
  func aQueuedMessageDeliveredDuringTheFinaleStartsANewWorkingLine() async {
    let session = testSession()
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "Check")
    let answered: [OpenCodeTranscriptItem] = [user, .assistantMarkdown(id: "msg_reply-text-0", blocks: [])]
    let store = workingRunStore(makeState(session: session, cachedItems: [user]), transcript: answered)
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.send(.transcriptResponse(sessionID: session.id, .success(answered)))
    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.workingRun.finale?.kind == .done)

    // `execution.started` for the queued message.
    await store.send(.externalRunStateChanged(isRunning: true))
    #expect(store.state.workingRun.finale == nil, "The new run's Working")
    #expect(store.state.workingRun.startID == 3)
    await store.send(.externalRunStateChanged(isRunning: false))

    // Or its first step's events arrive first.
    await store.send(.contentBatch(sessionID: session.id, events: [.stepStarted(messageID: "msg_next")]))
    #expect(store.state.isRunning)
    #expect(store.state.workingRun.finale == nil)
    #expect(store.state.workingRun.startID != nil)
  }

  /// The run's own trailing events kept the flash, then its message landed:
  /// it was a new run all along, so its Working starts then.
  @Test
  func aNewMessageDuringTheFlashStartsItsRun() async {
    let session = testSession()
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "Check")
    let answered: [OpenCodeTranscriptItem] = [user, .assistantMarkdown(id: "msg_reply-text-0", blocks: [])]
    let store = workingRunStore(makeState(session: session, cachedItems: [user]), transcript: answered)
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.send(.transcriptResponse(sessionID: session.id, .success(answered)))
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.send(.contentBatch(sessionID: session.id, events: [.textEnded(messageID: "msg_reply", ordinal: 0, text: "")]))
    #expect(store.state.workingRun.finale?.kind == .done)
    await store.send(.transcriptResponse(sessionID: session.id, .success(answered + [.userText(id: "msg_next", text: "Next")])))
    #expect(store.state.workingRun.finale == nil)
    #expect(store.state.workingRun.startID != nil)
  }

  /// A provider error before any text arrives only with the settlement read
  /// after the run ends: the line waits for it, then flashes Failed.
  @Test
  func aRunThatFailsBeforeStreamingFlashesFailedAfterTheRefresh() async {
    let session = testSession()
    let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "Check")
    let store = workingRunStore(makeState(session: session, cachedItems: [user]), transcript: [user])
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.send(.externalRunStateChanged(isRunning: false))
    let pending = store.state.workingRun.finale
    #expect(pending?.kind == .pending, "Working holds for the settlement read")
    await store.send(.transcriptResponse(sessionID: session.id, .success([user, .info(id: "msg_reply-error", text: "Run failed: ProviderError — overloaded")])))
    #expect(store.state.workingRun.finale?.kind == .failed)
    #expect(store.state.workingRun.finale?.id != pending?.id, "The flash is timed from the read")

    // Nothing came: the wait ends on its own, with no flash.
    let quiet = workingRunStore(makeState(session: session, cachedItems: [user]), transcript: [user])
    await quiet.send(.externalRunStateChanged(isRunning: true))
    await quiet.send(.externalRunStateChanged(isRunning: false))
    let waiting = quiet.state.workingRun.finale
    #expect(waiting?.kind == .pending)
    await quiet.send(.workingRunElapsed(waiting?.id ?? 0))
    #expect(quiet.state.workingRun.finale == nil)
  }

  /// The first send creates the session, which remounts the transcript: the
  /// run keeps the start the line saw and the draft's orb.
  @Test
  func aDraftsFirstRunKeepsItsStartAndOrbWhenItsSessionArrives() async {
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo")
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.draft = "hello"
    let store = workingRunStore(state)
    store.dependencies.openCodeClient.createSession = { _, _, _ in created }
    store.dependencies.openCodeClient.getSession = { _, _ in created }
    store.dependencies.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
    store.dependencies.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }

    await store.send(.sendTapped)
    #expect(store.state.workingRun.startID == 1)
    let orb = store.state.workingOrbKey
    await store.receive(\.sessionCreated)
    #expect(store.state.session?.id == created.id)
    #expect(store.state.workingRun.startID == 1, "The start survives the session arriving")
    #expect(store.state.workingOrbKey == orb, "The orb keeps its cache key")
    await store.skipReceivedActions()
    await store.skipInFlightEffects()
  }

  /// A send that fails, or is cancelled before the server admits it, ran no
  /// turn: no green Done, and no wait for a settlement read.
  @Test
  func aFailedOrCancelledSendLeavesNoFinale() async {
    let session = testSession()
    let earlier: [OpenCodeTranscriptItem] = [.userText(id: "msg_0", text: "Earlier"), .assistantMarkdown(id: "msg_0r-text-0", blocks: [])]
    let failing = failedSendStore(makeState(session: session, cachedItems: earlier, draft: "hello"), attempts: .init([])) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP 500.", statusCode: 500)
    }
    failing.exhaustivity = .off(showSkippedAssertions: false)
    await failing.send(.sendTapped)
    #expect(failing.state.workingRun.startID == 1)
    await failing.receive(\.promptFailed)
    #expect(!failing.state.isRunning)
    #expect(failing.state.workingRun.finale == nil)

    // Cancelled: its bubble leaves, and the last turn is the earlier, answered one.
    let sent = earlier + [.userText(id: "msg_1", text: "hello")]
    var run = WorkingRun()
    let idle = WorkingRun.Signal(sessionID: session.id, isRunning: false, isInterrupting: false, items: earlier)
    let running = WorkingRun.Signal(sessionID: session.id, isRunning: true, isInterrupting: false, items: sent)
    run.update(from: idle, to: running, items: sent, failedSends: [])
    run.update(from: running, to: idle, items: earlier, failedSends: [])
    #expect(run.finale == nil)
  }

  /// Like the V2 TUI and desktop app, picking a model (or its reasoning
  /// level) only changes the composer; the next send applies it, just
  /// before its prompt, and later sends have nothing to apply.
  @Test
  func pickingAModelWaitsForTheNextSend() async {
    let session = testSession(
      directory: "/tmp/demo",
      model: OpenCodeModelRef(id: "ling-3.0-tiny-free", providerID: "opencode")
    )
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank", variants: ["high"])
    let high = fast.ref(variant: "high")
    let calls = LockIsolated<[String]>([])

    let store = TestStore(initialState: makeState(session: session, draft: "first")) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.modelCatalog = { _, directory in
        #expect(directory == "/tmp/demo")
        return OpenCodeModelCatalog(models: [fast], defaultModel: nil)
      }
      $0.openCodeClient.switchModel = { _, sessionID, ref in
        calls.withValue { $0.append("model \(sessionID) \(ref.id) \(ref.variant ?? "-")") }
      }
      $0.openCodeClient.sendPrompt = { _, sessionID, text, _, _, _, _ in
        calls.withValue { $0.append("prompt \(sessionID) \(text)") }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }

    // The persisted model remains identifiable while its friendly name loads.
    #expect(store.state.currentModelName == "Ling 3.0 Tiny Free")

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [fast]
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [fast]) }
    }
    await store.send(.modelPicked(fast)) {
      $0.currentModel = fast.ref
      $0.pendingModel = fast.ref
      $0.activePicker = nil
    }
    await store.send(.variantPicked("high")) {
      $0.currentModel = high
      $0.pendingModel = high
    }
    // The composer shows the pick; the server hasn't heard of it.
    #expect(store.state.currentModelLabel == "Fast Frank · High")
    #expect(calls.value.isEmpty)

    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    #expect(store.state.pendingModel == high, "It waits until the server admits the send")
    await store.receive(\.modelApplied)
    #expect(store.state.pendingModel == nil)
    #expect(store.state.session?.model == high)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["model ses_1 fast-frank high", "prompt ses_1 first"])

    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("second")))
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value.suffix(1) == ["prompt ses_1 second"], "Nothing new to apply")
    #expect(store.state.currentModel == high)
    await store.skipInFlightEffects()
  }

  /// A pick waits until a send the server admits carries it: a failed send
  /// leaves it waiting, and Retry takes the composer's model as it is then.
  @Test
  func aPickWaitsUntilASendCarryingItIsAdmitted() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let slow = OpenCodeModel(modelID: "slow-sam", providerID: "opencode", name: "Slow Sam")
    let switched = LockIsolated<[String]>([])
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = failedSendStore(makeState(session: testSession(), draft: "hello"), attempts: attempts) { count throws(OpenCodeClientError) in
      if count == 1 { throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400) }
    }
    store.dependencies.openCodeClient.switchModel = { _, _, ref in switched.withValue { $0.append(ref.id) } }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.modelPicked(fast))
    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    #expect(store.state.pendingModel == fast.ref, "Still waiting")

    // Picked again before Retry: the retry carries the new pick.
    await store.send(.modelPicked(slow))
    await store.send(.failedSendRetryTapped(Self.sentID))
    await store.receive(\.modelApplied)
    await store.receive(\.promptAdmitted)
    #expect(switched.value == ["fast-frank", "slow-sam"])
    #expect(store.state.pendingModel == nil)
    #expect(store.state.currentModel == slow.ref)
    await store.skipInFlightEffects()
  }
}
