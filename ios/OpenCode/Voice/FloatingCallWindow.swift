import ComposableArchitecture
import SwiftUI
import UIKit

/// The call the floating window shows, while it floats.
@MainActor
@Observable
final class FloatingCallWindowContent {
  var call: StoreOf<VoiceFeature>? {
    didSet { if let call { last = call } }
  }
  /// The call just gone, kept while its shape lands in the call button.
  var last: StoreOf<VoiceFeature>?
  /// The app scene's phase: a window of its own sits outside the SwiftUI
  /// scene, where `scenePhase` would read as background and pause the orb.
  var scenePhase: ScenePhase = .active
  /// What takes touches in this window; everything else reaches the app
  /// beneath. Each scene's window has its own.
  @ObservationIgnored var touchArea: FloatingCallTouchArea = .none
  /// The window floating the call: its scene's keyboard is the one that
  /// matters, measured in its space.
  @ObservationIgnored weak var hostWindow: UIWindow?
}

extension EnvironmentValues {
  /// The floating call's window, for the surface to say what takes touches.
  @Entry var floatingCallWindow: FloatingCallWindowContent?
}

/// Puts the floating call in a window of its own just above the app's, so
/// the orb stays over Settings, sheets, alerts and every other in-app
/// presentation while it keeps its place and drag. The keyboard, system
/// alerts and other apps' windows still sit above it, as does the tuning
/// panel. Placed anywhere in the app's window, it follows that window's
/// appearance and theme.
struct FloatingCallWindowAnchor: UIViewRepresentable {
  let call: StoreOf<VoiceFeature>?

  func makeUIView(context: Context) -> FloatingCallAnchorView { FloatingCallAnchorView() }

  func updateUIView(_ view: FloatingCallAnchorView, context: Context) {
    if view.content.call !== call { view.content.call = call }
    let phase = context.environment.scenePhase
    if view.content.scenePhase != phase { view.content.scenePhase = phase }
    view.sync()
  }

  static func dismantleUIView(_ view: FloatingCallAnchorView, coordinator: ()) {
    view.detach()
  }
}

/// Puts the window up while there's a call and takes it down once the call
/// has gone (after the orb's fade), so a scene without a call has none.
final class FloatingCallAnchorView: UIView {
  let content = FloatingCallWindowContent()
  private(set) var floating: FloatingCallWindow?
  private var teardown: Task<Void, Never>?
  lazy var touchRecovery = TouchRecovery(owner: .callOrb, inspect: { [weak self] in
    guard let self, let floating, content.touchArea != .none else { return nil }
    guard window != nil else { return .init(.detached, floating) }
    guard TouchRecovery.active(self) else { return nil }
    if content.call == nil || content.call?.phase.isTerminal == true { return .init(.closed, floating) }
    return nil
  }, release: { [weak self] in self?.content.touchArea = .none })

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    registerForTraitChanges([UITraitUserInterfaceStyle.self, AppThemeTrait.self]) { (view: FloatingCallAnchorView, _) in
      view.syncTraits()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { detach() } else { sync() }
  }

  func sync() {
    _ = touchRecovery
    FloatingCallCenter.shared.noteCall(content.call != nil, in: ObjectIdentifier(self))
    if content.call != nil {
      teardown?.cancel()
      teardown = nil
      attachIfNeeded()
    } else if floating != nil, teardown == nil {
      teardown = Task { @MainActor [weak self] in
        // After a landing (its 0.38 s spring, a little longer slowed down
        // in the lab), then the orb's fade.
        for _ in 0..<40 where FloatingCallCenter.shared.isLanding {
          try? await Task.sleep(for: .seconds(0.1))
        }
        try? await Task.sleep(for: .seconds(0.5))
        guard let self, !Task.isCancelled, content.call == nil else { return }
        teardown = nil
        removeWindow()
      }
    }
  }

