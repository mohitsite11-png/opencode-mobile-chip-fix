import ComposableArchitecture
import Foundation
extension SessionFeature {

  /// The mic and dictation.
  func reduceDictation(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .dictation(.micTapped):
      if state.isDictating {
        haptics.play(.tap)
        return finishDictation(&state, send: nil)
      }
      // A tap while the engine is still finalizing is almost always a
      // double-tap on stop; restarting would race the pending teardown.
      // A call owns the audio session while it lasts.
      guard !state.isFinishingDictation, !state.callOwnsAudio else { return .none }
      haptics.play(.tap)
      return startDictation(&state)

    case .dictation(.micPressBegan):
      // A call owns the audio session while it lasts.
      guard !state.isDictating, !state.callOwnsAudio else { return .none }
      if case let .finishing(send) = state.dictationPhase {
        // Let go to send and pressed again before its last words landed:
        // that message finalizes and goes out on its own, with its draft,
        // and this press records the next one into an empty composer.
        guard let send, let hold = state.dictationHold, state.sendingDictation == nil,
              !state.isAnsweringRequest,
              !state.pendingFiles.contains(where: \.isUploading) else { return .none }
        var draft = state.draftState
        draft.text = hold.text
        state.sendingDictation = .init(
          recording: state.dictationRecording, draft: draft, delivery: send, base: state.dictationBase, sessionID: state.session?.id
        )
        state.dictationRecording += 1
        state.draftState = .init()
      }
      haptics.play(.tap)
      let start = startDictation(&state)
      state.dictationHold = State.DictationHold(text: state.draft)
      return start

    case .dictation(.micPressReleased):
      guard let hold = state.dictationHold, !hold.isLocked else { return .none }
      guard state.isSceneActive else {
        // The app is leaving (or Control Center came down) and UIKit ended
        // the touch: that's not letting go to send. Recording carries on
        // hands-free, and the bar waits for Send when the user is back.
        state.dictationHold?.isLocked = true
        state.dictationHold?.armed = nil
        return .none
      }
      switch hold.armed {
      case .lock:
        // Stays armed: the bar knows it was slid open, not tapped.
        state.dictationHold?.isLocked = true
        haptics.play(.selection)
        return .none
      case .cancel:
        return .send(.micPressCancelled)
      case nil:
        break
      }
      if state.isPreparingDictation {
        // Let go before the mic was ready: the permission prompt took the
        // touch, or setup was slow. Stopping now would abort setup, so
        // recording goes on hands-free, as after a tap.
        state.dictationHold?.isLocked = true
        return .none
      }
      guard state.dictationPhase == .recording else { return .none }
      haptics.play(.tap)
      return finishDictation(&state, send: .steer)

    case .dictation(.micPressCancelled):
      guard state.dictationHold != nil, state.isDictating || state.isFinishingDictation else { return .none }
      state.dictationHold = nil
      haptics.play(.cancel)
      // The draft was never touched, so stopping is the whole cancel.
      return stopDictation(&state)

    case .dictation(.micPressArmed),
         .dictation(.micPressInterrupted),
         .dictation(.micPressLocked),
         .dictation(.insertTapped),
         .dictation(.stopRequested),
         .dictation(.sendTapped),
         .dictation(.queueTapped),
         .dictation(.ready):
      return .none

    case .sceneEnteredBackground:
      if state.hasRenderedFirstContentFrame { state.noteLeaving() }
      // Stop's request carries on under a background task: people tap Stop
      // and lock the phone. Reads stop here and run again on the return.
      state.isBackgrounded = true
      let stopsReads: Effect<Action> = .merge(
        .cancel(id: CancelID.interruptSettle(state.runWorkGeneration)),
        .cancel(id: CancelID.runEndCheck(state.runWorkGeneration)),
        quietServerPolling(&state),
        leaveAfterGlance(&state)
      )
      // (Send Now's wake read comes back with the return's run-state read.)
      // Background audio keeps the mic and the speech model running, so
      // leaving changes nothing: the words keep collecting and the bar is
      // as it was on return. Only a send can't happen from here: if one
      // was still waiting on its last words, they land in the draft.
      state.dictation.enterBackground()
      return .merge(stopsReads, syncAndFlushPersistedComposer(state))

    case .dictation(let .updated(_, recording)) where recording != state.dictationRecording:
      return .none

    case .dictation(let .stopped(errorMessage, recording)) where recording != state.dictationRecording:
      guard let sending = state.sendingDictation, sending.recording == recording else { return .none }
      state.sendingDictation = nil
      if state.isVoiceAvailable { state.dictationEndedAt = date.now }
      guard errorMessage == nil else {
        haptics.play(.error)
        return .none
      }
      // Sent only into the session it was sent in, while the user is here
      // to see it; otherwise its words wait as a draft in that session.
      // A request holding the composer can't take a message: it waits as one.
      guard sending.sessionID == state.session?.id, state.isSceneActive, !sending.keepsAsDraft,
            !state.isAnsweringRequest else {
        return keepUnsent(sending, in: &state)
      }
      // Sent through the composer's own path, with the newer recording's
      // composer set aside and left running.
      let composer = state.draftState
      state.draftState = sending.draft
      let send = sendComposer(delivery: sending.delivery, isDeferred: true, keepsDictation: true, in: &state)
      state.draftState = composer
      return send

    case .dictation(let .updated(transcript, _)):
      guard state.hasLiveDictation else { return .none }
      state.showDictation(transcript)
      // A held mic's words stay in its bar until it stops, so a cancel
      // leaves the answer exactly as it was.
      if state.dictationHold == nil { state.applyBarEdit() }
      return .none

    case .dictation(let .stopped(errorMessage, _)):
      guard state.isDictating || state.isFinishingDictation else { return .none }
      let delivery: OpenCodeDelivery? = if case let .finishing(send) = state.dictationPhase { send } else { nil }
      state.dictationError = errorMessage
      if errorMessage != nil { haptics.play(.error) }
      // A held mic's words reach the draft only now: sent on success, kept
      // for editing if the engine failed.
      if let hold = state.dictationHold {
        state.dictationHold = nil
        state.draft = hold.text
      }
      state.applyBarEdit()
      let stop = stopDictation(&state)
      let hasPrompt = state.hasPromptContent || state.isAnsweringRequest
      // Never sent from the background: the words wait in the draft.
      guard let delivery, errorMessage == nil, hasPrompt, state.isSceneActive else { return stop }
      // Bound to the request it answered: if that one's gone by then,
      // nothing is sent (never a message draft that came back meanwhile).
      if state.isAnsweringRequest, let id = state.dockRequestID {
        return .merge(stop, .send(.requestBarSent(requestID: id)))
      }
      state.dictationSendPending = true
      return .merge(stop, .send(.deferredSendReady(delivery)))

    case let .deferredSendReady(delivery):
      return sendComposer(delivery: delivery, isDeferred: true, in: &state)

    default:
      passes = true
      return .none
    }
  }

  private func startDictation(_ state: inout State) -> Effect<Action> {
    DictationFeature.start(&state.dictation, draft: state.draft, dictation: dictation)
      .map(Action.dictation)
  }

  /// Discards dictation: tears down the mic at once, drops audio not yet
  /// transcribed, and cancels the transcript stream so nothing else lands in
  /// the draft. For cancels, sends and manual edits, where a late result
  /// would clobber what the user committed to. Safe to call
  /// unconditionally: a no-op unless dictation is active.
  func stopDictation(_ state: inout State) -> Effect<Action> {
    // Every keystroke comes through here: an in-place mutation of `dictation`
    // notifies its observers even if it changes nothing.
    guard state.dictation.phase != .idle || state.dictation.hold != nil else { return .none }
    let endedAt: Date? = state.dictationPhase != .idle && state.isVoiceAvailable ? date.now : nil
    return DictationFeature.stop(&state.dictation, endedAt: endedAt, dictation: dictation)
      .map(Action.dictation)
  }

  /// Something else takes the mic (a call): stops at once, keeping the
  /// words heard so far in the draft, as an interruption does. Finishes
  /// once the recording is discarded and dictation has let go of the audio
  /// session.
  func yieldDictation(_ state: inout State) -> Effect<Action> {
    if let hold = state.dictationHold { state.draft = hold.text }
    return .concatenate(stopDictation(&state), releaseDictationHold(.call))
  }

  /// Ends a dictation audio session still held ready after a recording, if
  /// `reason` applies to it (`DictationHoldRelease`); a recording still
  /// running or finalizing isn't held after it.
  func releaseDictationHold(_ reason: DictationHoldRelease) -> Effect<Action> {
    let dictation = dictation
    return .run { _ in await dictation.releaseHold(reason) }
  }

  /// Finishes dictation intentionally (mic tap): stops capture but keeps the
  /// transcript stream alive so the engine's finalized text — often the only
  /// accurate result — still lands in the draft before the stream ends.
  private func finishDictation(
    _ state: inout State,
    send delivery: OpenCodeDelivery?
  ) -> Effect<Action> {
    DictationFeature.finish(&state.dictation, send: delivery, dictation: dictation)
      .map(Action.dictation)
  }
}
