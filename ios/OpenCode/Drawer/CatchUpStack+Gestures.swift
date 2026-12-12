import ComposableArchitecture
import SwiftUI
import UIKit

extension CatchUpStackController {
  // MARK: Drag

  func handlePan(_ recognizer: UIPanGestureRecognizer) {
    switch recognizer.state {
    case .began:
      let caughtMidSettle = settleLink != nil && !dragCard.isHidden
      let caughtOffset = caughtMidSettle ? dragOffset : .zero
      if caughtMidSettle {
        stopSettleSpring()
        isTransitioning = false
      } else {
        let wasHidden = card.alpha < 0.01
        finishTransition(syncingPreview: false)
        guard stage?.cardID != nil else { return }
        beginDragSurface(afterScreenUpdates: wasHidden)
        syncPreview()
        previewCard.alpha = 1
      }
      guard stage?.cardID != nil else { return }
      isDragging = true
      dragStartOffset = caughtOffset
      haptics.prepare(.threshold)
      armedDisposition = dispositionPastHapticThreshold(for: caughtOffset.x)
      content.endEditing(true)
      content.isUserInteractionEnabled = false
      lastMovement = CACurrentMediaTime()
      let pan = recognizer.translation(in: container)
      let current = CGPoint(x: dragStartOffset.x + pan.x, y: dragStartOffset.y + pan.y)
      #if DEBUG
      CatchUpSwipeTrace.shared.beginDrag(at: current.x, caughtFrom: caughtMidSettle ? caughtOffset.x : nil, in: container.window)
      #endif
      applyDrag(current)
    case .changed:
      guard isDragging else { return }
      lastMovement = CACurrentMediaTime()
      let pan = recognizer.translation(in: container)
      let current = CGPoint(x: dragStartOffset.x + pan.x, y: dragStartOffset.y + pan.y)
      applyDrag(current)
    case .ended:
      guard isDragging else { return }
      isDragging = false
      let pan = recognizer.translation(in: container)
      let total = CGPoint(x: dragStartOffset.x + pan.x, y: dragStartOffset.y + pan.y)
      dragStartOffset = .zero
      // UIKit keeps reporting the last movement's speed after the finger
      // comes to rest; a held finger is not a flick.
      let rested = CACurrentMediaTime() - lastMovement > 0.08
      let velocity = rested ? .zero : recognizer.velocity(in: container)
      let width = max(container.bounds.width, 1)
      if let disposition = CatchUpSwipeMath.decision(translation: total, velocity: velocity, width: width),
         stage?.cardID != nil {
        fling(disposition, velocity: velocity)
      } else {
        settleBack(velocity: velocity)
      }
    case .cancelled, .failed:
      guard isDragging else { return }
      isDragging = false
      dragStartOffset = .zero
      settleBack(velocity: .zero)
    case .possible:
      break
    @unknown default:
      guard isDragging else { return }
      isDragging = false
      dragStartOffset = .zero
      settleBack(velocity: .zero)
    }
  }

  private func settleBack(velocity: CGPoint) {
    armedDisposition = nil
    let startOffset = dragOffset
    guard hypot(startOffset.x, startOffset.y) >= 0.5, container.window != nil else {
      finishSettle()
      return
    }
    if reducedMotion {
      isTransitioning = true
      let animator = Motion.release.propertyAnimator(reduceMotion: true)
      animator.addAnimations {
        self.applyDrag(.zero, isSettling: true)
      }
      animator.addCompletion { [weak self] _ in
        self?.finishSettle()
      }
      run(animator)
      return
    }
    isTransitioning = true
    // Preserve inward release velocity toward center; if the finger lifted
    // while still moving outward short of threshold, start the return smoothly
    // from the turnaround apex so it never steps outward after release.
    let inwardVx = (velocity.x * startOffset.x < 0) ? velocity.x : 0
    let inwardVy = (velocity.y * startOffset.y < 0) ? velocity.y : 0
    let initialVelocity = CGPoint(x: inwardVx, y: inwardVy)
    #if DEBUG
    let projected = CatchUpSwipeMath.projectedLanding(translationX: startOffset.x, velocityX: velocity.x)
    CatchUpSwipeTrace.shared.beginRelease(
      outcome: "settleBack",
      releaseX: startOffset.x,
      velocityX: velocity.x,
      projectedX: projected,
      direction: startOffset.x >= 0 ? -1 : 1,
      in: container.window
    )
    #endif
    stopSettleSpring()
    settleSpring = CatchUpSpring(position: startOffset, velocity: initialVelocity, target: .zero)
    settleTimestamp = nil
    let link = DisplayLinkTarget.link { [weak self] link in
      guard let self else { return link.invalidate() }
      self.stepSettleSpring(link)
    }
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    settleLink = link
  }

