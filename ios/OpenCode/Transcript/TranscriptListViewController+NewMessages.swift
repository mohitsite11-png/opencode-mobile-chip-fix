import UIKit

extension TranscriptListViewController {
  /// Where the reader lands on what arrived while they were away: the New
  /// divider just under the header, or the end when everything after it fits.
  func newMessagesTarget() -> CGFloat? {
    if revealsToEnd { return contentOffsetBounds.upperBound }
    guard let divider = newMessagesDividerOffset() else { return nil }
    return min(divider, contentOffsetBounds.upperBound)
  }

  /// The row above which what arrived while away starts: the New divider,
  /// or the first new row when it all fits and no divider draws.
  var newMessagesAnchor: ItemID? {
    guard let mark = configuration.newMessages else { return nil }
    if Self.drawsNewMessagesDivider(mark, fitting: fittingNewMessages, decision: newMessagesDecision) { return .newDivider }
    return .message(entryStableIDs[mark.entryID] ?? mark.entryID)
  }

  /// Whether the list holds a row for the mark's divider: unless it fit, or
  /// the reader arrived on it without one.
  static func drawsNewMessagesDivider(
    _ mark: NewMessagesPlacement, fitting: Int?, decision: (entryID: String, shows: Bool)?
  ) -> Bool {
    guard mark.generation != fitting else { return false }
    if let decision, decision.entryID == mark.entryID { return decision.shows }
    return true
  }

  /// Settles whether the divider shows, as the reader arrives in front of
  /// it: once, then kept through streaming, the keyboard and Show More.
  private func decideNewMessages(shows: Bool) {
    guard let mark = configuration.newMessages else { return }
    newMessagesDecision = (mark.entryID, shows)
#if DEBUG
    TranscriptMotionTrace.shared.note("new-decided", ["g": mark.generation, "shows": shows ? 1 : 0])
#endif
    if !shows { hideFittingDivider() }
  }

  /// Back in front of a mark that landed while the reader was away (the
  /// app in the background, the list off screen): decided now, with the
  /// screen they read it on.
  func landOnNewMessagesIfBack(inFront: Bool = false) {
    guard decidesNewMessagesWhenShown, configuration.newMessages != nil, inFront || isShowingToReader else { return }
    landOnNewMessages(inFront: true)
    if !decidesNewMessagesWhenShown { landedNewMessages = configuration.newMessages?.generation }
  }

  /// The offset that puts the New divider (or the first new row) just
  /// under the header.
  private func newMessagesDividerOffset() -> CGFloat? {
    guard let anchor = newMessagesAnchor, let frame = layoutFrame(for: anchor) else { return nil }
    return max(contentOffsetBounds.lowerBound, frame.minY - collectionView.adjustedContentInset.top)
  }

  /// Whether everything under the divider fits on screen with the reader at
  /// the end (rows measured first).
  private var newMessagesFit: Bool {
    guard let mark = configuration.newMessages else { return true }
    if let decision = newMessagesDecision, decision.entryID == mark.entryID { return !decision.shows }
    guard let offset = newMessagesDividerOffset() else { return false }
    let dividerHeight = newMessagesAnchor == .newDivider ? layoutFrame(for: .newDivider)?.height ?? 0 : 0
    return Self.newMessagesFit(
      dividerOffset: offset, end: contentOffsetBounds.upperBound,
      dividerHeight: dividerHeight, overflow: TranscriptTunables.newOverflow.value
    )
  }

  /// What's below the divider fits when, with the divider gone (the end
  /// comes up by its height), the reader at the end sees it all, give or
  /// take `overflow`: a reply a line or two taller than the screen reads
  /// from the end rather than making them scroll down from a divider.
  static func newMessagesFit(dividerOffset: CGFloat, end: CGFloat, dividerHeight: CGFloat, overflow: CGFloat) -> Bool {
    dividerOffset >= end - dividerHeight - max(overflow, 0) - 1
  }

  /// Whether the top of what's new is on the reader's screen, between the
  /// header and the composer, with them at `offsetY`.
  static func newMessagesInView(dividerOffset: CGFloat, offsetY: CGFloat, visibleHeight: CGFloat) -> Bool {
    dividerOffset >= offsetY - 1 && dividerOffset < offsetY + visibleHeight
  }

