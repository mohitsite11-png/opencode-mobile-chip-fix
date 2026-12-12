import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
struct LiveDelegationFeatureTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  @Test func clientDelegationBuildsPromptFromAccumulatedUserTranscriptsWithoutBlockingConversation() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let (releaseReply, replyContinuation) = AsyncStream<String>.makeStream()
    let submitted = LockIsolated<[String]>([])
    let completed = LockIsolated<[(String, String)]>([])

    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append((callID, output)) } }
      $0.voiceWork.submit = { _, text in
        submitted.withValue { $0.append(text) }
        return VoiceWorkAdmission(promptID: "msg_live_1")
      }
      $0.voiceWork.awaitReply = { _, _, _ in
        for await value in releaseReply { return value }
        return nil
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    store.state.$voiceEngine.withLock { $0 = .gptLive }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    // User speaks across two utterances before GPT-Live delegates.
    continuation.yield(.userTranscript(itemID: "live-u-1", text: "Can you check why the upload test is failing?", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.assistantDone(itemID: "live-a-1", text: "Which target?"))
    await store.receive(\.callEvent)
    continuation.yield(.userTranscript(itemID: "live-u-2", text: "In OpenCodeTests.", final: true))
    await store.receive(\.callEvent)

    // GPT-Live client delegation has empty tool arguments.
    continuation.yield(.functionCall(callID: "item_del_1", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)

    // Verify the bubble instruction has the user's own combined words and app context.
    let prompt = try! #require(submitted.value.first)
    let parsed = try! #require(VoiceHandoff.parse(prompt))
    #expect(parsed.instruction == "Can you check why the upload test is failing? In OpenCodeTests.")
    #expect(parsed.transcriptDelta == [
      "user: Can you check why the upload test is failing?",
      "assistant: Which target?",
      "user: In OpenCodeTests.",
    ])
    #expect(parsed.context?.contains("Session \"Voice lab\" in project \"project\".") == true)

    // Conversation continues non-blocking while the OpenCode session is still working!
    continuation.yield(.userTranscript(itemID: "live-u-3", text: "While that runs, how are we doing?", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.assistantDelta(itemID: "live-a-2", delta: "Still running the test suite."))
    await store.receive(\.callEvent)
    #expect(store.state.isWorking)
    #expect(store.state.captions.last?.text == "While that runs, how are we doing?")

    // Now the OpenCode session finishes and feeds the result back for item_del_1.
    replyContinuation.yield("The upload test passed after freeing the port.")
    replyContinuation.finish()
    await store.receive(\.workReplied) { $0.pendingWork = [] }
    #expect(completed.value.first?.0 == "item_del_1")
    #expect(completed.value.first?.1 == "[COMPLETE] The upload test passed after freeing the port.")

    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  @Test func capabilityDiscoveryScenariosDelegateExternalDataUnknownIntegrationsUnavailableSourcesAndPendingFollowUps() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let pendingReplies = LockIsolated<[String: AsyncStream<String>.Continuation]>([:])
    let submitted = LockIsolated<[(promptID: String, instruction: String)]>([])
    let completed = LockIsolated<[String: String]>([:])
    let nextPromptNumber = LockIsolated(0)

    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0[callID] = output } }
      $0.voiceWork.submit = { _, text in
        let n = nextPromptNumber.withValue { $0 += 1; return $0 }
        let promptID = "msg_cap_\(n)"
        let instruction = VoiceHandoff.parse(text)?.instruction ?? ""
        submitted.withValue { $0.append((promptID, instruction)) }
        return VoiceWorkAdmission(promptID: promptID)
      }
      $0.voiceWork.awaitReply = { _, _, promptID in
        let (stream, cont) = AsyncStream<String>.makeStream()
        pendingReplies.withValue { $0[promptID] = cont }
        for await reply in stream { return reply }
        return nil
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    store.state.$voiceEngine.withLock { $0 = .gptLive }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    let scenarios: [(callID: String, userUtterance: String, sessionReply: String)] = [
      // 1. Messages (fictional)
      ("del_messages", "My friend Jordan texted me, what did they say?", "Jordan said dinner is moved to 7:30 PM at Harbor Noodle."),
      // 2. Mail (fictional)
      ("del_mail", "Check if the receipt from Northwind Books arrived in my email.", "Northwind Books sent receipt #NW-4021 for $34.00."),
      // 3. Purchase history (fictional)
      ("del_purchases", "Look up when I ordered the desk lamp in my purchase history.", "Ordered on September 14 for $68.00; delivered September 17."),
      // 4. Unknown integration (fictional)
      ("del_unknown", "Check the deploy status in AcmeDeploy.", "No AcmeDeploy CLI or credentials are configured in this workspace."),
      // 5. Unavailable source (fictional narrow blocker)
      ("del_unavailable", "Read the notes from the external backup drive.", "The backup volume /Volumes/FieldArchive is not mounted."),
    ]

    for (index, scenario) in scenarios.enumerated() {
      let promptID = "msg_cap_\(index + 1)"
      continuation.yield(.userTranscript(itemID: "u_\(scenario.callID)", text: scenario.userUtterance, final: true))
      await store.receive(\.callEvent)
      continuation.yield(.functionCall(callID: scenario.callID, name: "delegate", arguments: .object([:])))
      await store.receive(\.callEvent)
      await store.receive(\.workAdmitted)

      #expect(submitted.value.last?.instruction == scenario.userUtterance)
      pendingReplies.value[promptID]?.yield(scenario.sessionReply)
      pendingReplies.value[promptID]?.finish()
      await store.receive(\.workReplied)
      #expect(completed.value[scenario.callID] == "[COMPLETE] \(scenario.sessionReply)")
    }

    // 6. Pending delegation: a follow-up while the first request is still running delegates immediately to steer it.
    continuation.yield(.userTranscript(itemID: "u_pending_1", text: "Search all test logs for timeouts.", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_pending_1", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    #expect(store.state.pendingWork.count == 1)

    // Follow-up arrives before del_pending_1 finishes: still delegates!
    continuation.yield(.userTranscript(itemID: "u_pending_2", text: "Actually only check the last two runs, how is it going?", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_pending_2", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    #expect(store.state.pendingWork.count == 2)
    #expect(submitted.value.last?.instruction == "Actually only check the last two runs, how is it going?")

    pendingReplies.value["msg_cap_6"]?.yield("Checked the last two runs: zero timeouts.")
    pendingReplies.value["msg_cap_6"]?.finish()
    pendingReplies.value["msg_cap_7"]?.yield("Wrapped up with the last two runs.")
    pendingReplies.value["msg_cap_7"]?.finish()
    await store.receive(\.workReplied)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  /// D2: the voice agent owns follow-ups and corrections. Words that land
  /// after a delegation never steer the session on their own; the next
  /// delegation carries everything said since the previous one.
  @Test func lateWordsWaitForTheNextDelegationWhichCarriesEverythingSinceThePreviousOne() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let (firstSubmitGateStream, firstSubmitGate) = AsyncStream<Void>.makeStream()
    let (enteredFirstSubmit, enterFirstContinuation) = AsyncStream<Void>.makeStream()
    let pendingReplies = LockIsolated<[String: AsyncStream<String>.Continuation]>([:])
    let submitted = LockIsolated<[String]>([])

    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceWork.submit = { _, text throws(OpenCodeClientError) in
        let count = submitted.withValue {
          $0.append(text)
          return $0.count
        }
        if count == 1 {
          enterFirstContinuation.yield()
          for await _ in firstSubmitGateStream { break }
        }
        return VoiceWorkAdmission(promptID: "msg_\(count)")
      }
      $0.voiceWork.awaitReply = { _, _, promptID in
        let (stream, cont) = AsyncStream<String>.makeStream()
        pendingReplies.withValue { $0[promptID] = cont }
        for await reply in stream { return reply }
        return nil
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    store.state.$voiceEngine.withLock { $0 = .gptLive }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    // 1. A delegation goes out with what was said so far, labelled by the acknowledgement.
    continuation.yield(.userTranscript(itemID: "live-u-1", text: "Check why the upload test", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_1", name: "delegate", arguments: .object(["text": .string("Checking the upload test.")])))
    await store.receive(\.callEvent)
    for await _ in enteredFirstSubmit { break }

    // 2. The utterance keeps going while the first prompt is in flight, and after it lands:
    // the caption updates in place, and nothing else is sent.
    continuation.yield(.userTranscript(itemID: "live-u-1", text: "Check why the upload test is failing", final: true))
    await store.receive(\.callEvent)
    firstSubmitGate.yield()
    firstSubmitGate.finish()
    await store.receive(\.workAdmitted)
    continuation.yield(.userTranscript(itemID: "live-u-1", text: "Check why the upload test is failing on staging.", final: true))
    await store.receive(\.callEvent)
    #expect(store.state.captions.map(\.id) == ["user-live-u-1"])
    #expect(store.state.captions.first?.text == "Check why the upload test is failing on staging.")
    try? await Task.sleep(for: .milliseconds(30))
    #expect(submitted.value.count == 1, "Late words never send a second steer prompt")
    #expect(store.state.pendingWork.first?.promptID == "msg_1")

    // 3. A correction: the voice agent delegates again, and that delegation
    // carries everything said since the first one.
    continuation.yield(.assistantDone(itemID: "live-a-1", text: "Checking the upload test."))
    await store.receive(\.callEvent)
    continuation.yield(.userTranscript(itemID: "live-u-2", text: "Actually only the last run.", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_2", name: "delegate", arguments: .object(["text": .string("Checking the last staging run.")])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    #expect(submitted.value.count == 2)
    let first = try! #require(VoiceHandoff.parse(submitted.value[0]))
    #expect(first.instruction == "Check why the upload test")
    #expect(first.framing == "Checking the upload test.")
    let correction = try! #require(VoiceHandoff.parse(submitted.value[1]))
    #expect(correction.instruction == "is failing on staging. Actually only the last run.")
    #expect(correction.framing == "Checking the last staging run.")
    #expect(correction.transcriptDelta == [
      "user (updated utterance): Check why the upload test is failing on staging.",
      "assistant: Checking the upload test.",
      "user: Actually only the last run.",
    ])
    #expect(store.state.pendingWork.map(\.promptID) == ["msg_1", "msg_2"])

    pendingReplies.value["msg_1"]?.yield("Superseded by the correction.")
    pendingReplies.value["msg_1"]?.finish()
    pendingReplies.value["msg_2"]?.yield("The last staging run failed on a timeout.")
    pendingReplies.value["msg_2"]?.finish()
    await store.receive(\.workReplied)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }

  /// D4a: the long header goes once per call per session, and again after
  /// the session compacts or after a long gap; otherwise the short marker.
  @Test func theLongHeaderGoesOncePerCallPerSessionAndAfterCompactionOrALongGap() async {
    let submitted = LockIsolated<[String]>([])
    let clock = LockIsolated(Date(timeIntervalSince1970: 1_000))
    // Each call gets its own event stream.
    let calls = LockIsolated<[AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation]>([])
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date = DateGenerator { clock.value }
      $0.voiceCall.start = { _, _ in
        let (stream, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
        calls.withValue { $0.append(continuation) }
        return stream
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceWork.submit = { _, text in
        let count = submitted.withValue { $0.append(text); return $0.count }
        return VoiceWorkAdmission(promptID: "msg_\(count)")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "Done." }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    store.state.$voiceEngine.withLock { $0 = .gptLive }

    func call() -> AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation { calls.value.last! }
    var count = 0
    func delegate(after seconds: TimeInterval = 5) async -> String {
      clock.withValue { $0.addTimeInterval(seconds) }
      count += 1
      call().yield(.userTranscript(itemID: "u_\(count)", text: "Request \(count).", final: true))
      await store.receive(\.callEvent)
      call().yield(.functionCall(callID: "del_\(count)", name: "delegate", arguments: .object([:])))
      await store.receive(\.callEvent)
      await store.receive(\.workAdmitted)
      await store.receive(\.workReplied)
      let prompt = submitted.value[count - 1]
      #expect(VoiceHandoff.parse(prompt)?.instruction == "Request \(count).", "Both forms parse")
      return prompt
    }
    func isFull(_ prompt: String) -> Bool { prompt.hasPrefix(VoiceHandoff.header + "\n") }
    func isContinued(_ prompt: String) -> Bool { prompt.hasPrefix(VoiceHandoff.continuedHeader + "\n") }

    await store.send(.start)
    while calls.value.isEmpty { await Task.yield() }
    call().yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    // First into the session: full. Repeats: short.
    #expect(isFull(await delegate()))
    #expect(isContinued(await delegate()))
    #expect(isContinued(await delegate(after: 29 * 60)), "Within the lapse")

    // The session compacted: the summary dropped the explanation.
    await store.send(.compactionObserved(.init(sessionID: "ses_voice", compactionID: "cmp_1")))
    #expect(isFull(await delegate()))
    #expect(isContinued(await delegate()))
    // A compaction seen in another session doesn't count here.
    await store.send(.compactionObserved(.init(sessionID: "ses_elsewhere", compactionID: "cmp_x")))
    #expect(isContinued(await delegate()))

    // A long gap without a delegation.
    #expect(isFull(await delegate(after: VoiceHandoff.headerLapse + 1)))
    #expect(isContinued(await delegate()))

    // A new call explains itself again.
    await store.send(.endTapped)
    await store.receive(\.delegate.ended)
    await store.send(.start)
    while calls.value.count < 2 { await Task.yield() }
    call().yield(.connected)
    await store.receive(\.callEvent)
    #expect(isFull(await delegate()))

    call().finish()
    await store.skipReceivedActions()
  }

  @Test func theSessionScreenReportsTheNewestFinishedCompactionOnlyDuringACall() {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [
      .compaction(id: "cmp_old", info: OpenCodeCompaction(status: .completed)),
      .userText(id: "msg_1", text: "Hello"),
      .compaction(id: "cmp_new", info: OpenCodeCompaction(status: .completed)),
      .compaction(id: "cmp_running", info: OpenCodeCompaction(status: .running)),
    ])
    #expect(state.voiceCompaction == nil, "No call, no scan")
    state.voice = VoiceFeature.State(server: server, session: session)
    #expect(state.voiceCompaction == .init(sessionID: "ses_voice", compactionID: "cmp_new"), "A running compaction hasn't dropped anything yet")
    state.voice?.target.sessionID = "ses_elsewhere"
    #expect(state.voiceCompaction == nil, "Only the call's own session")
  }

  /// A request on its way when the call moves still goes to its session,
  /// header and all, so coming back doesn't explain the call again.
  @Test func movingAwayBeforeAHeaderIsAdmittedKeepsItsRequest() {
    let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)
    var tail = VoiceTranscriptTail()
    let capture = tail.capture()
    var voice = VoiceFeature.State(server: server, session: session)
    voice.handoffs["ses_voice"] = .init(lastDelegationAt: Date(timeIntervalSince1970: 0), compactionID: nil)
    voice.pendingWork = [.init(callID: "del_1", capture: capture, explainsHeader: true, target: voice.target, move: voice.moves)]
    voice.retarget(to: other)
    #expect(voice.pendingWork.map(\.callID) == ["del_1"])
    #expect(voice.pendingWork.first?.target?.sessionID == "ses_voice")
    #expect(voice.handoffs["ses_voice"] != nil)
    #expect(voice.abandonedCallIDs.isEmpty)
    #expect(!voice.hasAdmittedWork, "Its run is the other session's, not this one's")
  }

  /// A compaction that happened while the call was elsewhere is seen when
  /// the call arrives, not only when a later one lands.
  @Test func aCallArrivingInASessionKnowsItsLatestCompaction() async {
    let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)
    let project = OpenCodeProject(id: "p", name: "project", directory: "/Users/kit/project")
    let compacted: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_1", text: "Hello"),
      .compaction(id: "cmp_1", info: OpenCodeCompaction(status: .completed)),
    ]
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [session, other], activeSessionIDs: []))
    home.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let detail = home.makeDetail(for: other, cachedItems: compacted)
    #expect(detail.voice?.compactions["ses_other"] == "cmp_1", "Moved by the drawer")

    let store = TestStore(initialState: SessionFeature.State(server: server, session: other, cachedItems: compacted)) {
      SessionFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voiceTapped)
    #expect(store.state.voice?.compactions["ses_other"] == "cmp_1", "Started here")
    await store.skipInFlightEffects()
  }

  @Test func aFailedFirstDelegationLeavesTheHeaderForTheNext() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let submitted = LockIsolated<[String]>([])
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceWork.submit = { _, text throws(OpenCodeClientError) in
        let count = submitted.withValue { $0.append(text); return $0.count }
        if count == 1 { throw OpenCodeClientError(message: "HTTP 503") }
        return VoiceWorkAdmission(promptID: "msg_\(count)")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "Done." }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent)
    for index in 1...2 {
      continuation.yield(.userTranscript(itemID: "u_\(index)", text: "Request \(index).", final: true))
      await store.receive(\.callEvent)
      continuation.yield(.functionCall(callID: "del_\(index)", name: "delegate", arguments: .object([:])))
      await store.receive(\.callEvent)
      if index == 1 { await store.receive(\.workFailed) } else { await store.receive(\.workAdmitted) }
    }
    #expect(submitted.value.allSatisfy { $0.hasPrefix(VoiceHandoff.header + "\n") })
    continuation.finish()
    await store.skipReceivedActions()
  }

  @Test func aVagueAcknowledgementLabelsTheVoiceMessageWithTheUsersWords() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let submitted = LockIsolated<[String]>([])
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceWork.submit = { _, text in
        submitted.withValue { $0.append(text) }
        return VoiceWorkAdmission(promptID: "msg_\(submitted.value.count)")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "Done." }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    store.state.$voiceEngine.withLock { $0 = .gptLive }
    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    // Vague, then missing: both show the user's words.
    for (index, arguments) in [RealtimeJSON.object(["text": .string("Sure, I'll take a look.")]), .object([:])].enumerated() {
      continuation.yield(.userTranscript(itemID: "live-u-\(index)", text: "Run the parser tests \(index).", final: true))
      await store.receive(\.callEvent)
      continuation.yield(.functionCall(callID: "del_\(index)", name: "delegate", arguments: arguments))
      await store.receive(\.callEvent)
      await store.receive(\.workAdmitted)
      await store.receive(\.workReplied)
      let delegation = try! #require(VoiceHandoff.parse(submitted.value[index]))
      #expect(delegation.instruction == "Run the parser tests \(index).")
      #expect(delegation.framing == nil)
      #expect(delegation.displayText == "Run the parser tests \(index).")
    }

    continuation.finish()
    await store.receive(\.callEnded)
    await store.skipReceivedActions()
    await store.finish()
  }

  /// The call drops delegations still waiting in the coordinator as soon as
  /// it moves, not after re-reading the new session's messages.
  @Test func movingTheCallDropsWaitingDelegationsBeforeReadingTheNewSession() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    let order = LockIsolated<[String]>([])
    let (gate, release) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.retarget = { order.withValue { $0.append("retarget") } }
      $0.voiceCall.updateInstructions = { _, _ in order.withValue { $0.append("instructions") } }
      $0.voiceWork.recentMessages = { _, _, _ in
        order.withValue { $0.append("read") }
        for await _ in gate { break }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.targetChanged)
    while !order.value.contains("read") { await Task.yield() }
    #expect(order.value.first == "retarget")
    release.yield()
    release.finish()
    while !order.value.contains("instructions") { await Task.yield() }
    #expect(order.value == ["retarget", "read", "instructions"])
  }

  @Test func draftAdoptingCreatedSessionDoesNotRetargetAndRealRetargetSendsConciseDeltaAndSilentAbandon() async {
    let created = OpenCodeSession(id: "ses_created", title: "Untitled session", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)
    let other = OpenCodeSession(id: "ses_other", title: "Other session", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)
    let project = OpenCodeProject(id: "p", name: "project", directory: "/Users/kit/project")
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [other], activeSessionIDs: [])
    )
    home.sessionDetail = SessionFeature.State(server: server, draftProject: project, projects: [project])
    var voice = VoiceFeature.State(server: server, draftDirectory: project.directory, model: nil)
    voice.phase = .live
    home.sessionDetail?.voice = voice

    let updatedInstructions = LockIsolated<[(full: String, delta: String?)]>([])
    let completed = LockIsolated<[(String, String)]>([])
    let (replyStream, _) = AsyncStream<String>.makeStream()

    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.updateInstructions = { full, delta in updatedInstructions.withValue { $0.append((full, delta)) } }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0.append((callID, output)) } }
      $0.voiceWork.submit = { _, _ in VoiceWorkAdmission(promptID: "msg_1", createdSession: created) }
      $0.voiceWork.awaitReply = { _, _, _ in
        for await value in replyStream { return value }
        return nil
      }
      $0.openCodeClient.getSession = { _, id in id == other.id ? other : created }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // 1. First request on a draft creates `ses_created` (initially "Untitled session") and adopts it:
    // uses "New session" instead of "Untitled session", and tells the voice agent it is now attached
    // without treating adoption as a user retarget ("Session changed.").
    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.userTranscript(itemID: "live-u-1", text: "Start the build.", final: true)))))))
    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.functionCall(callID: "del_draft", name: "delegate", arguments: .object([:]))))))))
    await store.receive(\.sessionDetail.presented.voice.presented.sessionStarted)
    await store.receive(\.sessionDetail.presented.voice.presented.workAdmitted)
    try? await Task.sleep(for: .milliseconds(40))
    #expect(store.state.sessionDetail?.voice?.target.sessionID == "ses_created")
    #expect(store.state.sessionDetail?.voice?.sessionTitle == "New session")
    #expect(updatedInstructions.value.count == 1)
    #expect(updatedInstructions.value.first?.full.contains("has not started yet") == false)
    #expect(updatedInstructions.value.first?.full.contains("You are attached to the coding session \"New session\" in the project folder \"project\".") == true)
    #expect(updatedInstructions.value.first?.delta == "You are attached to the coding session \"New session\" in the project folder \"project\".")

    // 2. When the server's generated title arrives, the call and the voice agent pick it up.
    await store.send(.serverEvent(.sessionRenamed(sessionID: "ses_created", title: "Build pipeline")))
    await store.receive(\.sessionDetail.presented.familySessionRenamed)
    try? await Task.sleep(for: .milliseconds(40))
    #expect(store.state.sessionDetail?.voice?.sessionTitle == "Build pipeline")
    #expect(updatedInstructions.value.count == 2)
    #expect(updatedInstructions.value.last?.full.contains("You are attached to the coding session \"Build pipeline\" in the project folder \"project\".") == true)
    #expect(updatedInstructions.value.last?.delta == "You are attached to the coding session \"Build pipeline\" in the project folder \"project\".")

    // 3. Switching to another session in the drawer IS a real retarget: keeps the full prompt for future `session.start`s and sends a short delta via `session.instructions.append`. The delegation on its way keeps going.
    await store.send(.sessionTapped(other.id))
    await store.receive(\.sessionDetail.presented.voice.presented.targetChanged)
    try? await Task.sleep(for: .milliseconds(40))
    #expect(updatedInstructions.value.count == 3)
    #expect(updatedInstructions.value.last?.full.contains("Delegation policy:") == true, "Full prompt is preserved for future session.start")
    #expect(updatedInstructions.value.last?.full.contains("\"Other session\"") == true)
    #expect(updatedInstructions.value.last?.delta?.hasPrefix("Session changed.") == true)
    #expect(updatedInstructions.value.last?.delta?.contains("\"Other session\"") == true)
    #expect((updatedInstructions.value.last?.delta?.count ?? 0) < 500, "Real retarget sends a short delta, not the full startup prompt")
    #expect(updatedInstructions.value.last?.delta?.contains("the call and conversation continue") == true)
    #expect(store.state.sessionDetail?.voice?.pendingWork.map(\.callID) == ["del_draft"])
    #expect(completed.value.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func clarificationStatusCheckRepeatedReadAndAmbiguousWriteHandledDistinctly() async {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let pendingReplies = LockIsolated<[String: AsyncStream<String>.Continuation]>([:])
    let submitted = LockIsolated<[(promptID: String, instruction: String)]>([])
    let completed = LockIsolated<[String: String]>([:])
    let nextPromptNumber = LockIsolated(0)

    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.completeFunction = { callID, output in completed.withValue { $0[callID] = output } }
      $0.voiceWork.submit = { _, text in
        let n = nextPromptNumber.withValue { $0 += 1; return $0 }
        let promptID = "msg_flow_\(n)"
        let instruction = VoiceHandoff.parse(text)?.instruction ?? ""
        submitted.withValue { $0.append((promptID, instruction)) }
        return VoiceWorkAdmission(promptID: promptID)
      }
      $0.voiceWork.awaitReply = { _, _, promptID in
        let (stream, cont) = AsyncStream<String>.makeStream()
        pendingReplies.withValue { $0[promptID] = cont }
        for await reply in stream { return reply }
        return nil
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }
    store.state.$voiceEngine.withLock { $0 = .gptLive }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    // 1. Initial task starts running.
    continuation.yield(.userTranscript(itemID: "u_1", text: "Run the parser tests.", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_1", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)

    // 2. Clarification while running steers the existing task immediately.
    continuation.yield(.userTranscript(itemID: "u_2", text: "Only run the markdown table cases.", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_clarify", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    #expect(submitted.value.last?.instruction == "Only run the markdown table cases.")

    // 3. Explicit poke/status request while running asks the session for its current state.
    continuation.yield(.userTranscript(itemID: "u_3", text: "How is that test run going?", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_status", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    #expect(submitted.value.last?.instruction == "How is that test run going?")

    pendingReplies.value["msg_flow_3"]?.yield("12 of 14 markdown table test cases have passed; 2 are still running.")
    pendingReplies.value["msg_flow_3"]?.finish()
    await store.receive(\.workReplied)
    #expect(completed.value["del_status"] == "[COMPLETE] 12 of 14 markdown table test cases have passed; 2 are still running.")

    pendingReplies.value["msg_flow_1"]?.yield("Initial run superseded by filter.")
    pendingReplies.value["msg_flow_1"]?.finish()
    pendingReplies.value["msg_flow_2"]?.yield("All 14 markdown table test cases passed.")
    pendingReplies.value["msg_flow_2"]?.finish()
    await store.receive(\.workReplied)
    await store.receive(\.workReplied) { $0.pendingWork = [] }

    // 4. Repeated read-only request is delegated again without refusal.
    for attempt in 1...2 {
      continuation.yield(.userTranscript(itemID: "u_read_\(attempt)", text: "Check the latest CI status.", final: true))
      await store.receive(\.callEvent)
      continuation.yield(.functionCall(callID: "del_read_\(attempt)", name: "delegate", arguments: .object([:])))
      await store.receive(\.callEvent)
      await store.receive(\.workAdmitted)
      #expect(submitted.value.last?.instruction == "Check the latest CI status.")
      let promptID = "msg_flow_\(3 + attempt)"
      pendingReplies.value[promptID]?.yield("CI build #812 is green.")
      pendingReplies.value[promptID]?.finish()
      await store.receive(\.workReplied)
    }

    // 5. Ambiguous external write: status check delegates first, then retries only after confirming it didn't happen.
    continuation.yield(.userTranscript(itemID: "u_write_check", text: "Check whether the invoice email to Riverstone Studio was sent.", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_write_check", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    pendingReplies.value["msg_flow_6"]?.yield("No invoice email was sent to Riverstone Studio; the draft is still unsent.")
    pendingReplies.value["msg_flow_6"]?.finish()
    await store.receive(\.workReplied)
    #expect(completed.value["del_write_check"]?.contains("still unsent") == true)

    continuation.yield(.userTranscript(itemID: "u_write_retry", text: "Send the invoice email to Riverstone Studio now.", final: true))
    await store.receive(\.callEvent)
    continuation.yield(.functionCall(callID: "del_write_retry", name: "delegate", arguments: .object([:])))
    await store.receive(\.callEvent)
    await store.receive(\.workAdmitted)
    pendingReplies.value["msg_flow_7"]?.yield("Sent invoice #RS-104 to Riverstone Studio.")
    pendingReplies.value["msg_flow_7"]?.finish()
    await store.receive(\.workReplied)
    #expect(completed.value["del_write_retry"] == "[COMPLETE] Sent invoice #RS-104 to Riverstone Studio.")

    continuation.finish()
    await store.receive(\.callEnded) { $0.phase = .ended }
    await store.receive(\.delegate.ended)
    await store.finish()
  }
}
