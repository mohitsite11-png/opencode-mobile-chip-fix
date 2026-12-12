import Foundation

extension LiveCallCoordinator {
  func handle(_ event: LiveServerEvent, socket id: Int) async {
    if standby?.id == id {
      switch event {
      case let .sessionStarted(_, expiresAt):
        standby?.ready = true
        standby?.expiresAt = expiresAt
        await swapToStandby()
      case .sessionClosed:
        await discardStandby()
      case let .error(error) where error.disposition != .harmless:
        await discardStandby()
      default:
        break
      }
      return
    }
    guard active?.id == id else { return }

    switch event {
    case let .sessionStarted(_, expiresAt):
      await noteSessionConfirmed(expiresAt: expiresAt)
      if let active { await attached(active) }

    case let .inputTranscriptDelta(delta, startMilliseconds, endMilliseconds):
      guard !delta.isEmpty else { return }
      quietGate.noteUserSpoke(at: clock.now())
      if Self.hasWords(delta) {
        lastUserWordsAt = clock.now()
        resumeUserWordWaiters()
        // Words spoken before the reply started, transcribed after it.
        if let start = startMilliseconds, let replyStart = currentAssistantUtterance?.startMilliseconds, start < replyStart {
          currentAssistantUtterance?.userWordsBefore = lastUserWordsAt
        } else {
          unbackedOutcomeTask?.cancel()
          unbackedOutcomeTask = nil
        }
      }
      // GPT-Live is full duplex: user speech and assistant speech can overlap.
      // A transcript fragment alone never cuts assistant playback (a
      // backchannel, or words from before the reply, mustn't); the user
      // talking over it on the microphone does (`yieldIfUserTalksOver`).
      await yieldIfUserTalksOver(at: clock.now())
      if let utterance = currentUserUtterance {
        if let previousEnd = utterance.endMilliseconds, let start = startMilliseconds {
          let gap = start - previousEnd
          let maxGap = utterance.delegated ? 200 : 2_500
          if gap < 0 || gap > maxGap {
            currentUserUtterance = nil
          }
        } else if utterance.delegated {
          currentUserUtterance = nil
        }
      }
      if currentUserUtterance == nil {
        // A new turn: a delegation still waiting goes first, so its request
        // is only what was said before it.
        flushAcknowledgements()
        let utteranceID = "live-u-\(nextUserUtteranceNumber)"
        nextUserUtteranceNumber += 1
        currentUserUtterance = Utterance(id: utteranceID, rawText: "", startMilliseconds: startMilliseconds, endMilliseconds: endMilliseconds)
      }
      currentUserUtterance?.rawText += delta
      if let endMilliseconds { currentUserUtterance?.endMilliseconds = endMilliseconds }
      if let utterance = currentUserUtterance {
        let trimmed = utterance.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          upsertTurn(id: utterance.id, role: .user, text: trimmed)
          continuation?.yield(.userTranscript(itemID: utterance.id, text: trimmed, final: true))
        }
      }
      // If a delegation is waiting in its settle window, extend it so trailing
      // fragments of the user's sentence land before the prompt is assembled.
      if !pendingDelegationTasks.isEmpty, timing.liveDelegationSettle > .zero {
        for delegationID in Array(pendingDelegationTasks.keys) {
          scheduleDelegation(id: delegationID)
        }
      }

    case let .outputTranscriptDelta(delta, startMilliseconds, endMilliseconds):
      // Speech the user talked over isn't heard, so it isn't shown either.
      guard !delta.isEmpty, !droppingAssistantSpeech else { return }
      noteAssistantSpeech(assistantAudioPlaying)
      if let utterance = currentAssistantUtterance,
         let previousEnd = utterance.endMilliseconds,
         let start = startMilliseconds,
         start - previousEnd >= 1_200 {
        settleAssistantUtterance()
      }
      if currentAssistantUtterance == nil {
        // The assistant is now answering: any earlier delegated user utterance
        // is complete, so subsequent user speech starts a fresh caption.
        if currentUserUtterance?.delegated == true {
          currentUserUtterance = nil
        }
        let utteranceID = "live-a-\(nextAssistantUtteranceNumber)"
        nextAssistantUtteranceNumber += 1
        currentAssistantUtterance = Utterance(
          id: utteranceID, rawText: "", startMilliseconds: startMilliseconds, endMilliseconds: endMilliseconds,
          userWordsBefore: lastUserWordsAt
        )
      }
      currentAssistantUtterance?.rawText += delta
      if let endMilliseconds { currentAssistantUtterance?.endMilliseconds = endMilliseconds }
      if let utterance = currentAssistantUtterance {
        continuation?.yield(.assistantDelta(itemID: utterance.id, delta: delta))
        acknowledgementProgressed(utterance)
      }
      scheduleAssistantSettle()

    case let .outputAudio(pcm, _, _):
      // Nothing plays while another app holds the audio, and a 16-bit PCM
      // sample is 2 bytes: don't mark assistant audio as playing for a 0-frame
      // buffer or a paused engine that won't drain.
      guard pcm.count >= 2, !audioInterrupted else { return }
      let isSpeech = PCM.hasSpeechEnergy(pcm)
      if droppingAssistantSpeech {
        // GPT-Live talks on after the user cut in: drop the rest of it, and
        // play again once its stream goes quiet.
        if isSpeech {
          droppedQuietMilliseconds = 0
        } else {
          droppedQuietMilliseconds += max(1, pcm.count / 2 * 1_000 / Int(PCM.sampleRate))
          if droppedQuietMilliseconds >= Self.droppedSpeechEndsAfterMilliseconds { droppingAssistantSpeech = false }
        }
        return
      }
      if isSpeech {
        speechAudioHangover = Self.speechHangoverMilliseconds
        assistantAudioPlaying = true
        noteAssistantSpeech(true, frame: true)
        await audio?.enqueue(pcm, currentAssistantUtterance?.id)
      } else if speechAudioHangover > 0 {
        speechAudioHangover -= max(1, pcm.count / 2 * 1_000 / Int(PCM.sampleRate))
        await audio?.enqueue(pcm, currentAssistantUtterance?.id)
      }

    case let .delegationCreated(delegationID, target, offsetMilliseconds):
      let isServer = target == "responses" && delegatesToResponses
      guard !delegationID.isEmpty, target == "client" || target.isEmpty || isServer else { return }
      guard seenDelegationIDs.insert(delegationID).inserted else { return }
      if isServer {
        serverDelegationIDs.insert(delegationID)
        serverDelegations[delegationID] = ServerDelegation(socketID: id)
      }
      lastDelegationCreatedAt = clock.now()
      unbackedClaimTask?.cancel()
      unbackedClaimTask = nil
      delegationOffsets[delegationID] = offsetMilliseconds
      if timing.liveDelegationSettle > .zero {
        scheduleDelegation(id: delegationID)
      } else {
        delegationSettled(id: delegationID)
      }

    case let .sessionClosed(reason, _):
      switch reason {
      case .closeRequested:
        await finish(error: nil)
      case .expired:
        await socketLost(id, .expired(reason.rawValue))
      case .connectionLost, .remoteHangup:
        await socketLost(id, .closed(RealtimeClientError.closed("Session closed (\(reason.rawValue))")))
      case .content:
        continuation?.yield(.serviceError("A safety filter ended the voice call."))
        await finish(error: RealtimeClientError.closed("A safety filter ended the voice call."))
      case let .other(raw):
        await socketLost(id, .closed(RealtimeClientError.closed("Session closed (\(raw))")))
      }

    case let .error(error) where delegatesToResponses && error.code == "responses_validation_failed":
      // The session stays open with the settings it has (`live-delegation.md`).
      voiceLog.error("GPT-Live refused the Responses delegation settings")
      callLogMarker("The voice service refused the delegator’s settings: \(error.message)")

    case let .error(error):
      switch error.disposition {
      case .harmless:
        if error.cutsOffOutputAudio, assistantAudioPlaying || currentAssistantUtterance != nil {
          settleAssistantUtterance(cutOff: true)
          assistantAudioPlaying = false
          noteAssistantSpeech(false)
          speechAudioHangover = 0
          _ = await audio?.flush()
          continuation?.yield(.assistantPlaybackFinished)
        }
        voiceLog.debug("GPT-Live error ignored: \(error.code ?? "no code")")
      case .sessionExpired:
        await socketLost(id, .expired(error.code ?? error.message))
      case .fatal:
        continuation?.yield(.serviceError(error.message))
        await finish(error: RealtimeClientError.closed(error.message))
      }

    case let .responseEvent(delegationID, event):
      handleResponseEvent(delegationID: delegationID, event)

    case let .linkQuality(poor):
      setLinkPoor(poor)

    case .inputAudioMuted, .inputAudioUnmuted, .contextAppended, .usageUpdated, .ignored:
      break
    }
  }

  private func scheduleDelegation(id delegationID: String) {
    pendingDelegationTasks[delegationID]?.cancel()
    let settled = clock.deadline(after: timing.liveDelegationSettle)
    pendingDelegationTasks[delegationID] = Task { [weak self, clock] in
      try? await clock.sleep(until: settled)
      guard !Task.isCancelled else { return }
      await self?.delegationSettled(id: delegationID)
    }
  }

  /// The user's words are in; wait briefly for the acknowledgement to label it.
  private func delegationSettled(id delegationID: String) {
    pendingDelegationTasks.removeValue(forKey: delegationID)
    let offset = delegationOffsets.removeValue(forKey: delegationID)
    guard continuation != nil else { return }
    // Keep `currentUserUtterance` open until the assistant speaks or a pause
    // separates turns, so late `session.input_transcript.delta` chunks update
    // the same caption in place instead of splitting into a new fragment.
    currentUserUtterance?.delegated = true
    // The request's words end here: later ones may be the user asking again.
    let now = clock.now()
    lastDelegatedAt = now
    startProgressLine(delegationID, at: now)
    // One waits at a time, so delegations go out in the order they were made.
    flushAcknowledgements()
    if serverDelegationIDs.contains(delegationID) {
      serverDelegationSettledAt[delegationID] = now
      // Its backend took the request from the conversation, so there's no
      // acknowledgement to label it with.
      continuation?.yield(.serverDelegation(callID: delegationID))
      return
    }
    let wait = timing.liveAcknowledgementWait
    guard wait > .zero else {
      emitDelegation(id: delegationID, acknowledgement: nil, settledAt: now)
      return
    }
    var acknowledgement = Acknowledgement(offset: offset, settledAt: now)
    let timeout = now + wait
    acknowledgement.deadline = Task { [weak self, clock] in
      try? await clock.sleep(until: timeout)
      guard !Task.isCancelled else { return }
      await self?.acknowledgementTimedOut(id: delegationID)
    }
    acknowledgements[delegationID] = acknowledgement
    // It may have started during the settle.
    if let utterance = currentAssistantUtterance { acknowledgementProgressed(utterance) }
  }

  /// The acknowledgement is the first reply to start at or after the
  /// delegation; it labels the delegation once its sentence ends.
  private func acknowledgementProgressed(_ utterance: Utterance, settled: Bool = false) {
    for (id, acknowledgement) in acknowledgements {
      if acknowledgement.utteranceID == nil {
        guard let start = utterance.startMilliseconds, start >= acknowledgement.offset ?? .min else { continue }
        acknowledgements[id]?.utteranceID = utterance.id
      } else if acknowledgement.utteranceID != utterance.id {
        continue
      }
      let text = utterance.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard settled || text.last.map({ ".!?…".contains($0) }) == true else { continue }
      emitDelegation(id: id, acknowledgement: text)
    }
  }

  /// Sends any delegation still waiting for its acknowledgement, unlabelled.
  func flushAcknowledgements() {
    for id in Array(acknowledgements.keys) { emitDelegation(id: id, acknowledgement: nil) }
  }

  /// No acknowledgement in time: the session shows the user's words instead.
  private func acknowledgementTimedOut(id delegationID: String) {
    guard acknowledgements[delegationID] != nil else { return }
    emitDelegation(id: delegationID, acknowledgement: nil)
  }

  private func emitDelegation(id delegationID: String, acknowledgement: String?, settledAt: ContinuousClock.Instant? = nil) {
    let previous = acknowledgements.removeValue(forKey: delegationID)
    previous?.deadline?.cancel()
    guard continuation != nil else { return }
    delegations[delegationID] = DelegationRecord(
      socketID: active?.id,
      claim: nil,
      delegatedAt: previous?.settledAt ?? settledAt
    )
    let arguments: [String: RealtimeJSON] = acknowledgement.flatMap { $0.isEmpty ? nil : ["text": .string($0)] } ?? [:]
    continuation?.yield(.functionCall(callID: delegationID, name: "delegate", arguments: .object(arguments)))
  }

  private func scheduleAssistantSettle() {
    assistantSettleTask?.cancel()
    let idle = clock.deadline(after: timing.liveTranscriptSettle)
    assistantSettleTask = Task { [weak self, clock] in
      try? await clock.sleep(until: idle)
      guard !Task.isCancelled else { return }
      await self?.assistantTranscriptIdle()
    }
  }

  private func assistantTranscriptIdle() async {
    guard !assistantAudioPlaying, currentAssistantUtterance != nil else { return }
    settleAssistantUtterance()
    continuation?.yield(.assistantPlaybackFinished)
    await swapToStandby()
  }

  func settleAssistantUtterance(cutOff: Bool = false) {
    assistantSettleTask?.cancel()
    assistantSettleTask = nil
    guard let utterance = currentAssistantUtterance else { return }
    currentAssistantUtterance = nil
    acknowledgementProgressed(utterance, settled: true)
    let text = utterance.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    history.upsert(id: utterance.id, role: .assistant, text: text, cutOff: cutOff)
    continuation?.yield(.assistantDone(itemID: utterance.id, text: text))
    watchForUnbackedClaim(text, userWordsBefore: utterance.userWordsBefore)
    if !cutOff { watchForUnbackedOutcome(utterance, text: text) }
  }

  /// Whether words the user said before a reply started asked for something
  /// no delegation has taken: later than the last delegation's own trailing
  /// words. Words said over the reply can't be what it claims to act on: in
  /// Kit's call (Oct 15) the user kept talking over the "Checking." that
  /// acknowledged a delegation, and the call delegated the request again.
  private func userAsked(before userWordsBefore: ContinuousClock.Instant?) -> Bool {
    guard let userWordsBefore else { return false }
    guard let lastDelegationCreatedAt else { return true }
    return userWordsBefore > lastDelegationCreatedAt + timing.liveAnswerPressedAfter
  }

  /// The voice agent said it's acting ("Opening.") on words no delegation
  /// took. GPT-Live creates a delegation before it acknowledges it, so if
  /// none follows within `liveUnbackedClaimWait`, the call delegates the
  /// request itself rather than leave the claim untrue.
  private func watchForUnbackedClaim(_ text: String, userWordsBefore: ContinuousClock.Instant?) {
    guard timing.liveUnbackedClaimWait > .zero, continuation != nil, !finished,
          pendingDelegationTasks.isEmpty, acknowledgements.isEmpty,
          userAsked(before: userWordsBefore), VoiceActionClaim.isClaim(text) else { return }
    unbackedClaimTask?.cancel()
    let timeout = clock.deadline(after: timing.liveUnbackedClaimWait)
    unbackedClaimTask = Task { [weak self, clock] in
      try? await clock.sleep(until: timeout)
      guard !Task.isCancelled else { return }
      await self?.unbackedClaimTimedOut(text, userWordsBefore: userWordsBefore)
    }
  }

  private func unbackedClaimTimedOut(_ claim: String, userWordsBefore: ContinuousClock.Instant?) {
    unbackedClaimTask = nil
    guard continuation != nil, !finished, pendingDelegationTasks.isEmpty, acknowledgements.isEmpty,
          userAsked(before: userWordsBefore) else { return }
    let delegationID = "client_claim_\(nextClientDelegationNumber)"
    nextClientDelegationNumber += 1
    let now = clock.now()
    lastDelegationCreatedAt = now
    lastDelegatedAt = now
    currentUserUtterance?.delegated = true
    delegations[delegationID] = DelegationRecord(socketID: nil, claim: claim, delegatedAt: now)
    startProgressLine(delegationID, at: now)
    callLogMarker("The voice agent said “\(claim)” without delegating; delegated the request for it")
    continuation?.yield(.functionCall(callID: delegationID, name: "delegate", arguments: .object(["text": .string(claim)])))
  }

  private func watchForUnbackedOutcome(_ utterance: Utterance, text: String) {
    guard timing.liveUnbackedClaimWait > .zero, continuation != nil, !finished,
          lastUserWordsAt == utterance.userWordsBefore,
          VoiceActionClaim.isOutcomeClaim(text),
          verifiedUtteranceIDs.insert(utterance.id).inserted else { return }
    unbackedOutcomeTask?.cancel()
    let timeout = clock.deadline(after: timing.liveUnbackedClaimWait)
    unbackedOutcomeTask = Task { [weak self, clock] in
      try? await clock.sleep(until: timeout)
      guard !Task.isCancelled else { return }
      await self?.unbackedOutcomeTimedOut(text, userWordsBefore: utterance.userWordsBefore)
    }
  }

  private func unbackedOutcomeTimedOut(_ claim: String, userWordsBefore: ContinuousClock.Instant?) {
    unbackedOutcomeTask = nil
    guard continuation != nil, !finished, lastUserWordsAt == userWordsBefore else { return }
    let delegationID = "client_verify_\(nextClientDelegationNumber)"
    nextClientDelegationNumber += 1
    delegations[delegationID] = DelegationRecord(socketID: nil, claim: nil, delegatedAt: clock.now())
    callLogMarker("The voice agent claimed an outcome (“\(claim)”); verifying silently")
    let question = userWordsBefore == nil ? nil : history.turns.last(where: { $0.role == .user })?.text
    let prompt = VoiceActionClaim.verifyPrompt(question: question, claim: claim)
    continuation?.yield(.functionCall(callID: delegationID, name: "delegate", arguments: .object(["text": .string(prompt)])))
  }

  static func endsSentence(_ text: String) -> Bool {
    guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return true }
    return ".!?…\"”)".contains(last)
  }

  private func upsertTurn(id: String, role: VoiceTranscriptTail.Role, text: String) {
    history.upsert(id: id, role: role, text: text)
  }

  /// One capture chunk's level. Transcript fragments arrive in bursts, a
  /// second or more apart while the user talks on, so the microphone tells
  /// the quiet gate they're still talking: in Kit's Oct 30 call an update
  /// went out 1.5 s after a fragment, mid-dictation, and the voice agent
  /// talked over him for 9 s. It counts only while their words were
  /// transcribed recently, so a noise with no words holds nothing.
  func noteMicLevel(_ level: Float) async {
    let now = clock.now()
    guard level >= timing.liveMicVoiceLevel else {
      if let last = micVoiceLastAt, now - last > Self.micVoiceGapTolerance { micVoiceStartedAt = nil }
      return
    }
    if micVoiceStartedAt == nil || micVoiceLastAt.map({ now - $0 > Self.micVoiceGapTolerance }) != false {
      micVoiceStartedAt = now
    }
    micVoiceLastAt = now
    if let words = lastUserWordsAt, now - words <= timing.liveMicVoiceWordWindow {
      quietGate.noteUserVoice(at: now)
    }
    await yieldIfUserTalksOver(at: now)
  }

  /// The user has been talking over the voice agent for `liveBargeIn`, on
  /// the microphone, with words transcribed since its speech began: its
  /// audio stops. GPT-Live doesn't always stop on its own (in Kit's Oct 30
  /// call it spoke an update over him for 9 s).
  func yieldIfUserTalksOver(at now: ContinuousClock.Instant) async {
    guard timing.liveBargeIn > .zero, assistantAudioPlaying, !droppingAssistantSpeech,
          let started = micVoiceStartedAt, let last = micVoiceLastAt,
          now - last <= Self.micVoiceGapTolerance, now - started >= timing.liveBargeIn,
          let words = lastUserWordsAt, let speech = quietGate.assistantSpeechRunStartedAt, words >= speech
    else { return }
    droppingAssistantSpeech = true
    droppedQuietMilliseconds = 0
    settleAssistantUtterance(cutOff: true)
    assistantAudioPlaying = false
    noteAssistantSpeech(false)
    speechAudioHangover = 0
    _ = await audio?.flush()
    continuation?.yield(.assistantPlaybackFinished)
    callLogMarker("Stopped the voice agent: the user talked over it")
  }

  func handle(_ event: VoiceAudioEvent) async {
    switch event {
    case .playbackDrained:
      assistantAudioPlaying = false
      noteAssistantSpeech(false)
      speechAudioHangover = 0
      // A brief buffer drain mid-sentence must not split one reply into two
      // caption bubbles: let the idle settle window finish the utterance once
      // neither audio nor transcript deltas are arriving.
      if currentAssistantUtterance != nil {
        scheduleAssistantSettle()
      } else {
        continuation?.yield(.assistantPlaybackFinished)
        await swapToStandby()
      }
    case .interrupted:
      audioInterrupted = true
      assistantAudioPlaying = false
      noteAssistantSpeech(false)
      speechAudioHangover = 0
      // Queued buffers were dropped by the engine and will never drain: settle
      // the live caption now so it isn't stuck open.
      settleAssistantUtterance(cutOff: true)
      continuation?.yield(.audioInterrupted)
    case .resumed:
      audioInterrupted = false
      continuation?.yield(.audioResumed)
      await swapToStandby()
    case .routeChanged:
      continuation?.yield(.routeChanged)
    case .mediaServicesReset:
      continuation?.yield(.serviceError("Audio was reset by the system. Start the call again."))
      await finish(error: nil)
    }
  }
}