  /// Whether what's new fits, measured with the reader left where they are
  /// (browsing): every row from the divider down at its real height. Only
  /// once its top is on their screen: further up, it's screens below them,
  /// and the divider shows them where it starts.
  private func newMessagesFitInPlace() -> Bool {
    collectionView.layoutIfNeeded()
    guard let divider = newMessagesDividerOffset() else { return false }
    let y = collectionView.contentOffset.y
    guard Self.newMessagesInView(
      dividerOffset: divider, offsetY: y,
      visibleHeight: collectionView.bounds.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom
    ) else { return false }
    sizeRowsToEnd(from: max(divider, y))
    let fits = newMessagesFit
    setContentOffsetY(y, animated: false)
    collectionView.layoutIfNeeded()
    return fits
  }

  /// What arrived fits on screen: it shows at the bottom without the divider. One that came in this same update leaves
  /// before any frame draws it; one the reader has seen on their screen
  /// leaves with motion.
  private func hideFittingDivider() {
    guard let generation = configuration.newMessages?.generation else { return }
#if DEBUG
    TranscriptMotionTrace.shared.note("new-fits", ["g": generation])
#endif
    fittingNewMessages = generation
    landedNewMessages = generation
    pendingEntrances[.newDivider] = nil
    var snapshot = dataSource.snapshot()
    if snapshot.indexOfItem(.newDivider) != nil, !reduceMotion, hasSeenDivider(generation), dividerIsInView {
      startDividerLeave()
      dividerMotion?.held = true
    } else if snapshot.indexOfItem(.newDivider) != nil {
      dropDividerMotion()
      snapshot.deleteItems([.newDivider])
      measuring {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dataSource.apply(snapshot, animatingDifferences: false)
        collectionView.layoutIfNeeded()
        CATransaction.commit()
      }
    }
    // Often reached inside the view's update: tell the store after it.
    DispatchQueue.main.async { [weak self] in
      self?.send(.newMessagesFit(generation: generation))
    }
  }

  /// Puts a following reader on what arrived while they were away, at once:
  /// the first frame, or rows the stream brought while the app was in the
  /// background. They browse from the New divider unless all of it fits.
  func landOnNewMessages(inFront: Bool = false) {
    if TranscriptMotionTrace.isActive {
      TranscriptMotionTrace.shared.note("land-new", [
        "laid": hasLaidOutContent ? "1" : "0", "mode": behavior.mode == .following ? "f" : "b",
        "scrolling": isUserScrolling ? "1" : "0", "target": newMessagesTarget().map { "\(Int($0))" } ?? "-", "end": "\(Int(contentOffsetBounds.upperBound))",
      ])
    }
    // Whether the divider shows is decided in front of the reader: away, the
    // list's size and insets (a keyboard up as they left) aren't the ones
    // they'll read it on. Until then a following reader waits at the end.
    let decides = inFront || isShowingToReader
    decidesNewMessagesWhenShown = !decides && configuration.newMessages != nil
    guard hasLaidOutContent, collectionView.bounds.height > 0 else {
      landsOnNewMessagesAtFirstLayout = true
      return
    }
    landsOnNewMessagesAtFirstLayout = false
    // Measuring moves the list itself: none of it is a layout to report.
    measuring {
      // The reader's hand holds the list: it isn't taken from them.
      let mayMove = behavior.mode == .following && revealGlide == nil && !isUserScrolling
      guard mayMove else {
        // Browsing, the reader isn't at the end, but what's new may still all
        // fit on the last screen: measured where they are, unless their hand
        // holds the list (then it shows, and goes once they rest at the end).
        if decides {
          let measurable = revealGlide == nil && !isUserScrolling
          decideNewMessages(shows: !(measurable && newMessagesFitInPlace()))
        }
        return
      }
      stopBottomSpring()
      finishGrowths()
      prependLayoutAnchor = nil
      collectionView.layoutIfNeeded()
      // Every row from the divider to the end at its real height, ending laid
      // out at the end, where all of it is on screen if it fits: estimated
      // heights can make a long arrival look as if it fits.
      guard let divider = newMessagesDividerOffset() else { return }
      sizeRowsToEnd(from: divider)
      guard decides else {
        settleAtEnd()
        return
      }
      // All of it fits: the reader stays at the end, with no divider.
      let fits = newMessagesFit
      decideNewMessages(shows: !fits)
      if fits {
        settleAtEnd()
        return
      }
      guard let first = newMessagesTarget(), first < contentOffsetBounds.upperBound - 1 else { return }
      // Rows sizing themselves around the divider move it: place it again.
      for _ in 0..<3 {
        guard let target = newMessagesTarget() else { break }
        scrollTrace?.expectOffsetChange("reveal")
        setContentOffsetY(target, animated: false)
        collectionView.layoutIfNeeded()
        if let settled = newMessagesTarget(), abs(settled - collectionView.contentOffset.y) < 0.5 { break }
      }
      let atEnd = abs(collectionView.contentOffset.y - contentOffsetBounds.upperBound) <= 1
      handleBehavior(.revealBegan)
      handleBehavior(.revealEnded(atEnd: atEnd))
      if atEnd { pinToBottom() }
    }
    if behavior.mode == .browsing {
      captureBrowsingLayoutAnchor()
    }
  }

