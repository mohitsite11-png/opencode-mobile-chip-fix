import QuartzCore
import UIKit

extension TranscriptListViewController {
  /// Jump to latest, tapped or by sending while browsing.
  func jumpToLatest(_ event: TranscriptScrollBehavior.Event, fromBrowsing: Bool = false) {
    cancelBorrowedDrag()
    // Going to the end leaves a selection behind.
    if replySelection.hasSelection { clearReplySelection() }
    stopReveal()
    isUserGestureActive = false
    prependLayoutAnchor = nil
    isHandlingExplicitJump = true
    defer { isHandlingExplicitJump = false }
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.note("jump", [:]) }
    let previousMode = fromBrowsing ? .browsing : behavior.mode
    if fromBrowsing, behavior.mode != .browsing {
      _ = behavior.handle(.userLeftBottom)
    }
    execute(behavior.handle(event))
    notifyBrowsingChange(from: previousMode)
  }


  func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
    // A finger on the list takes over a drag borrowed from a control.
    if scrollView.isTracking { cancelBorrowedDrag() }
    replySelection.dismissMenu()
    // Where the reader takes the list, they stay.
    selectionHoldsFollowing = false
    // Send copies follow their live slots through a drag or keyboard dismissal.
    // Retiring them here would reveal the row before their shared clock lands.
    stopBottomSpring()
    stopReveal()
    reverseDividerRead()
    isHandlingExplicitJump = false
    // A finger catching a scroll to the top ends it: UIKit never reports it arrived.
    forgetScrollToTop(reason: "drag_began")
    isUserGestureActive = true
    prependLayoutAnchor = nil
    contentArrivedDuringDrag = false
    // The finger has the list now: a keyboard still moving lands what's
    // under it rather than pinning the end.
    keyboardMove?.follows = false
    scrollTrace?.endKeyboardMove()
    handleBehavior(.dragBegan(viewport))
    dismissKeyboard()
  }

  /// The reader's scroll came to rest. Space held under their finger (the
  /// composer shrinking) lets go first, so a reader resting inside it is at
  /// the bottom and settles onto the end.
  func settleUserScroll(contentArrived: Bool) {
    isUserGestureActive = false
    // The touch was a scroll: no leaf needs to report its layout. Let go at
    // rest, not as the scroll starts, so its first frames do no teardown.
    disarmTouchedSelection()
    forgetScrollToTop(reason: "settled")
    releaseHeldSpace()
    handleBehavior(.userSettled(viewport, contentArrived: contentArrived))
    captureBrowsingLayoutAnchor()
    checkNewMessagesPassed()
    // A selection's menu steps aside while the list moves and returns at rest.
    if replySelection.hasSelection, !replySelection.isDragging { replySelection.presentMenu() }
  }

  func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
    cancelBorrowedDrag()
    stopBottomSpring()
    stopReveal()
    isUserGestureActive = false
    prependLayoutAnchor = nil
    isScrollingToTop = true
    handleBehavior(.userLeftBottom)
    return true
  }

  /// A scroll to the top that never reported it arrived (a finger caught
  /// it, the list left the screen) must not keep holding off following.
  func forgetScrollToTop(reason: String) {
    guard isScrollingToTop else { return }
    isScrollingToTop = false
    AppLog.app.notice("transcript_scroll_to_top_released owner=transcript_list reason=\(reason)")
  }

  /// The reader's hold on the list outlived its gesture (the list left the
  /// screen under a finger and no end was reported): nothing holds it now.
  func releaseStrandedGesture(reason: String) {
    guard isUserGestureActive, !collectionView.isDragging, !collectionView.isDecelerating else { return }
    isUserGestureActive = false
    AppLog.app.notice("transcript_gesture_released owner=transcript_list reason=\(reason)")
  }

  func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
    isScrollingToTop = false
    handleBehavior(.userScrolled(viewport))
    settleUserScroll(contentArrived: false)
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.wake() }
    reportHeaderGeometry()
    noteDividerSighting()
    // Never mid-scroll or mid-layout: previews change state the cells observe.
    AgentImageVisibility.shared.setNeedsUpdate()
    let previousOffset = lastSeenOffset
    lastSeenOffset = scrollView.contentOffset.y
    // UIKit moves the offset itself when the list resizes (a rotation, a
    // window resize): that isn't the reader, whatever is attached.
    let resized = abs(scrollView.bounds.height - lastSeenHeight) > 0.5
    lastSeenHeight = scrollView.bounds.height
    // UIKit clamps a following reader down at once when the bottom inset
    // shrinks (the composer) or the end shrinks during layout. Undo it: ride
    // down with the viewport, or settle onto the new end.
    if !isMovingOffset, !isExecutingCommands, !isAnimatingDisclosure, hasLaidOutContent, behavior.mode == .following,
       !isUserScrolling, !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating,
       previousOffset > scrollView.contentOffset.y + 0.5,
       abs(scrollView.contentOffset.y - contentOffsetBounds.upperBound) < 0.5,
       previousOffset - scrollView.contentOffset.y <= collectionView.bounds.height {
      let viewportChanged = currentPinGeometry != pinnedGeometry
      if viewportChanged, reduceMotion { return }
      scrollTrace?.expectOffsetChange(viewportChanged ? "keyboard" : "hold")
      moveOffset(to: previousOffset)
      lastSeenOffset = previousOffset
      if viewportChanged {
        springToBottom(kind: .keyboard)
      } else {
        settleShrunkEnd()
      }
      return
    }
    // VoiceOver's three-finger scroll and focus moves scroll without a drag.
    // Anything that moves the list and isn't the list itself is the reader.
    // A jump's glide owns the list: rows sizing under it are not the reader.
    if !isMovingOffset, !isExecutingCommands, !isApplyingSnapshot, !isInLayoutSubviews, !isAnimatingDisclosure, !isHandlingExplicitJump, !isScrollingToTop, !isJumpGliding,
       hasLaidOutContent, !isUserScrolling, !scrollView.isDragging, !scrollView.isDecelerating, !resized,
       abs(scrollView.contentOffset.y - previousOffset) > 0.5, isAssistiveScrolling() {
      stopBottomSpring()
      stopReveal()
      handleBehavior(.userScrolled(viewport))
      settleUserScroll(contentArrived: false)
      return
    }
    // The old deceleration can still fire while an explicit jump takes over.
    // It is not a new browse gesture and must not cancel the jump.
    guard !isMovingOffset, !isExecutingCommands, !isApplyingSnapshot, !isInLayoutSubviews, !isHandlingExplicitJump,
          isUserScrolling || scrollView.isDragging || scrollView.isDecelerating else { return }
    handleBehavior(.userScrolled(viewport))
    if var anchor = prependLayoutAnchor,
       let frame = layoutFrame(for: .message(anchor.stableID)),
       frame.maxY > collectionView.contentOffset.y + collectionView.adjustedContentInset.top,
       frame.minY < collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom {
      anchor.minY = frame.minY
      anchor.screenY = frame.minY - collectionView.contentOffset.y
      prependLayoutAnchor = anchor
    } else {
      captureBrowsingLayoutAnchor()
    }
  }

  func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
    // Halting inertia for an explicit jump ends deceleration too; that jump
    // animates on its own and must not be pre-empted by an instant pin.
    guard !isHandlingExplicitJump else { return }
    settleUserScroll(contentArrived: contentArrivedDuringDrag)
  }

  func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
    guard !decelerate else { return }
    // Still reported as dragging during this callback; settle once released.
    DispatchQueue.main.async { [weak self] in
      guard let self, !collectionView.isDragging, !collectionView.isDecelerating else { return }
      settleUserScroll(contentArrived: contentArrivedDuringDrag)
    }
  }

  func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
    // The list's own inset writes report through their callers.
    guard isViewLoaded, hasLaidOutContent, !isExecutingCommands, !isMovingOffset, !isApplyingSnapshot else { return }
    reportLayoutChanged()
  }


  /// Arrivals land rather than glide for the opening settle's length, so the
  /// tail's self-sizing after a catch-up lands too.
  func landArrivals() {
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.note("land", [:]) }
    finishGrowths()
    if let kind = bottomSpring?.kind, kind != .keyboard, kind != .jump { stopBottomSpring() }
    // Before the first layout, arrivalsGlideAfter is an infinite opening hold.
    // A catch-up has a finite lifetime of its own; copying that hold here would
    // disable changed-row growth for the rest of the session.
    catchUpLandsUntil = CACurrentMediaTime() + BottomSpring.openingSettle
    arrivalsGlideAfter = max(arrivalsGlideAfter, catchUpLandsUntil)
  }

  /// Whether the reader can watch the list move now: on screen, with the app
  /// in front. In the background, a stream kept alive brings rows nobody sees,
  /// and a page under the one on top (hidden at rest) shows nobody either.
  var isShowingToReader: Bool {
    guard view.window != nil, UIApplication.shared.applicationState == .active else { return false }
    var ancestor: UIView? = view
    while let current = ancestor {
      if current.isHidden { return false }
      ancestor = current.superview
    }
    return true
  }


  func execute(_ commands: [TranscriptScrollBehavior.Command]) {
    guard !commands.isEmpty else { return }
    let wasExecutingCommands = isExecutingCommands
    isExecutingCommands = true
    defer { isExecutingCommands = wasExecutingCommands }
    for command in commands {
      switch command {
      case let .adjustOffset(delta):
        guard delta != 0 else { continue }
        scrollTrace?.expectOffsetChange("prepend")
        adjustOffsetWithoutAnimation(by: delta, pastTheEnd: behavior.mode == .following || isUserScrolling)

      case let .scrollToBottom(animated):
        scrollTrace?.expectOffsetChange("follow")
        scrollToBottom(animated: animated && !reduceMotion, interruptingDeceleration: isHandlingExplicitJump)

      case let .setTrailingSpace(space):
#if DEBUG
        if scrollTrace != nil, space != trailingSpace { NSLog("[ScrollTrace] trailing %.3f -> %.3f", trailingSpace, space) }
#endif
        let holds = space > trailingSpace
        if space == 0 {
          heldSpaceDrain = HeldSpaceDrain()
        }
        trailingSpace = space
        // Held space only shrinking (the reader scrolling up out of it)
        // leaves the inset for the drain to write once it's gone: writing it
        // makes the list re-estimate its rows' heights.
        if holds || space == 0 { applyBottomInset() }
        if holds { startMotionLink() }

      case .requestEarlierHistory:
        send(.showEarlierTapped)

      case let .showJumpButton(show):
#if DEBUG
        JumpButtonTrace.record(shows: show, scrolling: isUserScrolling, in: view.window)
#endif
        setShowsJumpButton(show)
      }
    }
  }


  private func scrollToBottom(animated: Bool, interruptingDeceleration: Bool = false) {
    guard hasLaidOutContent, collectionView.bounds.height > 0 else { return }
    // A running spring already lands on the live bottom.
    if springActive, !interruptingDeceleration { return }
    if isScrollingToTop, !interruptingDeceleration { return }
    if interruptingDeceleration {
      // A tap is a destination, not a best-effort animated offset. Stop the
      // old gesture, materialize the last self-sizing cell, then align the
      // measured tail above the composer. No animation completion is needed.
      collectionView.stopScrollingAndZooming()
      isHandlingExplicitJump = false
      // Already gliding there: carry on, at the glide's own pace.
      if animated, isJumpGliding { return }
      stopBottomSpring()
      // A jump during the deceleration of a drag that held space under the
      // finger: its space goes, and the glide may start past the end.
      releaseHeldSpace()
      // Rows still growing take their height first, so the way is measured.
      finishGrowths()
      collectionView.layoutIfNeeded()
      if animated, glideToBottom() { return }
      scrollTrace?.expectOffsetChange("jump")
      landOnLastItem()
      pinToBottom()
      return
    }
    // Never compete with a finger. Automatic pins also yield to native
    // deceleration (`scrollViewDidEndDecelerating` performs one final pin),
    // but an explicit jump halts the inertia and takes over.
    guard !isUserScrolling else { return }
    // Rows growing at the end are ridden there, at the glide's speed.
    if !growths.isEmpty, ride.deficit > 0.5 { return }
    collectionView.layoutIfNeeded()
    // A reader past the end settles onto it (after rows growing in fill what
    // they can); arrivals only ever move content up.
    if !animated, collectionView.contentOffset.y > contentOffsetBounds.upperBound + 0.5 {
      settleShrunkEnd()
      return
    }
    let distance = abs(contentOffsetBounds.upperBound - collectionView.contentOffset.y)
    // The safe area or the composer resizing the viewport under a pinned
    // reader: ride along with it. (The keyboard moves the content in its own
    // animation, `KeyboardMove`.)
    if !animated, !reduceMotion, hasLaidOutContent, CACurrentMediaTime() >= arrivalsGlideAfter,
       let pinnedGeometry, pinnedGeometry != currentPinGeometry,
       distance > 0.5, distance <= collectionView.bounds.height {
      springToBottom(kind: .keyboard)
      return
    }
    // New rows or a growing reply under an unchanged viewport: glide up to
    // them instead of snapping by their height in one frame. Rows in
    // `growths` start a pixel tall and are ridden by `stepGrowths`.
    let growthSliver = CGFloat(RowEntrance.maximumRows) * displayPixel + 0.5
    if !animated, glidesArrivals, growths.isEmpty || distance > growthSliver,
       distance > 0.5, distance <= collectionView.bounds.height * BottomSpring.arrivalReach {
      springToBottom(kind: .arrival)
      if !growths.isEmpty {
        let initialVelocity = bottomSpring?.speed ?? BottomSpring.arrivalSpeed
        bottomSpring?.velocity = initialVelocity
      }
      return
    }
    // Landing without a spring (the opening settle, a catch-up, Reduce Motion,
    // or off screen): size the rows at the end first, as the jump does, so
    // their self-sizing doesn't leave a remainder to snap on the next frame.
    let needsEndSizing = !animated && growths.isEmpty && (
      distance > 0.5
        || dataSource.snapshot().itemIdentifiers.last.map { visibleCell(for: $0) == nil } == true
    )
    if needsEndSizing {
      landOnLastItem()
      settleAtEnd()
      return
    }
    if !growths.isEmpty, distance > 0.01 {
      scrollTrace?.expectOffsetChange("grow")
    }
    setContentOffsetY(contentOffsetBounds.upperBound, animated: animated)
    if !animated { pinnedGeometry = currentPinGeometry }
  }

  func landOnLastItem() {
    let snapshot = dataSource.snapshot()
    if let last = snapshot.itemIdentifiers.last, let indexPath = dataSource.indexPath(for: last) {
      collectionView.scrollToItem(at: indexPath, at: .bottom, animated: false)
    }
    collectionView.layoutIfNeeded()
  }

  /// Jump to latest always glides, in `JumpGlide.duration` however far the
  /// end is: farther ends go faster. Every row the glide will cross is sized
  /// before it starts, so the end it heads for is measured, not estimated,
  /// and doesn't run away as rows come into view. Nearby, the glide covers
  /// the whole way from rest. Far away, sizing every row between would take
  /// too long, and a glide through them would lay out a screen of new rows
  /// every frame: the reader is cut to `JumpGlide.lead` above the end
  /// instead, already moving fast. The cut reads as the fastest part of the
  /// scroll. Returns false when there is nowhere to glide.
  private func glideToBottom() -> Bool {
    let height = collectionView.bounds.height
    let start = collectionView.contentOffset.y
    scrollTrace?.expectOffsetChange("jump")
    landOnLastItem()
    setContentOffsetY(contentOffsetBounds.upperBound, animated: false)
    collectionView.layoutIfNeeded()
    let distance = contentOffsetBounds.upperBound - start
    let curve: JumpGlide.Curve
    if distance > height * JumpGlide.reach {
      sizeRows(from: contentOffsetBounds.upperBound - height * JumpGlide.lead, height: height)
      // Cut from where the end is now; place it again if sizing moved it.
      for _ in 0..<3 {
        let cut = contentOffsetBounds.upperBound - height * JumpGlide.lead
        setContentOffsetY(cut, animated: false)
        collectionView.layoutIfNeeded()
        if abs(contentOffsetBounds.upperBound - height * JumpGlide.lead - cut) < 0.5 { break }
      }
      curve = .fastStart
    } else {
      if distance > 0 { sizeRows(from: start, height: height) }
      // Not clamped: a reader past the end glides down onto it.
      moveOffset(to: start)
      collectionView.layoutIfNeeded()
      curve = .fromRest
    }
    let remaining = contentOffsetBounds.upperBound - collectionView.contentOffset.y
    guard abs(remaining) > 1 else { return false }
    scrollTrace?.beginJump(from: start)
    jumpGlide = JumpGlide(distance: remaining, curve: curve)
    springToBottom(kind: .jump)
    return true
  }

  /// Lays out every row from `y` down to the end, a screen at a time, then
  /// rests on the end they measured.
  private func sizeRows(from y: CGFloat, height: CGFloat) {
    var y = y
    while y < contentOffsetBounds.upperBound {
      setContentOffsetY(y, animated: false)
      collectionView.layoutIfNeeded()
      y += height
    }
    setContentOffsetY(contentOffsetBounds.upperBound, animated: false)
    collectionView.layoutIfNeeded()
  }

  var springActive: Bool { bottomSpring != nil }
  var isJumpGliding: Bool { bottomSpring?.kind == .jump }

  /// One frame of the jump's glide. Each frame covers the curve's share of
  /// what remains to the live end, so it only moves toward the end and its
  /// last frame lands exactly there. An end that grows late (a row arriving)
  /// puts the glide back on its curve for the longer way, up to
  /// `JumpGlide.maximumExtension` more, rather than rushing it into the
  /// frames left.
  private func stepJumpGlide(dt: CFTimeInterval, deadline: CFTimeInterval) {
    let current = collectionView.contentOffset.y
    let remaining = contentOffsetBounds.upperBound - current
    scrollTrace?.expectOffsetChange(SpringKind.jump.rawValue)
    guard var glide = jumpGlide,
          let share = glide.step(dt: dt, remaining: remaining, pixel: displayPixel, expired: motionClock.now() > deadline)
    else {
      finishJumpGlide()
      return
    }
    jumpGlide = glide
    moveOffset(to: current + remaining * share)
  }

  /// The jump is over: on the end, the follower takes over from there. An
  /// end that shrank behind the reader is settled onto, as any shrunk end
  /// is: never snapped back up to.
  private func finishJumpGlide() {
    stopBottomSpring()
    let end = contentOffsetBounds.upperBound
    if collectionView.contentOffset.y > end + 0.5 {
      pinnedGeometry = currentPinGeometry
      settleShrunkEnd()
      return
    }
    moveOffset(to: end)
    collectionView.layoutIfNeeded()
    pinToBottom()
    checkNewMessagesPassed()
  }

  /// Whether a following reader's bottom moving now is content arriving
  /// (glide) rather than the viewport changing or a session opening (land).
  var glidesArrivals: Bool {
    !reduceMotion && hasLaidOutContent && CACurrentMediaTime() >= arrivalsGlideAfter
      && currentPinGeometry == pinnedGeometry
      && !isUserScrolling
      && !timelineGate.isPaused
  }

  /// Nothing moves where the reader can't see it (`emptyPulsePaused`: a page
  /// pushed over the list, Settings or Catch Up over it, the app in the
  /// background): every motion lands where it was going and the display link
  /// stops, as when the list leaves the screen. A following reader rests on
  /// the end, unless a New mark waits to be decided in front of them
  /// (`landOnNewMessagesIfBack`). The phone's open drawer leaves the card in
  /// view, so its motion carries on.
  func landOffscreenMotion() {
    let followed = bottomSpring != nil || !growths.isEmpty
    // A slide that can't finish on screen lands where it was going.
    if revealGlide != nil {
      if let target = newMessagesTarget() { moveOffset(to: target) }
      finishReveal()
    }
    stopBottomSpring()
    finishSendFlights()
    finishGrowths()
    // A drag the screen leaving cancels never settles.
    releaseHeldSpace()
    // The divider's motion can't step off screen: it lands at its end.
    finishDividerMotion()
    motionLink?.invalidate()
    motionLink = nil
    if followed, behavior.mode == .following, !isUserScrolling, configuration.newMessages == nil { settleAtEnd() }
  }

  /// A critically damped spring toward the bottom, retargeted every frame so
  /// cells that self-size along the way never cause a snap at the end. Frame
  /// by frame (not a view animation) so every row between renders as it passes.
  /// The spring keeps its velocity across retargets: while a reply streams,
  /// each new line bends one continuous motion instead of restarting it.
  func springToBottom(kind: SpringKind) {
    // Off screen the reader lands where the spring would have taken them
    // (a New mark waiting is decided once they're back).
    if timelineGate.isPaused, kind != .jump {
      stopBottomSpring()
      if configuration.newMessages == nil { pinToBottom() }
      return
    }
    let now = motionClock.now()
    let current = collectionView.contentOffset.y
    let target = contentOffsetBounds.upperBound
    // Already running: it reads the live bottom on its next frame, now at
    // the keyboard's pace if it took over.
    if var spring = bottomSpring {
      // A jump's glide already ends on the live bottom, on time. Settling
      // onto an end that moved behind the reader takes over too.
      if spring.kind != .jump, kind == .keyboard || kind == .settle {
        spring.kind = kind
        spring.omega = BottomSpring.jumpOmega
        // Velocity carried away from the new bottom (an arrival's upward
        // glide as the keyboard leaves) would overshoot it.
        let toward = target - current
        if spring.velocity * Double(toward) < 0 { spring.velocity = 0 }
      }
      spring.deadline = BottomSpring.deadline(from: current, to: target, kind: spring.kind, now: now)
      bottomSpring = spring
      return
    }
    bottomSpring = BottomSpring(kind: kind, current: current, target: target, now: now)
    startMotionLink()
  }

  func startMotionLink() {
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.wake() }
    guard motionLink == nil, motionClock.schedulesDisplayLink() else { return }
    motionLink = DisplayLinkTarget.link { [weak self] link in
      guard let self else { link.invalidate(); return }
      self.stepMotion(link)
    }
  }

  fileprivate func stepMotion(_ link: CADisplayLink) {
    if !stepMotion(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp) {
      link.invalidate()
      motionLink = nil
    }
  }

  @discardableResult
  func stepMotionFrame(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) -> Bool {
    motionLink?.invalidate()
    motionLink = nil
    let active = stepMotion(timestamp: timestamp, targetTimestamp: targetTimestamp)
    collectionView.layoutIfNeeded()
    return active || springActive || !sendFlights.isEmpty || !growths.isEmpty || revealGlide != nil || trailingSpace > 0 || keyboardLandingTime != nil
      || dividerMotion != nil
  }

  private func stepMotion(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) -> Bool {
    if let deadline = keyboardLandingTime, motionClock.now() >= deadline {
      landKeyboardMove(at: nil)
    }
    let springWasActive = springActive
    if !growths.isEmpty { stepGrowths(timestamp: timestamp, targetTimestamp: targetTimestamp) }
    // A follower growth handed its remainder to takes its first step on the
    // next frame: this frame's ride already moved.
    if springActive, springWasActive { stepBottomSpring(timestamp: timestamp, targetTimestamp: targetTimestamp) }
    if revealGlide != nil { stepReveal(timestamp: timestamp, targetTimestamp: targetTimestamp) }
    if trailingSpace > 0 { stepHeldSpace(timestamp: timestamp, targetTimestamp: targetTimestamp) }
    if !sendFlights.isEmpty { stepSendFlights(timestamp: timestamp, targetTimestamp: targetTimestamp) }
    if dividerMotion != nil { stepDividerMotion(timestamp: timestamp, targetTimestamp: targetTimestamp) }
    return springActive || !sendFlights.isEmpty || !growths.isEmpty || revealGlide != nil || trailingSpace > 0 || keyboardLandingTime != nil
      || dividerMotion != nil
  }

  /// Space held under the finger (the composer shrinking as a drag begins)
  /// drains on the keyboard's spring while the view rides down with it, so
  /// the end comes down onto the composer rather than the space waiting
  /// under the finger and dropping once the scroll rests. The keyboard
  /// itself never holds space: it moves the content (`KeyboardMove`).
  func stepHeldSpace(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    let held = trailingSpace
    let remaining = reduceMotion ? 0 : heldSpaceDrain.step(held, timestamp: timestamp, targetTimestamp: targetTimestamp, pixel: displayPixel)
    let drained = held - remaining
    if remaining == 0 { heldSpaceDrain = HeldSpaceDrain() }
    guard drained > 0 else { return }
    scrollTrace?.expectOffsetChange("keyboard")
    let offset = collectionView.contentOffset.y
    trailingSpace = remaining
    // Only the offset moves each frame: writing the inset makes the list
    // re-estimate its rows' heights. It shrinks once, when nothing is left
    // held and the reader stands on the end, so nothing clamps.
    // The behavior hears of the ride before the move reports a scroll.
    handleBehavior(.viewportRode(by: -drained))
    UIView.performWithoutAnimation {
      if remaining == 0 { writeBottomInset() }
      let before = collectionView.contentOffset.y
      moveOffset(to: offset - drained)
      let moved = collectionView.contentOffset.y - before
      if var anchor = prependLayoutAnchor {
        anchor.screenY -= moved
        prependLayoutAnchor = anchor
      }
    }
  }


  private func stepBottomSpring(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) {
    // A reader who took over (browsing again) owns the offset now.
    guard behavior.mode == .following, var spring = bottomSpring else {
      stopBottomSpring()
      return
    }
    let kind = spring.kind
    if kind == .jump {
      // On the clock, so the glide keeps its length; a hitch catches up at
      // most one extra frame.
      let dt = spring.advanceClock(timestamp: timestamp, targetTimestamp: targetTimestamp, maxFrames: 2)
      bottomSpring = spring
      stepJumpGlide(dt: dt, deadline: spring.deadline)
      return
    }
    let dt = spring.advanceClock(timestamp: timestamp, targetTimestamp: targetTimestamp)
    let current = collectionView.contentOffset.y
    let pendingGrowth = kind == .settle ? growths.values.reduce(CGFloat(0)) { $0 + ($1.target - $1.height) } : 0
    let futureUpperBound = max(
      contentOffsetBounds.lowerBound,
      collectionView.contentSize.height + pendingGrowth + collectionView.adjustedContentInset.bottom - collectionView.bounds.height
    )
    let target = pendingGrowth > 0
      ? max(contentOffsetBounds.upperBound, min(current, futureUpperBound))
      : contentOffsetBounds.upperBound
    if kind == .settle, pendingGrowth > 0, target >= current - 0.5 {
      stopBottomSpring()
      pinnedGeometry = currentPinGeometry
      return
    }
    let result = spring.step(
      dt: dt,
      current: current,
      target: target,
      pixel: Double(displayPixel),
      now: motionClock.now()
    )
    bottomSpring = spring
    switch result {
    case let .shrunkEnd(needsSettle):
      stopBottomSpring()
      pinnedGeometry = currentPinGeometry
      if needsSettle { settleShrunkEnd() }
    case .settled:
      stopBottomSpring()
      scrollTrace?.expectOffsetChange(kind.rawValue)
      moveOffset(to: target)
      collectionView.layoutIfNeeded()
      if abs(pendingGrowth) > 0.5 {
        pinnedGeometry = currentPinGeometry
      } else {
        pinToBottom()
      }
      // At rest at the end (a keyboard down, rows that shrank).
      checkNewMessagesPassed()
    case let .move(y):
      scrollTrace?.expectOffsetChange(kind.rawValue)
      moveOffset(to: max(y, contentOffsetBounds.lowerBound))
    }
  }

  func stopBottomSpring() {
    bottomSpring = nil
    jumpGlide = nil
  }

  /// What the follower is moving for: content arriving (gentle and capped),
  /// the composer growing under the reader, or the reader's own jump.
  enum SpringKind: String {
    case arrival = "glide"
    case viewport
    /// The reader settles back down onto an end that moved up.
    case settle
    case keyboard
    case jump
  }

  struct PinGeometry: Equatable {
    var width: CGFloat
    var height: CGFloat
    var bottomInset: CGFloat
  }

  var currentPinGeometry: PinGeometry {
    // Trailing space only holds the reader's place; it is not the viewport.
    PinGeometry(width: collectionView.bounds.width, height: collectionView.bounds.height, bottomInset: collectionView.adjustedContentInset.bottom - trailingSpace)
  }

  var contentOffsetBounds: ClosedRange<CGFloat> {
    let minimumY = -collectionView.adjustedContentInset.top
    let maximumY = max(
      minimumY,
      collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
    )
    return minimumY...maximumY
  }

  var displayPixel: CGFloat {
    1 / max(1, collectionView.traitCollection.displayScale)
  }

  func pinToBottom() {
    setContentOffsetY(contentOffsetBounds.upperBound, animated: false)
    pinnedGeometry = currentPinGeometry
  }

  /// `pastTheEnd`: a following reader the move leaves past the end stays
  /// there for the follower to settle, rather than clamped in one frame.
  func adjustOffsetWithoutAnimation(by delta: CGFloat, pastTheEnd: Bool = false) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let y = collectionView.contentOffset.y + delta
    if pastTheEnd {
      moveOffset(to: max(contentOffsetBounds.lowerBound, y))
    } else {
      moveOffset(to: clampedContentOffsetY(y))
    }
    CATransaction.commit()
  }

  func setContentOffsetY(_ proposedY: CGFloat, animated: Bool) {
    let y = clampedContentOffsetY(proposedY)
    isMovingOffset = true
    defer { isMovingOffset = false }
    collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: y), animated: animated)
  }

  /// Every offset change the list makes itself; anything else that moves a
  /// following reader is UIKit's (see `scrollViewDidScroll`).
  func moveOffset(to y: CGFloat) {
    isMovingOffset = true
    defer { isMovingOffset = false }
    collectionView.contentOffset.y = y
  }

  private func clampedContentOffsetY(_ proposedY: CGFloat) -> CGFloat {
    let bounds = contentOffsetBounds
    return min(max(proposedY, bounds.lowerBound), bounds.upperBound)
  }

  var viewport: TranscriptScrollBehavior.Viewport {
    TranscriptScrollBehavior.Viewport(
      offsetY: collectionView.contentOffset.y + collectionView.adjustedContentInset.top,
      contentHeight: collectionView.contentSize.height,
      visibleHeight: collectionView.bounds.height
        - collectionView.adjustedContentInset.top
        - collectionView.safeAreaInsets.bottom
        // What the list is laid out for: a rising keyboard counts once it lands.
        - lastAppliedObstruction,
      trailingSpace: trailingSpace,
      canRequestEarlierHistory: configuration.hasEarlierItems
        && !configuration.isLoadingEarlier
        && configuration.earlierHistoryError == nil,
      isUserScrolling: isUserScrolling
    )
  }

  var isUserScrolling: Bool {
    isUserGestureActive || collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
      || borrowedDrag.isActive
  }


  private func notifyBrowsingChange(from previousMode: TranscriptScrollBehavior.Mode) {
    let wasBrowsing = previousMode == .browsing
    let isBrowsing = behavior.mode == .browsing
    guard wasBrowsing != isBrowsing else { return }
    send(.transcriptBrowsingChanged(isBrowsing))
  }

  func handleBehavior(_ event: TranscriptScrollBehavior.Event) {
    let previousMode = behavior.mode
    execute(behavior.handle(event))
    if behavior.mode == .following, replySelection.hasSelection, event != .userLeftBottom {
      holdFollowingForSelection()
      return
    }
    // A browsing reader the end came up to follows again: no anchor to keep.
    if behavior.mode != .browsing, !isUserScrolling {
      prependLayoutAnchor = nil
    } else if (previousMode != .browsing || prependLayoutAnchor == nil),
              !isApplyingSnapshot, !isUserScrolling, !isStartingReveal, revealGlide == nil {
      captureBrowsingLayoutAnchor()
    }
    notifyBrowsingChange(from: previousMode)
  }
}
