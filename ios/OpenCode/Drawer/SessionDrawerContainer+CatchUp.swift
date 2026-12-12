import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

extension SessionDrawerViewController {
  // MARK: Catch-up stack

  func dismissCard(_ disposition: HomeFeature.CatchUpDisposition) {
    finishModeTransition()
    stack.fling(disposition)
  }

  func undoCard() {
    finishModeTransition()
    stack.undo()
  }

  /// `returnsToDrawer`: the stack ends by going back to the open drawer it
  /// was opened from (Back, or finishing the stack), rather than onto the session.
  /// Under Reduce Motion, entering and leaving land at once under a
  /// cross-fade (`Motion.reduced`) instead of morphing.
  func updateCatchUp(_ stage: CatchUpStage?, returnsToDrawer: Bool = false, animated: Bool) {
    let togglesMode = (stage != nil) != (catchUp != nil)
    crossFadesUnderReduceMotion(animated && reducedMotion && togglesMode) { [self] in
      applyCatchUp(stage, returnsToDrawer: returnsToDrawer, animated: animated && !reducedMotion)
    }
  }

  private func applyCatchUp(_ stage: CatchUpStage?, returnsToDrawer: Bool, animated: Bool) {
    let previous = catchUp
    guard stage != nil || previous != nil else { return }
    let togglesMode = (stage != nil) != (previous != nil)
    if togglesMode {
      // A drag under way belonged to the other mode: neither the stack nor
      // the drawer takes the rest of it.
      cancelPanInFlight()
      // Set first, so a return to the drawer cut short by Catch Up opening
      // again knows it never arrived.
      catchUp = stage
      finishModeTransition()
    }
    if stage != nil, previous == nil {
      keyboardHold.letGo()
      if isPresented {
        isPresented = false
        onPresentationChanged(false)
      }
      // Catch-up takes over from the drawer; that is not a close to feel.
      restsOpen = false
      isCardMoving = false
      // Keep a closing drawer's offset; the inset animation carries it home.
      _ = stopAnimationAtCurrentOffset()
    }
    catchUp = stage
    // Catching up takes the whole screen; afterwards the sidebar returns.
    if sidebarShown != nil { fullCardConstraints[0].constant = sidebarVisible ? drawerWidth : 0 }
    switch (previous, stage) {
    case (nil, let stage?):
      stack.begin(stage)
      setCatchingUp(true, animated: animated)
    case (_?, nil) where returnsToDrawer && sidebarShown == nil:
      // The card behind fades with the stage instead of vanishing; a last
      // card still flying (Catch Up finished) carries on out.
      stack.end(keepsPreview: true, keepsFlight: true)
      returnToDrawer(animated: animated)
    case (_?, nil):
      stack.end(keepsPreview: animated)
      setCatchingUp(false, animated: animated)
    case (_?, let stage?):
      stack.update(stage)
    case (nil, nil):
      break
    }
  }

