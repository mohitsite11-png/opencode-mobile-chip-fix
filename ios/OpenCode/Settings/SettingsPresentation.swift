import ComposableArchitecture
import SwiftUI
import UIKit

/// Settings pushes full screen from the right over the drawer and the
/// session, with its own navigation stack: what's beneath parallaxes and
/// dims, and a back swipe from anywhere (`BackSwipeRules`) follows the finger and settles
/// with its speed. Back returns to what was showing, the open drawer exactly
/// as it was. Settings' pages push on its stack, and the edge swipe pops them
/// first. Under Reduce Motion Settings cross-fades in place.
///
/// Home stays mounted underneath, never covered by a navigation push: a
/// pushed-over root disappears for UIKit and SwiftUI, which would end and
/// restart the session's tasks (a call's start, its refresh) on the way back.
struct SettingsPresentation: ViewModifier {
  @Bindable var store: StoreOf<HomeFeature>
  /// Opened from the drawer's Manage Servers…: Settings arrives showing the
  /// server page.
  var focusesServers = false
  /// Tells Home when Settings covers it completely and at rest.
  let cover: SettingsCover
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// 0 closed, 1 open: the push, the swipe back, and the cross-fade.
  @State private var progress: CGFloat = 0
  @State private var isMounted = false
  @State private var width: CGFloat = 0
  @State private var navigator = SettingsNavigator()
  /// The swipe's release is animating the close with the finger's speed.
  @State private var isSwipeClosing = false
  @State private var swipeSpring = BackSwipeSpring()
  /// What the push shows, fixed as it opens so closing never swaps it.
  @State private var root = Root.settings

  /// Settings, or What’s New opened from the drawer’s row, pushed the same way.
  enum Root { case settings, whatsNew }

  /// How far Home moves left, and how much it dims, under open Settings.
  static let parallax: CGFloat = 0.3
  static let dim = 0.12

