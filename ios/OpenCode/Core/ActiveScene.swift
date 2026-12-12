import Dependencies
import SwiftUI
import Synchronization
import UIKit

/// Whether the device runs several windows of the app (iPad), noted once
/// at launch (`SceneWindows.install`). An iPhone has one window, and every
/// multi-window path stays off there, so it behaves exactly as it always has.
nonisolated enum MultipleWindows {
  private static let supported = Mutex(false)

  static var isSupported: Bool { supported.withLock { $0 } }

  @MainActor static func noteLaunch() {
    let supports = UIApplication.shared.supportsMultipleScenes
    supported.withLock { $0 = supports }
  }
}

/// Which window a window-dependent service (a share sheet, the photo picker,
/// a URL to open, full-screen media) belongs to when the app has several
/// iPad windows: the one the person last touched, which is the window of the
/// view that asked.
///
/// Touches are only tracked on iPad (`App/SceneWindows` installs
/// `ActiveSceneTracker` on each window). On iPhone nothing is tracked and
/// every lookup returns its `legacy` lookup unchanged, so one window behaves
/// exactly as before.
@MainActor
enum ActiveScene {
  private static weak var touched: UIWindowScene?

  static func noteTouch(in scene: UIWindowScene?) {
    if let scene, touched !== scene { touched = scene }
  }

  /// The window last touched, while it is still connected and in the
  /// foreground; nil when touches aren't tracked.
  static var current: UIWindowScene? {
    guard let touched, touched.activationState == .foregroundActive,
          UIApplication.shared.connectedScenes.contains(where: { $0 === touched })
    else { return nil }
    return touched
  }

  static func scene(_ legacy: @autoclosure () -> UIWindowScene?) -> UIWindowScene? {
    current ?? legacy()
  }

  static func window(_ legacy: @autoclosure () -> UIWindow?) -> UIWindow? {
    guard let current else { return legacy() }
    return current.keyWindow ?? current.windows.first { !$0.isHidden } ?? legacy()
  }

  /// The topmost controller to present over in `window`.
  static func presenter(in window: UIWindow?) -> UIViewController? {
    var top = window?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }

  private static func connectedScene(id: String?) -> UIWindowScene? {
    guard let id else { return nil }
    return UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.session.persistentIdentifier == id }
  }

  /// Opens a URL from the window that asked, so the app it opens appears
  /// beside that window; with one window, as `UIApplication.open` always has.
  @discardableResult
  static func open(
    _ url: URL,
    options: [UIApplication.OpenExternalURLOptionsKey: Any] = [:],
    from view: UIView? = nil,
    sceneID: String? = nil
  ) async -> Bool {
    let origin = view?.window?.windowScene ?? connectedScene(id: sceneID)
    guard MultipleWindows.isSupported || Self.current != nil,
          let current = origin ?? Self.current
    else {
      return await UIApplication.shared.open(url, options: options)
    }
    let sceneOptions = UIScene.OpenExternalURLOptions()
    sceneOptions.universalLinksOnly = options[.universalLinksOnly] as? Bool ?? false
    return await withCheckedContinuation { continuation in
      current.open(url, options: sceneOptions) { continuation.resume(returning: $0) }
    }
  }
}

/// The window a store runs in (Multiple Windows): each window's store sets
/// its own with `withDependencies`, so its reducers and effects can tell
/// whether their window is the one in use. With one window it always is.
nonisolated final class SceneWindow: @unchecked Sendable {
  let id = UUID()
  @MainActor weak var scene: UIWindowScene?

  init() {}

  @MainActor var sceneID: String? {
    scene?.session.persistentIdentifier
  }

  /// Attention haptics and announcements play only in the window in use, so
  /// two windows never buzz twice for one event.
  @MainActor var isFront: Bool {
    guard let current = ActiveScene.current, let scene else { return true }
    return current === scene
  }
}

nonisolated extension SceneWindow: DependencyKey {
  static let liveValue = SceneWindow()
  static var testValue: SceneWindow { SceneWindow() }
}

nonisolated extension DependencyValues {
  var sceneWindow: SceneWindow {
    get { self[SceneWindow.self] }
    set { self[SceneWindow.self] = newValue }
  }
}

/// Notes the window a touch lands in, then fails at once: it never claims,
/// delays or cancels a touch, so every other gesture sees it as before.
final class ActiveSceneTracker: UIGestureRecognizer {
  init() {
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
    requiresExclusiveTouchType = false
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    ActiveScene.noteTouch(in: view?.window?.windowScene)
    state = .failed
  }

  override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
  override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// A further window's `@Dependency(\.openURL)`: the library's default opens
/// from the app, which can't say which window asked. Untracked, it does
/// exactly what the default does.
extension OpenURLEffect {
  static let activeScene = OpenURLEffect { url in
    await ActiveScene.openFromStore(url)
  }
}

extension ActiveScene {
  fileprivate static func openFromStore(_ url: URL) async -> Bool {
    guard current != nil else {
      return await withCheckedContinuation { continuation in
        EnvironmentValues().openURL(url) { continuation.resume(returning: $0) }
      }
    }
    return await open(url)
  }
}