  /// Morphs the card between full screen and its inset stack position. The
  /// hosted session changes at the same moment, so the outgoing screen rides
  /// along as a fading snapshot instead of popping.
  private func setCatchingUp(_ catchingUp: Bool, animated: Bool) {
    let wasShowingCard = cardView.alpha > 0.01
    let stackFrame = cardView.frame
    let stackRadius = cardView.layer.cornerRadius
    let stackBorder = (width: cardView.layer.borderWidth, color: cardView.layer.borderColor)
    let startOffset = cardView.transform.tx
    let startRadius = cardView.layer.cornerRadius
    let entersCatchUp = catchingUp && animated
    let opensIntoSession = !catchingUp && wasShowingCard && animated
    let finishesIntoSession = !catchingUp && !wasShowingCard && animated
    let composerStripHeight: CGFloat = 68
    let preCapturedSnapshot = pendingExitSnapshot
    pendingExitSnapshot = nil
    let prePinnedScroll = pendingTopPinnedScroll
    pendingTopPinnedScroll = nil
    let cardSnapshot = animated && wasShowingCard
      ? (opensIntoSession ? (preCapturedSnapshot ?? contentHost.view.snapshotView(afterScreenUpdates: false)) : cardView.snapshotView(afterScreenUpdates: false))
      : nil
    let outgoing = entersCatchUp ? cardSnapshot : nil
    let composerSlice: UIView?
    let composerSnapshot: UIView?
    if opensIntoSession, let cardSnapshot {
      let clip = UIView()
      clip.clipsToBounds = true
      clip.addSubview(cardSnapshot)
      composerSlice = clip
      composerSnapshot = cardSnapshot
    } else {
      composerSlice = nil
      composerSnapshot = nil
    }
    let stage = (!catchingUp && animated) ? chromeHost.view.snapshotView(afterScreenUpdates: false) : nil
    for replicant in [outgoing, composerSlice, stage].compactMap({ $0 }) {
      replicant.isUserInteractionEnabled = false
      replicant.accessibilityElementsHidden = true
    }
    if entersCatchUp, let outgoing {
      outgoing.frame = cardView.bounds
      outgoing.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      outgoing.contentMode = .scaleAspectFill
      outgoing.clipsToBounds = true
      outgoing.alpha = startOffset > 0 ? 0 : 1
      cardView.addSubview(outgoing)
    }
    // Pre-shift a top-resting transcript before unlocking full-screen safe-area
    // insets so UIScrollView's top-inset adjustment moves contentOffset upward
    // toward `-adjustedContentInset.top` instead of triggering the bottom-clamp
    // keyboard spring in `TranscriptListViewController.scrollViewDidScroll`.
    let topPinnedScroll = catchingUp ? nil : (prePinnedScroll ?? preShiftTopRestingTranscript())
    NSLayoutConstraint.deactivate(catchingUp ? fullCardConstraints : insetCardConstraints)
    NSLayoutConstraint.activate(catchingUp ? insetCardConstraints : fullCardConstraints)
    if catchingUp {
      if chromeHost.view.isHidden {
        chromeHost.view.alpha = animated ? CatchUpMotionStart.prerenderAlpha : 0
      }
      chromeHost.view.isHidden = false
      chromeHost.view.isUserInteractionEnabled = true
    } else {
      chromeHost.view.isHidden = true
      chromeHost.view.alpha = 0
      if !animated, let pendingChrome {
        chromeHost.rootView = pendingChrome
        self.pendingChrome = nil
      }
      if let stage {
        stage.frame = chromeHost.view.frame
        view.insertSubview(stage, aboveSubview: chromeHost.view)
      }
    }
    if !catchingUp, sidebarVisible {
      // Catching up kept the phone pose; the sidebar shows at rest.
      drawerHost.view.transform = .identity
      drawerHost.view.alpha = 1
      drawerDimView.alpha = 0
      setDrawerAvailable(true)
    }
    cardView.locksSafeAreaInsets = catchingUp
    contentHost.safeAreaRegions = catchingUp ? .keyboard : (DrawerKeyboardHold.excludesKeyboard ? .container : .all)
    let radius = catchUpCornerRadius
    let display = displayCornerRadius
    stack.cornerRadius = radius
    applyCardBorder()
    let showsCard = !catchingUp || catchUp?.cardID != nil
    var mask: UIView?
    var border: UIView?
    var composerCover: UIView?
    var composerEndFrame = CGRect.zero
    var openStartTransform: CGAffineTransform?
    var fades: [UIViewPropertyAnimator] = []
    if entersCatchUp {
      // Lay out the inset card at identity transform before animating from the
      // open drawer offset so UIKit never interpolates Auto Layout bounds
      // across a non-identity transform or double-exposes the two headers.
      UIView.performWithoutAnimation {
        cardView.transform = .identity
        view.layoutIfNeeded()
        cardView.layoutIfNeeded()
        contentHost.view.layoutIfNeeded()
        chromeHost.view.layoutIfNeeded()
        outgoing?.frame = cardView.bounds
        cardView.layer.cornerRadius = startRadius > 0 ? startRadius : radius
        cardView.transform = CGAffineTransform(translationX: startOffset, y: 0)
      }
    } else if opensIntoSession {
      // Lay out the opened session at full screen once and animate `cardView.layer`
      // from its inset stack pose while keeping `cardView.transform == .identity`
      // in UIKit so child view controllers keep their full-screen safe-area insets.
      UIView.performWithoutAnimation {
        cardView.transform = .identity
        view.layoutIfNeeded()
        cardView.layoutIfNeeded()
        contentHost.view.layoutIfNeeded()
        contentHost.view.setNeedsLayout()
        contentHost.view.layoutIfNeeded()
        Self.restoreTopRestingTranscriptIfNeeded(topPinnedScroll)
        let fullFrame = cardView.frame
        let safeTop = max(cardView.safeAreaInsets.top, view.safeAreaInsets.top)
        let safeBottom = max(cardView.safeAreaInsets.bottom, view.safeAreaInsets.bottom)
        let scale = max(stackFrame.width / max(fullFrame.width, 1), 0.01)
        let cardTop = safeTop + TranscriptMetrics.clustered - CatchUpMetrics.composerInset / scale
        let startRectInCard = CGRect(
          x: 0,
          y: cardTop,
          width: fullFrame.width,
          height: stackFrame.height / scale
        )
        let tx = stackFrame.midX - fullFrame.midX
        let ty = stackFrame.minY - (fullFrame.minY + fullFrame.height / 2 + (cardTop - fullFrame.height / 2) * scale)
        let scaledRadius = stackRadius / scale
        cardView.layer.cornerRadius = display
        (mask, border) = installCardFrameMaskAndBorder(
          frame: startRectInCard,
          cornerRadius: scaledRadius,
          borderWidth: stackBorder.width / scale,
          borderColor: stackBorder.color
        )
        let sliceHeight = min(composerStripHeight, stackFrame.height)
        let scaledComposerHeight = sliceHeight / scale
        if let composerSlice {
          let startSliceTop = startRectInCard.maxY - scaledComposerHeight
          let endSliceTop = CatchUpMetrics.composerLandingTop(screenHeight: fullFrame.height, safeBottom: safeBottom, stripHeight: sliceHeight)
          let insetDelta = max(ComposerTunables.horizontalMargin.value - CatchUpMetrics.composerClearance.left, 0)
          let cover = UIView(
            frame: CGRect(
              x: 0,
              y: startSliceTop,
              width: fullFrame.width,
              height: fullFrame.height - startSliceTop
            )
          )
          cover.backgroundColor = ThemePalette.uiCanvas
          cover.isUserInteractionEnabled = false
          cover.accessibilityElementsHidden = true
          cardView.insertSubview(cover, belowSubview: dimmingView)
          composerCover = cover
          composerSlice.frame = CGRect(
            x: 0,
            y: startSliceTop,
            width: fullFrame.width,
            height: scaledComposerHeight
          )
          composerSnapshot?.frame = CGRect(
            x: 0,
            y: scaledComposerHeight - startRectInCard.height,
            width: fullFrame.width,
            height: startRectInCard.height
          )
          composerEndFrame = CGRect(
            x: insetDelta,
            y: endSliceTop,
            width: max(fullFrame.width - insetDelta * 2, 1),
            height: sliceHeight
          )
          cardView.insertSubview(composerSlice, belowSubview: dimmingView)
        }
        openStartTransform = CGAffineTransform(translationX: tx, y: ty).scaledBy(x: scale, y: scale)
      }
    } else if finishesIntoSession {
      // Lay out the returning session at full screen before revealing it so its
      // header, transcript, and composer never reflow or clip mid-flight.
      UIView.performWithoutAnimation {
        view.layoutIfNeeded()
        cardView.layoutIfNeeded()
        contentHost.view.layoutIfNeeded()
        Self.restoreTopRestingTranscriptIfNeeded(topPinnedScroll)
        let scale = DrawerDepth.scale(progress: 0, reducedMotion: false)
        cardView.layer.cornerRadius = max(display, radius)
        cardView.transform = CGAffineTransform(translationX: 0, y: 18).scaledBy(x: scale, y: scale)
        cardView.alpha = CatchUpMotionStart.prerenderAlpha
      }
    }
    let changes = {
      if !entersCatchUp, !opensIntoSession, !finishesIntoSession {
        self.view.layoutIfNeeded()
        if !catchingUp {
          self.cardView.layoutIfNeeded()
          self.contentHost.view.layoutIfNeeded()
          Self.restoreTopRestingTranscriptIfNeeded(topPinnedScroll)
        }
      }
      if catchingUp {
        self.chromeHost.view.alpha = 1
        self.chromeHost.view.transform = .identity
        let closedScale = DrawerDepth.scale(progress: 0, reducedMotion: self.reducedMotion || !self.recedes)
        self.drawerHost.view.transform = CGAffineTransform(scaleX: closedScale, y: closedScale)
        self.drawerHost.view.alpha = 0
        self.drawerDimView.alpha = self.sidebarShown != nil
          ? 0
          : DrawerDim.alpha(progress: 0, maximum: DrawerDim.maximum(for: self.traitCollection))
      }
      if opensIntoSession {
        mask?.frame = self.cardView.bounds
        mask?.layer.cornerRadius = display
        border?.frame = self.cardView.bounds
        border?.layer.cornerRadius = display
        border?.alpha = 0
        if composerEndFrame != .zero {
          composerSlice?.frame = composerEndFrame
          composerSnapshot?.frame = CGRect(
            x: 0,
            y: composerEndFrame.height - stackFrame.height,
            width: composerEndFrame.width,
            height: stackFrame.height
          )
          composerCover?.frame = CGRect(
            x: 0,
            y: composerEndFrame.minY,
            width: self.cardView.bounds.width,
            height: max(self.cardView.bounds.height - composerEndFrame.minY, 0)
          )
        }
      } else {
        self.cardView.layer.cornerRadius = catchingUp ? radius : 0
        self.cardView.transform = .identity
      }
      self.cardView.alpha = showsCard ? 1 : 0
      self.dimmingView.alpha = 0
    }
    let completion = {
      for fade in fades where fade.state == .active { fade.stopAnimation(true) }
      self.cardView.layer.removeAnimation(forKey: "catchUpOpenTransform")
      outgoing?.removeFromSuperview()
      composerSlice?.removeFromSuperview()
      composerCover?.removeFromSuperview()
      stage?.removeFromSuperview()
      border?.removeFromSuperview()
      if self.cardView.mask === mask { self.cardView.mask = nil }
      self.chromeHost.view.transform = .identity
      self.drawerHost.view.alpha = 1
      if catchingUp {
        self.stack.revealPreview(animated: animated)
        self.setDrawerAvailable(false)
        self.applyAccessibilityAndHitTesting(drawerProgress: 0)
      } else {
        self.stack.releasePreview()
        self.cardView.layer.cornerRadius = 0
        if let pendingChrome = self.pendingChrome {
          self.chromeHost.rootView = pendingChrome
          self.pendingChrome = nil
        }
        if let pendingDrawer = self.pendingDrawer {
          self.drawerHost.rootView = pendingDrawer
          self.pendingDrawer = nil
        }
        self.apply(offset: 0)
        self.layoutSidebar(animated: false)
      }
      self.chromeHost.view.isHidden = !catchingUp
      if catchingUp {
        self.contentHost.view.isUserInteractionEnabled = showsCard
      } else {
        // The session is the reader's again: every page in the card, not
        // just its root, takes touches, and the open drawer Catch Up began
        // from no longer holds them.
        self.setContentTouches(true)
      }
    }
    guard animated else {
      changes()
      completion()
      return
    }
    // A mode change is a full-screen change (`Motion.surface`); finishing,
    // the session coming back from faint, is Catch Up's signature finish.
    let animator = finishesIntoSession
      ? CatchUpFinishTunables.sessionReturnAnimator()
      : Motion.surface.propertyAnimator(reduceMotion: false)
    animator.addAnimations(changes)
    animator.addCompletion { [weak self, weak animator] _ in
      completion()
      if self?.modeAnimator === animator { self?.modeAnimator = nil }
    }
    modeAnimator = animator
    if !opensIntoSession {
      modeStart.hold(animator)
    }
    // What leaves fades on `swap`'s exit, on the frame the new mode starts
    // (`CatchUpMotionStart` holds them all on that first frame).
    func fadeOut(_ changes: @escaping () -> Void) {
      let fade = Motion.swap.propertyAnimator(.exit, reduceMotion: false)
      fade.addAnimations(changes)
      fades.append(fade)
      if !opensIntoSession {
        modeStart.hold(fade)
      }
    }
    if !catchingUp {
      let previewCard = stack.previewCard
      fadeOut { previewCard.alpha = 0 }
      fadeOut {
        stage?.alpha = 0
        if finishesIntoSession {
          stage?.transform = CGAffineTransform(scaleX: 1.04, y: 1.04)
        }
      }
    }
    // A brief handoff: long enough to read as one surface, short enough
    // that the two sessions never linger as a double exposure.
    if let outgoing {
      fadeOut { outgoing.alpha = 0 }
    }
    if opensIntoSession {
      animator.startAnimation()
      if let openStartTransform {
        let base = (mask?.layer.animation(forKey: "cornerRadius") as? CABasicAnimation)
          ?? mask?.layer.animationKeys()?.compactMap { mask?.layer.animation(forKey: $0) as? CABasicAnimation }.first
        if let transformAnim = base?.copy() as? CABasicAnimation {
          transformAnim.keyPath = "transform"
          transformAnim.fromValue = NSValue(caTransform3D: CATransform3DMakeAffineTransform(openStartTransform))
          transformAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
          transformAnim.isAdditive = false
          transformAnim.isRemovedOnCompletion = true
          transformAnim.fillMode = .backwards
          cardView.layer.add(transformAnim, forKey: "catchUpOpenTransform")
        }
      }
      for fade in fades { fade.startAnimation() }
    } else {
      modeStart.start(on: view) { [weak self, weak animator] in animator != nil && self?.modeAnimator === animator }
    }
  }

