import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Time for a live call's holds that moves only when the test advances it.
/// A timer whose deadline has passed doesn't sleep at all, so one set while
/// the test advances can't miss its moment; every timer due wakes at once
/// and sees the new time.
nonisolated final class VoiceTestClock: Sendable {
  private struct Sleeper {
    let id: UUID
    let deadline: Duration
    let continuation: CheckedContinuation<Void, any Error>
  }

  private let base = ContinuousClock.now
  private let elapsed = LockIsolated(Duration.zero)
  private let sleepers = LockIsolated<[Sleeper]>([])

  var clock: VoiceCallClock {
    VoiceCallClock(now: { [self] in now }, sleepUntil: { [self] in try await sleep(until: $0) })
  }

  var now: ContinuousClock.Instant { base + elapsed.value }

  func advance(by duration: Duration) async {
    let due = elapsed.withValue { elapsed in
      elapsed += duration
      let now = elapsed
      return sleepers.withValue { sleepers in
        let due = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { $0.deadline <= now }
        return due
      }
    }
    for sleeper in due.sorted(by: { $0.deadline < $1.deadline }) { sleeper.continuation.resume() }
    await Task.megaYield()
  }

  private func sleep(until deadline: ContinuousClock.Instant) async throws {
    let offset = base.duration(to: deadline)
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let outcome: Result<Void, any Error>? = elapsed.withValue { elapsed in
          if Task.isCancelled { return .failure(CancellationError()) }
          if offset <= elapsed { return .success(()) }
          sleepers.withValue { $0.append(Sleeper(id: id, deadline: offset, continuation: continuation)) }
          return nil
        }
        if let outcome { continuation.resume(with: outcome) }
      }
    } onCancel: {
      let sleeper = elapsed.withValue { _ in
        sleepers.withValue { sleepers in sleepers.firstIndex { $0.id == id }.map { sleepers.remove(at: $0) } }
      }
      sleeper?.continuation.resume(throwing: CancellationError())
    }
  }
}

/// A live call on a `VoiceTestClock`, with steps that return once the call
/// has taken each event in, so the test advances time only between them.
nonisolated struct VoiceClockedCall: Sendable {
  let time: VoiceTestClock
  let harness: LiveCallCoordinatorTests.Harness
  let socket: LiveCallCoordinatorTests.FakeLiveSocket
  let events: AsyncThrowingStream<VoiceCallEvent, any Error>

  var coordinator: LiveCallCoordinator { harness.coordinator }

  static func start(_ timing: VoiceCallTiming, delegation: LiveDelegation = .client) async throws -> Self {
    let time = VoiceTestClock()
    let harness = LiveCallCoordinatorTests.Harness(timing: timing, clock: time.clock)
    let events = try await harness.start(delegation: delegation)
    var iterator = events.makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = try #require(await opened.next())
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await iterator.next() == .connected)
    return Self(time: time, harness: harness, socket: socket, events: events)
  }

  /// Results and answers wait out a 150 ms pause, 300 ms for a reply the
  /// user is owed, and 400 ms for an answer to start.
  static func idle(
    resultMaxHold: Duration = .seconds(1),
    answerSpeakingHold: Duration = .seconds(4),
    progress: VoiceProgressLine.Timing = .init(),
    delegation: LiveDelegation = .client
  ) async throws -> Self {
    var timing = VoiceCallTiming(
      rotateAfter: 3_000,
      forceRotateAfter: 3_500,
      retryDelays: [0.01],
      liveDelegationSettle: .zero,
      liveTranscriptSettle: .milliseconds(40),
      liveAcknowledgementWait: .zero
    )
    timing.liveAppendQuiet = .milliseconds(150)
    timing.liveAppendReplyWait = .milliseconds(300)
    timing.liveResultMaxHold = resultMaxHold
    timing.liveAnswerSpeakingHold = answerSpeakingHold
    timing.liveAnswerStartWait = .milliseconds(400)
    timing.liveProgress = progress
    return try await start(timing, delegation: delegation)
  }

  /// What went to the voice agent to speak.
  var spoken: @Sendable () -> [String] {
    let socket = socket
    return { socket.commands.value.compactMap { if case let .appendCommentary(_, _, content) = $0 { content } else { nil } } }
  }

  func advance(_ milliseconds: Int) async {
    await time.advance(by: .milliseconds(milliseconds))
  }

  /// Advance the clock between two of the user's words.
  func userSays(_ delta: String, from start: Int, to end: Int? = nil) async {
    let now = time.now
    socket.server.yield(.inputTranscriptDelta(delta: delta, startMilliseconds: start, endMilliseconds: end ?? start + 50))
    await until { await coordinator.quietGate.lastUserSpeechAt == now }
  }

  /// With the setup's zero settle and acknowledgement wait, it goes out at once.
  func delegates(_ id: String, at offset: Int) async {
    socket.server.yield(.delegationCreated(id: id, target: "client", offsetMilliseconds: offset))
    await until { await coordinator.openDelegations.contains(id) }
  }

  /// A frame of the voice agent's speech, after its words when given.
  /// Advance the clock between two frames.
  func agentSpeaks(_ words: String? = nil, from start: Int, to end: Int? = nil) async {
    let now = time.now
    if let words {
      socket.server.yield(.outputTranscriptDelta(delta: words, startMilliseconds: start, endMilliseconds: end ?? start + 100))
    }
    socket.server.yield(.outputAudio(pcm: LiveCallCoordinatorTests.speechPCM, startMilliseconds: start, endMilliseconds: start + 100))
    await until {
      let gate = await coordinator.quietGate
      return gate.assistantSpeaking && gate.lastAssistantSpeechAt == now
    }
  }

  /// A loud chunk of the user's voice on the microphone.
  func micHearsUser() async {
    let now = time.now
    harness.capture.yield(LiveCallCoordinatorTests.speechPCM)
    await until { await coordinator.micVoiceLastAt == now }
  }

  func playbackDrains() async {
    let now = time.now
    harness.audioEvents.yield(.playbackDrained)
    await until {
      let gate = await coordinator.quietGate
      return !gate.assistantSpeaking && gate.lastAssistantSpeechAt == now
    }
  }

  /// What the call does once it's due, which takes a moment of real time.
  func waitFor(_ condition: @Sendable () -> Bool) async {
    await eventually(timeout: .seconds(5), step: .milliseconds(5), wallClock: true, condition)
  }

  /// Polls the call's own state, which moves without the clock.
  func until(_ condition: () async -> Bool) async {
    while await !condition() { await Task.yield() }
  }
}
