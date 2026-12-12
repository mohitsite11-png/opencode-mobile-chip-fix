import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

/// Serialized: every harness resets the shared `VoiceAudioLevels`, so tests
/// running in parallel cleared each other's meter readings.
@Suite(.serialized)
struct LiveCallCoordinatorTests {
  nonisolated final class FakeLiveSocket: Sendable {
    let config: LiveSessionConfig
    let events: AsyncThrowingStream<LiveServerEvent, any Error>
    let server: AsyncThrowingStream<LiveServerEvent, any Error>.Continuation
    let commands = LockIsolated<[LiveCommand]>([])
    let closed = LockIsolated(false)
    let holdsClose = LockIsolated(false)
    let closeWaiter = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
    let failOnCommentaryIndex = LockIsolated<Int?>(nil)
    let commentaryCount = LockIsolated(0)
    /// While set, the first commentary sent stalls inside the socket's send.
    let stallFirstCommentary = LockIsolated(false)
    let commentaryEntered = LockIsolated(0)

    init(config: LiveSessionConfig) {
      self.config = config
      (events, server) = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()
    }

    var isHeldClosing: Bool { closeWaiter.value != nil }

    func send(_ command: LiveCommand) throws {
      try Task.checkCancellation()
      if case .appendCommentary = command {
        let current = commentaryCount.withValue { value in
          let idx = value
          value += 1
          return idx
        }
        if failOnCommentaryIndex.value == current {
          throw URLError(.networkConnectionLost)
        }
      }
      commands.withValue { $0.append(command) }
    }

    func close() async {
      closed.setValue(true)
      guard holdsClose.value else { return }
      await withCheckedContinuation { continuation in closeWaiter.setValue(continuation) }
    }

    func releaseClose() {
      closeWaiter.withValue { $0?.resume(); $0 = nil }
    }
  }

