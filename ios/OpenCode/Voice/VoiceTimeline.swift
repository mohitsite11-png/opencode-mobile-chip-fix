import ComposableArchitecture
import Foundation

/// Marks each turn of a call on the diagnostics timeline: timing only, plus
/// short excerpts while Include Transcripts is on. Composed ahead of
/// `VoiceFeature`'s own reducer, so it sees the state an action arrives to.
struct VoiceTimeline: Reducer {
  typealias State = VoiceFeature.State
  typealias Action = VoiceFeature.Action

  @Dependency(\.diagnostics) var diagnostics

  func reduce(into state: inout State, action: Action) -> Effect<Action> {
    let sessionID = state.target.sessionID
    switch action {
    case .start:
      mark("voice_call_start", in: state, state.isOnDraft ? "target=draft" : "target=session")
#if DEBUG
      // Lab UI tests count starts: Settings over a call must never restart it.
      LabMarks.mark("voice_call_start")
#endif
    case .rejoinTapped:
      mark("voice_rejoin", in: state)
    case .callDropped:
      if !state.phase.isTerminal { mark("voice_dropped", in: state) }
    case let .callEnded(errorMessage):
      if !state.phase.isTerminal { mark("voice_call_ended", in: state, errorMessage.map { "error=\($0)" }) }
    case let .workAdmitted(callID, promptID):
      mark("voice_work_admitted", in: state, "callID=\(callID) promptID=\(promptID)")
    case let .sessionStarted(callID, session):
      mark("voice_session_created", in: state, "callID=\(callID) session=\(session.id)")
    case let .draftSessionCreated(session):
      if state.isOnDraft { mark("voice_session_adopted", in: state, "session=\(session.id)") }
    case .targetChanged:
      if state.adoptedDraftSessionID == nil || state.target.sessionID != state.adoptedDraftSessionID || !state.abandonedCallIDs.isEmpty {
        mark("voice_moved", in: state, state.isOnDraft ? "target=draft" : "target=\(sessionID ?? "-")")
      }
    case let .viewingChanged(page):
      // Whether a page is up, never which one.
      mark("voice_viewing", in: state, page.map { $0.isOpen ? "page=open" : "page=collapsed" } ?? "page=none")
    case let .appVisibilityChanged(visible):
      if visible != state.isAppVisible { mark("voice_app_visible", in: state, visible ? "visible=yes" : "visible=no") }
    case let .delegatorNotedLooking(looking):
      if looking != state.userLooking { mark("voice_user_looking", in: state, looking ? "looking=yes" : "looking=no") }
    case let .workReplied(callID, reply):
      mark("voice_reply_received", in: state, "callID=\(callID)", excerpt: reply)
    case let .workFailed(callID, message):
      mark("voice_work_failed", in: state, "callID=\(callID) error=\(message)")
    case .muteTapped:
      mark(state.isMuted ? "voice_unmuted" : "voice_muted", in: state)
    case .endTapped:
      if !state.phase.isTerminal { mark("voice_end_tapped", in: state) }
    case let .callEvent(event):
      callEvent(event, state: state)
    case let .delegatorOpened(session, _):
      mark("voice_delegator_opened", in: state, "session=\(session.id)")
    case let .delegatorSwitchedModel(switchedSessionID, model):
      mark("voice_delegator_switched_model", in: state, "session=\(switchedSessionID ?? "draft") model=\(model.providerID)/\(model.id)")
    case let .delegatorFinished(callID, result):
      switch result {
      case let .success(outcome):
        mark("voice_delegator_done", in: state, "callID=\(callID) watching=\(outcome.unanswered.count)", excerpt: outcome.reply)
      case let .failure(error):
        mark("voice_delegator_failed", in: state, "callID=\(callID) error=\(error.message)")
      }
    case let .replyWatch(.waitSucceeded(promptID, reply)):
      mark("voice_delegated_reply", in: state, "promptID=\(promptID)", excerpt: reply)
    case .replyWatch:
      break
    case let .sessionDelegatorAdmitted(callID, admission):
      mark("voice_session_delegator_admitted", in: state, "callID=\(callID) session=\(admission.sessionID) promptID=\(admission.promptID)")
    case let .sessionDelegatorAdmissionFailed(callID, error):
      mark("voice_session_delegator_failed", in: state, "callID=\(callID) error=\(error.message)")
    case .screenRequest(.requested):
      mark("voice_screen_requested", in: state)
    case .screenRequest(.shareTapped):
      if state.screenRequest.pending != nil { mark("voice_screen_shared", in: state) }
    case .screenRequest(.notNowTapped):
      if state.screenRequest.pending != nil { mark("voice_screen_declined", in: state) }
    case .screenRequest(.timedOut):
      if state.screenRequest.pending != nil { mark("voice_screen_request_timed_out", in: state) }
    case .screenRequest:
      break
    case .openLink(.requested):
      mark("voice_open_link_requested", in: state)
    case .openLink(.openTapped):
      if state.openLink.pending != nil { mark("voice_open_link_opened", in: state) }
    case .openLink(.notNowTapped):
      if state.openLink.pending != nil { mark("voice_open_link_declined", in: state) }
    case .openLink(.timedOut):
      if state.openLink.pending != nil { mark("voice_open_link_timed_out", in: state) }
    case .openLink:
      break
    case .callAudio(.started(_, .success, replied: true)):
      mark("voice_audio_started", in: state)
    case .callAudio(.started(_, .success, replied: false)):
      mark("voice_audio_failed", in: state, "socket closed")
    case let .callAudio(.started(_, .failure(failure), _)):
      mark("voice_audio_failed", in: state, String(describing: failure))
    case .callAudio(.stopTapped), .callAudio(.player(.finished)):
      if state.callAudio.track != nil { mark("voice_audio_stopped", in: state) }
    case .callAudio:
      break
    case let .callRouteResolved(_, _, _, note):
      if let note { mark("voice_delegator_fallback", in: state, note) }
    case .startIfNeeded, .tryAgainTapped, .endPressed, .reconnectingShown, .sessionRenamed, .compactionObserved, .delegatorExplained, .delegatorPinned, .delegatorOpenedDraft, .delegatorRequestedEnd, .delegatorSettledRequest, .pendingModelApplied, .delegatorKeptPick, .sessionDelegatorAutomaticResolved, .sessionDelegatorTools, .sessionDelegatorStreamReconnected, .sessionDelegatorReconciledTools, .sessionDelegatorSessionDeleted, .atEarChanged, .serverVoiceSupportUpdated, .callModelsLoaded, .callPlaceChanged, .callBrokerMoved, .failureFixTapped, .aiConsentAnswered, .floatingStage, .delegate:
      break
    }
    return .none
  }

