import ComposableArchitecture
import SwiftUI
import UIKit

/// Shows the tuning panel in a window of its own above the app (sheets,
/// Settings and the drawer included), only while tuning is on. Off, there's
/// no window, no socket, and every tunable reads its default.
@MainActor
final class TuningOverlay {
  static let shared = TuningOverlay()

  let store: StoreOf<TuningFeature> = Store(initialState: TuningFeature.State()) { TuningFeature() }
  private var window: TuningWindow?

  /// At launch: applies the saved switch (lab runs pass `-tuning-enabled YES`
  /// and `-tuning-link <opencode://tune…>`) and attaches when a scene activates.
  func start() {
    _ = NotificationCenter.default.addObserver(
      forName: UIScene.didActivateNotification, object: nil, queue: .main
    ) { notification in
      // Posted on the main queue, for a scene that's the main actor's.
      let scene = notification.object as? UIWindowScene
      MainActor.assumeIsolated {
        // Back from the background (a recording started from Control
        // Centre): slow motion carries on.
        AnimationTimeScale.shared.reapplyToWindows()
        TuningOverlay.shared.attachIfNeeded()
        if let scene { TuningOverlay.shared.installGestures(in: scene) }
      }
    }
    @Shared(.tuningEnabled) var enabled
    let launchPlayground = UserDefaults.standard.string(forKey: "tuning-playground").flatMap(TuningPlayground.init(argument:))
    // A launch argument arrives as the string "YES", which the shared key
    // doesn't read as a Bool.
    apply((enabled || UserDefaults.standard.bool(forKey: "tuning-enabled") || launchPlayground != nil) && TuningAccess.isAvailable)
    if let launchPlayground, TuningAccess.isAvailable {
      openPlayground(launchPlayground)
    }
  }

  /// Developer Mode changed: its gesture arrives with it, and outside Debug
  /// builds tuning leaves with it.
  func accessChanged() {
    if TuningAccess.isAvailable {
      if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
        .first(where: { $0.activationState == .foregroundActive }) {
        installGestures(in: scene)
      }
    } else if isEnabled {
      setEnabled(false)
    }
  }

  var isEnabled: Bool { TuningStore.shared.isEnabled }

  /// Settings → Diagnostics' switch.
  func setEnabled(_ isOn: Bool) {
    @Shared(.tuningEnabled) var enabled
    $enabled.withLock { $0 = isOn }
    apply(isOn)
  }

  /// The secret gesture: shows the panel from wherever you are, turning
  /// tuning on first if it was off, or hides it (and its button) again.
  func summon() {
    guard TuningAccess.isAvailable else { return }
    if !isEnabled { setEnabled(true) }
    store.send(.summoned)
  }

  /// The quick toggle: `1×` ↔ the last slow speed, turning tuning on first
  /// (for the speed badge) without showing the panel.
  func toggleSlowMotion() {
    guard TuningAccess.isAvailable else { return }
    if !isEnabled { setEnabled(true) }
    store.send(.slowMotionToggled)
  }

  private func installGestures(in scene: UIWindowScene) {
#if !APP_STORE
    // The app's own windows and the panel's, never the keyboard's.
    let windows = scene.windows.filter { $0 is TuningWindow || $0.windowLevel == .normal }
    guard !windows.isEmpty else { return }
    TuningGestures.install(
      on: windows,
      action: { TuningOverlay.shared.summon() },
      toggleSlowMotion: { TuningOverlay.shared.toggleSlowMotion() }
    )
#endif
  }

  /// Takes an `opencode://tune` link (the tune page's QR code, scanned with
  /// the Camera) where tuning is available: turns tuning on and pairs with
  /// that Mac, whose page then does the tuning. Returns whether the link was
  /// a tune link, so nothing else tries to open it.
  func open(_ url: URL) -> Bool {
    guard url.scheme == "opencode", url.host == "tune" else { return false }
    pair(url.absoluteString)
    return true
  }

  /// Pairs with the Mac a tune link names (Settings' Paste Tune Link).
  @discardableResult
  func pair(_ text: String) -> Bool {
    guard TuningAccess.isAvailable, TuningLink(text) != nil else { return false }
    if !isEnabled { setEnabled(true) }
    store.send(.linkReceived(text))
    return true
  }

  func unpair() {
    store.send(.disconnectTapped)
  }

  /// Opens or closes an in-app tuning playground, turning tuning on first if
  /// it was off.
  func openPlayground(_ playground: TuningPlayground?) {
    guard TuningAccess.isAvailable else { return }
    if playground != nil, !isEnabled { setEnabled(true) }
    store.send(.playgroundSelected(playground))
  }

  private func apply(_ isOn: Bool) {
    TuningStore.shared.setEnabled(isOn)
    if isOn {
      Motion.register()
      ComposerMorphTunables.registerPlusMenuSheet()
      ComposerAutocompleteTunables.register()
      attachIfNeeded()
      store.send(.task)
    } else {
      store.send(.stopped)
      window?.isHidden = true
      window = nil
    }
  }

  private func attachIfNeeded() {
    guard isEnabled, window == nil,
          let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
    let window = TuningWindow(windowScene: scene)
    let host = TuningHostingController(rootView: TuningOverlayView(store: store, window: window))
    host.view.backgroundColor = .clear
    window.rootViewController = host
    window.windowLevel = .normal + 1
    window.backgroundColor = .clear
    window.isHidden = false
    self.window = window
    installGestures(in: scene)
  }
}

/// Takes only touches on the panel (or its pill or tab); everything else
/// reaches the app beneath, so the gestures it tunes keep working around
/// it. Never becomes key, so the app keeps the keyboard.
final class TuningWindow: UIWindow {
  /// The panel's, pill's and tab's frames, in this window.
  var interactiveFrames: [String: CGRect] = [:]
  /// Off as soon as the panel starts closing, so its frame stops taking
  /// touches before its exit finishes.
  var isPanelShown = false

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard let hit = super.hitTest(point, with: event) else { return nil }
    // A menu the panel opened is drawn above it in this window, often past
    // the panel's edges: it takes its own touches (and a tap beside it
    // closes it rather than reaching the app).
    if let root = rootViewController?.view, !hit.isDescendant(of: root) { return hit }
    // Measured frames include each control's transparent 44 pt target.
    let takes = isPanelShown && interactiveFrames.values.contains { $0.contains(point) }
    return takes ? hit : nil
  }

  override var canBecomeKey: Bool { false }
}

/// Leaves the status bar to the app's window.
private final class TuningHostingController: UIHostingController<TuningOverlayView> {
  private var appController: UIViewController? {
    var controller = view.window?.windowScene?.windows
      .first(where: { !($0 is TuningWindow) && !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController != nil })?
      .rootViewController
    while let presented = controller?.presentedViewController { controller = presented }
    return controller
  }

  override var preferredStatusBarStyle: UIStatusBarStyle { appController?.preferredStatusBarStyle ?? .default }
  override var prefersStatusBarHidden: Bool { appController?.prefersStatusBarHidden ?? false }
}
