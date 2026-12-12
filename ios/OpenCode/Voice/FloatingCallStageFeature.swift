import ComposableArchitecture
import Foundation

/// How far the floating call has grown (D-138 option 2, One Shape): the orb,
/// a card above the composer, or a sheet the height of the screen. One
/// glass shape grows through all three on one vertical drag.
nonisolated enum FloatingCallStage: Int, Comparable, CaseIterable, Sendable {
  case orb, card, full

  static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

  /// One stage down, or nil at the orb.
  var previous: Self? { Self(rawValue: rawValue - 1) }

  /// Whether the call grown this far covers the composer
  /// (`call.stage.covers`): the sheet always, the card when it stands over
  /// the composer's span (on a wide screen it can stand beside it). Either
  /// frame unknown, it's taken to cover. Frames are in screen space.
  func covers(composer: CGRect?, card: CGRect?) -> Bool {
    switch self {
    case .orb: return false
    case .full: return true
    case .card:
      guard let composer, let card, composer.width > 0, card.width > 0 else { return true }
      return card.minX < composer.maxX && card.maxX > composer.minX
    }
  }
}

/// Which stage the floating call settles on, and the haptics for getting
/// there. The 60–120 Hz motion between stages is `FloatingCallStageMotion`'s;
/// this only hears where a tap, a drag or its release lands.
@Reducer
struct FloatingCallStageFeature {
  @ObservableState
  struct State: Equatable {
    var stage: FloatingCallStage = .orb
    /// The stage a drag in progress would settle on if let go now.
    var dragTarget: FloatingCallStage?
    /// A screen request's card is up above the composer: the orb stays an
    /// orb, so nothing grows over it.
    var isHeld = false
  }

  enum Action: Equatable {
    /// The orb was tapped: it grows into the card.
    case orbTapped
    /// The chevron: straight back to the orb.
    case minimizeTapped
    /// VoiceOver's escape: one stage down.
    case stepBack
    case dragBegan
    /// The finger crossed into the reach of another stage.
    case dragCrossed(FloatingCallStage)
    /// Let go: where the release (and its speed) carries it.
    case dragEnded(FloatingCallStage)
    /// The playground opened or closed it.
    case requested(FloatingCallStage)
    /// A pending request docked in the composer: the card or sheet, which
    /// cover the composer, shrink back to the orb so the request shows.
    case requestDocked
    /// A keyboard rose in the call's scene: the card and sheet, standing at
    /// the screen's foot, shrink back to the orb, which rides above it, so
    /// Mute and End are never under it.
    case keyboardRose
  }

  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .orbTapped:
        guard state.stage == .orb, state.dragTarget == nil, !state.isHeld else { return .none }
        haptics.play(.tap)
        state.stage = .card
        return .none

      case .minimizeTapped:
        state.dragTarget = nil
        state.stage = .orb
        return .none

      case .stepBack:
        guard let previous = state.stage.previous else { return .none }
        state.dragTarget = nil
        state.stage = previous
        return .none

      case .dragBegan:
        guard !state.isHeld else { return .none }
        state.dragTarget = state.stage
        return .none

      case let .dragCrossed(stage):
        guard let target = state.dragTarget, target != stage else { return .none }
        haptics.play(.threshold)
        state.dragTarget = stage
        return .none

      case let .dragEnded(stage):
        state.dragTarget = nil
        guard stage != state.stage, !state.isHeld || stage == .orb else { return .none }
        haptics.play(.snap)
        state.stage = stage
        return .none

      case let .requested(stage):
        guard !state.isHeld || stage == .orb else { return .none }
        state.dragTarget = nil
        state.stage = stage
        return .none

      case .requestDocked, .keyboardRose:
        guard state.stage != .orb, state.dragTarget == nil else { return .none }
        state.stage = .orb
        return .none
      }
    }
  }
}
