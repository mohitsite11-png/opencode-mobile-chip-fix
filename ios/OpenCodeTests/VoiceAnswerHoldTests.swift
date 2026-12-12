import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// How a delegation's answer and the results around it wait for speech, on
/// a test clock: a loaded machine stretching a pause can't change what the
/// call does (the real clock failed these in train smoke runs on Oct 25).
@Suite(.serialized)
struct VoiceAnswerHoldTests {
  private let answer = LiveCallCoordinatorTests.rulesAnswer
  private let result = "The session “Upload” finished the work you started there. Its reply: All tests pass."

  /// The user asked for the rules and a delegation took it.
  private func asked(_ call: VoiceClockedCall) async {
    await call.userSays("What are the rules?", from: 500, to: 900)
    await call.delegates("del_rules", at: 900)
  }

  private func answers(_ call: VoiceClockedCall, _ output: String? = nil) async {
    await call.coordinator.completeFunction(callID: "del_rules", output: "[COMPLETE] \(output ?? answer)")
  }

  /// A delegation's answer waits on the voice agent's chatter only as long
  /// as any result does.
  @Test(.timeLimit(.minutes(1)))
  func continuousSpeechHoldsAnAnswerOnlyUpToTheLimit() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(600))
    await asked(call)
    await call.advance(400)
    await call.agentSpeaks("Meanwhile, a long story", from: 1_000, to: 9_000)
    await call.advance(100)
    await answers(call)
    #expect(call.spoken().isEmpty)
    await call.advance(599)
    #expect(call.spoken().isEmpty, "Held while the voice agent talks")
    await call.advance(1)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer], "Not held for the whole story")
    await call.coordinator.end()
  }

  /// A walkthrough the user asked for runs long: all of it goes to the voice
  /// agent, in order. Until Nov 7 it stopped at 1,600 characters and two chunks.
  @Test(.timeLimit(.minutes(1)))
  func aLongAnswerTheUserAskedForIsSentWhole() async throws {
    let call = try await VoiceClockedCall.idle()
    await asked(call)
    await call.advance(500)
    let walkthrough = (1...80).map { "Step \($0) of the walkthrough explains one more part of the rules." }
      .joined(separator: " ")
    #expect(walkthrough.count > 5_000)
    let output = VoiceHandoff.completion(VoiceSessionDelegator.spokenReply(from: walkthrough))
    let chunks = LiveContentChunker.commentaryChunks(from: output)
    #expect(chunks.count > 2)
    await call.coordinator.completeFunction(callID: "del_rules", output: output)
    await call.waitFor { call.spoken().count == chunks.count }
    #expect(call.spoken().joined(separator: " ") == walkthrough, "Every sentence, nothing cut")
    await call.coordinator.end()
  }

  /// While the voice agent speaks a delegation's answer, a result waits for
  /// it to finish (up to the longer limit) rather than cutting it off.
  @Test(.timeLimit(.minutes(1)))
  func aResultNeverCutsOffTheAnswerBeingSpoken() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(400), answerSpeakingHold: .seconds(5))
    await asked(call)
    await call.advance(500)
    await answers(call)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer])
    // The voice agent reads the answer out.
    await call.agentSpeaks("One player is the giant desk spider", from: 2_000, to: 6_000)
    await call.advance(100)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.advance(1_000)
    #expect(!call.spoken().contains(result), "Past the usual limit, but the answer is still being spoken")
    await call.playbackDrains()
    await call.advance(149)
    #expect(!call.spoken().contains(result), "The answer's pause")
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken() == [answer, result], "Right after the answer")
    await call.coordinator.end()
  }

  /// A result whose limit runs out while an answer is queued behind the
  /// same chatter goes out after the answer, and still gives the voice agent
  /// its moment to start speaking it.
  @Test(.timeLimit(.minutes(1)))
  func anExpiredResultFollowsAQueuedAnswerAndStillWaitsForIt() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(600), answerSpeakingHold: .seconds(5))
    await asked(call)
    await call.advance(400)
    // The voice agent chatters on and never stops.
    await call.agentSpeaks("Meanwhile, a long story", from: 1_000, to: 9_000)
    await call.advance(50)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.advance(100)
    await answers(call)
    await call.advance(499)
    #expect(call.spoken().isEmpty)
    // The result's limit: the answer held ahead of it goes first, alone.
    await call.advance(1)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer], "The answer first, alone")
    await call.advance(399)
    #expect(call.spoken() == [answer], "It gives the answer its moment to start")
    await call.advance(1)
    await call.waitFor { call.spoken().count == 2 }
    #expect(call.spoken() == [answer, result])
    await call.coordinator.end()
  }

  /// The user talks past even the answer's limit while a result and an
  /// answer wait. When they stop, the answer goes first and still gets its
  /// moment to start: the result's own deadline, long gone, doesn't cut that.
  @Test(.timeLimit(.minutes(1)))
  func aLongHeldResultStillWaitsForAnAnswerSentAfterTheUserStops() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(300), answerSpeakingHold: .seconds(1))
    await call.userSays("So", from: 1_000)
    await call.advance(30)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.delegates("del_rules", at: 1_050)
    for index in 1...20 {
      await call.advance(80)
      await call.userSays(" and", from: 1_000 + index * 80)
      if index == 3 { await answers(call) }
    }
    #expect(call.spoken().isEmpty, "Held while the user talks, past every limit")
    await call.advance(149)
    #expect(call.spoken().isEmpty, "Still within the user's pause")
    await call.advance(1)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer])
    await call.advance(399)
    #expect(call.spoken() == [answer], "The answer gets its moment to start")
    await call.advance(1)
    await call.waitFor { call.spoken().count == 2 }
    #expect(call.spoken() == [answer, result])
    await call.coordinator.end()
  }

  /// An answer sent while the voice agent is still talking: its audio
  /// follows the cut-off speech without a break, and is protected as the
  /// answer, past the usual limit, until it ends.
  @Test(.timeLimit(.minutes(1)))
  func theAnswersAudioIsProtectedWhenItFollowsSpeechWithoutABreak() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(400), answerSpeakingHold: .seconds(4))
    await asked(call)
    await call.advance(400)
    await call.agentSpeaks(from: 1_000)
    await call.advance(50)
    await answers(call)
    // The chatter holds the answer up to its limit; it goes out mid-speech.
    await call.advance(399)
    #expect(call.spoken().isEmpty)
    await call.advance(1)
    await call.waitFor { !call.spoken().isEmpty }
    // The answer's audio arrives with no drain in between.
    await call.agentSpeaks(from: 1_600)
    await call.advance(50)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    for index in 1...6 {
      await call.advance(150)
      await call.agentSpeaks(from: 1_700 + index * 150)
    }
    #expect(!call.spoken().contains(result), "Held past the start wait and the usual limit: it's the answer")
    await call.playbackDrains()
    await call.advance(149)
    #expect(!call.spoken().contains(result))
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken() == [answer, result])
    await call.coordinator.end()
  }

  /// An answer's chunks go out whole and in order even when a send stalls:
  /// a result whose limit runs out meanwhile waits its turn instead of
  /// landing between them.
  @Test(.timeLimit(.minutes(1)))
  func aResultNeverLandsBetweenAnAnswersChunks() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(200), answerSpeakingHold: .seconds(1))
    await asked(call)
    await call.advance(500)
    let longAnswer = String(repeating: "\(answer) ", count: 12)
    let chunks = LiveContentChunker.commentaryChunks(from: "[COMPLETE] \(longAnswer)")
    #expect(chunks.count > 1)
    call.socket.stallFirstCommentary.setValue(true)
    let answering = Task { await answers(call, longAnswer) }
    await call.waitFor { call.socket.commentaryEntered.value == 1 }
    await call.coordinator.announce(result, sessionID: "ses_upload")
    // Past the result's limit and the answer's start wait, the first chunk still stuck.
    await call.advance(700)
    #expect(call.spoken().isEmpty, "Nothing overtakes the stalled chunk")
    call.socket.stallFirstCommentary.setValue(false)
    await answering.value
    await call.advance(400)
    await call.waitFor { call.spoken().count == chunks.count + 1 }
    #expect(call.spoken() == chunks + [result], "The answer whole, then the result")
    await call.coordinator.end()
  }

  /// The user starts talking while the answer waits its turn behind a result
  /// stuck mid-send: once it has the slot it checks again and holds on
  /// until they pause.
  @Test(.timeLimit(.minutes(1)))
  func anAnswerWaitingForTheSlotHoldsForTheUserWhoStartedTalking() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(200), answerSpeakingHold: .seconds(1))
    call.socket.stallFirstCommentary.setValue(true)
    // Stalls inside the send, so it isn't awaited.
    Task { await call.coordinator.announce(result, sessionID: "ses_upload") }
    await call.waitFor { call.socket.commentaryEntered.value == 1 }
    await asked(call)
    await call.advance(500)
    let answering = Task { await answers(call) }
    await call.until { await call.coordinator.sendSlotWaiters.count == 1 }
    #expect(call.spoken().isEmpty)

    await call.userSays("Oh and", from: 3_000)
    await call.advance(30)
    call.socket.stallFirstCommentary.setValue(false)
    await answering.value
    for index in 1...6 {
      await call.advance(80)
      await call.userSays(" also", from: 3_000 + index * 80)
      #expect(!call.spoken().contains { $0.contains("roly-poly") }, "Never over the user (\(index * 80) ms)")
    }
    await call.advance(149)
    #expect(!call.spoken().contains { $0.contains("roly-poly") }, "Still within the user's pause")
    await call.advance(1)
    await call.waitFor { call.spoken().contains { $0.contains("roly-poly") } }
    #expect(call.spoken() == [result, answer])
    await call.coordinator.end()
  }

  /// The delegator's answer cancels only results it covered: a notice that
  /// also answers other requests still speaks after it.
  @Test(.timeLimit(.minutes(1)))
  func theDelegatorCancelsOnlyTheResultsItAnswered() async throws {
    let call = try await VoiceClockedCall.idle()
    await call.userSays("When does Karma Cafe close?", from: 1_000, to: 1_600)
    await call.delegates("del_cafe", at: 1_600)
    await call.advance(50)
    let briefing = "This one reply answers 2 earlier requests: … Its reply: Inbox: two X DMs need replies."
    let alone = "The session “HOME” finished the work you started there. Its reply: Karma Cafe closed at 4."
    await call.coordinator.announce(briefing, sessionID: "ses_home", promptIDs: ["msg_inbox", "msg_cafe"])
    await call.coordinator.announce(alone, sessionID: "ses_home", promptIDs: ["msg_cafe"])
    await call.coordinator.cancelPendingAnnouncements(promptIDs: ["msg_cafe"])
    await call.coordinator.completeFunction(callID: "del_cafe", output: "[COMPLETE] Karma Cafe closed at 4 today.")
    // The answer after the user's pause, the briefing once it has started.
    await call.advance(100)
    await call.waitFor { !call.spoken().isEmpty }
    await call.advance(400)
    await call.waitFor { call.spoken().contains(briefing) }
    let order = call.spoken()
    #expect(!order.contains(alone), "The part the delegator said isn't said twice")
    let answer = try #require(order.firstIndex { $0.contains("Karma Cafe closed at 4 today.") })
    #expect(answer < order.firstIndex(of: briefing)!)
    await call.coordinator.end()
  }

  /// A read covering every prompt in the session cancels a combined notice.
  @Test(.timeLimit(.minutes(1)))
  func aReadCoveringTheWholeRunCancelsItsCombinedNotice() async throws {
    let call = try await VoiceClockedCall.idle()
    await call.userSays("What did HOME say?", from: 1_000, to: 1_600)
    await call.delegates("del_read", at: 1_600)
    await call.advance(50)
    let combined = "This one reply answers 2 earlier requests: … Its reply: two DMs need replies."
    await call.coordinator.announce(combined, sessionID: "ses_home", promptIDs: ["msg_inbox", "msg_dms"])
    await call.coordinator.cancelPendingAnnouncements(promptIDs: ["msg_inbox", "msg_dms", "msg_narrow"])
    await call.coordinator.completeFunction(callID: "del_read", output: "[COMPLETE] HOME says two DMs need replies.")
    await call.advance(100)
    await call.waitFor { call.spoken().contains { $0.contains("HOME says two DMs need replies.") } }
    await call.advance(900)
    #expect(!call.spoken().contains(combined), "Said once, by the delegator")
    await call.coordinator.end()
  }

  /// Results released with the delegator's answer never go out on top of it:
  /// they give the voice agent a moment (`liveAnswerStartWait`) to start
  /// speaking it, then wait while it does.
  @Test(.timeLimit(.minutes(1)))
  func aResultReleasedWithTheDelegatorsAnswerWaitsForItToBeSpoken() async throws {
    let call = try await VoiceClockedCall.idle()
    await call.userSays("When does Karma Cafe close?", from: 1_000, to: 1_600)
    await call.delegates("del_cafe", at: 1_600)
    await call.advance(900)
    let briefing = "This one reply answers 3 earlier requests: … Its reply: Inbox: two X DMs need replies."
    await call.coordinator.completeFunction(callID: "del_cafe", output: "[COMPLETE] Karma Cafe closed at 4 today.")
    await call.coordinator.announce(briefing, sessionID: "ses_home", promptIDs: ["msg_inbox"])
    await call.waitFor { call.spoken().contains { $0.contains("Karma Cafe closed at 4 today.") } }
    await call.advance(399)
    #expect(!call.spoken().contains(briefing), "Not over the answer the voice agent is about to speak")
    await call.advance(1)
    await call.waitFor { call.spoken().contains(briefing) }
    await call.coordinator.end()
  }

  /// Kit's call (TestFlight 301, 170–203 s): he asked for the rules, then
  /// "Wait, don't you have them?" while the delegator read them. Its answer
  /// was ready 1.4 s after he stopped, held for the voice agent's reply; the
  /// voice agent answered from an older result ("I don't have them, what I
  /// got back was cut off"), and the rules went out 23 s later.
  private func pressedCall(pressedHold: Duration) async throws -> VoiceClockedCall {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveAppendQuiet = .milliseconds(150)
    timing.liveAppendReplyWait = .milliseconds(1_500)
    timing.liveAnswerPressedHold = pressedHold
    timing.liveAnswerPressedAfter = .milliseconds(300)
    return try await VoiceClockedCall.start(timing)
  }

  @Test(.timeLimit(.minutes(1)))
  func theAnswerTheUserIsWaitingOnGoesOutBeforeTheVoiceAgentFillsTheGap() async throws {
    let call = try await pressedCall(pressedHold: .milliseconds(600))
    await call.userSays("Okay, and what are the rules to the game", from: 170_200, to: 171_260)
    await call.delegates("del_rules", at: 171_260)
    await call.agentSpeaks("Let me check.", from: 172_540, to: 173_000)
    await call.advance(100)
    await call.playbackDrains()
    await call.advance(500)
    await call.userSays("Wait, wait. Don't you have them? Didn't it tell you them already", from: 176_100, to: 178_740)
    await call.advance(250)
    // The delegator's fresh answer lands before the voice agent's reply starts.
    await answers(call)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer], "Not held for the 1.5 s reply window: it is the reply")
    #expect(call.socket.commands.value.contains {
      if case let .appendCommentary(_, delegationID, _) = $0 { return delegationID == "del_rules" }
      return false
    })
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func anAnswerTheUserPressedForStopsTheVoiceAgentTalkingWithoutIt() async throws {
    let call = try await pressedCall(pressedHold: .milliseconds(600))
    await call.userSays("Okay, and what are the rules to the game", from: 170_200, to: 171_260)
    await call.delegates("del_rules", at: 171_260)
    await call.advance(500)
    await call.userSays("Don't you have them?", from: 176_100, to: 178_740)
    await call.advance(200)
    // The voice agent answers from an older result while the delegator works.
    await call.agentSpeaks("I don't have them, what I got back was cut off", from: 180_160, to: 183_000)
    await call.advance(50)
    await answers(call)
    #expect(call.spoken().isEmpty, "Briefly held: never cut a sentence off at once")
    await call.advance(599)
    #expect(call.spoken().isEmpty)
    await call.advance(1)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer], "Out while the voice agent still talks without it, not after it")
    await call.coordinator.end()
  }

  /// Without the user asking again, the voice agent's speech holds the
  /// answer as before: an answer never cuts off a sentence it didn't need to.
  @Test(.timeLimit(.minutes(1)))
  func anAnswerNobodyPressedForWaitsForTheVoiceAgentToFinish() async throws {
    let call = try await pressedCall(pressedHold: .milliseconds(300))
    await call.userSays("What are the rules?", from: 170_200, to: 171_260)
    await call.delegates("del_rules", at: 171_260)
    await call.advance(400)
    // A gasp the transcript tags is not the user asking again.
    await call.userSays("[gasp", from: 171_700, to: 171_800)
    await call.agentSpeaks("Let me look into that, and meanwhile here's a long aside", from: 172_000, to: 175_000)
    await call.advance(100)
    await answers(call)
    await call.advance(700)
    #expect(call.spoken().isEmpty, "Held while the voice agent speaks")
    await call.playbackDrains()
    await call.advance(149)
    #expect(call.spoken().isEmpty, "And the pause after it")
    await call.advance(1)
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer])
    await call.coordinator.end()
  }
}
