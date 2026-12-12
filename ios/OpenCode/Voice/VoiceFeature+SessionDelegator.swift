import ComposableArchitecture
import Foundation
import OSLog

extension VoiceFeature.State {
  var hasActiveSessionDelegatorTurn: Bool {
    usesSessionDelegator && sessionDelegator.hasActiveTurns
  }

  func tracksSessionDelegatorTools(in sessionID: String) -> Bool {
    usesSessionDelegator && !phase.isTerminal && sessionDelegator.tracksTools(in: sessionID)
  }

  /// The session this call's delegator steers, or will on its first turn,
  /// when it isn't the call's own: Share Screen with Agents opens a socket in
  /// its directory too.
  var sessionDelegatorElsewhereID: String? {
    guard usesSessionDelegator, !phase.isTerminal else { return nil }
    let serverScopeKey = VoiceDelegatorWorkspace.serverID(target.server)
    let id: String? = if let active = sessionDelegator.activeSessionID {
      active
    } else {
      switch voiceDelegatorChoice {
      case .automaticSession: voiceDelegatorSessionIDs[serverScopeKey]
      case let .pickedSession(picked): picked.serverID == serverScopeKey ? picked.sessionID : nil
      case .viewedSession, .builtIn: nil
      }
    }
    guard let id, id != target.sessionID, !sessionDelegator.deletedSessionIDs.contains(id) else { return nil }
    return id
  }
}

extension VoiceFeature {
  func delegateToSessionDelegator(
    _ state: inout State,
    callID: String,
    rawFraming: String?
  ) -> Effect<Action> {
    let isVerify = callID.hasPrefix("client_verify_")
    let capture = isVerify ? .empty : state.tail.capture()
    let promisedClaim = isVerify ? rawFraming?.trimmingCharacters(in: .whitespacesAndNewlines)
      : (callID.hasPrefix("client_claim_") ? VoiceHandoff.framing(rawFraming) : nil)
    let request = capture.userText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !request.isEmpty || promisedClaim?.isEmpty == false else {
      state.tail.release(capture)
      return completeFunction(
        callID: callID,
        output: VoiceHandoff.failure(VoiceHandoff.nothingNewToSend)
      )
    }

    let choice = state.voiceDelegatorChoice
    if choice == .viewedSession, state.isOnDraft, state.sessionDelegator.creatingViewedDraft {
      state.tail.release(capture)
      return completeFunction(
        callID: callID,
        output: VoiceHandoff.failure("The new session is still starting. Say that again in a moment.")
      )
    }

    let server = state.target.server
    let serverScopeKey = VoiceDelegatorWorkspace.serverID(server)
    let cachedAutomatic = state.voiceDelegatorSessionIDs[serverScopeKey]

    var knownSessionID: String?
    var createsViewedDraft = false
    switch choice {
    case .builtIn:
      break
    case let .pickedSession(picked):
      if picked.serverID == serverScopeKey {
        knownSessionID = picked.sessionID
      }
    case .viewedSession:
      if let id = state.target.sessionID {
        knownSessionID = id
      } else {
        createsViewedDraft = true
        state.sessionDelegator.creatingViewedDraft = true
      }
    case .automaticSession:
      if let cachedAutomatic, !state.sessionDelegator.deletedSessionIDs.contains(cachedAutomatic) {
        knownSessionID = cachedAutomatic
      }
    }

    if let knownSessionID {
      state.sessionDelegator.activeSessionID = knownSessionID
    }

    let turnNow = state.replyWatch.userTurns
    state.sessionDelegator.turns.append(
      VoiceSessionDelegator.State.Turn(
        callID: callID,
        capture: capture,
        promisedClaim: promisedClaim,
        sessionID: knownSessionID,
        createsViewedDraft: createsViewedDraft,
        saidTurn: turnNow
      )
    )
    state.delegatorWork.append(callID)
    _ = state.replyWatch.step(.delegatorStarted(requestID: callID))

    return startPendingSessionDelegatorAdmissions(&state)
  }

