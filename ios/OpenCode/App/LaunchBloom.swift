import ComposableArchitecture
import SwiftUI
import UIKit

// The controller name stays stable for deep-link cancellation and tuning replay.
// Cold launch keeps iOS's launch screen (plain `LaunchBackground`) until content
// is ready, then cuts to it: no logo, snapshot, shader, scale or blur.
nonisolated enum LaunchTunables {
  static let fade = Tunable<Double>("launch.fade.duration", "Content crossfade", default: 0, in: 0...0.12, step: 0.01)
  /// Longest the blank cover waits for content before showing the app's own
  /// loading or offline state (an unreachable server never sends a snapshot).
  static let timeout = Tunable<Double>("launch.timeout", "Cover timeout", default: 1.5, in: 0.5...4, step: 0.1)

  static func register(in store: TuningStore = .shared) {
    store.register(fade, timeout)
  }
}

nonisolated enum LaunchBloomPolicy {
  static func shouldRun(
    hasCompletedColdLaunch: Bool,
    isPlaygroundMode: Bool = false,
    applicationState: UIApplication.State = .active,
    sceneActivationState: UIScene.ActivationState? = .foregroundActive
  ) -> Bool {
    !hasCompletedColdLaunch && !isPlaygroundMode && applicationState != .background
      && (sceneActivationState == .foregroundActive || sceneActivationState == .foregroundInactive)
  }

  /// Seconds the cover takes to leave once content is ready. 0 is a hard cut;
  /// Reduce Motion always cuts.
  static func handoffDuration(reducedMotion: Bool, fade: Double = LaunchTunables.fade.value) -> Double {
    reducedMotion ? 0 : min(0.12, max(0, fade))
  }
}

private final class LaunchPassthroughView: UIView {
  var onTouch: (() -> Void)?
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    if event?.allTouches?.contains(where: { $0.phase == .began }) == true { onTouch?() }
    return nil
  }
}

@MainActor
final class LaunchBloomController {
  fileprivate static let shared = LaunchBloomController()
  static var coldLaunchController: LaunchBloomController { shared }
  /// How long a Tuning replay holds the blank cover, standing in for a slow load.
  static let replayHold: Double = 1

  static func completeColdLaunch() { shared.complete() }
  static func replay(reducedMotion: Bool? = nil, colorScheme: ColorScheme? = nil) {
    shared.replay(reducedMotion: reducedMotion, colorScheme: colorScheme)
  }

  init() {
    @Dependency(\.continuousClock) var clock
    self.clock = clock
  }

  var applicationStateProvider: () -> UIApplication.State = { UIApplication.shared.applicationState }
  var sceneActivationStateProvider: (UIWindow) -> UIScene.ActivationState? = { $0.windowScene?.activationState }
  var hasCompletedColdLaunch = false
  /// The cover's timeout clock, from the clock dependency.
  var clock: any Clock<Duration>
  private(set) var isRunning = false
  private(set) var isLeaving = false
  /// Content readiness matters until the first attach decides, and while a cover waits on it.
  var needsContentReadiness: Bool { !hasCompletedColdLaunch || isRunning }
  private weak var targetWindow: UIWindow?
  private weak var lastKnownWindow: UIWindow?
  private var container: LaunchPassthroughView?
  private var reducedMotion = false
  private var backgroundObserver: NSObjectProtocol?
  private var timeoutTask: Task<Void, Never>?
  private var isReplay = false
  private var mountedAt: CFTimeInterval = 0

  func attachIfNeeded(to window: UIWindow, isPlaygroundMode: Bool, isContentReady: Bool,
                      reducedMotion: Bool, colorScheme: ColorScheme) {
    lastKnownWindow = window
    if isRunning {
      updateEnvironment(isContentReady: isContentReady, reducedMotion: reducedMotion, colorScheme: colorScheme)
      return
    }
    let run = LaunchBloomPolicy.shouldRun(
      hasCompletedColdLaunch: hasCompletedColdLaunch, isPlaygroundMode: isPlaygroundMode,
      applicationState: applicationStateProvider(), sceneActivationState: sceneActivationStateProvider(window)
    )
    hasCompletedColdLaunch = true
    // The cached session/home is already the first app frame. No cover.
    guard run, !isContentReady else { return }
    mount(in: window, reducedMotion: reducedMotion, colorScheme: colorScheme)
  }

