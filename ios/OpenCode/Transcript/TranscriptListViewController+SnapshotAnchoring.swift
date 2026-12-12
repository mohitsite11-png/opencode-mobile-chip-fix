import UIKit

extension TranscriptListViewController {
  /// The browsing row to hold in place, captured before the data source and
  /// the row map change.
  struct PositionAnchor {
    var layoutReady: Bool
    var followedBottom: Bool
    var stableID: String?
    var minY: CGFloat?
    var fallbacks: [(stableID: String, minY: CGFloat)] = []
    var tailCandidates: [(stableID: String, minY: CGFloat)] = []

    func resolved(
      preferringTail: Bool = false,
      using layoutMinY: (String) -> CGFloat?
    ) -> (stableID: String, minY: CGFloat, currentMinY: CGFloat)? {
      if preferringTail {
        for candidate in tailCandidates {
          if let currentMinY = layoutMinY(candidate.stableID) {
            return (candidate.stableID, candidate.minY, currentMinY)
          }
        }
      }
      if let stableID, let minY, let currentMinY = layoutMinY(stableID) {
        return (stableID, minY, currentMinY)
      }
      for candidate in fallbacks {
        if let currentMinY = layoutMinY(candidate.stableID) {
          return (candidate.stableID, candidate.minY, currentMinY)
        }
      }
      return nil
    }
  }