  /// Runs `body`'s layouts as the list's own: `viewDidLayoutSubviews` and
  /// the scroll callbacks don't report them, so a measuring pass can't flip
  /// the reader back to following or start the follower mid-landing.
  func measuring(_ body: () -> Void) {
    let wasApplying = isApplyingSnapshot
    isApplyingSnapshot = true
    defer {
      isApplyingSnapshot = wasApplying
      lastLayoutViewport = viewport
    }
    body()
  }

  /// Lays out rows from `start` at their real height, a screen at a time and
  /// never past the end, until what's under the divider is proven not to fit
  /// (`newMessagesOverflowIsProven`), or it ends laid out at the end once the
  /// rows mounted there hold it still. What fits is about a screen, so
  /// either way it measures a screen or two, never the whole tail.
  private func sizeRowsToEnd(from start: CGFloat) {
    let height = collectionView.bounds.height
    var y = start
    var sized = Set<ItemID>()
    for _ in 0..<64 {
      sized.formUnion(collectionView.indexPathsForVisibleItems.compactMap(dataSource.itemIdentifier(for:)))
      if newMessagesOverflowIsProven(sized: sized) { break }
      let end = contentOffsetBounds.upperBound
      y = min(y, end)
      setContentOffsetY(y, animated: false)
      collectionView.layoutIfNeeded()
      if y >= end - 1 {
        // Rows mounted at the end size themselves: lay out again until the
        // end holds still.
        collectionView.layoutIfNeeded()
        if abs(contentOffsetBounds.upperBound - end) < 0.5 { break }
        continue
      }
      y += height
    }
  }

  /// Whether the rows from the divider down already at their real height
  /// (`sized` on screen in this pass, or laid out at the height measured
  /// before) run past the screen plus `newOverflow`: the real end is at
  /// least that far down, so the rest of the tail can't make it fit.
  private func newMessagesOverflowIsProven(sized: Set<ItemID>) -> Bool {
    guard let anchor = newMessagesAnchor, let divider = newMessagesDividerOffset(),
          var path = dataSource.indexPath(for: anchor) else { return false }
    let dividerHeight = anchor == .newDivider ? layoutFrame(at: path)?.height ?? 0 : 0
    let overflow = TranscriptTunables.newOverflow.value
    let count = collectionView.numberOfItems(inSection: path.section)
    let screen = collectionView.bounds.height - collectionView.adjustedContentInset.bottom
    while path.item < count, let item = dataSource.itemIdentifier(for: path), let frame = layoutFrame(at: path) {
      guard sized.contains(item) || settledHeights[item].map({ abs($0 - frame.height) < 0.5 }) == true else { return false }
      if !Self.newMessagesFit(dividerOffset: divider, end: frame.maxY - screen, dividerHeight: dividerHeight, overflow: overflow) {
        return true
      }
      path.item += 1
    }
    return false
  }

  /// Pins a following reader to the end, laid out, until it holds still.
  func settleAtEnd() {
    for _ in 0..<64 {
      let target = contentOffsetBounds.upperBound
      pinToBottom()
      collectionView.layoutIfNeeded()
      if abs(collectionView.contentOffset.y - contentOffsetBounds.upperBound) < 0.5,
         abs(contentOffsetBounds.upperBound - target) < 0.5 {
        break
      }
    }
    pinToBottom()
  }

