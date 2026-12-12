import ComposableArchitecture
import SwiftUI

extension WhatsNewEntry.Destination {
  /// The page's button: what it does, in Title Case.
  func title(voiceAvailable: Bool) -> String {
    switch self {
    case .newSession: "New Session"
    case .prompt: "Try It"
    case .modelList: "Choose a Model"
    case .call: voiceAvailable ? "Start a Call" : "Set Up Voice"
    case .open(.servers): "Manage Servers"
    case let .open(page): "Open \(page.title)"
    }
  }

  /// What the button does where its title alone doesn't say.
  var hint: String? {
    if case .prompt = self { "Opens a new session with the prompt typed in" } else { nil }
  }
}

extension WhatsNewEntry.SettingsDestination {
  var title: String {
    switch self {
    case .themes: "Themes"
    case .sessions: "Sessions"
    case .voice: "Voice"
    case .notifications: "Notifications"
    case .servers: "Servers"
    case .experimental: "Experimental"
    case let .experiment(id): ExperimentalFeature(rawValue: id)?.title ?? "Experimental"
    case .developer: "Developer"
    }
  }
}

extension StoreOf<HomeFeature> {
  /// Whether the action can go now: a new session needs the server, so
  /// offline the page stays.
  func canTryWhatsNew(_ destination: WhatsNewEntry.Destination) -> Bool {
    switch destination {
    case .newSession, .prompt: self.connectionStatus != .disconnected
    default: true
    }
  }

  /// Notifications are hidden, not disabled, where the build has none.
  func offersWhatsNew(_ destination: WhatsNewEntry.Destination) -> Bool {
    destination != .notifications || self.notificationPermission != nil
  }
}

extension View {
  /// The Settings page the action on `entryID`'s page asked for, pushed over it.
  func whatsNewSettingsPage(_ store: StoreOf<HomeFeature>, over entryID: String) -> some View {
    navigationDestination(item: Binding(
      get: { store.whatsNew.settingsPage?.entryID == entryID ? store.whatsNew.settingsPage?.destination : nil },
      set: { if $0 == nil, store.whatsNew.settingsPage?.entryID == entryID { store.send(.whatsNew(.settingsPageClosed)) } }
    )) { destination in
      WhatsNewSettingsPage(destination: destination, store: store)
    }
  }
}

/// The Settings page itself, as Settings shows it.
private struct WhatsNewSettingsPage: View {
  let destination: WhatsNewEntry.SettingsDestination
  let store: StoreOf<HomeFeature>

  var body: some View {
    switch destination {
    case .themes: ThemesSettingsView { store.send(.settings($0)) }
    case .sessions:
      SessionsSettingsView(
        defaultDirectory: store.defaultDirectory,
        openAtLaunch: store.openAtLaunch,
        openAtLaunchTitle: store.openAtLaunchTitle
      ) { store.send(.settings($0)) }
    case .voice: VoiceSettingsView(server: store.server, sessions: store.sessions) { store.send(.settings($0)) }
    case .notifications: NotificationSettingsView(store: store)
    case .servers: WhatsNewServerPage(store: store)
    case .experimental: ExperimentalSettingsView { store.send(.settings($0)) }
    case let .experiment(id):
      ExperimentalSettingsView(send: { store.send(.settings($0)) }, focus: ExperimentalFeature(rawValue: id))
    case .developer: DiagnosticsView(server: store.server) { store.send(.settings($0)) }
    }
  }
}
