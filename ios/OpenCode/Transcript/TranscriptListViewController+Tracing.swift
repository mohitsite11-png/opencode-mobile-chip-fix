import QuartzCore
import UIKit

extension TranscriptListViewController {
  func traceTopEdgeIfNeeded() {
#if DEBUG
    guard !didTraceTopEdge,
          ProcessInfo.processInfo.arguments.contains("-lab-safe-area-trace") else { return }
    didTraceTopEdge = true
    NSLog(
      "[TranscriptTopEdge] enabled=%@ bounds=%@ safe=%@ additional=%@ windowSafe=%@ contentInset=%@ adjusted=%@ style=%@ hidden=%@",
      String(describing: top), NSCoder.string(for: collectionView.bounds),
      NSCoder.string(for: collectionView.safeAreaInsets), NSCoder.string(for: additionalSafeAreaInsets),
      NSCoder.string(for: view.window?.safeAreaInsets ?? .zero), NSCoder.string(for: collectionView.contentInset),
      NSCoder.string(for: collectionView.adjustedContentInset), String(describing: collectionView.topEdgeEffect.style),
      collectionView.topEdgeEffect.isHidden.description
    )
#endif
  }


#if DEBUG
  /// `-lab-working-trace`: the last row on screen through the finale and
  /// the handoff (see `WorkingHandoffTrace`).
  func beginWorkingHandoffTrace() {
    WorkingHandoffTrace.shared.start(sessionID: configuration.sessionID) { [weak self] in
      guard let self, let window = view.window, let last = dataSource.snapshot().itemIdentifiers.last,
            let cell = visibleCell(for: last), let top = PromotionTrace.screen(cell.layer, in: window.layer) else { return nil }
      let height = (cell.layer.presentation() ?? cell.layer).bounds.height
      return (last == .working, top.y, height, (collectionView.layer.presentation() ?? collectionView.layer).bounds.minY)
    }
  }