  /// A late read's rows slide up into view in one glide that stops at the
  /// New divider, or at the end when everything after it fits. Every row it
  /// will cross is sized first, so the way is measured.
  func startReveal(arriving: [ItemID]) {
#if DEBUG
    TranscriptMotionTrace.shared.note("reveal-new", ["g": configuration.newMessages?.generation ?? -1])
#endif
    prependLayoutAnchor = nil
    let height = collectionView.bounds.height
    measuring {
      var start = collectionView.contentOffset.y
      // To the end, not just the divider: whether it fits is measured, and
      // estimated heights can make a long arrival look as if it fits.
      sizeRowsToEnd(from: start)
      // Decided at the end, where everything that fits is laid out, and the
      // divider leaves there: it slides up to the end with no divider.
      if newMessagesFit {
        // A divider above where the slide starts takes its height with it.
        if let divider = layoutFrame(for: .newDivider), divider.maxY <= start { start -= divider.height }
        decideNewMessages(shows: false)
        revealsToEnd = true
      } else {
        decideNewMessages(shows: true)
      }
      setContentOffsetY(start, animated: false)
      collectionView.layoutIfNeeded()
      // Sizing passed over the rows without drawing them: each fades in as it
      // comes into view, the divider and rows already there at once.
      for item in arriving { pendingEntrances[item] = nil }
      revealArrivals = arriving
      revealRowsComingIntoView()
    }
    let target = newMessagesTarget()
    guard let target, target - collectionView.contentOffset.y > 1 else {
      // Already there, or within a point of it.
      if let target, abs(target - collectionView.contentOffset.y) > displayPixel {
        moveOffset(to: target)
        revealRowsComingIntoView()
      }
      finishReveal()
      return
    }
    let distance = target - collectionView.contentOffset.y
    let duration = NewMessagesReveal.duration(for: distance, screen: height)
    revealGlide = JumpGlide(distance: distance, curve: .fromRest, duration: duration)
    revealClock = 0
    revealDeadline = AnimationTimeScale.shared.now() + duration + JumpGlide.maximumExtension + 0.5
    startMotionLink()
  }

  /// Rows of the slide whose top has come up past the bottom of the screen
  /// fade and rise in, as new rows at the end do.
  private func revealRowsComingIntoView() {
    guard !revealArrivals.isEmpty else { return }
    let top = collectionView.contentOffset.y
    let bottom = top + collectionView.bounds.height
    let crossing = { [unowned self] (item: ItemID) in layoutFrame(for: item).map { $0.minY < bottom } ?? false }
    // The list makes a row's cell in its next layout: only then, and only
    // when a row needs one now.
    if revealArrivals.contains(where: { crossing($0) && visibleCell(for: $0) == nil }) {
      collectionView.layoutIfNeeded()
    }
    revealArrivals.removeAll { item in
      guard let frame = layoutFrame(for: item) else { return true }
      guard frame.minY < bottom else { return false }
      // Waits for its cell, unless it has already gone by above.
      guard let cell = visibleCell(for: item) else { return frame.maxY <= top }
      RowEntrance.add(to: cell)
      return true
    }
  }

  func stepReveal(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    let sample = AnimationTimeScale.shared.sample(
      timestamp: timestamp,
      targetTimestamp: targetTimestamp,
      previousTargetTimestamp: &revealClock,
      maxFrames: 2
    )
    let dt = sample.dt
    guard var glide = revealGlide, let target = newMessagesTarget() else {
      finishReveal()
      return
    }
    let current = collectionView.contentOffset.y
    let remaining = target - current
    scrollTrace?.expectOffsetChange("reveal")
    guard let share = glide.step(dt: dt, remaining: remaining, pixel: displayPixel, expired: sample.virtualNow > revealDeadline) else {
      // Lands exactly, either side: the end can shrink under the slide.
      if abs(remaining) > displayPixel { moveOffset(to: target) }
      revealRowsComingIntoView()
      finishReveal()
      return
    }
    revealGlide = glide
    moveOffset(to: current + remaining * share)
    revealRowsComingIntoView()
  }