  func capturePositionAnchor(reloading: Set<ItemID> = []) -> PositionAnchor {
    let layoutReady = hasLaidOutContent && collectionView.bounds.width > 0 && collectionView.bounds.height > 0
    guard layoutReady else {
      return PositionAnchor(layoutReady: false, followedBottom: false, stableID: nil, minY: nil)
    }
    let followedBottom = behavior.mode == .following
      && collectionView.contentOffset.y > contentOffsetBounds.upperBound - 1
    // A browsing reader holds the row they read: the first one that shows more
    // than a sliver below the header. Rows above it, under the header or off
    // screen, grow upward; it and the rows below stay put or grow downward.
    let holdsReadingRow = behavior.mode == .browsing || isUserScrolling
    let existingAnchor = holdsReadingRow ? prependLayoutAnchor : nil
    let firstID = existingAnchor.flatMap { layoutMinY(forStableID: $0.stableID) != nil ? $0.stableID : nil }
      ?? (holdsReadingRow ? readingStableID() : firstVisibleStableID())
    let firstMinY: CGFloat? = if let existingAnchor, existingAnchor.stableID == firstID {
      collectionView.contentOffset.y + existingAnchor.screenY
    } else {
      firstID.flatMap(layoutMinY(forStableID:))
    }
    let readingTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top + 44
    let visibleEntries: [(stableID: String, minY: CGFloat, isBelowReadingTop: Bool)] = holdsReadingRow
      ? collectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath in
        guard case let .message(stableID)? = dataSource.itemIdentifier(for: indexPath),
              stableID != firstID,
              case .entry? = messageRowsByStableID[stableID],
              let frame = layoutFrame(for: .message(stableID)) else { return nil }
        return (stableID, frame.minY, frame.maxY > readingTop)
      }
      : []
    let fallbacks = (visibleEntries.filter(\.isBelowReadingTop) + visibleEntries.filter { !$0.isBelowReadingTop })
      .map { ($0.stableID, $0.minY) }
    let tailCandidates: [(stableID: String, minY: CGFloat)] = behavior.mode == .following
      ? collectionView.indexPathsForVisibleItems.sorted().reversed().compactMap { indexPath in
        guard case let .message(stableID)? = dataSource.itemIdentifier(for: indexPath),
              !reloading.contains(.message(stableID)),
              case let .entry(entry, _, _)? = messageRowsByStableID[stableID],
              let frame = layoutFrame(for: .message(stableID)) else { return nil }
        if case .replyEnd = entry { return nil }
        return (stableID, frame.minY)
      }
      : []
    return PositionAnchor(
      layoutReady: true,
      followedBottom: followedBottom,
      stableID: firstID,
      minY: firstMinY,
      fallbacks: fallbacks,
      tailCandidates: tailCandidates
    )
  }

  /// Applies a snapshot, compensates the browsing anchor for any height change
  /// above it, and lets the scroll behavior follow or hold the reader.
  func apply(
    _ snapshot: NSDiffableDataSourceSnapshot<Section, ItemID>,
    animatingDifferences: Bool,
    anchor: PositionAnchor,
    appended: Bool,
    isRepaint: Bool = false
  ) {
    let hasViewportGeometry = collectionView.bounds.width > 0 && collectionView.bounds.height > 0
    // `anchor` compensates this apply's layout pass; the previous layout
    // anchor would compensate the same height change a second time.
    prependLayoutAnchor = nil
    let previousApplyingAnchor = applyingAnchor
    let previousApplyingPrefersTailAnchor = applyingPrefersTailAnchor
    applyingAnchor = anchor
    let offsetBefore = collectionView.contentOffset.y
    let contentHeightBefore = collectionView.contentSize.height
    let hasVisibleToolImageReload = !isRepaint && snapshot.reloadedItemIdentifiers.contains { item in
      guard let frame = layoutFrame(for: item) else { return false }
      return frame.maxY > collectionView.contentOffset.y + collectionView.adjustedContentInset.top + 1
    }
    let tailGrew = appended || hasVisibleToolImageReload
      || isTailEntry(in: snapshot.reconfiguredItemIdentifiers + snapshot.reloadedItemIdentifiers)
    let prefersTailAnchor = behavior.mode == .following && !isStartingReveal && revealGlide == nil && !isUserScrolling && !isPromoting && !tailGrew
    applyingPrefersTailAnchor = prefersTailAnchor
    isApplyingSnapshot = true
    isApplyingAnimatedDifferences = animatingDifferences
    appliedGrowth = 0
    defer {
      applyingAnchor = previousApplyingAnchor
      applyingPrefersTailAnchor = previousApplyingPrefersTailAnchor
      isApplyingSnapshot = false
      isApplyingAnimatedDifferences = false
    }
    if !animatingDifferences {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
    }
    // A row reconfigured under a running morph lands it first; one this
    // apply reconfigures no longer waits for a promotion's spring.
    let touched = Set(snapshot.reconfiguredItemIdentifiers + snapshot.reloadedItemIdentifiers)
    if !touched.isEmpty {
      finishMorphs(touched.filter { !morphingItems.contains($0) && !keepsMorphs.contains($0) })
      deferredReconfigure.subtract(touched)
    }
    markBrowsingRevisions(touched, isRepaint: isRepaint)
    let oldOrder = dataSource.snapshot().itemIdentifiers
    let evictedFromTop: Bool = {
      guard let anchorID = anchor.stableID ?? anchor.fallbacks.first?.stableID,
            let anchorOldIndex = oldOrder.firstIndex(of: .message(anchorID)) else { return false }
      for item in snapshot.itemIdentifiers {
        guard case .message = item, let survivingOldIndex = oldOrder.firstIndex(of: item) else { continue }
        return anchorOldIndex < survivingOldIndex
      }
      return false
    }()
    removedHeights.keys.compactMap(visibleCell(for:)).forEach { $0.invalidateIntrinsicContentSize() }
    dataSource.apply(snapshot, animatingDifferences: animatingDifferences)
#if DEBUG
    recordSnapshotLabMark(snapshot)
#endif
    if hasViewportGeometry {
      if anchor.layoutReady, !isStartingReveal, revealGlide == nil,
         behavior.mode == .browsing || behavior.mode == .following {
        if let resolved = anchor.resolved(preferringTail: prefersTailAnchor, using: layoutMinY(forStableID:)) {
          let rawHeld = offsetBefore + (resolved.currentMinY - resolved.minY)
          let bounds = contentOffsetBounds
          let allowsTopGap = behavior.mode == .following
            && !isUserScrolling
            && !isJumpGliding
            && !springActive
            && bounds.upperBound <= bounds.lowerBound + 0.5
          let lowerHeld = allowsTopGap ? rawHeld : max(bounds.lowerBound, rawHeld)
          let initialHeld = behavior.mode == .browsing && !isUserScrolling
            ? min(lowerHeld, bounds.upperBound)
            : min(lowerHeld, max(offsetBefore, bounds.upperBound))
          if abs(collectionView.contentOffset.y - initialHeld) > 0.01 {
            scrollTrace?.expectOffsetChange("hold")
            moveOffset(to: initialHeld)
          }
        } else if evictedFromTop, behavior.mode == .browsing || isUserScrolling {
          let held = contentOffsetBounds.lowerBound
          if abs(collectionView.contentOffset.y - held) > 0.01 {
            scrollTrace?.expectOffsetChange("hold")
            moveOffset(to: held)
          }
        }
      }
      // Neighbours that take a removed row's height but didn't change
      // measure again, in the same transaction, so no frame shows the gap.
      removedHeights.keys.compactMap(visibleCell(for:)).forEach { $0.invalidateIntrinsicContentSize() }
      collectionView.layoutIfNeeded()
      let closing = removedHeights.keys.compactMap(visibleCell(for:))
      if !closing.isEmpty {
        closing.forEach { $0.invalidateIntrinsicContentSize() }
        collectionView.layoutIfNeeded()
      }
    } else {
      collectionView.setNeedsLayout()
    }
    // The composer changing in the same update (a sent draft clearing, a
    // pending pill leaving as its message lands) is measured together with
    // the rows, so only the net change can hold the reader.
    let wasPinned = pinnedGeometry == currentPinGeometry
    if let change = writeBottomInset(), !change.keyboardMoved, wasPinned { pinnedGeometry = currentPinGeometry }
    if !animatingDifferences { CATransaction.commit() }
#if DEBUG
    if scrollTrace != nil {
      NSLog("[ScrollTrace] apply animated=%d offset %.3f -> %.3f bottom %.3f spring=%d", animatingDifferences ? 1 : 0,
            offsetBefore, collectionView.contentOffset.y, contentOffsetBounds.upperBound, springActive ? 1 : 0)
    }
#endif

    let becameLayoutReady = establishContentLayoutIfNeeded()

    var anchorDelta: CGFloat
    let anchorMeasured: Bool
    if let resolved = anchor.resolved(preferringTail: prefersTailAnchor, using: layoutMinY(forStableID:)) {
      anchorDelta = resolved.currentMinY - resolved.minY
      anchorMeasured = true
    } else {
      anchorDelta = 0
      anchorMeasured = false
    }
    // A following reader is moved by the follower alone. UIKit moves the
    // offset itself during an update: it holds a self-sizing row that starts
    // above the viewport (a reply taller than the screen, streaming) by pushing
    // the view down by its growth, and it clamps when the end shrinks (the
    // copy button leaving as a run starts, a pending message superseded).
    // Undo both and keep the first visible row where it was.
    var anchorAdjustment = anchorDelta
    if anchor.layoutReady, behavior.mode == .following || isStartingReveal, !isUserScrolling {
      if anchorMeasured {
        UIView.performWithoutAnimation {
          for _ in 0..<64 {
            let resolved = anchor.resolved(preferringTail: prefersTailAnchor, using: layoutMinY(forStableID:))
            let delta = if let resolved { resolved.currentMinY - resolved.minY } else { anchorDelta }
            let bounds = contentOffsetBounds
            let allowsTopGap = behavior.mode == .following
              && !isJumpGliding
              && !springActive
              && !isStartingReveal
              && revealGlide == nil
              && bounds.upperBound <= bounds.lowerBound + 0.5
            let rawHeld = offsetBefore + delta
            let lowerHeld = allowsTopGap ? rawHeld : max(bounds.lowerBound, rawHeld)
            let held = min(lowerHeld, max(offsetBefore, bounds.upperBound))
            let upperBefore = bounds.upperBound
            if abs(collectionView.contentOffset.y - held) > 0.01 {
              scrollTrace?.expectOffsetChange("hold")
              moveOffset(to: held)
            }
            guard hasViewportGeometry else { break }
            collectionView.layoutIfNeeded()
            let nextResolved = anchor.resolved(preferringTail: prefersTailAnchor, using: layoutMinY(forStableID:))
            let nextDelta = if let nextResolved { nextResolved.currentMinY - nextResolved.minY } else { delta }
            let nextBounds = contentOffsetBounds
            let nextAllowsTopGap = behavior.mode == .following
              && !isJumpGliding
              && !springActive
              && !isStartingReveal
              && revealGlide == nil
              && nextBounds.upperBound <= nextBounds.lowerBound + 0.5
            let nextRawHeld = offsetBefore + nextDelta
            let nextLowerHeld = nextAllowsTopGap ? nextRawHeld : max(nextBounds.lowerBound, nextRawHeld)
            let nextHeld = min(nextLowerHeld, max(offsetBefore, nextBounds.upperBound))
            anchorDelta = nextDelta
            if abs(nextDelta - delta) <= 0.5,
               abs(nextBounds.upperBound - upperBefore) <= 0.5 {
              if abs(collectionView.contentOffset.y - nextHeld) > 0.01 {
                scrollTrace?.expectOffsetChange("hold")
                moveOffset(to: nextHeld)
              }
              break
            }
          }
        }
      } else if collectionView.contentOffset.y > contentOffsetBounds.upperBound {
        let bounds = contentOffsetBounds
        let held = isJumpGliding
          ? max(bounds.lowerBound, bounds.upperBound - abs(jumpGlide?.distance ?? 0))
          : bounds.upperBound
        scrollTrace?.expectOffsetChange("hold")
        moveOffset(to: held)
        UIView.performWithoutAnimation { collectionView.layoutIfNeeded() }
      } else if anchor.stableID == nil, abs(collectionView.contentOffset.y - offsetBefore) > 0.01 {
        scrollTrace?.expectOffsetChange("hold")
        moveOffset(to: offsetBefore)
      }
      anchorAdjustment = 0
    } else if anchor.layoutReady, anchorMeasured, (behavior.mode == .browsing || isUserScrolling), !isStartingReveal, revealGlide == nil {
      // Moving to the compensated offset mounts the rows just above or below
      // the reading anchor that were still at 44 pt estimates during the
      // initial layout pass. Converge before evaluating scroll behavior so
      // viewport.contentHeight and anchorAdjustment reflect measured heights.
      UIView.performWithoutAnimation {
        for _ in 0..<64 {
          guard let resolved = anchor.resolved(using: layoutMinY(forStableID:)) else { break }
          let delta = resolved.currentMinY - resolved.minY
          let upper = isUserScrolling ? max(offsetBefore, contentOffsetBounds.upperBound) : contentOffsetBounds.upperBound
          let held = min(
            max(contentOffsetBounds.lowerBound, offsetBefore + delta),
            upper
          )
          if abs(collectionView.contentOffset.y - held) > 0.01 {
            scrollTrace?.expectOffsetChange("prepend")
            moveOffset(to: held)
          }
          guard hasViewportGeometry else { break }
          collectionView.layoutIfNeeded()
          guard let nextResolved = anchor.resolved(using: layoutMinY(forStableID:)) else { break }
          let nextDelta = nextResolved.currentMinY - nextResolved.minY
          anchorDelta = nextDelta
          let nextUpper = isUserScrolling ? max(offsetBefore, contentOffsetBounds.upperBound) : contentOffsetBounds.upperBound
          let nextHeld = min(
            max(contentOffsetBounds.lowerBound, offsetBefore + nextDelta),
            nextUpper
          )
          if abs(collectionView.contentOffset.y - nextHeld) <= 0.5 {
            if abs(collectionView.contentOffset.y - nextHeld) > 0.01 {
              scrollTrace?.expectOffsetChange("prepend")
              moveOffset(to: nextHeld)
            }
            break
          }
        }
      }
      anchorAdjustment = anchorDelta
      if abs(collectionView.contentOffset.y - offsetBefore) > 0.01 {
        scrollTrace?.expectOffsetChange("hold")
        moveOffset(to: offsetBefore)
      }
    } else if anchor.layoutReady, anchorMeasured, behavior.mode == .browsing || isUserScrolling,
              abs(collectionView.contentOffset.y - offsetBefore) > 0.01 {
      // UIKit's own shift during the update (many rows landing after time
      // away) is undone first; the anchor's delta then moves the reader.
      scrollTrace?.expectOffsetChange("hold")
      moveOffset(to: offsetBefore)
    } else if anchor.layoutReady, !anchorMeasured, (behavior.mode == .browsing || isUserScrolling), !isStartingReveal, revealGlide == nil {
      let upper = isUserScrolling ? max(offsetBefore, contentOffsetBounds.upperBound) : contentOffsetBounds.upperBound
      let held = evictedFromTop
        ? contentOffsetBounds.lowerBound
        : min(max(contentOffsetBounds.lowerBound, offsetBefore), upper)
      if abs(collectionView.contentOffset.y - held) > 0.01 {
        scrollTrace?.expectOffsetChange("hold")
        moveOffset(to: held)
      }
      if hasViewportGeometry {
        collectionView.layoutIfNeeded()
      }
    }
    // New rows start at no height, so measure what they will grow to: more
    // than a screen at once lands, like any catch-up.
    if appliedGrowth > collectionView.bounds.height, hasViewportGeometry { landArrivals() }
    appliedGrowth = 0
    let grew = collectionView.contentSize.height > contentHeightBefore + 0.5
    // More than a screen at once (one turn's long reply after time away)
    // lands like many rows do.
    if tailGrew, !isRepaint, hasLaidOutContent, !becameLayoutReady, !isStartingReveal,
       collectionView.contentSize.height - contentHeightBefore - max(0, anchorDelta) > collectionView.bounds.height {
      landArrivals()
    }
    // A repaint of the same content is not an arrival, unless it grew.
    if isUserScrolling, appended && !isRepaint || grew { contentArrivedDuringDrag = true }
    if anchor.layoutReady, behavior.mode == .following, !isStartingReveal, !isUserScrolling {
      closeTopGap()
      settleShrunkEnd()
    }
    // The move applied right after measures the promotion's net change.
    if isApplyingPromotionInPlace { return }
    handleBehavior(.contentChanged(
      anchorDelta: anchorAdjustment,
      appended: appended,
      viewport: viewport,
      layoutReady: anchor.layoutReady
    ))
    if anchor.layoutReady, anchorMeasured, (behavior.mode == .browsing || isUserScrolling), !isStartingReveal, revealGlide == nil,
       let resolved = anchor.resolved(using: layoutMinY(forStableID:)) {
      prependLayoutAnchor = (resolved.stableID, resolved.currentMinY, resolved.currentMinY - collectionView.contentOffset.y)
    } else if (behavior.mode == .browsing || isUserScrolling), !isStartingReveal, revealGlide == nil {
      captureBrowsingLayoutAnchor(stableID: anchor.resolved(using: layoutMinY(forStableID:))?.stableID ?? anchor.stableID)
    }
    // Report the compensated layout. Self-sizing during apply can already
    // have moved a reader at the bottom; a following reader whose end grew
    // needs the follower even if a glide had them short of the bottom. A
    // reader partway through history keeps the row anchor.
    let unfollowedAtRest = behavior.mode == .following && !isUserScrolling && !springActive && growths.isEmpty
      && abs(collectionView.contentOffset.y - contentOffsetBounds.upperBound) > 0.5
    if !isStartingReveal, revealGlide == nil,
       becameLayoutReady || anchor.followedBottom || behavior.mode == .following && (grew || !anchorMeasured) || unfollowedAtRest {
      reportLayoutChanged()
    } else if hasLaidOutContent, layoutMetricsChanged(viewport) {
      lastLayoutViewport = viewport
    }
  }
}
