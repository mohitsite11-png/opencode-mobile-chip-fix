import ComposableArchitecture
import SwiftUI

/// Settings → Notifications: this iPhone's permission and whether the server
/// runs the notify plugin, with a way to have OpenCode install it.
struct NotificationSettingsView: View {
  let store: StoreOf<HomeFeature>
  @Shared(.inAppNoticeMode) private var noticeMode: InAppNoticeMode

  var body: some View {
    List {
      Section {
        HStack {
          Text("Allow Notifications")
          Spacer()
          Text(store.notificationPermission == .enabled ? "On" : "Off").foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        if store.notificationPermission != .enabled {
          Button(store.notificationPermission == .disabled ? "Open iOS Settings" : "Turn On Notifications") {
            store.send(.enableNotificationsTapped)
          }
          .disabled(store.isRequestingNotifications)
        }
        if let error = store.notificationSetupError {
          Text(error).font(.footnote).foregroundStyle(.red)
        }
      } header: {
        Text("This \(ThisDevice.name)")
      } footer: {
        if store.notificationPermission == .disabled {
          Text("Notifications are off. Turn on Allow Notifications in iOS Settings.")
        } else {
          Text("Notifications pass through a relay that keeps nothing: no account, no history, no logs. Only sessions started on this \(ThisDevice.name) notify it.")
        }
      }

      Section {
        HStack {
          Text("Notify Plugin")
          Spacer()
          switch store.notifyPlugin {
          case .checking, nil:
            ProgressView().controlSize(.small)
          case .checked(.active):
            Text("Installed").foregroundStyle(.secondary)
          case .checked(.inactive):
            Text("Not running").foregroundStyle(.secondary)
          case .checked(.missing):
            Text("Not installed").foregroundStyle(.secondary)
          case .failed:
            Text("Couldn’t check status").foregroundStyle(.secondary)
          }
        }
        .accessibilityElement(children: .combine)
        if store.notifyPlugin == .checked(.missing) || store.notifyPlugin == .checked(.inactive) {
          Button("Set Up with OpenCode") { store.send(.notifyPluginSetUpTapped) }
            .disabled(store.connectionStatus == .disconnected)
        }
        Button("Check Again") { store.send(.notifyPluginCheckRequested) }
          .disabled(store.notifyPlugin == .checking)
      } header: {
        Text("Server")
      } footer: {
        switch store.notifyPlugin {
        case .checked(.missing), .checked(.inactive):
          Text("Set Up opens a new session with a prompt asking OpenCode to add the plugin to your global config. Review it, tap Send, then check again.")
        case .checked(.active):
          Text("Sessions you start on this \(ThisDevice.name) notify you when they finish.")
        default:
          Text("The server needs the OpenCode notify plugin to send notifications.")
        }
      }

      Section {
        SettingsMenuRow(
          "In-App Notices",
          value: noticeMode.title,
          selection: Binding(
            get: { noticeMode },
            set: { store.send(.settings(.inAppNoticeModeChanged($0))) }
          )
        ) {
          ForEach(InAppNoticeMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .accessibilityIdentifier("experimental-in-app-notices")
      } footer: {
        Text("Names sessions needing your input or finishing at the drawer button.")
      }
    }
    .navigationTitle("Notifications")
    .screenName("Settings › Notifications")
    .navigationBarTitleDisplayMode(.inline)
    .task {
      store.send(.notificationSettingsRequested)
      store.send(.notifyPluginCheckRequested)
    }
  }
}
