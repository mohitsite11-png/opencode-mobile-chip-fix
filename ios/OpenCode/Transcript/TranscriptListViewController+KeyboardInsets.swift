import QuartzCore
import UIKit

/// Bottom chrome moves as one (docs/transcript.md): the composer's drawn top
/// is the one source of truth for what covers the list's bottom.
nonisolated enum BottomChrome {
  /// The height the list rides to while the composer's top travels from
  /// `from` toward `to`: where it's drawn, held within the way (an
  /// overshoot rides to `to`). Nil when it's drawn somewhere else.
  static func ride(placed: CGFloat, from: CGFloat, to: CGFloat) -> CGFloat? {
    let toward = to - from
    guard abs(toward) > 0.5 else { return nil }
    let share = (placed - from) / toward
    guard share >= -1.5 / abs(toward) else { return nil }
    return from + toward * min(max(share, 0), 1)
  }
}

extension TranscriptListViewController {
  func updateComposerHeight(_ height: CGFloat) {
    #if DEBUG
    PhotoReturnTrace.mark("height-\(height)")
    #endif
    guard abs(height - composerHeight) > 0.5 else { return }
    let previous = composerHeight
    composerHeight = height
    guard isViewLoaded else {
      lastAppliedObstruction = bottomObstruction
      return
    }
    if !hasLaidOutContent, !isShowingEmptyRow {
      writeBottomInset()
      return
    }
    if isShowingEmptyRow {
      if var move = keyboardMove {
        let now = AnimationTimeScale.shared.now()
        let extra = height - previous
        let shiftDelta = extra / 2
        move.extraObstructions.append((start: now, delta: extra))
        if move.landsOnArrival {
          if abs(shiftDelta) > 0.25, !reduceMotion {
            addKeyboardShift(0, shiftDelta, curve: move.curve, commitsNow: true)
            move.extraShifts.append((start: now, delta: shiftDelta))
            scheduleKeyboardMoveLanding(&move)
          }
          keyboardMove = move
        } else {
          move.writes = bottomObstruction
          if abs(shiftDelta) > 0.25, !reduceMotion {
            move.extraShifts.append((start: now, delta: -shiftDelta))
            scheduleKeyboardMoveLanding(&move)
          }
          keyboardMove = move
          UIView.performWithoutAnimation {
            writeBottomInset()
            syncEmptyCellHeightIfNeeded()
          }
          if abs(shiftDelta) > 0.25, !reduceMotion {
            addKeyboardShift(-shiftDelta, 0, curve: move.curve, commitsNow: true)
          }
        }
        syncTopEdgePocketForKeyboardMove()
        reportHeaderGeometry()
        return
      }
      scheduleBottomInsetUpdate()
      return
    }
#if DEBUG
    if ProcessInfo.processInfo.arguments.contains("-lab-safe-area-trace") {
      NSLog(
        "[TranscriptInsets] bounds=%@ hostedSafe=%@ additional=%@ windowSafe=%@ composer=%.3f keyboard=%.3f",
        NSCoder.string(for: view.bounds), NSCoder.string(for: view.safeAreaInsets),
        NSCoder.string(for: additionalSafeAreaInsets),
        NSCoder.string(for: view.window?.safeAreaInsets ?? .zero), composerHeight, keyboardInset
      )
    }
#endif
    // The composer growing or collapsing with the keyboard (focus adds or
    // removes its control row and bottom padding) moves in the same animation.
    if var move = keyboardMove, move.landsOnArrival {
      let now = AnimationTimeScale.shared.now()
      let extra = height - previous
      let planned = collectionView.contentOffset.y + move.totalShift
      let minimumOffset = -collectionView.adjustedContentInset.top
      let target = move.follows && behavior.mode == .following && !isUserScrolling
        ? endOffset(for: bottomObstruction)
        : max(minimumOffset, min(planned + extra, endOffset(for: bottomObstruction)))
      let delta = target - planned
      if abs(delta) > 0.5, !isUserScrolling {
        if reduceMotion {
          UIView.performWithoutAnimation { rideOffset(to: collectionView.contentOffset.y + delta) }
        } else {
          addKeyboardShift(0, delta, curve: move.curve, commitsNow: true)
          move.extraShifts.append((start: now, delta: delta))
          scheduleKeyboardMoveLanding(&move)
        }
      }
      move.extraObstructions.append((start: now, delta: extra))
      keyboardMove = move
      syncTopEdgePocketForKeyboardMove()
      reportHeaderGeometry()
      return
    }
    if var move = keyboardMove, !move.landsOnArrival {
      let now = AnimationTimeScale.shared.now()
      let extra = height - previous
      let drawn = collectionView.contentOffset.y + move.totalShiftFrom
      let minimumOffset = -collectionView.adjustedContentInset.top
      let target: CGFloat
      if move.follows, behavior.mode == .following, !isUserScrolling {
        target = endOffset(for: bottomObstruction)
      } else if isUserScrolling {
        target = drawn >= endOffset(for: move.from) - 0.5
          ? max(minimumOffset, drawn + bottomObstruction - move.from)
          : min(drawn, endOffset(for: bottomObstruction))
      } else {
        target = max(minimumOffset, min(drawn + bottomObstruction - move.from, endOffset(for: bottomObstruction)))
      }
      let delta = target - collectionView.contentOffset.y
      move.extraObstructions.append((start: now, delta: extra))
      move.writes = bottomObstruction
      if abs(delta) > 0.5 {
        if !reduceMotion {
          move.extraShifts.append((start: now, delta: -delta))
          scheduleKeyboardMoveLanding(&move)
        }
        keyboardMove = move
        UIView.performWithoutAnimation {
          rideOffset(to: target)
          writeBottomInset()
        }
        if !reduceMotion { addKeyboardShift(-delta, 0, curve: move.curve, commitsNow: true) }
      } else {
        keyboardMove = move
        UIView.performWithoutAnimation {
          writeBottomInset()
        }
      }
      syncTopEdgePocketForKeyboardMove()
      reportHeaderGeometry()
      return
    }
    if rideComposer() { return }
    scheduleBottomInsetUpdate()
  }

