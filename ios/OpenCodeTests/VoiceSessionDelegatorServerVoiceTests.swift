import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

extension VoiceSessionDelegatorTests {
  // MARK: - Server Voice × Delegator Matrix, Console Fallback & Reconnect

  @Test func fourRouteByDelegatorCombinationsConfigurePayloadAndDispatchDelegationsExhaustively() async {
    let restore = preserveSettings(); defer { restore() }
    let prefs = VoiceRoutePreferences()
    @Shared(.voiceDelegatorChoice) var delegatorChoice: VoiceDelegatorChoice
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    let now = Date(timeIntervalSince1970: 9_000)

    func sessionDelegation(_ config: RealtimeSessionConfig) -> RealtimeJSON? {
      config.liveSessionConfig().sessionPayload(includeAudioFormat: false)["delegation"]
    }

    // 1. Phone Key + Built-in -> `delegation: {type: "client"}`, `unboundSpeechUsesInstructions: false`, handled by `VoiceDelegator`.
    prefs.$voiceServer.withLock { $0 = .phone }
    prefs.$openAIKey.withLock { $0 = "sk-phone" }
    $verifiedKeyFingerprint.withLock {
      $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID)
    }
    $delegatorChoice.withLock { $0 = .builtIn }

    let pkBuiltInStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let pkBuiltInConfigs = LockIsolated<[(key: String, config: RealtimeSessionConfig)]>([])
    let pkBuiltInResponded = LockIsolated(0)
    let pkBuiltInSessionSubmits = LockIsolated(0)