  func body(content: Content) -> some View {
    content
      .accessibilityHidden(isMounted)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      .offset(x: reducedMotion ? 0 : -width * Self.parallax * progress)
      .overlay {
        // Dims what's beneath, and keeps its touches while Settings is up.
        // Home's own hit testing is never switched off: UIKit would hand a
        // field it set aside (the composer, under the open drawer) its
        // keyboard back.
        ZStack {
          Color.clear
            .contentShape(.rect)
            .allowsHitTesting(isMounted)
          Color.black
            .opacity(reducedMotion ? 0 : Self.dim * progress)
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
      }
      .overlay {
        if isMounted {
          settings
            .accessibilityAddTraits(.isModal)
            .overlay(alignment: .leading) { edgeShadow }
            .offset(x: reducedMotion ? 0 : width * (1 - progress))
            .opacity(reducedMotion ? progress : 1)
        }
      }
      // Show Welcome, over Settings. Not a cover: pairing's scanner and
      // server form present from the root, over it.
      .overlay {
        ZStack {
          if let welcome = store.scope(state: \.welcome, action: \.welcome.presented) {
            WelcomeView(store: welcome)
              .accessibilityAddTraits(.isModal)
              .transition(.opacity)
          }
        }
        .animation(Motion.swap.animation(store.welcome != nil ? .enter : .exit, reduceMotion: reducedMotion), value: store.welcome != nil)
      }
      .fullScreenCover(item: $store.scope(state: \.onboardingPlayground, action: \.onboardingPlayground)) { playground in
        OnboardingPlaygroundView(store: playground)
      }
      .onChange(of: store.isSettingsShown, initial: true) { _, shown in
        shown ? present() : dismiss()
      }
      // Settings asked for while What’s New is the page up (`showSettings`,
      // the push itself staying shown) cross-fades to Settings' root.
      .onChange(of: store.whatsNew.isPresented) { _, presented in
        guard !presented, store.isSettingsShown, isMounted, root == .whatsNew else { return }
        withAnimation(Motion.swap.animation(reduceMotion: reducedMotion)) { root = .settings }
      }
#if DEBUG
      .onAppear { SettingsLabTrigger.bridge }
      .onReceive(NotificationCenter.default.publisher(for: SettingsLabTrigger.escape.notification)) { _ in
        if store.isSettingsShown { navigator.escape() }
      }
#endif
  }

  @ViewBuilder
  private var settings: some View {
    switch root {
    case .settings: settingsRoot
    case .whatsNew:
      WhatsNewStack(store: store, navigator: navigator, onClose: { store.isSettingsShown = false })
        .hidesFromProblemReports()
    }
  }

  private var settingsRoot: some View {
    SessionSettingsView(
      server: store.server,
      connectionStatus: store.connectionStatus,
      switchingTo: store.switchingTo,
      connectionErrorMessage: store.connectionErrorMessage,
      credentialsRejected: store.credentialsRejected,
      onSwitchServer: { store.send(.serverSwitchTapped($0)) },
      onRenameServer: { store.send(.serverRenamed(store.server, $0)) },
      onRetryConnection: { store.send(.retryConnectionTapped) },
      onEditServer: { store.send(.editServerRequested(store.server)) },
      onServerAction: { store.send($0) },
      focusesServers: focusesServers,
      voicePage: store.settingsVoicePage,
      notifications: store.notificationPermission == nil ? nil : store,
      home: store,
      navigator: navigator,
      onClose: { store.isSettingsShown = false }
    )
  }

  /// The soft shadow the incoming page casts on what it covers.
  private var edgeShadow: some View {
    LinearGradient(colors: [.clear, .black.opacity(0.12)], startPoint: .leading, endPoint: .trailing)
      .frame(width: 10)
      .offset(x: -10)
      .opacity(reducedMotion ? 0 : progress)
      .ignoresSafeArea()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  private func present() {
    swipeSpring.stop()
    isSwipeClosing = false
    navigator.close = { store.isSettingsShown = false }
    navigator.onSwipeChange = swipeChanged
    navigator.onSwipeEnd = swipeEnded
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    let opening: Root = store.whatsNew.isPresented ? .whatsNew : .settings
    if isMounted {
      // Reopened while still sliding out: it shows what was asked for now.
      root = opening
      open()
      return
    }
    // Mounted off screen first, then pushed in, so the page slides rather
    // than appearing in place.
    progress = 0
    root = opening
    isMounted = true
    DispatchQueue.main.async {
      guard store.isSettingsShown else { return }
      open()
    }
  }

  /// Pushes (or fades) Settings fully open; Home counts as covered once it lands.
  private func open() {
    let move = cover.moving()
    withAnimation(Motion.surface.animation(reduceMotion: reducedMotion), completionCriteria: .logicallyComplete) {
      progress = 1
    } completion: {
      if store.isSettingsShown { cover.landedOpen(move) }
    }
  }

  private func dismiss() {
    cover.moving()
    guard isMounted, !isSwipeClosing else { return }
    // A swipe's spring back must not drag progress back up meanwhile.
    swipeSpring.stop()
    withAnimation(Motion.surface.animation(.exit, reduceMotion: reducedMotion), completionCriteria: .removed) {
      progress = 0
    } completion: {
      if !store.isSettingsShown { isMounted = false }
    }
  }

  private func swipeChanged(_ translation: CGFloat) {
    guard width > 0, !isSwipeClosing else { return }
    swipeSpring.stop()
    let value = min(1, max(0, 1 - translation / width))
    // Home shows under the finger: its animations run again.
    if value < 1 { cover.moving() }
    setProgress(value)
  }

  private func setProgress(_ value: CGFloat) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { progress = value }
  }

  /// Released: closes on a flick or past halfway (`MotionRelease`), otherwise
  /// springs back open, on the release spring from the finger's speed
  /// (`BackSwipeSpring`). Under Reduce Motion it fades the rest of the way.
  private func swipeEnded(_ translation: CGFloat, _ velocity: CGFloat) {
    guard width > 0, !isSwipeClosing else { return }
    let width = width
    let closes = MotionRelease.shouldCommit(translation: translation, velocity: velocity, distance: width)
    let step: (CGFloat) -> Void = { setProgress(1 - $0 / width) }
    let finishClose = {
      isSwipeClosing = false
      if !store.isSettingsShown { isMounted = false }
    }
    if closes {
      cover.moving()
      isSwipeClosing = true
      store.isSettingsShown = false
      guard !reducedMotion else {
        withAnimation(Motion.release.animation(.exit, reduceMotion: true), completionCriteria: .removed) {
          progress = 0
        } completion: {
          finishClose()
        }
        return
      }
      swipeSpring.run(from: translation, to: width, velocity: velocity, bounds: 0...width, step: step, settled: finishClose)
    } else {
      // Covered again once the spring back has settled fully open.
      let move = cover.moving()
      let opened = { if store.isSettingsShown { cover.landedOpen(move) } }
      guard !reducedMotion else {
        withAnimation(Motion.release.animation(reduceMotion: true), completionCriteria: .logicallyComplete) {
          progress = 1
        } completion: {
          opened()
        }
        return
      }
      swipeSpring.run(from: translation, to: 0, velocity: velocity, bounds: 0...width, step: step, settled: opened)
    }
  }
}

/// Whether Settings or What’s New covers Home completely and at rest, which
/// pauses the running animations beneath (`ScreenCoveredTrait`). Follows the
/// presentation itself, not `isSettingsShown`: uncovered the moment it moves
/// (closing, a back swipe under the finger), covered again only when a move
/// that ends fully open lands (the push, a swipe springing back).
@MainActor
final class SettingsCover {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var covers = false {
    didSet { if covers != oldValue { onChange(covers) } }
  }
  var onChange: @MainActor (Bool) -> Void = { _ in }
  private var move = 0

