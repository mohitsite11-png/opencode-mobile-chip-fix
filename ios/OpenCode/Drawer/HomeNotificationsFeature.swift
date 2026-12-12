import ComposableArchitecture
import Foundation

@Reducer
struct HomeNotificationsFeature {
  @ObservableState
  struct Status: Equatable {
    /// Nil until read, and while this build offers no notifications.
    var notificationPermission: NotificationPermission?
    var isRequestingNotifications = false
    var notificationSetupError: String?
    /// The server half of notifications, read when Notifications opens.
    var notifyPlugin: NotifyPluginCheck?
  }

  enum NotifyPluginCheck: Equatable {
    case checking
    case checked(OpenCodeNotifyPluginStatus)
    case failed
  }

  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var status = Status()
  }

  enum Action: Equatable {
    case notificationSettingsRequested
    case notificationPermissionLoaded(NotificationPermission)
    case enableNotificationsTapped
    case notificationPermissionRequested(NotificationPermission)
    case notificationSettingsOpened(Bool)
    case notifyPluginCheckRequested
    case notifyPluginChecked(OpenCodeNotifyPluginStatus?)
  }

  @Dependency(\.notificationPermission) var notificationPermission
  @Dependency(\.sessionNotifications) var sessionNotifications
  @Dependency(\.openCodeClient) var openCodeClient

  private nonisolated enum CancelID { case notifyPlugin }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .notificationSettingsRequested:
        guard sessionNotifications.isAvailable else { return .none }
        return .run { send in
          await send(.notificationPermissionLoaded(await notificationPermission.status()))
        }

      case let .notificationPermissionLoaded(permission):
        state.status.notificationPermission = permission
        guard permission == .enabled else { return .none }
        // Mint ahead so the next Send rarely waits on the relay.
        let server = state.server
        return .run { _ in await sessionNotifications.prepare(server) }

      case .enableNotificationsTapped:
        guard !state.status.isRequestingNotifications else { return .none }
        state.status.notificationSetupError = nil
        state.status.isRequestingNotifications = true
        if state.status.notificationPermission == .disabled || state.status.notificationPermission == .enabled {
          return .run { send in
            await send(.notificationSettingsOpened(await notificationPermission.openSettings()))
          }
        }
        return .run { send in
          await send(.notificationPermissionRequested(await notificationPermission.request()))
        }

      case let .notificationPermissionRequested(permission):
        state.status.isRequestingNotifications = false
        if permission == .notDetermined {
          state.status.notificationSetupError = "Couldn’t request permission. Try again."
        }
        return .send(.notificationPermissionLoaded(permission))

      case let .notificationSettingsOpened(opened):
        state.status.isRequestingNotifications = false
        if !opened { state.status.notificationSetupError = "Couldn’t open Settings. Open iOS Settings and choose Notifications → OpenCode." }
        return .none

      case .notifyPluginCheckRequested:
        state.status.notifyPlugin = .checking
        let server = state.server
        return .run { send in
          let status = try? await openCodeClient.notifyPluginStatus(server)
          await send(.notifyPluginChecked(status))
        }
        .cancellable(id: CancelID.notifyPlugin, cancelInFlight: true)

      case let .notifyPluginChecked(status):
        state.status.notifyPlugin = status.map { .checked($0) } ?? .failed
        return .none

      }
    }
  }
}

// Keep Home's public actions stable for AppFeature, views, and existing tests.
extension HomeFeature.Action.AllCasePaths {
  var notifications: AnyCasePath<HomeFeature.Action, HomeNotificationsFeature.Action> {
    AnyCasePath(
      embed: { action in
        switch action {
        case .notificationSettingsRequested: .notificationSettingsRequested
        case let .notificationPermissionLoaded(value): .notificationPermissionLoaded(value)
        case .enableNotificationsTapped: .enableNotificationsTapped
        case let .notificationPermissionRequested(value): .notificationPermissionRequested(value)
        case let .notificationSettingsOpened(value): .notificationSettingsOpened(value)
        case .notifyPluginCheckRequested: .notifyPluginCheckRequested
        case let .notifyPluginChecked(value): .notifyPluginChecked(value)
        }
      },
      extract: { action in
        switch action {
        case .notificationSettingsRequested: .notificationSettingsRequested
        case let .notificationPermissionLoaded(value): .notificationPermissionLoaded(value)
        case .enableNotificationsTapped: .enableNotificationsTapped
        case let .notificationPermissionRequested(value): .notificationPermissionRequested(value)
        case let .notificationSettingsOpened(value): .notificationSettingsOpened(value)
        case .notifyPluginCheckRequested: .notifyPluginCheckRequested
        case let .notifyPluginChecked(value): .notifyPluginChecked(value)
        default: nil
        }
      }
    )
  }
}