  /// A blank `LaunchBackground` cover, identical to iOS's launch screen, so the
  /// hand-off from the system splash is invisible.
  private func mount(in window: UIWindow, reducedMotion: Bool, colorScheme: ColorScheme) {
    LaunchTunables.register()
    let cover = LaunchPassthroughView(frame: window.bounds)
    cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    cover.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
    cover.backgroundColor = UIColor(named: "LaunchBackground")
    cover.layer.zPosition = 100
    cover.isAccessibilityElement = false
    cover.onTouch = { [weak self] in self?.reveal() }
    window.addSubview(cover)
    container = cover
    targetWindow = window
    self.reducedMotion = reducedMotion || UIAccessibility.isReduceMotionEnabled
    isRunning = true
    isLeaving = false
    mountedAt = CACurrentMediaTime()
    backgroundObserver = NotificationCenter.default.addObserver(
      forName: UIScene.didEnterBackgroundNotification, object: window.windowScene, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.complete() }
    }
    LabMarks.mark("launch_bloom_start")
    let clock = clock
    let timeout = isReplay ? Self.replayHold : LaunchTunables.timeout.value
    timeoutTask = Task { @MainActor [weak self] in
      try? await clock.sleep(for: .seconds(timeout))
      guard !Task.isCancelled else { return }
      self?.reveal()
    }
  }

  func updateEnvironment(isContentReady: Bool, reducedMotion: Bool, colorScheme: ColorScheme) {
    guard isRunning else { return }
    guard targetWindow.map(isForeground(in:)) == true else { complete(); return }
    self.reducedMotion = reducedMotion || UIAccessibility.isReduceMotionEnabled
    container?.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
    if isContentReady, !isReplay { reveal() }
  }

  private func isForeground(in window: UIWindow) -> Bool {
    window.windowScene != nil && LaunchBloomPolicy.shouldRun(
      hasCompletedColdLaunch: false,
      applicationState: applicationStateProvider(),
      sceneActivationState: sceneActivationStateProvider(window)
    )
  }

  /// Content is ready (or a touch arrived): cut to it, or crossfade for at most 120 ms.
  func reveal() {
    guard isRunning, !isLeaving, let container else { return }
    isLeaving = true
    LabMarks.mark("launch_content_ready", values: ["offsetMs": Int((CACurrentMediaTime() - mountedAt) * 1000)])
    let duration = LaunchBloomPolicy.handoffDuration(reducedMotion: reducedMotion)
    guard duration > 0 else { complete(); return }
    // A fade eases out (only progress and loops run linear).
    UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
      container.alpha = 0
    } completion: { [weak self, weak container] _ in
      guard let self, container != nil, self.container === container else { return }
      self.complete()
    }
  }

  func replay(in explicitWindow: UIWindow? = nil, reducedMotion: Bool? = nil, colorScheme: ColorScheme? = nil) {
    complete()
    guard let window = explicitWindow ?? lastKnownWindow
      ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive })?.keyWindow,
      isForeground(in: window) else { return }
    // A replay demonstrates a genuine wait (its timeout is the hold); real
    // launches have no artificial delay.
    isReplay = true
    mount(in: window, reducedMotion: reducedMotion ?? false,
          colorScheme: colorScheme ?? (window.traitCollection.userInterfaceStyle == .dark ? .dark : .light))
  }

  func complete() {
    hasCompletedColdLaunch = true
    guard isRunning else { return }
    isRunning = false
    isLeaving = false
    isReplay = false
    timeoutTask?.cancel()
    timeoutTask = nil
    if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    backgroundObserver = nil
    container?.layer.removeAllAnimations()
    container?.removeFromSuperview()
    container = nil
    targetWindow = nil
    LabMarks.mark("launch_bloom_done")
  }
}

/// Window attachment happens before the first app frame, preserving the system
/// launch background until real content is ready. Never samples the root view.
struct LaunchBloomWindowInstaller: UIViewRepresentable {
  var isPlaygroundMode: Bool
  var isContentReady: Bool
  var reducedMotion: Bool
  var colorScheme: ColorScheme

  func makeUIView(context: Context) -> InstallerView {
    let view = InstallerView()
    view.isUserInteractionEnabled = false
    view.isHidden = true
    view.configure(with: self)
    return view
  }

  func updateUIView(_ view: InstallerView, context: Context) { view.configure(with: self) }

  final class InstallerView: UIView {
    private var latest: LaunchBloomWindowInstaller?

    func configure(with installer: LaunchBloomWindowInstaller) {
      latest = installer
      attach()
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      attach()
    }

    private func attach() {
      guard let window, let installer = latest else { return }
      LaunchBloomController.shared.attachIfNeeded(
        to: window, isPlaygroundMode: installer.isPlaygroundMode, isContentReady: installer.isContentReady,
        reducedMotion: installer.reducedMotion, colorScheme: installer.colorScheme
      )
    }
  }
}

private struct LaunchBloomColdStartModifier: ViewModifier {
  var isContentReady: Bool
  var isPlaygroundMode: Bool
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.colorScheme) private var colorScheme

  func body(content: Content) -> some View {
    content.background(
      LaunchBloomWindowInstaller(isPlaygroundMode: isPlaygroundMode, isContentReady: isContentReady,
                                 reducedMotion: reducedMotion, colorScheme: colorScheme)
        .frame(width: 0, height: 0)
    )
  }
}

extension View {
  func launchBloomColdStart(isContentReady: Bool, isPlaygroundMode: Bool) -> some View {
    modifier(LaunchBloomColdStartModifier(isContentReady: isContentReady, isPlaygroundMode: isPlaygroundMode))
  }
}
