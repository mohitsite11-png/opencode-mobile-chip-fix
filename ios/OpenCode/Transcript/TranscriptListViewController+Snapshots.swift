import QuartzCore
import UIKit

extension TranscriptListViewController {
  private func applyInPlaceTailAssistantMarkdown(
    from configuration: Configuration,
    previousConfiguration: Configuration
  ) -> Bool {
    guard hasLaidOutContent,
          !isPromoting,
          activeMorphs.isEmpty,
          sendFlights.isEmpty,
          !TranscriptMotionTrace.isActive,
          configuration.newMessages == nil || configuration.newMessages?.generation == landedNewMessages,
          let (entryID, newEntry) = configuration.differsOnlyInTailAssistantMarkdown(from: previousConfiguration)
    else { return false }
    let stableID = entryStableIDs[entryID] ?? entryID
    let tailItem = ItemID.message(stableID)
    guard messageRowsByStableID[stableID] != nil else { return false }
    var snapshot = dataSource.snapshot()
    guard snapshot.indexOfItem(tailItem) != nil else { return false }
    let anchor = capturePositionAnchor()
    messageRowsByStableID[stableID] = .entry(newEntry, failure: nil, note: nil)
    runResizedItems = []
    snapshot.reconfigureItems([tailItem])
    scheduleIdleRepaint(of: [tailItem])
    LabMarks.streamingMark("snapshot_apply", sessionID: configuration.sessionID, values: [
      "changed": 1,
      "inserted": 0,
      "removed": 0,
    ])
    if CACurrentMediaTime() < arrivalsGlideAfter {
      arrivalsGlideAfter = CACurrentMediaTime()
    }
    if let scrollTrace {
      scrollTrace.noteArrival("~" + rowKind(of: tailItem, in: messageRowsByStableID))
    }
    enteringItems = []
    removedHeights = [:]
    apply(snapshot, animatingDifferences: false, anchor: anchor, appended: false)
    checkNewMessagesPassed()
    return true
  }

  func applySnapshot(
    from configuration: Configuration,
    previousConfiguration: Configuration?,
    isInitial: Bool
  ) {
    // A divider's decision lasts as long as its mark: a later visit decides again.
    if configuration.newMessages == nil {
      newMessagesDecision = nil
      decidesNewMessagesWhenShown = false
    }
    if configuration.isLoading, configuration.entries.isEmpty, emptyLoadingSince == nil {
      emptyLoadingSince = AnimationTimeScale.shared.referenceNow()
      LabMarks.mark("session_loading_started", sessionID: configuration.sessionID)
    }
    if !isInitial, let previousConfiguration,
       applyInPlaceTailAssistantMarkdown(from: configuration, previousConfiguration: previousConfiguration) {
      return
    }
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.willChange() }
#if DEBUG
    if WorkingHandoffTrace.isEnabled, configuration.working?.finaleStartedAt != nil, previousConfiguration?.working?.finaleStartedAt == nil {
      beginWorkingHandoffTrace()
    }
#endif
    let previousEntries = previousConfiguration?.entries ?? []
    let oldItemIDs = Set(previousEntries.flatMap(\.itemIDs))
    let oldMessageRowsByStableID = messageRowsByStableID
    let oldRowPropsByStableID = rowPropsByStableID
    let oldUserRunsByStableID = userRunsByStableID
    // A morphing row whose only change is its place lower in a run (its
    // bottom edge or corners): nothing moves above its surfaces, so its
    // morph runs on through the reconfigure.
    let keepsItsMorph = { [unowned self] (item: ItemID) -> Bool in
      guard activeMorphs[item] != nil, case let .message(stableID) = item,
            oldMessageRowsByStableID[stableID] == messageRowsByStableID[stableID] else { return false }
      return (oldUserRunsByStableID[stableID] ?? .alone).joinsAbove == (userRunsByStableID[stableID] ?? .alone).joinsAbove
    }
    let oldOrder = dataSource.snapshot().itemIdentifiers
    let oldItems = Set(oldOrder)
    let anchor = capturePositionAnchor()
    let identityPlan = TranscriptRowIdentityPlan.make(
      previousEntries: previousEntries,
      previousQueued: previousConfiguration?.queuedInputs ?? [],
      previousEntryStableIDs: entryStableIDs,
      previousQueuedStableIDs: queuedStableIDs,
      entries: configuration.entries,
      queued: configuration.queuedInputs
    )
    entryStableIDs = identityPlan.entryStableIDs
    queuedStableIDs = identityPlan.queuedStableIDs
    let built = buildSnapshotItems(from: configuration, supersededQueuedIDs: identityPlan.supersededQueuedIDs)
    let queuedItems = built.queuedItems
    let items = holdingDivider(in: built.items, oldOrder: oldOrder, configuration: configuration, isInitial: isInitial)