  /// With no keyboard move, a composer height (each frame of its own
  /// animation, `BottomChrome.ride`) is the list's inset in the frame it's
  /// drawn, and a reader at the end stays on the end above it: nothing
  /// waits for the composer to land, and no spring chases it afterwards.
  private func rideComposer() -> Bool {
    guard hasLaidOutContent, keyboardMove == nil, behavior.mode == .following, !isUserScrolling,
          !isExecutingCommands, revealGlide == nil, sendFlights.isEmpty, growths.isEmpty, ride.deficit <= 0.5,
          !scrollEdgeBridge.sendTransition.images.isSending else { return false }
    // A spring on its way to the end reads the live end on its next frame.
    // The composer is the reader's own, so rows growing meanwhile still grow.
    if springActive {
      let sameViewport = pinnedGeometry.map { $0.width == collectionView.bounds.width && $0.height == collectionView.bounds.height } == true
      writeBottomInset()
      syncEmptyCellHeightIfNeeded()
      if sameViewport { pinnedGeometry = currentPinGeometry }
      return true
    }
    guard collectionView.contentOffset.y >= contentOffsetBounds.upperBound - 1 else { return false }
    let target = endOffset(for: bottomObstruction)
    scrollTrace?.expectOffsetChange("chrome")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    UIView.performWithoutAnimation {
      // Moved first when it comes down: a smaller inset never clamps it.
      if target < collectionView.contentOffset.y {
        moveOffset(to: target)
        writeBottomInset()
      } else {
        writeBottomInset()
        moveOffset(to: target)
      }
    }
    CATransaction.commit()
    syncEmptyCellHeightIfNeeded()
    pinnedGeometry = currentPinGeometry
    reportHeaderGeometry()
    return true
  }

  /// `-lab-scroll-trace`: follows the row at the end (or the one read)
  /// against the composer's top through a bottom chrome change.
  func watchBottomChrome(_ label: String) {
    guard let scrollTrace, isViewLoaded, !isUserScrolling else { return }
    let trackedID = behavior.mode == .following ? traceTailID() : readingStableID()
    let trackedCell = trackedID.flatMap(Self.traceItem).flatMap(visibleCell(for:))
    scrollTrace.watchChrome(label, cell: trackedCell, composerTopView: { [weak self] in self?.scrollEdgeBridge.composerTopView })
  }

  /// The keyboard is the list's content inset, never its height: the list
  /// keeps its frame under the keyboard (SwiftUI's keyboard safe area is
  /// ignored), and what the keyboard covers is added to the bottom inset
  /// here, from UIKit's own notification, while the content moves in the
  /// keyboard's own animation (`KeyboardMove`).
  var excludesKeyboardSafeArea: Bool {
    if DrawerKeyboardHold.excludesKeyboard { return true }
    var current: UIView? = view
    while let candidate = current, !(candidate is UIWindow) {
      if !candidate.isUserInteractionEnabled { return true }
      current = candidate.superview
    }
    return false
  }

