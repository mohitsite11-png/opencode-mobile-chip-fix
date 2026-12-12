import ComposableArchitecture
import Foundation

extension AppFeature {
  /// The welcome's pairing requests (Welcome Preview): from the first run,
  /// with no saved server, or from Show Welcome over Home, which stays until
  /// a pairing replaces it. Both run the classic screen's pairing.
  var welcomeRequests: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .welcome(.delegate(request)):
        return welcome(request, overHome: false, &state)
      case let .home(.welcome(.presented(.delegate(request)))):
        return welcome(request, overHome: true, &state)
      default:
        return .none
      }
    }
  }

  private func welcome(_ request: WelcomeFeature.Request, overHome: Bool, _ state: inout State) -> Effect<Action> {
    switch request {
    case .scan:
      state.pasteError = nil
      let opening = beginScanningPairingCode(&state)
      return overHome ? opening : .merge(opening, cancelConnection(&state))

    case .enterAddress:
      beginNewServer(&state)
      return overHome ? .none : cancelConnection(&state)

    case let .copy(text):
      return .send(.copyTextTapped(text))

    case .paste:
      let text = pasteboard.string() ?? ""
      let problem = pasteProblem(text)
      updateWelcome(&state, overHome: overHome) { welcome in
        welcome.pasteError = problem
        if problem == nil { welcome.isShowingOtherWays = false }
      }
      guard problem == nil else {
        haptics.play(.error)
        return .none
      }
      return .send(.pairingCodeScanned(text))
    }
  }

  /// Why pasted text can't pair, or nil when it can.
  private func pasteProblem(_ text: String) -> String? {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return emptyClipboardMessage }
    guard case let .failure(error) = validatePairing(text) else { return nil }
    return pairingProblem(for: error.message)
  }

  private func updateWelcome(_ state: inout State, overHome: Bool, _ update: (inout WelcomeFeature.State) -> Void) {
    if overHome {
      guard var welcome = state.home?.welcome else { return }
      update(&welcome)
      state.home?.welcome = welcome
    } else {
      update(&state.welcome)
    }
  }
}