    var snapshot = NSDiffableDataSourceSnapshot<Section, ItemID>()
    snapshot.appendSections([.transcript])
    snapshot.appendItems(items)
    let changedItems = items.filter { item in
      guard oldItems.contains(item) else { return false }
      switch item {
      case let .message(stableID):
        // A row joining or leaving a run redraws its label, insets and corners.
        return oldMessageRowsByStableID[stableID] != messageRowsByStableID[stableID]
          || oldUserRunsByStableID[stableID] != userRunsByStableID[stableID]
          || oldRowPropsByStableID[stableID] != rowPropsByStableID[stableID]
      case .history:
        return previousConfiguration?.isLoadingEarlier != configuration.isLoadingEarlier
          || previousConfiguration?.earlierHistoryError != configuration.earlierHistoryError
      case .working:
        return previousConfiguration?.hasPendingRequests != configuration.hasPendingRequests
          || previousConfiguration?.working != configuration.working
          || previousConfiguration?.showsMoveToBackground != configuration.showsMoveToBackground
      case .empty:
        return previousConfiguration?.isLoading != configuration.isLoading
          || previousConfiguration?.showsEmptyState != configuration.showsEmptyState
      case .newDivider:
        return false
      }
    }
    // A hosted SwiftUI image can acquire a valid accessibility frame while
    // its old, text-only UICollectionView cell still paints an empty surface.
    // Reload only when the tool's image set changes; high-frequency streamed
    // text keeps the cheaper reconfigure path and its stable scroll identity.
    func toolImageIDs(in row: MessageRow?) -> [String] {
      guard case let .entry(entry, _, _) = row else { return [] }
      return entry.toolImageAttachments.map(\.id)
    }
    let reloadedItems = changedItems.filter { item in
      guard case let .message(stableID) = item else { return false }
      return toolImageIDs(in: oldMessageRowsByStableID[stableID]) != toolImageIDs(in: messageRowsByStableID[stableID])
    }
    let reconfiguredItems = changedItems.filter { !reloadedItems.contains($0) }
    runResizedItems = Set(changedItems.filter { item in
      guard case let .message(stableID) = item else { return false }
      return oldMessageRowsByStableID[stableID] == messageRowsByStableID[stableID]
        && oldUserRunsByStableID[stableID] != userRunsByStableID[stableID]
    })
    snapshot.reloadItems(reloadedItems)
    snapshot.reconfigureItems(reconfiguredItems)
    scheduleIdleRepaint(of: reconfiguredItems.filter { item in
      guard case let .message(stableID) = item else { return false }
      var oldProps = oldRowPropsByStableID[stableID] ?? RowProps()
      var newProps = rowPropsByStableID[stableID] ?? RowProps()
      oldProps.isGrowing = false
      newProps.isGrowing = false
      // Menu availability has no painted content to refresh. Reloading every
      // user row when a run starts discards its measured height mid-send glide.
      oldProps.canEditMessage = false
      newProps.canEditMessage = false
      return oldMessageRowsByStableID[stableID] != messageRowsByStableID[stableID]
        || oldUserRunsByStableID[stableID] != userRunsByStableID[stableID]
        || oldProps != newProps
    })
    let newItems = Set(items)
    let insertedRows = newItems.subtracting(oldItems)
    let removedRows = oldItems.subtracting(newItems)
    // A flight lands at once when its row leaves or becomes another kind of
    // row (accepted, moved to the queue, deleted): it flies into the row as
    // it was, and the row's own change must not draw under it.
    for item in Array(sendFlights.keys) {
      guard case let .message(stableID) = item else { continue }
      if removedRows.contains(item) || !Self.sameKind(oldMessageRowsByStableID[stableID], messageRowsByStableID[stableID]) {
        finishSendFlight(item)
      }
    }
    LabMarks.mark("snapshot_apply", sessionID: configuration.sessionID, values: [
      "changed": changedItems.count,
      "inserted": insertedRows.count,
      "removed": removedRows.count,
    ])