  private func startPendingSessionDelegatorAdmissions(
    _ state: inout State,
    coalesceReleasedIntoFirstWaiting: Bool = false
  ) -> Effect<Action> {
    guard !state.phase.isTerminal else { return .none }
    let serverScopeKey = VoiceDelegatorWorkspace.serverID(state.target.server)
    let cachedAutomatic = state.voiceDelegatorSessionIDs[serverScopeKey]
    var coalesced = false
    var effects: [Effect<Action>] = []

    for index in state.sessionDelegator.turns.indices {
      guard state.sessionDelegator.turns[index].promptID == nil,
            !state.sessionDelegator.turns[index].admitting
      else { continue }

      if state.sessionDelegator.turns[index].sessionID == nil {
        switch state.voiceDelegatorChoice {
        case .automaticSession:
          if let cachedAutomatic, !state.sessionDelegator.deletedSessionIDs.contains(cachedAutomatic) {
            state.sessionDelegator.turns[index].sessionID = cachedAutomatic
          }
        case .viewedSession:
          if let id = state.target.sessionID {
            state.sessionDelegator.turns[index].sessionID = id
            state.sessionDelegator.turns[index].createsViewedDraft = false
          }
        case .builtIn, .pickedSession:
          break
        }
      }

      let targetSessionID = state.sessionDelegator.turns[index].sessionID
      let blockedByEarlierAdmission = (0..<index).contains { earlier in
        let previous = state.sessionDelegator.turns[earlier]
        guard previous.promptID == nil, previous.admitting else { return false }
        guard let prevSession = previous.sessionID, let nextSession = targetSessionID else {
          return true
        }
        return prevSession == nextSession
      }
      guard !blockedByEarlierAdmission else { continue }

      if coalesceReleasedIntoFirstWaiting, !coalesced, !state.sessionDelegator.turns[index].callID.hasPrefix("client_verify_") {
        coalesced = true
        let previousCapture = state.sessionDelegator.turns[index].capture
        state.tail.release(previousCapture)
        let mergedCapture = state.tail.capture()
        if !mergedCapture.lines.isEmpty {
          state.sessionDelegator.turns[index].capture = mergedCapture
        } else {
          state.sessionDelegator.turns[index].capture = previousCapture
        }
      }

      effects.append(startSessionDelegatorAdmission(&state, at: index))
    }

    return effects.isEmpty ? .none : .merge(effects)
  }

  private func startSessionDelegatorAdmission(
    _ state: inout State,
    at index: Int
  ) -> Effect<Action> {
    let callID = state.sessionDelegator.turns[index].callID
    let capture = state.sessionDelegator.turns[index].capture
    let promisedClaim = state.sessionDelegator.turns[index].promisedClaim
    let choice = state.voiceDelegatorChoice
    let server = state.target.server
    let serverScopeKey = VoiceDelegatorWorkspace.serverID(server)
    let cachedAutomatic = state.voiceDelegatorSessionIDs[serverScopeKey]

    var provisionalAutomaticID: String?
    var draftSessionID: String?
    switch choice {
    case .automaticSession:
      if state.sessionDelegator.turns[index].sessionID == nil {
        let minted = serverID.sessionID()
        provisionalAutomaticID = minted
        state.sessionDelegator.turns[index].provisionalSessionID = minted
        state.sessionDelegator.provisionalSessionIDs.insert(minted)
      }
    case .viewedSession:
      if state.isOnDraft {
        let minted = state.draftSessionID ?? serverID.sessionID()
        draftSessionID = minted
        state.sessionDelegator.turns[index].provisionalSessionID = minted
        state.sessionDelegator.provisionalSessionIDs.insert(minted)
      }
    case .builtIn, .pickedSession:
      break
    }

    let messageID = serverID.messageID()
    state.sessionDelegator.turns[index].admitting = true
    if let knownSessionID = state.sessionDelegator.turns[index].sessionID {
      state.sessionDelegator.activeSessionID = knownSessionID
    }

    let viewing = state.viewingSession(at: now)
    let contextLine = VoiceSessionDelegator.formatContextLine(
      viewing: viewing,
      needsInput: state.targetNeedsInput,
      draftDirectory: state.target.directory,
      screen: state.screenVisibility
    )
    let explained = state.explainedSessionIDs(at: now)
    let recorder = voiceCallLog.recorder
    let log = state.callLogID
    if let recorder, let log {
      recorder.span(log, track: .delegator, spanID: "sdel-\(callID)", label: "Sending to OpenCode session")
    }
    let delegatorClient = voiceSessionDelegator
    let outbox = promptOutbox
    let serverPersistenceID = server.persistenceID
    let targetDirectory = state.target.directory
    let draftModel = state.isOnDraft ? state.pendingModel : nil
    let preferredVoiceModel = state.pendingModel
    let lastContextBySession = state.sessionDelegator.lastContextBySession
    let deletedSessionIDs = state.sessionDelegator.deletedSessionIDs

    let provisionalAutomaticIDSnapshot = provisionalAutomaticID
    let draftSessionIDSnapshot = draftSessionID

    return .run { send in
      let send = await send.leavingRetryScope
      let submission = VoiceSessionDelegator.Submission(
        server: server,
        choice: choice,
        viewing: viewing,
        draftDirectory: targetDirectory,
        draftModel: draftModel,
        draftSessionID: draftSessionIDSnapshot,
        preferredVoiceModel: preferredVoiceModel,
        cachedAutomaticSessionID: cachedAutomatic,
        provisionalAutomaticSessionID: provisionalAutomaticIDSnapshot,
        messageID: messageID,
        deltaLines: VoiceSessionDelegator.formatDeltaLines(capture.lines),
        promisedClaim: promisedClaim,
        contextLine: contextLine,
        lastContextBySession: lastContextBySession,
        explainedSessionIDs: explained,
        deletedSessionIDs: deletedSessionIDs,
        onAutomaticSessionResolved: { resolvedScopeKey, resolvedSessionID, created in
          await send(
            .sessionDelegatorAutomaticResolved(
              callID: callID,
              serverScopeKey: resolvedScopeKey,
              sessionID: resolvedSessionID,
              created: created
            )
          )
        }
      )
      let admission: VoiceSessionDelegator.Admission
      do throws(OpenCodeClientError) {
        admission = try await delegatorClient.submit(submission)
      } catch {
        guard !Task.isCancelled else { return }
        await send(.sessionDelegatorAdmissionFailed(callID: callID, error))
        return
      }
      await Self.recordAdmission(
        SessionFeature.PendingPrompt(
          messageID: admission.promptID,
          text: admission.promptText,
          attachments: [],
          requestEpoch: 0
        ),
        sessionID: admission.sessionID,
        serverKey: serverPersistenceID,
        outbox: outbox,
        send: send
      )
      guard !Task.isCancelled else { return }
      await send(.sessionDelegatorAdmitted(callID: callID, admission))
    }
    .cancellable(id: CancelID.workAdmission(callID), cancelInFlight: true)
  }

