import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Hosted transcript timelines (orbs, pulses, Working) pause whenever the
/// reader can't see the list, including covers that never reach
/// `viewDidDisappear`: a pushed subagent or web page, Catch Up, Settings.
@MainActor
struct TranscriptCoverPauseTests {
  @Test func pausesWheneverTheReaderCantSeeTheList() {
    #expect(!TranscriptTimelineGate.pauses(listHidden: false, sceneInBackground: false, covered: false, drawn: true))
    #expect(TranscriptTimelineGate.pauses(listHidden: true, sceneInBackground: false, covered: false, drawn: true))
    #expect(TranscriptTimelineGate.pauses(listHidden: false, sceneInBackground: true, covered: false, drawn: true))
    #expect(TranscriptTimelineGate.pauses(listHidden: false, sceneInBackground: false, covered: true, drawn: true))
    #expect(TranscriptTimelineGate.pauses(listHidden: false, sceneInBackground: false, covered: false, drawn: false))
  }

  @Test func shownOnlyInAWindowWithNoHiddenOrTransparentAncestor() async throws {
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    defer { window.isHidden = true }
    let outer = UIView(), inner = UIView(), leaf = UIView()
    outer.addSubview(inner)
    inner.addSubview(leaf)
    #expect(!ViewVisibilityObserver.isShown(leaf), "No window")
    window.addSubview(outer)
    window.isHidden = false
    #expect(ViewVisibilityObserver.isShown(leaf))
    outer.isHidden = true
    #expect(!ViewVisibilityObserver.isShown(leaf))
    outer.isHidden = false
    inner.alpha = 0
    #expect(!ViewVisibilityObserver.isShown(leaf))
    inner.alpha = 0.5
    #expect(ViewVisibilityObserver.isShown(leaf))

    let changes = Changes()
    let observer = ViewVisibilityObserver { changes.count += 1 }
    observer.observe(leaf)
    outer.isHidden = true
    // Never inside Core Animation's KVO callback, which holds its lock: a
    // SwiftUI-observed change there deadlocks with SwiftUI's async renderer.
    #expect(changes.count == 0, "Reported inside the layer's change notification")
    #expect(await eventually { changes.count == 1 })
    // A drag sets alpha every frame: one report per turn, not one per change.
    for alpha in [0.9, 0.8, 0.7, 1.0] { inner.alpha = alpha }
    #expect(changes.count == 1)
    #expect(await eventually { changes.count == 2 })
    try await Task.sleep(for: .milliseconds(50))
    #expect(changes.count == 2, "The burst was reported once")
  }

  @MainActor private final class Reported {
    var values: [Bool] = []
  }

  @MainActor private final class Changes {
    var count = 0
  }

  @Test func coveringScreensPauseTheParentsTimelinesAndUncoveringResumesThem() async throws {
    let list = try Self.makeList()
    let controller = SessionDrawerViewController(
      content: ListHost(controller: list), drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.clear }, width: 330, reducedMotion: true, isPresented: false
    )
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    window.rootViewController = controller
    window.isHidden = false
    defer {
      controller.updateCatchUp(nil, animated: false)
      window.isHidden = true
      window.rootViewController = nil
    }
    controller.view.layoutIfNeeded()
    #expect(await eventually { list.isViewLoaded && list.view.window != nil })
    #expect(await eventually { !list.timelineGate.isPaused })

    // A subagent pushed over the running session, through the production page
    // stack: the parent stays mounted, only hidden once the push lands.
    controller.pageStack.update([SessionStackPage(id: 1, view: AnyView(Color.white))])
    #expect(await eventually { list.timelineGate.isPaused }, "A pushed subagent pauses the parent's timelines")
    controller.pageStack.update([])
    // Resumed as the pop reveals the parent, before the pop lands.
    #expect(await eventually { !list.timelineGate.isPaused }, "Popping resumes them")
    #expect(await eventually { controller.pageStack.allViews.count == 1 })

