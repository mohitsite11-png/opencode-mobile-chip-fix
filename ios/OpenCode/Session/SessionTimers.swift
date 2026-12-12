import ComposableArchitecture
import Foundation

/// Background timers `SessionFeature` starts on its own. Live sessions run all
/// three; reducer tests opt into the ones they exercise so unrelated tests do
/// not inherit background loops.
nonisolated struct SessionTimers: Equatable, Sendable {
  var watchdog = true
  var runEndCheck = true
  var requestRetry = true
  /// A reader back at the end lets go of the history they paged through.
  var windowReset = true
}

nonisolated extension SessionTimers: DependencyKey {
  static let liveValue = Self()
  static let testValue = Self(watchdog: false, runEndCheck: false, requestRetry: false, windowReset: false)
}

nonisolated extension DependencyValues {
  var sessionTimers: SessionTimers {
    get { self[SessionTimers.self] }
    set { self[SessionTimers.self] = newValue }
  }
}
