import QuartzCore
import UIKit

extension TranscriptListViewController {
  /// Whether a row's new height grows in now rather than landing: only for
  /// a following reader at rest, as arrivals glide, and never off screen.
  /// A promotion's two steps and its spring: rows take their height at once.
  var isPromoting: Bool { AnimationTimeScale.shared.now() < promotionMotionUntil }

  var growsRows: Bool {
    (glidesArrivals || growsUnderKeyboard) && rowsMayGrow
  }

  /// The keyboard moving under a following reader changes the viewport, but
  /// a streaming line still grows in: the ride moves the model offset beneath
  /// the keyboard's additive animation. Landed, it pops a line in one frame.
  private var growsUnderKeyboard: Bool {
    guard let move = keyboardMove, move.follows, let pinned = pinnedGeometry else { return false }
    let geometry = currentPinGeometry
    return !reduceMotion && hasLaidOutContent && CACurrentMediaTime() >= arrivalsGlideAfter && !isUserScrolling
      && geometry.width == pinned.width && geometry.height == pinned.height && !timelineGate.isPaused
  }

  /// A row whose content changed after it was drawn (`revisedRows`) grows
  /// even while the opening settles: only the first frame's own rows sizing
  /// themselves land then. A catch-up still lands. With Image Previews a
  /// browsing reader's grows too: the view holds while the text below eases down.
  private var growsChangedRows: Bool {
    !reduceMotion && hasLaidOutContent && CACurrentMediaTime() >= catchUpLandsUntil
      && currentPinGeometry == pinnedGeometry
      && !isUserScrolling && !timelineGate.isPaused
      && (rowsMayGrow || behavior.mode == .browsing && !isAnimatingDisclosure
        && !isApplyingAnimatedDifferences && !isHandlingExplicitJump && !isJumpGliding && !isPromoting)
  }

  /// Whether every inserted row joins just above a row on screen (a reply's
  /// tool row its settlement adds above the text already streaming). Those
  /// grow in like rows at the end; landed, all above them jumps at once.
  func joinOnScreen(_ inserted: Set<ItemID>, in items: [ItemID]) -> Bool {
    guard !inserted.isEmpty else { return false }
    let visible = collectionView.bounds
    return inserted.allSatisfy { item in
      guard let index = items.firstIndex(of: item),
            let next = items[(index + 1)...].first(where: { !inserted.contains($0) }),
            let frame = layoutFrame(for: next) else { return false }
      return frame.intersects(visible)
    }
  }

  /// How long a row's content revision waits for its new height.
  static let revisionWindow: CFTimeInterval = 1

  private var rowsMayGrow: Bool {
    behavior.mode == .following && !isAnimatingDisclosure && !isApplyingAnimatedDifferences
      && !isHandlingExplicitJump && !isJumpGliding && !isPromoting
  }


