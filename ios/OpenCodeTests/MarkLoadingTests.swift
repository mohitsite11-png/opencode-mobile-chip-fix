import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct MarkLoadingTests {
  @Test func fastLoadNeverStartsAHandoff() async {
    let clock = TestClock()
    let start = clock.now
    let timing = MarkLoadingTiming(start: 0)
    await clock.advance(by: .milliseconds(299))
    let elapsed = start.duration(to: clock.now).seconds
    #expect(timing.opacity(at: elapsed) == 0)
    #expect(timing.handoffDelay(at: elapsed) == nil)
    // Ending before the delay removes the row outright: no leaving copy survives.
    #expect(timing.handoffDelay(at: 0.3) == nil)
  }

  @Test func coldLoadHoldsMinimumThenCrossfades() async throws {
    let clock = TestClock()
    let start = clock.now
    // The mark fades in and hands off on `Motion.swap`.
    let timing = MarkLoadingTiming(start: 0)
    #expect(timing.fadeIn == Motion.swapInDuration.value)
    #expect(timing.fadeOut == Motion.swapInDuration.value)
    await clock.advance(by: .milliseconds(300))
    #expect(timing.opacity(at: start.duration(to: clock.now).seconds) == 0)
    await clock.advance(by: .seconds(timing.fadeIn / 2))
    let halfway = start.duration(to: clock.now).seconds
    #expect(abs(timing.opacity(at: halfway) - 0.5) < 0.0001)
    await clock.advance(by: .seconds(timing.fadeIn / 2))
    let arrived = start.duration(to: clock.now).seconds
    let hold = try #require(timing.handoffDelay(at: arrived))
    // Shown for at least 400 ms from the start of its entrance.
    #expect(abs(arrived + hold - 0.7) < 0.0001)
    #expect(abs(timing.opacity(at: arrived) - 1) < 0.0001)
    await clock.advance(by: .seconds(hold - 0.001))
    #expect(try #require(timing.handoffDelay(at: start.duration(to: clock.now).seconds)) > 0)
    await clock.advance(by: .milliseconds(1))
    #expect(abs(try #require(timing.handoffDelay(at: start.duration(to: clock.now).seconds))) < 0.0001)
  }

  @Test func loadingGlyphPulsesFromFullAndHoldsStillUnderReduceMotion() {
    // The pulse starts at full when the entrance starts, so the fade in is not dimmed.
    #expect(LoadingGlyphPulse.opacity(at: 0, reducedMotion: false) == 1)
    #expect(LoadingGlyphPulse.scale(at: 0, reducedMotion: false) == 1)
    #expect(LoadingGlyphPulse.opacity(at: nil, reducedMotion: false) == 1)
    #expect(LoadingGlyphPulse.opacity(at: -0.3, reducedMotion: false) == 1)
    let trough = 0.85
    #expect(abs(LoadingGlyphPulse.opacity(at: trough, reducedMotion: false) - 0.45) < 0.0001)
    #expect(abs(LoadingGlyphPulse.scale(at: trough, reducedMotion: false) - 0.94) < 0.0001)
    #expect(abs(LoadingGlyphPulse.opacity(at: 1.7, reducedMotion: false) - 1) < 0.0001)
    for elapsed in stride(from: 0.0, through: 4, by: 0.4) {
      #expect(LoadingGlyphPulse.opacity(at: elapsed, reducedMotion: true) == 0.5)
      #expect(LoadingGlyphPulse.scale(at: elapsed, reducedMotion: true) == 1)
    }
  }

  @Test func pulseTimelineRunsOnlyWhileALoadShowsOnScreen() {
    #expect(!MarkLoadingView.isPaused(loadingSince: 1, isHidden: false, settled: true, reducedMotion: false))
    #expect(MarkLoadingView.isPaused(loadingSince: 1, isHidden: true, settled: false, reducedMotion: false))
    #expect(MarkLoadingView.isPaused(loadingSince: nil, isHidden: false, settled: false, reducedMotion: false))
    #expect(MarkLoadingView.isPaused(loadingSince: 1, isHidden: false, settled: true, reducedMotion: true))
  }

  @Test func pulsePausesInBackgroundBehindAnotherScreenAndOffScreen() throws {
    let list = try ColdList()
    defer { list.window.isHidden = true }
    let (controller, cell, indexPath) = (list.controller, list.cell, list.indexPath)
    #expect(Self.pulsePaused(in: cell) == false)

    controller.sceneEnteredBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: list.scene))
    #expect(Self.pulsePaused(in: cell) == true)
    controller.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: list.scene))
    #expect(Self.pulsePaused(in: cell) == false)

    controller.viewDidDisappear(false)
    #expect(Self.pulsePaused(in: cell) == true)
    controller.viewWillAppear(false)
    #expect(Self.pulsePaused(in: cell) == false)

    controller.collectionView(controller.collectionView, didEndDisplaying: cell, forItemAt: indexPath)
    #expect(Self.pulsePaused(in: cell) == true)
    #expect(controller.timelineGate.isPaused == false)
    controller.collectionView(controller.collectionView, willDisplay: cell, forItemAt: indexPath)
    #expect(Self.pulsePaused(in: cell) == false)

    // Hosted cell timelines (`InlineRowPulse`, `AgentActivityGlyph`, `WorkingLineRow`)
    // pause via `timelineGate` when the transcript is covered or backgrounded.
    controller.viewDidDisappear(false)
    #expect(controller.timelineGate.isPaused == true)
    controller.viewWillAppear(false)
    #expect(controller.timelineGate.isPaused == false)
    controller.sceneEnteredBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: list.scene))
    #expect(controller.timelineGate.isPaused == true)
    controller.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: list.scene))
    #expect(controller.timelineGate.isPaused == false)
  }

  @Test func pulsePausesWhenItsRowLeavesTheSnapshotWhileDisplayed() throws {
    let list = try ColdList()
    defer { list.window.isHidden = true }
    #expect(Self.pulsePaused(in: list.cell) == false)
    var snapshot = list.controller.dataSource.snapshot()
    snapshot.deleteItems([.empty])
    list.controller.dataSource.apply(snapshot, animatingDifferences: false)
    list.controller.view.layoutIfNeeded()
    #expect(list.controller.dataSource.indexPath(for: .empty) == nil)
    // The departing cell's own row pauses, though the index path no longer resolves to `.empty`.
    list.controller.collectionView(list.controller.collectionView, didEndDisplaying: list.cell, forItemAt: list.indexPath)
    #expect(Self.pulsePaused(in: list.cell) == true)
  }

  @Test func reusedCellNeverHostsALoadingRow() throws {
    let list = try ColdList()
    defer { list.window.isHidden = true }
    let cell = try #require(list.cell as? TranscriptHostingCell)
    #expect(cell.emptyRow != nil)
    cell.prepareForReuse()
    cell.contentConfiguration = UIListContentConfiguration.cell()
    #expect(cell.emptyRow == nil)
    list.controller.collectionView(list.controller.collectionView, didEndDisplaying: cell, forItemAt: list.indexPath)
    list.controller.collectionView(list.controller.collectionView, willDisplay: cell, forItemAt: list.indexPath)
    list.controller.updateEmptyPulse()
    #expect(Self.pulsePaused(in: cell) == nil)
  }

  @Test func listDetachedWhileBackgroundedPulsesAgainWhenShown() throws {
    let list = try ColdList()
    defer { list.window.isHidden = true }
    let controller = list.controller
    controller.sceneEnteredBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: list.scene))
    controller.viewDidDisappear(false)
    list.window.rootViewController = nil
    // The foreground notification lands while detached: the window guard drops it.
    controller.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: list.scene))
    #expect(Self.pulsePaused(in: list.cell) == true)
    list.window.rootViewController = controller
    controller.viewWillAppear(false)
    controller.view.layoutIfNeeded()
    #expect(Self.pulsePaused(in: list.cell) == false)
  }

  /// A cold load's list in a real window, showing its `.empty` loading row.
  @MainActor private struct ColdList {
    let controller: TranscriptListViewController
    let window: UIWindow
    let scene: UIWindowScene
    let cell: UICollectionViewCell
    let indexPath: IndexPath

    init() throws {
      let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
      let session = OpenCodeSession(id: "cold", title: "Cold", projectID: "p", directory: "/p", updatedAt: .distantPast)
      let store = Store(initialState: SessionFeature.State(server: server, session: session)) {
        Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
      }
      let config = TranscriptListViewController.Configuration(
        sessionID: session.id, historyGeneration: 0, entries: [],
        hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: true,
        isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
      )
      controller = TranscriptListViewController(
        store: store, configuration: config, composerHeight: 80,
        scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
        setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
      )
      scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
      window.rootViewController = controller
      window.isHidden = false
      controller.view.layoutIfNeeded()
      indexPath = try #require(controller.dataSource.indexPath(for: .empty))
      cell = try #require(controller.collectionView.cellForItem(at: indexPath))
    }
  }

  /// The `pulsePaused` the cell's hosted `TranscriptEmptyView` was configured with.
  private static func pulsePaused(in cell: UICollectionViewCell) -> Bool? {
    func search(_ value: Any, depth: Int) -> Bool? {
      if let view = value as? TranscriptEmptyView { return view.pulsePaused }
      guard depth < 24 else { return nil }
      for child in Mirror(reflecting: value).children {
        if let found = search(child.value, depth: depth + 1) { return found }
      }
      return nil
    }
    return cell.contentConfiguration.flatMap { search($0, depth: 0) }
  }

  @Test func arrivalDuringFadeInFinishesEntranceWithoutBlinking() {
    let timing = MarkLoadingTiming(start: 10)
    let arrival = 10.31
    #expect(timing.opacity(at: arrival) > 0)
    #expect(abs((timing.handoffDelay(at: arrival) ?? 0) - 0.39) < 0.0001)
    #expect(timing.handoffDelay(at: 12) == 0)
  }

  @Test func cachedSwitchNeverStartsIndicatorEvenDuringRefresh() async throws {
    let clock = TestClock()
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "cached", title: "Cached", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let items: [OpenCodeTranscriptItem] = [.userText(id: "cached-message", text: "Cached message")]
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: items)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let config = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: items),
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: true,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    let controller = TranscriptListViewController(
      store: store, configuration: config, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    controller.loadViewIfNeeded()
    controller.view.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    controller.view.layoutIfNeeded()
    #expect(!controller.dataSource.snapshot().itemIdentifiers.contains(.empty))
    #expect(controller.emptyLoadingSince == nil)
    await clock.advance(by: .seconds(1))
    #expect(MarkLoadingTiming(start: controller.emptyLoadingSince).opacity(at: 1) == 0)
    #expect(controller.markHandoff == nil)
  }

  @Test func cancellingHandoffRestoresInteractionAndRemovesPresentation() {
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 440, height: 900))
    let list = UICollectionView(frame: host.bounds, collectionViewLayout: UICollectionViewFlowLayout())
    host.addSubview(list)
    let picture = UIView(frame: host.bounds)
    let handoff = TranscriptMarkHandoff(picture: picture, owner: picture, frame: list.bounds, collectionView: list, hold: 0.2)
    #expect(!list.isUserInteractionEnabled)
    #expect(list.accessibilityElementsHidden)
    #expect(list.layer.mask == nil)
    #expect(CATransform3DIsIdentity(list.layer.sublayerTransform))
    let animation = list.layer.animation(forKey: TranscriptMarkHandoff.key)
    #expect(abs((animation?.duration ?? 0) - (0.2 + Motion.swapInDuration.value)) < 0.0001)
    handoff.cancel()
    #expect(handoff.isFinished)
    #expect(picture.superview == nil)
    #expect(list.isUserInteractionEnabled)
    #expect(!list.accessibilityElementsHidden)
    #expect(list.layer.animation(forKey: TranscriptMarkHandoff.key) == nil)
  }

  @Test func backgroundDuringLoadingHandoffRestoresInteraction() throws {
    let list = try ColdList()
    defer { list.window.isHidden = true }
    let controller = list.controller
    let picture = UIView(frame: controller.collectionView.bounds)
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: picture, frame: picture.bounds,
      collectionView: controller.collectionView, hold: 0.2
    )
    controller.markHandoff = handoff
    defer { handoff.cancel() }
    #expect(!controller.collectionView.isUserInteractionEnabled)
    controller.sceneEnteredBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: list.scene))
    controller.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: list.scene))
    #expect(controller.collectionView.isUserInteractionEnabled)
    #expect(!controller.collectionView.accessibilityElementsHidden)
    #expect(handoff.isFinished)
    #expect(picture.superview == nil)
  }

  @Test(arguments: AnimationTimeScale.supportedScales)
  func suspendedAnimationCannotKeepTranscriptDisabledPastDeadline(scale: Double) async throws {
    let clock = TestClock()
    let timeScale = AnimationTimeScale()
    timeScale.setScale(scale, bypassAccessCheck: true)
    defer { timeScale.reset() }
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    let host = window.rootViewController!.view!
    host.layoutIfNeeded()
    let list = UICollectionView(frame: host.bounds, collectionViewLayout: UICollectionViewFlowLayout())
    host.addSubview(list)
    let picture = UIView(frame: host.bounds)
    // Model a render timeline that cannot finish, rather than calling finish
    // ourselves: interaction has its own deadline outside that timeline.
    picture.layer.speed = 0
    list.layer.speed = 0
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: picture, frame: list.bounds, collectionView: list,
      hold: 1, clock: clock, timeScale: timeScale
    )
    timeScale.reset()
    CATransaction.flush()
    defer { handoff.cancel() }
    // Maximum supported hold (1 s) and fade (0.5 s) must finish even at 0.1×.
    await clock.advance(by: .seconds(1.5 / scale))
    #expect(!handoff.isFinished)
    #expect(!list.isUserInteractionEnabled)
    await clock.advance(by: .milliseconds(200))
    #expect(handoff.isFinished)
    #expect(list.isUserInteractionEnabled)
    #expect(!list.accessibilityElementsHidden)
    #expect(picture.superview == nil)
  }

  @Test func cancelledHandoffDeadlineCannotUnlockItsReplacement() async throws {
    let clock = TestClock()
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    let host = window.rootViewController!.view!
    host.layoutIfNeeded()
    let list = UICollectionView(frame: host.bounds, collectionViewLayout: UICollectionViewFlowLayout())
    host.addSubview(list)
    list.layer.speed = 0
    func make(_ hold: Double) -> TranscriptMarkHandoff {
      let picture = UIView()
      picture.layer.speed = 0
      return TranscriptMarkHandoff(
        picture: picture, owner: picture, frame: list.bounds, collectionView: list, hold: hold, clock: clock
      )
    }
    let first = make(0.2)
    first.cancel()
    let second = make(2)
    CATransaction.flush()
    defer { second.cancel() }
    await clock.advance(by: .milliseconds(1700))
    #expect(!second.isFinished)
    #expect(!list.isUserInteractionEnabled)
    await clock.advance(by: .seconds(1))
    #expect(second.isFinished)
    #expect(list.isUserInteractionEnabled)
  }

  @Test func activeHandoffOwnsTheListOnlyUntilItsRealTimeDeadline() throws {
    let fixture = try ColdList()
    defer { fixture.window.isHidden = true }
    let controller = fixture.controller
    controller.configuration.isLoading = false
    controller.hasLaidOutContent = true
    let watch = try #require(TranscriptTouchSafety.recoveries(for: controller).first { $0.owner == .transcript })
    let picture = UIView(frame: controller.collectionView.bounds)
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: picture, frame: picture.bounds,
      collectionView: controller.collectionView, hold: 1
    )
    controller.markHandoff = handoff
    defer { handoff.cancel() }
    #expect(!controller.collectionView.isUserInteractionEnabled)
    #expect(!watch.sample(now: 0))
    // Past the animation grace but inside its longest run: still the hand-off's.
    #expect(!watch.sample(now: 2), "The hand-off owns the list until it lands")
    #expect(watch.sample(now: 0.3, wall: TranscriptTouchSafety.handoffDeadline + 0.1), "However slow motion runs")
    #expect(handoff.isFinished)
    #expect(controller.collectionView.isUserInteractionEnabled)
    // A flag stranded after the hand-off is released, after a fresh grace period.
    controller.collectionView.isUserInteractionEnabled = false
    defer { controller.collectionView.isUserInteractionEnabled = true }
    #expect(!watch.sample(now: 16))
    #expect(!watch.sample(now: 17))
    #expect(watch.sample(now: 17.1))
    #expect(controller.collectionView.isUserInteractionEnabled)
  }
}
