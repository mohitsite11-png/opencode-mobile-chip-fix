import ComposableArchitecture
import CoreGraphics
import SwiftUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import OpenCode

@Suite struct DirectionalPanGestureRecognizerTests {
  @Test func decisionTable() {
    typealias Origin = DirectionalPanGestureRecognizer.TouchOrigin
    typealias Decision = DirectionalPanGestureRecognizer.Decision
    let rows: [(Origin, Bool, CGFloat, CGFloat, Decision)] = [
      // Rows have no swipe actions: a leftward drag on one closes the drawer.
      (.drawerRow, true, -20, 1, .begin),
      (.drawerList, true, -20, 1, .begin),
      (.drawerChrome, true, -20, 1, .begin),
      (.exposedCard, true, -20, 1, .begin),
      // Toward the card, the list slides its rows to show their times.
      (.drawerRow, true, 20, 1, .reveal),
      (.drawerList, true, 20, 1, .reveal),
      (.drawerChrome, true, 20, 1, .begin),
      (.content(horizontalScrollerOwnsRightwardDrag: false), false, 20, 1, .begin),
      (.content(horizontalScrollerOwnsRightwardDrag: true), false, 20, 1, .fail),
      (.content(horizontalScrollerOwnsRightwardDrag: false), false, -20, 1, .fail),
      (.content(horizontalScrollerOwnsRightwardDrag: false), false, 9, 10, .fail),
      (.content(horizontalScrollerOwnsRightwardDrag: false), false, 3, 2, .wait),
    ]
    for (origin, presented, dx, dy, expected) in rows {
      #expect(DirectionalPanGestureRecognizer.decision(
        origin: origin,
        presented: presented,
        dx: dx,
        dy: dy
      ) == expected)
    }
  }

  /// Inbox Sidebar rows have swipe actions: either way, the drag is theirs,
  /// while the list's gaps, the chrome and the card still close the drawer.
  @Test func inboxSidebarRowsKeepTheirSwipes() {
    let decide = { (origin: DirectionalPanGestureRecognizer.TouchOrigin, dx: CGFloat) in
      DirectionalPanGestureRecognizer.decision(origin: origin, presented: true, rowsOwnSwipes: true, dx: dx, dy: 1)
    }
    #expect(decide(.drawerRow, -20) == .fail)
    #expect(decide(.drawerRow, 20) == .fail)
    #expect(decide(.drawerList, -20) == .begin)
    #expect(decide(.drawerChrome, -20) == .begin)
    #expect(decide(.exposedCard, -20) == .begin)
    #expect(DirectionalPanGestureRecognizer.decision(origin: .content(horizontalScrollerOwnsRightwardDrag: false), presented: false, rowsOwnSwipes: true, dx: 20, dy: 1) == .begin)
  }
}

@Suite struct DrawerSpringTests {
  @Test func arrivesOnceAndStopsAtTheEdge() {
    for (position, velocity) in [(CGFloat(330), CGFloat(0)), (200, -2_000), (100, -9_000)] {
      var spring = DrawerSpring(position: position, velocity: velocity, target: 0, bounds: 0...330)
      var arrivals = 0
      for _ in 0..<240 {
        let events = spring.step(1.0 / 120)
        arrivals += events.filter { $0 == .arrived }.count
        #expect(spring.position >= 0, "never passes the edge")
        if events.contains(.settled) { break }
      }
      #expect(arrivals == 1)
      #expect(spring.position == 0)
    }
  }

  /// A fast full swipe released right on an edge, still moving outwards,
  /// stops there instead of sliding off screen and springing back.
  @Test func aReleaseOnTheEdgeMovingOutwardsStopsThere() {
    for (target, velocity) in [(CGFloat(0), CGFloat(-2_500)), (330, 2_500)] {
      var spring = DrawerSpring(position: target, velocity: velocity, target: target, bounds: 0...330)
      let events = spring.step(1.0 / 120)
      #expect(spring.position == target, "never leaves the edge it's resting on")
      #expect(events.contains(.arrived))
      #expect(events.contains(.settled))
    }
    // Moving outwards from just inside an edge: never passes it.
    for (start, target, velocity) in [(CGFloat(3), CGFloat(0), CGFloat(-4_000)), (327, 330, 4_000)] {
      var spring = DrawerSpring(position: start, velocity: velocity, target: target, bounds: 0...330)
      for _ in 0..<60 {
        _ = spring.step(1.0 / 120)
        #expect((0...330).contains(spring.position))
      }
      #expect(spring.position == target)
    }
  }

  @Test func displayCornersByDevice() {
    #expect(DrawerCorner.displayRadius(screen: CGSize(width: 440, height: 956), hasHomeIndicator: true, idiom: .phone) == 62)
    #expect(DrawerCorner.displayRadius(screen: CGSize(width: 956, height: 440), hasHomeIndicator: true, idiom: .phone) == 62, "either orientation")
    #expect(DrawerCorner.displayRadius(screen: CGSize(width: 390, height: 844), hasHomeIndicator: true, idiom: .phone) == 47.33)
    #expect(DrawerCorner.displayRadius(screen: CGSize(width: 500, height: 1000), hasHomeIndicator: true, idiom: .phone) == 39, "an unlisted phone stays conservative")
    #expect(DrawerCorner.displayRadius(screen: CGSize(width: 375, height: 667), hasHomeIndicator: false, idiom: .phone) == 0, "square displays stay square")
    #expect(DrawerCorner.displayRadius(screen: CGSize(width: 820, height: 1180), hasHomeIndicator: true, idiom: .pad) == 18)
    #expect(DrawerCorner.radius(isMoving: false, offset: 0, display: 62) == 0)
    #expect(DrawerCorner.radius(isMoving: true, offset: 0, display: 62) == 62)
    #expect(DrawerCorner.radius(isMoving: false, offset: 330, display: 62) == 62)
  }

  @Test func sidebarDimClearsSlightlyFasterThanLinear() {
    #expect(DrawerDim.alpha(progress: 0, maximum: 0.5) == 0.5)
    #expect(DrawerDim.alpha(progress: 1, maximum: 0.5) == 0)
    #expect(DrawerDim.alpha(progress: 2, maximum: 0.5) == 0)
    let half = DrawerDim.alpha(progress: 0.5, maximum: 0.5)
    #expect(half < 0.25 && half > 0.18)
    var previous: CGFloat = 1
    for step in 0...20 {
      let alpha = DrawerDim.alpha(progress: CGFloat(step) / 20, maximum: 0.5)
      #expect(alpha <= previous)
      previous = alpha
    }
    let light = DrawerDim.maximum(for: UITraitCollection(userInterfaceStyle: .light))
    let dark = DrawerDim.maximum(for: UITraitCollection(userInterfaceStyle: .dark))
    #expect((0.6...0.7).contains(light) && (0.6...0.7).contains(dark))
  }
}

