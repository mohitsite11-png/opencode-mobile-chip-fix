import QuartzCore
import UIKit

/// The New divider's own motion while the reader sees it: leaving, it fades
/// and its height closes on a spring, with the rows around it riding along;
/// entering (or turning back) is the same motion in reverse, from wherever
/// the springs are.
struct NewDividerMotion {
  enum Direction { case leaving, entering }

  var direction: Direction
  /// Its height, as a share of its measured one.
  var height: SpringSolver
  var alpha: SpringSolver
  /// Read at rest at the end: the mark it answers once closed. Until then
  /// the reader taking the list turns it back.
  var reads: Int?
  /// Its mark has gone: the row stays only for this motion.
  var held = false

  init(_ direction: Direction, height: CGFloat, alpha: CGFloat) {
    self.direction = direction
    let target: CGFloat = direction == .leaving ? 0 : 1
    let phase = Self.phase(direction)
    self.height = SpringSolver(.layout, phase, value: height, target: target, positionEpsilon: 0.002, velocityEpsilon: 0.02)
    self.alpha = SpringSolver(.swap, phase, value: alpha, target: target, positionEpsilon: 0.005, velocityEpsilon: 0.05)
  }

  /// Heads the other way, keeping both springs' velocity.
  mutating func turn(_ direction: Direction) {
    guard direction != self.direction else { return }
    self.direction = direction
    let target: CGFloat = direction == .leaving ? 0 : 1
    let phase = Self.phase(direction)
    height.retarget(to: target, role: .layout, phase)
    alpha.retarget(to: target, role: .swap, phase)
  }

  /// Entering opens on `Motion.layout` and fades in on `Motion.swap`;
  /// leaving closes on their exits (`Motion.collapse`, the quicker fade).
  private static func phase(_ direction: Direction) -> MotionPhase {
    direction == .entering ? .enter : .exit
  }

  var shownHeight: CGFloat { min(max(height.value, 0), 1) }
  var shownAlpha: CGFloat { min(max(alpha.value, 0), 1) }
  var isSettled: Bool { height.isSettled && alpha.isSettled }
}

extension TranscriptListViewController {
  /// The divider's height for its measured one (see `TranscriptHostingCell`).
  func fittedDividerHeight(measured: CGFloat) -> CGFloat {
    guard let motion = dividerMotion else { return measured }
    return max(displayPixel, measured * motion.shownHeight)
  }

  /// Whether the divider's row shows between the header and the composer.
  var dividerIsInView: Bool {
    guard hasLaidOutContent, visibleCell(for: .newDivider) != nil, let frame = layoutFrame(for: .newDivider) else { return false }
    return isInView(frame) && isShowingToReader
  }

  private func isInView(_ frame: CGRect) -> Bool {
    let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    let bottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
    return frame.maxY > top + 1 && frame.minY < bottom - 1
  }

  /// Whether the reader has seen this mark's divider: it was on their screen
  /// before this turn of the run loop (not one that came in this update).
  func hasSeenDivider(_ generation: Int) -> Bool {
    guard let sighting = dividerSighting, sighting.generation == generation else { return false }
    return CACurrentMediaTime() - sighting.at > 1.0 / 30.0
  }

  /// The first time a mark's divider is on the reader's screen it starts a
  /// little brighter and dims: once per mark, not on each layout or scroll back.
  func noteDividerSighting() {
    guard let generation = configuration.newMessages?.generation, dividerSighting?.generation != generation,
          dividerMotion?.direction != .leaving, dividerIsInView,
          let cell = visibleCell(for: .newDivider) else { return }
    dividerSighting = (generation, CACurrentMediaTime(), reduceMotion ? nil : Date())
#if DEBUG
    TranscriptMotionTrace.shared.note("divider-seen", ["g": generation, "glow": reduceMotion ? 0 : 1])
#endif
    configureDivider(cell)
  }

  func configureDivider(_ cell: UICollectionViewCell) {
    let glowStart = dividerSighting?.glowStart
    cell.contentConfiguration = hosted(tuning: layoutTuning) { NewMessagesDivider(glowStart: glowStart) }
  }