  /// `-lab-promotion-trace`: the promoted message's bubble and Working on
  /// screen, every frame from the rest pose before the update until it has
  /// settled, posted as one `promotion_trace` lab mark.
  func beginPromotionTrace(from old: [ItemID], to new: [ItemID]) {
    guard PromotionTrace.isEnabled, let oldWorking = old.firstIndex(of: .working),
          let newWorking = new.firstIndex(of: .working) else { return }
    let below = Set(old[(oldWorking + 1)...])
    guard let promoted = new[..<newWorking].first(where: below.contains) else { return }
    // A time stamp the promotion brings over the message is centred, clear of
    // the trailing label: the row the label could reach is the one above it.
    let above = new.firstIndex(of: promoted).flatMap { index in
      new[..<index].last { item in
        guard case let .message(stableID) = item, case let .entry(entry, _, _)? = messageRowsByStableID[stableID] else { return true }
        return !TranscriptTimeStamps.isStamp(entry)
      }
    }
    let trace = PromotionTrace(sessionID: configuration.sessionID) { [weak self] in
      guard let self, let window = view.window else { return nil }
      let cell = visibleCell(for: promoted)
      // Content the update made isn't drawn before its first commit: its
      // model values (where it ends up) were never on screen.
      let bubble = cell?.contentView.anySendLandingMarker.flatMap { $0.layer.presentation() == nil ? nil : $0 }
      let surfaces = bubble.flatMap { cell?.contentView.sendLandingMarker(itemID: $0.itemID + SendLandingProbe.surfacesSuffix) }
      let working = visibleCell(for: .working)
      // Not drawn yet before its first commit: no presentation.
      let picture = morphSnapshots[promoted].flatMap { $0.layer.presentation()?.opacity }
      let label = morphLabels[promoted].flatMap { view -> PromotionTrace.Point? in
        guard view.layer.presentation() != nil, let point = PromotionTrace.screen(view.layer, in: window.layer) else { return nil }
        return (point.y, point.alpha * (morphLabelShown[promoted] ?? 1))
      }
      // The bottom of what the row above draws (its bubble overhangs its
      // cell in a run), where the label must never reach.
      let rowAbove = above.flatMap { visibleCell(for: $0) }.flatMap { cell -> CGFloat? in
        if let bubble = cell.contentView.anySendLandingMarker {
          return PromotionTrace.screen(bubble.layer, in: window.layer).map { $0.y + bubble.bounds.height }
        }
        return PromotionTrace.screen(cell.layer, in: window.layer).map { $0.y + (cell.layer.presentation() ?? cell.layer).bounds.height }
      }
      return PromotionTrace.Sample(
        bubble: bubble.flatMap { PromotionTrace.screen($0.layer, in: window.layer) },
        working: working.flatMap { PromotionTrace.screen($0.layer, in: window.layer) },
        offset: (collectionView.layer.presentation() ?? collectionView.layer).bounds.minY,
        row: cell.flatMap { PromotionTrace.screen($0.layer, in: window.layer) },
        surfaces: surfaces.flatMap { PromotionTrace.screen($0.layer, in: window.layer) },
        picture: picture.map { CGFloat($0) },
        label: label,
        rowAboveBottom: rowAbove
      )
    }
    promotionTraces = promotionTraces.suffix(3) + [trace]
    trace.start()
  }
#endif


#if DEBUG
  /// The lab's Replay Reveal: the newest agent's message reveals again.
  @objc func replayAgentReveal() {
    var snapshot = dataSource.snapshot()
    for item in snapshot.itemIdentifiers.reversed() {
      guard case let .message(stableID) = item,
            let message = messageRowsByStableID[stableID].flatMap(Self.userMessage),
            message.isFromAgent else { continue }
      agentReveal.replay(message.id, at: AnimationTimeScale.shared.referenceNow())
      let anchor = capturePositionAnchor()
      snapshot.reloadItems([item])
      apply(snapshot, animatingDifferences: false, anchor: anchor, appended: false)
      return
    }
  }
#endif


#if DEBUG
  func recordSnapshotLabMark(_ snapshot: NSDiffableDataSourceSnapshot<Section, ItemID>) {
    guard LabMarks.isEnabled else { return }
    // A promotion's in-place half is reported with its move, as one update.
    if holdsSnapshotMark {
      heldReconfigured += snapshot.reconfiguredItemIdentifiers + snapshot.reloadedItemIdentifiers
      return
    }
    let carried = heldReconfigured
    heldReconfigured = []
    func messageIDs(_ items: [ItemID]) -> [String] {
      items.compactMap { if case let .message(id) = $0 { id } else { nil } }
    }
    let ids = messageIDs(snapshot.itemIdentifiers)
    let previousIDs = snapshotTrace.previous
    let change = snapshotTrace.record(sessionID: configuration.sessionID, ids: ids, now: Date().timeIntervalSince1970)
    let rows = ids.compactMap { id -> [String: String]? in
      switch messageRowsByStableID[id] {
      case let .entry(entry, _, _):
        guard let promptID = entry.userMessageID else { return nil }
        return ["promptID": promptID, "rowID": id, "entryID": entry.id, "phase": "delivered"]
      case let .queued(input, _) where !input.isCompaction:
        return ["promptID": input.id, "rowID": id, "entryID": input.id, "phase": "pending"]
      default: return nil
      }
    }
    // Every row in order, with Working as "·working", for order checks.
    let order = snapshot.itemIdentifiers.compactMap { item -> String? in
      switch item {
      case let .message(id): id
      case .working: "·working"
      case .history, .empty, .newDivider: nil
      }
    }
    LabMarks.transcriptSnapshot(
      sessionID: configuration.sessionID, ids: ids, vanished: change.vanished, reappeared: change.reappeared,
      rows: rows, inserted: ids.filter { !previousIDs.contains($0) },
      reconfigured: messageIDs(snapshot.reconfiguredItemIdentifiers + carried), reloaded: messageIDs(snapshot.reloadedItemIdentifiers),
      order: order
    )
  }
#endif


#if DEBUG
  /// Rows with a morph still running, by stable ID, for tests.
  var morphingRowsForTesting: Set<String> {
    Set(activeMorphs.keys.compactMap { if case let .message(id) = $0 { id } else { nil } })
  }
  /// Rows whose change waits for a morph to land.
  var deferredRowsForTesting: Set<String> {
    Set(deferredReconfigure.compactMap { if case let .message(id) = $0 { id } else { nil } })
  }
#endif


