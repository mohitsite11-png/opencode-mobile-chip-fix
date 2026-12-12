import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A call that outlives its Realtime session: rotation before the time limit,
/// reconnects after a drop, and results for tool calls that belonged to a
/// retired session.
struct VoiceResumeTests {
  /// One fake Realtime socket per `connect`.
  nonisolated final class FakeSocket: Sendable {
    let events: AsyncThrowingStream<RealtimeServerEvent, any Error>
    let server: AsyncThrowingStream<RealtimeServerEvent, any Error>.Continuation
    let commands = LockIsolated<[RealtimeCommand]>([])
    let closed = LockIsolated(false)
    /// Keeps `close()` suspended until `releaseClose()`, ignoring cancellation.
    let holdsClose = LockIsolated(false)
    let closeWaiter = LockIsolated<CheckedContinuation<Void, Never>?>(nil)

    init() {
      (events, server) = AsyncThrowingStream<RealtimeServerEvent, any Error>.makeStream()
    }

    var systemMessages: [String] {
      commands.value.compactMap { if case let .systemMessage(text) = $0 { text } else { nil } }
    }

    var responseCreates: Int { commands.value.filter { $0 == .responseCreate }.count }
    var functionOutputs: Int { commands.value.filter { if case .functionOutput = $0 { true } else { false } }.count }
    var isHeldClosing: Bool { closeWaiter.value != nil }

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
    let sockets = LockIsolated<[FakeSocket]>([])
    /// Connects after the first that should fail.
    let failingConnects = LockIsolated(0)
    let opened: AsyncStream<FakeSocket>
    private let openedContinuation: AsyncStream<FakeSocket>.Continuation
    let audioEvents: AsyncStream<VoiceAudioEvent>
    let audio: AsyncStream<VoiceAudioEvent>.Continuation
    let captured: AsyncStream<Data>
    let microphone: AsyncStream<Data>.Continuation
    let connectedNotifications = LockIsolated(0)
    let coordinator: VoiceCallCoordinator
    let diagnostics = DiagnosticsRecorder(enabled: true, defaults: nil)

    init(timing: VoiceCallTiming) {
      (opened, openedContinuation) = AsyncStream<FakeSocket>.makeStream()
      (audioEvents, audio) = AsyncStream<VoiceAudioEvent>.makeStream()
      (captured, microphone) = AsyncStream<Data>.makeStream()
      coordinator = VoiceCallCoordinator(timing: timing, diagnostics: diagnostics)
    }

    var voiceEvents: [String] {
      diagnostics.snapshot().map(\.name).filter { $0.hasPrefix("voice_") }
    }

    func start() async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
      let realtime = RealtimeClient(connect: { [self] _, _ in
        if !sockets.value.isEmpty, failingConnects.value > 0 {
          failingConnects.withValue { $0 -= 1 }
          throw URLError(.notConnectedToInternet)
        }
        let socket = FakeSocket()
        sockets.withValue { $0.append(socket) }
        openedContinuation.yield(socket)
        return RealtimeConnection(
          events: socket.events,
          send: { command in socket.commands.withValue { $0.append(command) } },
          close: { await socket.close() }
        )
      })
      let audioEvents = audioEvents, captured = captured, connectedNotifications = connectedNotifications
      let audio = VoiceAudioClient(start: {
        VoiceAudioSession(
          capture: captured,
          events: audioEvents,
          enqueue: { _, _ in },
          flush: { 0 },
          setMuted: { _ in },
          noteConnected: { connectedNotifications.withValue { $0 += 1 } },
          stop: {}
        )
      })
      return try await coordinator.start(
        apiKey: "test",
        config: RealtimeSessionConfig(instructions: "", tools: []),
        realtime: realtime,
        audio: audio
      )
    }
  }

  /// Realtime often delegates before it has transcribed the turn: the call
  /// waits for the user's words so the request carries them.
  @Test(.timeLimit(.minutes(1)))
  func aDelegationWaitsForTheTurnsTranscript() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [], realtimeTranscriptWait: .seconds(5)))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    let delegate = VoiceCallEvent.functionCall(callID: "call_1", name: "delegate", arguments: .object(["text": .string("Check the upload test")]))
    first.server.yield(.speechStarted)
    first.server.yield(.speechStopped)
    first.server.yield(.functionCall(callID: "call_1", name: "delegate", arguments: .object(["text": .string("Check the upload test")])))
    first.server.yield(.inputTranscript(itemID: "u1", text: "can you check the upload test", final: true))
    #expect(try await iterator.next() == .userSpeechStarted)
    #expect(try await iterator.next() == .userTranscript(itemID: "u1", text: "can you check the upload test", final: true))
    #expect(try await iterator.next() == delegate)
    await harness.coordinator.end()
  }

  /// Moving the call while a delegation waits for its words keeps it: the
  /// words arrive, then the delegation carries them, as if nothing moved.
  @Test(.timeLimit(.minutes(1)))
  func movingSessionsKeepsADelegationWaitingForItsTranscript() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [], realtimeTranscriptWait: .seconds(5)))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    first.server.yield(.speechStarted)
    first.server.yield(.speechStopped)
    first.server.yield(.functionCall(callID: "call_a", name: "delegate", arguments: .object(["text": .string("Check the upload test")])))
    #expect(try await iterator.next() == .userSpeechStarted)
    try await Task.sleep(for: .milliseconds(20))
    await harness.coordinator.retarget()
    first.server.yield(.inputTranscript(itemID: "u1", text: "can you check the upload test", final: true))
    #expect(try await iterator.next() == .userTranscript(itemID: "u1", text: "can you check the upload test", final: true))
    #expect(try await iterator.next() == .functionCall(callID: "call_a", name: "delegate", arguments: .object(["text": .string("Check the upload test")])))
    #expect(!first.commands.value.contains(.responseCancel), "A move never cancels a reply")
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func aDelegationStopsWaitingForATranscriptThatNeverComes() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [], realtimeTranscriptWait: .milliseconds(50)))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!
    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    first.server.yield(.speechStarted)
    first.server.yield(.speechStopped)
    first.server.yield(.functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    #expect(try await iterator.next() == .userSpeechStarted)
    #expect(try await iterator.next() == .functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    // Nothing is owed any more: the next delegation goes at once.
    first.server.yield(.functionCall(callID: "call_2", name: "delegate", arguments: .object([:])))
    #expect(try await iterator.next() == .functionCall(callID: "call_2", name: "delegate", arguments: .object([:])))
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func rotationSeedsAReplacementAndSwapsAtATurnBoundary() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 0.05, forceRotateAfter: 30, retryDelays: []))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.inputTranscript(itemID: "u1", text: "Why is the upload test flaky?", final: true))
    #expect(try await iterator.next() == .userTranscript(itemID: "u1", text: "Why is the upload test flaky?", final: true))
    first.server.yield(.responseCreated(id: "r1"))

    // The replacement opens mid-response, seeded with the call so far.
    let second = await opened.next()!
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { !second.systemMessages.isEmpty }
    #expect(second.systemMessages.first?.contains("User: Why is the upload test flaky?") == true)
    second.server.yield(.sessionCreated(expiresAt: nil))
    try await Task.sleep(for: .milliseconds(30))
    #expect(!first.closed.value, "No swap while the model is still answering")

    first.server.yield(.outputTranscriptDone(itemID: "a1", text: "It races the progress callback."))
    #expect(try await iterator.next() == .assistantDone(itemID: "a1", text: "It races the progress callback."))
    first.server.yield(.responseDone(id: "r1"))
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { first.closed.value }
    #expect(first.closed.value)
    // What was said after seeding reaches the replacement before anything else happens.
    #expect(second.systemMessages.last?.contains("You: It races the progress callback.") == true)
    #expect(harness.voiceEvents == ["voice_rotation_swapped"])
    #expect(harness.connectedNotifications.value == 1, "Rotation must not replay the connect chord")

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func aDroppedSocketReconnectsAndDeliversTheLateResultAsContext() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01, 0.01]))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    for n in 0..<10 {
      harness.microphone.yield(Data([UInt8(n), 0]))
    }
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) {
      first.commands.value.filter { if case .appendAudio = $0 { true } else { false } }.count == 10
    }
    #expect(first.commands.value.filter { if case .appendAudio = $0 { true } else { false } }.count == 10)
    first.server.yield(.functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    #expect(try await iterator.next() == .functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))

    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)
    let second = await opened.next()!
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { !second.systemMessages.isEmpty }
    #expect(second.systemMessages.first?.contains("One request you delegated is still running") == true)
    second.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    #expect(harness.connectedNotifications.value == 1, "Mid-call reconnect must not replay the connect chord")

    // call_1 doesn't exist on the new session: the result goes in as context.
    await harness.coordinator.completeFunction(callID: "call_1", output: "[COMPLETE] Fixed it.")
    #expect(second.systemMessages.last?.hasPrefix("Result of an earlier request") == true)
    #expect(second.systemMessages.last?.contains("[COMPLETE] Fixed it.") == true)
    #expect(second.commands.value.last == .responseCreate)
    #expect(!second.commands.value.contains { if case .functionOutput = $0 { true } else { false } })

    #expect(harness.voiceEvents == ["voice_socket_dropped", "voice_socket_reconnected"])
    let dropped = try #require(harness.diagnostics.snapshot().first { $0.name == "voice_socket_dropped" })
    #expect(dropped.kind == .stream)
    #expect(dropped.errorCategory == .offline)
    #expect(dropped.reason == "domain=\(NSURLErrorDomain) code=-1005 closeCode=0")

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func theTimeLimitMovesTheCallInsteadOfEndingIt() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01]))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.error(RealtimeServerError(
      message: "Your session hit the maximum duration of 60 minutes.",
      code: "session_expired",
      type: "invalid_request_error"
    )))
    #expect(try await iterator.next() == .reconnecting)
    let second = await opened.next()!
    second.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    #expect(first.closed.value)
    #expect(harness.voiceEvents == ["voice_session_expired", "voice_socket_reconnected"])

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func whenEveryRetryFailsTheCallEndsAsDropped() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01, 0.01]))
    harness.failingConnects.setValue(3)
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)
    var ended: (any Error)?
    do { _ = try await iterator.next() } catch { ended = error }
    #expect((ended as? RealtimeClientError).map { if case .dropped = $0 { true } else { false } } == true)
    #expect(harness.voiceEvents == [
      "voice_socket_dropped", "voice_connect_failed", "voice_connect_failed", "voice_connect_failed", "voice_reconnect_exhausted",
    ])
  }

  @Test(.timeLimit(.minutes(1)))
  func replacementsThatFailBeforeConfirmingUseUpTheRetries() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01, 0.01]))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)
    // Each replacement connects, then fails before `session.created`.
    for _ in 0..<3 {
      let socket = await opened.next()!
      await eventually(timeout: .seconds(2), step: .milliseconds(5)) { !socket.systemMessages.isEmpty }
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
  func aCallWhoseFirstSessionNeverConfirmsFails() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01, 0.01]))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.finish(throwing: URLError(.networkConnectionLost))
    var ended: (any Error)?
    do { _ = try await iterator.next() } catch { ended = error }
    #expect((ended as? URLError)?.code == .networkConnectionLost)
    try await Task.sleep(for: .milliseconds(50))
    #expect(harness.sockets.value.count == 1, "No reconnect for a call that never started")
    #expect(harness.voiceEvents == ["voice_connect_failed"])
  }

  @Test(.timeLimit(.minutes(1)))
  func aTurnTranscribedAfterItsReplyStartedIsNotAnsweredAgainAfterASwap() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 0.05, forceRotateAfter: 30, retryDelays: []))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    // Realtime's order: VAD commits the turn and the reply starts before the transcript lands.
    first.server.yield(.speechStarted)
    first.server.yield(.speechStopped)
    first.server.yield(.responseCreated(id: "r1"))
    first.server.yield(.inputTranscript(itemID: "u1", text: "Is the build green?", final: true))
    #expect(try await iterator.next() == .userSpeechStarted)
    #expect(try await iterator.next() == .userTranscript(itemID: "u1", text: "Is the build green?", final: true))

    let second = await opened.next()!
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { !second.systemMessages.isEmpty }
    second.server.yield(.sessionCreated(expiresAt: nil))
    first.server.yield(.outputTranscriptDone(itemID: "a1", text: "It is."))
    #expect(try await iterator.next() == .assistantDone(itemID: "a1", text: "It is."))
    first.server.yield(.responseDone(id: "r1"))
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { first.closed.value }
    try await Task.sleep(for: .milliseconds(50))
    #expect(first.closed.value)
    #expect(second.responseCreates == 0, "The turn was already answered")
    #expect(first.responseCreates == 0)

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func playbackThatDrainsWhileReconnectingLeavesTheReplyForTheNewSession() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01, 0.01]))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.responseCreated(id: "r1"))
    first.server.yield(.outputAudio(responseID: "r1", itemID: "a1", pcm: Data([0, 0])))
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    let second = await opened.next()!
    harness.audio.yield(.playbackDrained)
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    try await Task.sleep(for: .milliseconds(30))
    #expect(second.responseCreates == 0, "Nothing goes to a session that hasn't confirmed")

    second.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { second.responseCreates > 0 }
    try await Task.sleep(for: .milliseconds(30))
    #expect(second.responseCreates == 1, "The cut-off reply is asked for once")

    second.server.yield(.responseCreated(id: "r2"))
    second.server.yield(.responseDone(id: "r2"))
    second.server.yield(.functionCall(callID: "call_2", name: "delegate", arguments: .object([:])))
    #expect(try await iterator.next() == .functionCall(callID: "call_2", name: "delegate", arguments: .object([:])))
    // The floor is free again: a result is answered at once.
    await harness.coordinator.completeFunction(callID: "call_2", output: "[COMPLETE] Done.")
    #expect(second.functionOutputs == 1)
    #expect(second.responseCreates == 2)

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func aResultFinishingWhileTheOldSocketClosesGoesToTheNewSessionAsContext() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 0.05, forceRotateAfter: 30, retryDelays: []))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    #expect(try await iterator.next() == .functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    first.holdsClose.setValue(true)

    let second = await opened.next()!
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { !second.systemMessages.isEmpty }
    second.server.yield(.sessionCreated(expiresAt: nil))
    // The swap is suspended closing the old socket when the result arrives.
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { first.isHeldClosing }
    await harness.coordinator.completeFunction(callID: "call_1", output: "[COMPLETE] Fixed it.")
    #expect(second.systemMessages.last?.hasPrefix("Result of an earlier request") == true)
    #expect(second.systemMessages.last?.contains("[COMPLETE] Fixed it.") == true)
    #expect(first.functionOutputs == 0 && second.functionOutputs == 0)
    #expect(second.responseCreates == 0, "The reply waits for the swap to finish")

    first.releaseClose()
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { second.responseCreates > 0 }
    #expect(second.responseCreates == 1)

    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func aResultFinishingWhileALostSocketClosesIsKeptForTheNextSession() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_500, retryDelays: [0.01, 0.01, 0.01]))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let first = await opened.next()!

    first.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    first.server.yield(.functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    #expect(try await iterator.next() == .functionCall(callID: "call_1", name: "delegate", arguments: .object([:])))
    first.holdsClose.setValue(true)
    first.server.finish(throwing: URLError(.networkConnectionLost))
    #expect(try await iterator.next() == .reconnecting)

    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { first.isHeldClosing }
    await harness.coordinator.completeFunction(callID: "call_1", output: "[COMPLETE] Fixed it.")
    #expect(first.functionOutputs == 0)

    let second = await opened.next()!
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { !second.systemMessages.isEmpty }
    second.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .reconnected)
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { second.responseCreates > 0 }
    #expect(second.systemMessages.contains { $0.hasPrefix("Result of an earlier request") && $0.contains("[COMPLETE] Fixed it.") })
    #expect(second.functionOutputs == 0)
    #expect(second.responseCreates == 1)

    first.releaseClose()
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func hangingUpDuringStalledHandshakeStopsRingsAndAudioPromptly() async throws {
    let connectWaiter = LockIsolated<CheckedContinuation<RealtimeConnection, Never>?>(nil)
    let socket = FakeSocket()
    let audioStopped = LockIsolated(false)
    let callID = UUID()
    let coordinator = VoiceCallCoordinator(timing: VoiceCallTiming())

    let realtime = RealtimeClient(connect: { _, _ in
      await withCheckedContinuation { continuation in
        connectWaiter.setValue(continuation)
      }
    })
    let audio = VoiceAudioClient(start: {
      VoiceCallSounds.shared.startCallClock(id: callID) { _ in }
      return VoiceAudioSession(
        capture: .finished,
        events: .finished,
        enqueue: { _, _ in },
        flush: { 0 },
        setMuted: { _ in },
        noteConnected: { VoiceCallSounds.shared.noteConnected(id: callID) },
        stop: {
          audioStopped.setValue(true)
          _ = VoiceCallSounds.shared.endCallClock(id: callID, playEndCue: false)
        }
      )
    })

    let startTask = Task {
      try await coordinator.start(
        apiKey: "test",
        config: RealtimeSessionConfig(instructions: "", tools: []),
        realtime: realtime,
        audio: audio
      )
    }

    // Wait until audio + ring clock have started and the handshake is stalled in connect.
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { connectWaiter.value != nil }
    // Past the beam's first turnaround, where the first ring plays.
    try await Task.sleep(for: .seconds(DotScopeSimulation.SoundScheduler.pingTime(1) + 0.08))
    #expect(!VoiceCallSounds.shared.snapshot().scheduledCues.isEmpty, "Ring clock started while connecting")
    #expect(!audioStopped.value)

    // Hang up while the handshake is still stalled: audio and rings stop immediately,
    // without waiting for the stalled socket handshake to return.
    await coordinator.end()
    #expect(audioStopped.value, "End during a stalled handshake must stop audio immediately")
    #expect(VoiceCallSounds.shared.stageElapsed(for: .connecting) == nil, "Ring clock must stop on pre-connect hang-up")
    let cuesAtHangUp = VoiceCallSounds.shared.snapshot().scheduledCues
    #expect(!cuesAtHangUp.map(\.cue).contains(.ended), "Pre-connect hang-up must not play .ended")
    try await Task.sleep(for: .milliseconds(80))
    #expect(VoiceCallSounds.shared.snapshot().scheduledCues == cuesAtHangUp, "No rings fire after hang-up")

    // When the stalled handshake finally returns, the socket is discarded and start throws.
    connectWaiter.withValue { waiter in
      waiter?.resume(returning: RealtimeConnection(
        events: socket.events,
        send: { command in socket.commands.withValue { $0.append(command) } },
        close: { await socket.close() }
      ))
      waiter = nil
    }
    await #expect(throws: (any Error).self) {
      _ = try await startTask.value
    }
    #expect(socket.closed.value, "Late-opening socket from a cancelled handshake must be closed")
  }
}