  func reduceSessionDelegatorAutomaticResolved(
    _ state: inout State,
    callID: String,
    serverScopeKey: String,
    sessionID: String,
    created: OpenCodeSession?
  ) -> Effect<Action> {
    guard !state.sessionDelegator.deletedSessionIDs.contains(sessionID) else { return .none }
    if state.voiceDelegatorSessionIDs[serverScopeKey] != sessionID {
      state.$voiceDelegatorSessionIDs.withLock { $0[serverScopeKey] = sessionID }
    }
    var shouldReportCreated = created != nil
    if let index = state.sessionDelegator.turns.firstIndex(where: { $0.callID == callID }) {
      state.sessionDelegator.turns[index].sessionID = sessionID
      state.sessionDelegator.turns[index].title = VoiceSessionDelegator.voiceSessionTitle
      if created != nil {
        if state.sessionDelegator.turns[index].reportedCreatedAutomatic {
          shouldReportCreated = false
        } else {
          state.sessionDelegator.turns[index].reportedCreatedAutomatic = true
        }
      }
    }
    if state.sessionDelegator.activeSessionID == nil {
      state.sessionDelegator.activeSessionID = sessionID
    }
    if shouldReportCreated, let created {
      return .send(.delegate(.delegatorSessionCreated(created)))
    }
    return .none
  }

