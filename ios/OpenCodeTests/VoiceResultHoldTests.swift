import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// How long a result waits so it doesn't cut anyone off, on a test clock:
/// a loaded machine stretching a pause can't change what the call does (the
/// real clock failed these in train smoke runs on Oct 25).
@Suite(.serialized)
struct VoiceResultHoldTests {
  private let result = "The session “Upload” finished the work you started there. Its reply: All tests pass."

  /// Measured against gpt-live-1: any append stops it mid-sentence, so
  /// appends wait for a quiet moment, and for a reply the user is owed.
  @Test(.timeLimit(.minutes(1)))
  func appendsWaitUntilNeitherSideIsSpeaking() async throws {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveAppendQuiet = .milliseconds(250)
    timing.liveAppendReplyWait = .milliseconds(600)
    let call = try await VoiceClockedCall.start(timing)
    var iterator = call.events.makeAsyncIterator()
    let socket = call.socket
    let appends: @Sendable () -> [String] = {
      socket.commands.value.compactMap { command in
        switch command {
        case let .appendInstructions(_, _, content), let .appendThinking(_, _, content), let .appendCommentary(_, _, content): content
        default: nil
        }
      }
    }

    // The assistant is talking: context and news are held, in order.
    socket.server.yield(.outputTranscriptDelta(delta: "Once upon a time", startMilliseconds: 100, endMilliseconds: 400))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Once upon a time"))
    await call.coordinator.updateInstructions(full: "Full.", delta: "Context for session B.")
    await call.coordinator.announce("Session B finished.")
    await call.advance(249)
    #expect(appends().isEmpty, "Nothing may interrupt the assistant mid-sentence")
    await call.advance(1)
    await call.waitFor { appends().first == "Context for session B." }
    // News waits a moment longer when it was held behind context.
    await call.advance(200)
    await call.waitFor { appends().count == 2 }
    #expect(appends() == ["Context for session B.", "Session B finished."])

    // The user just spoke and the reply hasn't started: hold past the plain quiet.
    await call.userSays("What changed?", from: 2_000, to: 2_400)
    await call.coordinator.updateInstructions(full: "Full.", delta: "Context for session C.")
    await call.advance(599)
    #expect(appends().count == 2, "A reply is owed; context waits for it")
    await call.advance(1)
    await call.waitFor { appends().count == 3 }
    #expect(appends().last == "Context for session C.")

    // Each delivery is a call-log marker with how long it was held; a held
    // notice has its own "Sent held notice" line instead.
    let marks = call.harness.callLogMarkers.value
    #expect(marks.count == 2)
    #expect(marks.allSatisfy { $0.hasPrefix("Sent instructions to the voice agent") })
    #expect(marks.first?.hasPrefix("Sent instructions to the voice agent · held ") == true)
    let held = marks.first.flatMap { $0.split(separator: "·")[1].split(separator: " ")[1] }.flatMap { Double($0) } ?? 0
    #expect(held >= 0.2, "It waited out the assistant's sentence")
    #expect(marks.first?.contains("it last spoke") == true)

    // A held multi-chunk completion notice is suppressed whole (no orphan trailing chunks) by its prompt.
    await call.userSays("Did Blog game finish?", from: 6_000, to: 6_400)
    let longSummary = String(repeating: "Verified another scoring rule in the test suite. ", count: 40)
    let multiChunkNotice = "The session “Blog game” finished the work you started there. Its reply: \(longSummary)"
    #expect(LiveContentChunker.chunks(multiChunkNotice).count > 1)
    await call.coordinator.announce(multiChunkNotice, sessionID: "ses_blog", promptIDs: ["msg_blog"])
    await call.coordinator.cancelPendingAnnouncements(promptIDs: ["msg_blog"])
    await call.advance(700)
    #expect(appends().count == 3, "All chunks of the cancelled multi-chunk announcement must be removed")
    await call.coordinator.end()
  }