@Suite struct DrawerHoldTests {
  @Test func aHoldKeepsItsTouch() {
    #expect(!DirectionalPanGestureRecognizer.yieldsToHold(heldFor: 0.05, holdBegan: false), "a quick drag is the drawer's")
    #expect(DirectionalPanGestureRecognizer.yieldsToHold(heldFor: 0.6, holdBegan: false), "a rested finger keeps its hold")
    #expect(DirectionalPanGestureRecognizer.yieldsToHold(heldFor: 0.1, holdBegan: true), "a begun long press keeps its touch")
    #expect(!DirectionalPanGestureRecognizer.yieldsToHold(heldFor: 0.6, holdBegan: true, isCardSwipe: true), "in Catch Up, holding before dragging still drags the card")
  }
}

@Suite struct DrawerTimeRevealTests {
  @Test func rowsFollowThenRubberBand() {
    let reach: CGFloat = 76
    #expect(DrawerTimeReveal.offset(for: -40, reach: reach) == 0)
    #expect(DrawerTimeReveal.offset(for: 0, reach: reach) == 0)
    #expect(abs(DrawerTimeReveal.offset(for: 40, reach: reach) - 34) < 0.01, "follows the finger closely at first")
    var previous: CGFloat = 0
    for translation in stride(from: CGFloat(0), through: 1_000, by: 10) {
      let offset = DrawerTimeReveal.offset(for: translation, reach: reach)
      #expect(offset >= previous, "never moves back while the finger moves on")
      #expect(offset < reach * 1.35, "rubber-bands short of a limit")
      previous = offset
    }
    #expect(DrawerTimeReveal.offset(for: 120, reach: reach) > reach, "far enough to uncover the times")
  }

  @MainActor @Test func releasingSpringsBackAndReduceMotionOnlyFades() {
    let reveal = DrawerTimeReveal()
    reveal.update(.began, reach: 76, reducedMotion: false)
    reveal.update(.changed(150), reach: 76, reducedMotion: false)
    #expect(reveal.offset > 76)
    #expect(reveal.progress == 1)
    reveal.update(.ended, reach: 76, reducedMotion: false)
    #expect(reveal.offset == 0)
    #expect(reveal.progress == 0)
    #expect(reveal.peakProgress == 1)

    reveal.update(.began, reach: 76, reducedMotion: true)
    reveal.update(.changed(38), reach: 76, reducedMotion: true)
    #expect(reveal.offset == 0, "Reduce Motion never slides the rows")
    #expect(abs(reveal.progress - 0.5) < 0.001)
  }

  /// The time stands in the gutter the slide opens, right-aligned
  /// `spacing` short of the row's leading edge, and never over the row.
  @MainActor @Test(arguments: [CGFloat(0), 40, 76])
  func revealedTimeStaysLeftOfTheRow(offset: CGFloat) throws {
    let cell = makeDrawerTestCell(layout: .forceLeftToRight)
    cell.applyReveal(offset: offset, progress: 1)
    let time = try #require(Self.label(saying: "Yesterday", in: cell.contentView), "the time is shown")
    let frame = time.convert(time.bounds, to: cell.contentView)
    let rowLeading = DrawerListStyle().rowEdge + offset
    #expect(frame.maxX <= rowLeading - DrawerTimeReveal.spacing + 0.5, "the time ends short of the row: \(frame.maxX) vs \(rowLeading)")
    #expect(frame.minX > rowLeading - 90, "the time hugs the row's leading edge")
  }

  @MainActor private static func label(saying text: String, in view: UIView) -> UILabel? {
    // The title's own copy (Reduce Motion's cross-fade) stays hidden.
    if let label = view as? UILabel, label.text == text, label.alpha > 0 { return label }
    return view.subviews.lazy.compactMap { label(saying: text, in: $0) }.first
  }

  @Test func timestampsReadLikeMessages() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let locale = Locale(identifier: "en_US")
    // Wednesday, October 7, 2026, 3:00 PM.
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 7, hour: 15)))
    func text(_ components: DateComponents) throws -> String {
      let date = try #require(calendar.date(from: components))
      return DrawerTimestamp.text(for: date, now: now, calendar: calendar, locale: locale)
        .replacingOccurrences(of: "\u{202F}", with: " ")
    }
    #expect(try text(DateComponents(year: 2026, month: 10, day: 7, hour: 12, minute: 28)) == "12:28 PM")
    #expect(try text(DateComponents(year: 2026, month: 10, day: 6, hour: 23, minute: 59)) == "Yesterday")
    #expect(try text(DateComponents(year: 2026, month: 10, day: 2, hour: 9)) == "Friday")
    #expect(try text(DateComponents(year: 2026, month: 10, day: 1, hour: 9)) == "Thursday")
    #expect(try text(DateComponents(year: 2026, month: 9, day: 30, hour: 9)) == "9/30/2026")
  }
}

