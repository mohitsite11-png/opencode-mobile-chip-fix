import ComposableArchitecture
import Foundation

/// An agent asking, during a call, to open a link on the phone
/// (`ios_voice_open_url`, Open Links from Calls). The person answers on a
/// card above the composer: Open hands the link to the system, which opens a
/// universal link in its app when it's installed (else Safari) and an app
/// link in its app; Not Now, a minute's silence or the call ending return a
/// refusal. Nothing opens without a tap.
@Reducer
struct VoiceOpenLinkFeature {
  /// How long the card waits for an answer, as a screen request's.
  nonisolated static let timeout: Duration = .seconds(60)

  @ObservableState
  struct State: Equatable {
    /// The request on the card.
    var pending: ClientToolCall?
  }

  enum Action: Equatable {
    case requested(ClientToolCall)
    case openTapped
    case notNowTapped
    case timedOut
    /// The call ended or failed with the card up.
    case callEnded
    /// The socket the request came in on closed or was torn down: the card
    /// goes without a reply, which the client already sent.
    case connectionClosed(UUID)
  }

  nonisolated enum Refusal {
    static let declined = "The user chose not to open the link."
    static let timedOut = "The user didn’t answer within a minute, so the link wasn’t opened."
    static let callEnded = "The call ended before the user answered, so the link wasn’t opened."
    static let busy = "The user is already answering another request on the phone, so the link wasn’t opened."
    static let noCall = "Opening links works only during a voice call in the OpenCode iOS app."
    static let background = "The phone isn’t showing OpenCode, so I couldn’t open it. Text the link instead."
    static let covered = "The user has another screen open in the OpenCode iOS app, so they can’t see the request. Text the link instead."
    static let missing = "Pass the link to open as `url`."
    static let invalid = "That isn’t a link the phone can open. Pass a full https link or an app link."
    static let failed = "The user tapped Open, but nothing on the phone could open the link. Text it instead."

    static func scheme(_ scheme: String) -> String {
      "Only https links and app links can be opened, not \(scheme): links."
    }
  }

  /// Schemes refused outright: `http`, script and file links, ones that act
  /// without a screen (calls, texts, mail, shortcuts), and the app's own
  /// (pairing and session links aren't an agent's to follow). Store and
  /// install links are refused too (`BrowserLinkPolicy.isInstallLink`).
  nonisolated static let refusedSchemes: Set<String> = [
    "http", "javascript", "vbscript", "file", "data", "blob", "about",
    "tel", "telprompt", "sms", "mms", "imessage", "facetime", "facetime-audio", "facetime-group",
    "mailto", "message", "shortcuts", "workflow",
    "opencode", "opencode-ios",
  ]

  /// The link a call asks for, or why it can't be opened.
  nonisolated static func link(for call: ClientToolCall) -> Result<URL, Failure> {
    guard let raw = call.url else { return .failure(Failure(Refusal.missing)) }
    guard raw.count <= 8_192, let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
          scheme.range(of: #"^[a-z][a-z0-9+.\-]*$"#, options: .regularExpression) != nil
    else { return .failure(Failure(Refusal.invalid)) }
    guard !refusedSchemes.contains(scheme), !BrowserLinkPolicy.isInstallLink(url) else { return .failure(Failure(Refusal.scheme(scheme))) }
    if scheme == "https", url.host()?.isEmpty != false { return .failure(Failure(Refusal.invalid)) }
    return .success(url)
  }

  nonisolated struct Failure: Error, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
  }

  @Dependency(\.clientTools) var clientTools
  @Dependency(\.openURL) var openURL
  @Dependency(\.haptics) var haptics
  @Dependency(\.continuousClock) var clock

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .requested(call):
        guard state.pending == nil else { return reply(call, .failure(Refusal.busy)) }
        // `AppFeature` refuses a bad link before it gets here; never a card for one.
        if case let .failure(failure) = Self.link(for: call) { return reply(call, .failure(failure.message)) }
        state.pending = call
        AppLog.voice.info("Open link request shown")
        return .run { send in
          try await clock.sleep(for: Self.timeout)
          await send(.timedOut)
        }
        .cancellable(id: CancelID.timeout, cancelInFlight: true)

      case .openTapped:
        guard let call = state.pending, case let .success(url) = Self.link(for: call) else { return .none }
        haptics.play(.tap)
        state.pending = nil
        AppLog.voice.info("Open link request accepted")
        let clientTools = clientTools, openURL = openURL
        return .merge(
          .cancel(id: CancelID.timeout),
          // Not cancelled with the call: the person said yes, and the
          // client's reply outlives a torn-down caller.
          .run { _ in
            let opened = await openURL(url)
            AppLog.voice.info("Open link \(opened ? "opened" : "failed")")
            let answer: ClientToolResult = opened
              ? ClientToolResult(content: [.text(Self.openedNote(url, title: call.title))])
              : .failure(Refusal.failed)
            _ = await clientTools.reply(call, answer)
          }
        )

      case .notNowTapped:
        guard let call = state.pending else { return .none }
        haptics.play(.cancel)
        state.pending = nil
        AppLog.voice.info("Open link request declined")
        return .merge(.cancel(id: CancelID.timeout), reply(call, .failure(Refusal.declined)))

      case .timedOut:
        guard let call = state.pending else { return .none }
        state.pending = nil
        AppLog.voice.info("Open link request timed out")
        return reply(call, .failure(Refusal.timedOut))

      case .callEnded:
        return endCall(&state)

      case let .connectionClosed(connection):
        guard state.pending?.connection == connection else { return .none }
        state.pending = nil
        AppLog.voice.info("Open link request dropped with its socket")
        return .cancel(id: CancelID.timeout)
      }
    }
  }

  nonisolated enum CancelID { case timeout }

  /// The call is over: a request still on the card is refused now, in the
  /// same pass, so the reply leaves before the socket does.
  func endCall(_ state: inout State) -> Effect<Action> {
    guard let call = state.pending else { return .none }
    state.pending = nil
    return .merge(.cancel(id: CancelID.timeout), reply(call, .failure(Refusal.callEnded)))
  }

  /// What the agent hears once it opened: where, never the whole link.
  nonisolated static func openedNote(_ url: URL, title: String?) -> String {
    let place = displayHost(url)
    if let title { return "Opened \(title) (\(place)) on the user's phone." }
    return "Opened \(place) on the user's phone."
  }

  /// The card's second line: the host, or an app link's scheme.
  nonisolated static func displayHost(_ url: URL) -> String {
    if let host = url.host(), !host.isEmpty { return host }
    return url.scheme ?? url.absoluteString
  }

  /// The card's title: “Open Uber?”, or “Open Link?” untitled. An agent's
  /// own “Open …” or trailing “?” isn't doubled.
  nonisolated static func cardTitle(_ title: String?) -> String {
    guard var name = title else { return "Open Link?" }
    if name.lowercased().hasPrefix("open ") { name = String(name.dropFirst(5)) }
    while name.hasSuffix("?") { name.removeLast() }
    name = name.trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? "Open Link?" : "Open \(name)?"
  }

  private func reply(_ call: ClientToolCall, _ result: ClientToolResult) -> Effect<Action> {
    let clientTools = clientTools
    return .run { _ in _ = await clientTools.reply(call, result) }
  }
}

extension VoiceFeature.State {
  /// A client tool's card (a screen request or a link) is up above the
  /// composer: nothing of the call's stands over it.
  var holdsClientToolCard: Bool { screenRequest.pending != nil || openLink.pending != nil }
}
