import QuartzCore
import SwiftUI
import UIKit

extension TranscriptListViewController {
  /// Playground action: toggles a representative disclosure on screen so the
  /// disclosure spring and band motion can be tuned live.
  func toggleSampleDisclosure() {
    let visibleItems = collectionView.indexPathsForVisibleItems.sorted().compactMap { dataSource.itemIdentifier(for: $0) }
    let candidates = visibleItems + dataSource.snapshot().itemIdentifiers
    for item in candidates {
      guard case let .message(stableID) = item, case let .entry(entry, _, _)? = messageRowsByStableID[stableID] else { continue }
      switch entry {
      case .toolGroup:
        disclosure.toggle(\.toolGroups, stableID, in: entry.id)
        return
      case let .single(.compaction(id, info?)) where info.status == .completed && !info.summary.isEmpty:
        disclosure.toggle(\.compactions, id, in: entry.id)
        return
      case let .replyEnd(_, blocks) where linkPreviews.targets(in: blocks, entryID: entry.id).count > LinkPreviewEntries.shown:
        disclosure.toggle(\.linkLists, stableID, in: entry.id, crossFades: true)
        return
      default:
        continue
      }
    }
  }

  /// Playground action: scrolls up into history so the reader enters `.browsing`
  /// mode with Jump to latest visible, then triggers a jump glide.
  func scrollUpForJump() {
    guard hasLaidOutContent else { return }
    stopBottomSpring()
    stopReveal()
    let travel = max(collectionView.bounds.height * 1.8, 420)
    let target = max(contentOffsetBounds.lowerBound, contentOffsetBounds.upperBound - travel)
    setContentOffsetY(target, animated: false)
    collectionView.layoutIfNeeded()
    handleBehavior(.userLeftBottom)
  }


  /// The end now lies above a following reader (rows or the composer
  /// shrank): they settle onto it, once rows growing in have filled what
  /// they can. Keyboard motion moves the end itself and is the follower's to
  /// ride. Never under the reader's finger: their scroll settles it at rest.
  func settleShrunkEnd() {
    let offset = collectionView.contentOffset.y
    // Only the promotion's net change moves the view, on its move's spring.
    // A touch that hasn't moved the list (a tap) doesn't hold it.
    let held = isUserGestureActive || collectionView.isDragging || collectionView.isDecelerating
    guard behavior.mode == .following, !held, !isApplyingPromotionInPlace,
          offset > contentOffsetBounds.upperBound + 0.5 else { return }
    if let kind = bottomSpring?.kind, kind == .keyboard || kind == .jump { return }
    let keyboardMoving = AnimationTimeScale.shared.now() < keyboardMotionEnds || pinnedGeometry.map { $0.height != currentPinGeometry.height } == true
    if !keyboardMoving, CACurrentMediaTime() < arrivalsGlideAfter {
      // Opening or catching up: the rows are settling, so land.
      stopBottomSpring()
      pinToBottom()
      return
    }
    if !keyboardMoving, !growths.isEmpty {
      // Rows growing in fill the space first (the reply's end taking
      // Working's place); what remains settles once they have.
      return
    } else if !keyboardMoving, !reduceMotion, isApplyingPromotionMove {
      // A promotion that leaves the end shorter (its Steering label gone)
      // moves its rows on its spring: the view settles on that spring too,
      // in one motion.
      stopBottomSpring()
      scrollTrace?.expectOffsetChange("promotion")
      PromotionMotion.animate {
        self.moveOffset(to: self.contentOffsetBounds.upperBound)
      }
      pinnedGeometry = currentPinGeometry
    } else if !reduceMotion {
      springToBottom(kind: keyboardMoving ? .keyboard : .settle)
    } else {
      pinToBottom()
    }
  }

