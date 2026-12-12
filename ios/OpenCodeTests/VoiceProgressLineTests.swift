import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The spoken "still working" line while a delegation is out, on a test
/// clock. Kit's Nov 1 call: "Listening. I've got that.", then about 8 s of
/// tool work with nothing said.
@Suite(.serialized)
struct VoiceProgressLineTests {
  private static let timing = VoiceProgressLine.Timing(firstAfter: .seconds(5), quiet: .seconds(3), again: .seconds(20))
  private static let subagent = "a subagent on “Buy Blood domains”"

  private nonisolated struct Line: Equatable, Sendable {
    var delegationID: String?
    var content: String
  }

  private nonisolated func lines(_ call: VoiceClockedCall) -> [Line] {
    call.socket.commands.value.compactMap {
      if case let .appendCommentary(_, delegationID, content) = $0 { Line(delegationID: delegationID, content: content) } else { nil }
    }
  }

  /// Progress lines sent, however they went on the wire.
  private nonisolated func statusLines(_ call: VoiceClockedCall) -> [String] {
    call.socket.commands.value.compactMap {
      switch $0 {
      case let .appendCommentary(_, _, content), let .appendInstructions(_, _, content):
        content.hasPrefix("Status update, not the result") ? content : nil
      default:
        nil
      }
    }
  }

  private func asked(_ call: VoiceClockedCall) async {
    await call.userSays("Buy both domains and make the site", from: 0, to: 400)
    await call.delegates("del_1", at: 400)
  }

