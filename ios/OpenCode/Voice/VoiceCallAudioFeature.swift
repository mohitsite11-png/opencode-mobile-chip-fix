import ComposableArchitecture
import Foundation

/// Audio in Calls (experimental): an agent plays music or a clip on the live
/// call (`ios_voice_play_audio`) and pauses, resumes or stops it
/// (`ios_voice_audio_control`); the person does the same from the player row
/// above the composer. The audio itself, and its ducking, live in
/// `CallAudioPlayer`; this holds what the row shows and answers the tools.
@Reducer
struct VoiceCallAudioFeature {
  @ObservableState
  struct State: Equatable {
    var track: CallAudioTrack?
    var isPaused = false
    /// Turned down while someone speaks.
    var isDucked = false
    /// The play call whose audio is downloading.
    var loading: ClientToolCall?
  }

  enum Action: Equatable {
    case playRequested(ClientToolCall)
    case controlRequested(ClientToolCall)
    /// The play call's one reply went out (`replied`), or found its call
    /// already answered (its socket closed), in which case the track stopped.
    case started(ClientToolCall, Result<CallAudioTrack, CallAudioFailure>, replied: Bool)
    case pauseTapped
    case resumeTapped
    case stopTapped
    case player(CallAudioEvent)
    /// The call ended or failed: the audio stops with it.
    case callEnded
  }

  nonisolated enum Reply {
    static let badURL = "Give an https URL of an audio file."
    static let replaced = "A newer play request replaced this one."
    static let callEnded = "The call ended before the audio started."
    static let cancelled = "The play request was cancelled before the audio started."
    static let nothingPlaying = "Nothing is playing on the call."
    static let badAction = "Use pause, resume or stop."

    static func playing(_ track: CallAudioTrack) -> String {
      var line = "Playing “\(track.title)” on the call"
      if let duration = track.duration { line += " (\(Self.duration(duration)))" }
      return line + ". It ducks while anyone speaks; use ios_voice_audio_control to pause, resume or stop it."
    }

    static func duration(_ seconds: Double) -> String {
      let total = Int(seconds.rounded())
      return String(format: "%d:%02d", total / 60, total % 60)
    }
  }

  nonisolated enum CancelID { case load, events }

  @Dependency(\.callAudio) var callAudio
  @Dependency(\.clientTools) var clientTools
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .playRequested(call):
        guard let raw = call.url, let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host() != nil else {
          return reply(call, .failure(Reply.badURL))
        }
        // Refused in this pass, before the newer load cancels its download.
        let replaced = state.loading.map { reply($0, .failure(Reply.replaced)) } ?? .none
        state.loading = call
        AppLog.voice.info("Call audio requested")
        // Listening from the request, so a short clip's end isn't missed.
        return .merge(replaced, listen(), load(call, url))

      case let .started(call, result, replied):
        guard state.loading == call else { return .none }
        state.loading = nil
        switch result {
        case let .success(track) where replied:
          state.track = track
          state.isPaused = false
          state.isDucked = false
          return .none
        case .success:
          // Its socket went first: the track stopped, and it had replaced
          // what played.
          AppLog.voice.info("Call audio dropped with its socket")
          clear(&state)
          return .cancel(id: CancelID.events)
        case let .failure(failure):
          AppLog.voice.notice("Call audio failed: \(String(describing: failure))")
          // What was already playing carries on.
          return state.track == nil ? .cancel(id: CancelID.events) : .none
        }

      case let .controlRequested(call):
        guard state.track != nil else { return reply(call, .failure(Reply.nothingPlaying)) }
        switch call.action?.lowercased() {
        case "pause":
          return .merge(pause(&state), reply(call, ClientToolResult(content: [.text("Paused.")])))
        case "resume":
          return .merge(resume(&state), reply(call, ClientToolResult(content: [.text("Resumed.")])))
        case "stop":
          return .merge(stop(&state), reply(call, ClientToolResult(content: [.text("Stopped.")])))
        default:
          return reply(call, .failure(Reply.badAction))
        }