  private func mark(_ name: String, in state: State, _ detail: String? = nil, excerpt: String? = nil) {
    diagnostics.voice(name, state.target.sessionID, detail, excerpt)
  }

  private func callEvent(_ event: VoiceCallEvent, state: State) {
    switch event {
    case .connected:
      mark("voice_connected", in: state)
    case .userSpeechStarted:
      if state.isAssistantSpeaking { mark("voice_barge_in", in: state) }
      mark("voice_user_speech_started", in: state)
    case let .userTranscript(itemID, text, final):
      if final { mark("voice_user_transcript", in: state, "item=\(itemID)", excerpt: text) }
    case let .assistantDelta(itemID, _):
      if state.liveAssistantItemID != itemID || (itemID == nil && state.liveAssistantText.isEmpty) {
        mark("voice_assistant_started", in: state, itemID.map { "item=\($0)" })
      }
    case let .assistantDone(itemID, text):
      mark("voice_assistant_done", in: state, itemID.map { "item=\($0)" }, excerpt: text.isEmpty ? state.liveAssistantText : text)
    case .assistantPlaybackFinished:
      mark("voice_assistant_playback_finished", in: state)
    case let .functionCall(callID, name, arguments):
      if name == "delegate" {
        mark("voice_delegate_requested", in: state, "callID=\(callID)", excerpt: arguments["text"]?.stringValue)
      } else {
        mark("voice_function_call", in: state, "name=\(name) callID=\(callID)")
      }
    case let .serverDelegation(callID):
      mark("voice_delegate_requested", in: state, "callID=\(callID) target=responses")
    case .audioInterrupted:
      mark("voice_audio_interrupted", in: state)
    case .audioResumed:
      mark("voice_audio_resumed", in: state)
    case .routeChanged:
      mark("voice_route_changed", in: state)
    case .reconnecting:
      mark("voice_reconnecting", in: state)
    case .reconnected:
      mark("voice_reconnected", in: state)
    case let .connectionPoor(poor):
      mark(poor ? "voice_connection_poor" : "voice_connection_recovered", in: state)
    case let .serviceError(message):
      mark("voice_service_error", in: state, "error=\(message)")
    }
  }
}