    // A web page pushes the same way.
    controller.pageStack.update([SessionStackPage(id: BrowserPage.stackID(UUID()), view: AnyView(Color.white))])
    #expect(await eventually { list.timelineGate.isPaused })
    controller.pageStack.update([])
    #expect(await eventually { !list.timelineGate.isPaused })
    #expect(await eventually { controller.pageStack.allViews.count == 1 })

    // Catch Up's empty stage fades the live card to 0 rather than hiding it.
    controller.updateCatchUp(.init(queue: [], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {}), animated: false)
    #expect(await eventually { list.timelineGate.isPaused }, "Catch Up pauses them")
    controller.updateCatchUp(nil, animated: false)
    #expect(await eventually { !list.timelineGate.isPaused })

    // Settings covering Home at rest (`SettingsCover`), then moving off it.
    controller.setScreenCovered(true)
    #expect(list.timelineGate.isPaused, "Settings over Home pauses them")
    controller.setScreenCovered(false)
    #expect(!list.timelineGate.isPaused, "Settings moving off Home resumes them at once")
  }

  /// The phone's open drawer leaves the card in view beside it: the list
  /// isn't covered, so its motion and timelines carry on.
  @Test func theOpenDrawerLeavesTheListMoving() async throws {
    let list = try Self.makeList()
    let controller = SessionDrawerViewController(
      content: ListHost(controller: list), drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.clear }, width: 330, reducedMotion: true, isPresented: true
    )
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    window.rootViewController = controller
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    controller.view.layoutIfNeeded()
    #expect(await eventually { list.isViewLoaded && list.view.window != nil })
    try await Task.sleep(for: .milliseconds(100))
    #expect(!list.timelineGate.isPaused, "The open drawer pauses the card beside it")
  }

  /// A back swipe uncovers Home the moment it moves; a cancelled one covers
  /// it again only once its spring back lands fully open. Mirrors
  /// `SettingsPresentation`'s calls.
  @Test func settingsCoverFollowsThePresentationNotTheShownFlag() {
    let cover = SettingsCover()
    let reported = Reported()
    cover.onChange = { reported.values.append($0) }

    // The push: covered once it lands, not while it slides in.
    let push = cover.moving()
    #expect(!cover.covers)
    cover.landedOpen(push)
    #expect(cover.covers)

    // A swipe starts moving: uncovered under the finger, Settings still shown.
    cover.moving()
    #expect(!cover.covers)
    cover.moving()  // every drag step

    // Released short of closing: springing back stays uncovered until it lands.
    let springBack = cover.moving()
    #expect(!cover.covers)
    cover.landedOpen(springBack)
    #expect(cover.covers)
    #expect(reported.values == [true, false, true])

    // A swipe caught mid-push: the push's landing no longer covers.
    let interrupted = cover.moving()
    cover.landedOpen(cover.moving())
    cover.moving()
    cover.landedOpen(interrupted)
    #expect(!cover.covers)

    // Closing before a spring back lands: its landing doesn't cover.
    let late = cover.moving()
    cover.moving()  // dismiss
    cover.landedOpen(late)
    #expect(!cover.covers)
  }

  /// Settings through the real presentation: covers Home once its push has
  /// landed, and uncovers it the moment it starts to close.
  @Test func settingsPresentationCoversOnceLandedAndUncoversOnClose() async throws {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let store = Store(initialState: HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))) {
      BindingReducer<HomeFeature.State, HomeFeature.Action, HomeFeature.Action>()
    }
    let cover = SettingsCover()
    let host = UIHostingController(rootView: Color.white.modifier(SettingsPresentation(store: store, cover: cover)))
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = host
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    host.view.layoutIfNeeded()
    store.isSettingsShown = true
    try await Task.sleep(for: .milliseconds(50))
    #expect(!cover.covers, "Not while the push slides in")
    #expect(await eventually { cover.covers }, "Covered once the push lands")
    store.isSettingsShown = false
    #expect(await eventually(timeout: .milliseconds(100)) { !cover.covers }, "Uncovered as it starts to close")
    try await Task.sleep(for: .seconds(1))
    #expect(!cover.covers)
  }

  /// A page pushed while the one before it is still popping replaces it,
  /// rather than taking the landed pop's page off a second time.
  @Test func pushingWhileAPopIsLandingReplacesThePage() async throws {
    let controller = SessionDrawerViewController(
      content: Color.white, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.clear }, width: 330, reducedMotion: true, isPresented: false
    )
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = controller
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    controller.view.layoutIfNeeded()
    controller.pageStack.update([SessionStackPage(id: 1, view: AnyView(Color.white))])
    #expect(await eventually { controller.pageStack.allViews.first?.isHidden == true })
    controller.pageStack.update([])
    controller.pageStack.update([SessionStackPage(id: 2, view: AnyView(Color.white))])
    #expect(controller.pageStack.allViews.count == 2)
  }

  /// Under Reduce Motion pages fade. A page pushed while the last one fades
  /// out keeps the session showing until its own fade lands: the cut-short
  /// fade's completion never lands the new one early.
  @Test func reducedMotionPushDuringPopWaitsForItsOwnFade() async throws {
    let (controller, window) = try Self.makeReducedMotionStack()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    let stack = controller.pageStack!
    let root = stack.allViews[0]
    stack.update([SessionStackPage(id: 1, view: AnyView(Color.white))])
    #expect(await eventually(timeout: .seconds(5)) { root.isHidden })
    // Slowed tenfold: each fade (`Motion.reduced`, 0.2 s) takes 2 s.
    window.layer.speed = 0.1
    stack.update([])
    #expect(!root.isHidden)
    try await Task.sleep(for: .seconds(1))
    stack.update([SessionStackPage(id: 2, view: AnyView(Color.white))])
    try await Task.sleep(for: .milliseconds(300))
    #expect(!root.isHidden, "The removed page's fade doesn't land the push")
    try await Task.sleep(for: .seconds(1.2))  // past where the pop's fade would have ended
    #expect(!root.isHidden, "Still fading in")
    #expect(await eventually(timeout: .seconds(4)) { root.isHidden }, "Rests on the page once its fade lands")
    #expect(stack.allViews.count == 2)
  }

  /// A pop while a page is still fading in keeps the page until its own fade
  /// out lands, rather than the cut-short push taking it off at once.
  @Test func reducedMotionPopDuringPushWaitsForItsOwnFade() async throws {
    let (controller, window) = try Self.makeReducedMotionStack()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    let stack = controller.pageStack!
    window.layer.speed = 0.1
    stack.update([SessionStackPage(id: 1, view: AnyView(Color.white))])
    try await Task.sleep(for: .seconds(1.5))
    stack.update([])
    try await Task.sleep(for: .milliseconds(300))
    #expect(stack.allViews.count == 2, "The cut-short push doesn't take the popping page off")
    try await Task.sleep(for: .seconds(1.3))  // past where the push's fade would have ended
    #expect(stack.allViews.count == 2, "Still fading out")
    #expect(await eventually(timeout: .seconds(4)) { stack.allViews.count == 1 })
    #expect(!stack.allViews[0].isHidden)
  }

  private static func makeReducedMotionStack() throws -> (SessionDrawerViewController<Color, Color, Color, Color>, UIWindow) {
    let controller = SessionDrawerViewController(
      content: Color.white, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.clear }, width: 330, reducedMotion: true, isPresented: false
    )
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    window.rootViewController = controller
    window.isHidden = false
    controller.view.layoutIfNeeded()
    return (controller, window)
  }

  private struct ListHost: UIViewControllerRepresentable {
    let controller: TranscriptListViewController
    func makeUIViewController(context: Context) -> TranscriptListViewController { controller }
    func updateUIViewController(_ controller: TranscriptListViewController, context: Context) {}
  }

  private static func makeList() throws -> TranscriptListViewController {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "running", title: "Running", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let store = Store(initialState: SessionFeature.State(server: server, session: session)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let config = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: [],
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: true, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    return TranscriptListViewController(
      store: store, configuration: config, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
  }
}