  /// A result that lands while the user is talking (or just said "okay,
  /// thanks") waits only for the reply that's about to start, then is spoken.
  @Test(.timeLimit(.minutes(1)))
  func aResultLandingMidSpeechIsSpokenAtTheNextQuietMoment() async throws {
    let call = try await VoiceClockedCall.idle()
    let result = "The session “Upload” finished the work you started there. Its reply: All 11 upload tests pass."
    await call.userSays("Okay, thanks", from: 1_000, to: 1_400)
    await call.advance(30)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.advance(269)
    #expect(call.spoken().isEmpty, "Never over the user or right after them")
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken() == [result], "Out once the reply is late (300 ms), with no long quiet first")
    #expect(!call.socket.commands.value.contains {
      if case let .appendThinking(_, _, content) = $0 { return content.contains("All 11 upload tests pass") }
      return false
    }, "Spoken, not turned into background")
    await call.coordinator.end()
  }

  /// Watched-session announcements wait behind an active foreground delegation
  /// up to the 15 s silence cap, while `ios_voice_say` (`sessionID == nil`)
  /// still speaks at the next quiet moment.
  @Test(.timeLimit(.minutes(1)))
  func watchedSessionAnnouncementWaitsForActiveForegroundDelegationUpToSilenceCap() async throws {
    let call = try await VoiceClockedCall.idle(answerSpeakingHold: .seconds(1))
    let result = "The session “Upload” finished the work you started there. Its reply: Done — fixed the retry loop."
    await call.userSays("Wait, check the docs instead", from: 1_000, to: 1_600)
    await call.delegates("del_docs", at: 1_600)
    await call.advance(50)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.coordinator.announce("Say briefly that you're checking docs.")
    await call.advance(250)
    await call.waitFor { call.spoken() == ["Say briefly that you're checking docs."] }
    await call.advance(5_000)
    #expect(!call.spoken().contains(result), "Watched-session notice stays held behind the active foreground delegation")

    await call.coordinator.completeFunction(callID: "del_docs", output: "[COMPLETE] The docs are up to date.")
    await call.waitFor { call.spoken().contains("The docs are up to date.") }
    #expect(call.spoken() == ["Say briefly that you're checking docs.", "The docs are up to date."], "Foreground answer speaks ahead of the background notice")
    await call.advance(1_050)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken().last == result)

    // A silent multi-minute delegation still releases urgent background news at the 15 s silence cap.
    await call.userSays("Run the full build", from: 8_000, to: 8_400)
    await call.delegates("del_long", at: 8_400)
    let secondNotice = "The session “Deploy” finished: Canary is live."
    await call.coordinator.announce(secondNotice, sessionID: "ses_deploy")
    await call.advance(14_999)
    #expect(!call.spoken().contains(secondNotice))
    await call.advance(1)
    await call.waitFor { call.spoken().contains(secondNotice) }
    await call.coordinator.end()
  }

  /// The voice agent talking on and on holds a result only so long, then it
  /// goes out even though that cuts the speech off.
  @Test(.timeLimit(.minutes(1)))
  func continuousSpeechHoldsAResultOnlyUpToTheLimit() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(600))
    await call.agentSpeaks("And another thing about the weather", from: 1_000, to: 9_000)
    await call.advance(100)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.advance(300)
    #expect(call.spoken().isEmpty, "Held while the voice agent is mid-sentence")
    await call.advance(299)
    #expect(call.spoken().isEmpty)
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken() == [result], "Out at the limit, still speaking")
    await call.coordinator.end()
  }

  /// Once the answer has been spoken, later speech isn't taken for it: a
  /// result waits on that speech only the usual limit.
  @Test(.timeLimit(.minutes(1)))
  func speechAfterTheAnswerHoldsAResultOnlyTheUsualLimit() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(500), answerSpeakingHold: .seconds(5))
    let answer = LiveCallCoordinatorTests.rulesAnswer
    await call.userSays("What are the rules?", from: 500, to: 900)
    await call.delegates("del_rules", at: 900)
    await call.advance(500)
    await call.coordinator.completeFunction(callID: "del_rules", output: "[COMPLETE] \(answer)")
    await call.waitFor { !call.spoken().isEmpty }
    #expect(call.spoken() == [answer])
    // The answer is spoken and ends.
    await call.agentSpeaks(from: 2_000)
    await call.advance(100)
    await call.playbackDrains()
    await call.advance(400)
    // Then the voice agent talks about something else, on and on.
    await call.agentSpeaks(from: 4_000)
    await call.advance(50)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.advance(499)
    #expect(!call.spoken().contains(result), "Held while it talks")
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken() == [answer, result], "The usual limit, not the answer's")
    await call.coordinator.end()
  }

  /// The limit only ever cuts the voice agent off: while the user is still
  /// talking, a result waits, however long it has been held.
  @Test(.timeLimit(.minutes(1)))
  func theUserSpeakingHoldsAResultPastTheLimit() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(300))
    await call.userSays("So", from: 1_000)
    await call.advance(30)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    for index in 1...10 {
      await call.advance(80)
      #expect(!call.spoken().contains(result), "Held while the user talks (\(index * 80) ms)")
      await call.userSays(" and", from: 1_000 + index * 80)
    }
    await call.advance(149)
    #expect(!call.spoken().contains(result), "Still within the user's pause")
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    #expect(call.spoken().contains(result), "Out once they pause")
    await call.coordinator.end()
  }

  /// The live call's turn-taking, on a test clock: no caps, a 2 s quiet gap
  /// after the user, the microphone read, talking over stops the voice agent.
  private static func turnTaking() async throws -> VoiceClockedCall {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveAppendQuiet = .milliseconds(900)
    timing.liveAppendReplyWait = .milliseconds(1_500)
    timing.liveAppendMaxHold = .zero
    timing.liveResultMaxHold = .zero
    timing.liveUserQuietGap = .seconds(2)
    timing.liveMicVoiceLevel = 0.35
    timing.liveBargeIn = .milliseconds(600)
    return try await VoiceClockedCall.start(timing)
  }

  /// Kit's Oct 30 call (632.5–655.8 s): a result arrived 2.5 s into a long
  /// dictation, was held 450 ms past each transcript fragment and at most
  /// 5 s, went out 1.5 s into a pause, and the voice agent talked over him
  /// for 9 s. Now it waits until he has been quiet for 2 s, however long
  /// he talks, through pauses the transcript has no words for.
  @Test(.timeLimit(.minutes(1)))
  func aResultDuringDictationWaitsUntilTheUserHasFinished() async throws {
    let call = try await Self.turnTaking()
    // Fragments every 1.2 s, with a 2.6 s gap the microphone still hears
    // him talk through; 20 s of dictation, four times the old cap.
    let fragments: Set<Int> = Set(stride(from: 0, through: 8_400, by: 1_200)).union(Set(stride(from: 11_000, through: 20_000, by: 1_200)))
    var lastHeard = 0
    for at in stride(from: 0, through: 20_000, by: 200) {
      if at > 0 { await call.advance(200) }
      if fragments.contains(at) {
        await call.userSays(" and then", from: at)
        lastHeard = at
      }
      if (8_400...11_000).contains(at) {
        await call.micHearsUser()
        lastHeard = at
      }
      if at == 2_600 { await call.coordinator.announce(result, sessionID: "ses_upload") }
      #expect(!call.spoken().contains(result), "Held while the user dictates (\(at) ms)")
    }
    #expect(lastHeard == 19_400)
    await call.advance(1_399)
    #expect(!call.spoken().contains(result), "Held through the 2 s quiet gap")
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    await call.coordinator.end()
  }

  /// No cap releases a result while the user talks, and the voice agent's
  /// own speech holds it until that has finished too.
  @Test(.timeLimit(.minutes(1)))
  func noCapReleasesAResult() async throws {
    let call = try await Self.turnTaking()
    await call.agentSpeaks("Let me check on that.", from: 0)
    await call.coordinator.announce(result, sessionID: "ses_upload")
    for frame in 1...80 {
      await call.advance(100)
      await call.agentSpeaks(from: frame * 100)
    }
    #expect(!call.spoken().contains(result), "Held 8 s while the voice agent speaks")
    await call.playbackDrains()
    await call.advance(500)
    await call.userSays("Wait, also", from: 9_000)
    for index in 1...20 {
      await call.advance(1_000)
      #expect(!call.spoken().contains(result), "Held while the user talks (\(index) s)")
      await call.userSays(" and", from: 9_000 + index * 1_000)
    }
    await call.advance(1_999)
    #expect(!call.spoken().contains(result))
    await call.advance(1)
    await call.waitFor { call.spoken().contains(result) }
    await call.coordinator.end()
  }

  /// The user talking over the voice agent, words and voice, stops its
  /// audio; the rest of what it says is dropped until its stream goes quiet.
  @Test(.timeLimit(.minutes(1)))
  func talkingOverTheVoiceAgentStopsIt() async throws {
    let call = try await Self.turnTaking()
    await call.agentSpeaks("The session Upload finished", from: 0)
    for at in stride(from: 100, through: 400, by: 100) {
      await call.advance(100)
      await call.agentSpeaks(from: at)
      if at >= 200 { await call.micHearsUser() }
    }
    await call.userSays("Stop, wait", from: 300)
    #expect(call.harness.flushes.value == 0, "Not yet: 200 ms of the user's voice")
    for at in stride(from: 500, through: 800, by: 100) {
      await call.advance(100)
      if await call.coordinator.droppingAssistantSpeech { break }
      await call.agentSpeaks(from: at)
      await call.micHearsUser()
    }
    await call.until { await call.coordinator.droppingAssistantSpeech }
    #expect(call.harness.flushes.value == 1)
    #expect(call.harness.callLogMarkers.value.contains("Stopped the voice agent: the user talked over it"))
    #expect(await !call.coordinator.quietGate.assistantSpeaking)

    // It talks on: none of that plays.
    let enqueued = call.harness.enqueues.value
    call.socket.server.yield(.outputTranscriptDelta(delta: " and all tests pass", startMilliseconds: 900, endMilliseconds: 1_100))
    call.socket.server.yield(.outputAudio(pcm: LiveCallCoordinatorTests.speechPCM, startMilliseconds: 900, endMilliseconds: 1_000))
    await call.advance(100)
    await call.userSays(" I meant", from: 900)
    #expect(call.harness.enqueues.value == enqueued)
    #expect(await !call.coordinator.quietGate.assistantSpeaking)

    // Half a second of quiet in its stream, and it's heard again.
    let silence = Data(count: 4_800)
    for _ in 0..<5 { call.socket.server.yield(.outputAudio(pcm: silence, startMilliseconds: nil, endMilliseconds: nil)) }
    await call.until { await !call.coordinator.droppingAssistantSpeech }
    await call.advance(100)
    await call.agentSpeaks("Sure.", from: 2_000)
    #expect(call.harness.enqueues.value == enqueued + 1)
    await call.coordinator.end()
  }

  /// Without words, a noise on the microphone holds nothing.
  @Test(.timeLimit(.minutes(1)))
  func aNoiseWithoutWordsHoldsNothing() async throws {
    let call = try await Self.turnTaking()
    await call.micHearsUser()
    await call.coordinator.announce(result, sessionID: "ses_upload")
    await call.waitFor { call.spoken().contains(result) }
    await call.coordinator.end()
  }
}
