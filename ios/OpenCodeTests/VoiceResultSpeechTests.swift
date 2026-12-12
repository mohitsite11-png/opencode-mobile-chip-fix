import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

/// From a call log: a session's reply for an earlier request was spoken in
/// the middle of the user's new request. Results are always spoken (the call
/// holds them until the conversation is idle), and say which request they
/// answer once the conversation has gone on.
struct VoiceLateResultTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let prompt = ReplyWatch.Prompt(promptID: "msg_ios", sessionID: "ses_ios", title: "OpenCode iOS")

  private func resolved(after acts: Int, outcome: (inout ReplyWatch) -> [ReplyWatch.Effect]) -> [ReplyWatch.Effect] {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([prompt]))
    for _ in 0..<acts { watch.noteUserActed() }
    return outcome(&watch).filter { if case .log = $0 { false } else { true } }
  }

  private func reply(_ text: String) -> String {
    ReplyWatch.Outcome.replied(text).notice(for: "OpenCode iOS")
  }

  /// "Done — fixed X" is an answer, not a mere confirmation.
  @Test func aResultOnTimeIsSpokenAsItIs() {
    for text in ["Done — fixed the drawer animation.", "Okay, all 11 tests passed.", "Sent the iMessage to Olive: on my way."] {
      let effects = resolved(after: 0) { $0.step(.waitSucceeded(promptID: "msg_ios", reply: text)) }
      #expect(effects == [.cancelWatch(promptID: "msg_ios"), .announce(sessionID: "ses_ios", promptIDs: ["msg_ios"], text: reply(text)), .findBackgroundWork(sessionID: "ses_ios", promptID: "msg_ios", title: "OpenCode iOS", turn: 0, reply: text)], "\(text)")
    }
    #expect(reply("x").contains("if nothing is new, say nothing"))
  }

  /// "Is it done yet?", a status read, then the result; "okay, thanks"; or a
  /// quick other question: each is spoken, naming what it was about.
  @Test func aResultAfterTheConversationWentOnIsSpokenWithItsTopic() {
    for acts in [1, 2, 3] {
      let text = "Renamed the acknowledgement rule and updated its tests."
      let effects = resolved(after: acts) { $0.step(.waitSucceeded(promptID: "msg_ios", reply: text)) }
      #expect(effects.contains(.announce(sessionID: "ses_ios", promptIDs: ["msg_ios"], text: VoiceHandoff.earlierRequest(reply(text)))))
    }
    #expect(VoiceHandoff.earlierRequest(VoiceHandoff.earlierRequest("x")) == VoiceHandoff.earlierRequest("x"))
  }

  /// From a call log: asked about a URI, the voice opened with an earlier
  /// request's result as if it answered him. A late result names its request.
  @Test func aLateResultNamesTheRequestItAnswers() {
    let topic = "Rename Seer to Opticon and redo its icon"
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([.init(promptID: "msg_rename", sessionID: "ses_ios", title: "OpenCode iOS", topic: topic)]))
    watch.noteUserActed()
    let text = "Renamed it and drew the new icon."
    let effects = watch.step(.waitSucceeded(promptID: "msg_rename", reply: text))
    let notice = ReplyWatch.Outcome.replied(text).notice(for: "OpenCode iOS", answering: [topic], alreadyTold: nil)
    let spoken = VoiceHandoff.earlierRequest(notice, topic: topic)
    #expect(spoken.hasPrefix(VoiceHandoff.earlierRequestLead + VoiceHandoff.earlierTopicLead + topic + "”. "))
    #expect(effects.contains(.announce(sessionID: "ses_ios", promptIDs: ["msg_rename"], text: spoken)))
    // Untitled prompts don't name a made-up topic.
    #expect(!resolved(after: 1) { $0.step(.waitSucceeded(promptID: "msg_ios", reply: text)) }.contains {
      if case let .announce(_, _, text) = $0 { text.contains(VoiceHandoff.earlierTopicLead) } else { false }
    })
  }

  @Test func failuresSpeak() {
    let notice = ReplyWatch.Outcome.failed("The build broke").notice(for: "OpenCode iOS")
    #expect(resolved(after: 0) { $0.step(.waitFailed(promptID: "msg_ios", .failed("The build broke"))) }
      .contains(.announce(sessionID: "ses_ios", promptIDs: ["msg_ios"], text: notice)))
    #expect(resolved(after: 1) { $0.step(.waitFailed(promptID: "msg_ios", .failed("The build broke"))) }
      .contains(.announce(sessionID: "ses_ios", promptIDs: ["msg_ios"], text: VoiceHandoff.earlierRequest(notice))))
  }

  /// In the call: "Is it done yet?", the status read, then the result lands
  /// and is announced, not silenced.
  @Test func theCallAnnouncesAResultAfterAStatusCheck() async {
    var voice = VoiceFeature.State(server: server, session: OpenCodeSession(id: "ses_ios", title: "OpenCode iOS", projectID: "p", directory: "/Users/kit/ios", updatedAt: .distantPast))
    voice.phase = .live
    _ = voice.replyWatch.step(.sent([prompt]))
    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.userTranscript(itemID: "u9", text: "Is it done yet?", final: true)))
    await store.send(.replyWatch(.waitSucceeded(promptID: "msg_ios", reply: "Renamed the acknowledgement rule.")))
    await store.finish()
    #expect(announced.value == [VoiceHandoff.earlierRequest(reply("Renamed the acknowledgement rule."))])
  }
}