  /// A row leaving above a transcript shorter than the screen (the
  /// earlier-history row) leaves the held view above the top, where UIKit
  /// would clamp it in one frame. Room above the content holds it there
  /// instead, and closes on the disclosure's spring while the view settles
  /// onto the top, so the rows glide up into the place.
  func closeTopGap() {
    guard !isJumpGliding, bottomSpring == nil, revealGlide == nil, !isStartingReveal else { return }
    let baseInset = topGapBaseInset ?? collectionView.contentInset.top
    let unheldLowerBound = -(collectionView.adjustedContentInset.top - (collectionView.contentInset.top - baseInset))
    guard contentOffsetBounds.upperBound <= unheldLowerBound + 0.5 else { return }
    let top = contentOffsetBounds.lowerBound
    let gap = top - collectionView.contentOffset.y
    guard gap > 0.5 else { return }
    isMovingOffset = true
    defer { isMovingOffset = false }
    guard !reduceMotion, hasLaidOutContent else {
      if let baseInset = topGapBaseInset {
        topGapBaseInset = nil
        topGapGeneration += 1
        collectionView.contentInset.top = baseInset
      }
      collectionView.contentOffset.y = contentOffsetBounds.lowerBound
      return
    }
    // A gap already held this turn: this one adds to it, over the same base.
    let inset = topGapBaseInset ?? collectionView.contentInset.top
    let held = collectionView.contentInset.top - inset
    topGapBaseInset = inset
    collectionView.contentInset.top = inset + held + gap
    // Where the top rests once the inset is back at its base.
    let target = top + held
    topGapClosesAt = AnimationTimeScale.shared.now() + Motion.collapse.curve().duration * 1.5
    topGapGeneration += 1
    let generation = topGapGeneration
    // The room is held from this update; the spring starts on the next turn,
    // after this update's commit, so a heavy one (a session's first rows)
    // doesn't use up its first frames before anything is drawn.
    DispatchQueue.main.async { [weak self] in
      guard let self, generation == topGapGeneration, let base = topGapBaseInset else { return }
      topGapBaseInset = nil
      topGapClosesAt = AnimationTimeScale.shared.now() + Motion.collapse.curve().duration * 1.5
      isMovingOffset = true
      defer { isMovingOffset = false }
      Motion.collapse.animate(reduceMotion: false) {
        self.collectionView.contentInset.top = base
        self.collectionView.contentOffset.y = target
      }
    }
  }

  /// Space held under the finger lets go once it no longer holds the list,
  /// leaving the reader where they are: one standing past the end is at the
  /// bottom, and whoever takes over from here settles them onto it.
  func releaseHeldSpace() {
    guard trailingSpace > 0 else { return }
    let offset = collectionView.contentOffset.y
    trailingSpace = 0
    heldSpaceDrain = HeldSpaceDrain()
    UIView.performWithoutAnimation {
      writeBottomInset()
      moveOffset(to: offset)
    }
  }


  func installDisclosureMotion() {
    disclosure.animateToggle = { [weak self] entryID, opening, crossFades, toggle in
      guard let self else { return toggle() }
      toggleDisclosure(entryID: entryID, opening: opening, crossFades: crossFades, toggle)
    }
  }

