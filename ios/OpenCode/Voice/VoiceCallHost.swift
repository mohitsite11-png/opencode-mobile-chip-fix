import Foundation

#if DEBUG
nonisolated protocol VoiceCallTestingCoordinator: AnyObject, Sendable {
  func checkIsFinished() async -> Bool
  func setAtEar(_ atEar: Bool) async
  func end() async
}
#endif

actor VoiceCallHost {
  private enum Active {
    case live(LiveCallCoordinator)
    case realtime(VoiceCallCoordinator)
    case gemini(GeminiCallCoordinator)
    #if DEBUG
    case testing(any VoiceCallTestingCoordinator)
    #endif

    var coordinator: (any VoiceSessionCoordinator)? {
      switch self {
      case let .live(coordinator): coordinator
      case let .realtime(coordinator): coordinator
      case let .gemini(coordinator): coordinator
      #if DEBUG
      case .testing: nil
      #endif
      }
    }

    var object: AnyObject {
      #if DEBUG
      if case let .testing(coordinator) = self { return coordinator }
      #endif
      return coordinator!
    }

    func isFinished() async -> Bool {
      if let coordinator { return await coordinator.isFinished }
      #if DEBUG
      if case let .testing(coordinator) = self { return await coordinator.checkIsFinished() }
      #endif
      return true
    }

    func setAtEar(_ atEar: Bool) async {
      if let coordinator {
        await coordinator.setAtEar(atEar)
        return
      }
      #if DEBUG
      if case let .testing(coordinator) = self { await coordinator.setAtEar(atEar) }
      #endif
    }

    func end() async {
      if let coordinator {
        await coordinator.end()
        return
      }
      #if DEBUG
      if case let .testing(coordinator) = self { await coordinator.end() }
      #endif
    }
  }

  /// The coordinator's own tasks hold it weakly; this is its owner.
  private var current: Active?
  /// Identifies the in-flight `start` call while tearing down a previous coordinator.
  private var startingAttemptID: UUID?
  /// Monotonically increasing counter ordering concurrent `setAtEar` calls across suspension points.
  private var nextAtEarSequence = 0
  private var latestAppliedAtEarSequence = 0
  /// At-ear update that arrived during `start`'s teardown await, scoped to `startingAttemptID`.
  private var pendingAtEar: (attemptID: UUID, sequence: Int, value: Bool)?

  #if DEBUG
  func installForTesting(_ coordinator: any VoiceCallTestingCoordinator) {
    current = .testing(coordinator)
  }
  #endif

  func start(
    apiKey: String,
    config: RealtimeSessionConfig,
    realtime: RealtimeClient,
    live: LiveClient,
    gemini: GeminiLiveClient = .testValue,
    audio: VoiceAudioClient
  ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    let attemptID = UUID()
    startingAttemptID = attemptID
    pendingAtEar = nil
    await endCurrent()
    guard startingAttemptID == attemptID else { throw CancellationError() }
    var config = config
    if let pendingAtEar, pendingAtEar.attemptID == attemptID {
      config.isAtEar = pendingAtEar.value
    }
    pendingAtEar = nil
    startingAttemptID = nil
    if config.provider == .geminiLive {
      let coordinator = GeminiCallCoordinator()
      return try await launch(.gemini(coordinator)) {
        try await coordinator.start(
          apiKey: apiKey,
          config: GeminiLiveSessionConfig(from: config),
          gemini: gemini,
          audio: audio
        )
      }
    }
    switch config.engine {
    case .gptLive:
      var timing = VoiceCallTiming.live
      if config.unboundSpeechUsesInstructions {
        timing.liveUnbackedClaimWait = VoiceCallTiming.sessionDelegatorUnbackedClaimWait
      }
      let coordinator = LiveCallCoordinator(timing: timing)
      return try await launch(.live(coordinator)) {
        try await coordinator.start(
          apiKey: apiKey,
          config: config.liveSessionConfig(),
          live: live,
          audio: audio
        )
      }
    case .realtime, .grok:
      let coordinator = VoiceCallCoordinator()
      return try await launch(.realtime(coordinator)) {
        try await coordinator.start(apiKey: apiKey, config: config, realtime: realtime, audio: audio)
      }
    case nil:
      throw ServerVoiceError.invalidResponse
    }
  }

  private func launch(
    _ active: Active,
    _ start: () async throws -> AsyncThrowingStream<VoiceCallEvent, any Error>
  ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    current = active
    do {
      return try await start()
    } catch {
      if current?.object === active.object { current = nil }
      pendingAtEar = nil
      throw error
    }
  }

  func completeFunction(callID: String, output: String) async {
    await current?.coordinator?.completeFunction(callID: callID, output: output)
  }

  func noteProgressActivity(callID: String, activity: String?) async {
    if case let .live(coordinator) = current {
      await coordinator.noteProgressActivity(callID: callID, activity: activity)
    }
  }

  func stopProgressLine(callID: String) async {
    if case let .live(coordinator) = current {
      await coordinator.stopProgressLine(callID)
    }
  }

  func announce(_ text: String, sessionID: String?, promptIDs: [String] = []) async {
    switch current {
    case let .live(coordinator):
      await coordinator.announce(text, sessionID: sessionID, promptIDs: promptIDs)
    case let .gemini(coordinator):
      await coordinator.announce(text)
    default:
      break
    }
  }

  func cancelPendingAnnouncements(promptIDs: [String]) async {
    if case let .live(coordinator) = current {
      await coordinator.cancelPendingAnnouncements(promptIDs: promptIDs)
    }
  }

  func closeDelegation(callID: String, reason: VoiceDelegationCloseReason) async {
    await current?.coordinator?.closeDelegation(callID: callID, reason: reason)
  }

  func retarget() async {
    await current?.coordinator?.retarget()
  }

  func setMuted(_ muted: Bool) async {
    await current?.coordinator?.setMuted(muted)
  }

  func setAtEar(_ atEar: Bool) async {
    nextAtEarSequence += 1
    let sequence = nextAtEarSequence
    let entryAttemptID = startingAttemptID
    let entryActive = current

    if let entryActive {
      if await entryActive.isFinished() {
        if current?.object === entryActive.object { current = nil }
      } else {
        guard sequence > latestAppliedAtEarSequence,
               current?.object === entryActive.object
        else { return }
        latestAppliedAtEarSequence = sequence
        await entryActive.setAtEar(atEar)
        return
      }
    }

    if let entryAttemptID,
       startingAttemptID == entryAttemptID,
       sequence > (pendingAtEar?.sequence ?? 0) {
      pendingAtEar = (entryAttemptID, sequence, atEar)
    }
  }

  func updateInstructions(full: String, delta: String?) async {
    switch current {
    case let .live(coordinator): await coordinator.updateInstructions(full: full, delta: delta)
    case let .realtime(coordinator): await coordinator.updateInstructions(full)
    case let .gemini(coordinator): await coordinator.updateInstructions(full: full, delta: delta)
    default: break
    }
  }

  func delegatorRound(delegationID: String) async -> Result<VoiceDelegator.Response, OpenCodeClientError> {
    guard case let .live(coordinator) = current else {
      return .failure(OpenCodeClientError(message: "The voice call ended."))
    }
    return await coordinator.delegatorRound(delegationID: delegationID)
  }

  func submitDelegatorInput(delegationID: String, input: [VoiceDelegator.InputItem]) async -> Bool {
    guard case let .live(coordinator) = current else { return false }
    return await coordinator.submitDelegatorInput(delegationID: delegationID, input: input)
  }

  func nextUserWords() async {
    if case let .live(coordinator) = current {
      await coordinator.nextUserWords()
    } else {
      await VoiceCallClient.untilCancelled()
    }
  }

  func updateDelegatorInstructions(_ instructions: String) async {
    if case let .live(coordinator) = current {
      await coordinator.updateDelegatorInstructions(instructions)
    }
  }

  func end() async {
    startingAttemptID = nil
    pendingAtEar = nil
    await endCurrent()
  }

  private func endCurrent() async {
    guard let active = current else { return }
    await active.end()
    if current?.object === active.object { current = nil }
  }
}
