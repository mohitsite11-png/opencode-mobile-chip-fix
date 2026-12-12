import QuartzCore
import UIKit

/// The gestures that start and end a reply selection, with their own
/// delegate so they never take the controller's other delegate roles.
final class TranscriptSelectionGestures: NSObject, UIGestureRecognizerDelegate {
  let hold = UILongPressGestureRecognizer()
  let doubleTap = UITapGestureRecognizer()
  /// A tap elsewhere in the list lets the selection go.
  let tap = UITapGestureRecognizer()
  var shouldBegin: (UIGestureRecognizer) -> Bool = { _ in false }
  var shouldReceive: (UIGestureRecognizer, UITouch) -> Bool = { _, _ in false }

  override init() {
    super.init()
    hold.minimumPressDuration = 0.4
    doubleTap.numberOfTapsRequired = 2
    for recognizer in [hold, doubleTap, tap] as [UIGestureRecognizer] {
      recognizer.delegate = self
      recognizer.delaysTouchesEnded = false
    }
    doubleTap.cancelsTouchesInView = false
    tap.cancelsTouchesInView = false
    tap.isEnabled = false
  }

  func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
    shouldBegin(recognizer)
  }

  func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    shouldReceive(recognizer, touch)
  }

  func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    // Taps only watch; a hold owns its touch once it selects.
    recognizer !== hold
  }
}

