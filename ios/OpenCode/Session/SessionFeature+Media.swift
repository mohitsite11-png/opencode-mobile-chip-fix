import ComposableArchitecture
import Foundation

extension SessionFeature {
  /// Session Media: opening its sheet from the Session sheet or the `…`
  /// menu, and the links it hands back.
  func reduceSessionMedia(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .sessionMediaTapped:
      guard let session = state.session else { return .none }
      if state.sessionMedia?.sessionID != session.id || state.activePicker != .media {
        // What the transcript shows: no failed send's bubble, and the rows
        // a staged undo hides stay out (`SessionMediaIndex`).
        state.sessionMedia = SessionMediaFeature.State(
          server: state.server,
          sessionID: session.id,
          directory: session.directory,
          loaded: state.itemsWithoutFailedSends,
          revertMessageID: session.revertMessageID,
          hasEarlierHistory: state.hasEarlierItems,
          now: date.now
        )
      }
      // From the Session sheet this replaces it, as Model does.
      state.activePicker = .media
      return .none

    case let .sessionMedia(.presented(.delegate(.openLink(url)))):
      // The in-app browser opens under the sheet, so the sheet goes first.
      if state.activePicker == .media { state.activePicker = nil }
      return .send(.linkTapped(url))

    case .sessionMedia:
      return .none

    default:
      passes = true
      return .none
    }
  }
}
