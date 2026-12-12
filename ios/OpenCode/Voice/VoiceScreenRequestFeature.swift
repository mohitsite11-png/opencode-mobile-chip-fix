import ComposableArchitecture
import Foundation

/// An agent asking, during a call, to see the app's screen
/// (`ios_voice_request_screen`, Share Screen with Agents). The person
/// answers on a card above the composer: Share captures the app's own window
/// and returns it as the tool's image; Not Now, a minute's silence or the
/// call ending returns a refusal. Nothing is captured without a tap.
@Reducer
struct VoiceScreenRequestFeature {
  /// How long the card waits for an answer.
  nonisolated static let timeout: Duration = .seconds(60)
  /// After Share, how long the card has to leave before the capture, so it
  /// isn't in the picture.
  nonisolated static let settle: Duration = .milliseconds(350)

  @ObservableState
  struct State: Equatable {
    /// The request on the card.
    var pending: ClientToolCall?
    /// Shared: the capture under way, card gone.
    var capturing: ClientToolCall?
  }

  enum Action: Equatable {
    case requested(ClientToolCall)
    case shareTapped
    case notNowTapped
    case timedOut
    /// The call ended or failed with the card up.
    case callEnded
    /// The socket the request came in on closed or was torn down: the card
    /// goes without a reply, which the client already sent.
    case connectionClosed(UUID)
    /// The capture's reply went out, or found its call gone.
    case captured(ClientToolCall, Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure>)
  }

  nonisolated enum Refusal {
    static let declined = "The user chose not to share their screen."
    static let timedOut = "The user didn’t answer the screen request within a minute."
    static let callEnded = "The call ended before the user answered the screen request."
    static let busy = "The user is already being asked to share their screen."
    static let otherRequest = "The user is already answering another request on the phone."
    static let noCall = "Screen sharing works only during a voice call in the OpenCode iOS app."
    static let background = "The OpenCode iOS app is in the background, so the user can’t see the screen request."
    static let covered = "The user has another screen open in the OpenCode iOS app, so they can’t see the screen request."

    static func failed(_ failure: VoiceScreenshotClient.Failure) -> String {
      switch failure {
      case .credentials: "The user agreed, but a private screen (a password, pairing or Settings) is showing, so nothing was captured."
      case .background: "The user agreed, but the app went to the background before the capture."
      case .noWindow, .severalWindows, .tooLarge: "The user agreed, but the capture failed. \(failure.message)"
      }
    }
  }

  nonisolated enum CancelID { case timeout, capture }

  @Dependency(\.clientTools) var clientTools
  @Dependency(\.voiceScreenshot) var voiceScreenshot
  @Dependency(\.haptics) var haptics
  @Dependency(\.continuousClock) var clock

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .requested(call):
        guard state.pending == nil, state.capturing == nil else { return reply(call, .failure(Refusal.busy)) }
        state.pending = call
        AppLog.voice.info("Screen request shown")
        return .run { send in
          try await clock.sleep(for: Self.timeout)
          await send(.timedOut)
        }
        .cancellable(id: CancelID.timeout, cancelInFlight: true)

      case .shareTapped:
        guard let call = state.pending else { return .none }
        haptics.play(.confirm)
        state.pending = nil
        state.capturing = call
        AppLog.voice.info("Screen request shared")
        return .merge(.cancel(id: CancelID.timeout), capture(call))

      case .notNowTapped:
        guard let call = state.pending else { return .none }
        haptics.play(.cancel)
        state.pending = nil
        AppLog.voice.info("Screen request declined")
        return .merge(.cancel(id: CancelID.timeout), reply(call, .failure(Refusal.declined)))

      case .timedOut:
        guard let call = state.pending else { return .none }
        state.pending = nil
        AppLog.voice.info("Screen request timed out")
        return reply(call, .failure(Refusal.timedOut))

      case .callEnded:
        return endCall(&state)

      case let .connectionClosed(connection):
        var effects: [Effect<Action>] = []
        if state.pending?.connection == connection {
          state.pending = nil
          effects.append(.cancel(id: CancelID.timeout))
        }
        if state.capturing?.connection == connection {
          state.capturing = nil
          effects.append(.cancel(id: CancelID.capture))
        }
        if !effects.isEmpty { AppLog.voice.info("Screen request dropped with its socket") }
        return .merge(effects)

      case let .captured(call, result):
        guard state.capturing == call else { return .none }
        state.capturing = nil
        if case let .failure(failure) = result {
          AppLog.voice.notice("Screen request capture refused: \(String(describing: failure))")
        }
        return .none
      }
    }
  }

  /// The line beside the image: what it is, never what's in it.
  nonisolated static func caption(_ capture: VoiceScreenshotClient.Capture) -> String {
    var parts = ["The user shared the OpenCode iOS app's screen"]
    if let screen = capture.screen { parts.append("screen: \(screen)") }
    if let style = capture.appearance?.style { parts.append("\(style) mode") }
    return parts.joined(separator: "; ") + "."
  }

  /// The call is over: a request still on the card is refused now, in the
  /// same pass, so the reply leaves before the socket does. A capture
  /// already shared finishes: the person said yes.
  func endCall(_ state: inout State) -> Effect<Action> {
    guard let call = state.pending else { return .none }
    state.pending = nil
    return .merge(.cancel(id: CancelID.timeout), reply(call, .failure(Refusal.callEnded)))
  }

  /// The settle, the capture and its reply as one piece, so tearing the call
  /// down partway still answers: before the capture with a refusal, after it
  /// with the picture (the client's reply outlives a cancelled caller).
  private func capture(_ call: ClientToolCall) -> Effect<Action> {
    let clientTools = clientTools, voiceScreenshot = voiceScreenshot, clock = clock
    return .run { send in
      do {
        try await clock.sleep(for: Self.settle)
      } catch {
        _ = await clientTools.reply(call, .failure(Refusal.callEnded))
        return
      }
      let result = await voiceScreenshot.captureShared()
      let answer = switch result {
      case let .success(capture): ClientToolResult(content: [.text(Self.caption(capture)), .jpeg(capture.jpeg)])
      case let .failure(failure): ClientToolResult.failure(Refusal.failed(failure))
      }
      _ = await clientTools.reply(call, answer)
      await send(.captured(call, result))
    }
    .cancellable(id: CancelID.capture, cancelInFlight: true)
  }

  private func reply(_ call: ClientToolCall, _ result: ClientToolResult) -> Effect<Action> {
    let clientTools = clientTools
    return .run { _ in _ = await clientTools.reply(call, result) }
  }
}
