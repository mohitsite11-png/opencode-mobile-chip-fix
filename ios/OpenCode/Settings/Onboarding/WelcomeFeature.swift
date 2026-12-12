import ComposableArchitecture
import Foundation

/// The first-run welcome (experimental Welcome Preview, t485): the laptop and
/// phone scene with Get Started, then one pairing step with Scan Pairing Code
/// and the rest behind Other Ways to Connect. It pairs nothing itself: its
/// requests go to `AppFeature`, which runs the same pairing as the classic
/// screen. Settings › Experimental › Show Welcome opens it over a paired app
/// (`isPreview`), and Close returns there with the server untouched.
@Reducer
struct WelcomeFeature {
  @ObservableState
  struct State: Equatable {
    var step = Step.intro
    var isShowingOtherWays = false
    var isPreview = false
    /// Asked for in Other Ways to Connect, sent once its sheet has gone so
    /// what it opens isn't presented over the closing sheet.
    var pendingRequest: Request?
    /// Why a pasted link can't pair, shown under Paste (set by `AppFeature`).
    var pasteError: String?
  }

  nonisolated enum Step: Equatable, Sendable {
    case intro, pair
  }

  nonisolated enum Request: Equatable, Sendable {
    case scan, paste, enterAddress
    case copy(String)
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case getStartedTapped
    case backTapped
    case scanTapped
    case otherWaysTapped
    case pasteTapped
    case enterAddressTapped
    case copyTapped(String)
    case otherWaysDismissed
    case closeTapped
    /// For `AppFeature`: what the person asked the pairing to do.
    case delegate(Request)
  }

  @Dependency(\.dismiss) var dismiss

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .getStartedTapped:
        state.step = .pair
        return .none

      case .backTapped:
        state.step = .intro
        state.pasteError = nil
        return .none

      case .scanTapped:
        state.pasteError = nil
        return .send(.delegate(.scan))

      case .otherWaysTapped:
        state.isShowingOtherWays = true
        return .none

      case .pasteTapped:
        // The sheet stays to say why a paste can't pair; a good link closes it.
        return .send(.delegate(.paste))

      case .enterAddressTapped:
        state.isShowingOtherWays = false
        state.pendingRequest = .enterAddress
        return .none

      case let .copyTapped(text):
        return .send(.delegate(.copy(text)))

      case .otherWaysDismissed:
        guard let request = state.pendingRequest else { return .none }
        state.pendingRequest = nil
        return .send(.delegate(request))

      case .closeTapped:
        return .run { _ in await dismiss() }

      case .delegate:
        return .none
      }
    }
  }
}