  func reduceSessionDelegatorAdmitted(
    _ state: inout State,
    callID: String,
    admission: VoiceSessionDelegator.Admission
  ) -> Effect<Action> {
    guard let index = state.sessionDelegator.turns.firstIndex(where: { $0.callID == callID }) else {
      return .none
    }
    if let provisionalID = state.sessionDelegator.turns[index].provisionalSessionID {
      state.sessionDelegator.provisionalSessionIDs.remove(provisionalID)
      state.sessionDelegator.turns[index].provisionalSessionID = nil
    }
    state.sessionDelegator.turns[index].admitting = false
    state.sessionDelegator.turns[index].createsViewedDraft = false

    let serverScopeKey = VoiceDelegatorWorkspace.serverID(state.target.server)
    if let cachedID = admission.cachedAutomaticSessionID {
      if state.voiceDelegatorSessionIDs[serverScopeKey] != cachedID {
        state.$voiceDelegatorSessionIDs.withLock { $0[serverScopeKey] = cachedID }
      }
    } else if admission.clearedStaleAutomaticCache,
              state.voiceDelegatorSessionIDs[serverScopeKey] != nil {
      state.$voiceDelegatorSessionIDs.withLock { $0.removeValue(forKey: serverScopeKey) }
    }

    state.tail.accept(state.sessionDelegator.turns[index].capture)
    state.sessionDelegator.lastContextBySession[admission.sessionID] = admission.contextLine
    if admission.explained {
      state.recordHandoff(sessionID: admission.sessionID, at: now)
    }

    let alreadyReportedAutomatic = state.sessionDelegator.turns[index].reportedCreatedAutomatic
    state.sessionDelegator.turns[index].sessionID = admission.sessionID
    state.sessionDelegator.turns[index].title = admission.title
    state.sessionDelegator.turns[index].promptID = admission.promptID
    state.sessionDelegator.activeSessionID = admission.sessionID
    state.sessionDelegator.creatingViewedDraft = state.sessionDelegator.turns.contains {
      $0.createsViewedDraft && $0.promptID == nil
    }

    var watchEffects: [ReplyWatch.Effect] = []
    var effects: [Effect<Action>] = []

    // Supersede any earlier admitted delegation steered into the same session so
    // only the latest delegation speaks when the combined run settles.
    for earlier in 0..<index {
      guard state.sessionDelegator.turns[earlier].sessionID == admission.sessionID,
            let oldPromptID = state.sessionDelegator.turns[earlier].promptID,
            !state.sessionDelegator.turns[earlier].superseded
      else { continue }
      let supersededID = state.sessionDelegator.turns[earlier].callID
      state.sessionDelegator.turns[earlier].superseded = true
      state.delegatorWork.removeAll { $0 == supersededID }
      watchEffects += state.replyWatch.step(.superseded(promptID: oldPromptID))
      watchEffects += state.replyWatch.step(.delegatorFinished(requestID: supersededID, spoken: nil))
      effects.append(.run { _ in await voiceCall.closeDelegation(supersededID, .superseded) })
    }

    let supersededByLaterTurn = ((index + 1)..<state.sessionDelegator.turns.count).contains { later in
      state.sessionDelegator.turns[later].sessionID == admission.sessionID
        && state.sessionDelegator.turns[later].promptID != nil
    }
    if supersededByLaterTurn {
      state.sessionDelegator.turns[index].superseded = true
      state.delegatorWork.removeAll { $0 == callID }
      watchEffects += state.replyWatch.step(.delegatorFinished(requestID: callID, spoken: nil))
      effects.append(.run { _ in await voiceCall.closeDelegation(callID, .superseded) })
    } else {
      watchEffects += state.replyWatch.step(
        .delegatorWaiting(sessionID: admission.sessionID, requestID: callID, isWaiting: true)
      )
      var prompt = ReplyWatch.Prompt(
        promptID: admission.promptID,
        sessionID: admission.sessionID,
        title: admission.title
      )
      prompt.saidTurn = state.sessionDelegator.turns[index].saidTurn
      watchEffects += state.replyWatch.step(.sent([prompt]))
      // A follow-up steered into a run already working says what it's doing.
      if let caption = state.sessionDelegator.progressCaption(in: admission.sessionID) {
        effects.append(noteProgressActivity(callID: callID, caption: caption))
      }
    }

    if let createdDraft = admission.createdViewedDraft, state.isOnDraft, !state.phase.isTerminal {
      state.adoptDraftSession(createdDraft)
      effects.append(.send(.delegate(.sessionCreated(createdDraft))))
      effects.append(updateAttachedInstructions(state))
    }
    if let model = admission.appliedDraftModel {
      effects.append(.send(.pendingModelApplied(sessionID: admission.sessionID, model)))
    }
    if let createdVoice = admission.createdAutomaticVoice, !alreadyReportedAutomatic {
      effects.append(.send(.delegate(.delegatorSessionCreated(createdVoice))))
    }

    if let recorder = voiceCallLog.recorder, let log = state.callLogID {
      recorder.span(
        log,
        track: .delegator,
        spanID: "sdel-\(callID)",
        detail: "\(admission.sessionID) · \(admission.promptID)",
        end: true
      )
    }
    AppLog.voice.info("Session delegator admitted: session=\(admission.sessionID) prompt=\(admission.promptID)")

    effects.insert(settleSessionDelegatorTurns(&state, initialWatchEffects: watchEffects), at: 0)
    effects.append(startPendingSessionDelegatorAdmissions(&state))
    return .merge(effects)
  }

