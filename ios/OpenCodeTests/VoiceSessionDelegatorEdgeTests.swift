import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

extension VoiceSessionDelegatorTests {
  // MARK: - Review Regressions (Exhaustive TestStore + Cancellation)

  @Test func reconnectSkipsOldCallToolsWhenAnchorMissingPagesToVerifiedAnchorAndCancelsOnHangupExhaustively() async {
    let restore = preserveSettings(); defer { restore() }

    // 1. Anchor missing in REST page (e.g. prompt not persisted yet): must NOT replay earlier call's tools.
    var missingAnchorState = VoiceFeature.State(server: server, session: session)
    missingAnchorState.phase = .live
    missingAnchorState.usesSessionDelegator = true
    missingAnchorState.sessionDelegator.activeSessionID = "ses_voice"
    missingAnchorState.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_missing",
        capture: missingAnchorState.tail.capture(),
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_not_in_rest_yet",
        saidTurn: 0
      )
    ]
    missingAnchorState.delegatorWork = ["del_missing"]

    let missingAnchorStore = TestStore(initialState: missingAnchorState) {
      VoiceFeature()
    } withDependencies: {
      $0.openCodeClient.runMessages = { _, _, _ in
        OpenCodeRunMessagesPage(
          messages: [
            OpenCodeRunMessage(id: "msg_earlier_call_user", type: "user", text: "Bye"),
            OpenCodeRunMessage(
              id: "msg_earlier_call_reply",
              type: "assistant",
              text: "Goodbye",
              toolCalls: [
                .init(id: "t_prev_open", name: "ios_voice_open_session", input: .object(["session_id": .string("ses_old")])),
                .init(id: "t_prev_pin", name: "ios_voice_pin_session", input: .object(["session_id": .string("ses_old"), "pinned": .bool(true)])),
                .init(id: "t_prev_end", name: "ios_voice_end_call", input: .object([:])),
              ]
            ),
          ],
          next: nil
        )
      }
    }

    await missingAnchorStore.send(.sessionDelegatorStreamReconnected) {
      $0.sessionDelegator.turns[0].reconnectedMidTurn = true
    }
    #expect(missingAnchorStore.state.phase == .live)
    #expect(missingAnchorStore.state.sessionDelegator.appliedToolCallIDs.isEmpty)

    // 2. Anchor on older page (`next` cursor): reconciles only tools after verified anchor, then cancels in-flight REST read on hang-up.
    var pagedState = VoiceFeature.State(server: server, session: session)
    pagedState.phase = .live
    pagedState.usesSessionDelegator = true
    pagedState.sessionDelegator.activeSessionID = "ses_voice"
    pagedState.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_paged",
        capture: pagedState.tail.capture(),
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_current_anchor",
        saidTurn: 0
      )
    ]
    pagedState.delegatorWork = ["del_paged"]

    let openedTarget = OpenCodeSession(
      id: "ses_target",
      title: "Target",
      projectID: "proj_1",
      directory: "/Users/alex/target",
      updatedAt: Date(timeIntervalSince1970: 200)
    )
    let stallOnReconnect = LockIsolated(false)
    let reconcileCancelled = LockIsolated(false)
    let announced = LockIsolated<[String]>([])
    let endedCalls = LockIsolated(0)

    let pagedStore = TestStore(initialState: pagedState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 6_000)
      $0.openCodeClient.runMessages = { _, sessionID, cursor throws(OpenCodeClientError) in
        #expect(sessionID == "ses_voice")
        if stallOnReconnect.value {
          await withTaskCancellationHandler {
            let never = AsyncStream<Void>.makeStream()
            for await _ in never.stream {}
          } onCancel: {
            reconcileCancelled.setValue(true)
          }
          throw OpenCodeClientError(message: "Cancelled")
        }
        if cursor == nil {
          return OpenCodeRunMessagesPage(
            messages: [
              OpenCodeRunMessage(
                id: "msg_newest_page",
                type: "assistant",
                text: "",
                toolCalls: [
                  .init(id: "t_page1_open", name: "ios_voice_open_session", input: .object(["session_id": .string(openedTarget.id)]))
                ]
              )
            ],
            next: "cur_page_2"
          )
        }
        #expect(cursor == "cur_page_2")
        return OpenCodeRunMessagesPage(
          messages: [
            OpenCodeRunMessage(
              id: "msg_old_call",
              type: "assistant",
              text: "Old goodbye",
              toolCalls: [
                .init(id: "t_old_end", name: "ios_voice_end_call", input: .object([:]))
              ]
            ),
            OpenCodeRunMessage(id: "msg_current_anchor", type: "user", text: "Current prompt"),
            OpenCodeRunMessage(
              id: "msg_after_anchor_page2",
              type: "assistant",
              text: "",
              toolCalls: [
                .init(id: "t_page2_say", name: "ios_voice_say", input: .object(["text": .string("Checking status")]))
              ]
            ),
          ],
          next: nil
        )
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
      $0.openCodeClient.getSession = { _, _ in openedTarget }
    }

    let expectedPostAnchorCalls: [OpenCodeRunMessage.ToolCall] = [
      .init(id: "t_page2_say", name: "ios_voice_say", input: .object(["text": .string("Checking status")])),
      .init(id: "t_page1_open", name: "ios_voice_open_session", input: .object(["session_id": .string(openedTarget.id)])),
    ]
    await pagedStore.send(.sessionDelegatorStreamReconnected) {
      $0.sessionDelegator.turns[0].reconnectedMidTurn = true
    }
    await pagedStore.receive(.sessionDelegatorReconciledTools(expectedPostAnchorCalls)) {
      $0.sessionDelegator.appliedToolCallIDs = ["t_page2_say", "t_page1_open"]
      $0.sessionDelegator.turns[0].didSayInterim = true
    }
    await pagedStore.receive(.delegate(.openSessionRequested(toolID: "t_page1_open", targetID: openedTarget.id)))
    #expect(announced.value.count == 1)

    // Hang up during a stalled reconnect REST fetch cancels `CancelID.callScope` cleanly.
    stallOnReconnect.setValue(true)
    await pagedStore.send(.sessionDelegatorStreamReconnected)
    await pagedStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.delegatorWork = []
      _ = $0.sessionDelegator.resetForCallEnd()
      $0.persistTranscript(endedAt: Date(timeIntervalSince1970: 6_000))
      $0.phase = .ended
    }
    await pagedStore.receive(\.delegate.ended)
    #expect(reconcileCancelled.value)
    #expect(endedCalls.value == 1)
  }

  @Test func secondSameSessionDeltaWaitsForStalledFirstAdmissionAndCancelsCleanlyExhaustively() async {
    let restore = preserveSettings(); defer { restore() }
    let picked = VoiceDelegatorChoice.PickedSession(
      serverID: VoiceDelegatorWorkspace.serverID(server),
      sessionID: "ses_home",
      title: "HOME",
      projectName: "home"
    )

    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    state.$voiceDelegatorChoice.withLock { $0 = .pickedSession(picked) }
    _ = state.tail.record(.user, "First request.", id: "u1")

    let gate1 = AsyncStream<Void>.makeStream()
    let gate2 = AsyncStream<Void>.makeStream()
    let waitGate1 = AsyncStream<String>.makeStream()
    let waitGate2 = AsyncStream<String>.makeStream()
    let submittedPrompts = LockIsolated<[(messageID: String, text: String)]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let endedCalls = LockIsolated(0)
    let msgCounter = LockIsolated(0)
    let now = Date(timeIntervalSince1970: 7_000)

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.promptOutbox = PromptOutbox()
      $0.serverID = Self.mockServerID(
        session: { "ses_unused" },
        message: {
          let n = msgCounter.withValue { $0 += 1; return $0 }
          return "msg_\(n)"
        }
      )
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, text, _ in
        #expect(sessionID == "ses_home")
        let mid = PromptMessageID.current ?? "msg_fallback"
        submittedPrompts.withValue { $0.append((mid, text)) }
        let stream = mid == "msg_1" ? gate1.stream : gate2.stream
        for await _ in stream { break }
        return mid
      }
      $0.voiceWork.awaitReply = { _, sessionID, promptID in
        #expect(sessionID == "ses_home")
        let stream = promptID == "msg_1" ? waitGate1.stream : waitGate2.stream
        for await reply in stream { return reply }
        return nil
      }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }

    // Turn 1 starts admitting and stalls in flight (`promptID == nil`, `admitting == true`).
    await store.send(.callEvent(.functionCall(callID: "del_1", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture1 = $0.tail.capture()
      $0.sessionDelegator.activeSessionID = "ses_home"
      $0.sessionDelegator.turns = [
        VoiceSessionDelegator.State.Turn(
          callID: "del_1",
          capture: capture1,
          sessionID: "ses_home",
          admitting: true,
          saidTurn: 1
        )
      ]
      $0.delegatorWork = ["del_1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_1"))
    }

    // User speaks a second delta while Turn 1 is still admitting: Turn 2 queues behind Turn 1 (`admitting == false`).
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "Second request.", final: true))) {
      $0.replyWatch.noteUserActed()
      _ = $0.tail.record(.user, "Second request.", id: "u2")
      $0.captions = [.init(id: "user-u2", role: .user, text: "Second request.")]
    }
    await store.send(.callEvent(.functionCall(callID: "del_2", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture2 = $0.tail.capture()
      $0.sessionDelegator.turns.append(
        VoiceSessionDelegator.State.Turn(
          callID: "del_2",
          capture: capture2,
          sessionID: "ses_home",
          admitting: false,
          saidTurn: 3
        )
      )
      $0.delegatorWork.append("del_2")
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_2"))
    }
    #expect(submittedPrompts.value.count <= 1, "Second delta must wait for the first turn's admission")

    // Release Turn 1's stalled send: Turn 1 admits, accepts its capture, and immediately kicks off Turn 2's admission.
    let expectedContext = #"[iPhone context] Call on session "Session View" (ses_view) · "# + VoiceScreenVisibility.notLooking.unseenNote!
    let expectedPrompt1 = VoiceSessionDelegator.formatPrompt(
      deltaLines: ["User: First request."],
      promisedClaim: nil,
      contextLine: expectedContext,
      includeActiveCallHeader: true
    )
    let admission1 = VoiceSessionDelegator.Admission(
      sessionID: "ses_home",
      title: "HOME",
      promptID: "msg_1",
      promptText: expectedPrompt1,
      explained: true,
      contextLine: expectedContext
    )
    gate1.continuation.yield(())
    gate1.continuation.finish()

    await store.receive(.delegate(.promptAdmitted(sessionID: "ses_home")))
    await store.receive(.sessionDelegatorAdmitted(callID: "del_1", admission1)) {
      $0.tail.accept($0.sessionDelegator.turns[0].capture)
      $0.sessionDelegator.lastContextBySession["ses_home"] = expectedContext
      $0.handoffs["ses_home"] = .init(lastDelegationAt: now, compactionID: nil)
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].title = "HOME"
      $0.sessionDelegator.turns[0].promptID = "msg_1"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_home", requestID: "del_1", isWaiting: true))
      var prompt1 = ReplyWatch.Prompt(promptID: "msg_1", sessionID: "ses_home", title: "HOME")
      prompt1.saidTurn = 1
      _ = $0.replyWatch.step(.sent([prompt1]))
      $0.sessionDelegator.turns[1].admitting = true
    }

    // Now settle Turn 1 (`msg_1`) WHILE Turn 2 (`del_2`) is still admitting (`promptID == nil`):
    // Turn 2 must NOT be dropped from `turns`!
    waitGate1.continuation.yield("First reply.")
    waitGate1.continuation.finish()
    await store.receive(.replyWatch(.waitSucceeded(promptID: "msg_1", reply: "First reply."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_1", reply: "First reply."))
      $0.sessionDelegator.turns.removeFirst()
      $0.delegatorWork.removeAll { $0 == "del_1" }
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_home", reply: "First reply.", promptIDs: ["msg_1"], requestID: "del_1"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_1", spoken: "First reply."))
    }
    #expect(store.state.sessionDelegator.turns.map(\.callID) == ["del_2"])
    #expect(store.state.sessionDelegator.turns[0].admitting)

    // Release Turn 2's send: Turn 2 admits with ONLY its delta (no repeated header/context) and settles cleanly.
    let expectedPrompt2 = VoiceSessionDelegator.formatPrompt(
      deltaLines: ["User: Second request."],
      promisedClaim: nil,
      contextLine: nil,
      includeActiveCallHeader: false
    )
    let admission2 = VoiceSessionDelegator.Admission(
      sessionID: "ses_home",
      title: "HOME",
      promptID: "msg_2",
      promptText: expectedPrompt2,
      explained: false,
      contextLine: expectedContext
    )
    gate2.continuation.yield(())
    gate2.continuation.finish()

    await store.receive(.delegate(.promptAdmitted(sessionID: "ses_home")))
    await store.receive(.sessionDelegatorAdmitted(callID: "del_2", admission2)) {
      $0.tail.accept($0.sessionDelegator.turns[0].capture)
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].title = "HOME"
      $0.sessionDelegator.turns[0].promptID = "msg_2"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_home", requestID: "del_2", isWaiting: true))
      var prompt2 = ReplyWatch.Prompt(promptID: "msg_2", sessionID: "ses_home", title: "HOME")
      prompt2.saidTurn = 3
      _ = $0.replyWatch.step(.sent([prompt2]))
    }

    waitGate2.continuation.yield("Second reply.")
    waitGate2.continuation.finish()
    await store.receive(.replyWatch(.waitSucceeded(promptID: "msg_2", reply: "Second reply."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_2", reply: "Second reply."))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_home", reply: "Second reply.", promptIDs: ["msg_2"], requestID: "del_2"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_2", spoken: "Second reply."))
    }
    #expect(completed.value.map(\.0) == ["del_1", "del_2"])
    #expect(submittedPrompts.value.map(\.messageID) == ["msg_1", "msg_2"])

    // Also verify hang-up cancellation while Turn A is stalled and Turn B is queued releases BOTH captures.
    var cancelState = VoiceFeature.State(server: server, session: session)
    cancelState.phase = .live
    cancelState.usesSessionDelegator = true
    cancelState.$voiceDelegatorChoice.withLock { $0 = .pickedSession(picked) }
    _ = cancelState.tail.record(.user, "Alpha.", id: "c1")
    let stallStream = AsyncStream<Void>.makeStream()

    let cancelStore = TestStore(initialState: cancelState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.serverID = Self.mockServerID(session: { "ses_unused" }, message: { "msg_c" })
      $0.voiceSessionDelegator.submit = { _ throws(OpenCodeClientError) in
        for await _ in stallStream.stream { break }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }

    await cancelStore.send(.callEvent(.functionCall(callID: "del_c1", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let cap1 = $0.tail.capture()
      $0.sessionDelegator.activeSessionID = "ses_home"
      $0.sessionDelegator.turns = [
        .init(callID: "del_c1", capture: cap1, sessionID: "ses_home", admitting: true, saidTurn: 1)
      ]
      $0.delegatorWork = ["del_c1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_c1"))
    }
    await cancelStore.send(.callEvent(.userTranscript(itemID: "c2", text: "Beta.", final: true))) {
      $0.replyWatch.noteUserActed()
      _ = $0.tail.record(.user, "Beta.", id: "c2")
      $0.captions = [.init(id: "user-c2", role: .user, text: "Beta.")]
    }
    await cancelStore.send(.callEvent(.functionCall(callID: "del_c2", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let cap2 = $0.tail.capture()
      $0.sessionDelegator.turns.append(
        .init(callID: "del_c2", capture: cap2, sessionID: "ses_home", admitting: false, saidTurn: 3)
      )
      $0.delegatorWork.append("del_c2")
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_c2"))
    }
    await cancelStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.delegatorWork = []
      for capture in $0.sessionDelegator.resetForCallEnd() {
        $0.tail.release(capture)
      }
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await cancelStore.receive(\.delegate.ended)
    var checkTail = cancelStore.state.tail
    #expect(checkTail.capture().userText == "Alpha. Beta.")
    stallStream.continuation.finish()
  }

  @Test func automaticSessionCreationCancelsUnderlyingTaskOnHangupAndCachesSucceededCreateExhaustively() async {
    let restore = preserveSettings(); defer { restore() }
    let sharedDelegator = VoiceSessionDelegator.Client.live()
    let serverKey = VoiceDelegatorWorkspace.serverID(server)
    let now = Date(timeIntervalSince1970: 8_000)
    let defaultModel = OpenCodeModelRef(id: "claude-sonnet-5-5", providerID: "opencode")

    // 1. Hang-up while `searchSessions` is in flight cancels the gate's underlying Task promptly without creating a session.
    var preCreateState = VoiceFeature.State(server: server, session: session)
    preCreateState.phase = .live
    preCreateState.usesSessionDelegator = true
    preCreateState.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    _ = preCreateState.tail.record(.user, "Stop early.", id: "u_pre")

    let searchStarted = AsyncStream<Void>.makeStream()
    let searchCancelled = LockIsolated(false)
    let createCalls = LockIsolated(0)
    let endedCalls = LockIsolated(0)

    let preCreateStore = TestStore(initialState: preCreateState) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.voiceSessionDelegator = sharedDelegator
      $0.serverID = Self.mockServerID(session: { "ses_never" }, message: { "msg_pre" })
      $0.openCodeClient.searchSessions = { _, _, _ throws(OpenCodeClientError) in
        searchStarted.continuation.yield(())
        await withTaskCancellationHandler {
          let never = AsyncStream<Void>.makeStream()
          for await _ in never.stream {}
        } onCancel: {
          searchCancelled.setValue(true)
        }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.createSession = { _, dir, id in
        createCalls.withValue { $0 += 1 }
        return OpenCodeSession(id: id ?? "ses_never", title: "Voice", projectID: "p", directory: dir, updatedAt: now)
      }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }

    await preCreateStore.send(.callEvent(.functionCall(callID: "del_pre", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.sessionDelegator.provisionalSessionIDs = ["ses_never"]
      $0.sessionDelegator.turns = [
        .init(
          callID: "del_pre",
          capture: capture,
          sessionID: nil,
          provisionalSessionID: "ses_never",
          admitting: true,
          saidTurn: 1
        )
      ]
      $0.delegatorWork = ["del_pre"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_pre"))
    }
    for await _ in searchStarted.stream { break }

    await preCreateStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.delegatorWork = []
      for capture in $0.sessionDelegator.resetForCallEnd() {
        $0.tail.release(capture)
      }
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await preCreateStore.receive(\.delegate.ended)
    #expect(searchCancelled.value, "Last waiter cancelling must cancel the gate's underlying Task")
    #expect(createCalls.value == 0, "Canceled Automatic creation must not proceed to createSession")

    // 2. Hang-up AFTER `createSession` succeeded (while `renameSession` is suspended) cancels follow-up steps
    //    immediately AND caches the created session so the next call reuses it instead of creating a second "Voice" session.
    var call1State = VoiceFeature.State(server: server, session: session)
    call1State.pendingModel = defaultModel
    call1State.phase = .live
    call1State.usesSessionDelegator = true
    call1State.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    _ = call1State.tail.record(.user, "Hello Voice.", id: "u_c1")

    let renameStarted = AsyncStream<Void>.makeStream()
    let renameCancelled = LockIsolated(false)
    let stallRename = LockIsolated(true)
    let renameCalls = LockIsolated<[(String, String)]>([])
    let modelCalls = LockIsolated<[(String, OpenCodeModelRef)]>([])
    let sendCalls = LockIsolated<[String]>([])
    let completed = LockIsolated<[(String, String)]>([])

    let createdVoice = OpenCodeSession(
      id: "ses_auto_cached",
      title: "Voice",
      projectID: "proj_ws",
      directory: "/Users/alex/workspace",
      updatedAt: now
    )

    let call1Store = TestStore(initialState: call1State) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.voiceSessionDelegator = sharedDelegator
      $0.serverID = Self.mockServerID(session: { "ses_auto_cached" }, message: { "msg_c1" })
      $0.openCodeClient.searchSessions = { _, _, _ in [] }
      $0.openCodeClient.listDirectory = { _, _ in
        OpenCodeDirectoryListing(directory: "/Users/alex/workspace", folders: [])
      }
      $0.openCodeClient.createSession = { _, dir, id in
        createCalls.withValue { $0 += 1 }
        return OpenCodeSession(id: id ?? "ses_auto_cached", title: "Untitled", projectID: "proj_ws", directory: dir, updatedAt: now)
      }
      $0.openCodeClient.renameSession = { _, id, title throws(OpenCodeClientError) in
        renameCalls.withValue { $0.append((id, title)) }
        if stallRename.value {
          renameStarted.continuation.yield(())
          await withTaskCancellationHandler {
            let never = AsyncStream<Void>.makeStream()
            for await _ in never.stream {}
          } onCancel: {
            renameCancelled.setValue(true)
          }
          throw OpenCodeClientError(message: "Cancelled")
        }
      }
      $0.openCodeClient.switchModel = { _, id, model in
        modelCalls.withValue { $0.append((id, model)) }
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in
        sendCalls.withValue { $0.append(sessionID) }
        return PromptMessageID.current ?? "msg_c1"
      }
      $0.voiceCall.end = { endedCalls.withValue { $0 += 1 } }
    }

    await call1Store.send(.callEvent(.functionCall(callID: "del_c1", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.sessionDelegator.provisionalSessionIDs = ["ses_auto_cached"]
      $0.sessionDelegator.turns = [
        .init(
          callID: "del_c1",
          capture: capture,
          sessionID: nil,
          provisionalSessionID: "ses_auto_cached",
          admitting: true,
          saidTurn: 1
        )
      ]
      $0.delegatorWork = ["del_c1"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_c1"))
    }

    await call1Store.receive(
      .sessionDelegatorAutomaticResolved(
        callID: "del_c1",
        serverScopeKey: serverKey,
        sessionID: "ses_auto_cached",
        created: createdVoice
      )
    ) {
      $0.$voiceDelegatorSessionIDs.withLock { $0[serverKey] = "ses_auto_cached" }
      $0.sessionDelegator.turns[0].sessionID = "ses_auto_cached"
      $0.sessionDelegator.turns[0].title = "Voice"
      $0.sessionDelegator.turns[0].reportedCreatedAutomatic = true
      $0.sessionDelegator.activeSessionID = "ses_auto_cached"
    }
    await call1Store.receive(.delegate(.delegatorSessionCreated(createdVoice)))
    for await _ in renameStarted.stream { break }

    // Hang up while `renameSession` is suspended: cancels the underlying task without running `switchModel` or `sendDeliveredPrompt`.
    await call1Store.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.delegatorWork = []
      for capture in $0.sessionDelegator.resetForCallEnd() {
        $0.tail.release(capture)
      }
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await call1Store.receive(\.delegate.ended)
    #expect(renameCancelled.value)
    #expect(createCalls.value == 1)
    #expect(modelCalls.value.isEmpty, "switchModel must not run after hang-up")
    #expect(sendCalls.value.isEmpty, "sendPrompt must not run after hang-up")
    #expect(call1Store.state.voiceDelegatorSessionIDs[serverKey] == "ses_auto_cached")

    // 3. Next call reuses cached `ses_auto_cached` (never creates a second "Voice" session) and finishes interrupted rename + initial model setup.
    stallRename.setValue(false)
    var call2State = VoiceFeature.State(server: server, session: session)
    call2State.pendingModel = defaultModel
    call2State.phase = .live
    call2State.usesSessionDelegator = true
    call2State.$voiceDelegatorChoice.withLock { $0 = .automaticSession }
    _ = call2State.tail.record(.user, "Second call.", id: "u_c2")

    let expectedContext = #"[iPhone context] Call on session "Session View" (ses_view) · "# + VoiceScreenVisibility.notLooking.unseenNote!
    let expectedPrompt = VoiceSessionDelegator.formatPrompt(
      deltaLines: ["User: Second call."],
      promisedClaim: nil,
      contextLine: expectedContext,
      includeActiveCallHeader: true
    )
    let expectedAdmission = VoiceSessionDelegator.Admission(
      sessionID: "ses_auto_cached",
      title: "Voice",
      promptID: "msg_c2",
      promptText: expectedPrompt,
      explained: true,
      contextLine: expectedContext,
      cachedAutomaticSessionID: "ses_auto_cached"
    )

    let call2Store = TestStore(initialState: call2State) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.promptOutbox = PromptOutbox()
      $0.voiceSessionDelegator = sharedDelegator
      $0.serverID = Self.mockServerID(session: { "ses_should_not_create" }, message: { "msg_c2" })
      $0.openCodeClient.createSession = { _, dir, id in
        createCalls.withValue { $0 += 1 }
        return OpenCodeSession(id: id ?? "ses_2", title: "Voice", projectID: "p", directory: dir, updatedAt: now)
      }
      $0.openCodeClient.renameSession = { _, id, title in
        renameCalls.withValue { $0.append((id, title)) }
      }
      $0.openCodeClient.switchModel = { _, id, model in
        modelCalls.withValue { $0.append((id, model)) }
      }
      $0.openCodeClient.moveToBackground = { _, _ in }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in
        sendCalls.withValue { $0.append(sessionID) }
        return PromptMessageID.current ?? "msg_c2"
      }
      $0.voiceWork.awaitReply = { _, sessionID, _ in
        #expect(sessionID == "ses_auto_cached")
        return "Ready on cached Voice session."
      }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
    }

    await call2Store.send(.callEvent(.functionCall(callID: "del_c2", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let capture = $0.tail.capture()
      $0.sessionDelegator.activeSessionID = "ses_auto_cached"
      $0.sessionDelegator.turns = [
        .init(
          callID: "del_c2",
          capture: capture,
          sessionID: "ses_auto_cached",
          admitting: true,
          saidTurn: 1
        )
      ]
      $0.delegatorWork = ["del_c2"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_c2"))
    }
    await call2Store.receive(.delegate(.promptAdmitted(sessionID: "ses_auto_cached")))
    await call2Store.receive(.sessionDelegatorAdmitted(callID: "del_c2", expectedAdmission)) {
      $0.tail.accept($0.sessionDelegator.turns[0].capture)
      $0.sessionDelegator.lastContextBySession["ses_auto_cached"] = expectedContext
      $0.handoffs["ses_auto_cached"] = .init(lastDelegationAt: now, compactionID: nil)
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].title = "Voice"
      $0.sessionDelegator.turns[0].promptID = "msg_c2"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_auto_cached", requestID: "del_c2", isWaiting: true))
      var prompt = ReplyWatch.Prompt(promptID: "msg_c2", sessionID: "ses_auto_cached", title: "Voice")
      prompt.saidTurn = 1
      _ = $0.replyWatch.step(.sent([prompt]))
    }
    await call2Store.receive(.replyWatch(.waitSucceeded(promptID: "msg_c2", reply: "Ready on cached Voice session."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_c2", reply: "Ready on cached Voice session."))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_auto_cached", reply: "Ready on cached Voice session.", promptIDs: ["msg_c2"], requestID: "del_c2"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_c2", spoken: "Ready on cached Voice session."))
    }

    #expect(createCalls.value == 1, "Succeeded create before hang-up must be reused without creating a second Voice session")
    #expect(modelCalls.value.count == 1)
    #expect(modelCalls.value.first?.0 == "ses_auto_cached")
    #expect(sendCalls.value == ["ses_auto_cached"])
    #expect(completed.value.first?.1 == "[COMPLETE] Ready on cached Voice session.")
  }

  @Test
  func watchSessionPromptDoesNotBlockTurnPromptSettlement() async {
    var watch = ReplyWatch()
    _ = watch.step(.callPhaseChanged(.live))
    _ = watch.step(.delegatorStarted(requestID: "del_turn"))
    _ = watch.step(.delegatorWaiting(sessionID: "ses_shared", requestID: "del_turn", isWaiting: true))

    var watchOnly = ReplyWatch.Prompt(promptID: "watch-tool_1", sessionID: "ses_shared", title: "Voice", topic: "Build")
    watchOnly.readsLatestSessionReply = true
    let turnPrompt = ReplyWatch.Prompt(promptID: "msg_turn", sessionID: "ses_shared", title: "Voice")
    _ = watch.step(.sent([watchOnly, turnPrompt]))

    _ = watch.step(.waitSucceeded(promptID: "msg_turn", reply: "Turn reply arrived."))
    #expect(watch.resolvedPromptIDs.contains("msg_turn"), "An open ios_voice_watch_session prompt must not block a turn prompt on the same session")
    #expect(!watch.resolvedPromptIDs.contains("watch-tool_1"))
    #expect(watch.watched.map(\.promptID) == ["watch-tool_1"])
    #expect(watch.deferredNotices.first?.outcome == .replied("Turn reply arrived."))
  }

  @Test
  func endingCallStillSettlesActiveSessionDelegatorTurn() async {
    let restore = preserveSettings(); defer { restore() }
    let completed = LockIsolated<[(String, String)]>([])
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .endingAfterGoodbye(spoken: false)
    state.usesSessionDelegator = true
    _ = state.tail.record(.user, "Check status before we hang up", id: "u1")
    let capture = state.tail.capture()
    state.tail.accept(capture)
    state.sessionDelegator.activeSessionID = "ses_voice"
    state.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_goodbye",
        capture: capture,
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_goodbye",
        saidTurn: 1
      )
    ]
    state.delegatorWork = ["del_goodbye"]
    _ = state.replyWatch.step(.delegatorStarted(requestID: "del_goodbye"))
    _ = state.replyWatch.step(.delegatorWaiting(sessionID: "ses_voice", requestID: "del_goodbye", isWaiting: true))
    _ = state.replyWatch.step(.sent([
      ReplyWatch.Prompt(promptID: "msg_goodbye", sessionID: "ses_voice", title: "Voice")
    ]))

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }

    await store.send(.replyWatch(.waitSucceeded(promptID: "msg_goodbye", reply: "All green, bye!"))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_goodbye", reply: "All green, bye!"))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_voice", reply: "All green, bye!", promptIDs: ["msg_goodbye"], requestID: "del_goodbye"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_goodbye", spoken: "All green, bye!"))
    }
    await store.finish()

    #expect(completed.value.count == 1)
    #expect(completed.value.first?.0 == "del_goodbye")
    #expect(completed.value.first?.1 == "[COMPLETE] All green, bye!")
  }

  @Test(.timeLimit(.minutes(1)))
  func supersededDelegationClosesLocallyWithoutWireAppendOnLive() async throws {
    let time = VoiceTestClock()
    let harness = LiveCallCoordinatorTests.Harness(
      timing: VoiceCallTiming(
        rotateAfter: 3_000,
        forceRotateAfter: 3_500,
        retryDelays: [0.01],
        liveDelegationSettle: .zero,
        liveTranscriptSettle: .seconds(5),
        liveAcknowledgementWait: .zero,
        liveAppendQuiet: .zero
      ),
      clock: time.clock
    )
    let events = try await harness.start(unboundSpeechUsesInstructions: true)
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_close", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Run all tests", startMilliseconds: 0, endMilliseconds: 400))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Run all tests", final: true))
    socket.server.yield(.delegationCreated(id: "del_first", target: "client", offsetMilliseconds: 400))
    #expect(try await iterator.next() == .functionCall(callID: "del_first", name: "delegate", arguments: .object([:])))

    await harness.coordinator.closeDelegation(callID: "del_first", reason: .superseded)

    #expect(!socket.commands.value.contains { command in
      switch command {
      case .appendThinking, .appendCommentary, .appendInstructions: true
      default: false
      }
    }, "Closing a superseded GPT-Live delegation must never send thinking/commentary/instructions frames that provoke speech")

    await harness.coordinator.end()
  }

  @Test
  func interimSpokenTurnClosesDelegationOnWire() async {
    let restore = preserveSettings(); defer { restore() }
    let closed = LockIsolated<[(String, VoiceDelegationCloseReason)]>([])
    let completed = LockIsolated<[(String, String)]>([])
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.usesSessionDelegator = true
    _ = state.replyWatch.step(.callPhaseChanged(.live))
    _ = state.tail.record(.user, "Check the deploy", id: "u1")
    let capture = state.tail.capture()
    state.tail.accept(capture)
    state.sessionDelegator.activeSessionID = "ses_voice"
    state.sessionDelegator.turns = [
      VoiceSessionDelegator.State.Turn(
        callID: "del_interim",
        capture: capture,
        sessionID: "ses_voice",
        title: "Voice",
        promptID: "msg_interim",
        saidTurn: 1,
        didSayInterim: true
      )
    ]
    state.delegatorWork = ["del_interim"]
    _ = state.replyWatch.step(.delegatorStarted(requestID: "del_interim"))
    _ = state.replyWatch.step(.delegatorWaiting(sessionID: "ses_voice", requestID: "del_interim", isWaiting: true))
    _ = state.replyWatch.step(.sent([
      ReplyWatch.Prompt(promptID: "msg_interim", sessionID: "ses_voice", title: "Voice")
    ]))

    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
      $0.voiceCall.closeDelegation = { id, reason in closed.withValue { $0.append((id, reason)) } }
      $0.voiceCall.completeFunction = { id, out in completed.withValue { $0.append((id, out)) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }

    await store.send(.replyWatch(.waitSucceeded(promptID: "msg_interim", reply: ""))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_interim", reply: ""))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_voice", reply: nil, promptIDs: ["msg_interim"], requestID: "del_interim"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_interim", spoken: "Done."))
    }
    await store.finish()

    #expect(completed.value.isEmpty)
    #expect(closed.value.count == 1)
    #expect(closed.value.first?.0 == "del_interim")
    #expect(closed.value.first?.1 == .coveredByInterimSpeech)
  }
}