  /// The reader opened or closed something in a row. The row stays exactly
  /// where it is and its edge moves: opening, the new content is revealed
  /// downward from under the row as it fades in; closing, the reverse,
  /// quicker. The rows below travel with the edge in the same critically
  /// damped motion, and nothing above moves. It is the reader's change, so
  /// the follower never chases it: a following reader whose end now lies
  /// below the screen is browsing (Jump to latest offers the way back).
  ///
  /// SwiftUI lays the row out at its new height at once (top-pinned, see
  /// `TopAnchoredRow`) and only fades what was added or removed. UIKit alone
  /// moves the rows below and the row's edge (a mask: self-sizing gives the
  /// cell its new height at once), on one curve.
  private func toggleDisclosure(entryID: String, opening: Bool, crossFades: Bool = false, _ toggle: () -> Void) {
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.willChange() }
    stopReveal()
    // Bands drawing themselves with the row follow its edge's animation;
    // without one, they start now.
    defer { disclosure.startMotions(at: AnimationTimeScale.shared.now()) }
    let item = ItemID.message(entryStableIDs[entryID] ?? entryID)
    guard isViewLoaded, hasLaidOutContent, let indexPath = dataSource.indexPath(for: item),
          let cell = collectionView.cellForItem(at: indexPath) else { return toggle() }
    stopBottomSpring()
    // The disclosure moves the row's edge from here; it measures afresh.
    growths[item] = nil
    collectionView.stopScrollingAndZooming()
    // Stopping a deceleration settles nothing: space held under it goes here.
    releaseHeldSpace()
    let animated = !reduceMotion
#if DEBUG
    scrollTrace?.beginDisclosure(
      cell: cell,
      below: collectionView.visibleCells.filter { $0.frame.minY >= cell.frame.maxY - 0.5 }
    )
#endif
    isAnimatingDisclosure = true
    defer { isAnimatingDisclosure = false }
    disclosureMotion += 1
    let motion = disclosureMotion
    var edgeFrom: CGFloat?
    if animated {
      // The cell takes its new size at once; this edge is what moves. It
      // reveals what opens and keeps what closes showing as it fades.
      let edge = cell.mask ?? UIView()
      edge.backgroundColor = .black
      UIView.performWithoutAnimation {
        edge.frame = edge.layer.presentation()?.frame ?? cell.bounds
      }
      edgeFrom = edge.frame.height
      edge.layer.removeAllAnimations()
      if cell.mask == nil {
        cell.mask = edge
        maskedCells.append((cell, item))
      }
      var transaction = Transaction(animation: DisclosureMotion.animation(opening: opening))
      transaction.isDisclosure = true
      withTransaction(transaction, toggle)
    } else {
      // An interrupted motion's completion no longer clears its edge.
      clearDisclosureMasks()
      // The height lands at once; what changes may cross-fade in place.
      var transaction = crossFades ? Transaction(animation: Motion.reduced.animation(reduceMotion: true)) : Transaction()
      transaction.isDisclosure = crossFades
      transaction.disablesAnimations = !crossFades
      withTransaction(transaction, toggle)
    }
    // SwiftUI renders the row's new content now, inside the old frame:
    // pinned to its top and masked, so nothing has moved yet.
    UIView.performWithoutAnimation { cell.layoutIfNeeded() }
    let resize = { [self] in
      // Re-measures the row, and moves the rows below with it (including
      // those scrolling into view as it closes).
      collectionView.performBatchUpdates(nil)
      collectionView.layoutIfNeeded()
      // Closing near the end: the view settles onto the new end in the same
      // motion rather than leaving space below it.
      let bottom = contentOffsetBounds.upperBound
      if collectionView.contentOffset.y > bottom + 0.5 { moveOffset(to: bottom) }
      if let cell = collectionView.cellForItem(at: indexPath) {
        cell.mask?.frame = CGRect(origin: .zero, size: cell.bounds.size)
      }
    }
    if animated {
      Motion.layout.animate(DisclosureMotion.phase(opening: opening), reduceMotion: false, animations: resize) { [weak self] _ in
        guard let self, motion == disclosureMotion else { return }
        clearDisclosureMasks()
      }
      // A band in the row draws with the edge, from when its animation
      // actually begins (a long row can render past the next frame).
      if let edge = collectionView.cellForItem(at: indexPath)?.mask, let edgeFrom {
        disclosure.attachEdge(edge.layer, from: edgeFrom, to: edge.frame.height)
      }
    } else {
      UIView.performWithoutAnimation(resize)
    }
#if DEBUG
    if let tapped = collectionView.cellForItem(at: indexPath) {
      scrollTrace?.addDisclosureRows(collectionView.visibleCells.filter { $0.frame.minY >= tapped.frame.maxY - 0.5 })
    }
#endif
    handleBehavior(.disclosureToggled(viewport))
    captureBrowsingLayoutAnchor(stableID: prependLayoutAnchor?.stableID)
    reportLayoutChanged()
  }

  func clearDisclosureMasks() {
    maskedCells.forEach { $0.cell.mask = nil }
    maskedCells = []
  }


  /// A promoted row's change, morphed in the move's animation.
  struct Morph {
    let item: ItemID
    /// Where its bubble (or, with no bubble, its surfaces) sat in the cell.
    let oldTop: CGFloat
    let marker: String
    /// How its surfaces looked, when it crossfades (it undims, its label
    /// leaves), and where in the cell that picture starts.
    let snapshot: UIView?
    let snapshotTop: CGFloat
    /// Its leaving label, apart: behind the content, it fades and rises a
    /// little where it is, so the bubble rising from below covers it, as the
    /// row's own label leaves outside a promotion.
    let label: UIView?
    let labelTop: CGFloat
    /// How strongly the label shows in its picture (1 from rest).
    var labelShown: CGFloat = 1
    /// A label arrives above its surfaces.
    let labelArrives: Bool
  }

  /// A growing row's edge on the promotion's spring, owned by its row.
  final class SpringEdgeView: UIView {
    var item: ItemID?
  }

  /// A morph set up on its cell: `run` in its animation, `finish` after.
  struct InstalledMorph {
    /// Its own identity: a cell can carry one promotion's morph after another's.
    let id = UUID()
    weak var cell: UICollectionViewCell?
    let run: () -> Void
    let finish: () -> Void
  }

  /// How far a row in a run draws below its cell (its bottom inset reaches
  /// into the next row's top half), with room to spare.
  private static let runOverhang: CGFloat = 24


  /// Lands running morphs now (all of them, or those of `items`).
  func finishMorphs(_ items: Set<ItemID>? = nil) {
    for (item, morph) in activeMorphs where items?.contains(item) ?? true {
      activeMorphs[item] = nil
      UIView.performWithoutAnimation { morph.finish() }
    }
  }

  /// A cell's leftovers from a morph that never finished on it.
  /// `keepingEdge`: a growing row's edge the same update just set stays.
  static func shedMorph(from cell: UICollectionViewCell, keepingEdge: Bool = false) {
    let content = cell.contentView
    // Only a cell a morph touched: other rows keep their own animations.
    let morphed = cell.subviews.contains { $0.tag == morphViewTag } || content.mask?.tag == morphViewTag
      || content.transform != .identity
    for view in cell.subviews where view.tag == morphViewTag { view.removeFromSuperview() }
    if content.mask?.tag == morphViewTag { content.mask = nil }
    if !keepingEdge, cell.mask?.tag == springEdgeTag { cell.mask = nil }
    if morphed { removeMorphAnimations(from: content) }
    if content.transform != .identity { content.transform = .identity }
  }

  /// The morph's own springs on a content view (UIKit keys them by property).
  private static func removeMorphAnimations(from content: UIView) {
    content.layer.removeAnimation(forKey: "transform")
    content.layer.removeAnimation(forKey: "opacity")
  }

  /// The promoted rows whose content moves or changes look: the message
  /// taken (its label leaves, it undims, it joins the run above) and the one
  /// taking the run's label. A row whose only change is its corners keeps
  /// its own animation.
  func prepareMorphs(
    for items: [ItemID], oldRows: [String: MessageRow], oldRuns: [String: UserMessageRun]
  ) -> [Morph] {
    guard hasLaidOutContent else { return [] }
    func message(_ row: MessageRow?) -> TranscriptUserMessage? {
      switch row {
      case let .entry(entry, _, _)?: TranscriptUserMessage(entry: entry)
      case let .queued(input, _)?: TranscriptUserMessage(queued: input)
      case nil: nil
      }
    }
    var morphs: [Morph] = []
    for item in items {
      guard case let .message(stableID) = item, let cell = visibleCell(for: item),
            let old = message(oldRows[stableID]), let new = message(messageRowsByStableID[stableID]) else { continue }
      let oldRun = oldRuns[stableID] ?? .alone, newRun = userRunsByStableID[stableID] ?? .alone
      let oldLabel = old.pending != nil && !oldRun.joinsAbove
      let newLabel = new.pending != nil && !newRun.joinsAbove
      let undims = old.pending != nil && new.pending == nil
      guard oldLabel != newLabel || undims else { continue }
      // Measured, not computed: where the message sits in its row now.
      let surfaces = old.id + SendLandingProbe.surfacesSuffix
      let marker = cell.contentView.sendLandingMarker(itemID: surfaces) != nil ? surfaces : old.id
      guard let view = cell.contentView.sendLandingMarker(itemID: marker) else { continue }
      // Where it's drawn: a morph still running on it has its content
      // shifted on screen.
      let drawn = activeMorphs[item] == nil ? 0 : (cell.contentView.layer.presentation()?.transform.m42 ?? 0)
      // A row that changes look crossfades from a picture of how it looked;
      // one that only takes a label slides under it, the label fading in.
      let oldTop = view.convert(view.bounds, to: cell).minY + drawn
      let crossfades = !(newLabel && !oldLabel)
      // The surfaces from their top (with room below the cell: a run's row
      // overhangs it, its bottom inset reaching into the next row's top
      // half); the leaving label above them, apart.
      let snapshotTop = oldLabel ? oldTop : 0
      let surfacesPicture = CGRect(
        x: 0, y: snapshotTop, width: cell.bounds.width, height: cell.bounds.height + Self.runOverhang - snapshotTop
      )
      let snapshot = crossfades ? cell.resizableSnapshotView(from: surfacesPicture, afterScreenUpdates: false, withCapInsets: .zero) : nil
      // Exactly the label's band, from its own marker.
      let labelBand = cell.contentView.sendLandingMarker(itemID: old.id + SendLandingProbe.labelSuffix).map { marker in
        let frame = marker.convert(marker.bounds, to: cell).offsetBy(dx: 0, dy: drawn)
        return CGRect(x: 0, y: frame.minY, width: cell.bounds.width, height: min(frame.height, max(0, oldTop - frame.minY)))
      }
      let label = crossfades && oldLabel ? labelBand.flatMap { band in
        band.height > 1 ? cell.resizableSnapshotView(from: band, afterScreenUpdates: false, withCapInsets: .zero) : nil
      } : nil
      let labelTop = labelBand?.minY ?? 0
      // How strongly the label shows in its picture: overtaking a morph
      // where it was still fading in, only that much.
      var labelShown: CGFloat = 1
      if activeMorphs[item] != nil {
        labelShown = CGFloat(cell.contentView.layer.presentation()?.opacity ?? 1)
        if let band = cell.contentView.mask?.subviews.first, cell.contentView.mask?.tag == Self.morphViewTag {
          labelShown *= CGFloat(band.layer.presentation()?.opacity ?? Float(band.alpha))
        }
      }
      morphs.append(Morph(
        item: item, oldTop: oldTop, marker: marker,
        snapshot: snapshot, snapshotTop: snapshotTop, label: label, labelTop: labelTop, labelShown: labelShown,
        labelArrives: newLabel && !oldLabel
      ))
    }
    return morphs
  }

  /// Sets each morph's start on its cell, outside any animation: the new
  /// content where the old was (transparent under the old picture when it
  /// crossfades), an arriving label masked away. `run` animates from there:
  /// it runs in its own animation, not one that begins from what's presented,
  /// which these starting values aren't yet.
  func installMorphs(_ morphs: [Morph]) -> [(item: ItemID, morph: InstalledMorph)] {
    morphs.compactMap { morph -> (item: ItemID, morph: InstalledMorph)? in
      // One morph per row at a time: a promotion overtaking another lands it.
      finishMorphs([morph.item])
      guard let cell = visibleCell(for: morph.item) else { return nil }
      Self.shedMorph(from: cell, keepingEdge: true)
      let content = cell.contentView
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      cell.layoutIfNeeded()
      content.layoutIfNeeded()
      guard let view = content.sendLandingMarker(itemID: morph.marker) else {
        CATransaction.commit()
        return nil
      }
      let newTop = view.convert(view.bounds, to: cell).minY
      let delta = morph.oldTop - newTop
      content.transform = CGAffineTransform(translationX: 0, y: delta)
      if let label = morph.label {
        label.frame = CGRect(origin: CGPoint(x: 0, y: morph.labelTop), size: label.bounds.size)
        label.isUserInteractionEnabled = false
        label.accessibilityElementsHidden = true
        label.tag = Self.morphViewTag
        cell.insertSubview(label, belowSubview: content)
        morphLabels[morph.item] = label
        morphLabelShown[morph.item] = morph.labelShown
      }
      if let snapshot = morph.snapshot {
        snapshot.frame = CGRect(origin: CGPoint(x: 0, y: morph.snapshotTop), size: snapshot.bounds.size)
        snapshot.isUserInteractionEnabled = false
        snapshot.isAccessibilityElement = false
        snapshot.accessibilityElementsHidden = true
        snapshot.tag = Self.morphViewTag
        cell.addSubview(snapshot)
        morphSnapshots[morph.item] = snapshot
        content.alpha = 0
      }
      var band: UIView?
      if morph.labelArrives, content.mask == nil {
        let mask = UIView(frame: content.bounds)
        mask.tag = Self.morphViewTag
        let top = UIView(frame: CGRect(x: 0, y: 0, width: content.bounds.width, height: max(0, newTop)))
        top.backgroundColor = .black
        top.alpha = 0
        let rest = UIView(frame: CGRect(x: 0, y: max(0, newTop), width: content.bounds.width, height: content.bounds.height + 400))
        rest.backgroundColor = .black
        mask.addSubview(top)
        mask.addSubview(rest)
        content.mask = mask
        band = top
      }
      CATransaction.commit()
      return (morph.item, InstalledMorph(
        cell: cell,
        run: { [weak content] in
          content?.transform = .identity
          content?.alpha = 1
          morph.snapshot?.transform = CGAffineTransform(translationX: 0, y: -delta)
          morph.snapshot?.alpha = 0
          morph.label?.transform = CGAffineTransform(translationX: 0, y: -PromotionMotion.labelRise)
          morph.label?.alpha = 0
          band?.alpha = 1
        },
        finish: { [weak self, weak content] in
          morph.snapshot?.removeFromSuperview()
          morph.label?.removeFromSuperview()
          if let snapshot = morph.snapshot, self?.morphSnapshots[morph.item] === snapshot { self?.morphSnapshots[morph.item] = nil }
          if let label = morph.label, self?.morphLabels[morph.item] === label { self?.morphLabels[morph.item] = nil }
          guard let content else { return }
          // Landed early (overtaken, reconfigured, reused), the springs
          // still running on it go too: the model is already at rest.
          Self.removeMorphAnimations(from: content)
          content.transform = .identity
          content.alpha = 1
          if band != nil { content.mask = nil }
        }
      ))
    }
  }

  /// Applies a promotion's update with `resizing` rows held at their
  /// settled heights (each cell keeps its content view: an animated apply
  /// draws a changed row as two cells cross-fading), renders their new
  /// content inside those frames, pinned to the top, then moves every edge
  /// to its new height on `PromotionMotion`'s spring, as a disclosure does.
  /// No frame shows a height change landing at once.
  func applyOnPromotionSpring(
    _ snapshot: NSDiffableDataSourceSnapshot<Section, ItemID>,
    holding held: [ItemID: CGFloat],
    anchor: PositionAnchor,
    appended: Bool = false
  ) {
    heldHeights = held
    heldResizedItems = [:]
    apply(snapshot, animatingDifferences: false, anchor: anchor, appended: appended)
    let cells = held.keys.compactMap(visibleCell(for:))
    // Without Core Animation's implicit actions, but not inside
    // `performWithoutAnimation`: SwiftUI takes a hosted row's update there
    // unanimated, and a leaving label would vanish instead of fading.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cells.forEach { $0.layoutIfNeeded() }
    collectionView.layoutIfNeeded()
    CATransaction.commit()
    heldHeights = [:]
    // Nothing changed height (a read that only refreshes a row's content):
    // a new spring would only retarget the motion already under way.
    guard !heldResizedItems.isEmpty else { return }
    let growing = heldResizedItems.filter { item, measured in measured > (held[item] ?? measured) }.keys.compactMap(visibleCell(for:))
    heldResizedItems = [:]
    // A row that grows is laid out at its full height at once: an edge
    // growing with it on the spring keeps its new content from drawing over
    // the rows below, as a disclosure's does.
    var edges: [(UICollectionViewCell, UIView)] = []
    // A row still growing from an earlier update takes a new edge from where
    // its old one is drawn, retargeted to its new height.
    for cell in growing where cell.mask == nil || cell.mask is SpringEdgeView {
      let start = cell.mask?.layer.presentation()?.frame.height
        ?? cell.bounds.height + Self.runOverhang
      let edge = SpringEdgeView(frame: CGRect(x: 0, y: 0, width: cell.bounds.width, height: start))
      edge.item = collectionView.indexPath(for: cell).flatMap { dataSource.itemIdentifier(for: $0) }
      edge.backgroundColor = .black
      edge.tag = Self.springEdgeTag
      cell.mask = edge
      edges.append((cell, edge))
    }
    PromotionMotion.animate {
      cells.forEach { $0.invalidateIntrinsicContentSize() }
      self.collectionView.performBatchUpdates(nil)
      self.collectionView.layoutIfNeeded()
      for (cell, edge) in edges {
        edge.frame = CGRect(x: 0, y: 0, width: cell.bounds.width, height: cell.bounds.height + Self.runOverhang)
      }
    } completion: { _ in
      for (cell, edge) in edges where cell.mask === edge { cell.mask = nil }
    }
  }
}
