import UIKit

extension TranscriptListViewController {
  private func activeBrowsingAnchorStableID() -> String? {
    if let applying = applyingAnchor {
      if applyingPrefersTailAnchor {
        for candidate in applying.tailCandidates where dataSource.indexPath(for: .message(candidate.stableID)) != nil {
          return candidate.stableID
        }
      }
      if let stableID = applying.stableID, dataSource.indexPath(for: .message(stableID)) != nil {
        return stableID
      }
      for candidate in applying.fallbacks where dataSource.indexPath(for: .message(candidate.stableID)) != nil {
        return candidate.stableID
      }
    }
    guard behavior.mode == .browsing || isUserScrolling else { return nil }
    if let stableID = prependLayoutAnchor?.stableID, !isUserScrolling, dataSource.indexPath(for: .message(stableID)) != nil {
      return stableID
    }
    return readingStableID()
  }

  /// Whether a row lies above what has to stay fixed on screen: above the
  /// viewport when following (or above the tail anchor when holding a
  /// pre-tail update), or above the reading anchor row when browsing.
  func isAboveReadingAnchor(item: ItemID? = nil, _ frame: CGRect) -> Bool {
    guard behavior.mode == .browsing || applyingPrefersTailAnchor || isUserScrolling else {
      return frame.maxY <= collectionView.contentOffset.y
    }
    if let anchorID = activeBrowsingAnchorStableID() {
      if let item,
         let itemIndexPath = dataSource.indexPath(for: item),
         let anchorIndexPath = dataSource.indexPath(for: .message(anchorID)) {
        return itemIndexPath < anchorIndexPath
      }
      if let anchorMinY = layoutMinY(forStableID: anchorID) {
        return frame.minY < anchorMinY - 0.5
      }
    }
    guard behavior.mode == .browsing || isUserScrolling else {
      return frame.maxY <= collectionView.contentOffset.y
    }
    let readingTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top + 44
    return frame.maxY <= readingTop
  }


  func layoutMetricsChanged(_ viewport: TranscriptScrollBehavior.Viewport) -> Bool {
    guard let previous = lastLayoutViewport else { return true }
    return previous.contentHeight != viewport.contentHeight
      || previous.visibleHeight != viewport.visibleHeight
      || previous.trailingSpace != viewport.trailingSpace
  }

