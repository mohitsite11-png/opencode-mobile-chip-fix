import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  /// A queued message stays parked after Stop: once the server says nothing
  /// runs, it no longer holds Working up.
  @Test
  func aParkedQueuedMessageNeverHoldsWorking() async {
    let clock = TestClock()
    let session = testSession()
    var state = makeState(session: session, isRunning: true)
    state.isAwaitingReply = true
    let queued = OpenCodePendingInput(id: "msg_queued", text: "Then deploy", delivery: .queue)
    state.queuedInputs = [queued]
    state.promptStates["msg_queued"] = .init(requestEpoch: 1, admission: .admitted)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.runEndCheck = true
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [queued] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.isRunning, "The next run may still take it")
    await settleEffects()
    await clock.advance(by: .milliseconds(1500))
    await store.receive(.runStateRead(sessionID: session.id, generation: 1, isActive: false)) { $0.isAwaitingReply = false }
    #expect(!store.state.isRunning, "Not stuck on Working")
    await store.skipReceivedActions(strict: false)
    #expect(await eventually { store.state.queuedInputs.map(\.id) == ["msg_queued"] }, "Still parked in the pill")
    await store.skipInFlightEffects(strict: false)
  }

  /// The next run starts before the read: nothing changes.
  @Test
  func aRunEndCheckIsCancelledByTheNextRun() async {
    let clock = TestClock()
    let reads = LockIsolated(0)
    let session = testSession()
    var state = makeState(session: session, isRunning: true)
    state.isAwaitingReply = true
    state.queuedInputs = [.init(id: "msg_steer", text: "Use staging", delivery: .steer)]
    state.promptStates["msg_steer"] = .init(requestEpoch: 1, admission: .admitted)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.runEndCheck = true
      $0.openCodeClient.isSessionActive = { _, _ in reads.withValue { $0 += 1 }; return false }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.externalRunStateChanged(isRunning: false))
    await settleEffects()
    await store.send(.externalRunStateChanged(isRunning: true))
    await settleEffects()
    await clock.advance(by: .seconds(3))
    await settleEffects()
    #expect(reads.value == 0)
    #expect(store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  /// A steering message left behind by a run that ended (an older server,
  /// a provider failure) offers Send Now: it goes by way of the queue, as the
  /// server refuses steering a steering message, and wakes the session.
  @Test
  func sendNowOnAStrandedSteerWakesTheSession() async {
    let changes = LockIsolated<[OpenCodeDelivery]>([])
    let session = testSession()
    var state = makeState(session: session)
    state.queuedInputs = [.init(id: "msg_steer", text: "Use staging", delivery: .steer)]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.setPendingInputDelivery = { _, sessionID, id, delivery in
        #expect(sessionID == session.id && id == "msg_steer")
        changes.withValue { $0.append(delivery) }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    #expect(!store.state.isRunning)
    await store.send(.pendingInputSendNowTapped("msg_steer")) { $0.isAwaitingReply = true }
    #expect(store.state.isRunning, "Working at once")
    await store.receive(.runStateRead(sessionID: session.id, generation: 1, isActive: true))
    #expect(changes.value == [.queue, .steer])
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func sendNowOnAStrandedSteerThatFailsSaysSo() async {
    let session = testSession()
    var state = makeState(session: session)
    state.queuedInputs = [.init(id: "msg_steer", text: "Use staging", delivery: .steer)]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.setPendingInputDelivery = { (_, _, _, _) throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [.init(id: "msg_steer", text: "Use staging", delivery: .steer)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pendingInputSendNowTapped("msg_steer"))
    await store.receive(\.strandedSteerSendFailed) { $0.isAwaitingReply = false }
    #expect(store.state.items.last == .info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t send the pending message now: Offline"))
    #expect(!store.state.isRunning)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func subagentPermissionRepliesToOwner() async throws {
    let permission = try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
    {"id":"per_1","sessionID":"ses_child","action":"shell","resources":["git status"],
     "source":{"type":"tool","messageID":"msg_1","id":"call_1"}}
    """#.utf8))
    let root = testSession(id: "ses_root", title: "Root", directory: "/tmp/demo")
    let child = testSession(id: "ses_child", title: "Child", directory: "/tmp/demo", parentID: root.id)
    var state = makeState(session: root, hasRenderedFirstContentFrame: false)
    state.familySessions = [root, child]
    let store = TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.replyPermission = { _, sessionID, requestID, reply, message in
        #expect(sessionID == "ses_child")
        #expect(requestID == "per_1")
        #expect(reply == .once)
        #expect(message == nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }

    await store.send(.pendingRequestsResponse(sessionID: root.id, .success(.init(
      permissions: [permission], forms: []
    )))) {
      $0.requestArrivalsAreLive = true
      // The subagent's request docks; nothing opens on its own.
      $0.permissionRequests = [permission]
      // The composer becomes the answer, its message parked.
      $0.parkedComposer = .init()
      $0.answerShownTarget = permission.id
    }
    #expect(store.state.dockRequestID == permission.id)
    await store.send(.permissionReplyTapped(permission.id, .once)) {
      $0.respondingRequestIDs = [permission.id]
    }
    await store.receive(.requestResponseFinished(sessionID: "ses_child", requestID: permission.id, nil)) {
      $0.respondingRequestIDs = []
      $0.completedRequestIDs = [permission.id]
      $0.permissionRequests = []
      $0.parkedComposer = nil
      $0.answerShownTarget = nil
    }
    await store.receive(.pendingRequestsResponse(sessionID: root.id, .success(.init(
      permissions: [], forms: []
    ))))
  }

  @Test
  func formsInitializeDefaultsAndSubmitActiveAnswers() async throws {
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
    {"id":"frm_1","sessionID":"ses_1","title":"Deploy","fields":[
      {"key":"confirm","type":"boolean","title":"Confirm","required":true,"default":true},
      {"key":"note","type":"string","title":"Note","required":true,"when":[{"key":"confirm","op":"eq","value":true}]}
    ]}
    """#.utf8))
    let session = testSession(directory: "/tmp/demo")
    let store = TestStore(initialState: makeState(session: session, hasRenderedFirstContentFrame: false)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        #expect(sessionID == "ses_1")
        #expect(formID == "frm_1")
        #expect(answer == ["confirm": .boolean(true), "note": .string("Ship it")])
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }

    await store.send(.pendingRequestsResponse(sessionID: "ses_1", .success(.init(permissions: [], forms: [form])))) {
      $0.requestArrivalsAreLive = true
      $0.formRequests = [form]
      $0.formAnswers[form.id] = ["confirm": .boolean(true)]
      $0.parkedComposer = .init()
      $0.answerShownTarget = form.id
    }
    await store.send(.formSubmitTapped(form.id)) {
      $0.requestErrors[form.id] = "Required"
      $0.questionPageIndices[form.id] = 1
    }
    await store.send(.formValueChanged(formID: form.id, key: "note", value: .string("Ship it"))) {
      $0.formAnswers[form.id]?["note"] = .string("Ship it")
      $0.requestErrors[form.id] = nil
    }
    await store.send(.formSubmitTapped(form.id)) {
      $0.respondingRequestIDs = [form.id]
    }
    await store.receive(.requestResponseFinished(sessionID: "ses_1", requestID: "frm_1", nil)) {
      $0.respondingRequestIDs = []
      $0.formRequests = []
      $0.formAnswers = [:]
      $0.completedRequestIDs = [form.id]
      $0.questionPageIndices = [:]
      $0.parkedComposer = nil
      $0.answerShownTarget = nil
    }
    await store.receive(.pendingRequestsResponse(sessionID: "ses_1", .success(.init(permissions: [], forms: []))))
  }

  @Test
  func childOwnedRequestResponseIsAppliedBeforeFamilyDiscoveryFinishes() async throws {
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
    {"id":"frm_child","sessionID":"child","title":"Question","fields":[
      {"key":"answer","type":"string","required":true}
    ]}
    """#.utf8))
    let root = testSession(id: "root", title: "Root")
    var state = makeState(session: root, hasRenderedFirstContentFrame: false)
    state.formRequests = [form]
    state.formAnswers[form.id] = ["answer": .string("Ready")]
    state.selectedRequestID = form.id
    state.activePicker = .requests
    let reply = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, _ throws(OpenCodeClientError) in
        for await _ in reply.stream { break }
        throw OpenCodeClientError(message: "HTTP 503")
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.formSubmitTapped(form.id)) {
      $0.respondingRequestIDs = [form.id]
    }
    await store.send(.pendingRequestsResponse(sessionID: root.id, .success(.init(permissions: [], forms: []))))
    #expect(store.state.formRequests == [form])
    #expect(store.state.formAnswers[form.id] == ["answer": .string("Ready")])
    reply.continuation.yield()
    reply.continuation.finish()
    await store.receive(.requestResponseFinished(sessionID: "child", requestID: form.id, OpenCodeClientError(message: "HTTP 503"))) {
      $0.respondingRequestIDs = []
      $0.requestErrors[form.id] = "HTTP 503"
      $0.requestDock.requestFailures = [form.id: .reply]
    }
    await store.send(.pendingRequestsResponse(sessionID: root.id, .success(.init(permissions: [], forms: []))))
    #expect(store.state.formRequests == [form])
    #expect(store.state.formAnswers[form.id] == ["answer": .string("Ready")])
    #expect(store.state.activePicker == .requests)
  }

  @Test
  func sessionFamilyTracksSubagentsAndSwitchesCachedTranscripts() async {
    let root = testSession(id: "ses_root", title: "Root", directory: "/tmp/demo")
    let child = testSession(id: "ses_child", title: "Inspect API", directory: "/tmp/demo", parentID: root.id, agent: "explore")
    var state = makeState(session: root, cachedItems: [.userText(id: "root", text: "Root")])
    state.familyTranscriptCache[child.id] = [.userText(id: "child", text: "Child")]
    state.draft = "Unsent root work"
    state.queuedInputs = [OpenCodePendingInput(id: "msg_queued", text: "Look")]
    state.queuedInputImages["msg_queued"] = [OpenCodeImageAttachment(id: "img", data: Data([1]))]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      // Inbox reads never land, so only the switch itself can clear queued rows.
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyResponse(.success(.init(sessions: [root, child], activeSessionIDs: [child.id])))) {
      $0.familySessions = [root, child]
      $0.activeFamilySessionIDs = [child.id]
    }
    await store.send(.familyResponse(.success(.init(sessions: [root], activeSessionIDs: [child.id]))))
    #expect(store.state.familySessions == [root, child])
    await store.send(.familyPicked(child.id))
    #expect(store.state.session == child)
    #expect(store.state.items == [.userText(id: "child", text: "Child")])
    #expect(store.state.isExternallyActive)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.queuedInputImages.isEmpty)
    await store.send(.transcriptResponse(sessionID: root.id, .success([.userText(id: "late", text: "Late root")])))
    #expect(store.state.items == [.userText(id: "child", text: "Child")])
    await store.send(.promptFailed(
      sessionID: root.id,
      OpenCodeClientError(message: "Late failure"),
      .init(messageID: "msg_root", text: "Root prompt", attachments: [], requestEpoch: 1)
    ))
    #expect(store.state.draft.isEmpty)
    await store.send(.familyPicked(root.id))
    #expect(store.state.items == [.userText(id: "root", text: "Root")])
    #expect(store.state.draft == "Unsent root work")
    await store.skipInFlightEffects()
  }

  @Test
  func familySwitchNeverEvictsTheIncomingTranscript() async {
    let root = testSession(id: "ses_root", title: "Root")
    let children = (0..<8).map { testSession(id: "ses_child\($0)", title: "Child \($0)", parentID: root.id) }
    // Caching the outgoing root overfills the cache, so every switch evicts
    // one child. Whichever child that is, it must not be the one opened.
    for target in children {
      var state = makeState(session: root, cachedItems: [.userText(id: "root", text: "Root")])
      state.familySessions = [root] + children
      for child in children {
        state.familyTranscriptCache[child.id] = [.userText(id: child.id, text: child.title)]
      }
      let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
        $0.openCodeClient.getSession = { _, id in ([root] + children).first { $0.id == id } ?? root }
        $0.openCodeClient.transcript = { _, _, _ in [] }
        $0.openCodeClient.runningShells = { _, _ in [] }
        $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
        $0.openCodeClient.pendingInputs = { _, _ in [] }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.familyPicked(target.id))
      #expect(store.state.items == [.userText(id: target.id, text: target.title)])
      await store.skipInFlightEffects()
    }
  }

  @Test
  func draftWithoutProjectOpensPickerWithoutLosingText() async {
    var state = SessionFeature.State(server: testServer, draftProject: nil, projects: [])
    state.draft = "Keep this"
    let store = TestStore(initialState: state) { SessionFeature() }

    await store.send(.sendTapped) {
      $0.activePicker = .project
      $0.folderBrowser = FolderBrowserFeature.State(server: testServer)
    }
    #expect(store.state.draft == "Keep this")
    #expect(store.state.items.isEmpty)
  }

  @Test
  func lateInboxCannotDuplicateAnAuthoritativeUserBubble() async {
    var state = makeState(
      session: testSession(directory: "/tmp/demo", updatedAt: Date(timeIntervalSince1970: 1_000)),
      isRunning: true,
      hasRenderedFirstContentFrame: false
    )
    state.items = [.userText(id: "msg_9", text: "steer me")]

    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off

    // The transcript already contains the authoritative prompt. A late inbox
    // snapshot cannot turn it back into queued work below newer replies.
    await store.send(.pendingInputsResponse(sessionID: "ses_1", [OpenCodePendingInput(id: "msg_9", text: "steer me")]))
    #expect(store.state.visibleItems == [.userText(id: "msg_9", text: "steer me")])
    #expect(store.state.queuedInputs.isEmpty)

    // A later empty poll leaves the same single delivered bubble.
    await store.send(.pendingInputsResponse(sessionID: "ses_1", []))
    #expect(store.state.visibleItems == [.userText(id: "msg_9", text: "steer me")])
    #expect(store.state.queuedInputs.isEmpty)
  }

  @Test
  func steeringShowsQueuedStateAsSoonAsServerAdmitsIt() async {
    let session = testSession(directory: "/tmp/demo")
    let state = makeState(session: session, isRunning: true, draft: "Steer")
    let messageID = "msg_00000000000100000000000000"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [.init(id: messageID, text: "Steer")] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    await store.receive(.pendingInputsResponse(sessionID: "ses_1", [.init(id: messageID, text: "Steer")])) {
      $0.queuedInputs = [.init(id: messageID, text: "Steer")]
    }
    #expect(store.state.visibleItems.isEmpty)
  }
}