    let pkBuiltInStore = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { key, _, _ in
        #expect(key == "sk-phone")
        pkBuiltInResponded.withValue { $0 += 1 }
        return VoiceDelegator.Response(id: "resp_pk_bi", calls: [], text: "Built-in phone reply.")
      }
      $0.voiceSessionDelegator.submit = { _ throws(OpenCodeClientError) in
        pkBuiltInSessionSubmits.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "Unexpected session delegator submit")
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        pkBuiltInConfigs.withValue { $0.append((key, config)) }
        pkBuiltInStream.continuation.yield(.connected)
        return pkBuiltInStream.stream
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.end = { pkBuiltInStream.continuation.finish() }
    }

    await pkBuiltInStore.send(.start) {
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.diagnosesFailure = true
      $0.usesDelegator = true
      $0.usesSessionDelegator = false
    }
    await pkBuiltInStore.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
      $0.replyWatch.callPhase = .live
    }
    #expect(pkBuiltInConfigs.value.first?.key == "sk-phone")
    #expect(pkBuiltInConfigs.value.first?.config.unboundSpeechUsesInstructions == false)
    #expect(pkBuiltInConfigs.value.first.flatMap { sessionDelegation($0.config) } == .object(["type": .string("client")]))

    await pkBuiltInStore.send(.callEvent(.userTranscript(itemID: "u1", text: "Status?", final: true))) {
      $0.replyWatch.noteUserActed()
      _ = $0.tail.record(.user, "Status?", id: "u1")
      $0.captions = [.init(id: "user-u1", role: .user, text: "Status?")]
    }
    await pkBuiltInStore.send(.callEvent(.functionCall(callID: "del_pk_bi", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let cap = $0.tail.capture()
      $0.tail.accept(cap)
      $0.delegatorWork = ["del_pk_bi"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_pk_bi"))
    }
    let pkOutcome = VoiceDelegator.Outcome(reply: "Built-in phone reply.", responseID: "resp_pk_bi", unanswered: [], spoken: false)
    await pkBuiltInStore.receive(.delegatorFinished(callID: "del_pk_bi", .success(pkOutcome))) {
      $0.delegatorWork = []
      $0.delegatorResponseID = "resp_pk_bi"
      _ = $0.replyWatch.step(.sent([]))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_pk_bi", spoken: "Built-in phone reply."))
    }
    await pkBuiltInStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await pkBuiltInStore.receive(\.delegate.ended)
    #expect(pkBuiltInResponded.value == 1)
    #expect(pkBuiltInSessionSubmits.value == 0)

    // 2. Phone Key + OpenCode Session -> `delegation: {type: "client"}`, `unboundSpeechUsesInstructions: true`, handled by `VoiceSessionDelegator`.
    $delegatorChoice.withLock { $0 = .viewedSession }
    let pkSessionStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let pkSessionConfigs = LockIsolated<[(key: String, config: RealtimeSessionConfig)]>([])
    let pkSessionSubmits = LockIsolated(0)
    let pkSessionBuiltInCalls = LockIsolated(0)

    let pkSessionStore = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.promptOutbox = PromptOutbox()
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.serverID = Self.mockServerID(session: { "ses_unused" }, message: { "msg_pk_s" })
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ in
        pkSessionBuiltInCalls.withValue { $0 += 1 }
        return VoiceDelegator.Response(id: "unexpected", calls: [], text: "")
      }
      $0.voiceSessionDelegator.submit = { submission in
        pkSessionSubmits.withValue { $0 += 1 }
        return VoiceSessionDelegator.Admission(
          sessionID: session.id,
          title: session.title,
          promptID: submission.messageID,
          promptText: "delta",
          explained: true,
          contextLine: submission.contextLine
        )
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceWork.awaitReply = { _, _, _ in "Phone session reply." }
      $0.voiceCall.start = { key, config in
        pkSessionConfigs.withValue { $0.append((key, config)) }
        pkSessionStream.continuation.yield(.connected)
        return pkSessionStream.stream
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.end = { pkSessionStream.continuation.finish() }
    }

    await pkSessionStore.send(.start) {
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.diagnosesFailure = true
      $0.usesDelegator = false
      $0.usesSessionDelegator = true
    }
    await pkSessionStore.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
      $0.replyWatch.callPhase = .live
    }
    #expect(pkSessionConfigs.value.first?.key == "sk-phone")
    #expect(pkSessionConfigs.value.first?.config.unboundSpeechUsesInstructions == true)
    #expect(pkSessionConfigs.value.first.flatMap { sessionDelegation($0.config) } == .object(["type": .string("client")]))

    await pkSessionStore.send(.callEvent(.userTranscript(itemID: "u2", text: "Fix build.", final: true))) {
      $0.replyWatch.noteUserActed()
      _ = $0.tail.record(.user, "Fix build.", id: "u2")
      $0.captions = [.init(id: "user-u2", role: .user, text: "Fix build.")]
    }
    await pkSessionStore.send(.callEvent(.functionCall(callID: "del_pk_s", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let cap = $0.tail.capture()
      $0.sessionDelegator.activeSessionID = session.id
      $0.sessionDelegator.turns = [
        .init(callID: "del_pk_s", capture: cap, sessionID: session.id, admitting: true, saidTurn: 2)
      ]
      $0.delegatorWork = ["del_pk_s"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_pk_s"))
    }
    let pkExpectedContext = #"[iPhone context] Call on session "Session View" (ses_view) · "# + VoiceScreenVisibility.notLooking.unseenNote!
    let pkExpectedAdmission = VoiceSessionDelegator.Admission(
      sessionID: session.id,
      title: session.title,
      promptID: "msg_pk_s",
      promptText: "delta",
      explained: true,
      contextLine: pkExpectedContext
    )
    await pkSessionStore.receive(.delegate(.promptAdmitted(sessionID: session.id)))
    await pkSessionStore.receive(.sessionDelegatorAdmitted(callID: "del_pk_s", pkExpectedAdmission)) {
      $0.tail.accept($0.sessionDelegator.turns[0].capture)
      $0.sessionDelegator.lastContextBySession[session.id] = pkExpectedContext
      $0.handoffs[session.id] = .init(lastDelegationAt: now, compactionID: nil)
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].title = session.title
      $0.sessionDelegator.turns[0].promptID = "msg_pk_s"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: session.id, requestID: "del_pk_s", isWaiting: true))
      var prompt = ReplyWatch.Prompt(promptID: "msg_pk_s", sessionID: session.id, title: session.title)
      prompt.saidTurn = 2
      _ = $0.replyWatch.step(.sent([prompt]))
    }
    await pkSessionStore.receive(.replyWatch(.waitSucceeded(promptID: "msg_pk_s", reply: "Phone session reply."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_pk_s", reply: "Phone session reply."))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: session.id, reply: "Phone session reply.", promptIDs: ["msg_pk_s"], requestID: "del_pk_s"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_pk_s", spoken: "Phone session reply."))
    }
    await pkSessionStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await pkSessionStore.receive(\.delegate.ended)
    #expect(pkSessionSubmits.value == 1)
    #expect(pkSessionBuiltInCalls.value == 0)

    // 3. Server Voice + Built-in (no phone key!) -> `delegation: {type: "responses", ...}`, `unboundSpeechUsesInstructions: false`, handled by `VoiceDelegator.runOnCall`.
    prefs.$voiceServer.withLock { $0 = .automatic }
    prefs.$openAIKey.withLock { $0 = nil }
    $verifiedKeyFingerprint.withLock { $0 = nil }
    prefs.$provider.withLock { $0 = .openAI }
    prefs.$support.withLock { $0[server.persistenceID] = .supported }
    prefs.$voiceModels.withLock { $0[server.persistenceID] = .listed([ServerVoiceModel(model: "gpt-live-1", provider: "openai", available: true)]) }
    $delegatorChoice.withLock { $0 = .builtIn }

    let svBuiltInStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let svBuiltInConfigs = LockIsolated<[(key: String, config: RealtimeSessionConfig)]>([])
    let svBuiltInRounds = LockIsolated(0)
    let svBuiltInSessionSubmits = LockIsolated(0)

    var svBuiltInInitial = VoiceFeature.State(server: server, session: session)
    svBuiltInInitial.serverVoiceSupport = .supported

    let svBuiltInStore = TestStore(initialState: svBuiltInInitial) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Server Built-in must run onCall, not phone /v1/responses")
      }
      $0.voiceSessionDelegator.submit = { _ throws(OpenCodeClientError) in
        svBuiltInSessionSubmits.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "Unexpected session delegator submit")
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        svBuiltInConfigs.withValue { $0.append((key, config)) }
        svBuiltInStream.continuation.yield(.connected)
        return svBuiltInStream.stream
      }
      $0.voiceCall.delegatorRound = { id in
        #expect(id == "del_sv_bi")
        svBuiltInRounds.withValue { $0 += 1 }
        return .success(VoiceDelegator.Response(id: "resp_sv_bi", calls: [], text: "Server built-in reply."))
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.end = { svBuiltInStream.continuation.finish() }
    }

    await svBuiltInStore.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: server.friendlyName, brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.usesDelegator = true
      $0.usesSessionDelegator = false
    }
    await svBuiltInStore.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
      $0.replyWatch.callPhase = .live
    }
    #expect(svBuiltInConfigs.value.first?.key.isEmpty == true)
    #expect(svBuiltInConfigs.value.first?.config.unboundSpeechUsesInstructions == false)
    let svBuiltInDelegation = svBuiltInConfigs.value.first.flatMap { sessionDelegation($0.config) }
    #expect(svBuiltInDelegation?["type"] == .string("responses"))
    #expect(svBuiltInDelegation?["responses"]?["model"] == .string(VoiceDelegator.model))

    await svBuiltInStore.send(.callEvent(.serverDelegation(callID: "del_sv_bi"))) {
      $0.replyWatch.noteUserActed()
      let cap = $0.tail.capture()
      $0.tail.accept(cap)
      $0.delegatorWork = ["del_sv_bi"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_sv_bi"))
    }
    let svOutcome = VoiceDelegator.Outcome(reply: "Server built-in reply.", responseID: "resp_sv_bi", unanswered: [], spoken: true)
    await svBuiltInStore.receive(.delegatorFinished(callID: "del_sv_bi", .success(svOutcome))) {
      $0.delegatorWork = []
      $0.delegatorResponseID = "resp_sv_bi"
      _ = $0.replyWatch.step(.sent([]))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_sv_bi", spoken: "Server built-in reply."))
    }
    await svBuiltInStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await svBuiltInStore.receive(\.delegate.ended)
    #expect(svBuiltInRounds.value == 1)
    #expect(svBuiltInSessionSubmits.value == 0)

    // 4. Server Voice + OpenCode Session (no phone key!) -> `delegation: {type: "client"}`, `unboundSpeechUsesInstructions: true`, handled by `VoiceSessionDelegator`.
    $delegatorChoice.withLock { $0 = .viewedSession }
    let svSessionStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let svSessionConfigs = LockIsolated<[(key: String, config: RealtimeSessionConfig)]>([])
    let svSessionSubmits = LockIsolated(0)
    let svSessionBuiltInRounds = LockIsolated(0)

    var svSessionInitial = VoiceFeature.State(server: server, session: session)
    svSessionInitial.serverVoiceSupport = .supported

    let svSessionStore = TestStore(initialState: svSessionInitial) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.promptOutbox = PromptOutbox()
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.serverID = Self.mockServerID(session: { "ses_unused" }, message: { "msg_sv_s" })
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Built-in must not run when OpenCode Session is chosen")
      }
      $0.voiceSessionDelegator.submit = { submission in
        svSessionSubmits.withValue { $0 += 1 }
        return VoiceSessionDelegator.Admission(
          sessionID: session.id,
          title: session.title,
          promptID: submission.messageID,
          promptText: "server-delta",
          explained: true,
          contextLine: submission.contextLine
        )
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceWork.awaitReply = { _, _, _ in "Server session reply." }
      $0.voiceCall.start = { key, config in
        svSessionConfigs.withValue { $0.append((key, config)) }
        svSessionStream.continuation.yield(.connected)
        return svSessionStream.stream
      }
      $0.voiceCall.delegatorRound = { _ in
        svSessionBuiltInRounds.withValue { $0 += 1 }
        return .failure(OpenCodeClientError(message: "Unexpected server round"))
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.end = { svSessionStream.continuation.finish() }
    }

    await svSessionStore.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: server.friendlyName, brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.usesDelegator = false
      $0.usesSessionDelegator = true
    }
    await svSessionStore.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
      $0.replyWatch.callPhase = .live
    }
    #expect(svSessionConfigs.value.first?.key.isEmpty == true, "Server Voice + OpenCode Session needs no phone OpenAI key")
    #expect(svSessionConfigs.value.first?.config.unboundSpeechUsesInstructions == true)
    #expect(svSessionConfigs.value.first.flatMap { sessionDelegation($0.config) } == .object(["type": .string("client")]))

    await svSessionStore.send(.callEvent(.userTranscript(itemID: "u4", text: "Deploy.", final: true))) {
      $0.replyWatch.noteUserActed()
      _ = $0.tail.record(.user, "Deploy.", id: "u4")
      $0.captions = [.init(id: "user-u4", role: .user, text: "Deploy.")]
    }
    await svSessionStore.send(.callEvent(.functionCall(callID: "del_sv_s", name: "delegate", arguments: .object([:])))) {
      $0.replyWatch.noteUserActed()
      let cap = $0.tail.capture()
      $0.sessionDelegator.activeSessionID = session.id
      $0.sessionDelegator.turns = [
        .init(callID: "del_sv_s", capture: cap, sessionID: session.id, admitting: true, saidTurn: 2)
      ]
      $0.delegatorWork = ["del_sv_s"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_sv_s"))
    }
    let svExpectedAdmission = VoiceSessionDelegator.Admission(
      sessionID: session.id,
      title: session.title,
      promptID: "msg_sv_s",
      promptText: "server-delta",
      explained: true,
      contextLine: pkExpectedContext
    )
    await svSessionStore.receive(.delegate(.promptAdmitted(sessionID: session.id)))
    await svSessionStore.receive(.sessionDelegatorAdmitted(callID: "del_sv_s", svExpectedAdmission)) {
      $0.tail.accept($0.sessionDelegator.turns[0].capture)
      $0.sessionDelegator.lastContextBySession[session.id] = pkExpectedContext
      $0.handoffs[session.id] = .init(lastDelegationAt: now, compactionID: nil)
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].title = session.title
      $0.sessionDelegator.turns[0].promptID = "msg_sv_s"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: session.id, requestID: "del_sv_s", isWaiting: true))
      var prompt = ReplyWatch.Prompt(promptID: "msg_sv_s", sessionID: session.id, title: session.title)
      prompt.saidTurn = 2
      _ = $0.replyWatch.step(.sent([prompt]))
    }
    await svSessionStore.receive(.replyWatch(.waitSucceeded(promptID: "msg_sv_s", reply: "Server session reply."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_sv_s", reply: "Server session reply."))
      $0.sessionDelegator.turns.removeAll()
      $0.delegatorWork.removeAll()
      $0.sessionDelegator.activeSessionID = nil
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: session.id, reply: "Server session reply.", promptIDs: ["msg_sv_s"], requestID: "del_sv_s"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_sv_s", spoken: "Server session reply."))
    }
    await svSessionStore.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await svSessionStore.receive(\.delegate.ended)
    #expect(svSessionSubmits.value == 1)
    #expect(svSessionBuiltInRounds.value == 0)
  }

  @Test func serverVoiceConsoleClientDelegationRejectionFallsBackToBuiltInWithNoteExhaustively() async {
    let restore = preserveSettings(); defer { restore() }
    let prefs = VoiceRoutePreferences()
    @Shared(.voiceDelegatorChoice) var delegatorChoice: VoiceDelegatorChoice
    let now = Date(timeIntervalSince1970: 9_500)

    prefs.$provider.withLock { $0 = .openAI }
    prefs.$support.withLock { $0[server.persistenceID] = .supported }
    prefs.$voiceModels.withLock {
      $0[server.persistenceID] = .listed([
        ServerVoiceModel(model: "gpt-live-1", provider: "opencode", available: true)
      ])
    }
    $delegatorChoice.withLock { $0 = .automaticSession }

    var initial = VoiceFeature.State(server: server, session: session)
    initial.serverVoiceSupport = .supported

    let callStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let startedConfigs = LockIsolated<[RealtimeSessionConfig]>([])
    let builtInRounds = LockIsolated(0)

    let store = TestStore(initialState: initial) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Server fallback must use onCall Responses delegation")
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        let attempt = startedConfigs.withValue { $0.append(config); return $0.count }
        if attempt == 1 {
          throw RealtimeClientError.closed("Couldn’t start voice: Invalid value: ’client’.")
        }
        callStream.continuation.yield(.connected)
        return callStream.stream
      }
      $0.voiceCall.delegatorRound = { id in
        #expect(id == "del_console_fb")
        builtInRounds.withValue { $0 += 1 }
        return .success(VoiceDelegator.Response(id: "resp_console_fb", calls: [], text: "Handled via Built-in fallback."))
      }
      $0.voiceCall.end = { callStream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: server.friendlyName, brand: .openCode)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.usesDelegator = false
      $0.usesSessionDelegator = true
    }
    await store.receive(
      .callRouteResolved(
        .server(.openAI(.gptLive)),
        usesDelegator: true,
        usesSessionDelegator: false,
        note: VoiceFeature.builtInFallbackNote
      )
    ) {
      $0.usesDelegator = true
      $0.usesSessionDelegator = false
      $0.callNote = VoiceFeature.builtInFallbackNote
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
      $0.replyWatch.callPhase = .live
    }

    #expect(startedConfigs.value.count == 2)
    #expect(startedConfigs.value[0].liveDelegation == .client)
    #expect(startedConfigs.value[0].unboundSpeechUsesInstructions == true)
    let retryDelegation = startedConfigs.value[1].liveSessionConfig().sessionPayload(includeAudioFormat: false)["delegation"]
    #expect(retryDelegation?["type"] == .string("responses"))
    #expect(startedConfigs.value[1].unboundSpeechUsesInstructions == false)
    #expect(store.state.captionTargets.first?.text == VoiceFeature.builtInFallbackNote)
    #expect(delegatorChoice == .automaticSession, "Saved preference stays untouched when one call falls back")

    await store.send(.callEvent(.serverDelegation(callID: "del_console_fb"))) {
      $0.replyWatch.noteUserActed()
      let cap = $0.tail.capture()
      $0.tail.accept(cap)
      $0.delegatorWork = ["del_console_fb"]
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "del_console_fb"))
    }
    let outcome = VoiceDelegator.Outcome(reply: "Handled via Built-in fallback.", responseID: "resp_console_fb", unanswered: [], spoken: true)
    await store.receive(.delegatorFinished(callID: "del_console_fb", .success(outcome))) {
      $0.delegatorWork = []
      $0.delegatorResponseID = "resp_console_fb"
      _ = $0.replyWatch.step(.sent([]))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "del_console_fb", spoken: "Handled via Built-in fallback."))
    }
    await store.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await store.receive(\.delegate.ended)
    #expect(builtInRounds.value == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func serverVoiceReconnectPreservesClientDelegationInBrokerSessionRequests() async throws {
    let brokerRequests = LockIsolated<[ServerVoiceSessionRequest]>([])
    let sockets = LockIsolated<[LiveCallCoordinatorTests.FakeLiveSocket]>([])
    let (opened, openedCont) = AsyncStream<LiveCallCoordinatorTests.FakeLiveSocket>.makeStream()
    let (captureStream, captureCont) = AsyncStream<Data>.makeStream()
    let (audioStream, audioCont) = AsyncStream<VoiceAudioEvent>.makeStream()
    defer {
      captureCont.finish()
      audioCont.finish()
    }

    let coordinator = LiveCallCoordinator(
      timing: VoiceCallTiming(
        rotateAfter: 3_000,
        forceRotateAfter: 3_500,
        retryDelays: [0.01, 0.01],
        liveDelegationSettle: .zero,
        liveTranscriptSettle: .seconds(5),
        liveAcknowledgementWait: .zero,
        liveUnbackedClaimWait: VoiceCallTiming.sessionDelegatorUnbackedClaimWait,
        liveAppendQuiet: .zero
      )
    )

    let route = VoiceRoute.server(.openAI(.gptLive))
    var context = VoiceInstructions.Context(
      sessionTitle: session.title,
      directoryName: "project",
      recentMessages: [],
      previousTail: [],
      previousEndedAt: nil,
      isNewSession: false,
      managesSessions: true,
      viewing: nil
    )
    context.managesSessions = true
    let realtimeConfig = route.sessionConfig(
      voice: .marin,
      context: context,
      isAtEar: false,
      server: server,
      delegation: .client,
      unboundSpeechUsesInstructions: true
    )

    let live = LiveClient(connect: { key, config in
      #expect(key.isEmpty)
      let broker = try #require(VoiceBrokerTransport(config: config))
      let answer = try await withDependencies {
        $0.serverVoice.createSession = { requestedServer, request in
          #expect(requestedServer == server)
          brokerRequests.withValue { $0.append(request) }
          return .webrtc(sdp: "v=0-answer")
        }
      } operation: {
        try await broker.exchange(config: config, sdp: "v=0-offer")
      }
      #expect(answer == "v=0-answer")
      let socket = LiveCallCoordinatorTests.FakeLiveSocket(config: config)
      sockets.withValue { $0.append(socket) }
      openedCont.yield(socket)
      return LiveConnection(
        events: socket.events,
        send: { try socket.send($0) },
        close: { await socket.close() }
      )
    })

    let audio = VoiceAudioClient(start: {
      VoiceAudioLevels.shared.reset()
      return VoiceAudioSession(
        capture: captureStream,
        events: audioStream,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        stop: {}
      )
    })

    let events = try await coordinator.start(
      apiKey: "",
      config: realtimeConfig.liveSessionConfig(),
      live: live,
      audio: audio
    )
    var eventIter = events.makeAsyncIterator()
    var socketIter = opened.makeAsyncIterator()

    let firstSocket = try #require(await socketIter.next())
    firstSocket.server.yield(.sessionStarted(id: "live_sv_1", expiresAt: nil))
    #expect(try await eventIter.next() == .connected)
    #expect(brokerRequests.value.count == 1)
    #expect(brokerRequests.value[0].session?["delegation"] == .object(["type": .string("client")]))
    #expect(brokerRequests.value[0].session?["input"] == nil)

    firstSocket.server.yield(.inputTranscriptDelta(delta: "Check server voice.", startMilliseconds: 0, endMilliseconds: 300))
    #expect(try await eventIter.next() == .userTranscript(itemID: "live-u-1", text: "Check server voice.", final: true))
    firstSocket.server.yield(.delegationCreated(id: "del_sv_1", target: "client", offsetMilliseconds: 300))
    #expect(try await eventIter.next() == .functionCall(callID: "del_sv_1", name: "delegate", arguments: .object([:])))

    // Expire the first WebRTC session so `LiveCallCoordinator` reconnects via `open(seeded: true)` through `VoiceBrokerTransport`.
    firstSocket.server.yield(.sessionClosed(reason: .expired, usageSeconds: nil))
    let secondSocket = try #require(await socketIter.next())
    secondSocket.server.yield(.sessionStarted(id: "live_sv_2", expiresAt: nil))
    while let nextEvent = try await eventIter.next() {
      if nextEvent == .reconnected { break }
    }

    #expect(brokerRequests.value.count == 2)
    #expect(
      brokerRequests.value[1].session?["delegation"] == .object(["type": .string("client")]),
      "Server Voice reconnect must re-send client delegation alongside seeded input"
    )
    #expect(brokerRequests.value[1].session?["input"] != nil)

    await coordinator.end()
  }

  @Test func serverVoiceMoveOnToPhoneKeyPreservesOpenCodeSessionDelegatorExhaustively() async {
    let restore = preserveSettings(); defer { restore() }
    let prefs = VoiceRoutePreferences()
    @Shared(.voiceDelegatorChoice) var delegatorChoice: VoiceDelegatorChoice
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    let now = Date(timeIntervalSince1970: 9_800)

    prefs.$provider.withLock { $0 = .openAI }
    prefs.$voiceServer.withLock { $0 = .automatic }
    prefs.$support.withLock { $0[server.persistenceID] = .unknown }
    prefs.$openAIKey.withLock { $0 = "sk-fallback" }
    $verifiedKeyFingerprint.withLock {
      $0 = VoiceKeyFingerprint.make(key: "sk-fallback", model: VoiceEngine.gptLive.modelID)
    }
    $delegatorChoice.withLock { $0 = .viewedSession }

    let callStream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let started = LockIsolated<[(key: String, config: RealtimeSessionConfig)]>([])

    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.experimentalFeatures = .enabling([.voiceSessionDelegator])
      $0.serverVoice.checkSupport = { _ in .unsupported }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        started.withValue { $0.append((key, config)) }
        callStream.continuation.yield(.connected)
        return callStream.stream
      }
      $0.voiceCall.end = { callStream.continuation.finish() }
    }

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: server.friendlyName, brand: .openAI)
      $0.activeRoute = .server(.openAI(.gptLive))
      $0.startedTarget = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      $0.usesDelegator = false
      $0.usesSessionDelegator = true
    }
    await store.receive(.serverVoiceSupportUpdated(.unsupported)) {
      $0.serverVoiceSupport = .unsupported
      $0.$serverVoiceSupportByServer.withLock { $0[server.persistenceID] = .unsupported }
    }
    await store.receive(.delegate(.serverVoiceSupportChanged(.unsupported)))
    await store.receive(.callPlaceChanged(nil)) {
      $0.callPlace = nil
    }
    await store.receive(.callRouteResolved(.phoneKey(.gptLive), usesDelegator: false, usesSessionDelegator: true)) {
      $0.activeRoute = .phoneKey(.gptLive)
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
      $0.replyWatch.callPhase = .live
    }
    #expect(started.value.first?.key == "sk-fallback")
    #expect(started.value.first?.config.liveDelegation == .client)
    #expect(started.value.first?.config.unboundSpeechUsesInstructions == true)

    await store.send(.endTapped) {
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
      $0.persistTranscript(endedAt: now)
      $0.phase = .ended
    }
    await store.receive(\.delegate.ended)
  }
}