  nonisolated final class Harness: Sendable {
    let sockets = LockIsolated<[FakeLiveSocket]>([])
    let failingConnects = LockIsolated(0)
    let opened: AsyncStream<FakeLiveSocket>
    private let openedContinuation: AsyncStream<FakeLiveSocket>.Continuation
    let capture: AsyncStream<Data>.Continuation
    let audioEvents: AsyncStream<VoiceAudioEvent>.Continuation
    let flushes = LockIsolated(0)
    let enqueues = LockIsolated(0)
    let audioStopped = LockIsolated(0)
    let coordinator: LiveCallCoordinator
    let diagnostics = DiagnosticsRecorder(enabled: true, defaults: nil)
    let callLogMarkers = LockIsolated<[String]>([])

    init(
      timing: VoiceCallTiming = VoiceCallTiming(
        rotateAfter: 3_000,
        forceRotateAfter: 3_500,
        retryDelays: [0.01, 0.01, 0.01],
        liveDelegationSettle: .zero,
        liveTranscriptSettle: .milliseconds(40),
        liveAcknowledgementWait: .zero
      ), clock: VoiceCallClock = .live
    ) {
      (opened, openedContinuation) = AsyncStream<FakeLiveSocket>.makeStream()
      let (captureStream, captureContinuation) = AsyncStream<Data>.makeStream()
      let (audioStream, audioContinuation) = AsyncStream<VoiceAudioEvent>.makeStream()
      self.capture = captureContinuation
      self.audioEvents = audioContinuation
      let callLogMarkers = callLogMarkers
      self.coordinator = LiveCallCoordinator(timing: timing, clock: clock, diagnostics: diagnostics) { marker in
        callLogMarkers.withValue { $0.append(marker) }
      }
      self.captureStream = captureStream
      self.audioStream = audioStream
    }

    private let captureStream: AsyncStream<Data>
    private let audioStream: AsyncStream<VoiceAudioEvent>

    var voiceEvents: [String] {
      diagnostics.snapshot().map(\.name).filter { $0.hasPrefix("voice_") }
    }

    func start(instructions: String = "Be brief.", delegation: LiveDelegation = .client, unboundSpeechUsesInstructions: Bool = false) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
      let live = LiveClient(connect: { [self] _, config in
        if !sockets.value.isEmpty, failingConnects.value > 0 {
          failingConnects.withValue { $0 -= 1 }
          throw URLError(.notConnectedToInternet)
        }
        let socket = FakeLiveSocket(config: config)
        sockets.withValue { $0.append(socket) }
        openedContinuation.yield(socket)
        return LiveConnection(
          events: socket.events,
          send: { command in
            await Task.yield()
            if case .appendCommentary = command,
               socket.commentaryEntered.withValue({ $0 += 1; return $0 }) == 1 {
              while socket.stallFirstCommentary.value { try? await Task.sleep(for: .milliseconds(5)) }
            }
            try socket.send(command)
          },
          close: { await socket.close() }
        )
      })
      let enqueues = self.enqueues
      let flushes = self.flushes
      let audioStopped = self.audioStopped
      let captureStream = self.captureStream
      let audioStream = self.audioStream
      let audio = VoiceAudioClient(start: {
        VoiceAudioLevels.shared.reset()
        return VoiceAudioSession(
          capture: captureStream,
          events: audioStream,
          enqueue: { pcm, _ in
            enqueues.withValue { $0 += 1 }
            if let buffer = PCM.playbackBuffer(from: pcm) {
              VoiceAudioLevels.shared.updateAssistant(playing: buffer)
            }
          },
          flush: {
            flushes.withValue { $0 += 1 }
            VoiceAudioLevels.shared.clearAssistant()
            return 0
          },
          setMuted: { muted in VoiceAudioLevels.shared.isMuted = muted },
          stop: {
            audioStopped.withValue { $0 += 1 }
            VoiceAudioLevels.shared.reset()
          }
        )
      })
      return try await coordinator.start(
        apiKey: "test",
        config: LiveSessionConfig(instructions: instructions, delegation: delegation, unboundSpeechUsesInstructions: unboundSpeechUsesInstructions),
        live: live,
        audio: audio
      )
    }
  }

  private func waitUntil(_ condition: @Sendable () -> Bool) async {
    await eventually(timeout: .seconds(5), step: .milliseconds(5), wallClock: true, condition)
  }

  /// Server Voice: GPT-Live runs the delegator on its Responses backend. The
  /// call hands each finished round to the phone, sends the tool results
  /// back with `response.item.create` and continues with `response.create`,
  /// and never appends with the delegation's ID (Responses rejects it).
  @Test(.timeLimit(.minutes(1)))
  func responsesDelegationHandsToolRoundsToThePhoneAndTakesTheirResults() async throws {
    let harness = Harness()
    let backend = VoiceDelegator.responsesDelegation(context: "Viewing session \"Upload\".")
    let events = try await harness.start(delegation: .responses(backend))
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    #expect(socket.config.delegation == .responses(backend))
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Which projects do I have?", startMilliseconds: 500, endMilliseconds: 1_400))
    _ = try await iterator.next()
    socket.server.yield(.delegationCreated(id: "del_1", target: "responses", offsetMilliseconds: 1_500))
    #expect(try await iterator.next() == .serverDelegation(callID: "del_1"))

    let call = VoiceDelegator.ToolCall(callID: "call_1", name: "list_projects", arguments: "{}")
    socket.server.yield(.responseEvent(delegationID: "del_1", .created(responseID: "resp_1")))
    socket.server.yield(.responseEvent(delegationID: "del_1", .functionCall(call)))
    socket.server.yield(.responseEvent(delegationID: "del_1", .finished(responseID: "resp_1", status: "completed", error: nil)))
    let first = await harness.coordinator.delegatorRound(delegationID: "del_1")
    #expect(first == .success(VoiceDelegator.Response(id: "resp_1", calls: [call], text: "")))

    let accepted = await harness.coordinator.submitDelegatorInput(
      delegationID: "del_1",
      input: [.toolOutput(callID: "call_1", output: #"[{"name":"opencode-ios"}]"#)]
    )
    #expect(accepted)
    let backendCommands = socket.commands.value.filter {
      switch $0 {
      case .responseItemCreate, .responseCreate: true
      default: false
      }
    }
    #expect(backendCommands.count == 2)
    if case let .responseItemCreate(_, item)? = backendCommands.first {
      #expect(item == VoiceDelegator.InputItem.toolOutput(callID: "call_1", output: #"[{"name":"opencode-ios"}]"#).liveItem)
    } else {
      Issue.record("The tool result goes first")
    }
    if case .responseCreate? = backendCommands.last {} else { Issue.record("Then the backend continues") }

    // An answer arriving before the phone asks for it waits for it.
    socket.server.yield(.responseEvent(delegationID: "del_1", .message("You have one project, opencode-ios.")))
    socket.server.yield(.responseEvent(delegationID: "del_1", .finished(responseID: "resp_2", status: "completed", error: nil)))
    try await Task.sleep(for: .milliseconds(50))
    let second = await harness.coordinator.delegatorRound(delegationID: "del_1")
    #expect(second == .success(VoiceDelegator.Response(id: "resp_2", calls: [], text: "You have one project, opencode-ios.")))

    // GPT-Live already has the answer: completing it appends nothing.
    await harness.coordinator.completeFunction(callID: "del_1", output: "")
    try await Task.sleep(for: .milliseconds(50))
    #expect(!socket.commands.value.contains {
      switch $0 {
      case let .appendCommentary(_, delegationID, _), let .appendThinking(_, delegationID, _), let .appendInstructions(_, delegationID, _):
        delegationID != nil
      default:
        false
      }
    })
    #expect(!socket.commands.value.contains { if case .appendCommentary = $0 { true } else { false } })

    // The screen moved: the backend's prompt follows, once.
    await harness.coordinator.updateDelegatorInstructions("Viewing session \"Docs\".")
    await harness.coordinator.updateDelegatorInstructions("Viewing session \"Docs\".")
    #expect(socket.commands.value.filter { if case .updateDelegatorInstructions = $0 { true } else { false } }.count == 1)

    // A round asked for after the call ends gives up instead of hanging.
    await harness.coordinator.end()
    let late = await harness.coordinator.delegatorRound(delegationID: "del_1")
    if case .success = late { Issue.record("No rounds after the call ends") }
  }

  /// A Responses delegation waiting on its next round gives up when the call
  /// ends, so its tool loop never hangs.
  @Test(.timeLimit(.minutes(1)))
  func responsesDelegationRoundFailsWhenTheCallEnds() async throws {
    let harness = Harness()
    let events = try await harness.start(delegation: .responses(VoiceDelegator.responsesDelegation(context: "Draft.")))
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    socket.server.yield(.delegationCreated(id: "del_2", target: "responses", offsetMilliseconds: 900))
    #expect(try await iterator.next() == .serverDelegation(callID: "del_2"))
    let coordinator = harness.coordinator
    let waiting = Task { await coordinator.delegatorRound(delegationID: "del_2") }
    try await Task.sleep(for: .milliseconds(50))
    await coordinator.end()
    let round = await waiting.value
    #expect(round == .failure(OpenCodeClientError(message: "The voice call ended.")))
  }

  /// A client-delegation call ignores Responses delegations it didn't ask for.
  @Test(.timeLimit(.minutes(1)))
  func clientDelegationIgnoresResponsesDelegations() async throws {
    let harness = Harness()
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    socket.server.yield(.delegationCreated(id: "del_3", target: "responses", offsetMilliseconds: 900))
    socket.server.yield(.delegationCreated(id: "del_4", target: "client", offsetMilliseconds: 1_000))
    #expect(try await iterator.next() == .functionCall(callID: "del_4", name: "delegate", arguments: .object([:])))
    await harness.coordinator.end()
  }

  /// A result is stuck mid-send on the socket, so the slot is taken, while
  /// a delegation's answer waits its turn after the user's request.
  private func answerWaitingForTheSlot() async throws -> (VoiceClockedCall, Task<Void, Never>) {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(200), answerSpeakingHold: .seconds(1))
    call.socket.stallFirstCommentary.setValue(true)
    // Stalls inside the send, so it isn't awaited.
    Task { await call.coordinator.announce("The session “Upload” finished the work you started there. Its reply: All tests pass.", sessionID: "ses_upload") }
    await call.waitFor { call.socket.commentaryEntered.value == 1 }
    await askedForTheRules(call)
    let answering = Task { await call.coordinator.completeFunction(callID: "del_rules", output: "[COMPLETE] \(Self.rulesAnswer)") }
    await call.until { await call.coordinator.sendSlotWaiters.count == 1 }
    #expect(call.spoken().isEmpty)
    return (call, answering)
  }

  /// The user asked for the rules, a delegation took it, and their reply wait passed.
  private func askedForTheRules(_ call: VoiceClockedCall) async {
    await call.userSays("What are the rules?", from: 500, to: 900)
    await call.delegates("del_rules", at: 900)
    await call.advance(500)
  }

  nonisolated private static func commentary(_ socket: FakeLiveSocket) -> [(delegationID: String?, content: String)] {
    socket.commands.value.compactMap { if case let .appendCommentary(_, id, content) = $0 { (id, content) } else { nil } }
  }

  /// The session is replaced while the answer waits its turn: it goes to the
  /// new session without its delegation, as an earlier request's result.
  @Test(.timeLimit(.minutes(1)))
  func anAnswerWaitingForTheSlotGoesAsAnEarlierResultWhenTheSessionIsReplaced() async throws {
    let (call, answering) = try await answerWaitingForTheSlot()
    let (harness, socket) = (call.harness, call.socket)
    socket.server.yield(.sessionClosed(reason: .expired, usageSeconds: 10))
    await waitUntil { harness.sockets.value.count == 2 }
    let next = harness.sockets.value[1]
    next.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    try await Task.sleep(for: .milliseconds(100))
    socket.stallFirstCommentary.setValue(false)
    await answering.value
    await waitUntil { Self.commentary(next).contains { $0.content.contains("roly-poly") } }
    let sent = try #require(Self.commentary(next).first { $0.content.contains("roly-poly") })
    #expect(sent.delegationID == nil)
    #expect(sent.content.hasPrefix("Result of an earlier request"))
    #expect(!(Self.commentary(socket) + Self.commentary(next)).contains { $0.delegationID == "del_rules" }, "Never the old session's delegation")
    await harness.coordinator.end()
  }

  /// A cancelled waiter gives up at once, and ending the call turns away
  /// everyone still waiting: nothing they carried is sent or queued, even
  /// when the send holding the slot fails afterwards.
  @Test(.timeLimit(.minutes(1)))
  func waitersForTheSlotGiveUpWhenCancelledOrTheCallEnds() async throws {
    let (call, answering) = try await answerWaitingForTheSlot()
    let (harness, socket) = (call.harness, call.socket)
    let instructions = Task { await harness.coordinator.updateInstructions(full: "Full.", delta: "Context for session C.") }
    let cancelled = Task { await harness.coordinator.updateInstructions(full: "Full.", delta: "Cancelled context.") }
    try await Task.sleep(for: .milliseconds(50))
    cancelled.cancel()
    await cancelled.value
    await harness.coordinator.end()
    await answering.value
    await instructions.value
    // The send that held the slot fails now the call is over.
    socket.failOnCommentaryIndex.setValue(0)
    socket.stallFirstCommentary.setValue(false)
    try await Task.sleep(for: .milliseconds(100))
    #expect(!socket.commands.value.contains {
      switch $0 {
      case let .appendCommentary(_, _, content): content.contains("roly-poly")
      case let .appendInstructions(_, _, content): content.contains("context")
      default: false
      }
    })
    #expect(await harness.coordinator.pendingAppendCount == 0, "Nothing queued after the call ended")
  }

  /// The call ends while an answer holds the slot, its first chunk stuck in
  /// the send. Whether that send then fails or goes through, no further
  /// chunk is sent and nothing is queued.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func anAnswerMidSendStopsWhenTheCallEnds(lateSendFails: Bool) async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(200), answerSpeakingHold: .seconds(1))
    let (harness, socket) = (call.harness, call.socket)
    await askedForTheRules(call)
    let longAnswer = String(repeating: "\(Self.rulesAnswer) ", count: 12)
    #expect(LiveContentChunker.commentaryChunks(from: "[COMPLETE] \(longAnswer)").count > 1)
    socket.stallFirstCommentary.setValue(true)
    let answering = Task { await harness.coordinator.completeFunction(callID: "del_rules", output: "[COMPLETE] \(longAnswer)") }
    await waitUntil { socket.commentaryEntered.value == 1 }
    await harness.coordinator.end()
    if lateSendFails { socket.failOnCommentaryIndex.setValue(0) }
    socket.stallFirstCommentary.setValue(false)
    await answering.value
    try await Task.sleep(for: .milliseconds(100))
    #expect(Self.commentary(socket).count == (lateSendFails ? 0 : 1), "Only the chunk already under way")
    #expect(socket.commentaryEntered.value == 1, "No further chunk was even tried")
    #expect(await harness.coordinator.pendingAppendCount == 0, "Nothing queued after the call ended")
  }

  /// A replacement session attaches while an answer's first chunk is stuck
  /// in the old session's send. Whether that send then goes through or
  /// fails, the rest goes to the new session at once, as an earlier
  /// request's result: every part once, nothing left waiting.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func anAnswerCutOffByAReplacementFinishesOnTheNewSession(lateSendFails: Bool) async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(200), answerSpeakingHold: .seconds(1))
    let (harness, socket) = (call.harness, call.socket)
    await askedForTheRules(call)
    let output = "[COMPLETE] " + String(repeating: "\(Self.rulesAnswer) ", count: 12)
    let chunks = LiveContentChunker.commentaryChunks(from: output)
    #expect(chunks.count > 1)
    socket.stallFirstCommentary.setValue(true)
    let answering = Task { await harness.coordinator.completeFunction(callID: "del_rules", output: output) }
    await waitUntil { socket.commentaryEntered.value == 1 }
    socket.server.yield(.sessionClosed(reason: .expired, usageSeconds: 10))
    await waitUntil { harness.sockets.value.count == 2 }
    let next = harness.sockets.value[1]
    next.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    try await Task.sleep(for: .milliseconds(200))
    if lateSendFails { socket.failOnCommentaryIndex.setValue(0) }
    socket.stallFirstCommentary.setValue(false)
    await answering.value
    let expected = chunks.joined().filter { !$0.isWhitespace }
    let prefix = LiveCallCoordinator.earlierConnectionLead.trimmingCharacters(in: .whitespaces)
    let delivered: @Sendable () -> String = {
      (Self.commentary(socket) + Self.commentary(next)).map { $0.content.replacingOccurrences(of: prefix, with: "") }
        .joined().filter { !$0.isWhitespace }
    }
    await waitUntil { delivered().count >= expected.count }
    try await Task.sleep(for: .milliseconds(150))
    #expect(delivered() == expected, "Every part once, in order")
    #expect(Self.commentary(socket).count == (lateSendFails ? 0 : 1))
    #expect(Self.commentary(next).allSatisfy { $0.delegationID == nil })
    #expect(Self.commentary(next).first?.content.hasPrefix(prefix) == true)
    #expect(await harness.coordinator.pendingAppendCount == 0, "Nothing stranded")
    await harness.coordinator.end()
  }

  /// An answer held behind the voice agent's speech is flushed, and its
  /// first chunk fails after a replacement session attached: the whole
  /// answer goes to the new session, once, in order.
  @Test(.timeLimit(.minutes(1)))
  func aHeldAnswerWhoseFirstChunkFailsGoesWholeToTheNewSession() async throws {
    let call = try await VoiceClockedCall.idle(resultMaxHold: .milliseconds(300), answerSpeakingHold: .seconds(1))
    let (harness, socket) = (call.harness, call.socket)
    await askedForTheRules(call)
    await call.agentSpeaks(from: 1_000)
    await call.advance(50)
    let output = "[COMPLETE] " + String(repeating: "\(Self.rulesAnswer) ", count: 12)
    let chunks = LiveContentChunker.commentaryChunks(from: output)
    #expect(chunks.count > 1, "Two chunks are enough to put the end before the beginning")
    socket.stallFirstCommentary.setValue(true)
    await harness.coordinator.completeFunction(callID: "del_rules", output: output)
    #expect(socket.commentaryEntered.value == 0, "Held behind the speech")
    await call.playbackDrains()
    await call.advance(150)
    await waitUntil { socket.commentaryEntered.value == 1 }
    socket.server.yield(.sessionClosed(reason: .expired, usageSeconds: 10))
    await waitUntil { harness.sockets.value.count == 2 }
    let next = harness.sockets.value[1]
    next.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    try await Task.sleep(for: .milliseconds(200))
    socket.failOnCommentaryIndex.setValue(0)
    socket.stallFirstCommentary.setValue(false)
    let expected = chunks.joined().filter { !$0.isWhitespace }
    let delivered: @Sendable () -> String = { Self.commentary(next).map(\.content).joined().filter { !$0.isWhitespace } }
    await waitUntil { delivered().count >= expected.count }
    try await Task.sleep(for: .milliseconds(150))
    #expect(Self.commentary(socket).isEmpty)
    #expect(delivered() == expected, "The beginning first, every part once")
    #expect(Self.commentary(next).allSatisfy { $0.delegationID == nil })
    #expect(await harness.coordinator.pendingAppendCount == 0)
    await harness.coordinator.end()
  }

  static let rulesAnswer = "One player is the giant desk spider, and up to four others are roly-poly pillbugs. The pillbugs win by stealing four of the five golden crumbs and bringing them back to their matchbox nest."

  nonisolated static var speechPCM: Data {
    var pcm = Data()
    for _ in 0..<240 { withUnsafeBytes(of: Int16(8_000).littleEndian) { pcm.append(contentsOf: $0) } }
    return pcm
  }

  @Test func answerDelayWaitsOnlyForSpeechAndCapsTheVoiceAgentOnceTheUserPresses() {
    let t0 = ContinuousClock.Instant.now
    let ms = { (value: Int) in t0.advanced(by: .milliseconds(value)) }
    var gate = VoiceCallTiming.live.quietGate
    gate.noteUserSpoke(at: t0)
    // Everything waits out the user's 2 s quiet gap, past the reply window.
    #expect(gate.delay(at: ms(500)) == .milliseconds(1_500))
    // The answer is that reply: the user's quiet gap only.
    #expect(gate.answerDelay(at: ms(200), readyAt: t0, pressed: false, pressedHold: .seconds(2)) == .milliseconds(1_800))
    #expect(gate.answerDelay(at: ms(2_000), readyAt: t0, pressed: false, pressedHold: .seconds(2)) == nil)

    // The voice agent talks from 1 s: held, unless the user asked again,
    // then for at most `pressedHold` of that talk (not of the wait before it).
    gate.noteAssistantSpeaking(true, at: ms(1_000))
    #expect(gate.answerDelay(at: ms(5_000), readyAt: t0, pressed: false, pressedHold: .seconds(2)) == .milliseconds(900))
    #expect(gate.answerDelay(at: ms(1_500), readyAt: t0, pressed: true, pressedHold: .seconds(2)) == .milliseconds(900))
    gate.noteAssistantSpeaking(true, at: ms(2_000))
    #expect(gate.answerDelay(at: ms(2_500), readyAt: t0, pressed: true, pressedHold: .seconds(2)) == .milliseconds(500), "One run of speech, from 1 s")
    #expect(gate.answerDelay(at: ms(3_000), readyAt: t0, pressed: true, pressedHold: .seconds(2)) == nil)
    // The user's own words still hold it.
    gate.noteUserSpoke(at: ms(3_000))
    #expect(gate.answerDelay(at: ms(3_100), readyAt: t0, pressed: true, pressedHold: .seconds(2)) == .milliseconds(1_900))

    // A tag isn't the user asking again; GPT-Live rarely closes one.
    #expect(!LiveCallCoordinator.hasWords("[gasp"))
    #expect(!LiveCallCoordinator.hasWords("[laughs] "))
    #expect(LiveCallCoordinator.hasWords("[gasp Okay, that's weird"))
    #expect(LiveCallCoordinator.hasWords("] Okay, and what are the rules"))
  }

  @Test func recognizesSpokenClaimsOfActing() {
    for claim in ["Opening.", "Checking.", "I'm checking right now.", "Let me look into that.", "Got it, switching you now.",
                  "On it.", "I'll take a look.", "Sure, opening OPENCODE IOS.", "Ooh, let's take a look.",
                  "Let's check the upload test.", "Digging into it."] {
      #expect(VoiceActionClaim.isClaim(claim), "\(claim)")
    }
    // Natural reactions the prompt now invites, and suggestions, aren't claims.
    for reply in ["Sure, which one do you want?", "Hey! What's up?", "Let me know if you need anything.", "I'll let you know.",
                  "Looking good.", "Okay.", "Checking the upload test took a while, and it eventually passed with two flaky retries.",
                  "Yeah.", "Yeah, good call.", "Yeah, I heard you.", "Ooh, that's a weird one.", "Let's start with the tests.",
                  "Let's stop there for today.", "Nice, let's see if that works.", "Huh, that's annoying."] {
      #expect(!VoiceActionClaim.isClaim(reply), "\(reply)")
    }
  }

  /// "Open code iOS" answered the voice agent's own question; it said
  /// "Opening." and never delegated.
  @Test func theVoiceIsToldAClaimNeedsADelegationAndAnAnswerIsNoFragment() {
    let live = VoiceInstructions.buildLive(.init(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true))
    #expect(live.contains("Nothing happens unless you delegate. If you say you're doing something, delegate it in that same turn; if you won't delegate, ask or answer instead."))
    #expect(live.contains("the answer completes their earlier request, so delegate that request now"))
    #expect(live.contains("A short answer to your own question, or a short report about earlier work, is not a fragment"))
  }

  @Test(.timeLimit(.minutes(1)))
  func accumulatesTranscriptDeltasFlushesOnBargeInAndForwardsDelegationUpdates() async throws {
    let harness = Harness()
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!

    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // User transcript deltas grow a single utterance until delegation.
    socket.server.yield(.inputTranscriptDelta(delta: "Can you", startMilliseconds: 100, endMilliseconds: 300))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Can you", final: true))
    socket.server.yield(.inputTranscriptDelta(delta: " check the upload test?", startMilliseconds: 300, endMilliseconds: 700))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Can you check the upload test?", final: true))

    // Client delegation carries only the delegation ID; task text comes from the accumulated transcript.
    socket.server.yield(.delegationCreated(id: "item_del_1", target: "client", offsetMilliseconds: 700))
    #expect(try await iterator.next() == .functionCall(callID: "item_del_1", name: "delegate", arguments: .object([:])))

    // Completion uses session.commentary.append with the delegation ID.
    await harness.coordinator.completeFunction(callID: "item_del_1", output: "[COMPLETE] The upload test passed.")

    #expect(socket.commands.value.contains { command in
      if case let .appendCommentary(_, delegationID, content) = command {
        return delegationID == "item_del_1" && content == "The upload test passed."
      }
      return false
    })

    // Overlapping full-duplex speech: user audio and transcript deltas stream
    // while the server keeps sending assistant audio and transcript deltas.
    // The client must not flush playback during overlap; it stops only when
    // the server signals it stopped or cut off.
    var speechPCM = Data()
    for _ in 0..<240 {
      withUnsafeBytes(of: Int16(8_000).littleEndian) { speechPCM.append(contentsOf: $0) }
    }
    VoiceAudioLevels.shared.updateUser(pcm16: speechPCM)
    harness.capture.yield(speechPCM)

    socket.server.yield(.outputTranscriptDelta(delta: "Spinach, carrot", startMilliseconds: 900, endMilliseconds: 1_100))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Spinach, carrot"))
    socket.server.yield(.outputAudio(pcm: speechPCM, startMilliseconds: 900, endMilliseconds: 1_000))
    await waitUntil { harness.enqueues.value == 1 }

    // User speaks simultaneously while the assistant continues speaking.
    socket.server.yield(.inputTranscriptDelta(delta: "Start now even though I am talking", startMilliseconds: 1_000, endMilliseconds: 1_400))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "Start now even though I am talking", final: true))
    socket.server.yield(.outputTranscriptDelta(delta: ", tomato, broccoli", startMilliseconds: 1_100, endMilliseconds: 1_500))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: ", tomato, broccoli"))
    socket.server.yield(.outputAudio(pcm: speechPCM, startMilliseconds: 1_100, endMilliseconds: 1_200))
    await waitUntil { harness.enqueues.value == 2 }

    // The shared meters aren't checked here: other suites' harnesses reset
    // them in parallel, which made this test flaky. Not flushing is the guarantee.
    #expect(harness.flushes.value == 0, "Never flush assistant playback just because the user is speaking")

    // Server signals a speech cut-off: now the utterance settles where the server stopped and playback flushes.
    socket.server.yield(.error(LiveServerError(
      message: "Assistant output audio cut off.",
      code: "output_audio_cut_off",
      type: "moderation_error"
    )))
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Spinach, carrot, tomato, broccoli"))
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    #expect(harness.flushes.value == 1)
    #expect(VoiceAudioLevels.shared.snapshot().assistant == 0)

    // Mute and unmute send GPT-Live's input audio control commands.
    await harness.coordinator.setMuted(true)
    await harness.coordinator.setMuted(false)
    #expect(socket.commands.value.contains { if case .mute = $0 { true } else { false } })
    #expect(socket.commands.value.contains { if case .unmute = $0 { true } else { false } })

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func rotationAndExpirySeedReplacementWithSessionInputAndDeliverOrphanCommentary() async throws {
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 0.05,
      forceRotateAfter: 30,
      retryDelays: [0.01, 0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(20),
      liveAcknowledgementWait: .zero
    ))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.inputTranscriptDelta(delta: "Why is the upload test flaky?", startMilliseconds: 100, endMilliseconds: 500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Why is the upload test flaky?", final: true))
    first.server.yield(.delegationCreated(id: "item_del_1", target: "client", offsetMilliseconds: 500))
    #expect(try await iterator.next() == .functionCall(callID: "item_del_1", name: "delegate", arguments: .object([:])))

    // Standby opens seeded with `session.input` containing the developer note and user turn.
    let second = await opened.next()!
    #expect(second.config.input.contains(where: { $0.role == .developer && $0.text.contains("One request you delegated is still running") }))
    #expect(second.config.input.contains(LiveInputMessage(role: .user, text: "Why is the upload test flaky?")))

    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    try await Task.sleep(for: .milliseconds(30))
    #expect(!first.closed.value, "Voluntary standby rotation waits while a delegation is open")

    first.server.yield(.sessionClosed(reason: .expired, usageSeconds: 7_200))
    await waitUntil { first.closed.value }
    #expect(harness.voiceEvents == ["voice_session_expired", "voice_standby_promoted"])

    // Result for `item_del_1` (created on `first`) arrives after the promotion: sent unbound (`delegation_id: null`).
    await harness.coordinator.completeFunction(callID: "item_del_1", output: "[COMPLETE] It races the progress callback.")
    #expect(second.commands.value.contains { command in
      if case let .appendCommentary(_, delegationID, content) = command {
        return delegationID == nil && content.contains("It races the progress callback.")
      }
      return false
    })

    // With no delegations open, the next standby rotates voluntarily at a turn boundary.
    let third = await opened.next()!
    third.server.yield(.sessionStarted(id: "live_3", expiresAt: nil))
    await waitUntil { second.closed.value }
    #expect(harness.voiceEvents == ["voice_session_expired", "voice_standby_promoted", "voice_rotation_swapped"])

    await harness.coordinator.end()
  }

  nonisolated private static func appends(_ socket: FakeLiveSocket) -> [(kind: String, content: String)] {
    socket.commands.value.compactMap { command in
      switch command {
      case let .appendInstructions(_, _, content): ("instructions", content)
      case let .appendThinking(_, _, content): ("thinking", content)
      case let .appendCommentary(_, _, content): ("commentary", content)
      default: nil
      }
    }
  }

  private static let catchUpLead = "Transcript of what was said while the call switched connections, for context. User lines are the user's own words spoken to you, not a note or a result:"

  /// Replays Kit's call (Oct 19): after a network switch, "Um... Could pick a
  /// gymnasium Thanks", said over the HOME result, came back from the voice
  /// agent as "an unrelated note here about picking a gym". His words reach
  /// the model only as his own: live audio, `user` turns in a seed, or a
  /// catch-up transcript that says so; never inside a result or a note.
  @Test(.timeLimit(.minutes(1)))
  func replayedGymCallKeepsTheUsersWordsTheirOwnAcrossReconnects() async throws {
    let harness = Harness()
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    let request = "You cuts my wife, letting her know that I'm going to the gym and just, uh, make sure you use, I think we have a tool that lets you get notified if there's a response. You can tell me"
    first.server.yield(.inputTranscriptDelta(delta: request, startMilliseconds: 99_000, endMilliseconds: 108_000))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: request, final: true))
    first.server.yield(.delegationCreated(id: "item_home", target: "client", offsetMilliseconds: 108_000))
    #expect(try await iterator.next() == .functionCall(callID: "item_home", name: "delegate", arguments: .object([:])))
    let acknowledgement = "Yeah, okay. I can have that ready for you, just a second."
    first.server.yield(.outputTranscriptDelta(delta: acknowledgement, startMilliseconds: 108_200, endMilliseconds: 114_000))
    while let event = try await iterator.next(), event != .assistantDone(itemID: "live-a-1", text: acknowledgement) {}

    // t≈116.8 s: the phone moved to cellular.
    first.server.finish(throwing: URLError(.networkConnectionLost))
    while let event = try await iterator.next(), event != .reconnecting {}
    let second = await opened.next()!
    #expect(second.config.input.contains(LiveInputMessage(role: .user, text: request)))
    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    while let event = try await iterator.next(), event != .reconnected {}

    // t≈120.8 s: the delegator's answer, now a result from the retired session.
    let answer = "Started that in HOME, including checking for reply notifications. The text hasn’t been confirmed sent yet."
    await harness.coordinator.completeFunction(callID: "item_home", output: "[COMPLETE] \(answer)")
    await waitUntil { Self.commentary(second).contains { $0.content.contains(answer) } }
    #expect(Self.commentary(second).map(\.content) == [LiveCallCoordinator.earlierConnectionLead + answer])

    // t≈121–125 s: the user talks over the reply.
    let overlap = "Um... Could pick a gymnasium Thanks"
    second.server.yield(.outputTranscriptDelta(delta: "Yep, I've started that in HOME.", startMilliseconds: 500, endMilliseconds: 3_000))
    second.server.yield(.inputTranscriptDelta(delta: overlap, startMilliseconds: 2_000, endMilliseconds: 4_300))
    while let event = try await iterator.next(), event != .userTranscript(itemID: "live-u-2", text: overlap, final: true) {}

    // Another switch: the next session is seeded with his words as his.
    second.server.finish(throwing: URLError(.networkConnectionLost))
    while let event = try await iterator.next(), event != .reconnecting {}
    let third = await opened.next()!
    let seed = third.config.input
    #expect(seed.contains(LiveInputMessage(role: .user, text: overlap)))
    #expect(!seed.contains { $0.role != .user && $0.text.localizedCaseInsensitiveContains("gymnasium") })
    let header = try #require(seed.first)
    #expect(header.role == .developer)
    #expect(header.text.contains("- \(answer)"), "The real result, without its delivery lead")
    #expect(!header.text.contains("gym"))

    // Words said before the new session confirms reach it as a transcript of his words.
    let followUp = "Picking a gym, what do you mean"
    try await Task.sleep(for: .milliseconds(50))
    third.server.yield(.inputTranscriptDelta(delta: followUp, startMilliseconds: 100, endMilliseconds: 1_000))
    while let event = try await iterator.next(), event != .userTranscript(itemID: "live-u-3", text: followUp, final: true) {}
    third.server.yield(.sessionStarted(id: "live_3", expiresAt: nil))
    await waitUntil { Self.appends(third).contains { $0.kind == "thinking" } }
    let catchUp = try #require(Self.appends(third).first { $0.kind == "thinking" })
    #expect(catchUp.content == Self.catchUpLead + "\nUser: \(followUp)")
    #expect(harness.callLogMarkers.value.contains("Sent catch-up transcript to the voice agent on the new session (1 line)"))

    // Nothing the model was given puts his words in a result or a note.
    for socket in [first, second, third] {
      for append in Self.appends(socket) where append.content.localizedCaseInsensitiveContains("gym") {
        #expect(append.kind == "thinking" && append.content.hasPrefix(Self.catchUpLead), "\(append.kind): \(append.content)")
      }
      #expect(!Self.commentary(socket).contains { $0.content.localizedCaseInsensitiveContains("gym") })
    }
    await harness.coordinator.end()
  }

  /// Replays Kit's call (Oct 19) after the gym note: a switch cut "…it'll
  /// lock" off mid-sentence and the next session, seeded with it as its own
  /// turn, finished it and riffed on his son's "Bye, Keanu" ("kids say stuff…
  /// I can say bye to him"). After "I was talking to somebody else… Catch me
  /// up" and another switch, it repeated those lines word for word: its own
  /// replies were all it knew of the call. A cut-off reply is seeded as cut
  /// off, never as a turn to finish, and the seed lists the real results.
  @Test(.timeLimit(.minutes(1)))
  func replayedKeanuCallSeedsRealResultsAndNeverAReplyToFinish() async throws {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01, 0.01, 0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .seconds(1),
      liveAcknowledgementWait: .zero
    )
    timing.liveResultMaxHold = .milliseconds(200)
    let harness = Harness(timing: timing)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // t≈195 s: talking to his son, not to the voice agent.
    let keanu = "[laugh Hey. No, no, right. Cool. Yeah, my son was saying your name left right after you passed. He's like, Goodbye, Keanu"
    first.server.yield(.inputTranscriptDelta(delta: keanu, startMilliseconds: 1_000, endMilliseconds: 8_000))
    first.server.yield(.outputTranscriptDelta(delta: "I didn't actually hear it, but, I'm sure it was.", startMilliseconds: 9_000, endMilliseconds: 11_000))

    // t≈215.6 s: OPENCODE IOS replies to the feedback request.
    let reply = "Got it. There was no note about a gym. The voice agent made that up, and I've got an agent tracing exactly where it came from."
    let notice = VoiceHandoff.earlierRequest(
      "The session “OPENCODE IOS” finished the work you started there. Tell the user only what's new since you last spoke about it; don't repeat the request or anything you already said, and if nothing is new, say nothing. Its reply: \(reply)"
    )
    await harness.coordinator.announce(notice, sessionID: "ses_ios", promptIDs: ["msg_ios"])
    await waitUntil { Self.commentary(first).contains { $0.content == notice } }
    #expect(Self.commentary(first).map(\.content) == [notice])

    // t≈216–227 s: its reply, cut off by the next network switch.
    let cutOff = "Here's the result. There was never a gym note, and I made it up. The session's now tracing exactly where that came from, and it'll lock"
    first.server.yield(.outputTranscriptDelta(delta: cutOff, startMilliseconds: 20_000, endMilliseconds: 31_000))
    while let event = try await iterator.next(), event != .assistantDelta(itemID: "live-a-2", delta: cutOff) {}
    first.server.finish(throwing: URLError(.networkConnectionLost))
    while let event = try await iterator.next(), event != .reconnecting {}

    let second = await opened.next()!
    let firstSeed = second.config.input
    #expect(!firstSeed.contains { $0.role == .assistant && $0.text.contains("it'll lock") }, "Seeded as its own turn, it gets finished")
    #expect(firstSeed.contains(LiveInputMessage(
      role: .developer,
      text: "Your reply here was cut off; the user heard only part of: “\(cutOff)”. Don't finish it or say it again."
    )))
    #expect(firstSeed.contains(LiveInputMessage(role: .assistant, text: "I didn't actually hear it, but, I'm sure it was.")))
    let firstHeader = try #require(firstSeed.first?.text)
    #expect(firstHeader.hasPrefix(LiveCallCoordinator.seedHeader))
    #expect(firstHeader.contains("- “OPENCODE IOS” replied: \(reply)"))
    #expect(!firstHeader.contains(VoiceHandoff.earlierRequestLead.trimmingCharacters(in: .whitespaces)), "Results, not delivery directions")
    #expect(!firstHeader.contains("Keanu"))

    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    while let event = try await iterator.next(), event != .reconnected {}
    // t≈229.6 s: what the old seed got: it finished the sentence and riffed.
    let riff = "that down. Anyway, yeah, kids say stuff and it just lands that way. I can say \"bye\" to him for real right now if he's around."
    second.server.yield(.outputTranscriptDelta(delta: riff, startMilliseconds: 500, endMilliseconds: 11_000))
    while let event = try await iterator.next(), event != .assistantDone(itemID: "live-a-3", text: riff) {}
    // t≈275.5 s: his correction.
    let correction = "Okay, sorry. Um, I was talking to somebody else. That's what the... Keanu stuff was about, um. What were- I messed everything up. So what- what did you do? Catch me up"
    second.server.yield(.inputTranscriptDelta(delta: correction, startMilliseconds: 47_000, endMilliseconds: 54_500))
    while let event = try await iterator.next(), event != .userTranscript(itemID: "live-u-2", text: correction, final: true) {}
    // t≈283.7 s: back to Wi-Fi, right after "Catch me up".
    second.server.finish(throwing: URLError(.networkConnectionLost))
    while let event = try await iterator.next(), event != .reconnecting {}

    let third = await opened.next()!
    let secondSeed = third.config.input
    let header = try #require(secondSeed.first?.text)
    #expect(header.contains("never finish or repeat an earlier reply of yours, and when the user corrected you, the correction stands"))
    #expect(header.contains("They are the only work you can report; a recap lists these and nothing else:\n- “OPENCODE IOS” replied: \(reply)"))
    #expect(secondSeed.last == LiveInputMessage(role: .user, text: correction), "His correction is his own last word")
    #expect(secondSeed.filter { $0.text.contains("it'll lock") }.map(\.role) == [.developer])
    #expect(!secondSeed.contains { $0.role == .developer && $0.text.contains("kids say stuff") })
    #expect(Self.appends(second).isEmpty && Self.appends(third).isEmpty, "Nothing redelivered: the result went out once")
    await harness.coordinator.end()
  }

  @Test func resultRecordKeepsResultsWithoutTheirDeliveryDirections() {
    var record = VoiceResultRecord()
    record.record(LiveCallCoordinator.earlierConnectionLead + "Started that in HOME.")
    record.record("Result of the request you acknowledged with “Opening.”: Opened OPENCODE IOS.")
    record.record(VoiceHandoff.earlierRequest("The session “Blog” finished the work you started there without a text reply. Tell the user briefly that “Blog” finished its steps.", topic: "Draft the launch post"))
    record.record("Sent that to the OPENCODE IOS session.")
    record.record("Sent that to the OPENCODE IOS session.")
    #expect(record.entries == [
      "Started that in HOME.",
      "Opened OPENCODE IOS.",
      "The session “Blog” finished the work you started there without a text reply.",
      "Sent that to the OPENCODE IOS session.",
    ])
    for index in 0..<10 { record.record("Result \(index). " + String(repeating: "x", count: 400)) }
    #expect(record.entries.count == VoiceResultRecord.maxEntries)
    #expect(record.entries.allSatisfy { $0.count <= VoiceResultRecord.entryLimit })
    #expect(record.entries.last?.hasPrefix("Result 9.") == true)
  }

  /// Every engine is told what it hears is the user's, unclear speech gets
  /// "Sorry, I didn't catch that", background speech gets silence, a
  /// correction stands, and a recap is only real results.
  @Test func everyEngineIsToldWhatItHearsIsTheUsersOwnAndNeverANote() {
    let context = VoiceInstructions.Context(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true)
    let section = VoiceInstructions.whatYouHearSection
    for prompt in [VoiceInstructions.buildLive(context), VoiceInstructions.build(context, engine: .realtime), VoiceInstructions.build(context, engine: .grok)] {
      #expect(prompt.contains(section))
    }
    #expect(section.contains("It is never a note, a message, or part of a result: never call it one."))
    #expect(section.contains("Never say you got a note, message, or result that isn't in one, and never guess what one means."))
    #expect(section.contains("say \"Sorry, I didn't catch that.\""))
    #expect(section.contains("get no reply at all: keep listening. No greeting back, no laugh"))
    #expect(section.contains("the correction replaces your earlier take"))
    #expect(section.contains("lists only the requests you delegated and their actual results"))
    #expect(section.contains("No emotional probing"))
    #expect(VoiceDelegator.instructions.contains("Never mention a note, message, or content that isn't in a tool result"))
    #expect(VoiceDelegator.instructions.contains("reply only \"Sorry, I didn't catch that.\""))
  }

  @Test(.timeLimit(.minutes(1)))
  func replacementsThatFailBeforeConfirmingUseUpRetriesAndFirstSessionFailureFailsTheCall() async throws {
    let unconfirmed = Harness()
    let unconfirmedEvents = try await unconfirmed.start()
    var unconfirmedIterator = unconfirmedEvents.makeAsyncIterator()
    var unconfirmedOpened = unconfirmed.opened.makeAsyncIterator()
    let initial = await unconfirmedOpened.next()!
    initial.server.finish(throwing: URLError(.networkConnectionLost))
    var startError: (any Error)?
    do { _ = try await unconfirmedIterator.next() } catch { startError = error }
    #expect((startError as? URLError)?.code == .networkConnectionLost)
    try await Task.sleep(for: .milliseconds(30))
    #expect(unconfirmed.sockets.value.count == 1)
    #expect(unconfirmed.voiceEvents == ["voice_connect_failed"])

    let harness = Harness()
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    // Each replacement connects, then fails before `session.started`.
    for _ in 0..<3 {
      let socket = await opened.next()!
      socket.server.finish(throwing: URLError(.networkConnectionLost))
    }
    var ended: (any Error)?
    do { _ = try await iterator.next() } catch { ended = error }
    #expect((ended as? RealtimeClientError).map { if case .dropped = $0 { true } else { false } } == true)
    #expect(harness.sockets.value.count == 4)
    #expect(harness.voiceEvents == [
      "voice_socket_dropped", "voice_connect_failed", "voice_connect_failed", "voice_connect_failed", "voice_reconnect_exhausted",
    ])
  }

  @Test(.timeLimit(.minutes(1)))
  func aResultFinishingWhileALostSocketClosesIsKeptForTheNextSession() async throws {
    let harness = Harness()
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.delegationCreated(id: "item_del_1", target: "client", offsetMilliseconds: 100))
    #expect(try await iterator.next() == .functionCall(callID: "item_del_1", name: "delegate", arguments: .object([:])))
    first.holdsClose.setValue(true)
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    await waitUntil { first.isHeldClosing }
    await harness.coordinator.completeFunction(callID: "item_del_1", output: "[COMPLETE] Fixed it.")

    let second = await opened.next()!
    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    await waitUntil {
      second.commands.value.contains {
        if case let .appendCommentary(_, delegationID, content) = $0 {
          return delegationID == nil && content.contains("Fixed it.")
        }
        return false
      }
    }

    first.releaseClose()
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func lateTranscriptDeltasAfterDelegationSettleUpdateSameUserCaptionAndAudioInterruptionSuppressesPlayback() async throws {
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .milliseconds(25),
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    ))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!

    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Check why the upload test", startMilliseconds: 0, endMilliseconds: 800))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check why the upload test", final: true))
    socket.server.yield(.delegationCreated(id: "item_del_1", target: "client", offsetMilliseconds: 800))

    // Wait for `liveDelegationSettle` to fire `emitDelegation`.
    #expect(try await iterator.next() == .functionCall(callID: "item_del_1", name: "delegate", arguments: .object([:])))

    // Near-contiguous trailing delta with a 10 ms gap (`start_ms == 810` after `end_ms == 800`,
    // `gap == 10 <= 200`) arrives after the settle window: it must update `live-u-1` in place
    // rather than splitting into `live-u-2`.
    socket.server.yield(.inputTranscriptDelta(delta: " is failing in OpenCodeTests.", startMilliseconds: 810, endMilliseconds: 1_200))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check why the upload test is failing in OpenCodeTests.", final: true))

    // A follow-up spoken 400 ms later (`start_ms == 1600 > 1200 + 200`), even before
    // the assistant speaks, starts a new utterance `live-u-2`.
    socket.server.yield(.inputTranscriptDelta(delta: "Also check the retry test.", startMilliseconds: 1_600, endMilliseconds: 2_000))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "Also check the retry test.", final: true))

    // A 1-byte (`pcm.count == 1`) audio buffer is ignored and never enqueues.
    socket.server.yield(.outputAudio(pcm: Data([1]), startMilliseconds: 2_000, endMilliseconds: 2_010))
    try await Task.sleep(for: .milliseconds(10))
    #expect(harness.enqueues.value == 0)

    // Brief buffer drain mid-sentence does not split one assistant reply into two bubbles.
    socket.server.yield(.outputTranscriptDelta(delta: "Checking", startMilliseconds: 2_100, endMilliseconds: 2_200))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Checking"))
    socket.server.yield(.outputAudio(pcm: Data([1, 2]), startMilliseconds: 2_100, endMilliseconds: 2_200))
    await waitUntil { harness.enqueues.value == 1 }
    harness.audioEvents.yield(.playbackDrained)
    socket.server.yield(.outputTranscriptDelta(delta: " now.", startMilliseconds: 2_200, endMilliseconds: 2_300))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: " now."))

    // Audio interruption settles the live assistant utterance immediately so it isn't stuck open.
    let enqueuesBefore = harness.enqueues.value
    harness.audioEvents.yield(.interrupted)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "Checking now."))
    #expect(try await iterator.next() == .audioInterrupted)
    socket.server.yield(.outputAudio(pcm: Data([1, 2]), startMilliseconds: 2_300, endMilliseconds: 2_400))
    try await Task.sleep(for: .milliseconds(20))
    #expect(harness.enqueues.value == enqueuesBefore)
    harness.audioEvents.yield(.resumed)
    #expect(try await iterator.next() == .audioResumed)

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func delegationWaitsForTheSpokenAcknowledgementToLabelIt() async throws {
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .seconds(5),
      liveAcknowledgementWait: .seconds(5)
    ), clock: VoiceTestClock().clock)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // The agent is still finishing an earlier reply when the user's request is delegated.
    socket.server.yield(.outputTranscriptDelta(delta: "The build is green", startMilliseconds: 0, endMilliseconds: 200))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "The build is green"))
    socket.server.yield(.inputTranscriptDelta(delta: "Check the upload test", startMilliseconds: 300, endMilliseconds: 900))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check the upload test", final: true))
    socket.server.yield(.delegationCreated(id: "del_1", target: "client", offsetMilliseconds: 900))

    // That earlier reply finishing is not the acknowledgement: it started before the delegation.
    socket.server.yield(.outputTranscriptDelta(delta: ".", startMilliseconds: 200, endMilliseconds: 300))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "."))
    harness.audioEvents.yield(.interrupted)
    #expect(try await iterator.next() == .assistantDone(itemID: "live-a-1", text: "The build is green."))
    #expect(try await iterator.next() == .audioInterrupted)
    harness.audioEvents.yield(.resumed)
    #expect(try await iterator.next() == .audioResumed)

    // The acknowledgement labels the delegation once its sentence ends.
    socket.server.yield(.outputTranscriptDelta(delta: " Checking the", startMilliseconds: 1_100, endMilliseconds: 1_300))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: " Checking the"))
    socket.server.yield(.outputTranscriptDelta(delta: " upload test.", startMilliseconds: 1_300, endMilliseconds: 1_500))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-2", delta: " upload test."))
    #expect(try await iterator.next() == .functionCall(
      callID: "del_1",
      name: "delegate",
      arguments: .object(["text": .string("Checking the upload test.")])
    ))
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func delegationGoesWithoutALabelWhenTheAcknowledgementIsLate() async throws {
    let time = VoiceTestClock()
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .seconds(5),
      liveAcknowledgementWait: .milliseconds(50)
    ), clock: time.clock)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Check the upload test", startMilliseconds: 0, endMilliseconds: 600))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check the upload test", final: true))
    socket.server.yield(.delegationCreated(id: "del_1", target: "client", offsetMilliseconds: 600))
    // Started, but its sentence doesn't end within the wait.
    socket.server.yield(.outputTranscriptDelta(delta: "Checking the", startMilliseconds: 800, endMilliseconds: 1_000))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Checking the"))
    await time.advance(by: .milliseconds(49))
    #expect(await harness.coordinator.acknowledgements["del_1"] != nil, "Still waiting for the sentence to end")
    await time.advance(by: .milliseconds(1))
    #expect(try await iterator.next() == .functionCall(callID: "del_1", name: "delegate", arguments: .object([:])))
    // Finishing later labels nothing again.
    socket.server.yield(.outputTranscriptDelta(delta: " upload test.", startMilliseconds: 1_000, endMilliseconds: 1_200))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: " upload test."))
    await harness.coordinator.end()
  }

  /// A move to another session while a delegation waits for its
  /// acknowledgement keeps it: the conversation is the call's, so the
  /// request goes out labelled as usual and nobody hears it wasn't sent.
  @Test(.timeLimit(.minutes(1)))
  func movingSessionsMidWaitKeepsTheDelegation() async throws {
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .seconds(5),
      liveAcknowledgementWait: .seconds(5)
    ), clock: VoiceTestClock().clock)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Check the upload test", startMilliseconds: 0, endMilliseconds: 600))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check the upload test", final: true))
    socket.server.yield(.delegationCreated(id: "del_a", target: "client", offsetMilliseconds: 600))
    while await harness.coordinator.acknowledgements["del_a"] == nil { await Task.yield() }

    await harness.coordinator.updateInstructions(full: "Attached to B.", delta: "\(VoiceInstructions.retargetPrefix) You are attached to B.")
    socket.server.yield(.outputTranscriptDelta(delta: "Checking the upload test.", startMilliseconds: 800, endMilliseconds: 1_000))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Checking the upload test."))
    #expect(try await iterator.next() == .functionCall(
      callID: "del_a",
      name: "delegate",
      arguments: .object(["text": .string("Checking the upload test.")])
    ))
    #expect(!socket.commands.value.contains {
      if case let .appendThinking(_, _, content) = $0 { return content.contains("wasn't sent") }
      return false
    })
    await harness.coordinator.end()
  }

  /// Delegations go out in the order they were made, each before any words
  /// that came after it: a waiting one goes unlabelled when the next
  /// delegation settles or the user starts a new turn, so the call captures
  /// only its own words.
  @Test(.timeLimit(.minutes(1)))
  func backToBackDelegationsKeepTheirOrderAndTheirOwnWords() async throws {
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .seconds(5),
      liveAcknowledgementWait: .seconds(5)
    ), clock: VoiceTestClock().clock)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // Two delegations in quick succession.
    socket.server.yield(.inputTranscriptDelta(delta: "Run the tests", startMilliseconds: 0, endMilliseconds: 500))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Run the tests", final: true))
    socket.server.yield(.delegationCreated(id: "del_1", target: "client", offsetMilliseconds: 500))
    socket.server.yield(.delegationCreated(id: "del_2", target: "client", offsetMilliseconds: 520))
    #expect(try await iterator.next() == .functionCall(callID: "del_1", name: "delegate", arguments: .object([:])))

    // A new turn while del_2 waits: del_2 goes before its words.
    socket.server.yield(.inputTranscriptDelta(delta: "And the lint", startMilliseconds: 1_500, endMilliseconds: 2_000))
    #expect(try await iterator.next() == .functionCall(callID: "del_2", name: "delegate", arguments: .object([:])))
    // On a test clock nobody advances: neither waited out the acknowledgement.
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-2", text: "And the lint", final: true))

    // The next one still gets its acknowledgement.
    socket.server.yield(.delegationCreated(id: "del_3", target: "client", offsetMilliseconds: 2_000))
    socket.server.yield(.outputTranscriptDelta(delta: "Running the lint.", startMilliseconds: 2_200, endMilliseconds: 2_400))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Running the lint."))
    #expect(try await iterator.next() == .functionCall(
      callID: "del_3",
      name: "delegate",
      arguments: .object(["text": .string("Running the lint.")])
    ))
    await harness.coordinator.end()
  }

  /// Abandoning a delegation that's still waiting for its acknowledgement
  /// drops it too.
  @Test(.timeLimit(.minutes(1)))
  func abandoningADelegationMidWaitDropsIt() async throws {
    let time = VoiceTestClock()
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .seconds(5),
      liveAcknowledgementWait: .milliseconds(80)
    ), clock: time.clock)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    socket.server.yield(.inputTranscriptDelta(delta: "Check the upload test", startMilliseconds: 0, endMilliseconds: 600))
    #expect(try await iterator.next() == .userTranscript(itemID: "live-u-1", text: "Check the upload test", final: true))
    socket.server.yield(.delegationCreated(id: "del_a", target: "client", offsetMilliseconds: 600))
    while await harness.coordinator.acknowledgements["del_a"] == nil { await Task.yield() }
    await harness.coordinator.closeDelegation(callID: "del_a", reason: .superseded)
    await time.advance(by: .milliseconds(150))
    // Past its deadline: had it survived, it would come before this.
    socket.server.yield(.outputTranscriptDelta(delta: "Okay.", startMilliseconds: 2_000, endMilliseconds: 2_200))
    #expect(try await iterator.next() == .assistantDelta(itemID: "live-a-1", delta: "Okay."))
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func finishStopsAudioBeforeSocketCloseAndMultiChunkFallbackAndStandbyGuardsWork() async throws {
    let harness = Harness(timing: VoiceCallTiming(
      rotateAfter: 0.04,
      forceRotateAfter: 30,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(20),
      liveAcknowledgementWait: .zero
    ))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // Standby opens; before it confirms, `updateInstructions(full:delta:)` updates `config.instructions`
    // to the full prompt while sending only the concise delta, then `sessionClosed` discards the standby.
    let deadStandby = await opened.next()!
    await harness.coordinator.updateInstructions(
      full: "Full replacement instructions for future session.start.",
      delta: "Session changed. Short delta."
    )
    #expect(first.commands.value.contains {
      if case let .appendInstructions(_, delegationID, content) = $0 {
        return delegationID == nil && content == "Session changed. Short delta."
      }
      return false
    })
    deadStandby.server.yield(.sessionClosed(reason: .expired, usageSeconds: 10))
    await waitUntil { deadStandby.closed.value }
    #expect(deadStandby.closed.value, "A standby that closes before promotion is discarded immediately")

    // Multi-chunk commentary where chunk 1 succeeds and chunk 2 throws:
    // only chunk 2 is queued in `undelivered` for the replacement session.
    first.server.yield(.delegationCreated(id: "del_multi", target: "client", offsetMilliseconds: 100))
    #expect(try await iterator.next() == .functionCall(callID: "del_multi", name: "delegate", arguments: .object([:])))
    first.failOnCommentaryIndex.setValue(1)
    let chunk1 = String(repeating: "First chunk words. ", count: 72)
    let chunk2 = "Second chunk distinct conclusion."
    await harness.coordinator.completeFunction(callID: "del_multi", output: "[COMPLETE] \(chunk1)\n\n\(chunk2)")
    let commentaryMarks = { harness.callLogMarkers.value.filter { $0.hasPrefix("Sent commentary") } }
    #expect(commentaryMarks().count == 1, "Only the chunk the socket took is marked sent")

    // Trigger reconnect and verify `second` gets the FULL instructions in `session.start`
    // and only chunk 2 (not chunk 1's tail) in `session.commentary.append`.
    first.holdsClose.setValue(true)
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)
    let second = await opened.next()!
    #expect(second.config.instructions == "Full replacement instructions for future session.start.")
    second.server.yield(.sessionStarted(id: "live_2", expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    await waitUntil {
      second.commands.value.contains {
        if case let .appendCommentary(_, delegationID, content) = $0 {
          return delegationID == nil && content.contains(chunk2)
        }
        return false
      }
    }
    let secondCommentary = second.commands.value.compactMap { command -> String? in
      if case let .appendCommentary(_, _, content) = command { return content }
      return nil
    }
    #expect(secondCommentary.count == 1)
    #expect(secondCommentary.first?.contains(chunk2) == true)
    #expect(secondCommentary.first?.contains("First chunk words.") == false, "Chunk 1 already succeeded and must not be re-sent")
    let drainMark = "Sent 1 undelivered append to the voice agent on the new session"
    await waitUntil { harness.callLogMarkers.value.contains(drainMark) }
    #expect(harness.callLogMarkers.value.contains(drainMark))
    first.releaseClose()

    // `end()` stops audio and finishes the event stream even while `second.close()` is held open.
    second.holdsClose.setValue(true)
    let endTask = Task { await harness.coordinator.end() }
    await waitUntil { harness.audioStopped.value == 1 }
    #expect(harness.audioStopped.value == 1, "Microphone and speaker stop before socket close completes")
    #expect(try await iterator.next() == nil, "Event stream finishes before socket close completes")
    second.releaseClose()
    await endTask.value
  }
}
