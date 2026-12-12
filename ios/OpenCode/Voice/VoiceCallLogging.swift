import ComposableArchitecture
import Foundation

/// Writes the call log from what each action changed (it runs after
/// `VoiceFeature`'s own reducer). The delegator's rounds and tool calls, and
/// context given to the voice agent, are added by the effects that make them.
struct VoiceCallLogging: Reducer {
  typealias State = VoiceFeature.State
  typealias Action = VoiceFeature.Action

  @Dependency(\.voiceCallLog) var voiceCallLog

  func reduce(into state: inout State, action: Action) -> Effect<Action> {
    guard let recorder = voiceCallLog.recorder, let log = state.callLogID else { return .none }
    switch action {
    case .start:
      recorder.begin(log, title: state.isOnDraft ? "New session" : state.sessionTitle, engine: state.activeRoute.logEngine)
      recorder.note(log, .marker, "Voice: \(state.activeVoice.rawValue)")
      if state.isAtEar {
        recorder.note(log, .marker, "Raised to ear")
      }
    case let .callRouteResolved(_, _, _, note):
      recorder.setEngine(log, state.activeRoute.logEngine)
      if let note { recorder.note(log, .marker, note) }
    case let .callEvent(event):
      switch event {
      case let .userTranscript(itemID, text, final) where final:
        recorder.span(log, track: .user, spanID: "u-\(itemID)", label: text, end: true)
      case let .assistantDelta(itemID, _):
        recorder.span(log, track: .voice, spanID: "a-\(itemID ?? state.liveAssistantItemID ?? "live")", label: state.liveAssistantText)
      case let .assistantDone(itemID, text):
        if let itemID {
          recorder.span(log, track: .voice, spanID: "a-\(itemID)", label: text.isEmpty ? nil : text, end: true)
        } else {
          recorder.endVoice(log, label: text.isEmpty ? nil : text)
        }
      case .assistantPlaybackFinished:
        recorder.endVoice(log, label: nil)
      case let .functionCall(callID, name, arguments):
        let framing = arguments["text"]?.stringValue.map { ": \($0)" } ?? ""
        recorder.note(log, .marker, name == "delegate" ? "Delegated\(framing)" : "Called \(name)")
        if name == "delegate", !state.usesDelegator, !state.usesSessionDelegator {
          recorder.span(log, track: .delegator, spanID: "work-\(callID)", label: "Session “\(state.sessionTitle)” working")
        }
      case .serverDelegation:
        recorder.note(log, .marker, "Delegated to the delegator on the voice service")
      case let .serviceError(message):
        recorder.note(log, .marker, "Error: \(message)")
      case let .connectionPoor(poor):
        recorder.note(log, .marker, poor
          ? "Weak connection: audio is being lost, delayed, or backing up (shown to the user)"
          : "Connection recovered")
      default:
        break
      }
    case let .workReplied(callID, reply):
      recorder.span(log, track: .delegator, spanID: "work-\(callID)", detail: reply, end: true)
      recorder.note(log, .marker, "Session replied: \(reply ?? "(no text)")")
    case let .workFailed(callID, message):
      recorder.span(log, track: .delegator, spanID: "work-\(callID)", detail: message, end: true, failed: true)
      recorder.note(log, .marker, "Request failed: \(message)")
    case let .delegatorFinished(_, result):
      switch result {
      case let .success(outcome):
        if let reason = outcome.interrupted {
          recorder.note(log, .marker, "Delegator stopped after its message was sent, so its reply is still watched: \(reason)")
        } else {
          recorder.note(log, .marker, "Delegator answered: \(outcome.reply)")
        }
      case let .failure(error): recorder.note(log, .marker, "Delegator failed: \(error.message)")
      }
    case let .sessionStarted(_, session):
      recorder.note(log, .marker, "Created “\(session.title)”")
    case .targetChanged:
      let why = state.moveReason.map { " (\($0))" } ?? ""
      recorder.note(log, .marker, (state.isOnDraft ? "Moved to a new session draft" : "Moved to “\(state.sessionTitle)”") + why)
      recorder.setTitle(log, state.isOnDraft ? "New session" : state.sessionTitle)
    case .muteTapped:
      recorder.note(log, .marker, state.isMuted ? "Muted" : "Unmuted")
    case let .atEarChanged(atEar):
      recorder.note(log, .marker, atEar ? "Raised to ear" : "Lowered from ear")
    default:
      break
    }
    if state.phase.isTerminal {
      recorder.finish(log)
      state.callLogID = nil
    }
    return .none
  }
}