@MainActor
struct CatchUpTransitionTests {
  @Test func cardRotationDoesNotChangeHeaderOrComposerLayout() throws {
    let header = UIView()
    header.backgroundColor = .red
    let composer = UIView()
    composer.backgroundColor = .blue
    let content = Color.white
      .overlay(alignment: .top) {
        ComposerProbe(view: header).frame(height: 52).padding(.top, 8)
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        ComposerProbe(view: composer).frame(height: 80).padding(.bottom, 12)
      }
    let controller = SessionDrawerViewController(
      content: content, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.white }, width: 330, reducedMotion: false, isPresented: false
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    controller.view.layoutIfNeeded()
    controller.updateCatchUp(.init(queue: ["a", "b"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {}), animated: false)
    let card = try #require(controller.children.last?.view.superview)
    let expectedRadius = CatchUpMetrics.cornerRadius
    #expect(expectedRadius == 28 + CatchUpMetrics.composerInset)
    #expect(card.layer.cornerRadius == expectedRadius)
    #expect(controller.stack.previewCard.layer.cornerRadius == expectedRadius)
    #expect(card.safeAreaInsets == .zero)
    #expect(controller.stack.previewCard.safeAreaInsets == .zero)
    _ = try #require(card.snapshotView(afterScreenUpdates: true))
    let restingHeader = header.convert(header.bounds, to: card)
    let restingComposer = composer.convert(composer.bounds, to: card)
    #expect(restingHeader.height == 52)
    #expect(restingComposer.height == 80)
    for direction in [CGFloat(-1), 1] {
      for distance in [CGFloat(12), 60, 132, 180] {
        controller.stack.applyDrag(CGPoint(x: direction * distance, y: 20))
        controller.view.layoutIfNeeded()
        _ = card.snapshotView(afterScreenUpdates: true)
        #expect(card.safeAreaInsets == .zero)
        let draggedHeader = header.convert(header.bounds, to: card)
        let draggedComposer = composer.convert(composer.bounds, to: card)
        #expect(abs(draggedHeader.minY - restingHeader.minY) < 1)
        #expect(abs(draggedHeader.width - restingHeader.width) < 1)
        #expect(abs(draggedHeader.height - restingHeader.height) < 1)
        #expect(abs(draggedComposer.minY - restingComposer.minY) < 1)
        #expect(abs(draggedComposer.width - restingComposer.width) < 1)
        #expect(abs(draggedComposer.height - restingComposer.height) < 1)
      }
    }
  }

  @Test func realSessionCardLocksHeaderTranscriptAndComposerAcrossSwipeAndPromotion() async throws {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(
      id: "ses_1", title: "Fix login flow", projectID: "prj_1", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 100), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    let project = OpenCodeProject(id: "prj_1", name: "web-dashboard", directory: "/project")
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Sign-in loops back to the login page after a password reset."),
    ]
    var state = SessionFeature.State(server: server, session: session, cachedItems: items, isRunning: false)
    state.readsOnView = false
    let store = Store(initialState: state) {
      Reduce<SessionFeature.State, SessionFeature.Action> { state, action in
        if case .firstContentFrameRendered = action { state.hasRenderedFirstContentFrame = true }
        return .none
      }
    }
    let context = SessionListContext(project: project, isPinned: false, isUnread: true, isMuted: false)
    let makeSessionView = {
      SessionView(store: store, onCatchUpOpen: {}, listContext: context)
    }
    let controller = SessionDrawerViewController(
      content: makeSessionView(), drawer: Color.black, chrome: Color.gray,
      preview: { _ in makeSessionView() }, width: 330, reducedMotion: false, isPresented: false
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    controller.updateCatchUp(.init(queue: ["ses_1", "ses_2"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {}), animated: false)
    controller.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(50))
    controller.view.layoutIfNeeded()

    let card = try #require(controller.children.last?.view.superview)
    let preview = controller.stack.previewCard
    _ = card.snapshotView(afterScreenUpdates: true)
    _ = preview.snapshotView(afterScreenUpdates: true)

    func findScrollView(in root: UIView) -> UIScrollView? {
      if let scroll = root as? UIScrollView, scroll.accessibilityIdentifier == "transcript-list" { return scroll }
      for sub in root.subviews {
        if let found = findScrollView(in: sub) { return found }
      }
      return nil
    }
    func findTextView(in root: UIView) -> UITextView? {
      if let text = root as? UITextView { return text }
      for sub in root.subviews {
        if let found = findTextView(in: sub) { return found }
      }
      return nil
    }
    let cardScroll = try #require(findScrollView(in: card))
    let previewScroll = try #require(findScrollView(in: preview))
    let cardComposer = try #require(findTextView(in: card))
    let previewComposer = try #require(findTextView(in: preview))
    let restingAdjusted = cardScroll.adjustedContentInset
    let restingSafe = cardScroll.safeAreaInsets
    let restingComposerRect = cardComposer.convert(cardComposer.bounds, to: card)
    let previewComposerRect = previewComposer.convert(previewComposer.bounds, to: preview)

    #expect(restingSafe.bottom == 0)
    #expect(previewScroll.safeAreaInsets == restingSafe)
    #expect(abs(previewScroll.adjustedContentInset.top - restingAdjusted.top) < 0.5)
    #expect(abs(previewScroll.adjustedContentInset.bottom - restingAdjusted.bottom) < 0.5)
    #expect(abs(previewComposerRect.minY - restingComposerRect.minY) < 1)
    #expect(abs(previewComposerRect.height - restingComposerRect.height) < 1)

    for distance in [CGFloat(-160), -40, 16, 80, 132, 200] {
      controller.stack.applyDrag(CGPoint(x: distance, y: 12))
      controller.view.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(20))
      controller.view.layoutIfNeeded()
      let draggedComposerRect = cardComposer.convert(cardComposer.bounds, to: card)
      #expect(card.transform == .identity, "the live session card never rotates while dragCard carries the rotated surface")
      #expect(!controller.stack.dragCard.isHidden)
      #expect(cardScroll.safeAreaInsets == restingSafe)
      #expect(abs(cardScroll.adjustedContentInset.top - restingAdjusted.top) < 0.5)
      #expect(abs(cardScroll.adjustedContentInset.bottom - restingAdjusted.bottom) < 0.5)
      #expect(abs(draggedComposerRect.minY - restingComposerRect.minY) < 0.5)
      #expect(abs(draggedComposerRect.height - restingComposerRect.height) < 0.5)
    }
    // Releasing past the threshold flings from the dragged position without
    // snapping back to the origin first.
    controller.stack.fling(.markRead)
    let flyingSnapshot = try #require(controller.view.subviews.last { $0 !== controller.stack.dragCard && $0 !== card })
    #expect(abs(flyingSnapshot.transform.tx) > 150)
  }

  @Test func immediateDismissUndoAndExitLeaveNoTransitionSnapshots() throws {
    let controller = SessionDrawerViewController(
      content: Color.white, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.white }, width: 330, reducedMotion: false, isPresented: true
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    controller.view.layoutIfNeeded()
    let card = try #require(controller.children.last?.view.superview)
    _ = try #require(card.snapshotView(afterScreenUpdates: true))
    let cardChildren = card.subviews.count
    let layers = controller.view.subviews.count
    var dismissed = 0
    var undone = 0
    let stage = CatchUpStage(
      queue: ["first", "second"], undoDirection: .markRead,
      onDismiss: { _ in dismissed += 1 }, onUndo: { undone += 1 }, onExit: {}
    )

    controller.updateCatchUp(stage, animated: true)
    #expect(card.subviews.count == cardChildren + 1, "The entrance owns an outgoing snapshot")
    controller.dismissCard(.markRead)
    #expect(dismissed == 0, "The store hears a dismissal the frame after its flight starts")
    #expect(card.subviews.count == cardChildren, "The entrance must finish before a flight takes ownership")
    controller.undoCard()
    #expect(dismissed == 1, "Undo lands the flight, and the dismissal reaches the store before the undo")
    #expect(undone == 1)
    controller.updateCatchUp(nil, animated: true)
    // Re-enter and leave before the exit morph completes, too.
    controller.updateCatchUp(stage, animated: false)
    controller.updateCatchUp(nil, animated: false)
    #expect(card.subviews.count == cardChildren)
    #expect(controller.view.subviews.count == layers, "Flights and morphs must release every snapshot")
    #expect(card.transform == .identity)
    #expect(card.alpha == 1)
  }