  /// The slide is over: on the end the reader follows again, and short of it
  /// they browse from the New divider with Jump to latest showing.
  func finishReveal() {
    let revealedToEnd = revealsToEnd
    stopReveal()
    if revealedToEnd {
      prependLayoutAnchor = nil
      measuring {
        settleAtEnd()
      }
    }
    let atEnd = revealedToEnd || collectionView.contentOffset.y >= contentOffsetBounds.upperBound - 1
    let wasStartingReveal = isStartingReveal
    isStartingReveal = false
    defer { isStartingReveal = wasStartingReveal }
    handleBehavior(.revealEnded(atEnd: atEnd))
    if atEnd {
      pinToBottom()
    } else if behavior.mode == .browsing {
      captureBrowsingLayoutAnchor()
    }
    checkNewMessagesPassed()
  }

  /// The reader's hand (or Jump to latest) takes over from the slide.
  func stopReveal() {
    revealGlide = nil
    revealClock = 0
    revealArrivals = []
    revealsToEnd = false
  }

  /// Back at the end with the New divider scrolled away above, the reader
  /// has read past it: it goes. At rest at the end with it still on screen,
  /// everything under it is in front of them: it fades and closes
  /// (`NewDividerMotion`), then goes.
  func checkNewMessagesPassed() {
    guard let mark = configuration.newMessages, passedNewMessages != mark.generation, revealGlide == nil,
          !decidesNewMessagesWhenShown,
          isShowingToReader, behavior.mode == .following, let frame = layoutFrame(for: .newDivider) else { return }
    let offsetY = collectionView.contentOffset.y
    let topInset = collectionView.adjustedContentInset.top
    if NewMessagesPlacement.isPassed(dividerMaxY: frame.maxY, offsetY: offsetY, topInset: topInset) {
      passedNewMessages = mark.generation
      // Often reached inside the view's update: tell the store after it.
      DispatchQueue.main.async { [weak self] in
        self?.send(.newMessagesPassed(generation: mark.generation))
      }
      return
    }
    guard !isUserScrolling, bottomSpring == nil,
          NewMessagesPlacement.isOnLastScreen(
            dividerMaxY: frame.maxY, offsetY: offsetY, topInset: topInset, end: contentOffsetBounds.upperBound
          ) else { return }
    passedNewMessages = mark.generation
#if DEBUG
    TranscriptMotionTrace.shared.note("new-read", ["g": mark.generation])
#endif
    let generation = mark.generation
    guard !reduceMotion, dividerIsInView else {
      DispatchQueue.main.async { [weak self] in self?.closeReadDivider(generation: generation) }
      return
    }
    startDividerLeave(reads: generation)
  }

  /// A read divider off the screen, or with Reduce Motion (cross-faded),
  /// closes at once without moving what's under it: the list comes up with
  /// those rows in the same layout pass, and the rows above take its place.
  func closeReadDivider(generation: Int) {
    guard configuration.newMessages?.generation == generation,
          dataSource.snapshot().indexOfItem(.newDivider) != nil,
          let divider = layoutFrame(for: .newDivider) else {
      send(.newMessagesPassed(generation: generation))
      return
    }
#if DEBUG
    TranscriptMotionTrace.shared.note("new-close", ["g": generation, "h": Int(divider.height)])
#endif
    if dividerIsInView { crossfadeDividerChange() }
    dropDividerMotion()
    let offsetBefore = collectionView.contentOffset.y
    // Its row is gone for this mark, as one that fit is.
    fittingNewMessages = generation
    pendingEntrances[.newDivider] = nil
    var snapshot = dataSource.snapshot()
    snapshot.deleteItems([.newDivider])
    measuring {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      dataSource.apply(snapshot, animatingDifferences: false)
      collectionView.layoutIfNeeded()
      let bounds = contentOffsetBounds
      let target = min(max(offsetBefore - divider.height, bounds.lowerBound), bounds.upperBound)
      scrollTrace?.expectOffsetChange("new-close")
      setContentOffsetY(target, animated: false)
      collectionView.layoutIfNeeded()
      if behavior.mode == .following, collectionView.contentOffset.y >= contentOffsetBounds.upperBound - 0.5 { pinToBottom() }
      CATransaction.commit()
    }
    send(.newMessagesPassed(generation: generation))
  }
}
