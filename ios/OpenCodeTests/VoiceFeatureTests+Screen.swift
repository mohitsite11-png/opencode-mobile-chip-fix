import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
extension VoiceFeatureTests {
  /// Realtime, Grok and Gemini use direct submission, without a delegator.
  /// Its accepted prompt must reach the mounted screen without an SSE echo.
  @Test func directDelegationAppearsWithoutAnEventStreamEcho() async throws {
    let outbox = PromptOutbox()
    let posted = LockIsolated<String?>(nil)
    let earlier: [OpenCodeTranscriptItem] = [.userText(id: "msg_before", text: "Earlier")]
    var state = SessionFeature.State(server: server, session: session, cachedItems: earlier)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.activeRoute = .phoneKey(.realtime)
    voice.usesDelegator = false
    state.voice = voice
    state.isVisible = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.promptOutbox = outbox
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.voiceWork.submit = { target, text in
        #expect(target.sessionID == session.id)
        posted.setValue(text)
        return VoiceWorkAdmission(promptID: "msg_direct_admitted")
      }
      $0.voiceWork.awaitReply = { _, _, _ in nil }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.transcript = { _, _, _ in earlier }
    }
    // Test the admission prefix; ongoing reply polling belongs to the call.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voice(.presented(.callEvent(.functionCall(
      callID: "direct", name: "delegate", arguments: .object(["text": .string("Check the session sync.")])
    )))))
    await store.receive(\.voice.presented.workAdmitted)
    await store.skipReceivedActions(strict: false)
    let text = try #require(posted.value)
    #expect(outbox.contents(serverKey: server.persistenceID, sessionID: session.id).admitted.count == 1)
    #expect(store.state.queuedInputs.map(\.id) == ["msg_direct_admitted"])
    #expect(store.state.queuedInputRows.first.flatMap(TranscriptUserMessage.init(queued:))?.voiceDelegation?.displayText == "Check the session sync.")
    await store.send(.transcriptResponse(sessionID: session.id, .success(earlier)))
    #expect(store.state.queuedInputs.map(\.id) == ["msg_direct_admitted"])
    await store.send(.transcriptResponse(sessionID: session.id, .success(earlier + [.userText(id: "msg_direct_admitted", text: text)])))
    await store.send(.inputEnqueued(.init(id: "msg_direct_admitted", text: text)))
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.items.filter { SessionFeature.messageID(for: $0) == "msg_direct_admitted" }.count == 1)
    await store.skipInFlightEffects()
  }

  /// The POST succeeds while SSE is delayed and REST still has the old page.
  /// Admission must reach the mounted transcript, not only the next visit.
  @Test func serverDelegationAppearsWithoutAnEventStreamEcho() async throws {
    let outbox = PromptOutbox()
    let posted = LockIsolated<String?>(nil)
    let rounds = LockIsolated(0)
    let earlier: [OpenCodeTranscriptItem] = [.userText(id: "msg_before", text: "Earlier")]
    var state = SessionFeature.State(server: server, session: session, cachedItems: earlier)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    state.voice = voice
    state.isVisible = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.promptOutbox = outbox
      $0.date.now = Date(timeIntervalSince1970: 4_000)
      $0.voiceCall.delegatorRound = { _ in
        rounds.withValue { round in
          round += 1
          return .success(.init(id: "response_\(round)", calls: round == 1 ? [
            .init(callID: "send", name: "send_message", arguments: #"{"text":"Check the session sync."}"#),
          ] : [], text: round == 1 ? "" : "Sent."))
        }
      }
      $0.voiceCall.submitDelegatorInput = { _, _ in true }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, id, text, delivery in
        #expect(id == session.id && delivery == .steer)
        posted.setValue(text)
        return "msg_voice_admitted"
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.transcript = { _, _, _ in earlier }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.voiceWork.awaitReply = { _, _, _ in nil }
    }
    // Exercise the complete delegator/tool bridge; assert transcript ownership
    // below rather than the unrelated reply-watch bookkeeping actions.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voice(.presented(.callEvent(.serverDelegation(callID: "delegation")))))
    await store.receive(\.voice.presented.delegatorFinished, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)
    let text = try #require(posted.value)
    #expect(outbox.contents(serverKey: server.persistenceID, sessionID: session.id).admitted.count == 1)
    #expect(store.state.queuedInputs.map(\.id) == ["msg_voice_admitted"])
    #expect(store.state.queuedInputRows.first.flatMap(TranscriptUserMessage.init(queued:))?.voiceDelegation?.displayText == "Check the session sync.")

    // A stale page cannot erase the admitted row. Its eventual REST echo
    // promotes it once; a late SSE admission must not duplicate it.
    await store.send(.transcriptResponse(sessionID: session.id, .success(earlier)))
    #expect(store.state.queuedInputs.map(\.id) == ["msg_voice_admitted"])
    await store.send(.transcriptResponse(sessionID: session.id, .success(earlier + [.userText(id: "msg_voice_admitted", text: text)])))
    await store.send(.inputEnqueued(.init(id: "msg_voice_admitted", text: text)))
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.items.filter { SessionFeature.messageID(for: $0) == "msg_voice_admitted" }.count == 1)
    // Only admission and reconciliation are under test; stop the call's
    // ongoing reply-watch timers without synthesizing a hang-up.
    await store.skipInFlightEffects()
  }

  @Test func movingTheCallKeepsItsCaptionsAndLiveReply() {
    let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/project", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    defer { forgetTranscripts([session.id, other.id]) }
    voice.captions = [.init(id: "user-1", role: .user, text: "Check the tests")]
    voice.liveAssistantText = "On it"
    voice.liveAssistantItemID = "a1"
    voice.retarget(to: other)
    #expect(voice.captions.count == 1 && voice.liveAssistantText == "On it" && voice.liveAssistantItemID == "a1")
    voice.retargetToDraft(directory: "/project", model: nil)
    #expect(voice.captions.count == 1 && voice.liveAssistantText == "On it")
  }

  @Test func newSessionFromADraftCallKeepsTheConversationAndItsWork() {
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: nil)
    voice.captions = [.init(id: "user-1", role: .user, text: "Check the tests")]
    voice.pendingWork = [.init(callID: "c1", capture: voice.tail.capture(), target: voice.target, move: voice.moves)]
    #expect(voice.isHere(voice.pendingWork[0]))
    voice.retargetToDraft(directory: "/project", model: nil)
    #expect(voice.captions.count == 1)
    #expect(voice.pendingWork.map(\.callID) == ["c1"])
    #expect(voice.abandonedCallIDs.isEmpty)
    // It creates its own draft's session; the new draft won't adopt it.
    #expect(!voice.isHere(voice.pendingWork[0]))
  }

  @Test func changingADraftCallsProjectKeepsTheConversation() {
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: nil)
    let before = voice.placement.target
    voice.captions = [.init(id: "user-1", role: .user, text: "Check the tests")]
    voice.pendingWork = [.init(callID: "c1", capture: voice.tail.capture())]
    voice.moveDraft(to: "/other")
    #expect(voice.target.directory == "/other" && voice.directoryName == "other")
    #expect(voice.placement.target != before)
    #expect(voice.captions.count == 1)
    #expect(voice.abandonedCallIDs == ["c1"])
  }

  /// The call's session moved folders (Move to): the same session, so the
  /// call stays on it and only its folder follows.
  @Test func aCallFollowsItsSessionToANewFolder() {
    var voice = VoiceFeature.State(server: server, session: session)
    let before = voice.placement
    voice.startedTarget = voice.target
    voice.captions = [.init(id: "user-1", role: .user, text: "Check the tests")]
    voice.sessionMoved("ses_other", to: "/elsewhere")
    #expect(voice.target.directory == session.directory)
    voice.sessionMoved(session.id, to: "/work/repo")
    #expect(voice.target.sessionID == session.id && voice.target.directory == "/work/repo")
    #expect(voice.placement == before)
    #expect(voice.startedTarget?.directory == "/work/repo")
    #expect(voice.directoryName == "repo")
    #expect(voice.captions.count == 1)
  }

  @Test func aDraftCallCreatesItsSessionWithTheDraftsModel() async throws {
    let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")
    let calls = LockIsolated<[String]>([])
    let created = OpenCodeSession(id: "ses_new", title: "", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let admission = try await withDependencies {
      $0.openCodeClient.createSession = { _, directory, _ in calls.withValue { $0.append("create \(directory)") }; return created }
      $0.openCodeClient.switchModel = { _, sessionID, ref in calls.withValue { $0.append("model \(sessionID) \(ref.id)") } }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in calls.withValue { $0.append("prompt \(sessionID)") }; return "msg_1" }
    } operation: {
      try await VoiceWorkClient.liveValue.submit(VoiceWorkTarget(server: server, sessionID: nil, directory: "/project", model: model), "Fix it")
    }
    #expect(admission.createdSession?.id == "ses_new")
    #expect(calls.value == ["create /project", "model ses_new fixture-model", "prompt ses_new"])
  }

  /// A delegation into a session applies the screen's waiting pick first,
  /// as a typed send would.
  @Test func aDelegationAppliesTheScreensPickBeforeItsPrompt() async throws {
    let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture", variant: "high")
    let calls = LockIsolated<[String]>([])
    _ = try await withDependencies {
      $0.openCodeClient.switchModel = { _, sessionID, ref in calls.withValue { $0.append("model \(sessionID) \(ref.id)") } }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in calls.withValue { $0.append("prompt \(sessionID)") }; return "msg_1" }
    } operation: {
      try await VoiceWorkClient.liveValue.submit(VoiceWorkTarget(server: server, sessionID: "ses_1", directory: "/project", model: model), "Fix it")
      try await VoiceWorkClient.liveValue.submit(VoiceWorkTarget(server: server, sessionID: "ses_1", directory: "/project"), "Test it")
    }
    #expect(calls.value == ["model ses_1 fixture-model", "prompt ses_1", "prompt ses_1"])
  }

  /// The call carries the screen's pick and hands it back once applied;
  /// the screen's model button keeps it.
  @Test func theCallCarriesTheScreensPickUntilItIsApplied() async {
    let session = OpenCodeSession(id: "ses_1", title: "Fix", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let fast = OpenCodeModel(modelID: "fast", providerID: "fixture", name: "Fast")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.voice = voice
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.modelPicked(fast))
    #expect(store.state.voice?.pendingModel == fast.ref)
    await store.send(.voice(.presented(.pendingModelApplied(sessionID: "ses_1", fast.ref))))
    await store.receive(\.voice.presented.delegate.pendingModelApplied)
    #expect(store.state.pendingModel == nil)
    #expect(store.state.voice?.pendingModel == nil)
    #expect(store.state.currentModel == fast.ref)
  }

  @Test func aCallOnADraftCreatesAnEmptySessionAndMovesOntoIt() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let creates = LockIsolated<[(directory: String, id: String?)]>([])
    let (created, finishCreate) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: SessionFeature.State(server: server, draftProject: project, projects: [project])) {
      SessionFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.uuid = .incrementing
      $0.openCodeClient.createSession = { _, directory, id in
        creates.withValue { $0.append((directory, id)) }
        for await _ in created { break }
        return OpenCodeSession(id: id ?? "", title: "", projectID: "p", directory: directory, updatedAt: .distantPast)
      }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "", projectID: "p", directory: "/project", updatedAt: .distantPast)
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voiceTapped)
    // The call starts at once, on the draft, while its session is made.
    #expect(store.state.voice?.target == VoiceWorkTarget(server: server, sessionID: nil, directory: "/project"))
    #expect(store.state.voice?.sessionTitle == "New session")
    #expect(store.state.callSessionID?.hasPrefix("ses_") == true)
    #expect(!store.state.canChooseProject, "The call's session is being made there")
    for _ in 0..<200 where creates.value.isEmpty { await Task.yield() }
    #expect(creates.value.map(\.directory) == ["/project"])
    #expect(creates.value.first?.id == store.state.callSessionID, "A client-minted ID, so a retried create can't make a second")

    // The model hears it's a new session, with no history to read yet.
    let instructions = LockIsolated<String?>(nil)
    let (events, _) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    store.dependencies.voiceCall.start = { _, config in instructions.setValue(config.instructions); return events }
    store.dependencies.voiceWork.recentMessages = { _, _, _ in [] }
    store.state.voice?.$apiKey.withLock { $0 = "sk-test" }
    await store.send(.voice(.presented(.start)))
    for _ in 0..<200 where instructions.value == nil { await Task.yield() }
    #expect(instructions.value?.contains("has not started yet") == true)

    let sessionID = store.state.callSessionID
    finishCreate.yield()
    await store.receive(\.callSessionResponse)
    await store.receive(\.sessionCreated)
    await store.receive(\.voice.presented.draftSessionCreated)
    #expect(store.state.session?.id == sessionID)
    #expect(store.state.callSessionID == nil)
    #expect(store.state.voice?.target.sessionID == sessionID, "The call moved onto it")
    #expect(store.state.voice?.adoptedDraftSessionID == sessionID, "Not a move")
    #expect(store.state.voice?.lastMove == nil)
    await store.skipInFlightEffects()

    // Without a project there is nowhere to create it: pick one first, as for a first send.
    let unplaced = TestStore(initialState: SessionFeature.State(server: server, draftProject: nil, projects: [project])) {
      SessionFeature()
    }
    unplaced.exhaustivity = .off(showSkippedAssertions: false)
    await unplaced.send(.voiceTapped)
    #expect(unplaced.state.voice == nil)
    #expect(unplaced.state.activePicker == .project)
  }

  /// A request the call makes before the screen's session lands creates
  /// that same session, by its minted ID.
  @Test func aDraftCallsRequestCreatesTheScreensSession() async {
    var state = SessionFeature.State(server: server, draftProject: OpenCodeProject(id: "p", name: "project", directory: "/project"), projects: [])
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: nil)
    voice.phase = .live
    voice.draftSessionID = "ses_minted"
    state.voice = voice
    let targets = LockIsolated<[VoiceWorkTarget]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { target, _ throws(OpenCodeClientError) in
        targets.withValue { $0.append(target) }
        try? await Task.sleep(for: .seconds(3600))
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.voiceCall.completeFunction = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voice(.presented(.callEvent(.functionCall(callID: "c1", name: "delegate", arguments: .object(["text": .string("Fix the upload test")]))))))
    for _ in 0..<200 where targets.value.isEmpty { await Task.yield() }
    #expect(targets.value.map(\.newSessionID) == ["ses_minted"])
    await store.skipInFlightEffects()
  }

  /// When the session can't be created, the call stays on the draft (its
  /// first request creates the session) and the project can change again.
  @Test func aCallWhoseSessionCantBeCreatedStaysOnTheDraft() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let store = TestStore(initialState: SessionFeature.State(server: server, draftProject: project, projects: [project])) {
      SessionFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.uuid = .incrementing
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voiceTapped)
    await store.receive(\.callSessionResponse)
    #expect(store.state.session == nil)
    #expect(store.state.callSessionID == nil)
    #expect(store.state.canChooseProject)
    #expect(store.state.voice?.isOnDraft == true)
    await store.skipInFlightEffects()
  }

  /// A session that lands while the call is connecting isn't a move: on
  /// connect the model just learns it's attached to it.
  @Test func aDraftSessionThatLandsWhileConnectingIsntAMove() async {
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: nil)
    voice.phase = .connecting
    voice.startedTarget = voice.target
    let session = OpenCodeSession(id: "ses_call", title: "", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let updates = LockIsolated<[String]>([])
    let deltas = LockIsolated<[String?]>([])
    let retargets = LockIsolated(0)
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.retarget = { retargets.withValue { $0 += 1 } }
      $0.voiceCall.updateInstructions = { instructions, delta in
        updates.withValue { $0.append(instructions) }
        deltas.withValue { $0.append(delta) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.draftSessionCreated(session))
    #expect(store.state.target.sessionID == "ses_call")
    #expect(store.state.startedTarget?.sessionID == nil, "Configured for the draft")
    await store.send(.callEvent(.connected))
    #expect(store.state.startedTarget == store.state.target)
    for _ in 0..<200 where updates.value.isEmpty { await Task.yield() }
    #expect(updates.value.count == 1)
    #expect(updates.value.first?.contains("has not started yet") == false)
    await store.skipReceivedActions(strict: false)
    #expect(retargets.value == 0, "Not retargeted")
    #expect(deltas.value.allSatisfy { $0?.contains(VoiceInstructions.retargetPrefix) != true }, "No “switched screens” for the model")
    #expect(store.state.lastMove == nil)
  }

  @Test func firstRequestOnADraftCreatesTheSessionAndTheScreenAdoptsIt() async {
    let created = OpenCodeSession(id: "ses_new", title: "Upload test", projectID: "p", directory: "/project", updatedAt: .distantPast)
    var state = SessionFeature.State(server: server, draftProject: OpenCodeProject(id: "p", name: "project", directory: "/project"), projects: [])
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: OpenCodeModelRef(id: "fixture-model", providerID: "fixture"))
    voice.phase = .live
    state.voice = voice
    let targets = LockIsolated<[VoiceWorkTarget]>([])
    let completed = LockIsolated<[String]>([])
    let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { target, _ in
        targets.withValue { $0.append(target) }
        for await _ in release { break }
        return VoiceWorkAdmission(promptID: "msg_1", createdSession: created)
      }
      $0.voiceWork.awaitReply = { _, sessionID, _ in
        #expect(sessionID == "ses_new")
        return "On it."
      }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.voice(.presented(.callEvent(.functionCall(callID: "c1", name: "delegate", arguments: .object(["text": .string("Fix the upload test")]))))))
    // A second request while the first is still creating the session would make another.
    await store.send(.voice(.presented(.callEvent(.functionCall(callID: "c2", name: "delegate", arguments: .object(["text": .string("And the retry test")]))))))
    #expect(completed.value == [VoiceHandoff.failure("The new session is still starting. Say that again in a moment.")])

    releaseContinuation.yield()
    await store.receive(\.voice.presented.sessionStarted)
    await store.receive(\.sessionCreated)
    #expect(store.state.session?.id == "ses_new")
    #expect(store.state.voice?.target.sessionID == "ses_new")
    #expect(targets.value.map(\.sessionID) == [nil])
    #expect(targets.value.first?.directory == "/project")
    #expect(targets.value.first?.model?.id == "fixture-model")
    #expect(store.state.voice?.target.model == nil, "Only the submission carries the model")
    await store.skipReceivedActions()
    await store.skipInFlightEffects()
  }

  /// The draft's model goes to the session the call's first request
  /// creates once: applied, it doesn't wait for another send.
  @Test func aDraftCallsModelIsAppliedOnceToTheSessionItCreates() async {
    let created = OpenCodeSession(id: "ses_new", title: "Upload test", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
    state.currentModel = model
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: model)
    voice.phase = .live
    state.voice = voice
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_1", createdSession: created) }
      $0.voiceWork.awaitReply = { _, _, _ in "On it." }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voice(.presented(.callEvent(.functionCall(callID: "c1", name: "delegate", arguments: .object(["text": .string("Fix the upload test")]))))))
    await store.receive(\.sessionCreated)
    #expect(store.state.pendingModel == model)
    await store.receive(\.voice.presented.delegate.pendingModelApplied)
    #expect(store.state.pendingModel == nil, "The next send doesn't apply it again")
    #expect(store.state.voice?.pendingModel == nil)
    await store.skipReceivedActions()
    await store.skipInFlightEffects()
  }

  /// A refused model sends nothing: the call hears why, and the pick waits
  /// on the session it created.
  @Test func aDraftCallsRefusedModelSendsNothing() async throws {
    let created = OpenCodeSession(id: "ses_new", title: "Upload test", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")
    let calls = LockIsolated<[String]>([])
    let admission = try await withDependencies {
      $0.openCodeClient.createSession = { _, _, _ in calls.withValue { $0.append("create") }; return created }
      $0.openCodeClient.switchModel = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Unknown model", statusCode: 400) }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in calls.withValue { $0.append("prompt") }; return "msg_1" }
    } operation: {
      try await VoiceWorkClient.liveValue.submit(VoiceWorkTarget(server: server, sessionID: nil, directory: "/project", model: model), "Fix it")
    }
    #expect(calls.value == ["create"])
    #expect(admission.createdSession?.id == "ses_new")
    #expect(admission.promptID == nil)
    #expect(admission.modelError?.message == "Unknown model")

    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
    state.currentModel = model
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: model)
    voice.phase = .live
    state.voice = voice
    let completed = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { [admission] _, _ in admission }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voice(.presented(.callEvent(.functionCall(callID: "c1", name: "delegate", arguments: .object(["text": .string("Fix the upload test")]))))))
    await store.receive(\.sessionCreated)
    await store.receive(\.voice.presented.workFailed)
    #expect(store.state.session?.id == "ses_new")
    #expect(store.state.pendingModel == model, "It waits for the next send")
    await store.skipReceivedActions()
    await store.skipInFlightEffects()
  }

  /// The delegator's new session couldn't take the draft's model: its screen
  /// shows the pick, waiting for the next send.
  @Test func aKeptPickWaitsOnTheSessionsScreen() async {
    let session = OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let model = OpenCodeModelRef(id: "fixture-model", providerID: "fixture")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.voice = voice
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voice(.presented(.delegatorKeptPick(sessionID: "ses_new", model))))
    await store.receive(\.voice.presented.delegate.pickWaiting)
    #expect(store.state.currentModel == model)
    #expect(store.state.pendingModel == model)
    #expect(store.state.voice?.pendingModel == model)
  }

  @Test func aDraftsSessionIsNotAdoptedOnceItsRequestWasLetGo() async {
    let created = OpenCodeSession(id: "ses_new", title: "Upload test", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let other = OpenCodeProject(id: "o", name: "other", directory: "/other")
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project, other])
    var voice = VoiceFeature.State(server: server, draftDirectory: "/project", model: nil)
    voice.phase = .live
    state.voice = voice
    let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.submit = { _, _ in
        for await _ in release { break }
        return VoiceWorkAdmission(promptID: "msg_1", createdSession: created)
      }
      $0.voiceWork.awaitReply = { _, _, _ in nil }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.voice(.presented(.callEvent(.functionCall(callID: "c1", name: "delegate", arguments: .object(["text": .string("Fix the upload test")]))))))
    // The draft moves to another project while its session is being created there.
    await store.send(.projectPicked(other))
    releaseContinuation.yield()
    await store.receive(\.voice.presented.sessionStarted)
    #expect(store.state.session == nil, "The screen stays on the draft")
    #expect(store.state.voice?.isOnDraft == true)
    #expect(store.state.voice?.target.directory == "/other")
    await store.skipReceivedActions()
    await store.skipInFlightEffects()
  }

}