  private func stepSettleSpring(_ link: CADisplayLink) {
    guard container.window != nil, var spring = settleSpring else {
      #if DEBUG
      CatchUpSwipeTrace.shared.endRelease()
      #endif
      finishSettle()
      return
    }
    let previous = settleTimestamp ?? link.timestamp
    settleTimestamp = link.targetTimestamp
    let rawDt = max(link.targetTimestamp - previous, 1.0 / 120.0)
    let dt = CGFloat(AnimationTimeScale.shared.scaledDelta(rawDt))
    let settled = spring.step(dt)
    settleSpring = spring
    applyDrag(spring.position, isSettling: true)
    #if DEBUG
    CatchUpSwipeTrace.shared.recordFlightFrame(x: spring.position.x)
    #endif
    if settled {
      #if DEBUG
      CatchUpSwipeTrace.shared.endRelease()
      #endif
      finishSettle()
    }
  }

  func cancelPendingAnimations() {
    finishTransition(syncingPreview: false)
  }

  private func stopSettleSpring() {
    settleLink?.invalidate()
    settleLink = nil
    settleSpring = nil
    settleTimestamp = nil
  }

  private func finishSettle() {
    stopSettleSpring()
    isTransitioning = false
    card.alpha = stage?.cardID == nil ? 0 : 1
    endDragSurface()
    content.isUserInteractionEnabled = stage?.cardID != nil
    syncPreview()
  }

  // MARK: Dismiss

  /// Flings the open card away along the finger's path and brings the next
  /// one forward. Buttons share the same flight.
  func fling(_ disposition: HomeFeature.CatchUpDisposition, velocity: CGPoint = .zero) {
    if settleLink != nil {
      stopSettleSpring()
      isTransitioning = false
    } else {
      let wasHidden = card.alpha < 0.01 && dragCard.isHidden
      finishTransition(syncingPreview: false)
      if dragCard.isHidden, stage?.cardID != nil {
        beginDragSurface(afterScreenUpdates: wasHidden)
      }
    }
    guard let stage, stage.cardID != nil else { return }
    let next = stage.nextCardID
    if previewID != next {
      previewID = next
      showPreview(next)
    }
    previewCard.alpha = 1
    if dragCard.isHidden {
      beginDragSurface(afterScreenUpdates: card.alpha < 0.01)
    }
    let direction: CGFloat = disposition == .markRead ? 1 : -1
    let startOffset = dragOffset
    // A swipe that crossed the threshold already ticked; a fast short flick
    // or a button tap commits with one now, at the moment of commit.
    if armedDisposition != disposition {
      haptics.play(.threshold)
      LabMarks.mark("catch_up_ring_armed")
    }
    armedDisposition = nil
    let startBadgeDistance = abs(startOffset.x) > 1 ? abs(startOffset.x) : hapticDistance
    let flyingPair = makeFlyingCard(disposition: disposition, initialDistance: startBadgeDistance)
    let snapshot = flyingPair?.view ?? cardSnapshot(from: dragCard, afterScreenUpdates: false, above: card)
    let flyingBadge = flyingPair?.badge
    activeSnapshot = snapshot
    endDragSurface()
    isTransitioning = true
    card.alpha = 0
    card.transform = .identity
    content.endEditing(true)
    content.isUserInteractionEnabled = false
    previewCard.isHidden = next == nil
    // The store hears it a frame later, once the flight is on screen: the
    // next card loading under it (a whole session laying out) committed with
    // the flight held its first frame back, and the card jumped a third of
    // the way off. Anything that needs the stack settled first flushes it.
    // The last card takes Catch Up with it: the stage starts leaving on the
    // same frame, under the flight, never waiting for it to land.
    dismissal.schedule {
      stage.onDismiss(disposition)
      if next == nil { stage.onFinish() }
    }

    let target = offscreenTransform(disposition, from: startOffset, velocity: velocity)
    let start = snapshot?.transform ?? .identity
    let distance = max(abs(target.tx - start.tx), 1)
    let vToward = velocity.x * direction
    let relative = vToward > 0 ? min(vToward / distance, 6) : 0
    #if DEBUG
    let projected = CatchUpSwipeMath.projectedLanding(translationX: startOffset.x, velocityX: velocity.x)
    CatchUpSwipeTrace.shared.beginRelease(
      outcome: disposition == .markRead ? "markRead" : "keepUnread",
      releaseX: startOffset.x,
      velocityX: velocity.x,
      projectedX: projected,
      direction: direction,
      trackedView: snapshot,
      in: container.window
    )
    #endif
    // The card flies off on `Motion.flight` carrying the flick's speed, and
    // the next rises on the same spring (a fade under Reduce Motion).
    let targetBadgeDistance = hapticDistance
    let flight = Motion.flight.propertyAnimator(reduceMotion: reducedMotion, initialVelocity: CGVector(dx: relative, dy: 0))
    flight.addAnimations {
      flyingBadge?.update(
        distance: targetBadgeDistance,
        threshold: targetBadgeDistance,
        reducedMotion: self.reducedMotion,
        animatedPop: false
      )
      if self.reducedMotion {
        snapshot?.alpha = 0
      } else {
        snapshot?.transform = target
      }
    }
    flight.addCompletion { [weak self] _ in
      #if DEBUG
      CatchUpSwipeTrace.shared.endRelease()
      #endif
      snapshot?.removeFromSuperview()
      if self?.activeSnapshot === snapshot { self?.activeSnapshot = nil }
      self?.flyingAnimator = nil
    }
    flyingAnimator = flight
    flight.startAnimation()

    let animator = Motion.flight.propertyAnimator(reduceMotion: reducedMotion)
    animator.addAnimations {
      self.previewCard.transform = .identity
      self.setPreviewDepth(progress: 1)
    }
    animator.addCompletion { [weak self] _ in
      self?.land()
    }
    run(animator)
  }

