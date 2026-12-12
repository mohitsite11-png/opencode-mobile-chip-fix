import UIKit

/// Who gets tuning: Debug builds always; any other build (TestFlight, the
/// App Store) only while Settings › Diagnostics › Developer Mode is on.
nonisolated enum TuningAccess {
  static var isAvailable: Bool {
#if APP_STORE
    // The App Store build has no tuning: every tunable reads its baked value.
    false
#else
    (InternalBuild.isDebug && !actsAsRelease) || DeveloperMode.isEnabled
#endif
  }

  /// DEBUG lab runs pass `-tuning-as-release YES` to check the gate.
  static var actsAsRelease: Bool {
    #if DEBUG
    UserDefaults.standard.bool(forKey: "tuning-as-release")
    #else
    false
    #endif
  }
}

#if !APP_STORE
/// The secret way in: a three-finger double tap, or four fingers held for
/// 0.45 s, anywhere in the app shows the tuning panel (turning tuning on if
/// it was off) and hides it again, wherever `TuningAccess` allows. The
/// recognizers sit on the windows themselves, never delay or cancel a touch,
/// and recognize alongside everything else, so ordinary use can't tell
/// they're there. In a focused text field iOS takes the three-finger double
/// tap for Undo; the four-finger hold works there.
///
/// A two-finger triple tap toggles Slow Motion (`1×` ↔ the last slow speed)
/// without the panel, so it can be flipped mid screen recording. It needs
/// exactly two fingers, so the three- and four-finger gestures never trip it.
@MainActor
enum TuningGestures {
  private static let delegate = SimultaneousDelegate()
  private static var installed = NSHashTable<UIWindow>.weakObjects()

  /// Adds the recognizers to each window that lacks them.
  static func install(
    on windows: [UIWindow],
    action: @escaping @MainActor () -> Void,
    toggleSlowMotion: @escaping @MainActor () -> Void
  ) {
    guard TuningAccess.isAvailable else { return }
    for window in windows where !installed.contains(window) {
      installed.add(window)
      for recognizer in makeRecognizers(action: action, toggleSlowMotion: toggleSlowMotion) {
        window.addGestureRecognizer(recognizer)
      }
    }
  }

  static func makeRecognizers(
    action: @escaping @MainActor () -> Void,
    toggleSlowMotion: @escaping @MainActor () -> Void = {}
  ) -> [UIGestureRecognizer] {
    let doubleTap = Recognizer.tap(action: action)
    doubleTap.numberOfTapsRequired = 2
    doubleTap.numberOfTouchesRequired = 3
    doubleTap.name = "tuning-summon"
    let hold = Recognizer.hold(action: action)
    hold.numberOfTouchesRequired = 4
    hold.minimumPressDuration = 0.45
    hold.name = "tuning-summon"
    let slowMotion = Recognizer.tap(action: toggleSlowMotion)
    slowMotion.numberOfTapsRequired = 3
    slowMotion.numberOfTouchesRequired = 2
    slowMotion.name = "tuning-slow-motion"
    for recognizer in [doubleTap, hold, slowMotion] as [UIGestureRecognizer] {
      recognizer.cancelsTouchesInView = false
      recognizer.delaysTouchesBegan = false
      recognizer.delaysTouchesEnded = false
      recognizer.delegate = delegate
    }
    return [doubleTap, hold, slowMotion]
  }

  /// Never in the way: recognizes with every other recognizer.
  private final class SimultaneousDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
      true
    }
  }

  private enum Recognizer {
    static func tap(action: @escaping @MainActor () -> Void) -> UITapGestureRecognizer {
      let target = Target { recognizer in if recognizer.state == .ended { action() } }
      let recognizer = UITapGestureRecognizer(target: target, action: #selector(Target.fire(_:)))
      target.retain(on: recognizer)
      return recognizer
    }

    static func hold(action: @escaping @MainActor () -> Void) -> UILongPressGestureRecognizer {
      let target = Target { recognizer in if recognizer.state == .began { action() } }
      let recognizer = UILongPressGestureRecognizer(target: target, action: #selector(Target.fire(_:)))
      target.retain(on: recognizer)
      return recognizer
    }
  }

  private final class Target: NSObject {
    private static var key: UInt8 = 0
    let handler: @MainActor (UIGestureRecognizer) -> Void

    init(_ handler: @escaping @MainActor (UIGestureRecognizer) -> Void) {
      self.handler = handler
    }

    /// A recognizer holds its target weakly; the recognizer keeps this one.
    func retain(on recognizer: UIGestureRecognizer) {
      objc_setAssociatedObject(recognizer, &Self.key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc func fire(_ recognizer: UIGestureRecognizer) { handler(recognizer) }
  }
}
#endif
