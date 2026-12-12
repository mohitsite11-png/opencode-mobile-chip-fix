import ComposableArchitecture

extension VoiceFeature {
  /// The page open over the session, for a live call.
  func instructViewing(_ state: State) -> Effect<Action> {
    let page = state.viewing
    return sendInstructions(state, delta: VoiceInstructions.viewingUpdate(page))
  }

  func updateAttachedInstructions(_ state: State) -> Effect<Action> {
    guard state.phase == .live else { return .none }
    let context = state.instructionsContext
    return sendInstructions(state, delta: VoiceInstructions.attachment(context))
  }

  func retargetCall(_ state: inout State) -> Effect<Action> {
    if let adopted = state.adoptedDraftSessionID,
       state.target.sessionID == adopted,
       state.abandonedCallIDs.isEmpty {
      state.adoptedDraftSessionID = nil
      return .none
    }
    state.adoptedDraftSessionID = nil
    let abandoned = state.abandonedCallIDs
    state.abandonedCallIDs = []
    let engine = state.activeEngine
    let abandonedMessage = "The call moved to another session; that request keeps running in its own session."
    let release: Effect<Action> = abandoned.isEmpty ? .none : .merge(
      .merge(abandoned.map { .cancel(id: CancelID.workAdmission($0)) }),
      .merge(abandoned.map { .cancel(id: CancelID.workCall($0)) }),
      .merge(abandoned.map { callID in
        if engine == .gptLive {
          return .run { _ in await voiceCall.closeDelegation(callID, .movedSession) }
        }
        return .run { _ in
          await voiceCall.completeFunction(callID, VoiceHandoff.failure(abandonedMessage))
          await voiceCall.closeDelegation(callID, .movedSession)
        }
      })
    )
    // The call hears of the move before the new session is read; requests
    // already on their way keep going to where they were sent.
    guard state.phase == .live else {
      return .merge(.run { _ in await voiceCall.retarget() }, release)
    }
    let sendsDelta = engine == .gptLive || state.activeProvider == .geminiLive
    let target = state.target
    var context = state.instructionsContext
    context.unpromptedMoveReason = state.unpromptedMove != nil ? state.moveReason : nil
    if let sessionID = target.sessionID {
      context.status = state.replyWatch.activeSessionIDs.contains(sessionID) ? "working" : "idle"
    }
    let recorder = voiceCallLog.recorder
    let log = state.callLogID
    let route = state.activeRoute
    let delegatorInstructions = route.usesBrokerDelegator && state.usesDelegator
      ? VoiceDelegator.serviceInstructions(context: delegatorContext(state, otherRequests: state.delegatorWork.count))
      : nil
    return .run { [context] _ in
      await voiceCall.retarget()
      if let delegatorInstructions { await voiceCall.updateDelegatorInstructions(delegatorInstructions) }
      var context = context
      // Optional context, on the call start's short deadline: the new
      // target's instructions never wait out a read's retries. A newer
      // move cancels this one (`CancelID.instructions`).
      context.recentMessages = await fetchRecentMessages(for: target)
      guard !Task.isCancelled else { return }
      let delta = sendsDelta ? VoiceInstructions.buildRetarget(context, route: route) : nil
      if let recorder, let log, let delta { recorder.note(log, .injected, delta) }
      await voiceCall.updateInstructions(VoiceInstructions.build(context, route: route), delta)
    }
    .cancellable(id: CancelID.instructions, cancelInFlight: true)
    .merge(with: release)
  }

  func sendInstructions(
    _ state: State,
    delta: @autoclosure () -> String,
    cancelID: CancelID = .instructions
  ) -> Effect<Action> {
    let route = state.activeRoute
    let context = state.instructionsContext
    let resolvedDelta = route.sendsContextDelta ? delta() : nil
    return .run { _ in
      await voiceCall.updateInstructions(
        VoiceInstructions.build(context, route: route),
        resolvedDelta
      )
    }
    .cancellable(id: cancelID, cancelInFlight: true)
  }
}
