import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct LaunchBloomTests {
  @Test func readyContentNeverMountsACoverOrReplaysOnForeground() throws {
    let window = try makeWindow()
    defer { window.isHidden = true; window.windowScene = nil }
    let controller = makeController()
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: true,
                              reducedMotion: false, colorScheme: .dark)
    #expect(!controller.isRunning)
    #expect(controller.hasCompletedColdLaunch)
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                              reducedMotion: false, colorScheme: .dark)
    #expect(!controller.isRunning)
  }

  @Test func onlyForegroundColdLaunchCanMount() {
    #expect(LaunchBloomPolicy.shouldRun(hasCompletedColdLaunch: false))
    #expect(LaunchBloomPolicy.shouldRun(hasCompletedColdLaunch: false, applicationState: .inactive,
                                       sceneActivationState: .foregroundInactive))
    #expect(!LaunchBloomPolicy.shouldRun(hasCompletedColdLaunch: true))
    #expect(!LaunchBloomPolicy.shouldRun(hasCompletedColdLaunch: false, isPlaygroundMode: true))
    #expect(!LaunchBloomPolicy.shouldRun(hasCompletedColdLaunch: false, applicationState: .background))
    for phase: UIScene.ActivationState? in [.background, .unattached, nil] {
      #expect(!LaunchBloomPolicy.shouldRun(hasCompletedColdLaunch: false, sceneActivationState: phase))
    }
  }

  @Test func backgroundingAndSceneDetachmentReleaseCover() throws {
    let window = try makeWindow()
    defer { window.isHidden = true; window.windowScene = nil }
    let controller = makeController()
    defer { controller.complete() }
    let originalSubviews = window.subviews.count
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                              reducedMotion: false, colorScheme: .dark)
    #expect(controller.isRunning)
    NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: window.windowScene)
    #expect(!controller.isRunning)
    #expect(window.subviews.count == originalSubviews)

    controller.hasCompletedColdLaunch = false
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                              reducedMotion: false, colorScheme: .dark)
    #expect(controller.isRunning)
    window.windowScene = nil
    controller.updateEnvironment(isContentReady: false, reducedMotion: false, colorScheme: .dark)
    #expect(!controller.isRunning)
  }

  @Test func coverIsTheBlankLaunchBackgroundAndReadinessCutsStraightToContent() throws {
    let window = try makeWindow()
    defer { window.isHidden = true; window.windowScene = nil }
    let controller = makeController()
    defer { controller.complete() }
    let originalSubviews = window.subviews.count
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                              reducedMotion: false, colorScheme: .dark)
    #expect(controller.isRunning)
    let cover = try #require(window.subviews.last)
    // Nothing drawn over the colour: no logo, wireframe or hosted view.
    #expect(cover.subviews.isEmpty)
    #expect(cover.alpha == 1 && cover.transform == .identity)
    let launch = try #require(UIColor(named: "LaunchBackground"))
    #expect(cover.backgroundColor?.resolvedColor(with: cover.traitCollection)
      == launch.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)))
    // However long the wait, the cover never changes on its own.
    controller.updateEnvironment(isContentReady: false, reducedMotion: false, colorScheme: .dark)
    #expect(controller.isRunning && cover.alpha == 1)
    controller.updateEnvironment(isContentReady: true, reducedMotion: false, colorScheme: .dark)
    #expect(!controller.isRunning)
    #expect(window.subviews.count == originalSubviews)
  }

  @Test func touchRevealsContentAtOnce() throws {
    let window = try makeWindow()
    defer { window.isHidden = true; window.windowScene = nil }
    let controller = makeController()
    defer { controller.complete() }
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                              reducedMotion: true, colorScheme: .light)
    #expect(controller.isRunning)
    controller.reveal()
    #expect(!controller.isRunning)
  }

  @Test func coverGivesUpAfterItsTimeoutWhenContentNeverArrives() async throws {
    // A saved server that's unreachable never sends a snapshot, so content never
    // becomes ready; the app's own loading or offline state must show instead.
    let window = try makeWindow()
    defer { window.isHidden = true; window.windowScene = nil }
    let clock = TestClock()
    let controller = makeController(clock: clock)
    defer { controller.complete() }
    let originalSubviews = window.subviews.count
    controller.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                              reducedMotion: false, colorScheme: .dark)
    #expect(controller.isRunning)
    #expect(LaunchTunables.timeout.defaultValue == 1.5)
    await Task.megaYield()
    await clock.advance(by: .seconds(LaunchTunables.timeout.value - 0.1))
    #expect(controller.isRunning)
    await clock.advance(by: .seconds(0.2))
    #expect(!controller.isRunning)
    #expect(window.subviews.count == originalSubviews)
  }

  @Test func handoffIsAHardCutOrAtMostAShortCrossfade() {
    #expect(LaunchTunables.fade.defaultValue == 0)
    #expect(LaunchBloomPolicy.handoffDuration(reducedMotion: false, fade: 0) == 0)
    #expect(LaunchBloomPolicy.handoffDuration(reducedMotion: false, fade: 0.08) == 0.08)
    #expect(LaunchBloomPolicy.handoffDuration(reducedMotion: false, fade: 0.5) == 0.12)
    // Reduce Motion is the same cut.
    for fade in [0.0, 0.08, 0.12] {
      #expect(LaunchBloomPolicy.handoffDuration(reducedMotion: true, fade: fade) == 0)
    }
  }

  @Test func systemLaunchUsesTheSameBlankBackground() throws {
    let launch = try #require(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
    #expect(launch["UIColorName"] as? String == "LaunchBackground")
    #expect(launch["UIImageName"] == nil)
    let color = try #require(UIColor(named: "LaunchBackground"))
    for (style, expected): (UIUserInterfaceStyle, CGFloat) in [(.dark, 0), (.light, 1)] {
      var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
      #expect(color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&r, green: &g, blue: &b, alpha: &a))
      #expect(r == expected && g == expected && b == expected && a == 1)
    }
  }

  @Test func deepLinksNotificationsSharesAndPairingCancelLaunch() throws {
    let window = try makeWindow()
    let shared = LaunchBloomController.coldLaunchController
    let oldApp = shared.applicationStateProvider
    let oldScene = shared.sceneActivationStateProvider
    let oldCompleted = shared.hasCompletedColdLaunch
    let oldClock = shared.clock
    shared.clock = TestClock()
    shared.applicationStateProvider = { .active }
    shared.sceneActivationStateProvider = { _ in .foregroundActive }
    defer {
      shared.complete()
      shared.applicationStateProvider = oldApp
      shared.sceneActivationStateProvider = oldScene
      shared.hasCompletedColdLaunch = oldCompleted
      shared.clock = oldClock
      window.isHidden = true
      window.windowScene = nil
    }
    let store = Store(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.haptics = HapticsClient()
    }
    func arm() {
      shared.complete()
      shared.hasCompletedColdLaunch = false
      shared.attachIfNeeded(to: window, isPlaygroundMode: false, isContentReady: false,
                            reducedMotion: false, colorScheme: .dark)
      #expect(shared.isRunning)
    }
    arm()
    store.send(.pairingURLOpened(try #require(URL(string: "opencode://pair?url=https%3A%2F%2Fbox.example.com&code=ocp_test"))))
    #expect(!shared.isRunning)
    if let pending = store.pendingPairing { store.send(.pairingCancelled(id: pending.id)) }
    arm()
    store.send(.systemActionReceived(SystemAction(destination: .draft(projectID: nil))))
    #expect(!shared.isRunning)
    arm()
    store.send(.notificationOpened(NotificationDestination(serverKey: "https://box.example.com", sessionID: "ses_1")))
    #expect(!shared.isRunning)
    arm()
    store.send(.sharesReceived([]))
    #expect(!shared.isRunning)
  }

  /// A streamed delta changes the open session's rows; once launch is decided the
  /// root view must not observe them, or every delta re-renders the whole app.
  @Test func rootStopsObservingSessionRowsOnceLaunchIsDecided() {
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let session = OpenCodeSession(id: "ses_1", title: "One", projectID: "p", directory: "/tmp/p", updatedAt: .distantPast)
    var state = AppFeature.State()
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [.userText(id: "msg_1", text: "Hi")])
    state.home = home
    let store = Store(initialState: state) {
      Reduce<AppFeature.State, AppFeature.Action> { state, _ in
        let count = state.home?.sessionDetail?.items.count ?? 0
        state.home?.sessionDetail?.items.append(.userText(id: "msg_\(count + 1)", text: "More"))
        return .none
      }
    }

    func rerendersOnDelta(_ launch: LaunchBloomController) -> Bool {
      let changed = LockIsolated(false)
      _ = withObservationTracking {
        AppView.coldLaunchContentReady(store, launch: launch)
      } onChange: {
        changed.setValue(true)
      }
      store.send(.foregroundChanged(true))
      return changed.value
    }

    let launch = makeController()
    #expect(launch.needsContentReadiness)
    #expect(rerendersOnDelta(launch), "Before the first attach the root still needs readiness")
    launch.hasCompletedColdLaunch = true
    #expect(!launch.needsContentReadiness)
    #expect(AppView.coldLaunchContentReady(store, launch: launch))
    #expect(!rerendersOnDelta(launch), "After launch a streamed delta leaves the root alone")
  }

  private func makeWindow() throws -> UIWindow {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = UIViewController()
    return window
  }

  private func makeController(clock: TestClock<Duration> = TestClock()) -> LaunchBloomController {
    let controller = withDependencies { $0.continuousClock = clock } operation: { LaunchBloomController() }
    controller.applicationStateProvider = { .active }
    controller.sceneActivationStateProvider = { _ in .foregroundActive }
    return controller
  }
}