    let appendedEntry = TranscriptEntry.tail(of: configuration.entries).contains { entry in
      entry.itemIDs.contains { !oldItemIDs.contains($0) }
    }
    let appendedQueued = queuedItems.contains { !oldItems.contains($0) }
    let agentArrivals = recordAgentArrivals(
      items: items,
      inserted: insertedRows,
      oldItems: oldItems,
      isLive: !isInitial && previousConfiguration != nil && hasLaidOutContent && CACurrentMediaTime() >= arrivalsGlideAfter
    )
    // Many rows at once at the end (a refresh after time away, a reconnect,
    // a remembered session's snapshot catching up) are a catch-up, not
    // arrivals: a following reader lands on the new end instead of gliding
    // through rows that self-size as they pass.
    let insertedMessages = insertedRows.filter { if case .message = $0 { true } else { false } }
    // What arrived while the reader was away comes with the New divider. A
    // following reader who can watch slides up to it once; one who can't
    // (the first frame, the app in the background, Reduce Motion) is put
    // there. A browsing reader stays where they are.
    let landsOnNewMessages = configuration.newMessages.map { $0.generation != landedNewMessages } == true
      && newMessagesAnchor.map(items.contains) == true
    let keepsAnchor = anchor.stableID.map { newItems.contains(.message($0)) } ?? false
    // New in this update (inserted, or moved from an older mark), with the
    // reader watching.
    let reveals = landsOnNewMessages && !isInitial && hasLaidOutContent && keepsAnchor
      && previousConfiguration.map { $0.newMessages?.generation != configuration.newMessages?.generation } == true
      && behavior.mode == .following && !reduceMotion && isShowingToReader
      && !isUserScrolling
    // In the background the stream keeps bringing rows nobody sees: the
    // reader is put on the divider with each, and the mark counts as landed
    // only once they can see it.
    if landsOnNewMessages, isShowingToReader { landedNewMessages = configuration.newMessages?.generation }
    if reveals {
      stopBottomSpring()
      finishGrowths()
      handleBehavior(.revealBegan)
      isStartingReveal = true
    }
    defer { isStartingReveal = false }
    if insertedRows.contains(.history), let baseInset = topGapBaseInset {
      topGapBaseInset = nil
      topGapGeneration += 1
      collectionView.contentInset.top = baseInset
    }
    let endedLoading = !isInitial && previousConfiguration?.isLoading == true && !configuration.isLoading
    // The opening settle lands the first frame's own rows sizing themselves.
    // What an update brings after that frame (the refresh on returning: a
    // message that arrived while away, a reply still streaming) is new to
    // the reader and arrives like any other content; a catch-up still lands.
    if !isInitial, previousConfiguration != nil, !configuration.isLoading, !endedLoading,
       hasLaidOutContent, CACurrentMediaTime() < arrivalsGlideAfter,
       appendedEntry || appendedQueued || insertedRows.contains(.working)
        || isTailEntry(in: changedItems)
        || removedRows.contains(where: { visibleCell(for: $0) != nil }) {
      arrivalsGlideAfter = CACurrentMediaTime()
      if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.note("settle-ended", [:]) }
    }
    if !isInitial, !reveals,
       endedLoading
        || appendedEntry && insertedMessages.count > RowEntrance.maximumRows
        || anchor.stableID != nil && !keepsAnchor && !insertedMessages.isEmpty {
      landArrivals()
    }
    // Pending rows arrive (a mid-run send, Send Now) and promote with
    // motion; ordinary streaming stays an instant, stable update. An agent's
    // message fades in with its own reveal instead.
    // A steering send arrives under its flight from the composer, which the
    // list's own insertion animation would fight.
    let sentQueuedItem: ItemID? = previousConfiguration.flatMap { previous in
      guard previous.sendGeneration != configuration.sendGeneration, let itemID = configuration.sentItemID,
            let stableID = queuedStableIDs[itemID] else { return nil }
      return .message(stableID)
    }
    // A pending row arriving without a flight (another client's steer, one
    // read from the stream) grows in like any arrival for a following reader;
    // UIKit's insertion animation would land its height at once.
    let animatesQueued = !growsRows
      && queuedItems.contains { !oldItems.contains($0) && !agentArrivals.contains($0) && $0 != sentQueuedItem }
    // A steering message moved to the queue or deleted leaves with motion:
    // the rows after it close up, and one moved to the queue flies down
    // into the pill. A promotion keeps its row, so it isn't counted here.
    let leavingPending = isInitial ? [] : removedRows.compactMap { item -> (ItemID, OpenCodeQueuedInput)? in
      guard case let .message(stableID) = item, case let .queued(input, _)? = oldMessageRowsByStableID[stableID],
            !input.isCompaction, input.notice == nil else { return nil }
      return (item, input)
    }
    let promotesPastWorking = !isInitial && Self.promotesPastWorking(from: oldOrder, to: items)
    let animatingDifferences = !reduceMotion
      && (!identityPlan.promotedEntryIDs.isEmpty || promotesPastWorking || (!isInitial && animatesQueued) || !leavingPending.isEmpty)
    let promotes = promotesPastWorking && animatingDifferences && hasLaidOutContent
#if DEBUG
    if promotesPastWorking, hasLaidOutContent { LabMarks.mark("promotion_started", sessionID: configuration.sessionID) }