      case .pauseTapped:
        guard state.track != nil, !state.isPaused else { return .none }
        haptics.play(.tap)
        return pause(&state)

      case .resumeTapped:
        guard state.track != nil, state.isPaused else { return .none }
        haptics.play(.tap)
        return resume(&state)

      case .stopTapped:
        guard state.track != nil else { return .none }
        haptics.play(.cancel)
        return stop(&state)

      case let .player(.ducked(isDucked)):
        guard state.track != nil else { return .none }
        state.isDucked = isDucked
        return .none

      case let .player(.finished(id)):
        guard let track = state.track, track.id == id else { return .none }
        clear(&state)
        AppLog.voice.info("Call audio finished")
        return .cancel(id: CancelID.events)

      case .callEnded:
        return endCall(&state)
      }
    }
  }

  /// The call is over: a play still downloading is refused now, in the same
  /// pass, so the reply leaves before the socket does; the audio stops.
  func endCall(_ state: inout State) -> Effect<Action> {
    guard state.track != nil || state.loading != nil else { return .none }
    let loading = state.loading.map { reply($0, .failure(Reply.callEnded)) } ?? .none
    state.loading = nil
    clear(&state)
    let callAudio = callAudio
    return .merge(
      .cancel(id: CancelID.load),
      .cancel(id: CancelID.events),
      loading,
      .run { _ in await callAudio.stop() }
    )
  }

  /// The download, the start and the reply as one piece, so the call gets
  /// exactly one reply whatever tears it down. Cancelled (replaced, the call
  /// ended), whoever cancelled it already replied and this one finds the call
  /// answered; it's the backstop if nobody did. A reply that finds its call
  /// gone (the socket closed and refused it) stops the track, so nothing
  /// plays that the agent was told didn't.
  private func load(_ call: ClientToolCall, _ url: URL) -> Effect<Action> {
    let callAudio = callAudio, clientTools = clientTools
    return .run { send in
      let result = await callAudio.play(url, call.title)
      guard !Task.isCancelled else {
        if case let .success(track) = result { await callAudio.stopTrack(track.id) }
        _ = await clientTools.reply(call, .failure(Reply.cancelled))
        return
      }
      let answer = switch result {
      case let .success(track): ClientToolResult(content: [.text(Reply.playing(track))])
      case let .failure(failure): ClientToolResult.failure(failure.message)
      }
      let replied = await clientTools.reply(call, answer)
      if !replied, case let .success(track) = result { await callAudio.stopTrack(track.id) }
      await send(.started(call, result, replied: replied))
    }
    .cancellable(id: CancelID.load, cancelInFlight: true)
  }

  private func pause(_ state: inout State) -> Effect<Action> {
    guard !state.isPaused else { return .none }
    state.isPaused = true
    let callAudio = callAudio
    return .run { _ in await callAudio.pause() }
  }

  private func resume(_ state: inout State) -> Effect<Action> {
    guard state.isPaused else { return .none }
    state.isPaused = false
    let callAudio = callAudio
    return .run { _ in await callAudio.resume() }
  }

  private func stop(_ state: inout State) -> Effect<Action> {
    guard state.track != nil else { return .none }
    clear(&state)
    AppLog.voice.info("Call audio stopped")
    let callAudio = callAudio
    return .merge(
      .cancel(id: CancelID.events),
      .run { _ in await callAudio.stop() }
    )
  }

  private func clear(_ state: inout State) {
    state.track = nil
    state.isPaused = false
    state.isDucked = false
  }

  private func listen() -> Effect<Action> {
    let callAudio = callAudio
    return .run { send in
      for await event in callAudio.events() { await send(.player(event)) }
    }
    .cancellable(id: CancelID.events, cancelInFlight: true)
  }

  private func reply(_ call: ClientToolCall, _ result: ClientToolResult) -> Effect<Action> {
    let clientTools = clientTools
    return .run { _ in _ = await clientTools.reply(call, result) }
  }
}