  /// Rows this update changes around the divider: one leaving the reader's
  /// screen keeps its row (over the row it stood above) until its motion
  /// closes it, and one coming onto it opens from a pixel. Off screen, the
  /// change lands at once; with Reduce Motion it cross-fades.
  func holdingDivider(in items: [ItemID], oldOrder: [ItemID], configuration: Configuration, isInitial: Bool) -> [ItemID] {
    let had = oldOrder.contains(.newDivider)
    let has = items.contains(.newDivider)
    guard !isInitial, hasLaidOutContent else {
      dividerMotion = nil
      return items
    }
    if dividerMotion == nil, had, !has, dividerIsInView {
      if reduceMotion {
        crossfadeDividerChange()
        return items
      }
      startDividerLeave()
    }
    if dividerMotion == nil, !had, has, !reduceMotion, !decidesNewMessagesWhenShown,
       let mark = configuration.newMessages, mark.generation == landedNewMessages,
       let index = items.firstIndex(of: .newDivider), index + 1 < items.endIndex,
       let below = layoutFrame(for: items[index + 1]), isInView(below), isShowingToReader {
      dividerMotion = NewDividerMotion(.entering, height: 0, alpha: 0)
      noteDividerMotion()
      startMotionLink()
    }
    guard var motion = dividerMotion else { return items }
    if has {
      // Its mark brought it back: it turns round where it stands.
      if motion.held {
        motion.held = false
        motion.reads = nil
        motion.turn(.entering)
        dividerMotion = motion
        noteDividerMotion()
      }
      return items
    }
    guard let index = oldOrder.firstIndex(of: .newDivider),
          let below = oldOrder[(index + 1)...].first(where: items.contains),
          let at = items.firstIndex(of: below) else {
      dividerMotion = nil
      return items
    }
    if !motion.held || motion.direction != .leaving {
      motion.held = true
      motion.turn(.leaving)
      dividerMotion = motion
      noteDividerMotion()
    }
    var held = items
    held.insert(.newDivider, at: at)
    return held
  }

  /// Reduce Motion: the change cross-fades in place of a move.
  func crossfadeDividerChange() {
    crossFadeList(forKey: "transcript.divider")
  }

  /// Reduce Motion's list change: what was drawn cross-fades into what is,
  /// on `Motion.reduced`, in place of rows moving.
  func crossFadeList(forKey key: String) {
    let curve = Motion.reduced.curve()
    let fade = CATransition()
    fade.type = .fade
    fade.duration = curve.duration
    fade.timingFunction = curve.mediaTimingFunction
    collectionView.layer.add(fade, forKey: key)
  }

  /// The divider leaves where it stands; `reads` is the mark it answers once
  /// closed, the reader having read everything under it.
  func startDividerLeave(reads generation: Int? = nil) {
    if var motion = dividerMotion {
      motion.turn(.leaving)
      if let generation { motion.reads = generation }
      dividerMotion = motion
    } else {
      var motion = NewDividerMotion(.leaving, height: 1, alpha: visibleCell(for: .newDivider)?.contentView.alpha ?? 1)
      motion.reads = generation
      dividerMotion = motion
    }
    noteDividerMotion()
    startMotionLink()
  }

  /// The reader took the list while the divider left on being read: it comes
  /// back, and leaves again once they rest at the end with it on screen.
  func reverseDividerRead() {
    guard var motion = dividerMotion, motion.direction == .leaving, motion.reads != nil, !motion.held else { return }
    motion.reads = nil
    motion.turn(.entering)
    dividerMotion = motion
    passedNewMessages = nil
    noteDividerMotion()
    startMotionLink()
  }

  /// Another session takes the list: no motion carries over.
  func dropDividerMotion() {
    guard dividerMotion != nil else { return }
    dividerMotion = nil
    visibleCell(for: .newDivider)?.contentView.alpha = 1
  }