  func reduceSessionDelegatorAdmissionFailed(
    _ state: inout State,
    callID: String,
    error: OpenCodeClientError
  ) -> Effect<Action> {
    guard let index = state.sessionDelegator.turns.firstIndex(where: { $0.callID == callID }) else {
      return .none
    }
    let turn = state.sessionDelegator.turns.remove(at: index)
    if let provisionalID = turn.provisionalSessionID {
      state.sessionDelegator.provisionalSessionIDs.remove(provisionalID)
    }
    state.sessionDelegator.creatingViewedDraft = state.sessionDelegator.turns.contains {
      $0.createsViewedDraft && $0.promptID == nil
    }
    if error.statusCode == 404, let sessionID = turn.sessionID {
      state.sessionDelegator.deletedSessionIDs.insert(sessionID)
    }
    state.tail.release(turn.capture)
    state.delegatorWork.removeAll { $0 == callID }

    let nextAdmissions = startPendingSessionDelegatorAdmissions(
      &state,
      coalesceReleasedIntoFirstWaiting: true
    )

    if !state.sessionDelegator.hasActiveTurns {
      state.sessionDelegator.activeSessionID = nil
      state.sessionDelegator.clearRunningTools()
    }
    if let recorder = voiceCallLog.recorder, let log = state.callLogID {
      recorder.span(log, track: .delegator, spanID: "sdel-\(callID)", detail: error.message, end: true, failed: true)
    }
    AppLog.voice.error("Session delegator admission failed: status=\(error.statusCode ?? 0)")
    let watchEffects = state.replyWatch.step(.delegatorFinished(requestID: callID, spoken: nil))
    let failEffect = answerThenRelease(
      callID: callID,
      output: callID.hasPrefix("client_verify_") ? "" : VoiceHandoff.failure(error.message),
      watchEffects,
      state: state
    )
    return .merge(failEffect, nextAdmissions)
  }

  /// Settles any OpenCode Session Delegator turns whose `ReplyWatch` prompts
  /// have now resolved, speaking their cleaned reply on `callID` and releasing
  /// any other watched sessions' notices behind it.
  func settleSessionDelegatorTurns(
    _ state: inout State,
    initialWatchEffects: [ReplyWatch.Effect]
  ) -> Effect<Action> {
    guard state.usesSessionDelegator, !state.sessionDelegator.turns.isEmpty else {
      return runReplyWatch(initialWatchEffects, state: state)
    }

    var remainingWatchEffects = initialWatchEffects
    var completionEffects: [Effect<Action>] = []

    while let turn = state.sessionDelegator.turns.first(where: { turn in
      guard !turn.superseded, let promptID = turn.promptID else { return false }
      return state.replyWatch.resolvedPromptIDs.contains(promptID)
    }), let promptID = turn.promptID, let sessionID = turn.sessionID {
      let noticeOutcome = (state.replyWatch.deferredNotices + state.replyWatch.connectingNotices)
        .first(where: { $0.promptIDs.contains(promptID) })?
        .outcome
      let outcome = noticeOutcome
        ?? state.replyWatch.completed.last(where: { $0.promptID == promptID })?.outcome
        ?? .finishedWithoutText

      let coveredPromptIDs = state.sessionDelegator.turns.compactMap { candidate -> String? in
        guard candidate.sessionID == sessionID,
              let id = candidate.promptID,
              state.replyWatch.resolvedPromptIDs.contains(id)
        else { return nil }
        return id
      }
      let coveredSet = Set(coveredPromptIDs)

      state.sessionDelegator.turns.removeAll { candidate in
        candidate.callID == turn.callID
          || (
            candidate.sessionID == sessionID
              && candidate.promptID != nil
              && (candidate.superseded || candidate.promptID.map(coveredSet.contains) == true)
          )
      }
      state.delegatorWork.removeAll { $0 == turn.callID }

      if !state.sessionDelegator.turns.contains(where: { $0.sessionID == sessionID && $0.promptID != nil }) {
        state.sessionDelegator.clearRunningTools(in: sessionID)
      }
      if !state.sessionDelegator.turns.contains(where: { $0.sessionID == sessionID }),
         state.sessionDelegator.activeSessionID == sessionID {
        state.sessionDelegator.activeSessionID = state.sessionDelegator.turns.last?.sessionID
      }

      remainingWatchEffects.removeAll { effect in
        switch effect {
        case let .announce(_, ids, _):
          return !ids.isEmpty && ids.allSatisfy(coveredSet.contains)
        case let .expireDeferral(key, _):
          return coveredSet.contains(key)
        default:
          return false
        }
      }

      var output: String
      var rawReply: String?
      var suppressionSpoken: String
      var abandonOnly: Bool

      switch outcome {
      case let .replied(raw):
        let spoken = VoiceSessionDelegator.spokenReply(from: raw)
        output = VoiceHandoff.completion(spoken)
        rawReply = raw
        suppressionSpoken = spoken.isEmpty ? "Done." : spoken
        abandonOnly = false
      case .finishedWithoutText:
        if turn.didSayInterim {
          output = ""
          rawReply = nil
          suppressionSpoken = "Done."
          abandonOnly = true
        } else {
          output = VoiceHandoff.completion("")
          rawReply = nil
          suppressionSpoken = "Done."
          abandonOnly = false
        }
      case let .replyUnreadable(message), let .failed(message), let .unreachable(message):
        output = VoiceHandoff.failure(message)
        rawReply = nil
        suppressionSpoken = message
        abandonOnly = false
      }
      if turn.callID.hasPrefix("client_verify_"), rawReply == nil || !VoiceActionClaim.correctsVoice(output) {
        output = ""
        rawReply = nil
        suppressionSpoken = "VERIFIED"
        abandonOnly = false
        state.replyWatch.removeCompleted(promptIDs: [promptID])
        remainingWatchEffects.removeAll { if case let .findBackgroundWork(_, id, _, _, _) = $0 { id == promptID } else { false } }
      }

      let releaseEffects = state.replyWatch.step(
        .delegatorAnswered(sessionID: sessionID, reply: rawReply, promptIDs: coveredPromptIDs, requestID: turn.callID)
      ) + state.replyWatch.step(
        .delegatorFinished(requestID: turn.callID, spoken: suppressionSpoken)
      )

      var ending: Effect<Action> = .none
      if state.endsAfterDelegation, state.phase == .live {
        state.endsAfterDelegation = false
        ending = beginEndingAfterGoodbye(&state, timeout: .seconds(8))
      }

      if turn.reconnectedMidTurn {
        let server = state.target.server
        let earliestPromptID = coveredPromptIDs.first ?? promptID
        completionEffects.append(
          reconcileDelegatorToolsFromREST(server: server, sessionID: sessionID, afterPromptID: earliestPromptID)
        )
      }

      if abandonOnly {
        let callID = turn.callID
        completionEffects.append(
          .merge(
            runReplyWatch(releaseEffects, state: state),
            .run { _ in await voiceCall.closeDelegation(callID, .coveredByInterimSpeech) },
            ending
          )
        )
      } else {
        completionEffects.append(
          .merge(
            answerThenRelease(callID: turn.callID, output: output, releaseEffects, state: state),
            ending
          )
        )
      }
    }

    let base = runReplyWatch(remainingWatchEffects, state: state)
    return completionEffects.isEmpty ? base : .merge([base] + completionEffects)
  }