/// From a call log: three requests steered into one HOME run (an inbox
/// briefing, an X DM question, a clarification) settled together with the
/// cafe lookup the delegator waited on. The delegator's answer suppressed
/// every held result in the session, so the briefing was never spoken; and
/// its read of the reply stopped at 400 characters.
struct VoiceSuppressionTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let home = "ses_home"
  private var steered: [ReplyWatch.Prompt] {
    [
      .init(promptID: "msg_inbox", sessionID: home, title: "HOME", topic: "Check email, messages and X DMs and give a briefing"),
      .init(promptID: "msg_dms", sessionID: home, title: "HOME", topic: "Investigate how to read X DMs"),
      .init(promptID: "msg_narrow", sessionID: home, title: "HOME", topic: "Only notifications and important DMs"),
    ]
  }
  private let combined = "Karma Cafe closed at 4. Inbox: Olive asked about dinner; two X DMs need replies."

  private func announcements(_ effects: [ReplyWatch.Effect]) -> [(promptIDs: [String], text: String)] {
    effects.compactMap { if case let .announce(_, promptIDs, text) = $0 { (promptIDs, text) } else { nil } }
  }

  /// The run as the server returns it (`/message`, newest first): four
  /// voice delegations steered in one after another, tool steps between
  /// them, and the run's one text reply at the end.
  private var runJSON: Data {
    func handoff(_ instruction: String) -> String { VoiceHandoff.format(instruction: instruction, transcriptDelta: []) }
    let chronological: [[String: Any]] = [
      ["id": "msg_inbox", "type": "user", "text": handoff("Check email, messages and X DMs and give a briefing")],
      ["id": "msg_a1", "type": "assistant", "content": [["type": "reasoning", "text": "Reading mail"]]],
      ["id": "msg_dms", "type": "user", "text": handoff("Investigate how to read X DMs")],
      ["id": "msg_a2", "type": "assistant", "content": [["type": "reasoning", "text": "Checking tools"]]],
      ["id": "msg_narrow", "type": "user", "text": handoff("Only notifications and important DMs")],
      ["id": "msg_cafe", "type": "user", "text": handoff("When does Karma Cafe close?")],
      ["id": "msg_a3", "type": "assistant", "content": [["type": "reasoning", "text": "Looking up hours"]]],
      ["id": "msg_a4", "type": "assistant", "content": [["type": "text", "id": "msg_a4-text-0", "text": combined]]],
    ]
    return try! JSONSerialization.data(withJSONObject: ["data": Array(chronological.reversed())])
  }

  /// What a watched prompt's read finds, as `watchPrompt` reads it: its own
  /// reply, else the run's.
  private func read(_ promptID: String) throws -> String? {
    try OpenCodeClient.assistantReply(messagesJSON: runJSON, afterMessageID: promptID)
      ?? OpenCodeClient.assistantReply(messagesJSON: runJSON, afterMessageID: promptID, acrossSteers: true)
  }

  @Test func eachSteeredPromptReadsTheRunsReply() throws {
    // One delegation's own read stops at the next one steered in before any text.
    for id in ["msg_inbox", "msg_dms", "msg_narrow"] {
      #expect(try OpenCodeClient.assistantReply(messagesJSON: runJSON, afterMessageID: id) == nil, "\(id)")
      #expect(try OpenCodeClient.assistantReply(messagesJSON: runJSON, afterMessageID: id, acrossSteers: true) == combined, "\(id)")
    }
    #expect(try OpenCodeClient.assistantReply(messagesJSON: runJSON, afterMessageID: "msg_cafe") == combined)
    // The delegator's own read of the transcript goes past the steers too.
    let items = try OpenCodeClient.decodeTranscript(runJSON)
    #expect(VoiceWorkClient.replyAfterPrompt(in: items, afterPromptID: "msg_narrow") == combined)
    #expect(VoiceWorkClient.replyAfterPrompt(in: items, afterPromptID: "msg_inbox") == combined)
  }

  /// The real order from the log: the delegator answers the cafe part, then
  /// the three watched prompts' reads land, in any order.
  @Test func promptsTheDelegatorDidNotAnswerAreSpokenAsOneNotice() throws {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent(steered))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    // The read is the session's whole reply; what counts is what's spoken.
    #expect(watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_cafe"], requestID: "d1")).isEmpty)
    #expect(watch.watched.map(\.promptID) == ["msg_inbox", "msg_dms", "msg_narrow"])

    var effects: [ReplyWatch.Effect] = []
    for id in ["msg_dms", "msg_narrow", "msg_inbox"] {
      effects += watch.step(.waitSucceeded(promptID: id, reply: try read(id)))
    }
    #expect(announcements(effects).isEmpty, "Held for the delegator's own answer")
    let finished = watch.step(.delegatorFinished(requestID: "d1", spoken: "Karma Cafe closed at 4 today."))
    #expect(finished.contains(.cancelWireAnnouncements(promptIDs: ["msg_cafe"])))
    let spoken = announcements(finished)
    #expect(spoken.count == 1)
    #expect(spoken.first?.promptIDs == ["msg_inbox", "msg_dms", "msg_narrow"])
    let text = spoken.first?.text ?? ""
    #expect(text.contains("This one reply answers 3 earlier requests: “Check email, messages and X DMs and give a briefing”, “Investigate how to read X DMs”, “Only notifications and important DMs”."))
    #expect(text.contains("You already told the user part of it: “Karma Cafe closed at 4 today.”. Say only what they haven't heard yet."))
    #expect(!text.contains("part of it: “\(combined)”"), "Never the parts that weren't spoken")
    #expect(text.contains(combined))
    #expect(!text.contains("finished without a text reply"))
    #expect(watch.watched.isEmpty)
    #expect(watch.completed.map(\.outcome) == Array(repeating: .replied(combined), count: 3))
    #expect(watch.delegatorReplies.isEmpty, "Nothing of that run is left to tell")
  }

  /// The other order: the reads land first, then the delegator answers.
  @Test func aRunResolvedBeforeTheDelegatorAnswersStillSaysWhatItTold() throws {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent(steered))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    var effects: [ReplyWatch.Effect] = []
    for id in ["msg_narrow", "msg_inbox", "msg_dms"] {
      effects += watch.step(.waitSucceeded(promptID: id, reply: try read(id)))
    }
    #expect(announcements(effects).isEmpty)
    _ = watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_cafe"], requestID: "d1"))
    let spoken = announcements(watch.step(.delegatorFinished(requestID: "d1", spoken: "Karma Cafe closed at 4 today.")))
    #expect(spoken.count == 1)
    #expect(spoken.first?.text.contains("You already told the user part of it: “Karma Cafe closed at 4 today.”") == true)
    #expect(watch.delegatorReplies.isEmpty)
  }

  /// What the delegator said is only for results of the same run.
  @Test func whatTheDelegatorSaidNeverReachesALaterUnrelatedResult() {
    var watch = ReplyWatch(callPhase: .live)
    // Nothing else of the run is left: nothing is kept.
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_cafe"], requestID: "d1"))
    _ = watch.step(.delegatorFinished(requestID: "d1", spoken: "Karma Cafe closed at 4 today."))
    #expect(watch.delegatorReplies.isEmpty)
    _ = watch.step(.sent([steered[1]]))
    let later = announcements(watch.step(.waitSucceeded(promptID: "msg_dms", reply: "Use the browser.")))
    #expect(later.map(\.text) == [ReplyWatch.Outcome.replied("Use the browser.").notice(for: "HOME")])

    // Kept for the run's other result, then gone once that's told.
    var run = ReplyWatch(callPhase: .live)
    _ = run.step(.sent([steered[0]]))
    _ = run.step(.delegatorStarted(requestID: "d2"))
    _ = run.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_cafe"], requestID: "d2"))
    _ = run.step(.delegatorFinished(requestID: "d2", spoken: "Karma Cafe closed at 4 today."))
    #expect(run.delegatorReplies[home]?.promptIDs == ["msg_inbox"])
    #expect(run.delegatorReplies[home]?.reply == "Karma Cafe closed at 4 today.")
    let first = announcements(run.step(.waitSucceeded(promptID: "msg_inbox", reply: combined)))
    #expect(first.first?.text.contains("You already told the user") == true)
    #expect(run.delegatorReplies.isEmpty)
    _ = run.step(.sent([steered[2]]))
    let next = announcements(run.step(.waitSucceeded(promptID: "msg_narrow", reply: "Done.")))
    #expect(next.first?.text.contains("You already told the user") == false)
  }

  /// A read of the idle session covers every prompt the call tracks there,
  /// resolved ones whose results may still be held included.
  @Test func aReadCancelsHeldResultsForEveryPromptInTheSession() async throws {
    let session = OpenCodeSession(id: home, title: "HOME", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.replyWatch.step(.sent([steered[0]]))
    _ = voice.replyWatch.step(.waitSucceeded(promptID: "msg_inbox", reply: "Inbox: two DMs."))
    _ = voice.replyWatch.step(.sent([steered[1], steered[2]]))
    _ = voice.tail.record(.user, "What did HOME say?", id: "u1")
    let cancelled = LockIsolated<[[String]]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case .toolOutput? = input.first { return .init(id: "r2", calls: [], text: "HOME says two DMs need replies.") }
        return .init(id: "r1", calls: [.init(callID: "t_read", name: "read_session", arguments: "{}")], text: "")
      }
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.transcript = { _, _, _ in try! OpenCodeClient.decodeTranscript(Data(#"{"data":[]}"#.utf8)) }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { ids in cancelled.withValue { $0.append(ids) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(cancelled.value == [["msg_inbox", "msg_dms", "msg_narrow"]])
    #expect(store.state.replyWatch.watched.isEmpty)
    await store.finish()
  }

  @Test func aFailedDelegatorAnswerTellsNothing() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_inbox"], requestID: "d1"))
    #expect(announcements(watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))).isEmpty, "Held for the answer")
    let finished = watch.step(.delegatorFinished(requestID: "d1", spoken: nil))
    #expect(!finished.contains { if case .cancelWireAnnouncements = $0 { true } else { false } })
    #expect(announcements(finished).map(\.text) == [ReplyWatch.Outcome.replied(combined).notice(for: "HOME")])
    #expect(watch.delegatorReplies.isEmpty)
  }

  // MARK: Through the call

  private var homeSession: OpenCodeSession {
    OpenCodeSession(id: home, title: "HOME", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
  }

  private func delegatorCall() -> VoiceFeature.State {
    var voice = VoiceFeature.State(server: server, session: homeSession)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "When does Karma Cafe close?", id: "u1")
    return voice
  }

  /// The run from the log, end to end: three watched requests steered into
  /// HOME, then a request the delegator sends and waits on itself. Their
  /// reads land while it works; the notice that follows its answer says what
  /// it actually said, not the session's whole reply it read.
  @Test func theDelegatorsSpokenAnswerIsWhatCountsAsTold() async throws {
    try await runCafeRequest(finalRoundFails: false) { announced in
      #expect(announced.count == 1)
      let text = announced.first?.text ?? ""
      #expect(text.contains("You already told the user part of it: “Karma Cafe closed at 4 today.”"))
      #expect(!text.contains("part of it: “\(combined)"))
      #expect(text.contains(combined), "The inbox part is still to be said")
      // The cafe request's read landed too, before the answer: it's the delegator's, not the notice's.
      #expect(announced.first?.promptIDs == ["msg_inbox", "msg_dms", "msg_narrow"])
      #expect(text.contains("This one reply answers 3 earlier requests"))
      #expect(!text.contains("“When does Karma Cafe close?”"))
    }
  }

  /// If the delegator's last round fails, nothing it read counts as told:
  /// every result, the one it waited on included, is still spoken.
  @Test func aFailedFinalRoundLeavesEveryResultToBeSpoken() async throws {
    try await runCafeRequest(finalRoundFails: true) { announced in
      #expect(announced.count == 1)
      #expect(announced.first?.promptIDs.contains("msg_cafe") == true)
      #expect(announced.first?.text.contains("You already told the user") == false)
    }
  }

  private func runCafeRequest(finalRoundFails: Bool, check: ([(promptIDs: [String], text: String)]) -> Void) async throws {
    let released = LockIsolated(false)
    let round = LockIsolated(0)
    let announced = LockIsolated<[(promptIDs: [String], text: String)]>([])
    let json = runJSON
    let transcript = try OpenCodeClient.decodeTranscript(json)
    let store = TestStore(initialState: delegatorCall()) { VoiceFeature() } withDependencies: {
      // A test clock: held results wait for the answer, not a timer.
      $0.continuousClock = TestClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        switch round.withValue({ $0 += 1; return $0 }) {
        case 1: return .init(id: "r1", calls: [.init(callID: "t1", name: "send_message", arguments: #"{"text":"When does Karma Cafe close?"}"#)], text: "")
        case 2: return .init(id: "r2", calls: [.init(callID: "t2", name: "wait_for_session", arguments: "{}")], text: "")
        default:
          // The watched reads land while the delegator writes its answer.
          released.setValue(true)
          try? await Task.sleep(for: .milliseconds(300))
          if finalRoundFails { throw OpenCodeClientError(message: "The delegator's reply wasn't readable.") }
          return .init(id: "r3", calls: [], text: "Karma Cafe closed at 4 today.")
        }
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in "msg_cafe" }
      // Every steer reads its target's requests first: none here.
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: [], forms: []) }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in transcript }
      $0.voiceWork.awaitReply = { _, _, promptID throws(OpenCodeClientError) in
        while !released.value { try? await Task.sleep(for: .milliseconds(10)) }
        return try OpenCodeClient.assistantReply(messagesJSON: json, afterMessageID: promptID)
      }
      $0.voiceWork.fetchRunReply = { _, _, promptID throws(OpenCodeClientError) in
        try OpenCodeClient.assistantReply(messagesJSON: json, afterMessageID: promptID, acrossSteers: true)
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.announce = { _, ids, text in announced.withValue { $0.append((ids, text)) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.replyWatch(.sent(steered)))
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(10))
    await eventually(timeout: .seconds(5)) { !announced.value.isEmpty }
    try? await Task.sleep(for: .milliseconds(100))
    check(announced.value)
    await store.skipInFlightEffects(strict: false)
  }

  /// A read of the session reports its newest reply, not the reply to an
  /// older prompt the call tracked, when a newer one (typed here) followed.
  @Test func aReadReportsTheSessionsNewestReply() async throws {
    var voice = delegatorCall()
    _ = voice.replyWatch.step(.sent([.init(promptID: "msg_turn1", sessionID: home, title: "HOME")]))
    _ = voice.replyWatch.step(.waitSucceeded(promptID: "msg_turn1", reply: "Turn one reply."))
    let outputs = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .toolOutput(_, output)? = input.first {
          outputs.withValue { $0.append(output) }
          return .init(id: "r2", calls: [], text: "It says turn two.")
        }
        return .init(id: "r1", calls: [.init(callID: "t1", name: "wait_for_session", arguments: "{}")], text: "")
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in
        [
          .userText(id: "msg_turn1", text: "First request"),
          .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Turn one reply.")),
          .userText(id: "msg_typed", text: "Typed follow-up"),
          .assistantMarkdown(id: "a2-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Turn two reply.")),
        ]
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(outputs.value.first?.contains("Turn two reply.") == true)
    #expect(outputs.value.first?.contains("Turn one reply.") == false)
    await store.finish()
  }

  /// A wait reports the session's newest reply, and covers only the tracked
  /// prompts that reply answers: an earlier prompt with a reply of its own
  /// still speaks.
  @Test func aWaitCoversOnlyThePromptsItsReplyAnswers() async throws {
    var voice = delegatorCall()
    _ = voice.replyWatch.step(.sent([
      .init(promptID: "msg_old", sessionID: home, title: "HOME"),
      .init(promptID: "msg_new", sessionID: home, title: "HOME"),
    ]))
    let outputs = LockIsolated<[String]>([])
    let cancelled = LockIsolated<[[String]]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .toolOutput(_, output)? = input.first {
          outputs.withValue { $0.append(output) }
          return .init(id: "r2", calls: [], text: "It says the new thing.")
        }
        return .init(id: "r1", calls: [.init(callID: "t1", name: "wait_for_session", arguments: "{}")], text: "")
      }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in
        [
          .userText(id: "msg_old", text: "Old request"),
          .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Old reply.")),
          .userText(id: "msg_new", text: "New request"),
          .assistantMarkdown(id: "a2-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "New reply.")),
        ]
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { ids in cancelled.withValue { $0.append(ids) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(outputs.value.first?.contains("New reply.") == true)
    #expect(outputs.value.first?.contains("Old reply.") == false)
    #expect(cancelled.value == [["msg_new"]])
    #expect(store.state.replyWatch.watched.map(\.promptID) == ["msg_old"])
    await store.skipInFlightEffects(strict: false)
  }

  @Test func newestReplyCoversPromptsSteeredInBeforeItsTextAndSentAfter() throws {
    let items = try OpenCodeClient.decodeTranscript(runJSON)
    let all = ["msg_inbox", "msg_dms", "msg_narrow", "msg_cafe"]
    let newest = VoiceWorkClient.newestReply(in: items, tracked: all)
    #expect(newest.reply == combined)
    #expect(newest.promptIDs == Set(all))
    let none = VoiceWorkClient.newestReply(in: [.userText(id: "msg_x", text: "Hi")], tracked: ["msg_x"])
    #expect(none.reply == nil && none.promptIDs == ["msg_x"])
    // The newest prompt only ran tools: no reply, and the one before keeps its own.
    let toolOnly = VoiceWorkClient.newestReply(
      in: [
        .userText(id: "msg_a", text: "First"),
        .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First reply.")),
        .userText(id: "msg_b", text: "Second"),
      ],
      tracked: ["msg_a", "msg_b"]
    )
    #expect(toolOnly.reply == nil && toolOnly.promptIDs == ["msg_b"])
  }

  /// An answer covering part of a held notice's run takes its prompts out
  /// of the notice, which names only the rest.
  @Test func aHeldNoticeLosesThePromptsTheDelegatorAnswered() {
    let notice = ReplyWatch.HeldNotice(
      promptID: "msg_cafe", promptIDs: ["msg_inbox", "msg_dms", "msg_cafe"], sessionID: home, title: "HOME",
      outcome: .replied(combined), topics: ["Briefing", "DMs", "Cafe"], turn: 0
    )
    let rest = notice.removing(["msg_cafe"])
    #expect(rest.promptIDs == ["msg_inbox", "msg_dms"])
    #expect(rest.topics == ["Briefing", "DMs"])
    #expect(rest.promptID == "msg_dms")
    #expect(notice.removing(["msg_inbox", "msg_dms", "msg_cafe"]) == notice, "Fully covered notices are dropped elsewhere")
    #expect(notice.removing(["msg_other"]) == notice)
  }

  /// A run resolves only once every prompt in it has its own read: the last
  /// one landing first doesn't drop the others' text.
  @Test func aRunWaitsForEveryPromptsRead() async throws {
    let released = LockIsolated<Set<String>>([])
    let announced = LockIsolated<[String]>([])
    let replies: [String: String?] = ["msg_inbox": "Inbox: Olive asked about dinner.", "msg_dms": nil, "msg_narrow": combined]
    let store = TestStore(initialState: delegatorCall()) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitReply = { _, _, promptID in
        while !released.value.contains(promptID) { try? await Task.sleep(for: .milliseconds(10)) }
        return replies[promptID] ?? nil
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.replyWatch(.sent(steered)))
    released.withValue { _ = $0.insert("msg_narrow") }
    await store.receive(\.replyWatch, timeout: .seconds(5))
    try? await Task.sleep(for: .milliseconds(100))
    #expect(announced.value.isEmpty, "The others' reads haven't landed")
    #expect(store.state.replyWatch.watched.count == 3)
    released.withValue { $0.formUnion(["msg_inbox", "msg_dms"]) }
    await eventually(timeout: .seconds(5)) { !announced.value.isEmpty }
    #expect(announced.value.count == 1)
    #expect(announced.value.first?.contains("Inbox: Olive asked about dinner.") == true)
    #expect(announced.value.first?.contains(combined) == true)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.replyWatch.watched.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  /// A prompt the delegator sends is tracked from the moment it's sent:
  /// an overlapping request sees it, and a later round failing doesn't lose
  /// its result.
  @Test func aSentPromptIsTrackedFromTheMomentItsSent() async throws {
    let failNow = LockIsolated(false)
    let round = LockIsolated(0)
    let announced = LockIsolated<[(promptIDs: [String], text: String)]>([])
    let store = TestStore(initialState: delegatorCall()) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ throws(OpenCodeClientError) in
        if round.withValue({ $0 += 1; return $0 }) == 1 {
          return .init(id: "r1", calls: [.init(callID: "t1", name: "send_message", arguments: #"{"text":"Rename the drawer button"}"#)], text: "")
        }
        while !failNow.value { try? await Task.sleep(for: .milliseconds(10)) }
        throw OpenCodeClientError(message: "The delegator's reply wasn't readable.")
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, _, _, _ in "msg_rename" }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: [], forms: []) }
      $0.voiceWork.awaitReply = { _, _, _ in
        while !failNow.value { try? await Task.sleep(for: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(100))
        return "Renamed the drawer button."
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.announce = { _, ids, text in announced.withValue { $0.append((ids, text)) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.replyWatch, timeout: .seconds(5))
    // Still running, and already watched.
    #expect(store.state.delegatorWork == ["d1"])
    #expect(store.state.replyWatch.watched.map(\.promptID) == ["msg_rename"])
    failNow.setValue(true)
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await eventually(timeout: .seconds(5)) { !announced.value.isEmpty }
    #expect(announced.value.map(\.promptIDs) == [["msg_rename"]])
    #expect(announced.value.first?.text.contains("Renamed the drawer button.") == true)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func thePromptTheDelegatorAnsweredIsStillSuppressed() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0], steered[1]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorAnswered(sessionID: home, reply: "Here's your briefing.", promptIDs: ["msg_inbox"], requestID: "d1"))
    let effects = watch.step(.delegatorFinished(requestID: "d1", spoken: "Here's your briefing."))
    #expect(effects.contains(.log(.noticeSuppressed(title: "HOME"))))
    #expect(effects.contains(.cancelWireAnnouncements(promptIDs: ["msg_inbox"])))
    #expect(watch.watched.map(\.promptID) == ["msg_dms"])
    #expect(watch.step(.waitSucceeded(promptID: "msg_inbox", reply: "Here's your briefing.")).isEmpty)
    // A lone result with nothing already told keeps the plain notice.
    var plain = ReplyWatch(callPhase: .live)
    _ = plain.step(.sent([steered[1]]))
    let notice = announcements(plain.step(.waitSucceeded(promptID: "msg_dms", reply: "Use the browser.")))
    #expect(notice.map(\.text) == [ReplyWatch.Outcome.replied("Use the browser.").notice(for: "HOME")])
  }

  @Test func readsReturnTheWholeReplyOrSayHowMuchIsLeft() throws {
    let short = (1...40).map { "- Item \($0): Olive at 4:23 asked about dinner plans" }.joined(separator: "\n")
    #expect(short.count > 400)
    #expect(VoiceWorkClient.bounded(short) == short)
    let long = (1...200).map { "- Item \($0): Olive at 4:23 asked about dinner plans" }.joined(separator: "\n")
    let cut = VoiceWorkClient.bounded(long)
    #expect(cut.count < long.count && cut.count <= VoiceWorkClient.replyReadLimit + 60)
    let marker = try #require(cut.range(of: "… (truncated, "))
    let kept = String(cut[..<marker.lowerBound])
    #expect(long.hasPrefix(kept))
    #expect(long[long.index(long.startIndex, offsetBy: kept.count)] == "\n", "Cut at a line break, never mid-item")
    #expect(cut.hasSuffix("more characters)"))
    #expect(cut.contains("(truncated, \(long.count - kept.count) more characters)"))

    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_inbox", text: "Brief me"),
      .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: short)),
    ]
    let reply = VoiceWorkClient.replyAfterPrompt(in: items, afterPromptID: "msg_inbox") ?? ""
    #expect(reply.count > 1_000 && !reply.contains("…"))
    let messages = VoiceWorkClient.formatRecentMessages(items, fullLatestReply: true)
    #expect(messages.last?.contains("Item 40") == true)
    #expect(VoiceWorkClient.formatRecentMessages(items).last?.hasSuffix("…") == true, "Other uses stay short")
  }

  /// The delegator's read reports only the prompt it read after, and the
  /// whole reply.
  @Test func readSessionReportsItsOwnPromptAndTheWholeReply() async throws {
    let session = OpenCodeSession(id: home, title: "HOME", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
    let short = (1...40).map { "- Item \($0): Olive at 4:23 asked about dinner plans" }.joined(separator: "\n")
    var client = OpenCodeClient.testValue
    client.getSession = { _, _ in session }
    client.isSessionActive = { _, _ in false }
    client.transcript = { _, _, _ in
      [.userText(id: "msg_narrow", text: "Only notifications"), .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: short))]
    }
    let answered = LockIsolated<[(String?, [String])]>([])
    let workspace = VoiceDelegatorWorkspace(
      client: client,
      start: .init(server: server, viewing: session, draftDirectory: "/Users/kit/home", draftModel: nil, transcriptDelta: [], explained: [], watchedPromptIDs: [home: ["msg_narrow"]]),
      effects: .init(open: { _ in }, explained: { _ in }, answered: { _, reply, ids in answered.withValue { $0.append((reply, ids)) } }, note: { _ in })
    )
    let output = await workspace.run(.init(callID: "c", name: "read_session", arguments: "{}"))
    #expect(output.contains("Item 40"))
    #expect(answered.value.count == 1)
    #expect(answered.value.first?.1 == ["msg_narrow"])
    #expect(answered.value.first?.0?.contains("Item 40") == true)
  }

  // MARK: Kit's call (TestFlight 301): the delegator read GAME ENGINE's
  // design cut at 400 characters ("| The 1…") and told him the reply it
  // could see was cut off, so it didn't want to invent the rules.

  private let gameEngine = OpenCodeSession(id: "ses_game", title: "GAME ENGINE", projectID: "p", directory: "/Users/kit/game", updatedAt: .distantPast)

  /// The design reply from the call, with the rules past the 400th character.
  nonisolated private static let designReply = """
  Here's the game design we're building for **Spider vs. Critters: Crumb Heist** (`--scene desk --mode crumb-heist`), pulling from what works in **Dead by Daylight**, **Monaco** (cop-and-robber heist stealth), **Pac-Man Vs.** (asymmetric vision/senses), and **Super Monkey Ball / Goron Roll** (tactile curl-and-roll movement).

  ### Why 1vN Predator-vs-Prey Usually Breaks—and How We Make It Fair

  The 1v4 problem is that a strong hunter snowballs and a weak one is a pushover, so every rule below keeps both sides in the match until the last crumb.

  ### Rules

  - One player is the giant desk spider; up to four players are roly-poly pillbug critters.
  - The critters win by stealing four of the five golden crumbs back to their matchbox nest.
  - The spider wins by cocooning every critter before the heist is done.
  - A cocooned critter can be cut free by a teammate within 20 seconds.
  - Curling into a ball makes a critter fast but blind; uncurled it sees the spider's web lines.
  """

  private func gameWorkspace(_ client: OpenCodeClient) -> VoiceDelegatorWorkspace {
    VoiceDelegatorWorkspace(
      client: client,
      start: .init(server: server, viewing: gameEngine, draftDirectory: gameEngine.directory, draftModel: nil, transcriptDelta: [], explained: []),
      effects: .init(open: { _ in }, explained: { _ in }, note: { _ in })
    )
  }

  private static func messages(_ output: String) throws -> [String] {
    let json = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    return try #require(json["messages"] as? [String])
  }

  @Test func readSessionGivesTheWholeReplyAndNamesWhereTheRestOfEveryOtherMessageIs() async throws {
    #expect(Self.designReply.count > 400 && Self.designReply.range(of: "cocooning every critter")!.lowerBound.utf16Offset(in: Self.designReply) > 400)
    let earlier = String(repeating: "An earlier idea: a stealth mode where the spider hunts by vibration alone. ", count: 12)
    var client = OpenCodeClient.testValue
    client.getSession = { [gameEngine] _, _ in gameEngine }
    client.isSessionActive = { _, _ in false }
    client.transcript = { _, _, _ in
      [
        .userText(id: "msg_first", text: "Pitch me a spider game"),
        .assistantMarkdown(id: "msg_pitch-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: earlier)),
        .userText(id: "msg_more", text: "Make the spider game more interesting"),
        .assistantMarkdown(id: "msg_design-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: Self.designReply)),
      ]
    }
    let messages = try Self.messages(await gameWorkspace(client).run(.init(callID: "c", name: "read_session", arguments: #"{"session_id":"ses_game"}"#)))
    let latest = try #require(messages.last)
    #expect(latest.contains("The spider wins by cocooning every critter before the heist is done."))
    #expect(latest.contains("uncurled it sees the spider's web lines"))
    #expect(!latest.contains("truncated"), "The newest reply whole, not cut at 400")
    let pitch = try #require(messages.first { $0.contains("stealth mode") })
    #expect(pitch.contains("… [truncated: "))
    #expect(pitch.hasSuffix(" more characters; call read_session with message_id \"msg_pitch-text-0\" to read all]"))
    for message in messages where message.contains("…") {
      #expect(message.contains("[truncated: "), "Never a silent cut: \(message.prefix(60))")
    }
  }

  /// A reply split by tool calls comes whole, every text part of it.
  @Test func readSessionGivesEveryTextPartOfTheNewestReply() async throws {
    let rules = String(repeating: "Rule: the spider spins one web per round. ", count: 20)
    var client = OpenCodeClient.testValue
    client.getSession = { [gameEngine] _, _ in gameEngine }
    client.isSessionActive = { _, _ in false }
    client.transcript = { _, _, _ in
      [
        .userText(id: "msg_rules", text: "Recap the rules, then plan the architecture"),
        .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: rules)),
        .tool(id: "msg_reply-tool-1", call: OpenCodeToolCall(callID: "t1", messageID: "msg_reply", name: "read", status: .completed, input: .null, output: [], error: nil, metadata: [:])),
        .assistantMarkdown(id: "msg_reply-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Below is the architecture plan around Durable Objects.")),
      ]
    }
    let messages = try Self.messages(await gameWorkspace(client).run(.init(callID: "c", name: "read_session", arguments: "{}")))
    #expect(messages.contains { $0.contains(rules.trimmingCharacters(in: .whitespaces)) && !$0.contains("truncated") })
    #expect(messages.last == "assistant: Below is the architecture plan around Durable Objects.")
  }

  @Test func readSessionByMessageIDReadsOneMessageWholeAndPagesALongOne() async throws {
    let long = (1...300).map { "- Line \($0): the spider's web holds a crumb for three seconds." }.joined(separator: "\n")
    #expect(long.count > VoiceWorkClient.messageReadLimit)
    let asked = LockIsolated<[String]>([])
    var client = OpenCodeClient.testValue
    client.getSession = { [gameEngine] _, _ in gameEngine }
    client.message = { _, _, messageID in
      asked.withValue { $0.append(messageID) }
      return [
        .assistantMarkdown(id: "msg_plan-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Rules first.")),
        .assistantMarkdown(id: "msg_plan-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: long)),
      ]
    }
    let workspace = gameWorkspace(client)
    func read(_ arguments: String) async throws -> [String: Any] {
      let output = await workspace.run(.init(callID: "c", name: "read_session", arguments: arguments))
      return try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }

    let first = try await read(#"{"message_id":"msg_plan-text-1"}"#)
    #expect(asked.value == ["msg_plan"], "Reads the one message from the server, not the transcript")
    #expect(first["role"] as? String == "assistant")
    #expect(first["total_characters"] as? Int == OpenCodeMarkdownBlock.markdown(from: OpenCodeMarkdownBlock.blocks(from: long)).count)
    let page = try #require(first["text"] as? String)
    #expect(page.hasPrefix("- Line 1:"))
    let marker = try #require(page.range(of: "… [truncated: "))
    let kept = page[..<marker.lowerBound].count
    #expect(page.hasSuffix("call read_session with message_id \"msg_plan-text-1\" and offset \(kept) to read on]"))

    let rest = try #require(try await read(#"{"message_id":"msg_plan-text-1","offset":\#(kept)}"#)["text"] as? String)
    let markdown = OpenCodeMarkdownBlock.markdown(from: OpenCodeMarkdownBlock.blocks(from: long))
    #expect(String(page[..<marker.lowerBound]) + rest == markdown, "The two pages are the whole message")
    #expect(rest.contains("- Line 300: the spider's web holds a crumb for three seconds."))
    #expect(!rest.contains("truncated"))

    // The bare message ID reads all of its text parts.
    let whole = try #require(try await read(#"{"message_id":"msg_plan"}"#)["text"] as? String)
    #expect(whole.hasPrefix("Rules first.\n\n- Line 1:"))

    let missing = await workspace.run(.init(callID: "c", name: "read_session", arguments: #"{"message_id":"msg_gone-text-0"}"#))
    #expect(missing.contains("\"error\""))
  }

  /// A wait returns the whole reply, not only the line after its last tool.
  @Test func waitForSessionReturnsEveryTextPartOfTheReply() async throws {
    let rules = "The spider wins by cocooning every critter before the heist is done."
    var client = OpenCodeClient.testValue
    client.getSession = { [gameEngine] _, _ in gameEngine }
    client.waitForIdle = { _, _ in }
    client.transcript = { _, _, _ in
      [
        .userText(id: "msg_rules", text: "Recap the rules into rules.md"),
        .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: rules)),
        .tool(id: "msg_reply-tool-1", call: OpenCodeToolCall(callID: "t1", messageID: "msg_reply", name: "write", status: .completed, input: .null, output: [], error: nil, metadata: [:])),
        .assistantMarkdown(id: "msg_reply-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Saved to rules.md.")),
      ]
    }
    let output = await gameWorkspace(client).run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    let json = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    #expect(json["latest_reply"] as? String == "\(rules)\n\nSaved to rules.md.")

    // A prompt after the last reply has none yet: not the older one.
    var waiting = client
    waiting.transcript = { _, _, _ in
      [
        .userText(id: "msg_rules", text: "Recap the rules"),
        .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: rules)),
        .userText(id: "msg_more", text: "Now plan the backend"),
      ]
    }
    let none = await gameWorkspace(waiting).run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    #expect(none.contains(#""latest_reply":"""#))
  }

  /// From a call log: a 90 s wait held the delegation open while the user
  /// asked six times whether it heard them. Their words end the wait.
  @Test(.timeLimit(.minutes(1)))
  func waitForSessionEndsWhenTheUserSpeaks() async throws {
    var client = OpenCodeClient.testValue
    client.getSession = { [gameEngine] _, _ in gameEngine }
    client.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(600)) }
    // A read after the yield would hang: the answer can't wait on it.
    client.transcript = { _, _, _ in try? await Task.sleep(for: .seconds(600)); return [] }
    let notes = LockIsolated<[String]>([])
    let waits = LockIsolated<[Bool]>([])
    let workspace = VoiceDelegatorWorkspace(
      client: client,
      start: .init(server: server, viewing: gameEngine, draftDirectory: gameEngine.directory, draftModel: nil, transcriptDelta: [], explained: []),
      effects: .init(
        open: { _ in },
        explained: { _ in },
        waiting: { _, isWaiting in waits.withValue { $0.append(isWaiting) } },
        userSpoke: { try? await Task.sleep(for: .milliseconds(50)) },
        note: { note in notes.withValue { $0.append(note) } }
      )
    )
    // The wait and the read never finish on their own: only the user's words
    // can have ended it.
    let output = await workspace.run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    let json = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    #expect(json["finished"] as? Bool == false)
    #expect(json["user_spoke"] as? String == VoiceDelegatorWorkspace.userSpokeNote)
    #expect(waits.value == [true, false])
    #expect(notes.value.contains("Stopped waiting on “\(gameEngine.title)”: the user spoke."))

    // Nor can a failing read turn it into an error and lose user_spoke.
    var failing = client
    failing.transcript = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    let yielded = await VoiceDelegatorWorkspace(
      client: failing,
      start: .init(server: server, viewing: gameEngine, draftDirectory: gameEngine.directory, draftModel: nil, transcriptDelta: [], explained: []),
      effects: .init(open: { _ in }, explained: { _ in }, userSpoke: {}, note: { _ in })
    ).run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    #expect(yielded.contains(#""user_spoke""#) && !yielded.contains("error"))

    // A wait that finishes first says nothing of the user.
    var idle = client
    idle.transcript = { _, _, _ in [.userText(id: "msg_inbox", text: "Check my inbox")] }
    idle.waitForIdle = { _, _ in }
    let finished = await gameWorkspace(idle).run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    #expect(finished.contains(#""finished":true"#))
    #expect(!finished.contains("user_spoke"))
  }

  /// A small cut keeps most of its budget: it snaps back to a break only near its end.
  @Test func aShortCutKeepsMostOfItsBudget() {
    let part = "### Rules\n" + String(repeating: "The critters curl into balls to roll fast but blind. ", count: 10)
    let cut = VoiceWorkClient.bounded(part, limit: 400, readMore: "msg_a-text-0")
    let marker = cut.range(of: "… [truncated: ")
    #expect(marker != nil)
    #expect((marker.map { cut.distance(from: cut.startIndex, to: $0.lowerBound) } ?? 0) >= 300)
  }

  /// The request's tracked-work line is an excerpt and says where the rest is.
  @Test func trackedWorkSaysItsReplyIsAnExcerpt() {
    let watch = ReplyWatch(
      completed: [ReplyWatch.Completed(promptID: "msg_rules", sessionID: "ses_game", title: "GAME ENGINE", outcome: .replied(Self.designReply))],
      callPhase: .live
    )
    let summary = watch.statusSummary(viewing: nil, draftDirectory: "/Users/kit/game")
    #expect(summary.contains("finished — replied: Here's the game design"))
    #expect(summary.contains("… (excerpt; read_session of that session has the whole reply)"))
  }

  @Test func theVoiceAndTheDelegatorAreToldTheNewestResultWinsAndNothingIsCutOff() {
    let live = VoiceInstructions.buildLive(.init(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true))
    #expect(live.contains("without predicting the session's steps or what will be found"))
    #expect(live.contains("While a request is out, never answer it from earlier results"))
    #expect(live.contains("The newest result about something replaces everything earlier about it"))
    #expect(VoiceDelegator.instructions.contains("never ask it to restate or recap it"))
    #expect(VoiceDelegator.instructions.contains("Never tell the user a reply is cut off, truncated, or unavailable."))
    #expect(VoiceDelegator.instructions.contains("wait_for_session before you answer"))
  }

  // MARK: Results speak promptly while the delegator works

  private var upload: ReplyWatch.Prompt { .init(promptID: "msg_up", sessionID: "ses_upload", title: "Upload") }

  /// A result from a session the delegator hasn't touched stays deferred while
  /// a foreground request is running (up to `claimedResultLimit`).
  @Test func anUnclaimedResultWaitsForRunningDelegatorsUpToTheLimit() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([upload]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    let landed = watch.step(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))
    #expect(announcements(landed).isEmpty)
    #expect(landed.contains(.expireDeferral(key: "msg_up", after: ReplyWatch.claimedResultLimit)))
    let spoken = announcements(watch.step(.deferralExpired(key: "msg_up")))
    #expect(spoken.map(\.text) == [ReplyWatch.Outcome.replied("All tests pass.").notice(for: "Upload")])
    #expect(watch.delegatorsInFlight == ["d1"], "Still working")
    #expect(announcements(watch.step(.delegatorFinished(requestID: "d1", spoken: "Done."))).isEmpty, "Said once")
  }

  /// A result the delegator is waiting on waits for its answer, which says
  /// it once; but only up to the limit, never for the whole request.
  @Test func aClaimedResultWaitsForTheAnswerOnlyUpToTheLimit() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: true))
    let landed = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    #expect(announcements(landed).isEmpty)
    #expect(landed.contains(.expireDeferral(key: "msg_inbox", after: ReplyWatch.claimedResultLimit)))
    // The request keeps going (another wait, more rounds): the limit speaks it.
    let spoken = announcements(watch.step(.deferralExpired(key: "msg_inbox")))
    #expect(spoken.map(\.promptIDs) == [["msg_inbox"]])
    #expect(watch.deferredNotices.isEmpty)

    // Answered in time: the answer says it, the result is suppressed.
    var answered = ReplyWatch(callPhase: .live)
    _ = answered.step(.sent([steered[0]]))
    _ = answered.step(.delegatorStarted(requestID: "d1"))
    _ = answered.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: true))
    _ = answered.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    _ = answered.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_inbox"], requestID: "d1"))
    #expect(answered.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: false)).isEmpty, "Still claimed by the read")
    let finished = answered.step(.delegatorFinished(requestID: "d1", spoken: "Two DMs need replies."))
    #expect(announcements(finished).isEmpty)
    #expect(finished.contains(.cancelDeferralExpiry(key: "msg_inbox")))
    #expect(answered.step(.deferralExpired(key: "msg_inbox")).isEmpty, "A late timer does nothing")
  }

  /// A wait that ends without reading the reply (it timed out) lets the
  /// result speak at once.
  @Test func aWaitEndingWithoutAReadReleasesTheResult() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: true))
    _ = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    let ended = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: false))
    #expect(announcements(ended).map(\.promptIDs) == [["msg_inbox"]])
    #expect(ended.contains(.cancelDeferralExpiry(key: "msg_inbox")))
  }

  /// A result whose session the delegator reads while deferred waits for its
  /// answer without restarting its arrival-stamped 20 s timer, and isn't said twice.
  @Test func aResultClaimedWhileDeferredKeepsItsArrivalDeadlineAndWaitsForTheAnswer() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    let read = watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_inbox"], requestID: "d1"))
    #expect(read.isEmpty, "Claiming an already-deferred notice keeps its arrival-stamped 20 s timer")
    let finished = watch.step(.delegatorFinished(requestID: "d1", spoken: "Two DMs need replies."))
    #expect(announcements(finished).isEmpty)
    #expect(finished.contains(.cancelWireAnnouncements(promptIDs: ["msg_inbox"])))
  }

  /// Through the call: with the delegator busy, an unclaimed result from
  /// elsewhere stays held while the foreground request runs and speaks when it finishes.
  @Test func anUnclaimedResultStaysHeldPastGraceWhileTheDelegatorIsBusy() async throws {
    var voice = delegatorCall()
    _ = voice.replyWatch.step(.delegatorStarted(requestID: "d1"))
    voice.delegatorWork = ["d1"]
    let clock = TestClock()
    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitReply = { _, _, _ in "All tests pass." }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.replyWatch(.sent([upload])))
    await store.receive(\.replyWatch, timeout: .seconds(5))
    await clock.advance(by: .seconds(3))
    #expect(announced.value.isEmpty)
    await store.send(.replyWatch(.delegatorFinished(requestID: "d1", spoken: "Done.")))
    await eventually(timeout: .seconds(5)) { !announced.value.isEmpty }
    #expect(announced.value == [ReplyWatch.Outcome.replied("All tests pass.").notice(for: "Upload")])
    await store.skipInFlightEffects(strict: false)
  }

  /// A read asks whether the session is idle before reading its transcript:
  /// a run that ends in between still has its reply in what's read, so a
  /// stale snapshot never marks a result as told.
  @Test func aReadChecksTheSessionIsIdleBeforeReadingIt() async throws {
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: delegatorCall()) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case .toolOutput? = input.first { return .init(id: "r2", calls: [], text: "It's idle.") }
        return .init(id: "r1", calls: [.init(callID: "t_read", name: "read_session", arguments: "{}")], text: "")
      }
      $0.openCodeClient.isSessionActive = { _, _ in calls.withValue { $0.append("status") }; return false }
      $0.openCodeClient.transcript = { _, _, _ in calls.withValue { $0.append("transcript") }; return [] }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(Array(calls.value.prefix(2)) == ["status", "transcript"])
    await store.skipInFlightEffects(strict: false)
  }

  /// Another request finishing doesn't cut a result's grace short: only the
  /// request that held a result releases it, or the grace runs out.
  @Test func anUnrelatedRequestFinishingKeepsAnotherResultsGrace() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([upload]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorStarted(requestID: "d2"))
    _ = watch.step(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))
    let unrelated = watch.step(.delegatorFinished(requestID: "d2", spoken: "Opened HOME."))
    #expect(announcements(unrelated).isEmpty, "d1 may still read it")
    #expect(watch.deferredNotices.map(\.promptID) == ["msg_up"])
    #expect(announcements(watch.step(.deferralExpired(key: "msg_up"))).count == 1, "Its own grace speaks it")

    // With nothing left running, nothing can claim it: it speaks now.
    var last = ReplyWatch(callPhase: .live)
    _ = last.step(.sent([upload]))
    _ = last.step(.delegatorStarted(requestID: "d1"))
    _ = last.step(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))
    let finished = last.step(.delegatorFinished(requestID: "d1", spoken: "Opened HOME."))
    #expect(announcements(finished).count == 1)
    #expect(finished.contains(.cancelDeferralExpiry(key: "msg_up")))
  }

  /// A request finishing releases only what it held: a result another
  /// running request also read keeps waiting for that one.
  @Test func aRequestReleasesOnlyWhatItHeld() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0], upload]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorStarted(requestID: "d2"))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: true))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d2", isWaiting: true))
    _ = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    _ = watch.step(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))
    // d1's wait times out and it finishes without reading HOME: d2 still waits on it.
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: false))
    let first = watch.step(.delegatorFinished(requestID: "d1", spoken: "Still working."))
    #expect(announcements(first).isEmpty)
    #expect(Set(watch.deferredNotices.map(\.promptID)) == ["msg_inbox", "msg_up"], "Upload keeps its grace too")
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d2", isWaiting: false))
    #expect(watch.deferredNotices.map(\.promptID) == ["msg_up"], "HOME's result went once nobody held it")
  }

  /// Sol finding 8: a deferred result claimed late (e.g. 15 s after arrival)
  /// keeps its original 20 s arrival deadline instead of restarting the timer.
  @Test func claimingADeferredResultDoesNotRestartItsTwentySecondDeadline() async {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    let waiting = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: true))
    #expect(waiting.isEmpty, "No replacement timer is scheduled when claiming")
    #expect(watch.deferredNotices.first?.heldBy == ["d1"])
    _ = watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_inbox"], requestID: "d1"))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: false))
    let finished = watch.step(.delegatorFinished(requestID: "d1", spoken: "Two DMs need replies."))
    #expect(announcements(finished).isEmpty, "The answer said it")

    // Clocked reducer proof: arrived at t=0, claimed at t=15 s, expires at t=20 s (5 s later).
    var voice = delegatorCall()
    _ = voice.replyWatch.step(.delegatorStarted(requestID: "d1"))
    voice.delegatorWork = ["d1"]
    let clock = TestClock()
    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitReply = { _, _, _ in "All tests pass." }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    await store.send(.replyWatch(.sent([upload]))) {
      _ = $0.replyWatch.step(.sent([upload]))
    }
    await store.receive(.replyWatch(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))
    }
    await clock.advance(by: .seconds(15))
    #expect(announced.value.isEmpty)
    await store.send(.replyWatch(.delegatorWaiting(sessionID: "ses_upload", requestID: "d1", isWaiting: true))) {
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_upload", requestID: "d1", isWaiting: true))
    }
    await clock.advance(by: .seconds(5))
    await store.receive(.replyWatch(.deferralExpired(key: "msg_up"))) {
      _ = $0.replyWatch.step(.deferralExpired(key: "msg_up"))
    }
    await store.finish()
    #expect(announced.value == [ReplyWatch.Outcome.replied("All tests pass.").notice(for: "Upload")])
  }

  /// Ending the call cancels every held result's timer.
  @Test func endingTheCallCancelsHeldResultsTimers() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0], upload]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "d1", isWaiting: true))
    _ = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    _ = watch.step(.waitSucceeded(promptID: "msg_up", reply: "All tests pass."))
    let ended = watch.step(.callPhaseChanged(.ended))
    #expect(ended.contains(.cancelDeferralExpiry(key: "msg_inbox")))
    #expect(ended.contains(.cancelDeferralExpiry(key: "msg_up")))
    #expect(watch.deferredNotices.isEmpty)
  }

  /// A running request's read only: one from a request that isn't running
  /// claims nothing.
  @Test func aReadFromARequestThatIsntRunningCountsForNothing() {
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([steered[0]]))
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.waitSucceeded(promptID: "msg_inbox", reply: combined))
    #expect(watch.step(.delegatorAnswered(sessionID: home, reply: combined, promptIDs: ["msg_inbox"], requestID: "d_gone")).isEmpty)
    #expect(watch.pendingAnswers["d_gone"] == nil)
    #expect(watch.deferredNotices.first?.heldBy.isEmpty == true)
  }

  /// The call ends while the delegator's answer is still being handed over:
  /// the reply watch's timers and watches were already settled, so nothing
  /// is left running once the store finishes, with no clock advanced.
  @Test func aCallEndingMidAnswerLeavesNothingRunning() async throws {
    let clock = TestClock()
    let answerNow = LockIsolated(false)
    let completing = LockIsolated(false)
    let releaseComplete = LockIsolated(false)
    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: delegatorCall()) { VoiceFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ in
        while !answerNow.value { try? await Task.sleep(for: .milliseconds(10)) }
        return .init(id: "r1", calls: [], text: "Opened HOME.")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "All tests pass." }
      $0.voiceCall.completeFunction = { _, _ in
        completing.setValue(true)
        while !releaseComplete.value { try? await Task.sleep(for: .milliseconds(10)) }
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.send(.replyWatch(.sent([upload])))
    await store.receive(\.replyWatch, timeout: .seconds(5))
    #expect(store.state.replyWatch.deferredNotices.map(\.promptID) == ["msg_up"], "Its grace timer is running")
    answerNow.setValue(true)
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await eventually(timeout: .seconds(5)) { completing.value }
    await store.send(.callDropped)
    releaseComplete.setValue(true)
    await store.skipReceivedActions(strict: false)
    // Every effect must end on its own: a leaked timer would keep the store busy.
    store.exhaustivity = .on
    await store.finish(timeout: .seconds(3))
    #expect(announced.value.isEmpty)
  }

  /// A delegator answer still on its way when the call drops never reaches
  /// a call rejoined on the same host: neither the results it releases nor
  /// their timers, and a late finish from the old call is ignored.
  @Test func aDroppedCallsAnswerNeverReachesTheRejoinedCall() async throws {
    let clock = TestClock()
    let answerNow = LockIsolated(false)
    let completing = LockIsolated(false)
    let releaseComplete = LockIsolated(false)
    let completed = LockIsolated<[String]>([])
    let announced = LockIsolated<[String]>([])
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = TestStore(initialState: delegatorCall()) { VoiceFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, _ in
        while !answerNow.value { try? await Task.sleep(for: .milliseconds(10)) }
        return .init(id: "r1", calls: [], text: "Opened HOME.")
      }
      $0.voiceWork.awaitReply = { _, _, _ in "All tests pass." }
      $0.voiceCall.completeFunction = { callID, _ in
        completing.setValue(true)
        while !releaseComplete.value { try? await Task.sleep(for: .milliseconds(10)) }
        completed.withValue { $0.append(callID) }
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
      $0.voiceCall.start = { _, _ in events }
      $0.voiceCall.end = {}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.send(.replyWatch(.sent([upload])))
    await store.receive(\.replyWatch, timeout: .seconds(5))
    #expect(store.state.replyWatch.deferredNotices.map(\.promptID) == ["msg_up"], "In its grace while d1 works")
    answerNow.setValue(true)
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await eventually(timeout: .seconds(5)) { completing.value }
    // The call drops while the answer is still being handed over, and is rejoined.
    await store.send(.callDropped)
    await store.send(.rejoinTapped)
    continuation.yield(.connected)
    releaseComplete.setValue(true)
    try? await Task.sleep(for: .milliseconds(200))
    await clock.advance(by: .seconds(30))
    try? await Task.sleep(for: .milliseconds(100))
    #expect(announced.value.isEmpty, "The old call's result never reaches the new one")
    // A late finish from the old call is ignored.
    await store.send(.delegatorFinished(callID: "d_old", .success(.init(reply: "Stale.", responseID: nil, unanswered: []))))
    try? await Task.sleep(for: .milliseconds(100))
    #expect(!completed.value.contains("d_old"))
    await store.skipInFlightEffects(strict: false)
  }
}