  @Test(.timeLimit(.minutes(1)))
  func speaksOnceAfterTheThresholdThenOnceMoreMuchLater() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.coordinator.noteProgressActivity(
      callID: "del_1",
      activity: VoiceProgressLine.activity(caption: "Starting subagent · Buy Blood domains")
    )
    await call.advance(4_999)
    #expect(lines(call).isEmpty)
    await call.advance(1)
    await call.waitFor { lines(call).count == 1 }
    // Bound to the delegation, as the Live docs' "still working" update.
    #expect(lines(call) == [Line(delegationID: "del_1", content: VoiceProgressLine.instruction(activity: Self.subagent))])
    await call.advance(19_999)
    #expect(lines(call).count == 1, "Once, then only after a much longer wait")
    await call.advance(1)
    await call.waitFor { lines(call).count == 2 }
    await call.advance(120_000)
    #expect(lines(call).count == 2, "Never a third")
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func neverWhileTheUserIsTalking() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.advance(4_000)
    await call.userSays("and a logo", from: 4_000, to: 4_300)
    await call.advance(2_000)
    #expect(lines(call).isEmpty, "Due at 5 s, but the user spoke at 4 s")
    await call.userSays("with a dark theme", from: 6_000, to: 6_300)
    await call.advance(2_999)
    #expect(lines(call).isEmpty, "Still within the quiet after their words")
    await call.advance(1)
    await call.waitFor { lines(call).count == 1 }
    #expect(lines(call) == [Line(delegationID: "del_1", content: VoiceProgressLine.instruction(activity: nil))])
    await call.coordinator.end()
  }

  /// The acknowledgement (or anything the voice agent says) restarts the quiet.
  @Test(.timeLimit(.minutes(1)))
  func waitsForQuietAfterTheVoiceAgentSpeaks() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.agentSpeaks("Listening, buying both now.", from: 500, to: 2_500)
    await call.advance(2_500)
    await call.playbackDrains()
    await call.advance(2_999)
    #expect(lines(call).isEmpty)
    await call.advance(1)
    await call.waitFor { lines(call).count == 1 }
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func theResultLandingCancelsIt() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.advance(4_000)
    await call.coordinator.completeFunction(callID: "del_1", output: "[COMPLETE] Bought both domains.")
    await call.waitFor { !call.spoken().isEmpty }
    #expect(await call.coordinator.progressLines.isEmpty)
    await call.advance(60_000)
    #expect(call.spoken() == ["Bought both domains."])
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func droppedWorkCancelsIt() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.coordinator.closeDelegation(callID: "del_1", reason: .superseded)
    await call.advance(60_000)
    #expect(lines(call).isEmpty)
    #expect(await call.coordinator.progressTasks.isEmpty)
    await call.coordinator.end()
  }

  /// A line never joins a queue: due while a notice is held, it waits on its
  /// own timer, and the result landing meanwhile means it never speaks.
  @Test(.timeLimit(.minutes(1)))
  func aLineWaitingOnTheChannelNeverSpeaksAfterTheResult() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.advance(4_900)
    await call.coordinator.holdNoticeForTest("Opened “Upload fixes”.")
    await call.advance(600)
    #expect(await call.coordinator.outbound.count == 1, "The line didn't queue behind the notice")
    #expect(await call.coordinator.progressLines["del_1"]?.spoken == 0)
    await call.coordinator.releaseHeldForTest()
    await call.coordinator.completeFunction(callID: "del_1", output: "[COMPLETE] Bought both domains.")
    await call.waitFor { !call.spoken().isEmpty }
    await call.advance(60_000)
    #expect(call.spoken() == ["Bought both domains."])
    await call.coordinator.end()
  }

  /// Held up, it counts nothing and later says what's running then.
  @Test(.timeLimit(.minutes(1)))
  func aLineHeldUpIsRebuiltFreshWithoutCounting() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.coordinator.noteProgressActivity(callID: "del_1", activity: "reading files")
    await call.advance(4_900)
    await call.coordinator.holdNoticeForTest("Opened “Upload fixes”.")
    await call.advance(1_100)
    #expect(statusLines(call).isEmpty)
    #expect(await call.coordinator.progressLines["del_1"]?.spoken == 0)
    await call.coordinator.noteProgressActivity(callID: "del_1", activity: "running a command")
    await call.coordinator.releaseHeldForTest()
    await call.advance(250)
    await call.waitFor { statusLines(call).count == 1 }
    #expect(statusLines(call) == [VoiceProgressLine.instruction(activity: "running a command")])
    #expect(await call.coordinator.progressLines["del_1"]?.spoken == 1)
    await call.coordinator.end()
  }

  /// A notice or result just sent is speech about to start.
  @Test(.timeLimit(.minutes(1)))
  func aCommentarySentPushesTheLineBack() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.advance(4_000)
    await call.coordinator.announce("Opened “Upload fixes”.")
    await call.waitFor { call.spoken().count == 1 }
    await call.advance(2_999)
    #expect(statusLines(call).isEmpty, "Due at 5 s, but a notice went out at 4 s")
    await call.advance(1)
    await call.waitFor { statusLines(call).count == 1 }
    await call.coordinator.end()
  }

  /// Two delegations' lines are never spoken back to back.
  @Test(.timeLimit(.minutes(1)))
  func twoDelegationsLinesKeepTheQuietBetweenThem() async throws {
    let call = try await VoiceClockedCall.idle(progress: Self.timing)
    await asked(call)
    await call.advance(1_000)
    await call.userSays("and a logo", from: 1_000, to: 1_300)
    await call.delegates("del_2", at: 1_300)
    await call.advance(4_000)
    await call.waitFor { statusLines(call).count == 1 }
    #expect(lines(call).last?.delegationID == "del_1")
    await call.advance(2_999)
    #expect(statusLines(call).count == 1, "del_2 was due at 6 s, but del_1's line went at 5 s")
    await call.advance(1)
    await call.waitFor { statusLines(call).count == 2 }
    #expect(lines(call).last?.delegationID == "del_2")
    await call.coordinator.end()
  }

  /// Server Voice: the backend's final round is the answer, so no line follows.
  @Test(.timeLimit(.minutes(1)))
  func serverVoicesFinalRoundStopsTheLine() async throws {
    let backend = VoiceDelegator.responsesDelegation(context: "Viewing session \"Upload\".")
    let call = try await VoiceClockedCall.idle(progress: Self.timing, delegation: .responses(backend))
    await call.userSays("Which projects do I have?", from: 0, to: 400)
    call.socket.server.yield(.delegationCreated(id: "del_1", target: "responses", offsetMilliseconds: 400))
    await call.until { await call.coordinator.progressLines["del_1"] != nil }
    await call.advance(4_000)
    call.socket.server.yield(.responseEvent(delegationID: "del_1", .created(responseID: "resp_1")))
    call.socket.server.yield(.responseEvent(delegationID: "del_1", .message("You have one project.")))
    call.socket.server.yield(.responseEvent(delegationID: "del_1", .finished(responseID: "resp_1", status: "completed", error: nil)))
    let answer = await call.coordinator.delegatorRound(delegationID: "del_1")
    #expect(answer == .success(VoiceDelegator.Response(id: "resp_1", calls: [], text: "You have one project.")))
    #expect(await call.coordinator.progressLines["del_1"] == nil)
    await call.advance(60_000)
    #expect(statusLines(call).isEmpty)
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func endingAServerDelegationStopsTheLine() async throws {
    let backend = VoiceDelegator.responsesDelegation(context: "Viewing session \"Upload\".")
    let call = try await VoiceClockedCall.idle(progress: Self.timing, delegation: .responses(backend))
    await call.userSays("Which projects do I have?", from: 0, to: 400)
    call.socket.server.yield(.delegationCreated(id: "del_1", target: "responses", offsetMilliseconds: 400))
    await call.until { await call.coordinator.progressLines["del_1"] != nil }
    await call.advance(4_000)
    await call.coordinator.endServerDelegation("del_1", "The call ended the delegation.")
    #expect(await call.coordinator.progressLines.isEmpty)
    await call.advance(60_000)
    #expect(statusLines(call).isEmpty)
    await call.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func offWithoutTiming() async throws {
    let call = try await VoiceClockedCall.idle()
    await asked(call)
    await call.advance(60_000)
    #expect(lines(call).isEmpty)
    await call.coordinator.end()
  }

  @Test func dueWaitsForTheThresholdAndForQuiet() {
    let start = ContinuousClock.now
    var tracker = VoiceProgressLine.Tracker(delegatedAt: start)
    #expect(VoiceProgressLine.due(tracker, lastSpeechAt: nil, timing: Self.timing) == start + .seconds(5))
    #expect(VoiceProgressLine.due(tracker, lastSpeechAt: start + .seconds(4), timing: Self.timing) == start + .seconds(7))
    #expect(VoiceProgressLine.due(tracker, lastSpeechAt: nil, timing: .init()) == nil, "Off")
    tracker.spoken = 1
    tracker.lastLineAt = start + .seconds(6)
    #expect(VoiceProgressLine.due(tracker, lastSpeechAt: start + .seconds(7), timing: Self.timing) == start + .seconds(26))
    tracker.spoken = 2
    #expect(VoiceProgressLine.due(tracker, lastSpeechAt: nil, timing: Self.timing) == nil)
  }

  @Test func activitySaysWhatIsRunning() {
    #expect(VoiceProgressLine.activity(caption: "Starting subagent · Buy Blood domains") == Self.subagent)
    #expect(VoiceProgressLine.activity(caption: "Running shell") == "running a command")
    #expect(VoiceProgressLine.activity(caption: "Reading VoiceFeature.swift") == "reading files")
    #expect(VoiceProgressLine.activity(caption: "Searching files") == "searching the code")
    #expect(VoiceProgressLine.activity(caption: "Reading web page") == "reading a web page")
    // Only listed captions are spoken: no tool name is ever read aloud.
    #expect(VoiceProgressLine.activity(caption: "Working") == nil)
    #expect(VoiceProgressLine.activity(caption: "Ending call") == nil)
    #expect(VoiceProgressLine.activity(caption: "Running deploy prod") == nil)
    #expect(VoiceProgressLine.activity(caption: "Running script") == nil)
    // Every caption `toolCaption` can give is either listed or unspoken.
    for name in ["ios_voice_end_call", "mcp__acme__deploy_prod", "some-internal-tool", "skill"] {
      let caption = VoiceSessionDelegator.toolCaption(name: name, input: nil)
      #expect(caption.flatMap(VoiceProgressLine.activity(caption:)) == nil, "\(name)")
    }
    #expect(VoiceProgressLine.activity(delegatorTool: "send_message") == "messaging a session")
    #expect(VoiceProgressLine.activity(delegatorTool: "end_call") == nil)
    let line = VoiceProgressLine.instruction(activity: "running a command")
    #expect(line.contains("not the result") && line.contains("Never say it's done"))
  }
}

extension LiveCallCoordinator {
  /// A notice held as if it would cut someone off, with no flush scheduled.
  func holdNoticeForTest(_ content: String) {
    let now = clock.now()
    outbound.enqueue([PendingAppend(
      role: .announcement(id: nil, sessionID: nil, promptIDs: [], enqueuedAt: now),
      kind: .commentary,
      delegationID: nil,
      content: content,
      enqueuedAt: now
    )], at: now)
  }

  func releaseHeldForTest() {
    outbound.removeAll()
  }
}