  /// The presentation starts moving: uncovered until this move lands open.
  @discardableResult
  func moving() -> Int {
    move += 1
    covers = false
    return move
  }

  /// `move` ended fully open; any move since then wins.
  func landedOpen(_ move: Int) {
    if move == self.move { covers = true }
  }
}

/// Settings' own navigation stack, read from UIKit: whether a page is pushed
/// (the back swipe pops pages before it closes Settings) and VoiceOver's
/// escape, which goes back one level at a time. At the root it carries the
/// back swipe that closes Settings (`BackPanGestureRecognizer`, from
/// anywhere under `BackSwipeRules`, like the session's); on a pushed page
/// UIKit's own swipe pops it, held to the same rules (`SystemBackSwipeGate`).
@MainActor
final class SettingsNavigator: NSObject {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  weak var navigationController: UINavigationController? {
    didSet { installSwipe() }
  }
  var close: () -> Void = {}
  /// The swipe's travel and, on release, its velocity, in screen points.
  var onSwipeChange: (CGFloat) -> Void = { _ in }
  var onSwipeEnd: (_ translation: CGFloat, _ velocity: CGFloat) -> Void = { _, _ in }
  private var swipe: BackPanGestureRecognizer?
  private var gates: [SystemBackSwipeGate] = []

  var isAtRoot: Bool { (navigationController?.viewControllers.count ?? 1) <= 1 }

  /// Escape pops one page; only at the root does it close Settings.
  func escape() {
    if let navigationController, navigationController.viewControllers.count > 1 {
      navigationController.popViewController(animated: true)
    } else {
      close()
    }
  }

  private func installSwipe() {
    guard let navigationController else { return }
    let systemRecognizers = [
      navigationController.interactiveContentPopGestureRecognizer,
      navigationController.interactivePopGestureRecognizer,
    ].compactMap { $0 }
    for recognizer in systemRecognizers {
      if let gate = SystemBackSwipeGate.install(on: recognizer), !gates.contains(where: { $0 === gate }) { gates.append(gate) }
    }
    let view = navigationController.view
    guard swipe?.view !== view else { return }
    if let swipe { swipe.view?.removeGestureRecognizer(swipe) }
    let recognizer = BackPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
    // On a pushed page UIKit's own swipe pops it interactively; this one
    // waits for it, and pops the page itself when UIKit's doesn't begin
    // (from mid-screen, where the content pop doesn't take the drag here).
    for system in systemRecognizers {
      recognizer.require(toFail: system)
    }
    recognizer.exclusionRoot = { [weak self] in self?.navigationController?.view }
    view?.addGestureRecognizer(recognizer)
    swipe = recognizer
  }

  /// Whether the swipe in progress began on a pushed page: it pops that
  /// page only, never Settings too once the pop leaves the root showing.
  private var swipePopsPage = false

  @objc private func swiped(_ recognizer: BackPanGestureRecognizer) {
    if recognizer.state == .began { swipePopsPage = !isAtRoot }
    guard !swipePopsPage else {
      // Without UIKit's full-width swipe, a pushed page still goes back.
      if recognizer.state == .began { navigationController?.popViewController(animated: true) }
      return
    }
    // In the window's space: the stack's view moves with the finger.
    let translation = max(0, recognizer.fingerTranslation)
    switch recognizer.state {
    case .began, .changed: onSwipeChange(translation)
    case .ended: onSwipeEnd(translation, recognizer.velocity(in: nil).x)
    case .cancelled, .failed: onSwipeEnd(0, 0)
    default: break
    }
  }
}

/// Hands Settings' navigation controller to its navigator.
struct SettingsNavigationReader: UIViewControllerRepresentable {
  let navigator: SettingsNavigator

  func makeUIViewController(context: Context) -> Reader { Reader(navigator: navigator) }
  func updateUIViewController(_ controller: Reader, context: Context) { controller.navigator = navigator }

  final class Reader: UIViewController {
    var navigator: SettingsNavigator

    init(navigator: SettingsNavigator) {
      self.navigator = navigator
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
      view = UIView()
      view.isUserInteractionEnabled = false
    }

    override func didMove(toParent parent: UIViewController?) {
      super.didMove(toParent: parent)
      read()
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      read()
    }

    private func read() {
      if let navigationController {
        navigationController.view.backgroundColor = ThemePalette.uiGroupedCanvas
        navigator.navigationController = navigationController
      }
    }
  }
}

#if DEBUG
/// UI tests post this Darwin notification for VoiceOver's escape over
/// Settings, which XCTest can't perform.
enum SettingsLabTrigger: String, CaseIterable {
  case escape = "ai.opencode.lab.settings-escape"

  var notification: Notification.Name { Notification.Name("OpenCodeLab." + rawValue) }

  static let bridge: Void = LabDarwinNotifications.forward(allCases.map(\.rawValue)) { Notification.Name("OpenCodeLab." + $0) }
}
#endif