  /// Leaving Catch Up for the drawer it was opened from: entering, in
  /// reverse. The stage fades as the list comes forward again, and the card
  /// slides aside to the open drawer's pose. The returning session is laid
  /// out full screen at once and the card's stack frame is a mask that grows
  /// to its full bounds, so nothing inside reflows, stretches, or shows twice;
  /// the stack's session only lingers as a brief snapshot in that frame.
  ///
  /// Touches, accessibility, and the keyboard take the open drawer's pose
  /// from the first frame; only the picture is still moving.
  private func returnToDrawer(animated: Bool) {
    let prePinnedScroll = pendingTopPinnedScroll
    pendingTopPinnedScroll = nil
    pendingExitSnapshot = nil
    let wasShowingCard = cardView.alpha > 0.01
    let stackFrame = cardView.frame
    let stackRadius = cardView.layer.cornerRadius
    let stackBorder = (width: cardView.layer.borderWidth, color: cardView.layer.borderColor)
    let outgoing = animated && wasShowingCard ? cardView.snapshotView(afterScreenUpdates: false) : nil
    // The stage fades as a picture of itself: live glass (a just-pressed
    // Done) draws at full strength as its view's opacity nears zero.
    let stage = animated ? chromeHost.view.snapshotView(afterScreenUpdates: false) : nil
    for replicant in [outgoing, stage].compactMap({ $0 }) {
      replicant.isUserInteractionEnabled = false
      replicant.accessibilityElementsHidden = true
    }
    isPresented = true
    NSLayoutConstraint.deactivate(insetCardConstraints)
    NSLayoutConstraint.activate(fullCardConstraints)
    cardView.locksSafeAreaInsets = false
    contentHost.safeAreaRegions = DrawerKeyboardHold.excludesKeyboard ? .container : .all
    stack.cornerRadius = catchUpCornerRadius
    applyCardBorder()
    chromeHost.view.isHidden = true
    chromeHost.view.alpha = 0
    if let pendingChrome {
      chromeHost.rootView = pendingChrome
      self.pendingChrome = nil
    }
    if let stage {
      stage.frame = chromeHost.view.frame
      view.insertSubview(stage, aboveSubview: chromeHost.view)
    }
    // The open drawer's pose for everything but the picture: the session
    // gives up touches and the keyboard, and the card's cover closes the
    // drawer. VoiceOver moves from the vanished stage into the list a turn
    // later, once the motion is committed: rebuilding the list's
    // accessibility can take a few frames, and the motion mustn't wait on it.
    setContentInteractive(false)
    setDrawerAvailable(true)
    dimmingView.isUserInteractionEnabled = true
    let showAccessibility = { [weak self] in
      guard let self, self.catchUp == nil, self.sidebarShown == nil, self.isPresented else { return }
      self.applyAccessibilityAndHitTesting(drawerProgress: 1)
      self.postScreenChanged(self.drawerHost.view)
    }
    if animated { DispatchQueue.main.async(execute: showAccessibility) } else { showAccessibility() }
    let display = displayCornerRadius
    var mask: UIView?
    var border: UIView?
    var fades: [UIViewPropertyAnimator] = []
    let completion = { [weak self] in
      guard let self else { return }
      // Landing early (a drag, a row, Catch Up again) stops the fades too.
      for fade in fades where fade.state == .active { fade.stopAnimation(true) }
      self.drawerHost.view.layer.removeAnimation(forKey: Self.returnFadeKey)
      self.contentHost.view.layer.removeAnimation(forKey: Self.returnFadeKey)
      outgoing?.removeFromSuperview()
      stage?.removeFromSuperview()
      border?.removeFromSuperview()
      if self.cardView.mask === mask { self.cardView.mask = nil }
      self.stack.releasePreview()
      self.cardView.alpha = 1
      self.contentHost.view.alpha = 1
      self.drawerHost.view.alpha = 1
      self.isCardMoving = false
      // Cut short by Catch Up opening again or the drawer becoming a
      // sidebar: that owns the card now, and the drawer never arrived.
      guard self.catchUp == nil, self.sidebarShown == nil else { return }
      self.apply(offset: self.drawerWidth)
      self.setDrawerAvailable(true)
      self.setContentInteractive(false)
      self.arrive(open: true)
    }
    UIView.performWithoutAnimation {
      cardView.transform = .identity
      view.layoutIfNeeded()
      cardView.layoutIfNeeded()
      contentHost.view.layoutIfNeeded()
      Self.restoreTopRestingTranscriptIfNeeded(prePinnedScroll)
      guard animated else { return }
      // The list starts where entering left it: receded and faded out.
      let closedScale = DrawerDepth.scale(progress: 0, reducedMotion: reducedMotion || !recedes)
      drawerHost.view.transform = CGAffineTransform(scaleX: closedScale, y: closedScale)
      // The open drawer's own dim is none; a black one fading out under the
      // stage would flash dark in light mode.
      drawerDimView.alpha = 0
      cardView.layer.cornerRadius = display
      // Finished (no card showing): the session comes back from faint, so
      // its first frame is drawn while the pose holds.
      if !wasShowingCard { cardView.alpha = CatchUpMotionStart.prerenderAlpha }
      dimmingView.alpha = 0
      (mask, border) = installCardFrameMaskAndBorder(
        frame: stackFrame,
        cornerRadius: stackRadius,
        borderWidth: stackBorder.width,
        borderColor: stackBorder.color
      )
      if let outgoing {
        outgoing.frame = stackFrame
        cardView.insertSubview(outgoing, belowSubview: dimmingView)
      }
    }
    guard animated else {
      completion()
      return
    }
    isCardMoving = true
    let target = drawerWidth
    let animator = Motion.surface.propertyAnimator(reduceMotion: false)
    animator.addAnimations { [weak self] in
      guard let self else { return }
      self.drawerHost.view.transform = .identity
      mask?.frame = self.cardView.bounds
      mask?.layer.cornerRadius = display
      border?.frame = self.cardView.bounds
      border?.layer.cornerRadius = display
      border?.alpha = 0
      self.cardView.transform = CGAffineTransform(translationX: target, y: 0)
      self.cardView.alpha = 1
      self.dimmingView.alpha = 1
    }
    animator.addCompletion { [weak self, weak animator] _ in
      completion()
      if self?.modeAnimator === animator { self?.modeAnimator = nil }
    }
    modeAnimator = animator
    modeStart.hold(animator)
    // The stage and the card behind leave on `swap`'s exit as the list they
    // cover comes forward on its entrance, on the same frame: the exit is
    // the quicker, so the list never shows through them.
    func fadeOut(_ changes: @escaping () -> Void) {
      let fade = Motion.swap.propertyAnimator(.exit, reduceMotion: false)
      fade.addAnimations(changes)
      fades.append(fade)
      modeStart.hold(fade)
    }
    let previewCard = stack.previewCard
    fadeOut { previewCard.alpha = 0 }
    fadeOut { stage?.alpha = 0 }
    // Fade-ins keep their views at full opacity in the model, so the list
    // takes touches and the session lays out from the first frame.
    modeStart.holdFadeIn(drawerHost.view, key: Self.returnFadeKey)
    if let outgoing {
      // The two sessions swap through the card's own background: the stack's
      // leaves quicker than the returning one arrives.
      fadeOut { outgoing.alpha = 0 }
      modeStart.holdFadeIn(contentHost.view, key: Self.returnFadeKey)
    }
    modeStart.start(on: view) { [weak self, weak animator] in animator != nil && self?.modeAnimator === animator }
  }

