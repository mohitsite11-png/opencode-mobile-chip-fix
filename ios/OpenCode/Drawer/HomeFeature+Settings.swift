import ComposableArchitecture
import Foundation

extension HomeFeature {
  /// What’s New’s Try It: leaves the page and the drawer for the session,
  /// then opens where the feature is, through the paths the drawer, Catch Up
  /// and the call button use. It only navigates; nothing is sent. What can’t
  /// go now keeps the page: a new session while offline, and a call before
  /// Voice is set up (its settings push on the page instead).
  func tryWhatsNew(_ destination: WhatsNewEntry.Destination, from entryID: String, _ state: inout State) -> Effect<Action> {
    switch destination {
    case .open:
      // Settings pages push on What’s New’s own stack (WhatsNewFeature).
      return .none
    case .newSession, .prompt:
      guard state.connectionStatus != .disconnected else { return .none }
    case .call:
      guard state.voicePreferences.isAvailable(server: state.server) else {
        state.whatsNew.settingsPage = .init(destination: .voice, entryID: entryID)
        return .none
      }
    case .modelList:
      break
    }
    state.isSettingsShown = false
    state.drawerCloseRequests += 1
    switch destination {
    case .newSession:
      return reduceDrawer(into: &state, action: .newSessionTapped)
    case let .prompt(text):
      // There's one new-session draft. Words already in it stay, and the
      // prompt goes below them; New Session over a draft would clear it.
      if state.catchUp == nil, state.subagentStack.isEmpty,
         let detail = state.sessionDetail, detail.isDraft, detail.readsOnView,
         !detail.sessionComposer.isEmpty {
        state.sessionDetail?.typeBelow(text)
        return .none
      }
      let opened = reduceDrawer(into: &state, action: .newSessionTapped)
      state.sessionDetail?.typeBelow(text)
      return opened
    case .modelList, .call:
      // The screen the reader comes back to: Catch Up's card opened as the
      // session (or, with no card left, where Catch Up returns), and no
      // in-app page over it.
      var effects: [Effect<Action>] = []
      if state.catchUp != nil {
        effects.append(reduceCatchUp(into: &state, action: .catchUpOpenTapped))
        // Onto the session itself: Try It shows the feature there, not the drawer.
        state.returnFromCatchUp()
      }
      if state.sessionDetail == nil { state.sessionDetail = state.makeDraft(reason: "What’s New’s Try It") }
      let top = state.subagentStack.last
      if top?.browser.isOpen ?? (state.sessionDetail?.browser.isOpen == true) {
        effects.append(.send(top.map { .subagentStack(.element(id: $0.id, action: .browser(.closeTapped))) }
          ?? .sessionDetail(.presented(.browser(.closeTapped)))))
      }
      if destination == .call {
        // A pushed subagent's call belongs to the root, aimed at the top.
        effects.append(top == nil ? startSystemCall(trigger: .whatsNew, &state) : startCallOnTop(&state))
      } else {
        effects.append(.send(top.map { .subagentStack(.element(id: $0.id, action: .modelButtonTapped)) }
          ?? .sessionDetail(.presented(.modelButtonTapped))))
      }
      return .concatenate(effects)
    case .open:
      return .none
    }
  }
}