  func reduceSessionDelegatorTools(
    _ state: inout State,
    sessionID: String,
    events: [OpenCodeLiveContentEvent]
  ) -> Effect<Action> {
    guard state.tracksSessionDelegatorTools(in: sessionID) else { return .none }
    let captionBefore = state.sessionDelegator.progressCaption(in: sessionID)
    var effects: [Effect<Action>] = []
    let recorder = voiceCallLog.recorder
    let log = state.callLogID
    for event in events {
      switch event {
      case let .toolInputStarted(_, toolID, name):
        state.sessionDelegator.toolNames[toolID] = name
        let label = VoiceSessionDelegator.toolCaption(name: name, input: nil)
        upsertRunningTool(&state, id: toolID, name: name, label: label, sessionID: sessionID)

      case let .toolCalled(_, toolID, input):
        let name = state.sessionDelegator.toolNames[toolID] ?? "tool"
        let label = VoiceSessionDelegator.toolCaption(name: name, input: input)
        upsertRunningTool(&state, id: toolID, name: name, label: label, sessionID: sessionID)
        if let recorder, let log {
          recorder.span(log, track: .tool, spanID: toolID, label: name)
          if let label { recorder.note(log, .marker, label) }
        }
        let code = input.object?["code"]?.string
        effects.append(.run { _ in
          @Dependency(\.voiceCallCues) var voiceCallCues
          voiceCallCues.toolCalled(name, code)
        })
        if let phoneEffect = VoiceSessionDelegator.parsePhoneToolEffect(toolID: toolID, name: name, input: input),
           state.sessionDelegator.appliedToolCallIDs.insert(toolID).inserted {
          effects.append(applyPhoneToolEffect(&state, phoneEffect, allowInterimSpeech: true))
        }

      case let .toolSucceeded(_, toolID, _, _):
        state.sessionDelegator.runningTools.removeAll { $0.id == toolID }
        state.sessionDelegator.toolNames.removeValue(forKey: toolID)
        if let recorder, let log {
          recorder.span(log, track: .tool, spanID: toolID, end: true)
        }

      case let .toolFailed(_, toolID, _, _, _, _):
        state.sessionDelegator.runningTools.removeAll { $0.id == toolID }
        state.sessionDelegator.toolNames.removeValue(forKey: toolID)
        if let recorder, let log {
          recorder.span(log, track: .tool, spanID: toolID, end: true, failed: true)
        }

      default:
        break
      }
    }
    let caption = state.sessionDelegator.progressCaption(in: sessionID)
    if caption != captionBefore, let callID = state.sessionDelegator.progressCallID(in: sessionID) {
      effects.append(noteProgressActivity(callID: callID, caption: caption))
    }
    return effects.isEmpty ? .none : .merge(effects)
  }