  private func attachIfNeeded() {
    guard floating == nil, let scene = window?.windowScene else { return }
    let floating = FloatingCallWindow(windowScene: scene, content: content)
    content.hostWindow = floating
    let host = FloatingCallHostingController(rootView: FloatingCallWindowRoot(content: content))
    host.view.backgroundColor = .clear
    floating.rootViewController = host
    // Above the app's window (its sheets and alerts included), below the
    // tuning panel's (`.normal + 1`) and the keyboard's.
    floating.windowLevel = .normal + 0.5
    floating.backgroundColor = .clear
    floating.isHidden = false
    self.floating = floating
    syncTraits()
  }

  func detach() {
    teardown?.cancel()
    teardown = nil
    FloatingCallCenter.shared.noteCall(false, in: ObjectIdentifier(self))
    removeWindow()
  }

  private func removeWindow() {
    content.touchArea = .none
    content.last = nil
    floating?.isHidden = true
    floating?.rootViewController = nil
    floating = nil
  }

  private func syncTraits() {
    guard let floating else { return }
    floating.overrideUserInterfaceStyle = traitCollection.userInterfaceStyle
    floating.traitOverrides.appTheme = traitCollection.appTheme
  }
}

private struct FloatingCallWindowRoot: View {
  let content: FloatingCallWindowContent
  @Environment(\.floatingCallCenter) private var center

  /// How long the composer's own button takes to come back under a landed
  /// shape: the incoming button has to be there before the shape leaves.
  private static let buttonReturn = 0.15
  /// Read here: this window's root sits above the lab's environment override.
  private var reduceMotion: Bool { MotionReduce.isEnabled }

  var body: some View {
    // A hung-up call stays until its shape has landed in the call button.
    let call = content.call ?? (center.isLanding ? content.last : nil)
    ZStack {
      // A call that fails or drops hands over to its card: the orb fades
      // rather than vanishing. A hang-up has landed it in the call button by
      // now: it stays whole until the composer's own button is back under
      // it (`buttonReturn`), then fades off an identical one.
      if let call {
        // One surface per call: a call started while the last one's shape
        // was still landing or fading took over that shape's state (landed
        // in the button, no break-out) and never showed.
        FloatingCallOverlay(store: call)
          .id(ObjectIdentifier(call))
          .transition(.asymmetric(insertion: .identity, removal: .opacity))
      }
    }
    .animation(call == nil ? Motion.swap.animation(.exit, reduceMotion: reduceMotion, delay: Self.buttonReturn) : Motion.swap.animation(reduceMotion: reduceMotion), value: call != nil)
    .environment(\.scenePhase, content.scenePhase)
    .environment(\.floatingCallWindow, content)
#if DEBUG
    .transformEnvironment(\._accessibilityReduceMotion) { if OpenCodeLab.reducesMotion { $0 = true } }
#endif
  }
}

/// Takes only touches on the shape, or anywhere while the full sheet is up
/// (its own `content.touchArea`); everything else reaches the app beneath.
/// Never becomes key, so the app keeps the keyboard.
final class FloatingCallWindow: UIWindow {
  let content: FloatingCallWindowContent

  init(windowScene: UIWindowScene, content: FloatingCallWindowContent) {
    self.content = content
    super.init(windowScene: windowScene)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard let hit = super.hitTest(point, with: event) else { return nil }
    switch content.touchArea {
    case .none: return nil
    case .everywhere: return hit
    case let .frame(frame): return frame.contains(point) ? hit : nil
    }
  }

  override var canBecomeKey: Bool { false }
}

/// Leaves the status bar to the app's window.
private final class FloatingCallHostingController: UIHostingController<FloatingCallWindowRoot> {
  private var appController: UIViewController? {
    var controller = view.window?.windowScene?.windows
      .first(where: { !($0 is FloatingCallWindow) && !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController != nil })?
      .rootViewController
    while let presented = controller?.presentedViewController { controller = presented }
    return controller
  }

  override var preferredStatusBarStyle: UIStatusBarStyle { appController?.preferredStatusBarStyle ?? .default }
  override var prefersStatusBarHidden: Bool { appController?.prefersStatusBarHidden ?? false }
}