  func stepDividerMotion(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    guard var motion = dividerMotion else { return }
    let rawFrame = min(max(targetTimestamp - timestamp, 1.0 / 240.0), 1.0 / 30.0)
    let dt = CGFloat(AnimationTimeScale.shared.scaledDelta(rawFrame))
    motion.height.step(dt: dt)
    motion.alpha.step(dt: dt)
    dividerMotion = motion
    // Gone from the screen (scrolled away, the app left), it lands.
    guard let cell = visibleCell(for: .newDivider), isShowingToReader else {
      finishDividerMotion()
      return
    }
    cell.contentView.alpha = motion.shownAlpha
    resizeDivider { invalidate(cell) }
    if motion.isSettled { finishDividerMotion() }
  }

  /// The motion lands: an entering divider at its height, a leaving one's
  /// row closes (a pixel tall by now), answering its mark if it was read.
  func finishDividerMotion() {
    guard let motion = dividerMotion else { return }
    dividerMotion = nil
#if DEBUG
    TranscriptMotionTrace.shared.note("divider-end", ["dir": motion.direction == .leaving ? "out" : "in"])
#endif
    switch motion.direction {
    case .entering:
      if let cell = visibleCell(for: .newDivider) {
        cell.contentView.alpha = 1
        resizeDivider { invalidate(cell) }
      } else if dataSource.snapshot().indexOfItem(.newDivider) != nil {
        // Its row measures again at full height.
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems([.newDivider])
        resizeDivider { dataSource.apply(snapshot, animatingDifferences: false) }
      }
    case .leaving:
      if let generation = motion.reads, configuration.newMessages?.generation == generation {
        // Its row is gone for this mark, as one that fit is.
        fittingNewMessages = generation
      }
      pendingEntrances[.newDivider] = nil
      var snapshot = dataSource.snapshot()
      if snapshot.indexOfItem(.newDivider) != nil {
        snapshot.deleteItems([.newDivider])
        resizeDivider { dataSource.apply(snapshot, animatingDifferences: false) }
      }
      if let generation = motion.reads { send(.newMessagesPassed(generation: generation)) }
    }
  }

  private func invalidate(_ cell: UICollectionViewCell) {
    if let configuration = cell.contentConfiguration { cell.contentConfiguration = configuration }
    cell.contentView.invalidateIntrinsicContentSize()
    cell.invalidateIntrinsicContentSize()
  }

  /// Changes the divider's row (its height, or the row itself) holding what
  /// the reader holds: a follower at the end stays on it, the rows above
  /// sliding down into the gap; otherwise the row they read stays put and
  /// the rows below ride up.
  private func resizeDivider(_ change: () -> Void) {
    let offsetBefore = collectionView.contentOffset.y
    let pinsEnd = behavior.mode == .following && !isUserScrolling && offsetBefore >= contentOffsetBounds.upperBound - 1
    let reading: (id: String, minY: CGFloat)? = pinsEnd ? nil : readingStableID().flatMap { id in
      layoutMinY(forStableID: id).map { (id, $0) }
    }
    measuring {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      // An offset UIKit clamps in this layout is put right below, not
      // undone as the end shrinking under a follower.
      let wasMoving = isMovingOffset
      isMovingOffset = true
      UIView.performWithoutAnimation {
        change()
        collectionView.performBatchUpdates(nil)
        collectionView.layoutIfNeeded()
      }
      isMovingOffset = wasMoving
      scrollTrace?.expectOffsetChange("divider")
      if pinsEnd {
        pinToBottom()
      } else {
        let shift = reading.flatMap { reading in layoutMinY(forStableID: reading.id).map { $0 - reading.minY } } ?? 0
        let bounds = contentOffsetBounds
        let target = min(max(offsetBefore + shift, bounds.lowerBound), bounds.upperBound)
        if abs(collectionView.contentOffset.y - target) > 0.01 { moveOffset(to: target) }
      }
      collectionView.layoutIfNeeded()
      CATransaction.commit()
    }
    if behavior.mode == .browsing || isUserScrolling, prependLayoutAnchor != nil {
      captureBrowsingLayoutAnchor()
    }
  }

  private func noteDividerMotion() {
#if DEBUG
    guard let motion = dividerMotion else { return }
    TranscriptMotionTrace.shared.note("divider", [
      "dir": motion.direction == .leaving ? "out" : "in", "held": motion.held ? 1 : 0, "reads": motion.reads ?? -1,
    ])
#endif
  }
}
