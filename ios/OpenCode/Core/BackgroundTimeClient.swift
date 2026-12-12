import ComposableArchitecture
import UIKit

/// Keeps the app running for a short while after it leaves the screen, so a
/// quick trip to another app comes back to a session the event stream kept
/// up to date (`HomeFeature.liveUpdatesAfterLeaving`).
nonisolated struct BackgroundTimeClient: Sendable {
  /// Holds background time for up to `seconds`, until the effect is
  /// cancelled or the system takes it back.
  var hold: @Sendable (_ name: String, _ seconds: Double) async -> Void
}

nonisolated extension BackgroundTimeClient: DependencyKey {
  static let liveValue = Self { name, seconds in
#if DEBUG
    // XCUITest reports an app it terminates while it still holds background
    // time as a crash, and lab tests terminate it constantly: the lab holds
    // none unless a test asks for it.
    let process = ProcessInfo.processInfo
    if process.environment["OPENCODE_LAB_SERVER_URL"] != nil, !process.arguments.contains("-lab-keep-alive") { return }
#endif
    let task = await BackgroundTaskAssertion(name: name)
    try? await Task.sleep(for: .seconds(seconds))
    await task.end()
  }
  static let testValue = Self { _, _ in }
}

nonisolated extension DependencyValues {
  var backgroundTime: BackgroundTimeClient {
    get { self[BackgroundTimeClient.self] }
    set { self[BackgroundTimeClient.self] = newValue }
  }
}
