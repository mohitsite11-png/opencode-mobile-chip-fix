import Dependencies
import UIKit

/// Asks for time to finish work started in the foreground once the app
/// leaves it, such as Stop's request, which people tap right before locking
/// the phone.
nonisolated struct BackgroundTaskClient: Sendable {
  /// Begins an assertion named `name`; the returned closure ends it.
  var begin: @Sendable (_ name: String) async -> @Sendable () -> Void
}

nonisolated extension BackgroundTaskClient: DependencyKey {
  static let liveValue = BackgroundTaskClient { name in
    let task = await MainActor.run { BackgroundTaskAssertion(name: name) }
    return { Task { @MainActor in task.end() } }
  }
  static let testValue = BackgroundTaskClient { _ in {} }
}

nonisolated extension DependencyValues {
  var backgroundTask: BackgroundTaskClient {
    get { self[BackgroundTaskClient.self] }
    set { self[BackgroundTaskClient.self] = newValue }
  }
}

@MainActor
final class BackgroundTaskAssertion {
  private var id = UIBackgroundTaskIdentifier.invalid

  init(name: String) {
    id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
      MainActor.assumeIsolated { self?.end() }
    }
  }

  func end() {
    guard id != .invalid else { return }
    UIApplication.shared.endBackgroundTask(id)
    id = .invalid
  }
}
