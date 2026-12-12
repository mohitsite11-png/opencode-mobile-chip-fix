import ComposableArchitecture
import Foundation
extension SessionFeature {

  /// Stop, session creation, and prompt delivery.
  func reduceRunLifecycle(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .interruptTapped:
      guard state.isRunning, !state.isInterrupting else { return .none }
      // A draft has nothing running yet: Stop takes back what's on its way.
      guard let session = state.session else { return stopDraft(&state) }
      // Stopping… shows at once; the run's end (or the next run, taking
      // the steering messages) clears it. A fresh generation names this
      // Stop: nothing it does may touch a run that starts after it.
      state.supersedeRunWork()
      state.isInterrupting = true
      haptics.play(.cancel)
      // Nothing still in the outbox is posted after Stop unless retried.
      holdStoppedSends(promptOutbox.stop(.session(session.id), serverKey: state.server.persistenceID), sessionID: session.id, in: &state)
      // Only steering messages the server holds: one still on its way isn't
      // in the inbox, which would read as a next run having taken it.
      let steering = Set(state.queuedInputs.filter {
        $0.delivery == .steer && $0.notice == nil && !$0.isCompaction && state.promptStates[$0.id]?.admission != .sent
      }.map(\.id))
      state.stopAttempt = .init(steering: steering)
      return interrupt(session.id, steering: steering, generation: state.runWorkGeneration, server: state.server)

    case let .interruptAcknowledged(sessionID, generation, interrupted):
      guard state.session?.id == sessionID, generation == state.runWorkGeneration, state.isInterrupting else { return .none }
      // Taken (or nothing was running when it landed, with the stream still
      // saying it runs): reads follow until the run ends, in the foreground.
      if interrupted || state.isExternallyActive {
        state.stopAttempt?.acknowledged = true
        return state.isBackgrounded ? .none : settleStop(state, readingAtOnce: !interrupted)
      }
      // The server had nothing running (only this phone's sends made it
      // look busy), so no run will end to clear Stop.
      state.supersedeRunWork()
      if !state.hasSteerOnItsWay { state.isAwaitingReply = false }
      // A steering message from here may hold Working; the server's word
      // lets it go if no run takes it.
      return state.isAwaitingReply && !state.isSubmittingPrompt && !state.isBackgrounded
        ? confirmRunState(state, after: Self.runEndCheckDelay) : .none

    case let .interruptResumed(sessionID, generation):
      guard state.session?.id == sessionID, generation == state.runWorkGeneration, state.isInterrupting else { return .none }
      state.supersedeRunWork()
      // The stream missed the stop: read the stopped turn and the inbox.
      return .merge(
        state.isExternallyActive ? .send(.refreshRequested(.runState)) : .send(.externalRunStateChanged(isRunning: true)),
        fetchQueuedInputs(server: state.server, sessionID: sessionID)
      )

    case let .interruptFailed(sessionID, generation):
      guard state.session?.id == sessionID, generation == state.runWorkGeneration, state.isInterrupting else { return .none }
      // Stop comes back for another try.
      state.isInterrupting = false
      state.stopAttempt = nil
      haptics.play(.error)
      appendInfo(&state, Self.stopFailedText)
      return .none

    case let .sessionCreated(session):
      // Heard once; a draft's Stop may already have moved here.
      guard state.session?.id != session.id else { return .none }
      let draftID = state.outboxDraftID
      if state.session == nil {
        state.draftBecameSessionID = session.id
        state.initialTranscriptIsFresh = true
      }
      state.outboxDraftID = nil
      state.session = session
      state.familySessions = [session]
      state.familyRootID = session.id
      composerPersistence.promoteDraftOutboxToSession(state.server.persistenceID, draftID, session.id)
      // A session has its project: a Project sheet still up goes, and its
      // folders with it once it has slid away.
      if state.activePicker == .project { state.activePicker = nil } else { state.folderBrowser = nil }
      // The draft's model waits until a send the server admits carries it:
      // its first send may have failed after creating the session, or
      // another model was picked while it was on its way.
      state.pendingModel = state.currentModel
      adoptDraftAgent(session.id, in: &state)
      // A message that failed before the session existed now belongs to it.
      for failed in state.failedSends {
        undeliveredPrompts.keep(failed.pending, reason: failed.reason, serverKey: state.server.persistenceID, sessionID: session.id)
      }
      // A call on the draft moves onto its session, as if it started there.
      let call: Effect<Action> = state.voice?.isOnDraft == true
        ? .send(.voice(.presented(.draftSessionCreated(session))))
        : .none
      return .merge(startPendingWork(&state, attempt: .initial), call)

    case let .promptFailed(sessionID, error, pending):
      guard Self.ownsDelivery(sessionID: sessionID, messageID: pending.messageID, in: state) else { return .none }
      // Its claim lapses with it; Retry claims afresh.
      releaseAutoBackgroundClaim(pending.messageID, in: &state)
      // A retry keeps the mode it was last given (Move to Queue, Send Now).
      var pending = pending
      if let wanted = state.deliveryOverrides[pending.messageID] { pending.delivery = wanted }
      state.sentDeliveries[pending.messageID] = nil
      state.deliveryOverrides[pending.messageID] = nil
      if state.cancelledInputIDs.contains(pending.messageID) {
        // Deleted while it was being sent: nothing to retry, and nothing
        // behind it waits for it.
        state.promptStates[pending.messageID] = nil
        undeliveredPrompts.resolve(messageIDs: [pending.messageID])
        promptOutbox.withdraw(pending.messageID)
        if !state.hasPendingLocalPrompt { state.isAwaitingReply = false }
        return publishCache(state)
      }
      markFailed(pending, reason: error.message, in: &state)
      // Sends behind it wait for Retry or Delete, so nothing is working.
      if !state.hasMovingLocalPrompt { state.isAwaitingReply = false }
      haptics.play(.error)
      if !state.callOwnsAudio, sceneWindow.isFront, experimentalFeatures(.soundEffects) { soundEffects.play(.error) }
      return publishCache(state)

    case let .promptAdmitted(sessionID, messageID, requestEpoch):
      guard Self.ownsDelivery(sessionID: sessionID, messageID: messageID, in: state) else { return .none }
      guard state.promptStates[messageID]?.requestEpoch == requestEpoch else { return .none }
      LabMarks.mark("prompt_admitted", sessionID: sessionID)
      state.promptStates[messageID]?.admission = .admitted
      let sent = state.sentDeliveries.removeValue(forKey: messageID)
      // Changes made while the send was in flight reach the server now.
      if state.cancelledInputIDs.contains(messageID) {
        state.promptStates[messageID] = nil
        if !state.isExternallyActive && !state.hasPendingLocalPrompt { state.isAwaitingReply = false }
        return cancelOnServer(messageID, sessionID: sessionID, server: state.server)
      }
      if let sent, let wanted = state.deliveryOverrides[messageID], wanted != sent {
        // Switched to steering too late for the outbox: the claim moves the work here.
        let backgroundKey = wanted == .steer ? state.autoBackgroundClaims.removeValue(forKey: messageID) : nil
        return changeDeliveryOnServer(
          messageID, to: wanted, from: sent, sessionID: sessionID, backgroundKey: backgroundKey, server: state.server
        )
      }
      // A queued send that landed after the run ended waits parked: it may
      // hold Working only until the server says nothing runs.
      if sent == .queue, !state.isExternallyActive, state.isAwaitingReply, !state.isSubmittingPrompt {
        return confirmRunState(state, after: Self.runEndCheckDelay)
      }
      return .none

    case let .replyCompleted(sessionID):
      guard state.session?.id == sessionID, state.isRunning else { return .none }
      // A successful idle wait is the same boundary as the SSE execution
      // ending. Serialize its final read behind any older refresh too.
      return .send(.externalRunStateChanged(isRunning: false))

    default:
      passes = true
      return .none
    }
  }

  /// A send that failed in a way that may pass keeps trying on its own
  /// (`RetryPolicy.send`: five minutes of failures, at most 15 s apart, the
  /// window starting over when the app comes back from the background);
  /// after that, it's offered for Retry.
  nonisolated static let sendRetryPolicy = RetryPolicy.send
  nonisolated static let stoppedReason = "Interrupted before it was sent"
  nonisolated static let stopFailedText = "Couldn’t stop session"
  /// Once the server has taken Stop, the session's state is read at these
  /// gaps in case the stream misses the run's end: about 15 s in all.
  nonisolated static let interruptSettleDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)]
  /// How long a run's end waits for the next run before asking the server.
  nonisolated static let runEndCheckDelay: Duration = .milliseconds(1500)

  /// What the server says a Stop came to: the run ended, or a next run took
  /// the steering messages waiting at Stop; `running` while the run goes on;
  /// nil when the server couldn't be read.
  private enum StopSettlement {
    case settled(Action)
    case running
  }

  private func stopSettlement(_ sessionID: String, steering: Set<String>, generation: Int, server: OpenCodeServer) async -> StopSettlement? {
    guard let active = try? await openCodeClient.isSessionActive(server, sessionID) else { return nil }
    guard active else { return .settled(.runStateRead(sessionID: sessionID, generation: generation, isActive: false)) }
    if !steering.isEmpty {
      guard let inbox = try? await openCodeClient.pendingInputs(server, sessionID) else { return nil }
      if !steering.isSubset(of: Set(inbox.map(\.id))) {
        return .settled(.interruptResumed(sessionID: sessionID, generation: generation))
      }
    }
    return .running
  }

  /// Stop's request. It owns its retries on the shared request policy
  /// (`RetryPolicy.request`, not a send's longer window), with its client calls sent once inside, so they
  /// never nest. An interrupt isn't safe to repeat blindly, so after a
  /// failure that may have reached the server it reads the session first: a
  /// run that's over, or a next run that took the steering messages, means an
  /// earlier try landed (its answer lost) and is never interrupted again; a
  /// read that fails waits for the next retry instead of guessing. It holds a
  /// background task, so it carries on when the phone is locked right after
  /// the tap. A newer generation (a new run, a send, a switch) cancels it.
  func interrupt(_ sessionID: String, steering: Set<String>, generation: Int, server: OpenCodeServer) -> Effect<Action> {
    let environment = networkPath.retryEnvironment
    let answered = networkPath.serverAnswered
    let clock = clock
    return .run { send in
      let endBackgroundTask = await backgroundTask.begin("Stop session")
      defer { endBackgroundTask() }
      await NetworkRetry.$policy.withValue(.once) {
        var schedule = RetrySchedule(.request, clock: clock, environment: environment)
        // Waits out the pause before the next try; false to stop trying.
        func waitToRetry(_ error: OpenCodeClientError) async -> Bool {
          guard let pause = schedule.next(after: error.retryVerdict(.idempotent)) else { return false }
          let contact = server.persistenceID
          let wake: (@Sendable () async -> Void)? = if error.transport != nil { { @Sendable in await answered(contact) } } else { nil }
          return await pause.run(wake: wake)
        }
        var interrupted: Bool?
        var failure: OpenCodeClientError?
        // Once any try may have landed, every retry asks first.
        var mayHaveLanded = false
        attempts: while true {
          if let error = failure {
            mayHaveLanded = mayHaveLanded || error.mayHaveReachedServer
            guard await waitToRetry(error) else { break attempts }
            if mayHaveLanded {
              switch await stopSettlement(sessionID, steering: steering, generation: generation, server: server) {
              case let .settled(action)?:
                await send(action)
                return
              case .running?: break
              case nil: continue attempts
              }
            }
          }
          do throws(OpenCodeClientError) {
            interrupted = try await openCodeClient.interrupt(server, sessionID)
            break attempts
          } catch {
            failure = error
          }
        }
        guard !Task.isCancelled else { return }
        guard let interrupted else {
          await send(.interruptFailed(sessionID: sessionID, generation: generation))
          return
        }
        await send(.interruptAcknowledged(sessionID: sessionID, generation: generation, interrupted: interrupted))
      }
    }
    .cancellable(id: CancelID.interrupt(generation), cancelInFlight: true)
  }

  /// Once the server has taken Stop, the session is read until the run ends,
  /// in case the stream misses it; never in the background, where it's
  /// cancelled and starts again on the return.
  /// `readingAtOnce`: the server said nothing ran, so the first read
  /// doesn't wait.
  func settleStop(_ state: State, readingAtOnce: Bool = false) -> Effect<Action> {
    guard let sessionID = state.session?.id, let attempt = state.stopAttempt else { return .none }
    let server = state.server
    let generation = state.runWorkGeneration
    let clock = clock
    return .run { send in
      // The reads are this loop's retries: each is sent once.
      try await NetworkRetry.$policy.withValue(.once) {
        for delay in (readingAtOnce ? [.zero] : []) + Self.interruptSettleDelays {
          if delay > .zero { try await clock.sleep(for: delay) }
          if case let .settled(action)? = await stopSettlement(sessionID, steering: attempt.steering, generation: generation, server: server) {
            await send(action)
            return
          }
        }
        await send(.interruptFailed(sessionID: sessionID, generation: generation))
      }
    }
    .cancellable(id: CancelID.interruptSettle(generation), cancelInFlight: true)
  }

  /// Reads whether the session runs after `delay`, for this generation.
  func confirmRunState(_ state: State, after delay: Duration) -> Effect<Action> {
    guard sessionTimers.runEndCheck, let sessionID = state.session?.id else { return .none }
    let server = state.server
    let generation = state.runWorkGeneration
    return .run { send in
      try await clock.sleep(for: delay)
      guard let active = try? await openCodeClient.isSessionActive(server, sessionID) else { return }
      await send(.runStateRead(sessionID: sessionID, generation: generation, isActive: active))
    }
    .cancellable(id: CancelID.runEndCheck(generation), cancelInFlight: true)
  }

  /// Steering a message the server already holds as steering is refused by
  /// older servers, so it goes by way of the queue; steering it wakes the
  /// session. `fromQueue`: it's queued already, so it only needs steering.
  func sendStrandedSteer(
    _ id: String, sessionID: String, generation: Int, fromQueue: Bool = false, server: OpenCodeServer
  ) -> Effect<Action> {
    .run { send in
      do throws(OpenCodeClientError) {
        if !fromQueue { try await openCodeClient.setPendingInputDelivery(server, sessionID, id, .queue) }
        try await openCodeClient.setPendingInputDelivery(server, sessionID, id, .steer)
      } catch {
        await send(.strandedSteerSendFailed(sessionID: sessionID, generation: generation, inputID: id, error, restoring: fromQueue ? .queue : nil))
        return
      }
      await send(.pendingInputsRequested(sessionID: sessionID))
      try await clock.sleep(for: Self.runEndCheckDelay)
      guard let active = try? await openCodeClient.isSessionActive(server, sessionID) else { return }
      await send(.runStateRead(sessionID: sessionID, generation: generation, isActive: active))
    }
    .cancellable(id: CancelID.strandedSteer(generation), cancelInFlight: true)
  }
}