@MainActor
struct VoiceResumeFeatureTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_voice", title: "Voice lab", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  @Test func reconnectingShowsOnlyWhenTheSwapIsSlow() async {
    let clock = TestClock()
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = clock
      $0.voiceCall.start = { _, _ in events }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }

    // A quick swap never shows.
    continuation.yield(.reconnecting)
    await store.receive(\.callEvent)
    await clock.advance(by: .milliseconds(400))
    continuation.yield(.reconnected)
    await store.receive(\.callEvent)
    await clock.advance(by: .seconds(2))
    #expect(!store.state.isReconnecting)

    // A slow one does, until it's back.
    continuation.yield(.reconnecting)
    await store.receive(\.callEvent)
    await clock.advance(by: .seconds(1))
    await store.receive(\.reconnectingShown) { $0.isReconnecting = true }
    #expect(store.state.statusText == "Reconnecting…")
    #expect(store.state.composerStatus == .reconnecting)
    continuation.yield(.reconnected)
    await store.receive(\.callEvent) { $0.isReconnecting = false }
    #expect(store.state.composerStatus == nil)

    continuation.finish(throwing: RealtimeClientError.dropped)
    await store.receive(\.callDropped) { $0.phase = .dropped }
    #expect(store.state.composerStatus == .failed)

    // The status pill's Retry rejoins: a new call that remembers this one.
    await store.send(VoiceCallStatusChoice.retry.action)
    await store.receive(\.start) { $0.phase = .connecting }
    #expect(store.state.composerStatus == nil)
  }

  @Test func aDropMidReplyClearsTheLiveReplyAndRejoinStartsClean() async {
    let clock = TestClock()
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = clock
      $0.voiceCall.start = { _, _ in events }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }

    await store.send(.start)
    continuation.yield(.connected)
    await store.receive(\.callEvent) { $0.phase = .live }
    continuation.yield(.assistantDelta(itemID: "a1", delta: "The upload test races"))
    await store.receive(\.callEvent) {
      $0.isAssistantSpeaking = true
      $0.liveAssistantItemID = "a1"
      $0.liveAssistantText = "The upload test races"
    }
    #expect(store.state.statusText == "Speaking")

    // The reply was cut off with the connection: nothing stays pinned in the captions.
    continuation.yield(.reconnecting)
    await store.receive(\.callEvent) {
      $0.isAssistantSpeaking = false
      $0.liveAssistantItemID = nil
      $0.liveAssistantText = ""
    }
    await clock.advance(by: .seconds(1))
    await store.receive(\.reconnectingShown) { $0.isReconnecting = true }
    #expect(store.state.statusText == "Reconnecting…")

    continuation.finish(throwing: RealtimeClientError.dropped)
    await store.receive(\.callDropped) {
      $0.phase = .dropped
      $0.isReconnecting = false
    }
    await store.send(.rejoinTapped)
    await store.receive(\.start) { $0.phase = .connecting }
    #expect(store.state.liveAssistantText.isEmpty && store.state.liveAssistantItemID == nil)
    #expect(!store.state.isAssistantSpeaking && !store.state.isReconnecting)
  }

  @Test func theCallsDurationCountsFromConnectingThroughReconnectsUntilRejoin() async {
    let clock = TestClock()
    let now = LockIsolated(Date(timeIntervalSince1970: 100))
    let calls = LockIsolated<[AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation]>([])
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) { VoiceFeature() } withDependencies: {
      $0.date = DateGenerator { now.value }
      $0.continuousClock = clock
      $0.voiceCall.start = { _, _ in
        let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
        calls.withValue { $0.append(continuation) }
        return events
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.state.$apiKey.withLock { $0 = "sk-test" }

    await store.send(.start)
    #expect(store.state.connectedAt == nil, "Connecting isn't counted")
    while calls.value.isEmpty { await Task.yield() }
    now.setValue(Date(timeIntervalSince1970: 103))
    calls.value[0].yield(.connected)
    await store.receive(\.callEvent) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 103)
    }

    // A slow swap to a new connection is the same call.
    now.setValue(Date(timeIntervalSince1970: 160))
    calls.value[0].yield(.reconnecting)
    await store.receive(\.callEvent)
    await clock.advance(by: .seconds(1))
    await store.receive(\.reconnectingShown) { $0.isReconnecting = true }
    calls.value[0].yield(.reconnected)
    await store.receive(\.callEvent) { $0.isReconnecting = false }
    #expect(store.state.connectedAt == Date(timeIntervalSince1970: 103))

    calls.value[0].finish(throwing: RealtimeClientError.dropped)
    await store.receive(\.callDropped) { $0.phase = .dropped }

    // Rejoin is a new call: it counts from its own connection.
    await store.send(.rejoinTapped)
    await store.receive(\.start) {
      $0.phase = .connecting
      $0.connectedAt = nil
    }
    while calls.value.count < 2 { await Task.yield() }
    now.setValue(Date(timeIntervalSince1970: 200))
    calls.value[1].yield(.connected)
    await store.receive(\.callEvent) {
      $0.phase = .live
      $0.connectedAt = Date(timeIntervalSince1970: 200)
    }
    await store.skipInFlightEffects()
  }

  @Test func reconnectingAndPausedOutrankWhatTheCallWasDoing() {
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = .live
    state.isAssistantSpeaking = true
    state.targetNeedsInput = true
    state.isAudioInterrupted = true
    #expect(state.statusText == "Paused")
    state.isReconnecting = true
    #expect(state.statusText == "Reconnecting…")
  }
}