  func reduceSessionDelegatorStreamReconnected(_ state: inout State) -> Effect<Action> {
    guard state.hasActiveSessionDelegatorTurn else { return .none }
    var effects: [Effect<Action>] = []
    var seenSessions: Set<String> = []
    for index in state.sessionDelegator.turns.indices {
      state.sessionDelegator.turns[index].reconnectedMidTurn = true
      guard let sessionID = state.sessionDelegator.turns[index].sessionID,
            let promptID = state.sessionDelegator.turns[index].promptID,
            seenSessions.insert(sessionID).inserted
      else { continue }
      effects.append(
        reconcileDelegatorToolsFromREST(server: state.target.server, sessionID: sessionID, afterPromptID: promptID)
      )
    }
    return effects.isEmpty ? .none : .merge(effects)
  }

  func reduceSessionDelegatorReconciledTools(
    _ state: inout State,
    calls: [OpenCodeRunMessage.ToolCall]
  ) -> Effect<Action> {
    guard state.usesSessionDelegator, !state.phase.isTerminal else { return .none }
    let allowInterim = state.sessionDelegator.hasActiveTurns
    var effects: [Effect<Action>] = []
    for call in calls {
      guard let phoneEffect = VoiceSessionDelegator.parsePhoneToolEffect(
        toolID: call.id,
        name: call.name,
        input: call.input
      ),
      state.sessionDelegator.appliedToolCallIDs.insert(call.id).inserted
      else { continue }
      effects.append(applyPhoneToolEffect(&state, phoneEffect, allowInterimSpeech: allowInterim))
    }
    return effects.isEmpty ? .none : .merge(effects)
  }

  func reduceSessionDelegatorSessionDeleted(
    _ state: inout State,
    sessionID: String
  ) -> Effect<Action> {
    state.sessionDelegator.deletedSessionIDs.insert(sessionID)
    state.sessionDelegator.lastContextBySession.removeValue(forKey: sessionID)
    let serverScopeKey = VoiceDelegatorWorkspace.serverID(state.target.server)
    if state.voiceDelegatorSessionIDs[serverScopeKey] == sessionID {
      state.$voiceDelegatorSessionIDs.withLock { $0.removeValue(forKey: serverScopeKey) }
    }
    if state.sessionDelegator.activeSessionID == sessionID {
      state.sessionDelegator.activeSessionID = nil
    }
    state.sessionDelegator.clearRunningTools(in: sessionID)

    let affected = state.sessionDelegator.turns.filter { $0.sessionID == sessionID }
    guard !affected.isEmpty else { return .none }
    state.sessionDelegator.turns.removeAll { $0.sessionID == sessionID }
    for turn in affected.reversed() where turn.promptID == nil {
      if let provisionalID = turn.provisionalSessionID {
        state.sessionDelegator.provisionalSessionIDs.remove(provisionalID)
      }
      state.tail.release(turn.capture)
    }
    state.sessionDelegator.creatingViewedDraft = state.sessionDelegator.turns.contains {
      $0.createsViewedDraft && $0.promptID == nil
    }

    var watchEffects: [ReplyWatch.Effect] = []
    var effects: [Effect<Action>] = []

    for turn in affected {
      state.delegatorWork.removeAll { $0 == turn.callID }
      effects.append(.cancel(id: CancelID.workAdmission(turn.callID)))
      effects.append(.cancel(id: CancelID.workCall(turn.callID)))
      if let promptID = turn.promptID {
        watchEffects += state.replyWatch.step(
          .waitFailed(promptID: promptID, .failed("The delegator session was deleted."))
        )
      }
      if turn.superseded {
        watchEffects += state.replyWatch.step(.delegatorFinished(requestID: turn.callID, spoken: nil))
        let callID = turn.callID
        effects.append(.run { _ in await voiceCall.closeDelegation(callID, .superseded) })
      } else {
        let promptIDs = turn.promptID.map { [$0] } ?? []
        let release = watchEffects
          + state.replyWatch.step(
            .delegatorAnswered(sessionID: sessionID, reply: nil, promptIDs: promptIDs, requestID: turn.callID)
          )
          + state.replyWatch.step(
            .delegatorFinished(requestID: turn.callID, spoken: "The delegator session was deleted.")
          )
        watchEffects = []
        effects.append(
          answerThenRelease(
            callID: turn.callID,
            output: VoiceHandoff.failure("The delegator session was deleted."),
            release,
            state: state
          )
        )
      }
    }
    if !watchEffects.isEmpty {
      effects.insert(runReplyWatch(watchEffects, state: state), at: 0)
    }
    effects.append(startPendingSessionDelegatorAdmissions(&state))
    return .merge(effects)
  }