#endif
    // The promotion is the motion: rows growing in would tick on through
    // its spring, so they finish growing on it, from where they're drawn.
    var growingIntoPromotion: [ItemID: CGFloat] = [:]
    if promotes {
      promotionMotionUntil = AnimationTimeScale.shared.now() + PromotionMotion.duration * 1.5
      growingIntoPromotion = handGrowthsToPromotion()
    }
    // Rows that join the end of a transcript already on screen fade in: after
    // the last entry the reader already had (Working and pending messages
    // below them don't count). Not a session's first rows, a page of them,
    // rows UIKit already animates, or a sent message, which lands from the
    // composer.
    // A model switch lands above the message it applied to, which is already
    // on screen, so it isn't a tail arrival; it fades in all the same, on its
    // own slower fade, and doesn't keep the tail's rows from theirs.
    let switchArrivals: [ItemID] = {
      guard !isInitial, !reveals, !reduceMotion, !animatingDifferences, hasLaidOutContent,
            insertedRows.count <= RowEntrance.maximumRows, !insertedRows.contains(.history) else { return [] }
      return insertedRows.filter { item in
        guard case let .message(stableID) = item, case let .entry(entry, _, _)? = messageRowsByStableID[stableID] else { return false }
        if case .single(.modelSwitch) = entry { return true }
        // A time stamp joining a message already on screen (a steering
        // message delivered after midnight) settles in like a switch; one
        // that comes with its message arrives with it.
        guard TranscriptTimeStamps.isStamp(entry), let index = items.firstIndex(of: item), index + 1 < items.endIndex else { return false }
        return !insertedRows.contains(items[index + 1])
      }
    }()
    let tailArrivals: [ItemID] = {
      guard !isInitial, !reveals, !reduceMotion, !animatingDifferences, hasLaidOutContent,
            CACurrentMediaTime() >= arrivalsGlideAfter,
            let previousConfiguration, previousConfiguration.sendGeneration == configuration.sendGeneration,
            let lastKept = lastKeptEntryIndex(in: items, oldItems: oldItems) else { return [] }
      let arriving = insertedRows.subtracting(switchArrivals)
      let tail = items[(lastKept + 1)...].filter(arriving.contains)
      guard tail.count == arriving.count, tail.count <= RowEntrance.maximumRows,
            !tail.contains(where: { $0 == .history || $0 == .empty }) else { return [] }
      return tail
    }()
    if !reduceMotion, hasLaidOutContent {
      for (item, input) in leavingPending where configuration.queuedPillTexts[input.id] != nil {
        flyIntoQueuedPill(item)
      }
    }
    // Rows this update removes from the screen without an animation of
    // their own (the copy button as a new run's Working takes its place, a
    // compaction leaving the inbox, the earlier-history row once the first
    // window turns out to be the whole session) fade out where they were,
    // rather than vanishing in one frame; the rows around them close up.
    let leavingEmpty = !isInitial && previousConfiguration != nil
      && (removedRows.contains(.empty) || endedLoading && oldItems.contains(.empty))
      ? captureLeavingEmptySnapshot(wasLoading: previousConfiguration?.isLoading == true)
      : nil
    if previousConfiguration == nil || previousConfiguration?.isLoading != configuration.isLoading || removedRows.contains(.empty) {
      MarkHandoffTrace.record(
        "apply:init\(isInitial ? 1 : 0)prev\(previousConfiguration == nil ? 0 : 1)"
          + "load\(previousConfiguration?.isLoading == true ? 1 : 0)\(configuration.isLoading ? 1 : 0)"
          + "empty\(removedRows.contains(.empty) ? "-" : oldItems.contains(.empty) ? "=" : "0")rows\(items.count)cap\(leavingEmpty == nil ? 0 : 1)",
        in: view.window
      )
    }
    if !isInitial, previousConfiguration != nil, !reduceMotion, !animatingDifferences, hasLaidOutContent {
      // Working handing off to the reply's end has already become it.
      let handsOff = previousConfiguration?.working?.handsOffToCopy == true && configuration.working == nil
      fadeOut(removedRows.filter { item in
        !leavingPending.contains { $0.0 == item } && sendFlights[item] == nil && !(handsOff && item == .working)
      })
    }
    if reduceMotion, promotesPastWorking || !leavingPending.isEmpty, hasLaidOutContent {
      // Reduce Motion: the accepted message and Working trade places in a
      // cross-fade rather than a move.
      crossFadeList(forKey: "promotion")
    } else if reduceMotion, !isInitial, previousConfiguration != nil, hasLaidOutContent,
              removedRows.contains(where: { $0 != .empty && visibleCell(for: $0) != nil }) {
      // Reduce Motion: the rows around close up at once, so a row leaving
      // the screen cross-fades with them rather than vanishing.
      crossFadeList(forKey: "transcript.exit")
    }
    // Working handed off to the reply's copy button in its own row: the reply
    // end that replaces it is already drawn there, so it doesn't fade in.
    let handoff: Set<ItemID> = previousConfiguration?.working?.handsOffToCopy == true && configuration.working == nil
      ? Set(insertedRows.filter { item in
        guard case let .message(stableID) = item, case let .entry(entry, _, _)? = messageRowsByStableID[stableID] else { return false }
        if case .replyEnd = entry { return true }
        return false
      })
      : []
    let entrances = tailArrivals.filter { !agentArrivals.contains($0) && !handoff.contains($0) }
    let tailChanged = appendedEntry || appendedQueued || isTailEntry(in: changedItems)
      || insertedRows.contains(.working) || !tailArrivals.isEmpty || !switchArrivals.isEmpty
    // A following reader's new rows grow in (an agent's message too, under
    // its own reveal, and a row joining above the end, like a notice's
    // group); measured in this apply's layout. Many at once are a catch-up.
    if growsRows, !isInitial, !animatingDifferences, previousConfiguration?.sendGeneration == configuration.sendGeneration,
       insertedRows.count <= RowEntrance.maximumRows, !insertedRows.contains(.history), !insertedRows.contains(.empty) {
      if tailChanged || joinOnScreen(insertedRows, in: items) {
        enteringItems = insertedRows
      }
      removedHeights = closingHeights(oldOrder: oldOrder, newItems: items)
    }
    // The copy handoff is already drawn, but its links are genuinely new.
    // Give them the same spring/height ownership as asynchronously loaded images.
    if !isInitial, hasLaidOutContent, previousConfiguration?.isRunning == true {
      for item in insertedRows {
        guard case let .message(id) = item,
              case let .entry(.replyEnd(_, blocks), _, _)? = messageRowsByStableID[id],
              !linkPreviews.targets(in: blocks, entryID: id).isEmpty else { continue }
        linkPreviews.presentation(for: id).arrives = true
        revisedRows[item] = CACurrentMediaTime()
        enteringItems.insert(item)
      }
    }
    defer {
      enteringItems = []
      removedHeights = [:]
    }
    if let scrollTrace, !isInitial {
      let changes = insertedRows.map { "+" + rowKind(of: $0, in: messageRowsByStableID) }
        + removedRows.map { "-" + rowKind(of: $0, in: oldMessageRowsByStableID) }
        + reconfiguredItems.map { "~" + rowKind(of: $0, in: messageRowsByStableID) }
        + reloadedItems.map { "~" + rowKind(of: $0, in: messageRowsByStableID) + "(reload)" }
      if !changes.isEmpty { scrollTrace.noteArrival(Set(changes).sorted().joined(separator: " ")) }
    }
    let appended = !isInitial && (appendedEntry || appendedQueued || isTailEntry(in: reloadedItems))
    if TranscriptMotionTrace.isActive {
      TranscriptMotionTrace.shared.note("apply", [
        "i": insertedRows.map(Self.traceID).sorted(), "x": removedRows.map(Self.traceID).sorted(),
        "c": reconfiguredItems.map(Self.traceID), "rl": reloadedItems.map(Self.traceID),
        "a": animatingDifferences ? 1 : 0, "init": isInitial ? 1 : 0, "promote": promotes ? 1 : 0,
        "ent": entrances.map(Self.traceID), "order": items.map(Self.traceID),
      ])
    }
    if promotes {
      // One motion. UIKit draws a row that changes and moves in the same
      // update as two cells cross-fading, the old one sliding and the new
      // one already in place. So the promoted row first changes where it is
      // (SwiftUI lets its label go on `PromotionMotion`'s spring), then the
      // rows move on that same spring: the bubble's two motions add up to one.
      var inPlace = dataSource.snapshot()
      let current = Set(inPlace.itemIdentifiers)
      inPlace.reconfigureItems(reconfiguredItems.filter(current.contains))
      inPlace.reloadItems(reloadedItems.filter(current.contains))
      // Every row's change lands in this step, its place in a run included
      // (the accepted message joining the delivered run above Working, the
      // next waiting one taking the run's label): inside the row its insets,
      // corners and label move on `PromotionMotion`'s spring.
      let runChanged = reconfiguredItems.filter { item in
        guard case let .message(stableID) = item, current.contains(item) else { return false }
        return oldUserRunsByStableID[stableID] != userRunsByStableID[stableID]
      }
      let runsChange = !runChanged.isEmpty
      // Rows this update removes keep their content until the move.
      let rows = messageRowsByStableID
      messageRowsByStableID = rows.merging(oldMessageRowsByStableID.filter { removedRows.contains(.message($0.key)) }) { new, _ in new }
      let props = rowPropsByStableID
      rowPropsByStableID = props.merging(oldRowPropsByStableID.filter { removedRows.contains(.message($0.key)) }) { new, _ in new }
      let runs = userRunsByStableID
      userRunsByStableID = runs.merging(oldUserRunsByStableID.filter { removedRows.contains(.message($0.key)) }) { new, _ in new }
      // Pictures first, of the rows as drawn: a promotion overtaking one
      // still morphing starts from where its rows are on screen. Then the
      // running morphs land, except those that run on.
      let morphs = reduceMotion ? [] : prepareMorphs(
        for: reconfiguredItems.filter(current.contains), oldRows: oldMessageRowsByStableID, oldRuns: oldUserRunsByStableID
      )
      let morphed = Set(morphs.map(\.item))
      let kept = reduceMotion ? [] : Set(reconfiguredItems.filter { keepsItsMorph($0) && !morphed.contains($0) })
      finishMorphs(Set(reconfiguredItems).subtracting(kept))
      morphingItems = Set(morphs.map(\.item)).union(kept)
      keepsMorphs = kept
#if DEBUG
      holdsSnapshotMark = true
#endif
      isApplyingPromotionInPlace = true
      if runsChange || !growingIntoPromotion.isEmpty {
        // Rows sizing to their new place in a run (a run's edge moving as
        // the accepted message leaves one and joins another) move their
        // edges on the same spring, so the rows below ride the change.
        let held = settledHeights.filter { runChanged.contains($0.key) }.merging(growingIntoPromotion) { _, drawn in drawn }
        applyOnPromotionSpring(inPlace, holding: held, anchor: anchor)
      } else {
        apply(inPlace, animatingDifferences: false, anchor: anchor, appended: false)
      }
      isApplyingPromotionInPlace = false
      morphingItems = []
      keepsMorphs = []
#if DEBUG
      holdsSnapshotMark = false
#endif
      messageRowsByStableID = rows
      rowPropsByStableID = props
      userRunsByStableID = runs
      let installed = installMorphs(morphs)
      for (item, morph) in installed { activeMorphs[item] = morph }
      let moveAnchor = capturePositionAnchor()
      PromotionMotion.animate {
        var rowsOnly = NSDiffableDataSourceSnapshot<Section, ItemID>()
        rowsOnly.appendSections([.transcript])
        rowsOnly.appendItems(items)
        self.isApplyingPromotionMove = true
        self.apply(
          rowsOnly,
          animatingDifferences: true,
          anchor: moveAnchor,
          appended: appended
        )
        self.isApplyingPromotionMove = false
      }
      // The rows' content changes on the frames they move: the same spring,
      // started in the same turn, on the render server.
      if !installed.isEmpty {
        PromotionMotion.animate {
          installed.forEach { $0.morph.run() }
        } completion: { [weak self] _ in
          guard let self else { return }
#if DEBUG
          morphCompletionsForTesting += 1
#endif
          // Only those still running: one overtaken was landed already.
          for (item, morph) in activeMorphs where installed.contains(where: { $0.morph.id == morph.id }) {
            activeMorphs[item] = nil
            morph.finish()
          }
        }
      }
    } else if isPromoting, !reduceMotion, hasLaidOutContent, !isInitial,
              previousConfiguration?.sendGeneration == configuration.sendGeneration,
              insertedRows.count <= RowEntrance.maximumRows, !insertedRows.contains(.history), !insertedRows.contains(.empty),
              !changedItems.isEmpty || !insertedRows.isEmpty || !removedRows.isEmpty {
      // A read that changes a row still morphing (the queue read again as a
      // message is taken) leaves that row until the morph lands: re-applied
      // under it, its content would change mid-motion. Every other row's
      // change, and any insert or removal, goes in now.
      // A row closing over a removed one is measured now (its height
      // changes), so it never waits.
      enteringItems = insertedRows
      let closings = removedRows.isEmpty ? [:] : closingHeights(oldOrder: oldOrder, newItems: items)
      enteringItems = []
      // Changed rows whose morph runs on (only their place in a run moved)
      // apply now with it.
      let runningOn = Set(changedItems.filter { keepsItsMorph($0) && !reloadedItems.contains($0) })
      let waiting = changedItems.filter { item in
        activeMorphs[item] != nil && !reloadedItems.contains(item) && closings[item] == nil && !runningOn.contains(item)
      }
      if !waiting.isEmpty {
        deferReconfigure(waiting)
      }
      if insertedRows.isEmpty, removedRows.isEmpty, waiting.count == changedItems.count {
        // Nothing else to apply.
      } else if insertedRows.isEmpty, removedRows.isEmpty {
        var now = dataSource.snapshot()
        let rest = changedItems.filter { !waiting.contains($0) }
        now.reconfigureItems(rest.filter { !reloadedItems.contains($0) && now.indexOfItem($0) != nil })
        now.reloadItems(rest.filter { reloadedItems.contains($0) && now.indexOfItem($0) != nil })
        morphingItems.formUnion(runningOn)
        keepsMorphs = runningOn
        applyOnPromotionSpring(now, holding: settledHeights.filter { rest.contains($0.key) }, anchor: anchor, appended: appended)
        keepsMorphs = []
        morphingItems.subtract(runningOn)
      } else {
        // What lands during a promotion (the reply starting, the turn's copy
        // button, a row read back) moves on the promotion's spring instead of
        // landing at once under it: a new row grows from a pixel, a row that
        // closes a removed one starts with its height, a changed row from its
        // settled height. Row growth stays off; its frames would fight the spring.
        var held = settledHeights.filter { changedItems.contains($0.key) && !waiting.contains($0.key) }
        for item in insertedRows { held[item] = displayPixel }
        // The update's rows, but not those waiting for a morph to land.
        var closing = NSDiffableDataSourceSnapshot<Section, ItemID>()
        closing.appendSections([.transcript])
        closing.appendItems(items)
        closing.reconfigureItems(reconfiguredItems.filter { !waiting.contains($0) })
        closing.reloadItems(reloadedItems.filter { !waiting.contains($0) })
        var unchanged: Set<ItemID> = []
        for (neighbour, height) in closings {
          held[neighbour] = (held[neighbour] ?? settledHeights[neighbour] ?? layoutFrame(for: neighbour)?.height ?? 0) + height
          // Measured in this apply, so it takes its held height. Its content
          // doesn't change, so a morph running on it runs on.
          if !insertedRows.contains(neighbour), !changedItems.contains(neighbour) {
            closing.reconfigureItems([neighbour])
            unchanged.insert(neighbour)
          }
        }
        let kept = unchanged.filter { activeMorphs[$0] != nil }.union(runningOn)
        morphingItems.formUnion(kept)
        keepsMorphs = kept
        applyOnPromotionSpring(closing, holding: held, anchor: anchor, appended: appended)
        keepsMorphs = []
        morphingItems.subtract(kept)
      }
    } else {
      // A send during a promotion (a steering message joining the waiting
      // run) leaves a morph running on a row whose only change is its place
      // lower in the run.
      let kept = reduceMotion ? [] : Set(reconfiguredItems.filter(keepsItsMorph))
      morphingItems.formUnion(kept)
      keepsMorphs = kept
      apply(snapshot, animatingDifferences: animatingDifferences, anchor: anchor, appended: appended)
      keepsMorphs = []
      morphingItems.subtract(kept)
    }