  /// `-lab-motion-trace` and `MotionWatch`: the rows on screen and the motions running now.
  var motionProbe: TranscriptMotionTrace.Probe? {
    guard isViewLoaded, view.window != nil else { return nil }
    let rows = collectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath -> TranscriptMotionTrace.Row? in
      guard let item = dataSource.itemIdentifier(for: indexPath), let cell = collectionView.cellForItem(at: indexPath) else { return nil }
      var key: String?
      if case let .message(stableID) = item {
        switch messageRowsByStableID[stableID] {
        case let .entry(entry, _, _)?: key = entry.userMessageID
        case let .queued(input, _)?: key = input.id
        case nil: break
        }
      }
      return TranscriptMotionTrace.Row(id: Self.traceID(item), kind: rowKind(of: item, in: messageRowsByStableID), key: key, cell: cell)
    }
    // Cells UIKit is still animating out after their rows left.
    let visible = Set(collectionView.visibleCells.map(ObjectIdentifier.init))
    let leaving = collectionView.subviews.compactMap { $0 as? UICollectionViewCell }
      .filter { !visible.contains(ObjectIdentifier($0)) && !$0.isHidden && $0.alpha > 0 && !($0.layer.animationKeys() ?? []).isEmpty }
      .map { TranscriptMotionTrace.Row(id: "leaving", kind: "leaving", key: nil, cell: $0) }
    let now = AnimationTimeScale.shared.now()
    var motions: [String] = []
    if let kind = bottomSpring?.kind { motions.append(kind.rawValue) }
    if !growths.isEmpty { motions.append("grow") }
    if !sendFlights.isEmpty { motions.append("flight") }
    if isAnimatingDisclosure { motions.append("disclosure") }
    if isPromoting { motions.append("promotion") }
    if borrowedDrag.isActive { motions.append("drag") }
    if now < keyboardMotionEnds { motions.append("keyboard") }
    // Riding the composer's own animation to a new height (`BottomChrome`).
    if keyboardMove == nil, abs(targetComposerHeight - composerHeight) > 0.5 { motions.append("chrome") }
    if !demotedCells.isEmpty { motions.append("demote") }
    if now < topGapClosesAt { motions.append("top-close") }
    if revealGlide != nil { motions.append("reveal") }
    if dividerMotion != nil { motions.append("divider") }

    let phase = !hasLaidOutContent ? "opening" : CACurrentMediaTime() < arrivalsGlideAfter ? "settle" : "live"
    return TranscriptMotionTrace.Probe(
      sessionID: configuration.sessionID, scrollView: collectionView, rows: rows + leaving, motions: motions,
      phase: phase, reduceMotion: reduceMotion, browsing: behavior.mode == .browsing, trailingSpace: trailingSpace,
      composerTop: scrollEdgeBridge.composerTopView?.superview
    )
  }

  var traceProbe: TranscriptScrollTrace.Probe {
    // Drift is measured on the row being read, as reloads hold it.
    let anchorID = behavior.mode == .browsing ? (prependLayoutAnchor?.stableID ?? readingStableID()) : firstVisibleStableID()
    return TranscriptScrollTrace.Probe(
      anchorID: anchorID,
      minY: { [weak self] in self?.layoutMinY(forStableID: $0) },
      isFollowing: behavior.mode == .following,
      trailingSpace: trailingSpace,
      isExempt: reduceMotion || !hasLaidOutContent || (behavior.mode == .following && CACurrentMediaTime() < arrivalsGlideAfter)
        || AnimationTimeScale.shared.now() < keyboardMotionEnds,
      tailID: traceTailID(),
      visibleIDs: collectionView.indexPathsForVisibleItems.compactMap(dataSource.itemIdentifier(for:)).map(Self.traceID),
      maskedRows: collectionView.visibleCells.filter { ($0 as? TranscriptHostingCell)?.hasGrowthMask == true }.count,
      textArrivals: textReveal.grownArrivals,
      itemMinY: { [weak self] id in
        guard let self, let item = Self.traceItem(id) else { return nil }
        // Where it's drawn: inside a UIKit animation (a promotion's move)
        // the layout frame is already the target while the row glides.
        if let cell = visibleCell(for: item),
           !(cell.layer.animationKeys() ?? []).isEmpty,
           let drawn = cell.layer.presentation() {
          return drawn.frame.minY
        }
        return layoutFrame(for: item)?.minY
      }
    )
  }

  func traceTailID() -> String? {
    let composerTop = collectionView.contentOffset.y + collectionView.bounds.height
      - (collectionView.adjustedContentInset.bottom - trailingSpace)
    let last = collectionView.indexPathsForVisibleItems.sorted().last { indexPath in
      guard let frame = layoutFrame(at: indexPath) else { return false }
      return frame.minY < composerTop - 1
    }
    return last.flatMap(dataSource.itemIdentifier(for:)).map(Self.traceID)
  }

  static func traceID(_ item: ItemID) -> String {
    switch item {
    case .history: "history"
    case .empty: "empty"
    case .working: "working"
    case .newDivider: "new"
    case let .message(id): id
    }
  }

  static func traceItem(_ id: String) -> ItemID? {
    switch id {
    case "history": .history
    case "empty": .empty
    case "working": .working
    case "new": .newDivider
    default: .message(id)
    }
  }

  /// A row on screen taking a new height at once, and why: the motion audit
  /// prints these beside the rows that jumped.
  func traceLanding(_ item: ItemID, from: CGFloat?, to: CGFloat, frame: CGRect, _ reason: String) {
    guard TranscriptMotionTrace.isActive, let from, abs(to - from) > 4,
          frame.intersects(collectionView.bounds) else { return }
    TranscriptMotionTrace.shared.note("land", ["id": String(format: "%@ %.1f→%.1f %@", Self.traceID(item), from, to, reason)])
  }
}