extension TranscriptListViewController {
  func installReplySelection() {
    guard let listView = collectionView as? TranscriptCollectionView else { return }
    let selection = replySelection
    selection.registry = listView.selectionRegistry
    selection.listView = listView
    listView.addSubview(selection.belowText)
    listView.addSubview(selection)
    listView.selectionOverlay = selection
    listView.selectionOwnsHold = { [weak self] in self?.holdSelects(at: $0) ?? false }
    selection.onCopy = { [weak self] in self?.send(.copyTextTapped($0)) }
    selection.onQuote = { [weak self] in self?.send(.quoteTextTapped($0)) }
    selection.onDragMoved = { [weak self] in self?.selectionDragMoved(windowPoint: $0) }
    selection.onDragEnded = { [weak self] in self?.selectionDragEnded() }
    selection.onActiveChanged = { [weak self] in self?.replySelectionActiveChanged($0) }

    let gestures = selectionGestures
    gestures.hold.addTarget(self, action: #selector(selectionHeld(_:)))
    gestures.doubleTap.addTarget(self, action: #selector(selectionDoubleTapped(_:)))
    gestures.tap.addTarget(self, action: #selector(selectionTappedAway(_:)))
    gestures.shouldReceive = { [weak self] recognizer, touch in
      self?.selectionGestureReceives(recognizer, touch) ?? false
    }
    gestures.shouldBegin = { [weak self] recognizer in
      self?.selectionGestureBegins(recognizer) ?? false
    }
    collectionView.addGestureRecognizer(gestures.hold)
    collectionView.addGestureRecognizer(gestures.doubleTap)
    collectionView.addGestureRecognizer(gestures.tap)
  }

  /// What leaf presentation depends on, as the rows were given it.
  private var selectionContext: TranscriptSelectionContext {
    let props = rowPropsByStableID
    let stableIDs = entryStableIDs
    return TranscriptSelectionContext(
      sessionTargets: configuration.sessionLinks,
      linkStyle: layoutTuning.linkStyle,
      isGrowing: { props[stableIDs[$0] ?? $0]?.isGrowing ?? false }
    )
  }

  /// The reply document for the turn holding `itemID`, rebuilt from the
  /// current entries.
  private func replyDocument(containing itemID: String) -> TranscriptSelectionDocument? {
    let rows = TranscriptSelectionDocument.replyRows(containing: itemID, in: configuration.entries)
    guard !rows.isEmpty else { return nil }
    return TranscriptSelectionDocument.make(rows: rows, context: selectionContext)
  }

  /// Rows changed: the selected reply's document follows (it grows while
  /// streaming), keeping the selection where its leaves still are.
  func refreshReplySelection() {
    guard replySelection.hasSelection else { return }
    let ids = Set(configuration.entries.flatMap(\.itemIDs))
    guard let itemID = replySelection.itemIDs.first(where: ids.contains), let document = replyDocument(containing: itemID) else {
      replySelection.clearSelection()
      syncSelectionArming()
      return
    }
    replySelection.setDocument(document)
    syncSelectionArming()
  }

  /// A finger landed on reply text: its turn's leaves mount their anchors
  /// now, on the next frame, long before a hold (0.4 s) or a second tap
  /// asks where its words are.
  func armReplySelection(containing itemID: String) {
    touchedSelectionTurn = Set(TranscriptSelectionDocument.replyRows(containing: itemID, in: configuration.entries).map(\.itemID))
    syncSelectionArming()
    // A touch that selects nothing (a tap, a hold on code) lets go once
    // any hold or double tap is long decided; a scroll lets go at rest.
    selectionDisarmTask?.cancel()
    selectionDisarmTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled, let self, !isUserScrolling else { return }
      disarmTouchedSelection()
    }
  }

  /// Only the touched turn and the selected one report their layout.
  func syncSelectionArming() {
    var items = touchedSelectionTurn
    if replySelection.hasSelection { items.formUnion(replySelection.itemIDs) }
    selectionArming.arm(items)
  }

  /// The touch became a scroll, or the session changed: with nothing
  /// selected, no leaf reports.
  func disarmTouchedSelection() {
    selectionDisarmTask?.cancel()
    selectionDisarmTask = nil
    guard !touchedSelectionTurn.isEmpty else { return }
    touchedSelectionTurn = []
    syncSelectionArming()
  }

  /// Lets the selection go. Unless the reader let it go (a tap away), the
  /// reader isn't returned to the end: a send, a session change or the list
  /// leaving places them itself.
  func clearReplySelection(byReader: Bool = false) {
    if !byReader { selectionHoldsFollowing = false }
    stopSelectionAutoscroll()
    replySelection.clearSelection()
  }

  /// A reader at the end doesn't follow while text is selected, so arriving
  /// text never moves the selection from under its menu: they browse, and
  /// follow again once it lets go (`selectionHoldsFollowing`).
  func holdFollowingForSelection() {
    guard replySelection.hasSelection, behavior.mode == .following else { return }
    selectionHoldsFollowing = true
    handleBehavior(.userLeftBottom)
  }

  // MARK: Gestures

  private func selectionGestureReceives(_ recognizer: UIGestureRecognizer, _ touch: UITouch) -> Bool {
    guard let view = touch.view, view !== replySelection, view.isDescendant(of: collectionView) else { return false }
    // A touch that catches the moving list only stops it: it neither selects
    // nor lets a selection go.
    if isListCoasting { return false }
    if recognizer === selectionGestures.tap { return replySelection.hasSelection }
    // Links, controls and text views (a user bubble's selection) keep their own holds and taps.
    var cursor: UIView? = view
    while let current = cursor, current !== collectionView {
      if current is LinkMenuView || current is UIControl || current is UITextView { return false }
      cursor = current.superview
    }
    if let indexPath = collectionView.indexPathForItem(at: touch.location(in: collectionView)),
       case let .message(stableID)? = dataSource.itemIdentifier(for: indexPath),
       case let .entry(.single(.assistantMarkdown(itemID, _, _)), _, _)? = messageRowsByStableID[stableID],
       !touchedSelectionTurn.contains(itemID) {
      armReplySelection(containing: itemID)
    }
    return true
  }

  /// The list moves on its own (a fling's coast, a jump, a reveal's slide):
  /// a touch now catches it rather than acting on the text.
  var isListCoasting: Bool {
    collectionView.isDecelerating || isJumpGliding || borrowedDrag.isActive || revealGlide != nil
  }

  private func selectionGestureBegins(_ recognizer: UIGestureRecognizer) -> Bool {
    guard recognizer !== selectionGestures.tap else { return replySelection.hasSelection }
    let point = recognizer.location(in: collectionView)
    return recognizer === selectionGestures.hold ? holdSelects(at: point) : selects(at: point, holding: false)
  }

  /// Whether a hold at `point` (in the list) selects: the drag sources under
  /// it ask first (`TranscriptCollectionView.selectionOwnsHold`), so text is
  /// never lifted from under a hold that selects it.
  func holdSelects(at point: CGPoint) -> Bool {
    selects(at: point, holding: true)
  }

  private func selects(at point: CGPoint, holding: Bool) -> Bool {
    if isListCoasting { return false }
    // Under the header, touches are the header's.
    if let listView = collectionView as? TranscriptCollectionView, point.y - collectionView.bounds.minY < listView.coveredTop() { return false }
    guard let hit = replySelectionHit(at: point) else { return false }
    // A hold on a link opens its menu, and a hold on selected code or a
    // formula lifts the block to drag (`TranscriptDragSource`).
    if holding, hit.liftsWhenSelected, let range = replySelection.selectedRange,
       range.length > 0, hit.offset >= range.location, hit.offset <= NSMaxRange(range) {
      return false
    }
    return !hit.isLink
  }

  /// The reply text under `point` (in the list): loads its reply into the
  /// selection's document, letting go of a selection in another reply.
  private func replySelectionHit(at point: CGPoint) -> TranscriptReplySelectionView.Hit? {
    guard let indexPath = collectionView.indexPathForItem(at: point),
          case let .message(stableID)? = dataSource.itemIdentifier(for: indexPath),
          case let .entry(.single(.assistantMarkdown(itemID, _, _)), _, _)? = messageRowsByStableID[stableID]
    else { return nil }
    if !replySelection.itemIDs.contains(itemID) || !replySelection.hasSelection {
      replySelection.clearSelection()
      replySelection.setDocument(replyDocument(containing: itemID))
    }
    guard let hit = replySelection.hit(at: collectionView.convert(point, to: replySelection)),
          hit.distance <= TranscriptReplySelectionView.Hit.reach else { return nil }
    return hit
  }

  @objc private func selectionHeld(_ recognizer: UILongPressGestureRecognizer) {
    guard let window = collectionView.window else { return }
    switch recognizer.state {
    case .began:
      if replySelection.beginSweep(at: recognizer.location(in: replySelection), windowPoint: recognizer.location(in: window)) {
        selectionDragMoved(windowPoint: recognizer.location(in: window))
      }
    case .changed:
      replySelection.moveDrag(to: recognizer.location(in: window))
    case .ended, .cancelled, .failed:
      replySelection.endDrag()
    default:
      break
    }
  }

  @objc private func selectionDoubleTapped(_ recognizer: UITapGestureRecognizer) {
    guard replySelection.selectWord(at: recognizer.location(in: replySelection)) != nil else { return }
    replySelection.presentMenu()
  }

  @objc private func selectionTappedAway(_ recognizer: UITapGestureRecognizer) {
    guard !replySelection.isDragging, replySelection.nearestHandle(to: recognizer.location(in: replySelection)) == nil else { return }
    clearReplySelection(byReader: true)
  }

  private func replySelectionActiveChanged(_ active: Bool) {
    selectionGestures.tap.isEnabled = active
    if let listView = collectionView as? TranscriptCollectionView {
      listView.selectionRegistry.onChange = active ? { [weak self] in self?.replySelection.setNeedsSelectionUpdate() } : nil
    }
    lastSelectionContentHeight = nil
    // The touched turn stays armed (a hold in another reply lets this
    // selection go just before it selects); a scroll disarms it.
    syncSelectionArming()
    layoutReplySelection()
    if active {
      holdFollowingForSelection()
    } else {
      stopSelectionAutoscroll()
      resumeIdleRepaint()
      if selectionHoldsFollowing {
        selectionHoldsFollowing = false
        jumpToLatest(.jumpToLatestTapped, fromBrowsing: true)
      }
    }
  }

  /// Keeps the selection over the list's whole content (it scrolls with the
  /// text), redrawing it when the rows moved.
  func layoutReplySelection() {
    guard replySelection.hasSelection else { return }
    let size = CGSize(width: collectionView.bounds.width, height: max(collectionView.contentSize.height, collectionView.bounds.maxY))
    if replySelection.frame.size != size || replySelection.frame.origin != .zero {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      replySelection.frame = CGRect(origin: .zero, size: size)
      replySelection.belowText.frame = replySelection.frame
      CATransaction.commit()
    }
    orderReplySelection()
    if lastSelectionContentHeight != collectionView.contentSize.height {
      lastSelectionContentHeight = collectionView.contentSize.height
      replySelection.setNeedsSelectionUpdate()
    }
  }

  /// The highlight just under the rows and the handles just over them, both
  /// beneath what UIKit draws over the rows (the header's scroll-edge blur,
  /// the scroll indicators), as a text view's selection sits under a bar.
  private func orderReplySelection() {
    let subviews = collectionView.subviews
    let rows = subviews.indices.filter { subviews[$0] is UICollectionViewCell }
    guard let first = rows.first else { return }
    let below = replySelection.belowText, above = replySelection
    if let index = subviews.firstIndex(of: below), index > first {
      collectionView.insertSubview(below, belowSubview: subviews[first])
    }
    let current = collectionView.subviews
    if let index = current.firstIndex(of: above), let lastRow = current.lastIndex(where: { $0 is UICollectionViewCell }),
       index != lastRow + 1 {
      collectionView.insertSubview(above, aboveSubview: current[lastRow])
    }
  }

  // MARK: Autoscroll

  private func selectionDragMoved(windowPoint: CGPoint) {
    guard let window = collectionView.window else { return }
    let inList = collectionView.convert(windowPoint, from: window)
    let autoscroller = selectionAutoscroller
    autoscroller.finger = CGPoint(x: inList.x - collectionView.bounds.minX, y: inList.y - collectionView.bounds.minY)
    if !autoscroller.hasScrolled {
      // The finger holds the list now, as under its own pan: nothing follows
      // the end beneath it until it lets go.
      autoscroller.hasScrolled = true
      beginSelectionScroll()
    }
    guard autoscroller.link == nil else { return }
    autoscroller.lastTick = motionClock.now()
    autoscroller.link = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    ) { [weak self] link in
      guard let self else { link.invalidate(); return }
      self.selectionAutoscrollTick()
    }
  }

  private func beginSelectionScroll() {
    cancelBorrowedDrag()
    stopBottomSpring()
    stopReveal()
    isHandlingExplicitJump = false
    isUserGestureActive = true
    prependLayoutAnchor = nil
    contentArrivedDuringDrag = false
    keyboardMove?.follows = false
    handleBehavior(.dragBegan(viewport))
  }

  private func selectionAutoscrollTick() {
    let autoscroller = selectionAutoscroller
    let now = motionClock.now()
    let dt = CGFloat(min(max(now - autoscroller.lastTick, 0), 1.0 / 30))
    autoscroller.lastTick = now
    guard let finger = autoscroller.finger, replySelection.isDragging else { return }
    let top = collectionView.adjustedContentInset.top
    let bottom = collectionView.bounds.height - collectionView.adjustedContentInset.bottom
    let velocity = TranscriptSelectionAutoscroller.velocity(y: finger.y, top: top, bottom: bottom)
    guard velocity != 0 else { return }
    let current = collectionView.contentOffset.y
    let next = TranscriptSelectionAutoscroller.step(offset: current, velocity: velocity, dt: dt, bounds: selectionScrollBounds(current: current))
    guard abs(next - current) > 0.01 else { return }
    selectionHoldsFollowing = false
    collectionView.contentOffset.y = next
    collectionView.layoutIfNeeded()
    replySelection.updateDrag()
  }

  /// Where autoscroll may take the list: the selected reply in view, with a
  /// little room past its ends, never past the list's own ends.
  private func selectionScrollBounds(current: CGFloat) -> ClosedRange<CGFloat> {
    let list = contentOffsetBounds
    var lower = CGFloat.infinity, upper = -CGFloat.infinity
    for itemID in replySelection.itemIDs {
      guard let indexPath = dataSource.indexPath(for: .message(entryStableIDs[itemID] ?? itemID)),
            let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
      lower = min(lower, frame.minY)
      upper = max(upper, frame.maxY)
    }
    guard lower < upper else { return list }
    let room: CGFloat = 24
    let visibleHeight = collectionView.bounds.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom
    let minimum = min(current, max(list.lowerBound, lower - collectionView.adjustedContentInset.top - room))
    let maximum = max(current, min(list.upperBound, upper - collectionView.adjustedContentInset.top - visibleHeight + room))
    return minimum...max(minimum, maximum)
  }

  private func selectionDragEnded() {
    let scrolled = selectionAutoscroller.hasScrolled
    stopSelectionAutoscroll(dragEnded: true)
    if scrolled { settleUserScroll(contentArrived: contentArrivedDuringDrag) }
  }

  /// The selection's drag holds the list in place of the list's own pan, so
  /// letting it go lets the list go, even with the finger still down: the
  /// selection's hold isn't simultaneous with the pan, so no drag of the
  /// list's own can be what holds it, and none reports an end afterwards.
  private func stopSelectionAutoscroll(dragEnded: Bool = false) {
    let scrolled = selectionAutoscroller.hasScrolled
    selectionAutoscroller.stop()
    selectionAutoscroller.hasScrolled = false
    guard scrolled, isUserGestureActive, !collectionView.isDragging, !collectionView.isDecelerating else { return }
    isUserGestureActive = false
    if !dragEnded, collectionView.isTracking {
      AppLog.app.notice("transcript_gesture_released owner=reply_selection reason=cleared_mid_drag")
    }
  }
}
