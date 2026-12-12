import ComposableArchitecture
import UIKit

/// Keeps the screen from dimming and locking while a voice call is live and
/// the app is in the foreground (`AppFeature.State.keepsScreenAwake`).
nonisolated struct ScreenAwakeClient: Sendable {
  /// True disables the idle timer; false enables it again, but only if this
  /// client was the one that disabled it, so other code that keeps the screen
  /// awake is never overruled. Synchronous on the main actor, so quick flips
  /// land in order.
  var set: @MainActor @Sendable (Bool) -> Void
}

nonisolated extension ScreenAwakeClient: DependencyKey {
  static let liveValue = Self(set: { awake in IdleTimerHold.shared.set(awake) })
  static let testValue = Self(set: { _ in })
}

nonisolated extension DependencyValues {
  var screenAwake: ScreenAwakeClient {
    get { self[ScreenAwakeClient.self] }
    set { self[ScreenAwakeClient.self] = newValue }
  }
}

@MainActor
private final class IdleTimerHold {
  fileprivate static let shared = IdleTimerHold()
  private var isHeld = false

  func set(_ awake: Bool) {
    let application = UIApplication.shared
    if awake, !isHeld, !application.isIdleTimerDisabled {
      application.isIdleTimerDisabled = true
      isHeld = true
    } else if !awake, isHeld {
      application.isIdleTimerDisabled = false
      isHeld = false
    }
  }
}
