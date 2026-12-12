import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Every prompt counts from the delegation that sent it. GPT-Live held
/// “save this call… don't wait for it” back and handed it over with “what's
/// in Slack from Bob?”, so its late result went out without saying it
/// answered the earlier request; such a prompt counts from its own turn,
/// but only when that's unambiguous. A correction (“Actually, Alice's
/// instead”) is a fresh request, never an earlier one.
@MainActor
struct VoiceTurnStampTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let ios = OpenCodeSession(id: "ses_ios", title: "OPENCODE IOS", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: Date(timeIntervalSince1970: 300))
  private let home = OpenCodeSession(id: "ses_home", title: "HOME", projectID: "home", directory: "/Users/kit/code/home", updatedAt: Date(timeIntervalSince1970: 400))
  private let saveTurn = "Ask the OpenCode iOS session to save this call as another example of the missed reply bug. Don't wait for it."
  private let slackTurn = "Okay. What's in Slack from Bob?"
  private let saveTopic = "Save this call as another example of the missed reply bug."
  private let slackTopic = "Check Slack for messages from Bob."
  private let bobTurn = "Check Slack for Bob's launch update."
  private let aliceTurn = "Actually, Alice's instead."
  private let aliceTopic = "Check Slack for Alice's launch update."

  // MARK: The stamp

  @Test func oneTurnOrOnePromptIsFresh() {
    let save = (promptID: "msg_ios", topic: Optional(saveTopic))
    let slack = (promptID: "msg_home", topic: Optional(slackTopic))
    #expect(ReplyWatch.heldBackTurns([save, slack], among: [saveTurn], now: 3).isEmpty)
    #expect(ReplyWatch.heldBackTurns([save, slack], among: [], now: 3).isEmpty)
    #expect(ReplyWatch.heldBackTurns([save], among: [saveTurn, slackTurn], now: 3).isEmpty)
    #expect(ReplyWatch.heldBackTurns([], among: [saveTurn, slackTurn], now: 3).isEmpty)
    #expect(ReplyWatch.heldBackTurns([("msg_ios", nil), slack], among: [saveTurn, slackTurn], now: 3).isEmpty)
  }

  /// A prompt for an earlier turn, beside another prompt for each later one.
  @Test func aHeldBackTurnCountsFromItsTurn() {
    let prompts: [(promptID: String, topic: String?)] = [("msg_ios", saveTopic), ("msg_home", slackTopic)]
    #expect(ReplyWatch.heldBackTurns(prompts, among: [saveTurn, slackTurn], now: 3) == ["msg_ios": 2])
    // Order of the prompts doesn't matter.
    #expect(ReplyWatch.heldBackTurns(prompts.reversed(), among: [saveTurn, slackTurn], now: 3) == ["msg_ios": 2])
    let three = [saveTurn, "And have Conclave run its tests.", slackTurn]
    let conclave = (promptID: "msg_conclave", topic: Optional("Run the Conclave tests."))
    #expect(ReplyWatch.heldBackTurns(prompts + [conclave], among: three, now: 5) == ["msg_ios": 3, "msg_conclave": 4])
    // Case, curly apostrophes and possessives don't matter.
    let curly = (promptID: "msg_home", topic: Optional("Read Bob’s latest SLACK messages."))
    #expect(ReplyWatch.heldBackTurns([prompts[0], curly], among: [saveTurn, slackTurn], now: 3) == ["msg_ios": 2])
  }

  /// The reviewer's case: a fresh correction shares most of its words with
  /// the turn it corrects, and is never stamped as that turn.
  @Test func aCorrectionIsFresh() {
    let turns = [bobTurn, aliceTurn]
    #expect(ReplyWatch.heldBackTurns([("msg_home", aliceTopic)], among: turns, now: 3).isEmpty)
    // Even beside a prompt for the turn it corrected: the later turn isn't
    // another request.
    #expect(ReplyWatch.heldBackTurns([("msg_home", aliceTopic), ("msg_bob", bobTurn)], among: turns, now: 3).isEmpty)
    // A correction that shares no words with what it corrects.
    #expect(ReplyWatch.heldBackTurns([("msg_ios", saveTopic), ("msg_home", slackTopic)], among: [saveTurn, "No, the other one."], now: 3).isEmpty)
  }

  /// When in doubt it's fresh: one shared word, words shared with two turns,
  /// or a later turn no other prompt answers.
  @Test func anAmbiguousPromptIsFresh() {
    let slack = (promptID: "msg_home", topic: Optional(slackTopic))
    #expect(ReplyWatch.heldBackTurns([("msg_ios", "Save it."), slack], among: [saveTurn, slackTurn], now: 3).isEmpty)
    #expect(ReplyWatch.heldBackTurns([("msg_ios", "Save the Slack call from Bob."), slack], among: [saveTurn, slackTurn], now: 3).isEmpty)
    #expect(ReplyWatch.heldBackTurns([("msg_ios", saveTopic), ("msg_home", "Rename the project.")], among: [saveTurn, slackTurn], now: 3).isEmpty)
    // Only common words in common.
    #expect(ReplyWatch.heldBackTurns([("msg_ios", "Tell the session about this."), slack], among: ["Ask the session about this", slackTurn], now: 3).isEmpty)
  }

  /// GPT-Live is told to send “don't wait for it” at once rather than with
  /// the next turn; the delegator, that more work isn't a pick.
  @Test func thePromptsSayDontWaitMeansDelegateNowAndMoreWorkIsntAPick() {
    let context = VoiceInstructions.Context(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], previousEndedAt: nil)
    let live = VoiceInstructions.build(context, engine: .gptLive)
    #expect(live.contains("\"Don't wait for it\" means delegate now: never hold a request back to send with the next one."))
    #expect(VoiceDelegator.instructions.contains("Answer a question only with an option the user named; a request for more or other work isn't an answer: dismiss_question with a note in their words, then send."))
  }

  // MARK: The reply watch

  private func announcement(_ effects: [ReplyWatch.Effect]) -> [ReplyWatch.Effect] {
    effects.filter { if case .announce = $0 { true } else { false } }
  }

  private func prompt(_ id: String, _ session: OpenCodeSession, topic: String, saidTurn: Int?) -> ReplyWatch.Prompt {
    ReplyWatch.Prompt(VoiceDelegator.SentPrompt(sessionID: session.id, title: session.title, promptID: id, topic: topic), saidTurn: saidTurn)
  }

  private func notice(_ reply: String, _ session: OpenCodeSession, topic: String) -> String {
    ReplyWatch.Outcome.replied(reply).notice(for: session.title, answering: [topic], alreadyTold: nil)
  }

  /// Two turns and one delegation carrying both: once the held-back prompt
  /// is restamped, its result says it answers the earlier request and names
  /// it; the other's doesn't.
  @Test func aHeldBackRequestsResultIsLedAsEarlier() {
    var watch = ReplyWatch(callPhase: .live)
    for _ in 0..<3 { watch.noteUserActed() }
    _ = watch.step(.sent([
      prompt("msg_ios", ios, topic: saveTopic, saidTurn: 3),
      prompt("msg_home", home, topic: slackTopic, saidTurn: 3),
    ]))
    #expect(watch.watched.map(\.turn) == [3, 3])
    #expect(watch.step(.heldBack(["msg_ios": 2])).isEmpty)
    #expect(watch.watched.map(\.turn) == [2, 3])

    let saved = "Saved this call as a second example."
    #expect(announcement(watch.step(.waitSucceeded(promptID: "msg_ios", reply: saved))) == [
      .announce(sessionID: ios.id, promptIDs: ["msg_ios"], text: VoiceHandoff.earlierRequest(notice(saved, ios, topic: saveTopic), topic: saveTopic)),
    ])
    let bob = "Bob can do Monday or Tuesday."
    #expect(announcement(watch.step(.waitSucceeded(promptID: "msg_home", reply: bob))) == [
      .announce(sessionID: home.id, promptIDs: ["msg_home"], text: notice(bob, home, topic: slackTopic)),
    ])
  }

  /// A result held for the delegator while it runs is restamped too, before
  /// its answer releases it.
  @Test func aHeldResultIsRestampedBeforeItsRelease() {
    var watch = ReplyWatch(callPhase: .live)
    for _ in 0..<3 { watch.noteUserActed() }
    _ = watch.step(.delegatorStarted(requestID: "d1"))
    _ = watch.step(.sent([
      prompt("msg_ios", ios, topic: saveTopic, saidTurn: 3),
      prompt("msg_home", home, topic: slackTopic, saidTurn: 3),
    ]))
    let saved = "Saved."
    #expect(announcement(watch.step(.waitSucceeded(promptID: "msg_ios", reply: saved))).isEmpty)
    #expect(watch.deferredNotices.map(\.turn) == [3])
    _ = watch.step(.heldBack(["msg_ios": 2, "msg_unknown": 0]))
    #expect(watch.deferredNotices.map(\.turn) == [2])
    #expect(watch.watched.map(\.turn) == [3])
    #expect(announcement(watch.step(.delegatorFinished(requestID: "d1", spoken: "Sent both."))) == [
      .announce(sessionID: ios.id, promptIDs: ["msg_ios"], text: VoiceHandoff.earlierRequest(notice(saved, ios, topic: saveTopic), topic: saveTopic)),
    ])
  }

  /// A restamp only moves a prompt earlier, never later.
  @Test func aRestampNeverMovesAPromptLater() {
    var watch = ReplyWatch(callPhase: .live)
    watch.noteUserActed()
    _ = watch.step(.sent([prompt("msg_ios", ios, topic: saveTopic, saidTurn: 1)]))
    _ = watch.step(.heldBack(["msg_ios": 9]))
    #expect(watch.watched.map(\.turn) == [1])
  }

  /// The correction: “Check Slack for Bob's launch update”, then “Actually,
  /// Alice's instead”, one delegation, one prompt. Its result is fresh.
  @Test func aCorrectionsResultIsFresh() {
    var watch = ReplyWatch(callPhase: .live)
    for _ in 0..<3 { watch.noteUserActed() }
    _ = watch.step(.sent([prompt("msg_home", home, topic: aliceTopic, saidTurn: watch.userTurns)]))
    let heldBack = ReplyWatch.heldBackTurns([("msg_home", aliceTopic)], among: [bobTurn, aliceTurn], now: watch.userTurns)
    if !heldBack.isEmpty { _ = watch.step(.heldBack(heldBack)) }
    let alice = "Alice posted the launch notes."
    #expect(announcement(watch.step(.waitSucceeded(promptID: "msg_home", reply: alice))) == [
      .announce(sessionID: home.id, promptIDs: ["msg_home"], text: notice(alice, home, topic: aliceTopic)),
    ])
  }

  /// Without a stamp a prompt counts from when it was sent, as before; a
  /// stamp never runs ahead of the call's turns.
  @Test func anUnstampedPromptCountsFromItsSend() {
    var watch = ReplyWatch(callPhase: .live)
    watch.noteUserActed()
    _ = watch.step(.sent([
      prompt("msg_ios", ios, topic: saveTopic, saidTurn: nil),
      prompt("msg_home", home, topic: slackTopic, saidTurn: 9),
    ]))
    #expect(watch.watched.map(\.turn) == [1, 1])
    let saved = "Saved."
    #expect(announcement(watch.step(.waitSucceeded(promptID: "msg_ios", reply: saved))) == [
      .announce(sessionID: ios.id, promptIDs: ["msg_ios"], text: notice(saved, ios, topic: saveTopic)),
    ])
  }

  /// The user spoke after the delegation but before its prompt went out:
  /// the result answers an earlier request.
  @Test func wordsBetweenTheDelegationAndItsSendCount() {
    var watch = ReplyWatch(callPhase: .live)
    watch.noteUserActed()
    watch.noteUserActed()
    let stamp = watch.userTurns
    watch.noteUserActed()
    _ = watch.step(.sent([prompt("msg_ios", ios, topic: saveTopic, saidTurn: stamp)]))
    let saved = "Saved."
    #expect(announcement(watch.step(.waitSucceeded(promptID: "msg_ios", reply: saved))) == [
      .announce(sessionID: ios.id, promptIDs: ["msg_ios"], text: VoiceHandoff.earlierRequest(notice(saved, ios, topic: saveTopic), topic: saveTopic)),
    ])
  }

  // MARK: The call

  /// One delegation of `turns` through the whole feature: the delegator
  /// sends `sends` (session, text, reply), and each reply lands once its
  /// answer is out. What was announced.
  private func call(turns: [String], sends: [(session: OpenCodeSession, text: String, reply: String)]) async -> [String] {
    let announced = LockIsolated<[String]>([])
    let answered = LockIsolated(false)
    var voice = VoiceFeature.State(server: server, session: home)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    let sessions = [ios.id: ios, home.id: home]
    let calls = sends.enumerated().map { index, send in
      VoiceDelegator.ToolCall(callID: "t\(index)", name: "send_message", arguments: #"{"session_id":"\#(send.session.id)","text":"\#(send.text)"}"#)
    }
    let replies = Dictionary(uniqueKeysWithValues: sends.map { ("msg_\($0.session.id)", $0.reply) })
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, _, previous in
        guard previous == nil else { return .init(id: "r2", calls: [], text: "Sent.") }
        return .init(id: "r1", calls: calls, text: "")
      }
      $0.openCodeClient.getSession = { _, id throws(OpenCodeClientError) in
        guard let session = sessions[id] else { throw OpenCodeClientError(message: "No session") }
        return session
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in "msg_\(sessionID)" }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.voiceWork.awaitReply = { _, _, promptID in
        while !answered.value { try? await Task.sleep(for: .milliseconds(5)) }
        return replies[promptID]
      }
      $0.voiceWork.checkSessionActive = { _, _ in false }
      $0.voiceWork.activeSessionIDs = { _ in [] }
      $0.voiceCall.completeFunction = { _, _ in answered.setValue(true) }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    for (index, turn) in turns.enumerated() {
      await store.send(.callEvent(.userTranscript(itemID: "u\(index)", text: turn, final: true)))
    }
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    #expect(store.state.replyWatch.userTurns == turns.count + 1)
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    #expect(await eventually(timeout: .seconds(5)) { announced.value.count == sends.count })
    await store.skipReceivedActions(strict: false)
    await store.send(.callDropped)
    await store.skipReceivedActions(strict: false)
    store.exhaustivity = .on
    await store.finish(timeout: .seconds(3))
    return announced.value
  }

  /// The report's call: two turns, then one delegation the delegator splits
  /// into two prompts. Only the held-back turn's result is led as earlier.
  @Test func theCallLeadsOnlyTheHeldBackResult() async throws {
    let announced = await call(turns: [saveTurn, slackTurn], sends: [
      (ios, saveTopic, "Saved this call as a second example."),
      (home, slackTopic, "Bob can do Monday or Tuesday."),
    ])
    let saved = try #require(announced.first { $0.contains("second example") })
    let bob = try #require(announced.first { $0.contains("Bob can do") })
    #expect(saved.hasPrefix(VoiceHandoff.earlierRequestLead + VoiceHandoff.earlierTopicLead + VoiceWorkClient.excerpt(saveTopic, limit: 90)))
    #expect(!bob.contains(VoiceHandoff.earlierRequestLead))
  }

  /// The correction through the whole call: Alice's update is fresh.
  @Test func theCallKeepsACorrectionFresh() async throws {
    let announced = await call(turns: [bobTurn, aliceTurn], sends: [(home, aliceTopic, "Alice posted the launch notes.")])
    let alice = try #require(announced.first { $0.contains("Alice posted") })
    #expect(!alice.contains(VoiceHandoff.earlierRequestLead))
  }
}
