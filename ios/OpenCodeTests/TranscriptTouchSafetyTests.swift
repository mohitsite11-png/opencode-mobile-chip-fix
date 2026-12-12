import ComposableArchitecture
import Dependencies
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import OpenCode

@MainActor
struct TranscriptTouchSafetyTests {
  @Test func transparentSiblingInterceptsTouchAndNamesOnlyGeometry() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    let root = UIViewController()
    window.rootViewController = root
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    root.view.layoutIfNeeded()
    let list = UIScrollView(frame: root.view.bounds)
    root.view.addSubview(list)
    let overlay = UIView(frame: root.view.bounds)
    overlay.backgroundColor = .clear
    overlay.accessibilityLabel = "PRIVATE LABEL MUST NOT BE LOGGED"
    root.view.addSubview(overlay)
    let point = CGPoint(x: 200, y: 300)
    let hit = try #require(window.hitTest(point, with: nil))
    #expect(hit === overlay)
    #expect(TranscriptTouchSafety.missesTranscript(hit, list: list))
    #expect(!TranscriptTouchSafety.isVisibleControl(hit, at: window.convert(point, to: window.screen.coordinateSpace)))
    let chain = TranscriptTouchSafety.chain(from: hit)
    #expect(chain.contains("alpha=1.000"))
    #expect(chain.contains("hidden=false"))
    #expect(chain.contains("UIWindow"))
    #expect(!chain.contains("PRIVATE"))
    overlay.isHidden = true
    #expect(!TranscriptTouchSafety.missesTranscript(window.hitTest(point, with: nil), list: list))
    overlay.isHidden = false
    overlay.alpha = 0
    #expect(!TranscriptTouchSafety.missesTranscript(window.hitTest(point, with: nil), list: list))
    overlay.alpha = 1
    overlay.isUserInteractionEnabled = false
    #expect(!TranscriptTouchSafety.missesTranscript(window.hitTest(point, with: nil), list: list))
  }

  @Test func visibleControlsAreExemptButInvisibleControlsAreNot() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    let button = UIButton(frame: CGRect(x: 100, y: 100, width: 44, height: 44))
    window.rootViewController!.view.addSubview(button)
    let point = button.convert(CGPoint(x: 20, y: 20), to: window.screen.coordinateSpace)
    #expect(TranscriptTouchSafety.isVisibleControl(button, at: point))
    button.alpha = 0
    #expect(!TranscriptTouchSafety.isVisibleControl(button, at: point))
  }

  @Test func listCellsReachTranscriptAndDisabledAncestorsAreDetected() {
    let host = UIView()
    let list = UIScrollView()
    host.addSubview(list)
    let cell = UIView()
    list.addSubview(cell)
    #expect(!TranscriptTouchSafety.missesTranscript(cell, list: list))
    #expect(TranscriptTouchSafety.disabledView(in: list) == nil)
    host.isUserInteractionEnabled = false
    #expect(TranscriptTouchSafety.disabledView(in: list) === host)
    host.isUserInteractionEnabled = true
    list.isScrollEnabled = false
    #expect(TranscriptTouchSafety.disabledView(in: list) === list)
    list.isScrollEnabled = true
    list.panGestureRecognizer.isEnabled = false
    #expect(TranscriptTouchSafety.disabledView(in: list) === list)
    list.panGestureRecognizer.isEnabled = true
    list.isUserInteractionEnabled = false
    #expect(TranscriptTouchSafety.disabledView(in: list) === list)
  }

  @Test func viewportExcludesHeaderComposerAndKeyboard() {
    let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 440, height: 900))
    list.contentInset = UIEdgeInsets(top: 100, left: 0, bottom: 350, right: 0)
    let viewport = TranscriptTouchSafety.viewport(of: list)
    #expect(viewport.height == 450)
    #expect(viewport.minY == list.bounds.minY + 100)
    #expect(viewport.maxY == list.bounds.maxY - 350)
  }

  @Test func recoveryNeedsOneContinuousSecondOfTheSameFault() {
    final class Holder {}
    var fault: TouchRecovery.Fault?
    var releases = 0
    let first = Holder(), second = Holder()
    let watch = TouchRecovery(owner: .transcript, inspect: { fault }, release: { releases += 1; fault = nil })
    fault = .init(.disabled, first)
    #expect(!watch.sample(now: 10))
    #expect(!watch.sample(now: 11), "Exactly one second is still a transition")
    fault = nil
    #expect(!watch.sample(now: 11.5), "Healthy resets the grace period")
    fault = .init(.disabled, first)
    #expect(!watch.sample(now: 12))
    fault = .init(.disabled, second)
    #expect(!watch.sample(now: 13.5), "A different holder starts over")
    fault = .init(.closed, second)
    #expect(!watch.sample(now: 15), "A different reason starts over")
    #expect(releases == 0)
    #expect(watch.sample(now: 16.01))
    #expect(releases == 1)
    #expect(!watch.sample(now: 20))
    fault = .init(.disabled, first)
    #expect(!watch.sample(now: 30), "A clock that went backwards starts over")
    #expect(!watch.sample(now: 5))
    #expect(watch.sample(now: 6.1))
  }

  @Test func faultsNameTheHolderTypeNotItsContent() {
    let label = UILabel()
    label.text = "secret message"
    let fault = TouchRecovery.Fault(.invisible, label)
    #expect(fault.kind == "UILabel")
    #expect(!fault.kind.contains("secret"))
  }

  // MARK: p282 prove-first (anomaly/main API)

  @Test func p282HandoffThatNeverLandsIsReleasedOnARealTimeDeadline() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let list = page.list
    let picture = UIView(frame: list.bounds)
    // Neither the render completion nor the hand-off's own deadline arrives.
    picture.layer.speed = 0
    list.layer.speed = 0
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: picture, frame: list.bounds, collectionView: list, hold: 1, clock: TestClock()
    )
    page.controller.markHandoff = handoff
    CATransaction.flush()
    let watch = try #require(TranscriptTouchSafety.recoveries(for: page.controller).first { $0.owner == .transcript })
    #expect(!watch.sample(now: 0))
    #expect(!watch.sample(now: 2))
    #expect(!list.isUserInteractionEnabled)
    #expect(watch.sample(now: 30))
    #expect(handoff.isFinished)
    #expect(list.isUserInteractionEnabled)
  }

  @Test func p282DisabledHostBetweenThePageAndTheListIsReleased() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    page.host.isUserInteractionEnabled = false
    let watches = TranscriptTouchSafety.recoveries(for: page.controller)
    for second in 0...3 { watches.forEach { $0.sample(now: Double(second)) } }
    #expect(page.host.isUserInteractionEnabled)
  }

  @Test func p282RecognizerStrandedMidGestureOverTheListIsReset() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let stuck = StrandedRecognizer()
    page.host.addGestureRecognizer(stuck)
    stuck.strand()
    #expect(stuck.state == .began)
    #expect(stuck.numberOfTouches == 0)
    let watches = TranscriptTouchSafety.recoveries(for: page.controller)
    for second in 0...3 { watches.forEach { $0.sample(now: Double(second)) } }
    #expect(stuck.state != .began && stuck.state != .changed)
    #expect(stuck.isEnabled)
  }

  @Test func p282InvisibleCatcherOverTheListIsReleasedAfterDeadDrags() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let catcher = UIView(frame: page.page.bounds)
    catcher.backgroundColor = .clear
    page.page.addSubview(catcher)
    let point = CGPoint(x: 200, y: 400)
    let hit = page.window.hitTest(point, with: nil)
    #expect(hit === catcher)
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    page.drag(safety, from: point, time: 10)
    #expect(page.window.hitTest(point, with: nil) === catcher, "One dead drag only logs")
    page.drag(safety, from: point, time: 11)
    #expect(page.window.hitTest(point, with: nil)?.isDescendant(of: page.list) == true)
  }

  @Test func deadDragNeverReleasesAnythingVisible() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let tinted = UIView(frame: page.page.bounds)
    tinted.backgroundColor = UIColor.black.withAlphaComponent(0.2)
    page.page.addSubview(tinted)
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    for second in 0..<4 { page.drag(safety, from: point, time: Double(second)) }
    #expect(tinted.isUserInteractionEnabled)
    // Nor a container: the catcher must be a leaf.
    tinted.backgroundColor = .clear
    tinted.addSubview(UIView(frame: .init(x: 0, y: 0, width: 10, height: 10)))
    for second in 4..<8 { page.drag(safety, from: point, time: Double(second)) }
    #expect(tinted.isUserInteractionEnabled)
  }

  @Test func deadDragLeavesLayersThatDrawWithoutContentsAlone() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    #expect(TranscriptTouchSafety.drawsNothing(UIView()))
    let shape = ShapeLayerView(frame: page.page.bounds)
    (shape.layer as? CAShapeLayer)?.path = UIBezierPath(rect: shape.bounds).cgPath
    let gradient = GradientLayerView(frame: page.page.bounds)
    (gradient.layer as? CAGradientLayer)?.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    for view in [shape, gradient] as [UIView] {
      #expect(!TranscriptTouchSafety.drawsNothing(view))
      page.page.addSubview(view)
      #expect(page.window.hitTest(point, with: nil) === view)
      for second in 0..<3 { page.drag(safety, from: point, time: Double(second)) }
      #expect(view.isUserInteractionEnabled)
      view.removeFromSuperview()
    }
  }

  @Test func releasedCatcherTakesTouchesAgainWhenThePageOrSessionMovesOn() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let catcher = UIView(frame: page.page.bounds)
    page.page.addSubview(catcher)
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    page.drag(safety, from: point, time: 1)
    page.drag(safety, from: point, time: 2)
    #expect(!catcher.isUserInteractionEnabled)
    safety.restoreCatchers(reason: "appeared")
    #expect(catcher.isUserInteractionEnabled)
    // Released again, then the same transcript shows another session.
    page.drag(safety, from: point, time: 3)
    page.drag(safety, from: point, time: 4)
    #expect(!catcher.isUserInteractionEnabled)
    page.controller.configuration.sessionID = "other"
    _ = safety.began(at: CGPoint(x: 200, y: 880), hit: nil, in: page.window, time: 5)
    #expect(catcher.isUserInteractionEnabled)
  }

  @Test func dragAndDropRecognizersAreNeverStranded() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let autoscroll = DragAutoscrollRecognizer()
    page.host.addGestureRecognizer(autoscroll)
    autoscroll.strand()
    #expect(!TranscriptTouchSafety.isStranded(autoscroll))
    let watches = TranscriptTouchSafety.recoveries(for: page.controller)
    for second in 0...3 { watches.forEach { $0.sample(now: Double(second)) } }
    #expect(autoscroll.state == .began, "A drag session's autoscroll keeps going")
  }

  @Test func deadDragNeedsTwoInARowOnTheSameCatcher() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let catcher = UIView(frame: page.page.bounds)
    page.page.addSubview(catcher)
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    page.drag(safety, from: point, time: 1)
    // A tap in between isn't a drag and changes nothing; a sideways swipe neither.
    page.drag(safety, from: point, by: CGSize(width: 0, height: 5), time: 2)
    page.drag(safety, from: point, by: CGSize(width: 120, height: 50), time: 3)
    page.drag(safety, from: point, time: 4)
    #expect(!catcher.isUserInteractionEnabled)
    catcher.isUserInteractionEnabled = true
    page.drag(safety, from: point, time: 5)
    page.drag(safety, from: point, cancelled: true, time: 6)
    #expect(catcher.isUserInteractionEnabled, "A cancelled touch is no dead drag")
  }

  @Test func dragOwnedByAnotherRecognizerIsNotDead() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let catcher = UIView(frame: page.page.bounds)
    page.page.addSubview(catcher)
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    for second in 0..<3 {
      // A fresh one each time: a cancelled recognizer only resets on the next turn.
      let owner = StrandedRecognizer()
      catcher.addGestureRecognizer(owner)
      #expect(safety.began(at: point, hit: catcher, in: page.window, time: Double(second)))
      owner.strand()
      safety.moved(to: CGPoint(x: point.x, y: point.y - 60), in: page.window, recognizers: [owner])
      catcher.removeGestureRecognizer(owner)
      safety.ended(at: CGPoint(x: point.x, y: point.y - 100), in: page.window, cancelled: false, time: Double(second))
    }
    #expect(catcher.isUserInteractionEnabled)
  }

  /// A scroll the list took can't end dead, so the window's recognizer
  /// lets it go on that move instead of following all twenty; a drag
  /// nothing took is followed to the end and still counts.
  @Test func dragTheListTookIsLetGoAtOnceButADeadOneIsFollowedToTheEnd() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let expedited = LockIsolated(0)
    let safety = withDependencies {
      $0.touchRecovery.expedite = { _ in expedited.withValue { $0 += 1 } }
    } operation: { TranscriptTouchSafety() }
    safety.register(page.controller)
    func move(_ step: Int) -> Bool {
      safety.moved(to: CGPoint(x: point.x, y: point.y - CGFloat(step) * 5), in: page.window, recognizers: nil)
    }

    #expect(safety.began(at: point, hit: page.list, in: page.window, time: 1))
    var followed = 0
    for step in 1...20 {
      if step == 3 { safety.drag?.panRecognized = true }
      if move(step) { followed += 1 }
    }
    #expect(followed == 2)
    #expect(safety.drag == nil)
    safety.ended(at: CGPoint(x: point.x, y: point.y - 100), in: page.window, cancelled: false, time: 1)
    #expect(expedited.value == 0)

    let catcher = UIView(frame: page.page.bounds)
    page.page.addSubview(catcher)
    #expect(safety.began(at: point, hit: catcher, in: page.window, time: 2))
    #expect((1...20).allSatisfy(move))
    safety.ended(at: CGPoint(x: point.x, y: point.y - 100), in: page.window, cancelled: false, time: 2)
    #expect(expedited.value == 1)
  }

  @Test func deadDragExpeditesFaultsStandingSinceTheTouchBegan() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let expedited = LockIsolated<[TimeInterval]>([])
    let safety = withDependencies {
      $0.touchRecovery.expedite = { began in expedited.withValue { $0.append(began) } }
    } operation: { TranscriptTouchSafety() }
    safety.register(page.controller)
    let before = CACurrentMediaTime()
    page.drag(safety, from: point, time: 1)
    #expect(expedited.value.count == 1)
    #expect((expedited.value.first ?? 0) >= before)
    // A drag that scrolled the list expedites nothing.
    #expect(safety.began(at: point, hit: page.list, in: page.window, time: 2))
    // Up into the history: past the end the follower settles straight back.
    let offset = page.list.contentOffset.y
    page.list.contentOffset.y -= 30
    #expect(abs(page.list.contentOffset.y - offset) >= 1)
    safety.ended(at: CGPoint(x: point.x, y: point.y - 100), in: page.window, cancelled: false, time: 2)
    #expect(expedited.value.count == 1)
  }

  /// A shown list the net doesn't count as a top page is followed only to
  /// log what held a dead drag, naming the guard; nothing is released.
  @Test func p547DragOnAShownListThatIsNotTopIsFollowedToLogOnly() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    page.container.settles = false
    let point = CGPoint(x: 200, y: 400)
    let expedited = LockIsolated(0)
    let safety = withDependencies {
      $0.touchRecovery.expedite = { _ in expedited.withValue { $0 += 1 } }
    } operation: { TranscriptTouchSafety() }
    safety.register(page.controller)
    #expect(TranscriptTouchSafety.notTopReason(page.controller) == "unsettled")
    #expect(safety.began(at: point, hit: page.list, in: page.window, time: 1))
    #expect(safety.drag?.notTop == "unsettled")
    safety.ended(at: CGPoint(x: point.x, y: point.y - 100), in: page.window, cancelled: false, time: 1)
    #expect(safety.drag == nil)
    #expect(expedited.value == 0)
    // Off the list (the drawer's scrim, a sheet) it isn't followed at all.
    #expect(!safety.began(at: point, hit: page.page, in: page.window, time: 2))
    page.container.settles = true
    #expect(TranscriptTouchSafety.notTopReason(page.controller) == "top")
  }

  @Test func touchOutsideTheViewportIsNotTracked() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let safety = TranscriptTouchSafety()
    safety.register(page.controller)
    // The composer's band at the bottom sits outside the list's viewport.
    #expect(!safety.began(at: CGPoint(x: 200, y: 880), hit: page.list, in: page.window, time: 0))
  }

  @Test func handoffDeadlineRunsFromItsStartNotFromWhenTheNetFirstSawIt() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let picture = UIView(frame: page.list.bounds)
    picture.layer.speed = 0
    page.list.layer.speed = 0
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: picture, frame: page.list.bounds, collectionView: page.list, hold: 1,
      clock: TestClock(), startedAt: 0
    )
    page.controller.markHandoff = handoff
    let watch = try #require(TranscriptTouchSafety.recoveries(for: page.controller).first { $0.owner == .transcript })
    // First seen two seconds in (the scene was inactive, say).
    #expect(!watch.sample(now: 2, wall: 2))
    #expect(!handoff.isFinished)
    #expect(watch.sample(now: 2.1, wall: TranscriptTouchSafety.handoffDeadline + 0.1))
    #expect(handoff.isFinished)
  }

  @Test func handoffInsideItsDeadlineIsNotExpedited() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let picture = UIView(frame: page.list.bounds)
    picture.layer.speed = 0
    page.list.layer.speed = 0
    let handoff = TranscriptMarkHandoff(
      picture: picture, owner: picture, frame: page.list.bounds, collectionView: page.list, hold: 1, clock: TestClock()
    )
    page.controller.markHandoff = handoff
    let watch = try #require(TranscriptTouchSafety.recoveries(for: page.controller).first { $0.owner == .transcript })
    #expect(!watch.sample(now: 0))
    #expect(!watch.expedite(touchBegan: 0.5, now: 1, wall: 1))
    #expect(!handoff.isFinished)
    #expect(watch.expedite(touchBegan: 0.5, now: 3, wall: 3))
    #expect(handoff.isFinished)
  }

  @Test func disabledPageAboveTheListIsLeftToTheDrawer() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    page.page.isUserInteractionEnabled = false
    let watches = TranscriptTouchSafety.recoveries(for: page.controller)
    for second in 0...3 { watches.forEach { $0.sample(now: Double(second)) } }
    #expect(!page.page.isUserInteractionEnabled)
  }

  @Test func slowMotionCannotStretchTheGracePastFourRealSeconds() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    page.host.isUserInteractionEnabled = false
    let watch = try #require(TranscriptTouchSafety.recoveries(for: page.controller).first { $0.owner == .transcript })
    // At 0.1× four real seconds are 0.4 s of animation time.
    #expect(!watch.sample(now: 0, wall: 0))
    #expect(!watch.sample(now: 0.3, wall: 3))
    #expect(watch.sample(now: 0.41, wall: 4.1))
    #expect(page.host.isUserInteractionEnabled)
  }

  @Test func existingShareIncludesBlockerLogsEvenWithRecordingOff() throws {
    try withDependencies {
      $0.diagnostics.appLog = { ["app: transcript_touch_blocked part=1 UIView alpha=1", "app: transcript_handoff_deadline restoring interaction", "unrelated"] }
    } operation: {
      let export = DiagnosticsExport(format: .text, events: [])
      let text = String(decoding: export.textData(), as: UTF8.self)
      #expect(text.contains("transcript_touch_blocked"))
      #expect(text.contains("transcript_handoff_deadline"))
      #expect(!text.contains("unrelated"))
      let bundle = try JSONDecoder().decode(DiagnosticsRecorder.ShareBundle.self, from: export.jsonData())
      #expect(bundle.events.isEmpty)
      #expect(bundle.appLog?.count == 2)
    }
  }
}