#if DEBUG
    // From the frame the motion starts in: the update's own layout time
    // isn't motion.
    if promotesPastWorking, hasLaidOutContent { beginPromotionTrace(from: oldOrder, to: items) }
#endif
    beginEntrances(of: entrances)
    beginEntrances(of: switchArrivals, style: .settling)
    if reveals {
      // An agent's message has its own reveal; Working handing off has become the reply's end.
      startReveal(arriving: items.filter {
        ($0 == .newDivider || insertedRows.contains($0)) && !agentArrivals.contains($0) && !handoff.contains($0)
      })
    } else if landsOnNewMessages {
      if !isShowingToReader {
        landedWhileAway = configuration.newMessages?.generation
        landOnNewMessages()
      } else if landedWhileAway != configuration.newMessages?.generation || decidesNewMessagesWhenShown
                  || (landsOnNewMessagesAtFirstLayout && hasLaidOutContent) {
        // Landed away before the first layout, it never measured: land now.
        landOnNewMessages()
      }
    } else if landsOnNewMessagesAtFirstLayout, hasLaidOutContent {
      landOnNewMessages()
    } else if decidesNewMessagesWhenShown, isShowingToReader {
      landOnNewMessages()
    } else {
      checkNewMessagesPassed()
    }
    if reduceMotion, hasLaidOutContent, let sentQueuedItem, insertedRows.contains(sentQueuedItem),
       let content = visibleCell(for: sentQueuedItem)?.contentView {
      // Reduce Motion has no flight: the steering row and its label fade in.
      content.alpha = 0
      Motion.reduced.animate(reduceMotion: true) { content.alpha = 1 }
    }
    if let leavingEmpty {
      animateLeavingEmpty(
        leavingEmpty,
        fadesInTranscript: previousConfiguration?.isLoading == true && !configuration.isLoading && !items.isEmpty
      )
    }
    if !configuration.isLoading {
      emptyLoadingSince = nil
    }
  }


  /// A row that waited below Working (a steering message) now sits above it:
  /// the agent accepted it at a step.
  nonisolated static func promotesPastWorking(from old: [ItemID], to new: [ItemID]) -> Bool {
    guard let oldWorking = old.firstIndex(of: .working), let newWorking = new.firstIndex(of: .working) else { return false }
    let below = Set(old[(oldWorking + 1)...])
    return new[..<newWorking].contains(where: below.contains)
  }

  /// The on-screen height of each row this update removes, given to the
  /// neighbour that closes it (see `removedHeights`).
  private func closingHeights(oldOrder: [ItemID], newItems: [ItemID]) -> [ItemID: CGFloat] {
    let kept = Set(newItems)
    let visible = CGRect(x: 0, y: collectionView.contentOffset.y, width: collectionView.bounds.width, height: collectionView.bounds.height)
    var heights: [ItemID: CGFloat] = [:]
    for (index, item) in oldOrder.enumerated() where !kept.contains(item) {
      switch item {
      case .message, .working: break
      // The divider's height never rides as a neighbour's growth: that
      // slides what's under it. One on screen closes itself (`NewDividerMotion`).
      case .history, .empty, .newDivider: continue
      }
      guard let frame = layoutFrame(for: item), frame.intersects(visible) else { continue }
      let above = oldOrder[..<index].last(where: kept.contains)
      let position = above.flatMap { newItems.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
      let next = position < newItems.count ? newItems[position] : nil
      guard let neighbour = next.flatMap({ enteringItems.contains($0) ? $0 : nil }) ?? above else { continue }
      heights[neighbour, default: 0] += frame.height
    }
    return heights
  }

  /// Agents' messages joining the end of a transcript already on screen: each
  /// records its arrival once, which starts its reveal. Any other first
  /// sighting (a session opening, a page of history) has no reveal.
  private func recordAgentArrivals(items: [ItemID], inserted: Set<ItemID>, oldItems: Set<ItemID>, isLive: Bool) -> Set<ItemID> {
    guard isLive, !inserted.isEmpty else { return [] }
    let lastKept = lastKeptEntryIndex(in: items, oldItems: oldItems)
    let now = AnimationTimeScale.shared.referenceNow()
    var arrivals: Set<ItemID> = []
    for (index, item) in items.enumerated() where inserted.contains(item) && index > (lastKept ?? -1) {
      guard case let .message(stableID) = item,
            let message = messageRowsByStableID[stableID].flatMap(Self.userMessage),
            message.isFromAgent,
            agentReveal.arrive(message.id, at: now) else { continue }
      arrivals.insert(item)
    }
    return arrivals
  }


  /// Layout tuning changes row heights and gutters: reload the rows in
  /// place, holding the reader where they are.
  func redrawMessageRows() {
    guard !isAnimatingDisclosure, !isPromoting else {
      pendingRowRedraw = true
      return
    }
    pendingRowRedraw = false
    var snapshot = dataSource.snapshot()
    let rows = snapshot.itemIdentifiers
    guard !rows.isEmpty else { return }
    settledHeights = [:]
    let anchor = capturePositionAnchor(reloading: Set(rows))
    snapshot.reloadItems(rows)
    apply(snapshot, animatingDifferences: false, anchor: anchor, appended: isTailEntry(in: rows), isRepaint: true)
  }


  /// A link's metadata arrived: its rows reload (never just reconfigure)
  /// once updates go idle, holding a browsing reader on the row they read.
  func installLinkPreviewArrivals() {
    linkPreviews.onArrival = { [weak self] rows in
      guard let self else { return }
      pendingLinkPreviewRepaints.formUnion(rows.map(ItemID.message))
      scheduleIdleRepaint(of: rows.map(ItemID.message))
    }
  }


  func isTailEntry(in items: [ItemID]) -> Bool {
    TranscriptEntry.tail(of: configuration.entries).contains { tail in
      items.contains(.message(entryStableIDs[tail.id] ?? tail.id))
    }
  }

  /// A reconfigured hosting cell can report its new content to accessibility
  /// while still painting part of its previous surface, so the last update
  /// before a pause (a closing line landing as Working… leaves, a table's
  /// final rows) stays invisible. Streamed deltas keep the cheap reconfigure
  /// path; rows that changed are reloaded once when updates go idle.
  /// Repaints held back by a reply selection, once it lets go.
  func resumeIdleRepaint() {
    guard !pendingRepaintItems.isEmpty, repaintTask == nil else { return }
    scheduleIdleRepaint(of: Array(pendingRepaintItems))
  }

  private func scheduleIdleRepaint(of items: [ItemID]) {
    let rows = items.filter { if case .message = $0 { true } else { false } }
    guard !rows.isEmpty else { return }
    pendingRepaintItems.formUnion(rows)
    repaintTask?.cancel()
    repaintTask = Task { [weak self] in
      // Long enough for in-row transitions (the rolling tool count) to finish.
      try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: 0.4)))
      guard !Task.isCancelled, let self else { return }
      let motion = promotionMotionUntil - AnimationTimeScale.shared.now()
      if motion > 0 { try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: motion))) }
      // Nor mid-slide, while the reader's finger/inertia owns the list, or while rows arrive
      // from the loading mark (a reload replaces their cells mid-arrival).
      while (revealGlide != nil || isUserScrolling || markHandoff != nil), !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(50))
      }
      guard !Task.isCancelled else { return }
      // Nor under a reply selection (a reload remounts the leaves under its
      // handles): the rows stay pending until it lets go (`resumeIdleRepaint`).
      if replySelection.hasSelection {
        repaintTask = nil
        return
      }
      let pending = pendingRepaintItems
      pendingRepaintItems = []
      repaintTask = nil
      var snapshot = dataSource.snapshot()
      // Only rows with a painted surface to refresh: on screen, or within a
      // screen of it (cells UIKit has already prepared). A row farther away
      // gets a fresh cell, configured with its new content, when it comes
      // back; reloading it now would only throw its measured height away.
      let near = collectionView.bounds.insetBy(dx: 0, dy: -collectionView.bounds.height)
      let reloaded = snapshot.itemIdentifiers.filter { item in
        guard pending.contains(item) else { return false }
        if layoutFrame(for: item)?.intersects(near) == true { return true }
        pendingLinkPreviewRepaints.remove(item)
        return false
      }