  private func applyPhoneToolEffect(
    _ state: inout State,
    _ effect: VoiceSessionDelegator.PhoneToolEffect,
    allowInterimSpeech: Bool
  ) -> Effect<Action> {
    AppLog.voice.info("Applying ios_voice tool effect")
    let server = state.target.server
    switch effect {
    case let .openSession(targetID, toolID):
      return .send(.delegate(.openSessionRequested(toolID: toolID, targetID: targetID)))

    case let .pinSession(targetID, pinned):
      return .run { send in
        guard let session = try? await openCodeClient.getSession(server, targetID),
              !Task.isCancelled
        else { return }
        await send(.delegatorPinned(session, pinned))
      }
      .cancellable(id: CancelID.callScope)

    case let .watchSession(toolID, targetID, note):
      let saidTurn = state.replyWatch.userTurns
      return .run { send in
        let session = try? await openCodeClient.getSession(server, targetID)
        guard !Task.isCancelled else { return }
        let title = session.flatMap { VoiceFeature.State.usableTitle($0.title) } ?? "Session"
        var prompt = ReplyWatch.Prompt(
          promptID: "watch-\(toolID)",
          sessionID: targetID,
          title: title,
          topic: note
        )
        prompt.saidTurn = saidTurn
        prompt.readsLatestSessionReply = true
        await send(.replyWatch(.sent([prompt])))
      }
      .cancellable(id: CancelID.callScope)

    case let .say(text):
      guard allowInterimSpeech else { return .none }
      var spokeFor: String?
      if let activeIndex = state.sessionDelegator.turns.lastIndex(where: { $0.promptID != nil && !$0.superseded })
        ?? state.sessionDelegator.turns.indices.last {
        state.sessionDelegator.turns[activeIndex].didSayInterim = true
        spokeFor = state.sessionDelegator.turns[activeIndex].callID
      }
      let instruction = VoiceSessionDelegator.interimSpeechInstruction(text)
      return .run { [spokeFor] _ in
        guard !Task.isCancelled else { return }
        // The delegator gave its own status: no "still working" line on top.
        if let spokeFor { await voiceCall.stopProgressLine(spokeFor) }
        await voiceCall.announce(instruction)
      }
      .cancellable(id: CancelID.callScope)

    case .endCall:
      if state.sessionDelegator.hasActiveTurns {
        state.endsAfterDelegation = true
        return .none
      }
      guard state.phase == .live else { return .none }
      return beginEndingAfterGoodbye(&state, timeout: .seconds(8))
    }
  }

  private func reconcileDelegatorToolsFromREST(
    server: OpenCodeServer,
    sessionID: String,
    afterPromptID: String
  ) -> Effect<Action> {
    .run { send in
      var messages: [OpenCodeRunMessage] = []
      var cursor: String?
      for _ in 0..<VoiceWorkClient.backgroundSearchPages {
        guard !Task.isCancelled,
              let page = try? await openCodeClient.runMessages(server, sessionID, cursor),
              !Task.isCancelled
        else { return }
        messages = page.messages + messages
        if messages.contains(where: { $0.id == afterPromptID }) {
          break
        }
        guard let next = page.next else { break }
        cursor = next
      }
      guard let anchor = messages.firstIndex(where: { $0.id == afterPromptID }) else { return }
      let calls = messages[(anchor + 1)...].flatMap(\.toolCalls)
      guard !calls.isEmpty, !Task.isCancelled else { return }
      await send(.sessionDelegatorReconciledTools(calls))
    }
    .cancellable(id: CancelID.callScope)
  }

  /// Tells the call what a delegation's work is running, for its spoken
  /// "still working" line.
  private func noteProgressActivity(callID: String, caption: String?) -> Effect<Action> {
    let activity = caption.flatMap(VoiceProgressLine.activity(caption:))
    return .run { _ in
      guard !Task.isCancelled else { return }
      await voiceCall.noteProgressActivity(callID, activity)
    }
    .cancellable(id: CancelID.callScope)
  }

  private func upsertRunningTool(
    _ state: inout State,
    id: String,
    name: String,
    label: String?,
    sessionID: String
  ) {
    if let index = state.sessionDelegator.runningTools.firstIndex(where: { $0.id == id }) {
      state.sessionDelegator.runningTools[index].name = name
      state.sessionDelegator.runningTools[index].label = label
    } else {
      state.sessionDelegator.runningTools.append(.init(id: id, name: name, label: label, sessionID: sessionID))
    }
  }
}