  /// Snapshot applications may race ahead of the controller's first non-zero
  /// layout. Only a real layout with queryable entry attributes can enable
  /// compensation and scrolling; that moment is also the session's first
  /// content frame.
  func establishContentLayoutIfNeeded() -> Bool {
    guard !hasLaidOutContent,
          collectionView.bounds.width > 0,
          collectionView.bounds.height > 0,
          configuration.entries.contains(where: { layoutMinY(for: $0.id) != nil })
    else { return false }
    hasLaidOutContent = true
    arrivalsGlideAfter = CACurrentMediaTime() + BottomSpring.openingSettle
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.note("first-frame", [:]) }
    LabMarks.mark("session_first_frame", sessionID: configuration.sessionID)
    LabMarks.mark("session_layout_done", sessionID: configuration.sessionID)
    DispatchQueue.main.async { [weak self] in
      self?.send(.firstContentFrameRendered)
    }
    return true
  }

  func reportLayoutChanged() {
    let viewport = viewport
    lastLayoutViewport = viewport
    handleBehavior(.layoutChanged(viewport))
  }

  func visibleCell(for item: ItemID) -> UICollectionViewCell? {
    dataSource.indexPath(for: item).flatMap(collectionView.cellForItem(at:))
  }

  func layoutFrame(at indexPath: IndexPath) -> CGRect? {
    collectionView.collectionViewLayout.layoutAttributesForItem(at: indexPath)?.frame
  }

  func layoutFrame(for item: ItemID) -> CGRect? {
    dataSource.indexPath(for: item).flatMap(layoutFrame(at:))
  }

  func layoutMinY(for entryID: String) -> CGFloat? {
    entryStableIDs[entryID].flatMap(layoutMinY(forStableID:))
  }

  func layoutMinY(forStableID stableID: String) -> CGFloat? {
    layoutFrame(for: .message(stableID))?.minY
  }

  func captureBrowsingLayoutAnchor(stableID: String? = nil) {
    guard behavior.mode == .browsing || isUserScrolling, !isStartingReveal, revealGlide == nil,
          let id = stableID ?? readingStableID(),
          let minY = layoutMinY(forStableID: id) else {
      prependLayoutAnchor = nil
      return
    }
    prependLayoutAnchor = (id, minY, minY - collectionView.contentOffset.y)
  }

  func stabilizePrependLayoutAnchorToConvergence() {
    let offsetBeforeStabilize = collectionView.contentOffset.y
    stabilizePrependLayoutAnchor()
    if !isStabilizingPrependAnchor, abs(collectionView.contentOffset.y - offsetBeforeStabilize) > 0.01 {
      isStabilizingPrependAnchor = true
      defer { isStabilizingPrependAnchor = false }
      UIView.performWithoutAnimation {
        for _ in 0..<8 {
          let before = collectionView.contentOffset.y
          collectionView.layoutIfNeeded()
          stabilizePrependLayoutAnchor()
          if abs(collectionView.contentOffset.y - before) <= 0.01 { break }
        }
      }
    }
    if !isApplyingSnapshot, !isAnimatingDisclosure, !isExecutingCommands,
       behavior.mode == .browsing || isUserScrolling, revealGlide == nil, !isScrollingToTop, keyboardMove == nil,
       isUserScrolling || abs(collectionView.contentOffset.y - offsetBeforeStabilize) > 0.01 || prependLayoutAnchor == nil {
      captureBrowsingLayoutAnchor()
    }
  }

  func stabilizePrependLayoutAnchor() {
    guard !isApplyingSnapshot, !isAnimatingDisclosure, !isExecutingCommands,
          behavior.mode == .browsing || isUserScrolling, revealGlide == nil, !isScrollingToTop, keyboardMove == nil,
          var anchor = prependLayoutAnchor,
          let currentMinY = layoutMinY(forStableID: anchor.stableID),
          abs(currentMinY - anchor.minY) > 0.01 else { return }
    let currentScreenY = currentMinY - collectionView.contentOffset.y
    let delta = currentScreenY - anchor.screenY
    anchor.minY = currentMinY
    if abs(delta) > 0.01 {
      scrollTrace?.expectOffsetChange("prepend-self-size")
      handleBehavior(.viewportRode(by: delta))
      adjustOffsetWithoutAnimation(by: delta, pastTheEnd: behavior.mode == .following || isUserScrolling)
      anchor.screenY = currentMinY - collectionView.contentOffset.y
    }
    prependLayoutAnchor = anchor
  }


  /// The row a browsing reader reads: the first visible one showing more
  /// than a sliver (44 pt) below the header, else the first visible.
  func readingStableID() -> String? {
    let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    let readingTop = visibleTop + 44
    let visibleEntries = collectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath -> (stableID: String, frame: CGRect)? in
      guard case let .message(stableID)? = self.dataSource.itemIdentifier(for: indexPath),
            case .entry? = self.messageRowsByStableID[stableID],
            let frame = self.layoutFrame(for: .message(stableID)) else { return nil }
      return (stableID, frame)
    }
    // When a row starts above the header and its bottom tail hangs into the
    // top of the viewport while a next row starts on screen below it, prefer
    // that next visible row: its minY holds both its own top and the upper
    // row's bottom stationary while letting the upper row grow upward.
    if let first = visibleEntries.first(where: { $0.frame.maxY > readingTop }) {
      if first.frame.minY < visibleTop - 0.5,
         let below = visibleEntries.first(where: { $0.frame.minY >= visibleTop - 0.5 && $0.frame.maxY > readingTop }) {
        return below.stableID
      }
      return first.stableID
    }
    return visibleEntries.first?.stableID
  }

  func firstVisibleStableID() -> String? {
    collectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath -> String? in
      guard case let .message(stableID)? = dataSource.itemIdentifier(for: indexPath),
            case .entry? = messageRowsByStableID[stableID] else { return nil }
      return stableID
    }.first
  }
}