  private static var returnFadeKey: String { "catch-up-return-fade" }

  private func cancelPanInFlight() {
    guard isPanInFlight else { return }
    isPanInFlight = false
    endReveal()
    ignoresPanUntilItEnds = true
    panRecognizer.isEnabled = false
    panRecognizer.isEnabled = true
  }

  /// Hand ownership from the full-screen morph to the card choreography.
  /// Finishing (rather than cancelling) also removes the outgoing snapshot.
  func finishModeTransition() {
    modeStart.finish()
    guard let animator = modeAnimator else { return }
    modeAnimator = nil
    guard animator.state == .active else { return }
    animator.stopAnimation(false)
    animator.finishAnimation(at: .end)
  }

  func applyCardBorder() {
    let catchingUp = catchUp != nil
    let width: CGFloat = traitCollection.userInterfaceStyle == .dark
      ? 1
      : 1 / max(traitCollection.displayScale, 1)
    cardView.layer.borderWidth = catchingUp ? width : 0
    cardView.layer.borderColor = CatchUpMetrics.borderColor(for: traitCollection)
    stack.previewCard.layer.borderWidth = cardView.layer.borderWidth
    stack.dragCard.layer.borderWidth = cardView.layer.borderWidth
    stack.dragCard.layer.borderColor = cardView.layer.borderColor
    stack.refreshPreviewAppearance()
  }
}