  @Test func catchingCardMidSettleTakesOverFromDrawnPositionAndFlickCommits() async throws {
    final class ScriptedCatchUpPan: UIPanGestureRecognizer {
      var scriptedState: UIGestureRecognizer.State = .possible
      var scriptedTranslation: CGPoint = .zero
      var scriptedVelocity: CGPoint = .zero
      override var state: UIGestureRecognizer.State {
        get { scriptedState }
        set { scriptedState = newValue }
      }
      override func translation(in view: UIView?) -> CGPoint { scriptedTranslation }
      override func velocity(in view: UIView?) -> CGPoint { scriptedVelocity }
    }

    let controller = SessionDrawerViewController(
      content: Color.white, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.white }, width: 330, reducedMotion: false, isPresented: false
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    controller.view.layoutIfNeeded()
    var dismissed: [HomeFeature.CatchUpDisposition] = []
    let stage = CatchUpStage(
      queue: ["first", "second"], undoDirection: nil,
      onDismiss: { dismissed.append($0) }, onUndo: {}, onExit: {}
    )
    controller.updateCatchUp(stage, animated: false)

    // 1. Short slow drag (68 pt < 105.6 pt) snaps back.
    let pan = ScriptedCatchUpPan()
    pan.scriptedState = .began
    pan.scriptedTranslation = .zero
    controller.stack.handlePan(pan)
    pan.scriptedState = .changed
    pan.scriptedTranslation = CGPoint(x: 68, y: 6)
    controller.stack.handlePan(pan)
    pan.scriptedState = .ended
    pan.scriptedVelocity = .zero
    controller.stack.handlePan(pan)
    #expect(dismissed.isEmpty, "Short slow drag snaps back instead of committing")

    // 2. Let the snap-back spring run ~60 ms, then catch the card mid-flight.
    try await Task.sleep(for: .milliseconds(60))
    let midSettleX = controller.stack.dragOffset.x
    #expect(midSettleX > 5 && midSettleX < 68, "Card is mid-flight toward zero")

    pan.scriptedState = .began
    pan.scriptedTranslation = .zero
    controller.stack.handlePan(pan)
    #expect(abs(controller.stack.dragOffset.x - midSettleX) < 0.01, "Catching mid-flight starts from the exact drawn position")

    // 3. Flick from the caught position (short additional drag + 680 pt/s velocity) commits.
    pan.scriptedState = .changed
    pan.scriptedTranslation = CGPoint(x: 24, y: 0)
    controller.stack.handlePan(pan)
    #expect(abs(controller.stack.dragOffset.x - (midSettleX + 24)) < 0.01)
    pan.scriptedState = .ended
    pan.scriptedVelocity = CGPoint(x: 680, y: 0)
    controller.stack.handlePan(pan)
    #expect(dismissed.isEmpty, "The store hears the dismissal the frame after the flight starts")
    let heardBy = CACurrentMediaTime() + 1
    while dismissed.isEmpty, CACurrentMediaTime() < heardBy {
      try await Task.sleep(for: .milliseconds(8))
    }
    #expect(dismissed == [.markRead], "Fast flick commits via projected landing")

    // 4. Dismantling the controller while a snap-back display link is active does not leak or crash.
    var transient: SessionDrawerViewController<Color, Color, Color, Color>? = SessionDrawerViewController(
      content: Color.white, drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.white }, width: 330, reducedMotion: false, isPresented: false
    )
    weak var weakTransient = transient
    window.rootViewController = transient
    transient?.view.layoutIfNeeded()
    transient?.updateCatchUp(stage, animated: false)
    pan.scriptedState = .began
    pan.scriptedTranslation = .zero
    transient?.stack.handlePan(pan)
    pan.scriptedState = .changed
    pan.scriptedTranslation = CGPoint(x: 60, y: 0)
    transient?.stack.handlePan(pan)
    pan.scriptedState = .ended
    pan.scriptedVelocity = .zero
    transient?.stack.handlePan(pan)
    window.rootViewController = nil
    transient = nil
    try await Task.sleep(for: .milliseconds(40))
    #expect(weakTransient == nil, "Weak display-link target lets the controller deallocate mid-settle")
  }
}

@MainActor
struct SessionDrawerSettleTests {
  private final class Harness {
    let controller: SessionDrawerViewController<Color, Color, Color, Color>
    let window: UIWindow
    var settled: [Bool] = []
    var commits = 0
    var presentations: [Bool] = []
    var screenChanges: [UIView?] = []

    init(reducedMotion: Bool = false, isPresented: Bool = false) throws {
      controller = SessionDrawerViewController(
        content: Color.white, drawer: Color.black, chrome: Color.gray,
        preview: { _ in Color.white }, width: 330, reducedMotion: reducedMotion, isPresented: isPresented
      )
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
      window.rootViewController = controller
      window.makeKeyAndVisible()
      controller.view.layoutIfNeeded()
      controller.onArrived = { [unowned self] in self.settled.append($0) }
      controller.onCommitted = { [unowned self] in self.commits += 1 }
      controller.onPresentationChanged = { [unowned self] in self.presentations.append($0) }
      controller.postScreenChanged = { [unowned self] in self.screenChanges.append($0 as? UIView) }
    }

    var scrim: UIView? {
      controller.view.subviews.lazy.flatMap(\.subviews).first { $0.accessibilityLabel == "Close session list" }
    }

    /// Longer than the 0.3 s settle.
    func waitForSettle() async throws {
      try await Task.sleep(for: .milliseconds(600))
    }

