import ComposableArchitecture
import Foundation

/// Settings › Controls & Shortcuts: every way into OpenCode from outside it
/// (controls, Live Activities, Siri and Shortcuts, the share sheet), with a
/// sample Live Activity to try. The page lists; only the sample and the
/// notification settings act.
@Reducer
struct ControlsAndShortcutsFeature {
  @ObservableState
  struct State: Equatable {
    /// Live Activities on for OpenCode in iOS Settings.
    var liveActivitiesEnabled = true
    var sample: Sample = .idle
  }

  enum Sample: Equatable {
    case idle, starting, showing, failed
  }

  enum Action: Equatable {
    case task
    case liveActivitiesEnabledChanged(Bool)
    case showSampleTapped
    case sampleStarted(Bool)
    case endSampleTapped
    /// Its minute passed, or Stop was tapped on it.
    case sampleEnded
    case disappeared
    case notificationSettingsTapped
  }

  nonisolated enum CancelID: Hashable, Sendable { case sample }

  /// How long the sample stays before it ends by itself.
  static let sampleDuration: Duration = .seconds(60)
  static let sampleTitle = "Sample Live Activity"

  @Dependency(\.dictationLiveActivity) var liveActivity
  @Dependency(\.notificationPermission) var notificationPermission
  @Dependency(\.continuousClock) var clock
  @Dependency(\.date.now) var now
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        let liveActivity = liveActivity
        return .run { send in
          for await isEnabled in liveActivity.enablement() {
            await send(.liveActivitiesEnabledChanged(isEnabled))
          }
        }

      case let .liveActivitiesEnabledChanged(isEnabled):
        state.liveActivitiesEnabled = isEnabled
        return .none

      case .showSampleTapped:
        guard state.liveActivitiesEnabled, state.sample == .idle || state.sample == .failed else { return .none }
        state.sample = .starting
        haptics.play(.tap)
        let content = DictationActivityAttributes.ContentState(title: Self.sampleTitle, startedAt: now)
        let liveActivity = liveActivity
        return .run { send in
          await send(.sampleStarted(await liveActivity.showSample(content)))
        }

      case let .sampleStarted(shown):
        guard state.sample == .starting else { return .none }
        guard shown else {
          state.sample = .failed
          haptics.play(.error)
          return .none
        }
        state.sample = .showing
        let liveActivity = liveActivity
        let clock = clock
        return .merge(
          .run { send in
            try await clock.sleep(for: Self.sampleDuration)
            await send(.sampleEnded)
          },
          // Its Stop ends it (Home ends the activity, as for any Stop no
          // recording owns); the page follows.
          .run { send in
            for await command in liveActivity.commands() where command == .stop {
              await send(.sampleEnded)
              return
            }
          }
        )
        .cancellable(id: CancelID.sample, cancelInFlight: true)

      case .endSampleTapped:
        guard state.sample == .showing else { return .none }
        haptics.play(.cancel)
        return endSample(&state)

      case .sampleEnded:
        guard state.sample == .showing else { return .none }
        return endSample(&state)

      case .disappeared:
        // The page's store goes with it, and its timer with the store.
        guard state.sample == .showing || state.sample == .starting else { return .none }
        return endSample(&state)

      case .notificationSettingsTapped:
        let notificationPermission = notificationPermission
        return .run { _ in _ = await notificationPermission.openSettings() }
      }
    }
  }

  private func endSample(_ state: inout State) -> Effect<Action> {
    state.sample = .idle
    let liveActivity = liveActivity
    return .merge(
      .cancel(id: CancelID.sample),
      .run { _ in await liveActivity.endSample() }
    )
  }
}