/// A session page as the drawer hosts it: the container's settled page, a
/// host standing in for SwiftUI's views, then the transcript list.
@MainActor
final class TranscriptPage {
  final class Container: UIViewController, TranscriptTouchContainer {
    let page = UIView()
    var settles = true
    var settledTranscriptPage: UIView? { settles ? page : nil }
    var touchStateSummary: String { "settles=\(settles)" }
  }

  let controller: TranscriptListViewController
  let window: UIWindow
  let container = Container()
  var page: UIView { container.page }
  let host = UIView()
  var list: UICollectionView { controller.collectionView }

  init() throws {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "touch", title: "Touch", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let store = Store(initialState: SessionFeature.State(server: server, session: session)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let items: [OpenCodeTranscriptItem] = (0..<40).map { .userText(id: "m\($0)", text: "Message \($0)") }
    let config = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: items),
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    controller = TranscriptListViewController(
      store: store, configuration: config, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
    window.rootViewController = container
    window.isHidden = false
    container.view.layoutIfNeeded()
    page.frame = container.view.bounds
    container.view.addSubview(page)
    host.frame = page.bounds
    page.addSubview(host)
    container.addChild(controller)
    controller.view.frame = host.bounds
    host.addSubview(controller.view)
    controller.didMove(toParent: container)
    container.view.layoutIfNeeded()
  }

  /// A one-finger drag, up by default, through the window's hit test.
  func drag(
    _ safety: TranscriptTouchSafety, from point: CGPoint, by travel: CGSize = CGSize(width: 0, height: -100),
    cancelled: Bool = false, time: TimeInterval
  ) {
    guard safety.began(at: point, hit: window.hitTest(point, with: nil), in: window, time: time) else { return }
    let end = CGPoint(x: point.x + travel.width, y: point.y + travel.height)
    safety.moved(to: CGPoint(x: (point.x + end.x) / 2, y: (point.y + end.y) / 2), in: window, recognizers: nil)
    safety.ended(at: end, in: window, cancelled: cancelled, time: time)
  }

  func close() {
    controller.markHandoff?.cancel()
    window.isHidden = true
    window.rootViewController = nil
  }
}

/// A recognizer left mid-gesture after its touches are gone.
final class StrandedRecognizer: UIGestureRecognizer {
  func strand() { state = .began }
}

/// Named like UIKit's drag and drop recognizers (`_UIDragAutoscrollGestureRecognizer`).
final class DragAutoscrollRecognizer: UIGestureRecognizer {
  func strand() { state = .began }
}

final class ShapeLayerView: UIView {
  override class var layerClass: AnyClass { CAShapeLayer.self }
}

final class GradientLayerView: UIView {
  override class var layerClass: AnyClass { CAGradientLayer.self }
}