    /// Motion still landing after the test must not reach the harness.
    func close() {
      controller.onArrived = { _ in }
      controller.onCommitted = {}
      controller.onPresentationChanged = { _ in }
      controller.postScreenChanged = { _ in }
      window.endEditing(true)
      controller.viewDidDisappear(false)
      window.rootViewController = nil
      window.isHidden = true
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
          UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
        ]
      )
    }
  }

  /// A pan whose state the test sets (UIKit ignores state set on a
  /// recognizer outside touch handling).
  private final class ScriptedPan: DirectionalPanGestureRecognizer {
    var scripted: UIGestureRecognizer.State = .possible
    override var state: UIGestureRecognizer.State {
      get { scripted }
      set { scripted = newValue }
    }
  }

  @Test func eachOpenAndCloseArrivesOnceAndACancelNever() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.setPresented(true, animated: true)
    try await harness.waitForSettle()
    #expect(harness.settled == [true], "one arrival as it lands open, none as the spring settles")
    harness.controller.beginDrag()
    harness.controller.drag(translation: -60)
    harness.controller.endDrag(velocity: 0)
    try await harness.waitForSettle()
    #expect(harness.settled == [true], "a drag that falls back open never arrives again")
    harness.controller.beginDrag()
    harness.controller.drag(translation: -250)
    harness.controller.endDrag(velocity: -900)
    try await harness.waitForSettle()
    #expect(harness.settled == [true, false])
  }

  @Test func hapticPlaysAtReleaseBeforeTheSpringAndNeverAgainAtArrival() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 45)
    #expect(harness.commits == 0)
    harness.controller.endDrag(velocity: 900)
    #expect(harness.commits == 1, "The release, not a later display frame, plays the tick")
    #expect(harness.settled.isEmpty)
    try await harness.waitForSettle()
    #expect(harness.commits == 1)
    harness.controller.beginDrag()
    harness.controller.drag(translation: -220)
    harness.controller.endDrag(velocity: 0)
    #expect(harness.commits == 2)
    try await harness.waitForSettle()
    #expect(harness.commits == 2)
  }

  @Test func cancelledAndReturningDragsStaySilentButACommittedReversalTicks() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 80)
    harness.controller.endDrag(velocity: 0)
    #expect(harness.commits == 0)
    try await harness.waitForSettle()
    harness.controller.beginDrag()
    harness.controller.drag(translation: 250)
    harness.controller.cancelDrag()
    #expect(harness.commits == 0)
    try await harness.waitForSettle()
    harness.controller.setPresented(true, animated: true)
    #expect(harness.commits == 1)
    try await Task.sleep(for: .milliseconds(80))
    harness.controller.beginDrag()
    harness.controller.endDrag(velocity: -900)
    #expect(harness.commits == 2, "Catching and reversing a committed opening is a new decision")
    try await harness.waitForSettle()
    #expect(harness.commits == 2)
  }

  @Test func drawerDepthFollowsTheFingerAndResetsForReducedMotionAndSidebar() throws {
    for reducesMotion in [false, true] {
      let harness = try Harness(reducedMotion: reducesMotion)
      defer { harness.close() }
      let drawer = try #require(harness.controller.children.first?.view)
      let dim = try #require(harness.controller.view.subviews.first { $0.backgroundColor == DrawerDim.color })
      let host = try #require(harness.controller.children.first as? UIHostingController<Color>)
      #expect(host.safeAreaRegions.isEmpty, "Home supplies fixed insets; depth must not change layout")
      harness.controller.beginDrag()
      for fraction in [CGFloat(0), 0.25, 0.5, 0.75, 1, 0.5] {
        harness.controller.drag(translation: 330 * fraction)
        #expect(abs(drawer.transform.a - (reducesMotion ? 1 : 0.96 + 0.04 * fraction)) < 0.0001)
        #expect(drawer.transform.a == drawer.transform.d, "Uniform scale; no stretching")
        #expect(dim.transform == .identity)
        #expect(dim.frame.minX == 0 && dim.frame.minY == 0)
        #expect(dim.frame.maxY == harness.controller.view.bounds.maxY, "Dimming covers the entire unscaled surface")
        #expect(dim.frame.maxX == harness.controller.view.bounds.maxX, "The card's open corners show dim, not a bright strip")
      }
      harness.controller.update(
        content: Color.white, drawer: Color.black, chrome: Color.gray,
        preview: { _ in Color.white }, width: 330, reducedMotion: !reducesMotion
      )
      #expect(abs(drawer.transform.a - (reducesMotion ? 0.98 : 1)) < 0.0001, "A live Reduce Motion change applies without resizing")
      if !reducesMotion { continue }
      #expect(drawer.transform.a < 1, "Recedes mid-drag before the sidebar takes over")
      harness.controller.setSidebar(true, animated: false)
      #expect(drawer.transform == .identity, "An iPad sidebar never recedes")
      #expect(host.safeAreaRegions == .container, "The sidebar keeps the window's safe area")
    }
  }

  @Test func cardKeepsTheDisplayCornersFromTheFirstFrameUntilItRestsShut() async throws {
    let harness = try Harness()
    defer { harness.close() }
    let card = try #require(harness.controller.children.last?.view.superview)
    let display = DrawerCorner.displayRadius(
      screen: harness.window.screen.bounds.size,
      hasHomeIndicator: harness.window.safeAreaInsets.bottom > 0,
      idiom: harness.controller.traitCollection.userInterfaceIdiom
    )
    #expect(card.layer.cornerRadius == 0, "square at rest shut")
    harness.controller.beginDrag()
    harness.controller.drag(translation: 0)
    #expect(card.layer.cornerRadius == display, "rounded as soon as the drag starts")
    for translation in [CGFloat(20), 165, 330, 4] {
      harness.controller.drag(translation: translation)
      #expect(card.layer.cornerRadius == display, "constant through the slide")
    }
    harness.controller.endDrag(velocity: 0)
    #expect(card.layer.cornerRadius == display, "still rounded while it settles")
    try await harness.waitForSettle()
    #expect(card.layer.cornerRadius == 0, "square again once it rests shut")

    harness.controller.setPresented(true, animated: true)
    #expect(card.layer.cornerRadius == display, "an opening rounds from its first frame")
    try await harness.waitForSettle()
    #expect(card.layer.cornerRadius == display)
  }

  @Test func reducedMotionStillRoundsTheDraggedCard() throws {
    let harness = try Harness(reducedMotion: true)
    defer { harness.close() }
    let card = try #require(harness.controller.children.last?.view.superview)
    harness.controller.beginDrag()
    harness.controller.drag(translation: 40)
    #expect(card.layer.cornerRadius > 0 || harness.window.safeAreaInsets.bottom == 0)
    harness.controller.endDrag(velocity: 0)
    #expect(card.layer.cornerRadius == 0, "settles shut at once, square")
  }

  @Test func sidebarDimFollowsTheCard() async throws {
    let harness = try Harness()
    defer { harness.close() }
    let dim = try #require(harness.controller.view.subviews.first { $0.backgroundColor == DrawerDim.color })
    let maximum = DrawerDim.maximum(for: harness.controller.traitCollection)
    harness.controller.beginDrag()
    for fraction in [0.0, 0.3, 0.6, 1.0] {
      harness.controller.drag(translation: 330 * fraction)
      #expect(abs(dim.alpha - DrawerDim.alpha(progress: fraction, maximum: maximum)) < 0.001)
    }
    harness.controller.cancelDrag()

    // Caught mid-settle, it picks up from where the card is, with no jump.
    harness.controller.setPresented(true, animated: true)
    try await Task.sleep(for: .milliseconds(80))
    harness.controller.beginDrag()
    harness.controller.drag(translation: 0)
    let card = try #require(harness.controller.children.last?.view.superview)
    #expect(abs(dim.alpha - DrawerDim.alpha(progress: card.transform.tx / 330, maximum: maximum)) < 0.001)
    harness.controller.drag(translation: -20)
    #expect(abs(dim.alpha - DrawerDim.alpha(progress: card.transform.tx / 330, maximum: maximum)) < 0.001)
    harness.controller.cancelDrag()
  }

  @Test func buttonOpenAndCloseEachSettleOnce() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.setPresented(true, animated: true)
    #expect(harness.settled.isEmpty, "State acknowledgement waits for the drawer to arrive")
    #expect(harness.commits == 1, "The tap gets its feedback immediately")
    try await harness.waitForSettle()
    #expect(harness.settled == [true])
    harness.controller.setPresented(false, animated: true)
    #expect(harness.commits == 1, "Choosing a session or New Session closes it quietly: that tap is navigation")
    try await harness.waitForSettle()
    #expect(harness.settled == [true, false])
    harness.controller.setPresented(true, animated: true)
    #expect(harness.commits == 2)
    #expect(harness.controller.accessibilityPerformEscape())
    #expect(harness.commits == 3, "Closing it by hand (Escape, a tap on the card) plays the snap")
  }

  @Test func dragsThatFallBackNeverSettle() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 60)
    harness.controller.endDrag(velocity: 0)
    try await harness.waitForSettle()
    #expect(harness.settled.isEmpty)

    harness.controller.setPresented(true, animated: false)
    #expect(harness.settled == [true])
    harness.controller.beginDrag()
    harness.controller.drag(translation: -60)
    harness.controller.cancelDrag()
    try await harness.waitForSettle()
    #expect(harness.settled == [true])
  }

  @Test func dragsAndFlicksSettleOnceEachWay() async throws {
    let harness = try Harness()
    defer { harness.close() }
    harness.controller.beginDrag()
    harness.controller.drag(translation: 30)
    harness.controller.endDrag(velocity: 900)
    try await harness.waitForSettle()
    #expect(harness.settled == [true])
    harness.controller.beginDrag()
    harness.controller.drag(translation: -250)
    harness.controller.endDrag(velocity: 0)
    try await harness.waitForSettle()
    #expect(harness.settled == [true, false])
  }

  @Test func rapidReversalsNeverDoubleFire() async throws {
    let harness = try Harness()
    defer { harness.close() }
    // Opened, then caught and flung shut before it arrived.
    harness.controller.setPresented(true, animated: true)
    try await Task.sleep(for: .milliseconds(80))
    harness.controller.beginDrag()
    harness.controller.endDrag(velocity: -1200)
    try await harness.waitForSettle()
    #expect(harness.settled.isEmpty)

    // Opened and closed again by taps faster than the settle.
    harness.controller.setPresented(true, animated: true)
    harness.controller.setPresented(false, animated: true)
    try await harness.waitForSettle()
    #expect(harness.settled.isEmpty)

    // Reversed twice, ending open: one arrival.
    harness.controller.setPresented(true, animated: true)
    harness.controller.setPresented(false, animated: true)
    harness.controller.setPresented(true, animated: true)
    try await harness.waitForSettle()
    #expect(harness.settled == [true])
  }

  @Test func reducedMotionSettlesImmediately() async throws {
    let harness = try Harness(reducedMotion: true)
    defer { harness.close() }
    harness.controller.setPresented(true, animated: true)
    #expect(harness.settled == [true])
    harness.controller.beginDrag()
    harness.controller.drag(translation: -40)
    harness.controller.endDrag(velocity: 0)
    #expect(harness.settled == [true])
    harness.controller.beginDrag()
    harness.controller.drag(translation: -300)
    harness.controller.endDrag(velocity: 0)
    #expect(harness.settled == [true, false])
  }

  @Test func catchUpTakingOverAnOpenDrawerIsNotAClose() async throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let stage = CatchUpStage(queue: ["a"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {})
    harness.controller.updateCatchUp(stage, animated: false)
    harness.controller.updateCatchUp(nil, animated: false)
    #expect(harness.settled.isEmpty)
    harness.controller.setPresented(true, animated: false)
    #expect(harness.settled == [true])
  }

  private static func stage(_ queue: [String] = ["a", "b"]) -> CatchUpStage {
    CatchUpStage(queue: queue, undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {})
  }

  @Test func theReturnToTheDrawerTakesTheOpenDrawersPoseFromItsFirstFrame() async throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let controller = harness.controller
    let drawer = controller.children[0].view!
    let content = try #require(harness.scrim?.superview?.subviews.first)
    let scrim = try #require(harness.scrim)
    let card = try #require(scrim.superview)
    controller.updateCatchUp(Self.stage(), animated: false)
    let field = UITextField()
    content.addSubview(field)
    #expect(field.becomeFirstResponder())
    // The stage on screen, so it can leave as a picture.
    try await Task.sleep(for: .milliseconds(100))
    harness.screenChanges = []

    controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    // Mid-flight, before the 0.45 s motion lands: touches at once…
    #expect(!drawer.isHidden && drawer.alpha == 1, "the list takes touches at once; only its picture fades")
    #expect(drawer.isUserInteractionEnabled)
    #expect(!content.isUserInteractionEnabled)
    #expect(scrim.isUserInteractionEnabled)
    #expect(!field.isFirstResponder)
    // …and accessibility once the motion is committed.
    try await Task.sleep(for: .milliseconds(30))
    #expect(card.mask != nil, "still returning")
    #expect(!drawer.accessibilityElementsHidden)
    #expect(controller.view.accessibilityViewIsModal)
    #expect(!content.isUserInteractionEnabled, "the session waits under the drawer")
    #expect(content.accessibilityElementsHidden)
    #expect(scrim.isUserInteractionEnabled && scrim.isAccessibilityElement, "a tap on the card closes the drawer")
    #expect(!field.isFirstResponder, "the keyboard goes as the drawer returns")
    #expect(harness.screenChanges.count == 1 && harness.screenChanges.first == drawer, "VoiceOver moves into the list")
    let chrome = controller.children[1].view!
    let layers = controller.view.subviews
    let stagePicture = try #require(layers.firstIndex(of: chrome).map { layers[$0 + 1] })
    #expect(stagePicture !== controller.children[2].view?.superview, "the stage's picture sits right above the hidden stage")
    #expect(!stagePicture.isUserInteractionEnabled && stagePicture.accessibilityElementsHidden)
    #expect(chrome.isHidden)
    #expect(drawer.layer.animation(forKey: "catch-up-return-fade") != nil)
    field.removeFromSuperview()
  }

  @Test func catchUpOpeningAgainMidReturnNeverArrivesOpen() throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let card = try #require(harness.scrim?.superview)
    harness.controller.updateCatchUp(Self.stage(), animated: false)
    harness.controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    harness.presentations = []
    harness.controller.updateCatchUp(Self.stage(), animated: false)
    #expect(harness.settled.isEmpty, "the drawer never arrived, so Home never reads it as open")
    #expect(harness.presentations == [false])
    #expect(card.mask == nil)
    #expect(card.transform == .identity, "the stack owns the card again")
    #expect(harness.commits == 0)
  }

  @Test func becomingASidebarMidReturnNeverArrivesOpen() throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let card = try #require(harness.scrim?.superview)
    harness.controller.updateCatchUp(Self.stage(), animated: false)
    harness.controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    harness.controller.setSidebar(true, animated: false)
    #expect(harness.settled.isEmpty)
    #expect(card.mask == nil)
    #expect(card.transform.tx == 0)
  }

  @Test func leavingMidCardDragShowsTheCardAndDropsTheRestOfTheDrag() async throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let controller = harness.controller
    let card = try #require(harness.scrim?.superview)
    let cardChildren = card.subviews.count
    controller.updateCatchUp(Self.stage(), animated: false)
    // Drawn once, so the drag surface has a picture to stand in with.
    try await Task.sleep(for: .milliseconds(100))
    let pan = ScriptedPan(target: nil, action: nil)
    pan.state = .began
    controller.handlePan(pan)
    #expect(card.alpha < 0.01, "the drag surface stands in for the card")

    controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    #expect(card.subviews.count == cardChildren + 2, "the card shows again, so its session leaves as a snapshot beside the frame's border")
    pan.state = .changed
    controller.handlePan(pan)
    pan.state = .ended
    controller.handlePan(pan)
    #expect(card.mask != nil, "the old drag neither moved nor settled the drawer")
    #expect(harness.settled.isEmpty)

    // The next drag is the drawer's again.
    let next = ScriptedPan(target: nil, action: nil)
    next.state = .began
    controller.handlePan(next)
    #expect(card.mask == nil, "a new drag takes over from the return")
  }

  @Test func leavingCatchUpReturnsToTheOpenDrawerWithoutAHaptic() throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let stage = CatchUpStage(queue: ["a"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {})
    harness.controller.updateCatchUp(stage, animated: false)
    harness.controller.updateCatchUp(nil, returnsToDrawer: true, animated: false)
    // SwiftUI asks for the open drawer in the same update: already there.
    harness.controller.setPresented(true, animated: true)
    #expect(harness.settled == [true], "arrives open once")
    #expect(harness.commits == 0, "navigation stays quiet")
    let scrim = try #require(harness.scrim)
    #expect(scrim.superview?.transform.tx == 330)
    #expect(scrim.alpha == 1)
    #expect(scrim.isUserInteractionEnabled, "a tap on the card closes the drawer")
  }

  @Test func theAnimatedReturnToTheDrawerReleasesItsMaskAndSnapshots() async throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let card = try #require(harness.scrim?.superview)
    let cardChildren = card.subviews.count
    let layers = harness.controller.view.subviews.count
    let stage = CatchUpStage(queue: ["a", "b"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {})
    harness.controller.updateCatchUp(stage, animated: false)
    harness.controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    #expect(card.mask != nil, "the stack's frame grows as a mask")
    // The return runs about 0.8 s; under a loaded parallel run its completion lands late.
    #expect(await eventually(timeout: .seconds(4), wallClock: true) { harness.settled == [true] })
    #expect(card.mask == nil)
    #expect(card.subviews.count == cardChildren)
    #expect(harness.controller.view.subviews.count == layers)
    #expect(card.transform.tx == 330)
    #expect(card.alpha == 1)
    #expect(harness.settled == [true])
    #expect(harness.commits == 0)
  }

  @Test func aDragDuringTheReturnToTheDrawerTakesOverFromIt() throws {
    let harness = try Harness(isPresented: true)
    defer { harness.close() }
    let card = try #require(harness.scrim?.superview)
    let stage = CatchUpStage(queue: ["a"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {})
    harness.controller.updateCatchUp(stage, animated: false)
    harness.controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    harness.controller.beginDrag()
    #expect(card.mask == nil, "the return lands before the finger takes the card")
    harness.controller.drag(translation: -100)
    #expect(card.transform.tx == 230)
  }

  @Test func scrimFollowsTheDragAndHidesTheCardFromAccessibility() throws {
    let harness = try Harness()
    defer { harness.close() }
    let scrim = try #require(harness.scrim)
    let content = try #require(harness.controller.children.first { $0 is UIHostingController<Color> && $0.view.superview === scrim.superview }?.view)
    #expect(scrim.alpha == 0)
    #expect(!scrim.isUserInteractionEnabled)
    #expect(!content.accessibilityElementsHidden)

    harness.controller.beginDrag()
    harness.controller.drag(translation: 165)
    #expect(abs(scrim.alpha - 0.5) < 0.001)
    harness.controller.drag(translation: 330)
    #expect(scrim.alpha == 1)
    #expect(scrim.isUserInteractionEnabled, "A tap on the open card closes the drawer")
    #expect(scrim.isAccessibilityElement)
    #expect(content.accessibilityElementsHidden)
    harness.controller.drag(translation: 0)
    #expect(scrim.alpha == 0)
    #expect(!content.accessibilityElementsHidden)
  }

  @Test func scrimMutesTheCardInBothAppearances() {
    func resolved(_ style: UIUserInterfaceStyle, _ contrast: UIAccessibilityContrast = .normal) -> (white: CGFloat, alpha: CGFloat) {
      let traits = UITraitCollection { $0.userInterfaceStyle = style; $0.accessibilityContrast = contrast }
      var white: CGFloat = 0, alpha: CGFloat = 0
      DrawerScrim.color.resolvedColor(with: traits).getWhite(&white, alpha: &alpha)
      return (white, alpha)
    }
    // Over a white card the background darkens; over a black card it lifts,
    // so it always separates from the drawer, and white text always recedes.
    let light = resolved(.light), dark = resolved(.dark)
    #expect(1 - light.alpha + light.white * light.alpha < 0.75)
    #expect(dark.white * dark.alpha > 0.1)
    #expect(1 - dark.alpha + dark.white * dark.alpha < 0.6)
    #expect(resolved(.light, .high).alpha > light.alpha)
    #expect(resolved(.dark, .high).alpha > dark.alpha)
  }
}