  /// The height a row takes for its measured one (see `TranscriptHostingCell`).
  func fittedHeight(for item: ItemID, measured: CGFloat, frame: CGRect) -> CGFloat {
    // Image Previews: a row above the screen (or above a browsing reader's
    // reading row) whose images changed its height lands at once, and the
    // offset takes the change on after the pass.
    if case let .message(stableID) = item, heldHeights[item] == nil,
       revisedRows[item].map({ CACurrentMediaTime() - $0 < Self.revisionWindow }) == true,
       hasLaidOutContent, abs(measured - frame.height) > 0.5, isAboveReadingAnchor(item: item, frame) {
      traceLanding(item, from: frame.height, to: measured, frame: frame, "revised-above")
      revisedRows[item] = nil
      growths[item] = nil
      settledHeights[item] = measured
      imageRowGrowth[stableID]?.settle()
      if !isApplyingSnapshot {
        noteAboveScreenResize(measured - frame.height)
      }
      return measured
    }
    if let held = heldHeights[item] {
      if abs(measured - held) > 0.5 { heldResizedItems[item] = measured }
      return held
    }
    // A row resized only by its place in a run of user messages (a margin
    // closing as another message joins it) isn't new content: it lands,
    // unless it is also absorbing a removed neighbour's height.
    let runResized = runResizedItems.remove(item) != nil
    if runResized, removedHeights[item] == nil {
      traceLanding(item, from: settledHeights[item], to: measured, frame: frame, "run")
      growths[item] = nil
      settledHeights[item] = measured
      if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
      return measured
    }
    if var growth = growths[item] {
      // A disclosure takes over the row's edge, and a jump, the keyboard, a
      // new width, or the reader browsing again end the ease: it lands at
      // once. Under the reader's finger it carries on; the finger owns the offset.
      guard !isAnimatingDisclosure,
            growth.continues(atWidth: frame.width),
            growsRows || growth.changedRow && growsChangedRows || isUserScrolling else {
        traceLanding(item, from: growth.height, to: measured, frame: frame, "cut")
        growths[item] = nil
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
        settledHeights[item] = measured
        return measured
      }
      if let removed = removedHeights.removeValue(forKey: item), removed > 0.5 {
        growth.absorb(removed, to: measured)
        growths[item] = growth
        // The growth changed course: image holds re-base on it, as on a retarget.
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.beginGrowth() }
        return growth.height
      }
      if abs(measured - growth.target) > 0.25 {
        growth.retarget(measured)
        growths[item] = growth
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.beginGrowth() }
      } else if case let .message(stableID) = item {
        // The target holds: changes that cancel out never get a growth of their own.
        imageRowGrowth[stableID]?.measuredUnchanged()
      }
      return growth.height
    }
    // A new row taller than the screen is a catch-up: it lands. Others
    // start a pixel tall: a row of no height may lose its cell.
    let entering = enteringItems.remove(item) != nil && measured <= collectionView.bounds.height
    // A browsing reader's row its snapshot just revised (`markBrowsingRevisions`).
    let browsingRevised = browsingRevisedRows[item].map { CACurrentMediaTime() - $0 < Self.revisionWindow } ?? false
    // A row on screen changing from the height it was drawn at.
    let changedFrom: CGFloat? = if !entering, !runResized, let settled = settledHeights[item], abs(measured - settled) > 0.5,
              abs(measured - settled) <= collectionView.bounds.height,
              frame.minY < collectionView.contentOffset.y + collectionView.bounds.height,
              growsRows || growsChangedRows && (revisedRows[item] != nil || browsingRevised),
              !isAboveReadingAnchor(item: item, frame) {
      settled
    } else {
      nil
    }
    var from: CGFloat? = entering ? min(displayPixel, measured) : changedFrom
    // A row that left beside it: this one starts with its height, so the
    // rows below close up instead of jumping.
    if let removed = removedHeights.removeValue(forKey: item) {
      from = (from ?? (runResized ? measured : settledHeights[item]) ?? measured) + removed
    }
    // Only a row its content marked as changed (`imageContentRevised`), just now,
    // or one a browsing reader's snapshot revised on screen.
    let imageRevised = (changedFrom != nil || entering) && revisedRows[item].map { CACurrentMediaTime() - $0 < Self.revisionWindow } ?? false
    if imageRevised { revisedRows[item] = nil }
    let changedRow = imageRevised || changedFrom != nil && browsingRevised
    if changedFrom != nil { browsingRevisedRows[item] = nil }
    guard let from, abs(from - measured) > 0.5, growsRows || changedRow && growsChangedRows else {
      let previous = settledHeights[item]
      traceLanding(item, from: previous ?? frame.height, to: measured, frame: frame,
                   previous == nil ? "unsettled" : growsRows ? "above" : "still")
      settledHeights[item] = measured
      if case let .message(stableID) = item, let growth = imageRowGrowth[stableID] {
        // A new height landing at once leaves nothing to hold below an image;
        // the same height leaves a change it hasn't grown for yet held.
        if let previous, abs(previous - measured) > 0.5 { growth.settle() } else { growth.measuredUnchanged() }
      }
      return measured
    }
    growthEdges[item] = nil
    var growth = RowGrowth(
      from: from, to: measured, at: AnimationTimeScale.shared.now(at: motionClock.now()), width: frame.width,
      // An image or link row opens to its content on `Motion.layout`.
      springDuration: imageRevised ? Motion.layout.curve().duration : nil
    )
    growth.changedRow = changedRow
    growths[item] = growth
    if case let .message(stableID) = item { imageRowGrowth[stableID]?.beginGrowth() }
    syncImageGrowth()
#if DEBUG
    LabMarks.mark("row_growth_started", sessionID: configuration.sessionID)
