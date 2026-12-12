import ComposableArchitecture
import UIKit
import UIKit.UIGestureRecognizerSubclass

class DirectionalPanGestureRecognizer: UIPanGestureRecognizer {
  enum TouchOrigin: Equatable {
    case drawerRow
    case drawerList
    case drawerChrome
    case exposedCard
    case content(horizontalScrollerOwnsRightwardDrag: Bool)
  }

  enum Decision: Equatable {
    case begin
    /// Slide the open drawer's rows to show their times.
    case reveal
    case fail
    case wait
  }

  private var initialLocation: CGPoint?
  private var touchDownTime: TimeInterval?
  private var hasChosenHorizontal = false
  /// This drag reveals the drawer rows' times rather than moving the card.
  var isRevealingTimes: Bool { revealsTimes }
  private var revealsTimes = false
  private var touchOrigin: TouchOrigin = .content(horizontalScrollerOwnsRightwardDrag: false)
  /// The touch began on a page pushed in the drawer's own navigation stack
  /// (the Inbox Sidebar's Archived page), whose back swipe has rightward drags.
  private var touchOnDrawerPage = false
  private var cardSwipeOrigin = CardSwipeOrigin.outsideCard
  weak var drawerView: UIView?
  weak var exposedCardView: UIView?
  weak var dragCardView: UIView?
  var isDrawerPresented: () -> Bool = { false }
  /// Catch-up turns the drawer pan into a two-way card swipe.
  var isCardSwipe: () -> Bool = { false }
  /// A subagent is pushed over the session: the back pan has the drag, and
  /// only the root session's drag opens the drawer.
  var isContentPushed: () -> Bool = { false }
  /// The open drawer's rows have swipe actions (Inbox Sidebar), so a
  /// sideways drag on a row is the row's rather than the drawer's.
  @Dependency(\.experimentalFeatures) private var experimentalFeatures
  /// The touch began at the leading edge, so it opens the drawer whatever
  /// it began on (`BackSwipeRules`).
  private var startedAtEdge = false
  var onTouchDown: () -> Void = {}
  /// The finger's horizontal travel since it touched down, so the card
  /// keeps the distance the pan's own start threshold would swallow.
  var fingerTranslation: CGFloat {
    guard let initialLocation, let view else { return translation(in: view).x }
    return location(in: view).x - initialLocation.x
  }

  struct CardSwipeOrigin: Equatable {
    var onCard: Bool
    var scrollerOwnsRightwardDrag = false
    var scrollerOwnsLeftwardDrag = false
    static let outsideCard = CardSwipeOrigin(onCard: false)
  }

  /// A card swipes either way, except while a horizontal code, table, or
  /// attachment scroller under the finger can still move that way.
  static func cardSwipeDecision(origin: CardSwipeOrigin, dx: CGFloat, dy: CGFloat) -> Decision {
    guard dx * dx + dy * dy >= 64 else { return .wait }
    guard origin.onCard, abs(dx) > abs(dy) else { return .fail }
    let scrollerOwnsDrag = dx > 0 ? origin.scrollerOwnsRightwardDrag : origin.scrollerOwnsLeftwardDrag
    return scrollerOwnsDrag ? .fail : .begin
  }