private struct ComposerProbe: UIViewRepresentable {
  let view: UIView
  func makeUIView(context: Context) -> UIView { view }
  func updateUIView(_ uiView: UIView, context: Context) {}
}

@MainActor
struct ComposerSendTransitionTests {
  @Test func interruptedSendRestoresTheBubbleAndRemovesBothSnapshots() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    let input = UITextView(frame: CGRect(x: 20, y: 500, width: 300, height: 60))
    input.text = "Keep the text continuous"
    controller.view.addSubview(input)
    let cell = UICollectionViewCell(frame: CGRect(x: 20, y: 100, width: 300, height: 60))
    let marker = SendLandingMarker(frame: cell.bounds)
    marker.itemID = "message"
    cell.contentView.addSubview(marker)
    controller.view.addSubview(cell)
    controller.view.layoutIfNeeded()
    _ = try #require(controller.view.snapshotView(afterScreenUpdates: true))
    let initialLayers = window.subviews.count
    let transition = ComposerSendTransition()
    transition.input = input
    transition.prepare(reduceMotion: false)
    #expect(transition.isPrepared)
    #expect(transition.beginLanding(in: cell, itemID: "message"))
    #expect(cell.contentView.alpha == 0)
    // The list steps the flight toward wherever the bubble is this frame.
    transition.stepLanding(itemID: "message", in: cell, progress: 0.5)
    cell.frame.origin.y += 40
    transition.stepLanding(itemID: "message", in: cell, progress: 0.9)
    #expect(window.subviews.count == initialLayers + 2)
    // Interrupted mid-flight: the bubble shows again and both snapshots go.
    transition.finishLanding(itemID: "message")
    #expect(cell.contentView.alpha == 1)
    #expect(!transition.isPrepared)
    #expect(window.subviews.count == initialLayers)
    transition.prepare(reduceMotion: true)
    #expect(!transition.isPrepared)
    #expect(window.subviews.count == initialLayers)
  }

  @Test func liftedWordsAttachmentsAndLabelMoveAsOne() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    let input = UITextView(frame: CGRect(x: 20, y: 400, width: 300, height: 60))
    input.text = "Hold me level"
    controller.view.addSubview(input)
    // A time stamp above it starts the bubble below the words.
    let cell = UICollectionViewCell(frame: CGRect(x: 20, y: 480, width: 300, height: 60))
    let marker = SendLandingMarker(frame: cell.bounds)
    marker.itemID = "message"
    cell.contentView.addSubview(marker)
    controller.view.addSubview(cell)
    controller.view.layoutIfNeeded()
    _ = try #require(controller.view.snapshotView(afterScreenUpdates: true))
    let transition = ComposerSendTransition()
    transition.input = input
    transition.prepare(reduceMotion: false)
    #expect(transition.beginLanding(in: cell, itemID: "message"))
    let gap = try #require(transition.bubbleGap(itemID: "message", in: cell))
    #expect(gap > 0)
    let flight = try #require(transition.flights["message"])
    let left = flight.source.frame.minY
    // Lifted by the whole gap, the words aim exactly where they left.
    transition.stepLanding(itemID: "message", in: cell, progress: 0.6, lift: gap)
    #expect(abs(flight.source.frame.minY - left) < 0.01)
    let unlifted = flight.landing.frame.minY
    transition.stepLanding(itemID: "message", in: cell, progress: 0.6, lift: 0)
    let drop = flight.landing.frame.minY - unlifted
    #expect(drop > 1)
    // Whatever rides above the bubble moves with it, by the same amount.
    var rider = flight
    rider.attachmentsOffset = CGPoint(x: 0, y: -80)
    rider.chromeOffset = CGPoint(x: 0, y: -100)
    let lift: CGFloat = 24
    let attachments = ComposerSendTransition.attachmentsOrigin(rider).y - ComposerSendTransition.attachmentsOrigin(rider, lift: lift).y
    let chrome = ComposerSendTransition.chromeOrigin(rider, progress: 0.6).y - ComposerSendTransition.chromeOrigin(rider, progress: 0.6, lift: lift).y
    #expect(abs(attachments - lift) < 0.01)
    #expect(abs(chrome - lift) < 0.01)
    transition.finishLanding(itemID: "message")
  }

  /// The words' height above where they left, per 60 Hz frame, as a bubble
  /// that starts `start` points below them is carried `travel` points up.
  private static func wordsPath(start: CGFloat, travel: CGFloat, lift: (inout SendLift, CGFloat, Double) -> CGFloat) -> [CGFloat] {
    var state = SendLift()
    return (0...45).map { frame in
      let t = Double(frame) / 60
      let carried = travel * CGFloat(1 - (1 + 12 * t) * exp(-12 * t))
      let gap = start - carried
      let progress = CGFloat(1 - (1 + 14 * t) * exp(-14 * t))
      return (gap - lift(&state, gap, t)) * progress
    }
  }

  private static func largestSpeedChange(_ path: [CGFloat]) -> CGFloat {
    let steps = zip(path, path.dropFirst()).map { $1 - $0 }
    return zip(steps, steps.dropFirst()).map { abs($1 - $0) }.max() ?? 0
  }

  @Test func sendLiftCarriesTheWordsSpeedAcrossTheCrossing() {
    let smooth = Self.wordsPath(start: 33, travel: 200) { state, gap, t in
      state.step(gap: gap, elapsed: t, interrupted: false, hold: 0.3, softness: 16)
    }
    // Unheld, the spring and the list alone change speed this much a frame
    // (and dip). A hard `max(0, gap)` adds a corner: still to the bubble's
    // speed in a frame. The lift adds nothing.
    let unheld = Self.largestSpeedChange(Self.wordsPath(start: 33, travel: 200) { _, _, _ in 0 })
    let hard = Self.wordsPath(start: 33, travel: 200) { _, gap, _ in max(0, gap) }
    #expect(Self.largestSpeedChange(hard) > unheld + 1)
    #expect(Self.largestSpeedChange(smooth) < unheld + 0.3)
    // Never below where they left, and landed on the bubble.
    #expect(smooth.allSatisfy { $0 <= 0.01 })
    #expect(abs(smooth.last! - (33 - 200)) < 2)
  }

  @Test func sendLiftArmsOnlyForABubbleBelowAndNeverUnderReduceMotion() {
    var above = SendLift()
    let lift1 = above.step(gap: -4, elapsed: 0, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift1 == 0)
    #expect(above.phase == .off)
    let lift2 = above.step(gap: 40, elapsed: 0.02, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift2 == 0)
    var reduced = SendLift(enabled: false)
    let lift3 = reduced.step(gap: 40, elapsed: 0, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift3 == 0)
    var below = SendLift()
    let lift4 = below.step(gap: 40, elapsed: 0, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift4 >= 40)
    #expect(below.isLifting)
  }

  @Test func sendLiftLetsGoSmoothlyWhenTheBubbleMovesBackDown() {
    // The keyboard goes down mid-flight: the bubble rises a little, then
    // falls away. The words stop holding at once and never hold again.
    var state = SendLift()
    var lifts: [CGFloat] = []
    for frame in 0...30 {
      let t = Double(frame) / 60
      let gap: CGFloat = frame < 6 ? 30 - CGFloat(frame) * 2 : 20 + CGFloat(frame - 6) * 12
      lifts.append(state.step(gap: gap, elapsed: t, interrupted: false, hold: 0.3, softness: 16))
    }
    #expect(zip(lifts, lifts.dropFirst()).allSatisfy { $1 <= $0 + 0.01 }, "The hold never re-engages")
    #expect(lifts.last == 0)
    #expect(state.phase == .off)
    // Let go smoothly: no step bigger than a few points.
    #expect(zip(lifts, lifts.dropFirst()).map { abs($1 - $0) }.max()! < 6)
    // A drag or a keyboard move lets go the same way.
    var dragged = SendLift()
    let held = dragged.step(gap: 30, elapsed: 0, interrupted: false, hold: 0.3, softness: 16)
    let first = dragged.step(gap: 30, elapsed: 1.0 / 60, interrupted: true, hold: 0.3, softness: 16)
    #expect(abs(first - held) < 0.5)
    let lift5 = dragged.step(gap: 30, elapsed: 0.2, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift5 == 0)
  }

  @Test func sendLiftLetsGoAfterItsTime() {
    var state = SendLift()
    for frame in 0...17 { _ = state.step(gap: 30, elapsed: Double(frame) / 60, interrupted: false, hold: 0.3, softness: 16) }
    #expect(state.isLifting)
    // Its time is up at 0.3 s; it lets go over half as long again.
    let lift6 = state.step(gap: 30, elapsed: 0.3, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift6 > 30)
    let midway = state.step(gap: 30, elapsed: 0.375, interrupted: false, hold: 0.3, softness: 16)
    #expect(midway > 10 && midway < 25)
    let lift7 = state.step(gap: 30, elapsed: 0.45, interrupted: false, hold: 0.3, softness: 16)
    #expect(lift7 == 0)
  }

  @Test func sendFlightEndsOnTimeWhenNothingIsLifted() throws {
    typealias Flight = TranscriptListViewController.SendFlight
    // Under Reduce Motion, or with the bubble above the words, the flight
    // lands when its spring does.
    for lift in [SendLift(enabled: false), SendLift()] {
      var flight = Flight(item: .message("m"), itemID: "m", capturedOmega: 14, lift: lift)
      let first = flight.step(timestamp: 100, targetTimestamp: 100, gap: -10)
      let step = try #require(first)
      #expect(step.lift == 0)
      let flying = flight.step(timestamp: 100.3, targetTimestamp: 100.3, gap: -10)
      #expect(flying != nil)
      let landed = flight.step(timestamp: 100.6, targetTimestamp: 100.6, gap: -10)
      #expect(landed == nil)
    }
  }
}