  /// The preview now sits exactly where the open card belongs, showing the
  /// session the live card has been loading underneath it; swap them.
  private func land() {
    guard let stage, stage.cardID != nil else {
      isTransitioning = false
      previewCard.isHidden = true
      content.isUserInteractionEnabled = false
      return
    }
    content.isUserInteractionEnabled = true
    let reveal = Motion.swap.propertyAnimator(reduceMotion: reducedMotion)
    reveal.addAnimations { self.card.alpha = 1 }
    reveal.addCompletion { [weak self] _ in
      guard let self else { return }
      self.isTransitioning = false
      // Behind the open card again, now showing the card after it.
      self.previewID = nil
      if self.stage?.nextCardID == nil { self.showPreview(nil) }
      guard !self.isFinishingTransition else { return }
      self.syncPreview()
      self.revealPreview(animated: true)
    }
    run(reveal)
  }

  // MARK: Undo

  /// Returns the last handled card from the side it left, while the open
  /// card shrinks back into the place behind it.
  func undo() {
    finishTransition()
    if !dragCard.isHidden {
      card.alpha = stage?.cardID == nil ? 0 : 1
      endDragSurface()
    }
    guard let stage else { return }
    guard let direction = stage.undoDirection, !reducedMotion else {
      if stage.undoDirection != nil { crossfadeCard() }
      stage.onUndo()
      return
    }
    let hadCard = stage.cardID != nil
    let snapshot = hadCard ? cardSnapshot(above: previewCard) : nil
    activeSnapshot = snapshot
    let snapshotDim = snapshot.map(addDim(to:))
    isTransitioning = true
    if hadCard {
      // The card now behind the returning one is the current card.
      previewID = stage.cardID
      showPreview(stage.cardID)
      previewCard.transform = peekTransform(progress: 0)
      setPreviewDepth(progress: 0)
      previewCard.isHidden = false
    }
    stage.onUndo()
    card.alpha = 1
    card.transform = offscreenTransform(direction)
    content.isUserInteractionEnabled = true

    // The card the person asked back arrives on `Motion.panelOpen`.
    let animator = Motion.panelOpen.propertyAnimator(reduceMotion: false)
    animator.addAnimations {
      self.card.transform = .identity
      snapshot?.transform = self.peekTransform(progress: 0)
      snapshotDim?.alpha = self.dimAlpha
    }
    animator.addCompletion { [weak self] _ in
      snapshot?.removeFromSuperview()
      if self?.activeSnapshot === snapshot { self?.activeSnapshot = nil }
      self?.isTransitioning = false
      self?.syncPreview()
    }
    run(animator)
  }

  // MARK: Arrivals

  /// A card appears after the stack was finished: it rises from the back
  /// (`Motion.layout`), or fades in where it rests under Reduce Motion.
  func rise() {
    card.transform = peekTransform(progress: 0)
    card.alpha = 0
    content.isUserInteractionEnabled = true
    let animator = Motion.layout.propertyAnimator(reduceMotion: reducedMotion)
    animator.addAnimations {
      self.card.transform = .identity
      self.card.alpha = 1
    }
    run(animator)
  }

