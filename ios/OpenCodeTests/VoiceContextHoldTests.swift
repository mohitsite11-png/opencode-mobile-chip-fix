import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// From Kit's Oct 24 call: after four quick switches the voice agent didn't
/// answer him (“And now you're not responding to me”). The switches' context
/// went out together 1.5 s after he stopped talking, and any append cuts
/// GPT-Live's reply off. Now they become one append, sent after the reply.
struct VoiceContextHoldTests {
  @Test func contextWaitsForTheReplyTheUserIsOwed() {
    var gate = ReplyWatch.QuietGate(quietWindow: .milliseconds(900), replyWait: .milliseconds(1_500), maxHold: .seconds(5))
    let start = ContinuousClock.now
    gate.noteUserSpoke(at: start)
    let later = start + .seconds(2)
    #expect(gate.delay(at: later) == nil, "Past the reply wait, a result goes out")
    #expect(gate.contextDelay(at: later, replyHold: .seconds(8)) == .seconds(6), "Context waits for the reply")
    gate.noteAssistantSpeaking(true, at: start + .seconds(3))
    gate.noteAssistantSpeaking(false, at: start + .seconds(4))
    #expect(gate.contextDelay(at: start + .seconds(4) + .milliseconds(900), replyHold: .seconds(8)) == nil, "Replied: quiet again")
    #expect(gate.contextDelay(at: start + .seconds(20), replyHold: .seconds(8)) == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func quickSwitchesSendOnlyTheLatestContextAfterTheReply() async throws {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveAppendQuiet = .milliseconds(200)
    timing.liveAppendReplyWait = .milliseconds(300)
    timing.liveAppendMaxHold = .seconds(5)
    timing.liveContextReplyHold = .seconds(4)
    let call = try await VoiceClockedCall.start(timing)
    let socket = call.socket
    let context: @Sendable () -> [String] = {
      socket.commands.value.compactMap { if case let .appendInstructions(_, _, content) = $0 { content } else { nil } }
    }

    await call.userSays("Why does it say now talking in SEER?", from: 1_000, to: 2_000)
    for title in ["SEER", "HOME", "SEER", "OPENCODE IOS"] {
      await call.coordinator.retarget()
      await call.coordinator.updateInstructions(full: "Full \(title).", delta: "\(VoiceInstructions.retargetPrefix) Attached to \(title).")
    }
    #expect(call.harness.callLogMarkers.value.filter { $0.hasPrefix("Dropped 1 held context update") }.count == 3)
    await call.advance(700)
    #expect(context().isEmpty, "Past the reply wait, the reply is still owed: nothing cuts it off")

    socket.server.yield(.outputTranscriptDelta(delta: "Fixing that now.", startMilliseconds: 2_800, endMilliseconds: 3_400))
    let replied = call.time.now
    await call.until { await call.coordinator.quietGate.lastAssistantSpeechAt == replied }
    await call.advance(199)
    #expect(context().isEmpty, "Never over the reply")
    await call.advance(1)
    await call.waitFor { !context().isEmpty }
    #expect(context() == ["\(VoiceInstructions.retargetPrefix) Attached to OPENCODE IOS."], "Sent a quiet window after the reply, not at the limit")
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func announcementDoesNotForceFlushHeldContextDuringUserReplyHold() async throws {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveAppendQuiet = .milliseconds(200)
    timing.liveAppendReplyWait = .milliseconds(300)
    timing.liveContextReplyHold = .seconds(8)
    let call = try await VoiceClockedCall.start(timing)
    let socket = call.socket
    let context: @Sendable () -> [String] = {
      socket.commands.value.compactMap { if case let .appendInstructions(_, _, content) = $0 { content } else { nil } }
    }

    await call.userSays("What's left on the checklist?", from: 1_000, to: 1_600)
    await call.coordinator.retarget()
    await call.coordinator.updateInstructions(full: "Full.", delta: "\(VoiceInstructions.retargetPrefix) Attached to SEER.")
    await call.advance(400)
    #expect(context().isEmpty)

    // An announcement arrives past `liveAppendReplyWait` (300 ms) while `.context` is still inside its 8 s reply hold.
    await call.coordinator.announce("The session “Upload” finished: All green.", sessionID: "ses_upload")
    await call.waitFor { call.spoken() == ["The session “Upload” finished: All green."] }
    #expect(context().isEmpty, "An announcement must never force-flush held context ahead of liveContextReplyHold")

    // Context flushes only once its 8 s reply hold expires (7,600 ms remaining).
    await call.advance(7_599)
    #expect(context().isEmpty)
    await call.advance(1)
    await call.waitFor { context() == ["\(VoiceInstructions.retargetPrefix) Attached to SEER."] }
    await call.coordinator.end()
  }
}