  static func decision(
    origin: TouchOrigin,
    presented: Bool,
    rowsOwnSwipes: Bool = false,
    onDrawerPage: Bool = false,
    dx: CGFloat,
    dy: CGFloat
  ) -> Decision {
    guard dx * dx + dy * dy >= 64 else { return .wait }
    guard abs(dx) > abs(dy) else { return .fail }
    if presented, rowsOwnSwipes, origin == .drawerRow { return .fail }
    // A pushed page's rows own their swipes (the Archived page's Unarchive
    // and Delete) whichever list the drawer shows, and the page its back swipe.
    if presented, onDrawerPage, dx > 0 || origin == .drawerRow { return .fail }
    guard dx > 0 else { return presented ? .begin : .fail }
    if presented, origin == .drawerRow || origin == .drawerList { return .reveal }
    if !presented, origin == .content(horizontalScrollerOwnsRightwardDrag: true) { return .fail }
    return .begin
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    // Under a pushed subagent the drawer pan cannot own a drag: even if left
    // wedged mid-gesture (p547), the next touch must end it before the
    // second-finger guard below keeps it alive.
    if !isDrawerPresented(), !isCardSwipe(), isContentPushed() {
      state = .failed
      return
    }
    // A second finger landing mid-drag (the other hand, a thumb's base)
    // isn't a new drag: the one under way keeps its start and its kind, so
    // a time reveal never turns into moving the card.
    if state == .began || state == .changed {
      super.touchesBegan(touches, with: event)
      return
    }
    // Controls that own a sideways drag (the + menu, the held mic) keep it;
    // on the exposed card of an open drawer, every drag closes it.
    if !isDrawerPresented(), let touch = touches.first, let view, let card = exposedCardView,
       view.hitTest(touch.location(in: view), with: event)?.isDescendant(of: card) == true,
       DrawerPanExclusionSpace.contains(touch, in: card) {
      state = .failed
      return
    }
    // A text selection's handle drags the handle, even at the edge.
    if !isDrawerPresented(), let touch = touches.first, BackSwipeRules.selectionHandleClaims(touch) {
      state = .failed
      return
    }
    startedAtEdge = !isDrawerPresented() && !isCardSwipe() && touches.first.map(BackSwipeRules.startsAtLeadingEdge) == true
    initialLocation = touches.first?.location(in: view)
    touchDownTime = touches.first?.timestamp
    hasChosenHorizontal = false
    revealsTimes = false
    if !isCardSwipe() { onTouchDown() }
    touchOrigin = .content(horizontalScrollerOwnsRightwardDrag: false)
    if let touch = touches.first, let view {
      let hitView = view.hitTest(touch.location(in: view), with: event)
      var candidate = hitView
      var isDrawerList = false
      var isDrawerRow = false
      var horizontalScrollerOwnsRightwardDrag = false
      var horizontalScrollerOwnsLeftwardDrag = false
      var isPushedPage = false
      while let current = candidate {
        if current is UICollectionView { isDrawerList = true }
        if let navigation = current.next as? UINavigationController, navigation.viewControllers.count > 1 { isPushedPage = true }
        if current is UICollectionViewCell { isDrawerRow = true }
        if let scroller = current as? UIScrollView,
           scroller.contentSize.width > scroller.bounds.width + 1 {
          if scroller.contentOffset.x > -scroller.adjustedContentInset.left + 0.5 {
            horizontalScrollerOwnsRightwardDrag = true
          }
          let maximumOffset = scroller.contentSize.width - scroller.bounds.width + scroller.adjustedContentInset.right
          if scroller.contentOffset.x < maximumOffset - 0.5 {
            horizontalScrollerOwnsLeftwardDrag = true
          }
        }
        candidate = current.superview
      }
      let location = touch.location(in: view)
      let hitDrawer = drawerView.map { hitView?.isDescendant(of: $0) == true } ?? false
      let hitDragCard = isCardSwipe() && dragCardView.map { !$0.isHidden && $0.frame.contains(location) } == true
      let hitExposedCard = hitDragCard || (exposedCardView.map { card in
        hitView?.isDescendant(of: card) == true
          || (isCardSwipe() && !card.isHidden && card.frame.contains(location))
      } ?? false)
      cardSwipeOrigin = CardSwipeOrigin(
        onCard: hitExposedCard,
        scrollerOwnsRightwardDrag: horizontalScrollerOwnsRightwardDrag,
        scrollerOwnsLeftwardDrag: horizontalScrollerOwnsLeftwardDrag
      )
      if isDrawerPresented() {
        touchOnDrawerPage = isPushedPage && hitDrawer
        if isDrawerRow, hitDrawer {
          touchOrigin = .drawerRow
        } else if isDrawerList, hitDrawer {
          touchOrigin = .drawerList
        } else if hitExposedCard {
          touchOrigin = .exposedCard
        } else {
          touchOrigin = .drawerChrome
        }
      } else {
        // At the edge the drag is the drawer's; elsewhere a scroller or a
        // control that tracks a drag keeps it.
        let claimed = horizontalScrollerOwnsRightwardDrag || BackSwipeRules.controlClaims(hitView)
        touchOrigin = .content(horizontalScrollerOwnsRightwardDrag: claimed && !startedAtEdge)
      }
    }
    super.touchesBegan(touches, with: event)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    if !hasChosenHorizontal,
       let initialLocation,
       let location = touches.first?.location(in: view) {
      let delta = CGPoint(x: location.x - initialLocation.x, y: location.y - initialLocation.y)
      let decision = isCardSwipe()
        ? Self.cardSwipeDecision(origin: cardSwipeOrigin, dx: delta.x, dy: delta.y)
        : Self.decision(
          origin: touchOrigin, presented: isDrawerPresented(), rowsOwnSwipes: experimentalFeatures(.inboxSidebar),
          onDrawerPage: touchOnDrawerPage, dx: delta.x, dy: delta.y
        )
      switch decision {
      case .wait:
        super.touchesMoved(touches, with: event)
        return
      case .fail:
        state = .failed
        return
      case .begin, .reveal:
        if !startedAtEdge, let touch = touches.first,
           Self.yieldsToHold(
             heldFor: touch.timestamp - (touchDownTime ?? touch.timestamp),
             holdBegan: hasBegunHold(touch),
             isCardSwipe: isCardSwipe()
           ) {
          state = .failed
          return
        }
        hasChosenHorizontal = true
        revealsTimes = decision == .reveal
        cancelsTouchesInView = true
        isolate(touches)
      }
    }
    super.touchesMoved(touches, with: event)
  }

  /// A touch that rested before moving (a text selection, the floating
  /// cursor, a pin's lift, a context menu) keeps doing what the hold began:
  /// the drawer never takes it over and cancels it (`BackSwipeRules`). In
  /// Catch Up, holding before dragging still drags the card.
  nonisolated static func yieldsToHold(heldFor: TimeInterval, holdBegan: Bool, isCardSwipe: Bool = false) -> Bool {
    !isCardSwipe && BackSwipeRules.yieldsToHold(heldFor: heldFor, holdBegan: holdBegan)
  }

  private func hasBegunHold(_ touch: UITouch) -> Bool {
    BackSwipeRules.hasBegunHold(touch, except: self)
  }

  private func isolate(_ touches: Set<UITouch>) {
    BackSwipeRules.isolate(touches, except: self)
  }

  override func reset() {
    initialLocation = nil
    touchDownTime = nil
    startedAtEdge = false
    hasChosenHorizontal = false
    revealsTimes = false
    touchOrigin = .content(horizontalScrollerOwnsRightwardDrag: false)
    touchOnDrawerPage = false
    cardSwipeOrigin = .outsideCard
    cancelsTouchesInView = false
    super.reset()
  }
}