  /// The card's old picture leaves on `swap`'s exit over the new one.
  func crossfadeCard() {
    guard let snapshot = cardSnapshot(above: card) else { return }
    snapshot.layer.shadowOpacity = 0
    let animator = Motion.swap.propertyAnimator(.exit, reduceMotion: reducedMotion)
    animator.addAnimations { snapshot.alpha = 0 }
    animator.addCompletion { _ in
      snapshot.removeFromSuperview()
    }
    run(animator)
  }

  func fade(_ view: UIView, to alpha: CGFloat) {
    let animator = Motion.swap.propertyAnimator(alpha > view.alpha ? .enter : .exit, reduceMotion: reducedMotion)
    animator.addAnimations { view.alpha = alpha }
    run(animator)
  }

  // MARK: Helpers

  /// Builds the outgoing flying card by transferring the already-captured
  /// `dragContentSnapshot` out of `dragCard` instead of taking a second
  /// synchronous `snapshotView(afterScreenUpdates: true)` on the release frame.
  private func makeFlyingCard(
    disposition: HomeFeature.CatchUpDisposition,
    initialDistance: CGFloat
  ) -> (view: UIView, badge: CatchUpSwipeOverlay)? {
    guard !dragCard.isHidden, dragCard.bounds.width > 1,
          let contentSnap = dragContentSnapshot else { return nil }
    dragContentSnapshot = nil
    let flying = UIView(frame: CGRect(origin: .zero, size: dragCard.bounds.size))
    flying.bounds = dragCard.bounds
    flying.center = dragCard.center
    flying.isUserInteractionEnabled = false
    flying.accessibilityElementsHidden = true
    flying.layer.shadowColor = UIColor.black.cgColor
    flying.layer.shadowOpacity = 0.16
    flying.layer.shadowRadius = 24
    flying.layer.shadowOffset = CGSize(width: 0, height: 10)
    flying.layer.shadowPath = UIBezierPath(
      roundedRect: dragCard.bounds, cornerRadius: cornerRadius
    ).cgPath

    let surface = UIView(frame: flying.bounds)
    surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    surface.backgroundColor = .systemBackground
    surface.clipsToBounds = true
    surface.layer.cornerRadius = cornerRadius
    surface.layer.cornerCurve = .continuous
    surface.layer.borderWidth = dragCard.layer.borderWidth
    surface.layer.borderColor = dragCard.layer.borderColor

    contentSnap.frame = surface.bounds
    contentSnap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    surface.addSubview(contentSnap)

    let isRead = disposition == .markRead
    let badge = CatchUpSwipeOverlay(
      title: isRead ? "Mark as\nRead" : "Keep\nUnread",
      tint: isRead ? CatchUpMetrics.readColor : CatchUpMetrics.keepColor,
      leading: isRead
    )
    badge.frame = surface.bounds
    badge.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    badge.update(distance: initialDistance, threshold: hapticDistance, reducedMotion: reducedMotion, animatedPop: false)
    surface.addSubview(badge)

    flying.addSubview(surface)
    UIView.performWithoutAnimation {
      flying.layoutIfNeeded()
    }
    flying.transform = dragCard.transform
    container.insertSubview(flying, aboveSubview: card)
    return (flying, badge)
  }

  private func cardSnapshot(from source: UIView? = nil, afterScreenUpdates: Bool = false, above sibling: UIView) -> UIView? {
    let target = source ?? card
    guard !target.isHidden, target.alpha > 0.01,
          let snapshot = target.snapshotView(afterScreenUpdates: afterScreenUpdates) ?? target.snapshotView(afterScreenUpdates: true) else { return nil }
    snapshot.bounds = target.bounds
    snapshot.center = target.center
    snapshot.transform = target.transform
    snapshot.layer.shadowColor = UIColor.black.cgColor
    snapshot.layer.shadowOpacity = 0.16
    snapshot.layer.shadowRadius = 24
    snapshot.layer.shadowOffset = CGSize(width: 0, height: 10)
    snapshot.layer.shadowPath = UIBezierPath(
      roundedRect: target.bounds, cornerRadius: cornerRadius
    ).cgPath
    container.insertSubview(snapshot, aboveSubview: sibling)
    return snapshot
  }

  private func addDim(to snapshot: UIView) -> UIView {
    let dim = UIView(frame: snapshot.bounds)
    dim.backgroundColor = .black
    dim.alpha = 0
    dim.layer.cornerRadius = cornerRadius
    dim.layer.cornerCurve = .continuous
    snapshot.addSubview(dim)
    return dim
  }

  func run(_ animator: UIViewPropertyAnimator) {
    // Registered last, so a completion that chains the next step keeps it.
    animator.addCompletion { [weak self, weak animator] _ in
      if let self, self.animator === animator { self.animator = nil }
    }
    self.animator = animator
    animator.startAnimation()
  }