  /// Freezes the transcript's bottom obstruction at its currently drawn height
  /// so a keyboard-replacing picker (`OnePickerSurface`) takes the keyboard's
  /// place without sliding or jumping the transcript.
  func holdKeyboardPlace() {
    holdReleaseFallbackWorkItem?.cancel()
    holdReleaseFallbackWorkItem = nil
    releasesHoldOnNextKeyboardShow = false
    guard isViewLoaded else {
      heldBottomObstruction = lastAppliedObstruction
      return
    }
    if keyboardMove != nil {
      let now = AnimationTimeScale.shared.now()
      let drawnObs = keyboardMove?.drawnObstruction(at: now) ?? lastAppliedObstruction
      let drawn = drawnOffset
      heldBottomObstruction = drawnObs
      landKeyboardMove(at: drawn)
    } else if heldBottomObstruction == nil {
      heldBottomObstruction = lastAppliedObstruction
    }
  }

  /// Releases a held keyboard obstruction: immediately when interrupted, quietly
  /// when the returning keyboard matches the held height, or smoothly on UIKit's
  /// keyboard curve when closing without the keyboard returning.
  func releaseKeyboardPlace(expectingKeyboardReturn: Bool, animated: Bool) {
    holdReleaseFallbackWorkItem?.cancel()
    holdReleaseFallbackWorkItem = nil
    guard let held = heldBottomObstruction else {
      releasesHoldOnNextKeyboardShow = false
      return
    }
    guard isViewLoaded else {
      releasesHoldOnNextKeyboardShow = false
      heldBottomObstruction = nil
      keyboardInset = 0
      return
    }
    let currentContrib = excludesKeyboardSafeArea ? 0 : keyboardSafeAreaContribution
    if animated, !reduceMotion, expectingKeyboardReturn, currentContrib <= 0.5, view.window != nil {
      // Wait briefly for UIKit's async XPC keyboard-show notification so we
      // never dip transiently to 0 before the returning keyboard arrives.
      releasesHoldOnNextKeyboardShow = true
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.releasesHoldOnNextKeyboardShow else { return }
        self.releasesHoldOnNextKeyboardShow = false
        self.releaseKeyboardPlace(expectingKeyboardReturn: false, animated: true)
      }
      holdReleaseFallbackWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
      return
    }

    releasesHoldOnNextKeyboardShow = false
    heldBottomObstruction = nil
    composerHeight = targetComposerHeight
    keyboardInset = currentContrib
    let targetObs = bottomObstruction
    guard abs(targetObs - held) > 0.5 else { return }