#endif
    if isApplyingSnapshot { appliedGrowth += max(0, measured - from) }
    startMotionLink()
    return from
  }

  /// A browsing reader's rows this apply reconfigured: one on screen below
  /// the reading row grows to its new height in `fittedHeight`; above it, the
  /// apply's anchor holds the view; off screen, it just lays out.
  func markBrowsingRevisions(_ items: Set<ItemID>, isRepaint: Bool) {
    guard behavior.mode == .browsing, !isRepaint, hasLaidOutContent else { return }
    let now = CACurrentMediaTime()
    browsingRevisedRows = browsingRevisedRows.filter { now - $0.value < Self.revisionWindow }
    for item in items {
      if case .message = item { browsingRevisedRows[item] = now }
    }
  }

  /// Advances every growing row one frame. Growing, the rows below it stay
  /// where they are on screen and the rows above glide up: the view rides
  /// the growth. Shrinking, the rows below close up and the reader settles
  /// onto the new end like any end that shrank.
  func stepGrowths(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    let rawFrame = min(max(targetTimestamp - timestamp, 1.0 / 240.0), 1.0 / 30.0)
    frameDuration = AnimationTimeScale.shared.scaledDelta(rawFrame)
    let virtualTarget = AnimationTimeScale.shared.now(at: targetTimestamp)
    // Each growing row's cell, and whether its growth goes on past this
    // frame. The growth's last frame measures, so the row lands on its real height.
    var cells: [(cell: UICollectionViewCell, reuses: Bool)] = []
    var offscreen: [IndexPath] = []
    for (item, var growth) in growths {
      guard let indexPath = dataSource.indexPath(for: item) else {
        growths[item] = nil
        continue
      }
      let cell = collectionView.cellForItem(at: indexPath)
      let onScreen = layoutFrame(at: indexPath)?.insetBy(dx: 0, dy: -1).intersects(collectionView.bounds) == true
      if cell == nil, !onScreen {
        // Off screen: it takes its full height when it's next measured. Above
        // the screen (Image Previews), the offset takes the rest on.
        if let frame = layoutFrame(at: indexPath), isAboveReadingAnchor(item: item, frame) {
          if !isApplyingSnapshot {
            noteAboveScreenResize(growth.target - growth.height)
          }
          revisedRows[item] = nil
        }
        growths[item] = nil
        settledHeights[item] = nil
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.settle() }
        offscreen.append(indexPath)
        continue
      }
      // A hitch is not caught up in one leap: at most a frame's motion per frame.
      growth.advance(by: frameDuration, upTo: virtualTarget)
      if growth.isFinished {
        growths[item] = nil
        growthEdges[item] = nil
        settledHeights[item] = growth.target
        if case let .message(stableID) = item { imageRowGrowth[stableID]?.growthFinished() }
      } else {
        growths[item] = growth
        growthEdges[item] = (cell as? TranscriptHostingCell)?.growthEdge ?? growthEdges[item]
      }
      if let cell { cells.append((cell, !growth.isFinished)) }
    }
    // Nothing a row shows changes in a growth's frame, only the height a
    // growing row is given: every row on screen answers from what SwiftUI
    // already measured (a row whose growth ends here measures once), and no
    // row gets a new content configuration.
    let finishing = Set(cells.filter { !$0.reuses }.map { ObjectIdentifier($0.cell) })
    let hosted = collectionView.visibleCells.compactMap { $0 as? TranscriptHostingCell }
    for cell in hosted where !finishing.contains(ObjectIdentifier(cell)) { cell.reusesMeasurement = true }
    resizeGrowingRows(rides: true) {
      for (cell, _) in cells {
        cell.contentView.invalidateIntrinsicContentSize()
        cell.invalidateIntrinsicContentSize()
      }
      if !offscreen.isEmpty {
        let context = UICollectionViewLayoutInvalidationContext()
        context.invalidateItems(at: offscreen)
        collectionView.collectionViewLayout.invalidateLayout(with: context)
      }
    }
    for cell in hosted { cell.reusesMeasurement = false }
    syncImageGrowth()
    guard growths.isEmpty else { return }
    if ride.deficit > 0.5, behavior.mode == .following, !isUserScrolling, !reduceMotion, !springActive {
      // What the rows grew beyond the ride's speed: the follower takes it on
      // at the speed the ride had, rather than from rest.
      ride.reset()
      springToBottom(kind: .arrival)
      let initialVelocity = bottomSpring?.speed ?? BottomSpring.arrivalSpeed
      bottomSpring?.velocity = initialVelocity
    } else {
      ride.reset()
      settleShrunkEnd()
    }
  }

  /// Every growing row lands at its height: a jump measuring its way, a
  /// catch-up, the session leaving the screen. The caller places the view.
  func finishGrowths() {
    ride.reset()
    guard !growths.isEmpty else { return }
    let items = Array(growths.keys)
    growths = [:]
    growthEdges = [:]
    imageRowGrowth.values.forEach { $0.settle() }
    let cells = items.compactMap(visibleCell(for:))
    resizeGrowingRows(rides: false) {
      cells.forEach {
        if let configuration = $0.contentConfiguration {
          $0.contentConfiguration = configuration
        }
        $0.contentView.invalidateIntrinsicContentSize()
        $0.invalidateIntrinsicContentSize()
      }
    }
  }

  /// A promotion takes over the rows still growing in on screen: each one's
  /// height as drawn now, for the promotion's spring to carry on from. Landed
  /// at once, they'd push the rows below down a whole row in one frame.
  func handGrowthsToPromotion() -> [ItemID: CGFloat] {
    let cells = growths.keys.compactMap { item in visibleCell(for: item).map { (item, $0) } }
    guard !reduceMotion, !cells.isEmpty else {
      finishGrowths()
      return [:]
    }
    let drawn = Dictionary(uniqueKeysWithValues: cells.compactMap { item, _ in growths[item].map { (item, $0.height) } })
    ride.reset()
    growths = [:]
    growthEdges = [:]
    imageRowGrowth.values.forEach { $0.settle() }
    // Measured again in the promotion's held layout.
    for (_, cell) in cells {
      if let configuration = cell.contentConfiguration { cell.contentConfiguration = configuration }
      cell.contentView.invalidateIntrinsicContentSize()
      cell.invalidateIntrinsicContentSize()
    }
    return drawn
  }

  private func resizeGrowingRows(rides: Bool, _ invalidate: () -> Void) {
    let offsetBefore = collectionView.contentOffset.y
    let endBefore = contentOffsetBounds.upperBound
    let heightBefore = collectionView.contentSize.height
    if rides, behavior.mode == .browsing || isUserScrolling, prependLayoutAnchor == nil {
      captureBrowsingLayoutAnchor()
    }
    let wasApplying = isApplyingSnapshot
    // This layout is compensated here, not reported by `viewDidLayoutSubviews`.
    isApplyingSnapshot = true
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    UIView.performWithoutAnimation {
      invalidate()
      collectionView.performBatchUpdates(nil)
      collectionView.layoutIfNeeded()
      collectionView.layoutIfNeeded()
    }
    CATransaction.commit()
    isApplyingSnapshot = wasApplying
    let delta = collectionView.contentSize.height - heightBefore
    guard abs(delta) > 0.001 || ride.deficit > 0.5 || abs(collectionView.contentOffset.y - offsetBefore) > 0.01 else { return }
    // The layout ran synchronously here, so any offset change in it was
    // UIKit's (keeping a row above the screen in place), never the reader's.
    guard rides, behavior.mode == .following, !isUserScrolling else {
      ride.reset()
      if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 { moveOffset(to: offsetBefore) }
      if rides, abs(delta) > 0.001, behavior.mode == .browsing || isUserScrolling, prependLayoutAnchor != nil {
        stabilizePrependLayoutAnchor()
      }
      lastLayoutViewport = viewport
      return
    }
    guard abs(delta) > 0.001 || ride.deficit > 0.5 else { return }
    // A follower already on its way carries on; the ride only pins the end.
    if isJumpGliding {
      ride.reset()
      if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 { moveOffset(to: offsetBefore) }
      lastLayoutViewport = viewport
      return
    }
    if springActive { ride.reset() }
    let rideSpeed = bottomSpring?.speed ?? growths.values.first?.capturedSpeed ?? BottomSpring.arrivalSpeed
    let minFrame = (1.0 / 120.0) * min(1.0, AnimationTimeScale.shared.scale)
    let step = CGFloat(rideSpeed) * CGFloat(max(frameDuration, minFrame))
    // A spring carries the reader onto an end that moved (the chrome, or a
    // send's new row below). Rows growing meanwhile are ridden on top of it,
    // so the spring's lag never adds theirs and the rows at the end don't
    // sink before rising (a line typed, or a steer sent, while a reply streams).
    if let kind = bottomSpring?.kind, kind == .viewport || kind == .keyboard || kind == .arrival {
      // A reader past the end (the end coming down) lets the growth fill in.
      let grown = offsetBefore <= endBefore + 0.5 ? contentOffsetBounds.upperBound - endBefore : 0
      let offset = offsetBefore + min(max(0, grown), step)
      if abs(collectionView.contentOffset.y - offset) > 0.01 {
        scrollTrace?.expectOffsetChange("grow")
        moveOffset(to: offset)
      }
      lastLayoutViewport = viewport
      return
    }
    let offset = ride.offset(from: offsetBefore, endBefore: endBefore, end: contentOffsetBounds.upperBound, step: step)
    if abs(collectionView.contentOffset.y - offset) > 0.01 {
      scrollTrace?.expectOffsetChange("grow")
      moveOffset(to: offset)
    }
    if abs(offset - contentOffsetBounds.upperBound) < 0.5 { pinnedGeometry = currentPinGeometry }
    lastLayoutViewport = viewport
    if offset > contentOffsetBounds.upperBound + 0.5 { settleShrunkEnd() }
  }
}