  /// Jumps a running flight to its end so a new gesture starts from rest.
  func finishTransition(syncingPreview: Bool = true) {
    dismissal.flush()
    if settleLink != nil {
      finishSettle()
    }
    if let flyingAnimator {
      self.flyingAnimator = nil
      if flyingAnimator.state == .active {
        flyingAnimator.stopAnimation(false)
        flyingAnimator.finishAnimation(at: .end)
      }
    }
    isFinishingTransition = true
    defer { isFinishingTransition = false }
    // A landing chains a short reveal, so settle until nothing is running.
    while let animator {
      self.animator = nil
      guard animator.state == .active else { continue }
      animator.stopAnimation(false)
      animator.finishAnimation(at: .end)
    }
    activeSnapshot?.removeFromSuperview()
    activeSnapshot = nil
    if syncingPreview, stage != nil {
      syncPreview()
      previewCard.alpha = 1
    }
  }
}

#if DEBUG
/// `-lab-catch-up-trace`: records per-frame horizontal motion during Catch Up
/// drags, commit flights, and snap-backs, publishing summary metrics on the
/// `catch-up-trace` accessibility element so UI tests can verify commit vs
/// snap-back outcomes, mid-flight catches, and zero reversal frames.
@MainActor
final class CatchUpSwipeTrace {
  fileprivate static let shared = CatchUpSwipeTrace()
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-catch-up-trace")

  private var trace = LabTraceWindow(identifier: "catch-up-trace", label: "Catch Up trace")
  private var link: CADisplayLink?
  private weak var trackedView: UIView?

  private var swipeCount = 0
  private var lastOutcome = "none"
  private var lastReleaseX: CGFloat = 0
  private var lastVelocityX: CGFloat = 0
  private var lastProjectedX: CGFloat = 0
  private var currentDirection: CGFloat = 0
  private var lastSampledX: CGFloat?
  private var currentReversals = 0
  private var maxReversals = 0
  private var maxCatchJump: CGFloat = 0
  private var caughtCount = 0

  func beginDrag(at x: CGFloat, caughtFrom: CGFloat?, in appWindow: UIWindow?) {
    guard Self.isEnabled else { return }
    trace.install(in: appWindow)
    stopLink()
    if let caughtFrom {
      let jump = abs(x - caughtFrom)
      maxCatchJump = max(maxCatchJump, jump)
      caughtCount += 1
    }
    publish()
  }

  func beginRelease(
    outcome: String,
    releaseX: CGFloat,
    velocityX: CGFloat,
    projectedX: CGFloat,
    direction: CGFloat,
    trackedView: UIView? = nil,
    in appWindow: UIWindow?
  ) {
    guard Self.isEnabled else { return }
    trace.install(in: appWindow)
    stopLink()
    swipeCount += 1
    lastOutcome = outcome
    lastReleaseX = releaseX
    lastVelocityX = velocityX
    lastProjectedX = projectedX
    currentDirection = direction
    lastSampledX = releaseX
    currentReversals = 0
    self.trackedView = trackedView
    if trackedView != nil {
      let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
      link.add(to: .main, forMode: .common)
      self.link = link
    }
    publish()
  }

  func recordFlightFrame(x: CGFloat) {
    guard Self.isEnabled else { return }
    if let prev = lastSampledX, currentDirection != 0 {
      let delta = (x - prev) * currentDirection
      if delta < -0.5 {
        currentReversals += 1
        maxReversals = max(maxReversals, currentReversals)
      }
    }
    lastSampledX = x
    // Once a committed card has completely cleared the screen, stop sampling its offscreen settle.
    if trackedView != nil, abs(x) >= 440 {
      stopLink()
    }
    publish()
  }

  func endRelease() {
    guard Self.isEnabled else { return }
    stopLink()
    publish()
  }

  @objc private func tick(_ link: CADisplayLink) {
    guard let view = trackedView else {
      stopLink()
      return
    }
    guard let presentation = view.layer.presentation() else { return }
    recordFlightFrame(x: presentation.affineTransform().tx)
  }

  private func stopLink() {
    link?.invalidate()
    link = nil
    trackedView = nil
  }

  private func publish() {
    trace.value = String(
      format: "swipes=%d outcome=%@ releaseX=%.1f vx=%.0f projected=%.1f reversals=%d maxReversals=%d caught=%d maxCatchJump=%.1f",
      swipeCount, lastOutcome, lastReleaseX, lastVelocityX, lastProjectedX,
      currentReversals, maxReversals, caughtCount, maxCatchJump
    )
  }
}
#endif