/// The microphone path: nothing the user says is dropped or stranded.
extension VoiceResumeTests {
  @Test(.timeLimit(.minutes(1)))
  func everyCapturedFrameReachesTheServerAroundTheEndOfAReply() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_300, retryDelays: []))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    let appends: @Sendable () -> Int = { socket.commands.value.filter { if case .appendAudio = $0 { true } else { false } }.count }

    // The agent is replying; the user starts talking just before playback drains.
    socket.server.yield(.responseCreated(id: "r1"))
    socket.server.yield(.outputAudio(responseID: "r1", itemID: "a1", pcm: Data(count: 4_800)))
    for n in 0..<3 { harness.microphone.yield(Data(repeating: UInt8(n), count: 2_400)) }
    harness.audio.yield(.playbackDrained)
    for n in 3..<15 { harness.microphone.yield(Data(repeating: UInt8(n), count: 2_400)) }
    socket.server.yield(.speechStarted)
    for n in 15..<20 { harness.microphone.yield(Data(repeating: UInt8(n), count: 2_400)) }
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { appends() == 20 }
    #expect(appends() == 20, "No frame is dropped after playback drains, so the server's audio stays continuous")
  }

  @Test(.timeLimit(.minutes(1)))
  func mutingMidSentenceEndsTheTurn() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_300, retryDelays: []))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    socket.server.yield(.speechStarted)
    _ = try await iterator.next()
    await harness.coordinator.setMuted(true)
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { socket.commands.value.contains(.commitAudio) }
    #expect(socket.commands.value.contains(.commitAudio), "The server hears no more audio to end the turn itself")
    // A commit creates no reply; the turn is still answered once the grace passes.
    for _ in 0..<60 where socket.responseCreates == 0 { try? await Task.sleep(for: .milliseconds(50)) }
    #expect(socket.responseCreates == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func audioArrivingWhileInterruptedNeverWedgesTheFloor() async throws {
    let harness = Harness(timing: VoiceCallTiming(rotateAfter: 3_000, forceRotateAfter: 3_300, retryDelays: []))
    let events = try await harness.start()
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = await opened.next()!
    socket.server.yield(.sessionCreated(expiresAt: nil))
    #expect(try await iterator.next() == .connected)

    // Another app takes the audio mid-reply; the socket keeps streaming the reply.
    socket.server.yield(.responseCreated(id: "r1"))
    harness.audio.yield(.interrupted)
    #expect(try await iterator.next() == .audioInterrupted)
    socket.server.yield(.outputAudio(responseID: "r1", itemID: "a1", pcm: Data(count: 4_800)))
    socket.server.yield(.responseDone(id: "r1"))

    // A result arriving now can't be heard: it waits for the audio to come back.
    await harness.coordinator.completeFunction(callID: "c-unknown", output: "Done.")
    try? await Task.sleep(for: .milliseconds(100))
    #expect(socket.responseCreates == 0)

    // Back: it's spoken, and nothing waits on a drain that won't come.
    harness.audio.yield(.resumed)
    #expect(try await iterator.next() == .audioResumed)
    await eventually(timeout: .seconds(2), step: .milliseconds(5)) { socket.responseCreates == 1 }
    #expect(socket.responseCreates == 1)
  }
}
