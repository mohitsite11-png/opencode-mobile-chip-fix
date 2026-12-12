import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// From Kit's Oct 21 call: a request steered into OPENCODE IOS while it was
/// still answering the one before, then two network switches. The steer
/// arrives after the earlier reply's text (V2 adds it at the next step), and
/// the delegator's round fails once the voice connection is replaced, after
/// its message was already sent.
@Suite(.serialized)
struct VoiceReconnectReplyTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let ios = "ses_ios"
  private let earlierReply = "I've started two agents: one is finding why the call sounds start late."
  private let steerReply = "Right now the app doesn't use recorded sound files for calls."
  private var prompts: [ReplyWatch.Prompt] {
    [
      .init(promptID: "msg_first", sessionID: ios, title: "OPENCODE IOS", topic: "Call tones start late"),
      .init(promptID: "msg_steer", sessionID: ios, title: "OPENCODE IOS", topic: "Prioritize ElevenLabs"),
    ]
  }

  /// `/message` as the server returns it (newest first), with or without
  /// the steer's own reply yet.
  private func transcript(steerAnswered: Bool) -> Data {
    func handoff(_ instruction: String) -> String { VoiceHandoff.format(instruction: instruction, transcriptDelta: []) }
    var chronological: [[String: Any]] = [
      ["id": "msg_first", "type": "user", "text": handoff("The call tones start late")],
      ["id": "msg_a1", "type": "assistant", "content": [["type": "reasoning", "text": "Starting agents"]]],
      ["id": "msg_a2", "type": "assistant", "content": [["type": "text", "text": earlierReply]]],
      ["id": "msg_steer", "type": "user", "text": handoff("Prioritize ElevenLabs")],
      ["id": "msg_a3", "type": "assistant", "content": [["type": "reasoning", "text": "Reading the sound code"]]],
    ]
    if steerAnswered {
      chronological.append(["id": "msg_a4", "type": "assistant", "content": [["type": "text", "text": steerReply]]])
    }
    return try! JSONSerialization.data(withJSONObject: ["data": Array(chronological.reversed())])
  }

  /// As `watchPrompt` reads: the prompt's own reply, else its run's.
  private func read(_ promptID: String, steerAnswered: Bool) throws -> String? {
    let json = transcript(steerAnswered: steerAnswered)
    return try OpenCodeClient.assistantReply(messagesJSON: json, afterMessageID: promptID)
      ?? OpenCodeClient.assistantReply(messagesJSON: json, afterMessageID: promptID, acrossSteers: true)
  }

  private func announcements(_ effects: [ReplyWatch.Effect]) -> [(promptIDs: [String], text: String)] {
    effects.compactMap { if case let .announce(_, promptIDs, text) = $0 { (promptIDs, text) } else { nil } }
  }

  private func logged(_ effects: [ReplyWatch.Effect]) -> [String: ReplyWatch.Outcome] {
    var outcomes: [String: ReplyWatch.Outcome] = [:]
    for effect in effects {
      if case let .log(.resolved(promptID, _, outcome)) = effect { outcomes[promptID] = outcome }
    }
    return outcomes
  }

  /// Both waits fail while the network switches, retry, the call reconnects
  /// and the reads land.
  private func reconnectMidWait(steerAnswered: Bool) throws -> [ReplyWatch.Effect] {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent(prompts))
    for prompt in prompts {
      let retry = watch.step(.waitFailed(promptID: prompt.promptID, .retryable("Couldn’t reach the OpenCode server")))
      #expect(retry.contains { if case let .retryWait(waiting, _) = $0 { waiting.promptID == prompt.promptID } else { false } })
    }
    #expect(watch.step(.reconnected) == [.refreshActiveSessions(source: .reconnect)])
    _ = watch.step(.activeSessionsSnapshot([], source: .reconnect))
    var effects: [ReplyWatch.Effect] = []
    for prompt in prompts {
      effects += watch.step(.waitSucceeded(promptID: prompt.promptID, reply: try read(prompt.promptID, steerAnswered: steerAnswered)))
    }
    #expect(watch.watched.isEmpty)
    return effects
  }

  @Test func aSteersReadNeverReturnsTheReplyWrittenBeforeIt() throws {
    #expect(try read("msg_steer", steerAnswered: false) == nil)
    #expect(try read("msg_steer", steerAnswered: true) == steerReply)
    #expect(try read("msg_first", steerAnswered: true) == earlierReply)
    let items = try OpenCodeClient.decodeTranscript(transcript(steerAnswered: false))
    #expect(VoiceWorkClient.replyAfterPrompt(in: items, afterPromptID: "msg_steer") == nil)
  }

  /// The steer settles with no text of its own: the earlier reply answers
  /// only the earlier request, never the steer.
  @Test func aReconnectMidWaitNeverHandsTheSteerTheEarlierReply() throws {
    let effects = try reconnectMidWait(steerAnswered: false)
    let spoken = announcements(effects)
    #expect(spoken.map(\.promptIDs) == [["msg_first"], ["msg_steer"]])
    #expect(spoken[0].text == ReplyWatch.Outcome.replied(earlierReply).notice(for: "OPENCODE IOS"))
    #expect(spoken[1].text == ReplyWatch.Outcome.finishedWithoutText.notice(for: "OPENCODE IOS"))
    #expect(!spoken.contains { $0.text.contains("This one reply answers") })
    #expect(logged(effects) == ["msg_first": .replied(earlierReply), "msg_steer": .finishedWithoutText])
  }

  /// With its reply written, the run's notice carries both replies, its own
  /// last, and the call log names each prompt's own reply.
  @Test func aReconnectMidWaitGivesTheSteerItsOwnReply() throws {
    let effects = try reconnectMidWait(steerAnswered: true)
    let spoken = announcements(effects)
    #expect(spoken.map(\.promptIDs) == [["msg_first", "msg_steer"]])
    #expect(spoken.first?.text.hasSuffix(steerReply) == true)
    #expect(spoken.first?.text.contains(earlierReply + "\n\n" + steerReply) == true)
    #expect(logged(effects) == ["msg_first": .replied(earlierReply), "msg_steer": .replied(steerReply)])
    #expect(ReplyWatch.Outcome.replied(steerReply).logMarker(for: "OPENCODE IOS", promptID: "msg_steer")
      == "Reply from “OPENCODE IOS” to msg_steer: \(steerReply)")
  }

  // MARK: The delegator's request after a reconnect

  private let sent = VoiceDelegator.SentPrompt(sessionID: "ses_ios", title: "OPENCODE IOS", promptID: "msg_steer", topic: "Prioritize ElevenLabs")
  private let replaced = OpenCodeClientError(message: "The voice connection was replaced before that request finished.")

  private func onCall(sendsFirst: Bool) async throws(OpenCodeClientError) -> VoiceDelegator.Outcome {
    let rounds = LockIsolated<[Result<VoiceDelegator.Response, OpenCodeClientError>]>(
      (sendsFirst ? [.success(.init(id: "r1", calls: [.init(callID: "t1", name: "send_message", arguments: #"{"text":"Prioritize ElevenLabs"}"#)], text: ""))] : [])
        + [.failure(replaced)]
    )
    let delivered = LockIsolated<[VoiceDelegator.SentPrompt]>([])
    let sent = sent
    let tools = VoiceDelegatorTools(
      run: { _ in
        delivered.withValue { $0.append(sent) }
        return #"{"message_id":"msg_steer"}"#
      },
      sent: { delivered.value },
      delivered: { delivered.value },
      note: { _ in }
    )
    let client = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "unused") }
    return try await client.runOnCall(
      delegationID: "del_1",
      rounds: VoiceDelegatorRounds(next: { _ in rounds.withValue { $0.removeFirst() } }, submit: { _, _ in true }),
      tools: tools
    )
  }

  @Test func aRequestReplacedAfterItsSendStillReportsTheSend() async throws {
    let outcome = try await onCall(sendsFirst: true)
    #expect(outcome == VoiceDelegator.Outcome(
      reply: VoiceDelegator.deliveredBeforeFailure([sent]),
      responseID: nil,
      unanswered: [sent],
      interrupted: replaced.message
    ))
    #expect(outcome.reply.contains("reached “OPENCODE IOS”"))
  }

  @Test func aRequestReplacedBeforeAnySendStillFails() async {
    do {
      _ = try await onCall(sendsFirst: false)
      Issue.record("Nothing was sent, so the request failed")
    } catch {
      #expect(error == replaced)
    }
  }

  /// On the phone's key the delegator chains requests by response ID. The
  /// recovered request's last response has a `send_message` call whose
  /// output never reached it, so the next request chains onto the response
  /// before it, and the Responses API (stood in for here) takes it.
  @Test func theNextDelegationAfterARecoveredSendHasNoDanglingFunctionCalls() async throws {
    let session = OpenCodeSession(id: ios, title: "OPENCODE IOS", projectID: "p", directory: "/Users/kit/ios", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    voice.delegatorResponseID = "r0"
    _ = voice.replyWatch.step(.callPhaseChanged(.live))
    _ = voice.tail.record(.user, "But mostly the Eleven Labs", id: "u1")
    // Calls each response made, and the requests it got: (previous, input).
    let pendingCalls = LockIsolated<[String: [String]]>(["r0": []])
    let requests = LockIsolated<[(previous: String?, input: [VoiceDelegator.InputItem])]>([])
    let replaced = replaced
    let completed = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, previous throws(OpenCodeClientError) in
        let number = requests.withValue { $0.append((previous, input)); return $0.count }
        let answered = Set(input.compactMap { if case let .toolOutput(callID, _) = $0 { callID } else { nil } })
        if let previous, let missing = pendingCalls.value[previous]?.first(where: { !answered.contains($0) }) {
          throw OpenCodeClientError(message: "No tool output found for function call \(missing).", statusCode: 400)
        }
        switch number {
        case 1:
          pendingCalls.withValue { $0["r1"] = ["t1"] }
          return .init(id: "r1", calls: [.init(callID: "t1", name: "send_message", arguments: #"{"text":"Prioritize ElevenLabs"}"#)], text: "")
        case 2: throw replaced
        default:
          pendingCalls.withValue { $0["r3"] = [] }
          return .init(id: "r3", calls: [], text: "It's still on the sound options.")
        }
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in "msg_steer" }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.voiceWork.awaitReply = { _, _, _ in
        try? await Task.sleep(for: .seconds(60))
        return nil
      }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(store.state.delegatorResponseID == "r0")
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "How's it going?", final: true)))
    await store.send(.callEvent(.functionCall(callID: "d2", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    for _ in 0..<200 where completed.value.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(requests.value.map { $0.previous } == ["r0", "r1", "r0"])
    #expect(requests.value.last?.input.allSatisfy { if case .user = $0 { true } else { false } } == true)
    #expect(completed.value.last == VoiceHandoff.completion("It's still on the sound options."))
    #expect(store.state.delegatorResponseID == "r3")
    await store.skipInFlightEffects(strict: false)
  }

  /// Through the call: the Responses round after `send_message` fails as the
  /// connection is replaced. The voice agent hears the message went through,
  /// never "could not take that request", and the reply stays watched.
  @Test func theCallKeepsWatchingARequestSentBeforeTheConnectionWasReplaced() async throws {
    let session = OpenCodeSession(id: ios, title: "OPENCODE IOS", projectID: "p", directory: "/Users/kit/ios", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    _ = voice.replyWatch.step(.callPhaseChanged(.live))
    _ = voice.tail.record(.user, "But mostly the Eleven Labs", id: "u1")
    let rounds = LockIsolated<[Result<VoiceDelegator.Response, OpenCodeClientError>]>([
      .success(.init(id: "r1", calls: [.init(callID: "t1", name: "send_message", arguments: #"{"text":"Prioritize ElevenLabs"}"#)], text: "")),
      .failure(replaced),
    ])
    let completed = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        Issue.record("The phone's delegator must not run on a Responses delegation")
        throw OpenCodeClientError(message: "unused")
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in "msg_steer" }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.voiceWork.awaitReply = { _, _, _ in
        try? await Task.sleep(for: .seconds(60))
        return nil
      }
      $0.voiceCall.delegatorRound = { _ in rounds.withValue { $0.removeFirst() } }
      $0.voiceCall.submitDelegatorInput = { _, _ in true }
      $0.voiceCall.completeFunction = { _, output in completed.withValue { $0.append(output) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.serverDelegation(callID: "del_1")))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    for _ in 0..<200 where completed.value.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
    let note = VoiceDelegator.deliveredBeforeFailure([VoiceDelegator.SentPrompt(sessionID: ios, title: "OPENCODE IOS", promptID: "msg_steer")])
    #expect(completed.value == [VoiceHandoff.completion(note)])
    #expect(!completed.value.contains { $0.contains("could not take that request") })
    #expect(store.state.replyWatch.watched.map(\.promptID) == ["msg_steer"])
    #expect(store.state.delegatorWork.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.timeLimit(.minutes(1)))
  func postReconnectOutboundDrainRespectsQuietGateAndAnswerProtection() async throws {
    let call = try await VoiceClockedCall.idle()
    await call.userSays("Check the build.", from: 200, to: 500)
    await call.delegates("del_build", at: 500)
    await call.advance(500)

    await call.userSays("Hold on", from: 1_000, to: 1_100)
    await call.advance(30)
    call.socket.server.finish(throwing: URLError(.networkConnectionLost))
    await call.waitFor { call.harness.sockets.value.count == 2 }
    let second = call.harness.sockets.value[1]
    let secondSpoken: @Sendable () -> [String] = {
      second.commands.value.compactMap { if case let .appendCommentary(_, _, content) = $0 { content } else { nil } }
    }

    let notice = "The session “Upload” finished the work you started there. Its reply: All tests pass."
    await call.coordinator.announce(notice, sessionID: "ses_upload")
    await call.coordinator.completeFunction(callID: "del_build", output: "[COMPLETE] The build succeeded.")
    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    await call.until { await call.coordinator.active?.attached == true }

    await call.advance(119)
    #expect(secondSpoken().isEmpty, "Reconnect drain waits out the user's speech pause")
    await call.advance(1)
    await call.waitFor { secondSpoken().count == 1 }
    #expect(secondSpoken().first?.contains("The build succeeded.") == true, "The answer goes ahead of an earlier queued notice")

    await call.advance(399)
    #expect(secondSpoken().count == 1, "Answer protection holds the queued notice after reconnect")
    await call.advance(1)
    await call.waitFor { secondSpoken().count == 2 }
    #expect(secondSpoken().last == notice)
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func standbyRotationWaitsForOpenAndServerDelegations() async throws {
    let harness = LiveCallCoordinatorTests.Harness(timing: VoiceCallTiming(
      rotateAfter: 0.05,
      forceRotateAfter: 30,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(20),
      liveAcknowledgementWait: .zero
    ))
    let events = try await harness.start(delegation: .responses(VoiceDelegator.responsesDelegation(context: "Viewing “OPENCODE IOS”.")))
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    first.server.yield(.delegationCreated(id: "del_srv_1", target: "responses", offsetMilliseconds: 200))
    #expect(try await iterator.next() == .serverDelegation(callID: "del_srv_1"))

    let standbyWhileBusy = await opened.next()!
    standbyWhileBusy.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    try await Task.sleep(for: .milliseconds(30))
    #expect(!first.closed.value, "Voluntary standby rotation must not kill an open Server Voice delegation")

    // Finishing the delegation discards the stale standby and opens a fresh one that swaps cleanly.
    await harness.coordinator.completeFunction(callID: "del_srv_1", output: "")
    let freshStandby = await opened.next()!
    #expect(standbyWhileBusy.closed.value)
    freshStandby.server.yield(.sessionStarted(id: "live_3", expiresAt: nil))
    for _ in 0..<200 where !first.closed.value { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(first.closed.value)
    #expect(harness.voiceEvents == ["voice_rotation_swapped"])
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func reconnectDetachesOpenDelegationWithAnswerPriorityAndSeedsUnreadResults() async throws {
    let harness = LiveCallCoordinatorTests.Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.12],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(20),
      liveAcknowledgementWait: .zero
    ))
    let events = try await harness.start(unboundSpeechUsesInstructions: true)
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    first.server.yield(.inputTranscriptDelta(delta: "Add chin-ups and squats", startMilliseconds: 100, endMilliseconds: 400))
    _ = try await iterator.next()
    first.server.yield(.delegationCreated(id: "del_gym", target: "client", offsetMilliseconds: 400))
    #expect(try await iterator.next() == .functionCall(callID: "del_gym", name: "delegate", arguments: .object([:])))

    // Drop the active socket; during the 120ms reconnect backoff a watched notice AND the detached delegation finish.
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)
    await harness.coordinator.announce("The session “Build” finished: CI is green.", sessionID: "ses_build")
    await harness.coordinator.completeFunction(callID: "del_gym", output: "[COMPLETE] Added chin-ups and squats to today's workout.")

    let second = await opened.next()!
    let developerSeed = try #require(second.config.input.first(where: { $0.role == .developer })?.text)
    #expect(developerSeed.contains("Unread results that arrived while reconnecting"))
    #expect(developerSeed.contains("Added chin-ups and squats to today's workout."))
    #expect(developerSeed.contains("“Build” finished: CI is green."))

    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    for _ in 0..<200 {
      let sent = second.commands.value.compactMap { if case let .appendInstructions(_, _, content) = $0 { content } else { nil } }
      if sent.count >= 2 { break }
      try? await Task.sleep(for: .milliseconds(10))
    }
    let spoken = second.commands.value.compactMap { if case let .appendInstructions(_, _, content) = $0 { content } else { nil } }
    #expect(spoken.count == 2)
    // Detached delegation answer speaks first (.answer priority) with the explicit speak directive, ahead of the earlier announcement.
    #expect(spoken[0].hasPrefix(LiveCallCoordinator.spokenDirectiveLead))
    #expect(spoken[0].contains("Added chin-ups and squats to today's workout."))
    #expect(spoken[1].hasPrefix(LiveCallCoordinator.spokenDirectiveLead))
    #expect(spoken[1].contains("CI is green."))

    // A subsequent reconnect marks those now-delivered outcomes as already-spoken silent memory ("never repeat").
    second.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)
    let third = await opened.next()!
    let silentMemorySeed = try #require(third.config.input.first(where: { $0.role == .developer })?.text)
    #expect(silentMemorySeed.contains("Already-spoken outcomes from earlier on this call, oldest first (silent memory only — the user already heard these, so never repeat or re-announce them unless asked)."))
    #expect(silentMemorySeed.contains("your own earlier replies are unverified unless backed by an outcome listed below"))
    #expect(silentMemorySeed.contains("- Added chin-ups and squats to today's workout."))
    #expect(!silentMemorySeed.contains("Unread results that arrived while reconnecting"))
    await harness.coordinator.end()
  }
}