#if DEBUG
      repaintReloadsForTesting.append(reloaded)
#endif
      guard !reloaded.isEmpty else { return }
      // Mark at the actual reload, not at network completion: a drag, a
      // streaming burst or a reveal may have held this repaint for seconds.
      for item in reloaded where pendingLinkPreviewRepaints.remove(item) != nil {
        revisedRows[item] = CACurrentMediaTime()
      }
      let anchor = capturePositionAnchor(reloading: Set(reloaded))
      snapshot.reloadItems(reloaded)
      // A reloaded tail that changed height counts as appended so following
      // readers stay pinned to the bottom.
      apply(snapshot, animatingDifferences: false, anchor: anchor, appended: isTailEntry(in: reloaded), isRepaint: true)
    }
  }


  private func deferReconfigure(_ items: [ItemID]) {
    deferredReconfigure.formUnion(items)
    guard deferredReconfigureTask == nil else { return }
    deferredReconfigureTask = Task { [weak self] in
      while let self, !Task.isCancelled, self.isPromoting || !self.activeMorphs.isEmpty {
        let remaining = self.promotionMotionUntil - AnimationTimeScale.shared.now()
        try? await Task.sleep(for: .seconds(max(0.016, AnimationTimeScale.shared.wallSeconds(forVirtual: remaining))))
      }
      guard let self, !Task.isCancelled else { return }
      deferredReconfigureTask = nil
      var snapshot = dataSource.snapshot()
      let items = snapshot.itemIdentifiers.filter(deferredReconfigure.contains)
      deferredReconfigure = []
      defer { if perfRenderPending { reportRenderedSnapshot() } }
      guard !items.isEmpty else { return }
      snapshot.reconfigureItems(items)
      apply(snapshot, animatingDifferences: false, anchor: capturePositionAnchor(), appended: false)
    }
  }

  /// Tells `PerfTimeline` the current configuration's snapshot is on its
  /// way to the screen: applied (`apply` lays out as it goes), rows laid
  /// out, and no reconfigure left waiting for a promotion. Until then it
  /// stays pending and is asked again after the next layout or deferred
  /// reconfigure.
  func reportRenderedSnapshot() {
    guard let perfRows, perfRenderPending, hasLaidOutContent, !isApplyingSnapshot,
          deferredReconfigure.isEmpty, deferredReconfigureTask == nil else { return }
    perfRenderPending = false
    PerfTimeline.snapshotRendered(configuration.sessionID, revision: configuration.snapshotRevision, token: perfRows)
  }
}