    if animated, !reduceMotion, view.window != nil, (hasLaidOutContent || isShowingEmptyRow), !excludesKeyboardSafeArea {
      let duration = lastKnownKeyboardDuration > 0 ? lastKnownKeyboardDuration : 0.25
      if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.willChange() }
      watchBottomChrome(targetObs > held ? "keyboard-up" : "keyboard-down")
      let drawn = drawnOffset
      landKeyboardMove(at: drawn)
      animateObstructionChange(
        from: held,
        drawn: drawn,
        to: targetObs,
        duration: duration,
        curve: lastKnownKeyboardCurve
      )
    } else {
      applyBottomInset()
      syncEmptyCellHeightIfNeeded()
    }
  }

  @objc func keyboardFrameWillChange(_ notification: Notification) {
    if excludesKeyboardSafeArea {
      releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
      keyboardFrameInScreen = nil
      if keyboardInset > 0 {
        moveKeyboardInset(to: 0, duration: 0, curve: UIView.AnimationCurve.easeInOut.rawValue)
      }
      return
    }
    let info = notification.userInfo
    let keyboardFrame = info?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
    if !sendFlights.isEmpty, keyboardFrame != keyboardFrameInScreen { sendFlightsInterrupted = true }
    keyboardFrameInScreen = keyboardFrame
    let duration = info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
    let curve = info?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int ?? UIView.AnimationCurve.easeInOut.rawValue
    lastKnownKeyboardDuration = duration
    lastKnownKeyboardCurve = curve
    if heldBottomObstruction != nil {
      if duration > 0, isViewLoaded {
        let timing = KeyboardCurve(probe: keyboardProbe, duration: duration, curve: curve)
        DockedKeyboard.animation = timing.swiftUIAnimation
      }
      keyboardInset = keyboardSafeAreaContribution
      if releasesHoldOnNextKeyboardShow, keyboardInset > 0.5 {
        releasesHoldOnNextKeyboardShow = false
        releaseKeyboardPlace(expectingKeyboardReturn: false, animated: duration > 0)
      }
      return
    }
    if DockedKeyboard.unanimatedStep(notification, in: view.window) != nil, keyboardMove == nil {
      // The composer holds its drawn top and glides after the keys
      // (`ComposerKeyboardStep`): what the keyboard gives or takes is the
      // composer's for now, and the list rides its height back down.
      let delta = keyboardSafeAreaContribution - keyboardInset
      composerHeight -= delta
      targetComposerHeight -= delta
    }
    keyboardMotionEnds = AnimationTimeScale.shared.now() + duration + 0.15
    moveKeyboardInset(to: keyboardSafeAreaContribution, duration: duration, curve: curve)
  }

  /// What the docked keyboard covers of the list beyond its own bottom safe
  /// area (which the composer already rests on and UIKit already insets).
  var keyboardSafeAreaContribution: CGFloat {
    // A card the keyboard is leaving or suspended behind the open drawer lays
    // out without it (`DrawerKeyboardHold`, `SessionDrawerContainer`).
    guard isViewLoaded, !excludesKeyboardSafeArea,
          let keyboard = keyboardFrameInScreen ?? DockedKeyboard.frameInScreen, let window = view.window else { return 0 }
    let screen = window.screen.coordinateSpace
    // Only a docked keyboard pushes the composer up; an undocked or floating
    // one leaves it where it is.
    guard !keyboard.isEmpty, keyboard.maxY >= screen.bounds.maxY - 1 else { return 0 }
    let list = view.convert(view.bounds, to: screen)
    let overlap = max(0, list.maxY - max(keyboard.minY, list.minY))
    return max(0, overlap - view.safeAreaInsets.bottom)
  }

  /// The composer's height above what it rests on, and the keyboard's part
  /// beneath it (or the frozen `heldBottomObstruction` while a keyboard-replacing
  /// picker covers that space): everything that covers the list's bottom beyond
  /// its safe area.
  var bottomObstruction: CGFloat { heldBottomObstruction ?? (composerHeight + keyboardInset) }

  /// What `ComposerTopEdge` currently covers above the list's own bottom safe
  /// area (composer height plus any docked keyboard safe area SwiftUI has
  /// applied to the card), in the list's own coordinate space so full-screen
  /// sessions and inset Catch Up cards measure alike.
  var placedComposerObstruction: CGFloat? {
    guard isViewLoaded, let container = scrollEdgeBridge.composerTopView?.superview,
          let window = view.window, container.window === window, view.bounds.height > 0 else { return nil }
    let listBottom = view.convert(view.bounds, to: window).maxY - view.safeAreaInsets.bottom
    let composerTop = container.convert(container.bounds, to: window).minY
    return max(0, listBottom - composerTop)
  }

  /// The bottom of the content for an obstruction: where a reader at the end
  /// stands when that much covers the list.
  private func endOffset(for obstruction: CGFloat) -> CGFloat {
    max(
      -collectionView.adjustedContentInset.top,
      collectionView.contentSize.height - collectionView.bounds.height
        + collectionView.safeAreaInsets.bottom + obstruction + trailingSpace
    )
  }

  /// Where the content is drawn now: the offset plus what the keyboard's
  /// animation adds to it at this moment.
  var drawnOffset: CGFloat {
    collectionView.contentOffset.y + (keyboardMove?.drawnShift(at: AnimationTimeScale.shared.now()) ?? 0)
  }

  private func moveKeyboardInset(to target: CGFloat, duration: TimeInterval, curve: Int) {
    guard abs(target - keyboardInset) > 0.5 else { return }
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.willChange() }
    watchBottomChrome(target > keyboardInset ? "keyboard-up" : "keyboard-down")
    // From where it's drawn: a composer change in the same turn (focus adds
    // its control row) that hasn't been written yet moves with the keyboard.
    let drawnObstruction = keyboardMove?.drawnObstruction(at: AnimationTimeScale.shared.now()) ?? lastAppliedObstruction
    let drawn = drawnOffset
    landKeyboardMove(at: drawn)
    keyboardInset = target
    if abs(targetComposerHeight - composerHeight) > 0.5,
       let placedObstruction = placedComposerObstruction {
      let placed = placedObstruction - keyboardInset
      if abs(placed - targetComposerHeight) <= 1.5 {
        composerHeight = targetComposerHeight
      }
    }
    guard isViewLoaded, hasLaidOutContent || isShowingEmptyRow, view.window != nil, duration > 0, !excludesKeyboardSafeArea else {
      applyBottomInset()
      syncEmptyCellHeightIfNeeded()
      return
    }
    animateObstructionChange(
      from: drawnObstruction,
      drawn: drawn,
      to: bottomObstruction,
      duration: duration,
      curve: curve
    )
  }

  private func animateObstructionChange(
    from drawnObstruction: CGFloat,
    drawn: CGFloat,
    to obstruction: CGFloat,
    duration: TimeInterval,
    curve: Int
  ) {
    if isShowingEmptyRow {
      let timing = KeyboardCurve(probe: keyboardProbe, duration: duration, curve: curve)
      DockedKeyboard.animation = timing.swiftUIAnimation
      scrollTrace?.endKeyboardMove()
      let measured = settledHeights[.empty] ?? 0
      let emptyFrom = fittedEmptyHeight(measured: measured, forObstruction: drawnObstruction)
      let emptyTo = fittedEmptyHeight(measured: measured, forObstruction: obstruction)
      let shift = (emptyFrom - emptyTo) / 2
      keyboardMoveGeneration += 1
      var move = KeyboardMove(
        from: drawnObstruction, to: obstruction, curve: timing, generation: keyboardMoveGeneration,
        landsOnArrival: false, writes: obstruction, shift: 0, shiftFrom: 0, follows: true
      )
      let minimumOffset = -collectionView.adjustedContentInset.top
      if shift > 0.5 {
        move.landsOnArrival = true
        move.writes = lastAppliedObstruction
        move.shift = shift
        scheduleKeyboardMoveLanding(&move)
        keyboardMove = move
        UIView.performWithoutAnimation { rideOffset(to: minimumOffset) }
        addKeyboardShift(0, shift, curve: timing)
      } else if shift < -0.5 {
        move.shiftFrom = -shift
        scheduleKeyboardMoveLanding(&move)
        keyboardMove = move
        UIView.performWithoutAnimation {
          rideOffset(to: minimumOffset)
          writeBottomInset()
          syncEmptyCellHeightIfNeeded()
        }
        addKeyboardShift(-shift, 0, curve: timing)
      } else {
        scheduleKeyboardMoveLanding(&move)
        keyboardMove = move
        UIView.performWithoutAnimation {
          rideOffset(to: minimumOffset)
          writeBottomInset()
          syncEmptyCellHeightIfNeeded()
        }
      }
      syncTopEdgePocketForKeyboardMove()
      reportHeaderGeometry()
      return
    }
    let follows = behavior.mode == .following && !isUserScrolling
    // A follower chasing the old end gives way: the keyboard's animation
    // carries a following reader onto the new one in the keyboard's own time.
    if follows, let kind = bottomSpring?.kind, kind != .jump { stopBottomSpring() }
    let minimumOffset = -collectionView.adjustedContentInset.top
    let target: CGFloat
    if follows {
      target = endOffset(for: obstruction)
    } else if isUserScrolling {
      // Under the finger what's held stays held: only a reader at the end
      // (or pulling past it) moves with it, and the end coming down onto a
      // reader just above it carries them from there.
      target = drawn >= endOffset(for: drawnObstruction) - 0.5
        ? max(minimumOffset, drawn + obstruction - drawnObstruction)
        : min(drawn, endOffset(for: obstruction))
    } else {
      // Browsing: what's on screen keeps its distance from the composer, as
      // far as the content reaches.
      target = max(minimumOffset, min(drawn + obstruction - drawnObstruction, endOffset(for: obstruction)))
    }
    let timing = KeyboardCurve(probe: keyboardProbe, duration: duration, curve: curve)
    DockedKeyboard.animation = timing.swiftUIAnimation
    if !isUserScrolling {
      let trackedID = behavior.mode == .following ? traceTailID() : readingStableID()
      let trackedCell = trackedID.flatMap(Self.traceItem).flatMap(visibleCell(for:))
      scrollTrace?.beginKeyboardMove(cell: trackedCell, composerTopView: { [weak self] in self?.scrollEdgeBridge.composerTopView })
    } else {
      scrollTrace?.endKeyboardMove()
    }
    keyboardMoveGeneration += 1
    var move = KeyboardMove(
      from: drawnObstruction, to: obstruction, curve: timing, generation: keyboardMoveGeneration,
      landsOnArrival: false, writes: obstruction, shift: 0, shiftFrom: 0, follows: follows
    )
    let shift = target - drawn
    if shift > 0.5 {
      // Moving up, the rows coming into view come from below, where the
      // keyboard still covers them: the list stays laid out where it is
      // (its rows above stay on screen), the animation alone moves it, and
      // it lands where the keyboard does.
      move.landsOnArrival = true
      move.writes = lastAppliedObstruction
      move.shift = shift
      scheduleKeyboardMoveLanding(&move)
      keyboardMove = move
      UIView.performWithoutAnimation { rideOffset(to: drawn) }
      addKeyboardShift(0, shift, curve: timing)
    } else if shift < -0.5 {
      // Moving down, the rows coming into view come from above: the list
      // is laid out where it lands at once, and the animation brings it
      // there from where it's drawn. The rows it leaves go down behind the
      // keyboard.
      move.shiftFrom = -shift
      scheduleKeyboardMoveLanding(&move)
      keyboardMove = move
      // Moved first: the smaller inset then never clamps what's drawn.
      UIView.performWithoutAnimation {
        rideOffset(to: target)
        writeBottomInset()
      }
      addKeyboardShift(-shift, 0, curve: timing)
    } else {
      scheduleKeyboardMoveLanding(&move)
      keyboardMove = move
      UIView.performWithoutAnimation {
        rideOffset(to: drawn)
        writeBottomInset()
      }
    }
    syncTopEdgePocketForKeyboardMove()
    reportHeaderGeometry()
#if DEBUG
    if ProcessInfo.processInfo.arguments.contains("-lab-safe-area-trace") {
      NSLog(
        "[TranscriptInsets] keyboard move %.1f -> %.1f offset %.1f -> %.1f duration=%.3f curve=%d %@",
        drawnObstruction, obstruction, drawn, target, duration, curve, timing.description
      )
    }
#endif
  }

  private func scheduleKeyboardMoveLanding(_ move: inout KeyboardMove) {
    keyboardMoveGeneration += 1
    move.generation = keyboardMoveGeneration
    let generation = keyboardMoveGeneration
    let duration = move.curve.duration
    let deadline = AnimationTimeScale.shared.now() + duration
    keyboardMotionEnds = max(keyboardMotionEnds, deadline + 0.15)
    // Once slow motion is used, land on the continuous clock so a speed
    // change during the keyboard ride cannot leave a stale wall-time timer.
    if AnimationTimeScale.shared.isActive {
      keyboardLandingTime = deadline
      startMotionLink()
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
      guard let self, keyboardMove?.generation == generation else { return }
      if AnimationTimeScale.shared.now() < deadline {
        keyboardLandingTime = deadline
        startMotionLink()
      } else {
        landKeyboardMove(at: nil)
      }
    }
  }

  /// Moves the list with the keyboard: not the reader's travel, so the
  /// behavior hears of it before the move reports a scroll.
  private func rideOffset(to y: CGFloat) {
    let moved = y - collectionView.contentOffset.y
    guard abs(moved) > 0.01 else { return }
    handleBehavior(.viewportRode(by: moved))
    moveOffset(to: y)
    if var anchor = prependLayoutAnchor {
      anchor.screenY -= moved
      prependLayoutAnchor = anchor
    }
  }

  /// Subviews UIKit pins to the scroll view's viewport (the top-edge pocket
  /// and its backdrop). Because `KeyboardMove` animates `collectionView.layer`'s
  /// `bounds.origin.y` additively on the render server while holding the model
  /// `bounds.origin.y` steady, those subviews need the matching additive
  /// `position.y` animation so they stay pinned to the top of the viewport.
  private var viewportPinnedSubviews: [UIView] {
    collectionView.subviews.filter { subview in
      guard !(subview is UICollectionReusableView), subview !== keyboardProbe else { return false }
      return abs(subview.bounds.width - collectionView.bounds.width) < 1
        && abs(subview.bounds.height - collectionView.bounds.height) < 1
    }
  }

  /// Keeps the top-edge pocket aligned with `collectionView.bounds.minY` and
  /// visible whenever the keyboard's move places content under the header.
  func syncTopEdgePocketForKeyboardMove() {
    guard let move = keyboardMove, !collectionView.topEdgeEffect.isHidden else { return }
    let planned = collectionView.contentOffset.y + (move.landsOnArrival ? move.totalShift : 0)
    let visual = max(planned, drawnOffset)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for subview in viewportPinnedSubviews {
      if abs(subview.frame.minY - collectionView.bounds.minY) > 0.5 {
        subview.frame.origin.y = collectionView.bounds.minY
      }
      if visual > -collectionView.safeAreaInsets.top + 1 {
        for child in subview.subviews where String(describing: type(of: child)).contains("EdgeEffect") {
          child.layer.removeAnimation(forKey: "opacity")
          if child.alpha < 1 { child.alpha = 1 }
        }
      }
    }
    CATransaction.commit()
  }

  private func removeKeyboardShiftAnimations() {
    for key in collectionView.layer.animationKeys() ?? [] where key.hasPrefix("keyboard-move-") {
      collectionView.layer.removeAnimation(forKey: key)
    }
    for subview in collectionView.subviews where !(subview is UICollectionReusableView) {
      for key in subview.layer.animationKeys() ?? [] where key.hasPrefix("keyboard-move-") {
        subview.layer.removeAnimation(forKey: key)
      }
    }
  }

  /// Adds the keyboard's animation of the content's position: additive, on
  /// the list's bounds, a copy of the animation UIKit made for the keyboard,
  /// so the render server moves the content, the keyboard and the composer
  /// in the same frames whatever the main thread is doing.
  private func addKeyboardShift(_ from: CGFloat, _ to: CGFloat, curve: KeyboardCurve, commitsNow: Bool = false) {
    guard let animation = curve.animation(keyPath: "bounds.origin.y", from: from, to: to, on: collectionView.layer, commitsNow: commitsNow) else { return }
    keyboardShiftKeys += 1
    let key = "keyboard-move-\(keyboardShiftKeys)"
    collectionView.layer.add(animation, forKey: key)
    for subview in viewportPinnedSubviews {
      if abs(subview.frame.minY - collectionView.bounds.minY) > 0.5 {
        UIView.performWithoutAnimation {
          subview.frame.origin.y = collectionView.bounds.minY
        }
      }
      if let pin = curve.animation(keyPath: "position.y", from: from, to: to, on: subview.layer, commitsNow: commitsNow) {
        subview.layer.add(pin, forKey: key)
      }
    }
  }

  /// The keyboard's move lands: the list stands where it was drawn (`at`,
  /// a move cut short by another) or where the move was going, with the
  /// inset of what the keyboard now covers.
  func landKeyboardMove(at drawn: CGFloat?) {
    #if DEBUG
    PhotoReturnTrace.mark("land-start")
    defer { PhotoReturnTrace.mark("land-end") }
    #endif
    keyboardLandingTime = nil
    guard var move = keyboardMove else { return }
    keyboardMove = nil
    let lateComposerDelta = targetComposerHeight - composerHeight
    if abs(targetComposerHeight - composerHeight) > 0.5 {
      let extra = targetComposerHeight - composerHeight
      composerHeight = targetComposerHeight
      if move.landsOnArrival {
        move.extraShifts.append((start: AnimationTimeScale.shared.now(), delta: extra))
      }
    }
    let offset = collectionView.contentOffset.y
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    removeKeyboardShiftAnimations()
    UIView.performWithoutAnimation {
      if isShowingEmptyRow {
        writeBottomInset()
        syncEmptyCellHeightIfNeeded()
        rideOffset(to: -collectionView.adjustedContentInset.top)
      } else if let drawn {
        // Moved first: a smaller inset then never clamps what's drawn.
        rideOffset(to: drawn)
        writeBottomInset()
      } else if move.landsOnArrival {
        writeBottomInset()
        // A following reader lands on the live end (rows may have arrived),
        // unless an arrival spring or growth ride is mid-way there.
        let glidesToArrival = springActive || ride.deficit > 0.5
        let landing = move.follows && behavior.mode == .following && !isUserScrolling && !glidesToArrival
          ? endOffset(for: bottomObstruction) : offset + move.totalShift
        if move.follows, behavior.mode == .following, !isUserScrolling,
           drawn == nil, !reduceMotion, abs(lateComposerDelta) > 0.5 {
          // This measurement never joined the keyboard animation. Land the
          // distance that did animate, then let the normal retargetable spring
          // take up the new attachment height instead of snapping to it.
          moveOffset(to: landing - lateComposerDelta)
          springToBottom(kind: .keyboard)
        } else if move.follows {
          moveOffset(to: landing)
        } else {
          rideOffset(to: landing)
        }
      } else {
        writeBottomInset()
      }
      for subview in viewportPinnedSubviews where abs(subview.frame.minY - collectionView.bounds.minY) > 0.5 {
        subview.frame.origin.y = collectionView.bounds.minY
      }
    }
    CATransaction.commit()
    guard drawn == nil else { return }
    if collectionView.contentOffset.y <= -collectionView.safeAreaInsets.top + 1 {
      collectionView.setNeedsLayout()
    }
    scrollTrace?.endKeyboardMove()
    if move.follows, behavior.mode == .following, !isUserScrolling {
      pinnedGeometry = currentPinGeometry
    }
    reportHeaderGeometry()
    reportLayoutChanged()
  }

  func applyBottomInset() {
    // A rising keyboard's move owns the inset until it lands.
    if keyboardMove?.landsOnArrival == true { return }
    // A composer that shrinks under the reader's finger must not clamp the
    // view beneath it: let the behavior hold space for the new viewport
    // before the inset lands.
    if isUserScrolling, hasLaidOutContent, !isExecutingCommands {
      reportLayoutChanged()
    }
    let composerMoved = bottomObstruction - lastAppliedObstruction
    let follows = behavior.mode == .following && hasLaidOutContent && !isUserScrolling
    let composerOnly = follows && AnimationTimeScale.shared.now() > keyboardMotionEnds
    // A pill or banner appearing above the composer arrives as one final
    // height while SwiftUI animates it in: ride it with the spring, started
    // first so the inset's own re-pin defers to it.
    if composerOnly, !reduceMotion, composerMoved > 0.5, composerMoved < collectionView.bounds.height / 2 {
      springToBottom(kind: .viewport)
    }
    let offsetBefore = collectionView.contentOffset.y
    let endBefore = contentOffsetBounds.upperBound
    let wasPinned = pinnedGeometry == currentPinGeometry
    guard writeBottomInset() != nil else {
      syncEmptyCellHeightIfNeeded()
      return
    }
    syncEmptyCellHeightIfNeeded()
    guard follows else {
      // A composer shrinking under a browsing reader at the end: UIKit's
      // clamp is undone, and the behavior settles them onto it.
      if behavior.mode == .browsing, revealGlide == nil, hasLaidOutContent, !isUserScrolling, !isExecutingCommands {
        if collectionView.contentOffset.y < offsetBefore - 0.01 { moveOffset(to: offsetBefore) }
        reportLayoutChanged()
      }
      return
    }
    if composerOnly {
      // The composer is the reader's own; its change is accounted for here.
      if wasPinned { pinnedGeometry = currentPinGeometry }
      if composerMoved > 0.5, reduceMotion || composerMoved >= collectionView.bounds.height / 2 {
        // No spring to ride (Reduce Motion, or a growth too tall for one,
        // like a request dock): land on the end above it at once.
        pinToBottom()
      }
      if composerMoved < -0.5, !reduceMotion, let kind = bottomSpring?.kind, kind == .arrival || kind == .viewport {
        // A follower already gliding to the end (a send's new row) rides the
        // collapse down with the composer: held, the glide would pass the
        // shrunken end and drift back, turning the rows around.
        scrollTrace?.expectOffsetChange("chrome")
        moveOffset(to: max(contentOffsetBounds.lowerBound, offsetBefore + contentOffsetBounds.upperBound - endBefore))
      } else if composerMoved < -0.5 {
        // UIKit may already have clamped the reader down with the inset.
        if collectionView.contentOffset.y < offsetBefore - 0.01 {
          scrollTrace?.expectOffsetChange("hold")
          moveOffset(to: offsetBefore)
        }
        settleShrunkEnd()
      }
    } else {
      reportLayoutChanged()
    }
  }

  /// Writes the bottom inset (the composer and the keyboard beneath it, plus
  /// space held under the finger) and reports how far the obstruction moved
  /// since the last write.
  @discardableResult
  func writeBottomInset() -> (composerMoved: CGFloat, keyboardMoved: Bool)? {
    // A rising keyboard's move keeps what the list is laid out for until it lands.
    let obstruction = keyboardMove?.landsOnArrival == true ? keyboardMove?.writes ?? bottomObstruction : bottomObstruction
    let inset = obstruction + trailingSpace
    let moved = obstruction - lastAppliedObstruction
    lastAppliedObstruction = obstruction
    let keyboardMoved = keyboardMove != nil
    guard collectionView.contentInset.bottom != inset
      || collectionView.verticalScrollIndicatorInsets.bottom != inset else { return nil }
    isMovingOffset = true
    defer { isMovingOffset = false }
    UIView.performWithoutAnimation {
      collectionView.contentInset.bottom = inset
      collectionView.verticalScrollIndicatorInsets.bottom = inset
    }
    return (moved, keyboardMoved)
  }

  func scheduleBottomInsetUpdate() {
    guard !bottomInsetUpdateScheduled else { return }
    bottomInsetUpdateScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      bottomInsetUpdateScheduled = false
      applyBottomInset()
    }
  }
}
