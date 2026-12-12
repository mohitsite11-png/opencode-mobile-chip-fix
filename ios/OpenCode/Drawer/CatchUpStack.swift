import ComposableArchitecture
import SwiftUI
import UIKit

/// A Slack-style progress circle in the card's top corner: its ring fills
/// from `0` to `1` as the drag approaches the commit threshold, and
/// at the threshold the circle fills solid white with a quick pop.
private final class CatchUpProgressCircleView: UIView {
  static let diameter: CGFloat = 56
  private let tint: UIColor
  private let disc = CAShapeLayer()
  private let track = CAShapeLayer()
  private let arc = CAShapeLayer()
  private let glyph = CAShapeLayer()
  private(set) var isFull = false

  init(tint: UIColor, isRead: Bool) {
    self.tint = tint
    super.init(frame: CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
    isUserInteractionEnabled = false
    isAccessibilityElement = false

    let scale = Self.diameter / 100
    let center = CGPoint(x: Self.diameter / 2, y: Self.diameter / 2)
    disc.path = UIBezierPath(arcCenter: center, radius: 44 * scale, startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
    let ringPath = UIBezierPath(arcCenter: center, radius: 46 * scale, startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
    track.path = ringPath
    track.fillColor = nil
    track.lineWidth = 6.5 * scale
    arc.path = ringPath
    arc.fillColor = nil
    arc.lineWidth = 6.5 * scale
    arc.lineCap = .round
    arc.strokeStart = 0
    arc.strokeEnd = 0
    glyph.fillColor = nil
    glyph.lineCap = .round
    glyph.lineJoin = .round

    let path = UIBezierPath()
    if isRead {
      path.move(to: CGPoint(x: 33 * scale, y: 51.5 * scale))
      path.addLine(to: CGPoint(x: 44 * scale, y: 62.5 * scale))
      path.addLine(to: CGPoint(x: 67 * scale, y: 38.5 * scale))
      glyph.lineWidth = 7.5 * scale
    } else {
      let rect = CGRect(x: 29 * scale, y: 35 * scale, width: 42 * scale, height: 30 * scale)
      path.append(UIBezierPath(roundedRect: rect, cornerRadius: 5 * scale))
      path.move(to: CGPoint(x: 31 * scale, y: 38 * scale))
      path.addLine(to: CGPoint(x: 50 * scale, y: 52 * scale))
      path.addLine(to: CGPoint(x: 69 * scale, y: 38 * scale))
      glyph.lineWidth = 6.5 * scale
    }
    glyph.path = path.cgPath

    for sublayer in [disc, track, arc, glyph] {
      layer.addSublayer(sublayer)
    }
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Self.diameter),
      heightAnchor.constraint(equalToConstant: Self.diameter),
    ])
    registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
      self.refreshColors()
    }
    refreshColors()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func update(progress: CGFloat, reducedMotion: Bool, animatedPop: Bool = true) {
    let clamped = min(max(progress, 0), 1)
    let full = clamped >= 1
    let fullChanged = full != isFull
    guard abs(clamped - arc.strokeEnd) > 0.0005 || fullChanged else { return }
    isFull = full

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    arc.strokeEnd = clamped
    if fullChanged { refreshColors() }
    CATransaction.commit()

    if fullChanged, full, animatedPop, !reducedMotion {
      // The filled disc arrives on `Motion.microIn`, from as far above full
      // size as a micro arrival starts below it.
      let lift = 2 - Motion.microInScale.value
      layer.add(Motion.microIn.caAnimation(keyPath: "transform.scale", from: lift, to: 1, reduceMotion: false), forKey: "pop")
    } else if clamped < 0.01, layer.animation(forKey: "pop") != nil {
      layer.removeAnimation(forKey: "pop")
    }
  }

  private func refreshColors() {
    let resolvedTone = tint.resolvedColor(with: traitCollection)
    track.strokeColor = UIColor.white.withAlphaComponent(0.32).cgColor
    arc.strokeColor = UIColor.white.cgColor
    if isFull {
      disc.fillColor = UIColor.white.cgColor
      glyph.strokeColor = resolvedTone.cgColor
    } else {
      disc.fillColor = UIColor.black.withAlphaComponent(0.18).cgColor
      glyph.strokeColor = UIColor.white.cgColor
    }
  }
}

/// A single tinted surface follows the whole card, with a Slack-style progress
/// circle and bold label in the top-leading (Mark as Read) or top-trailing
/// (Keep Unread) corner that fills solid at the commit threshold.
final class CatchUpSwipeOverlay: UIView {
  private let tint: UIColor
  private let wash = CAGradientLayer()
  private let circle: CatchUpProgressCircleView
  private var usesOpaqueWash: Bool?
  private var lastDistance: CGFloat = -1

  init(title: String, tint: UIColor, leading: Bool) {
    self.tint = tint
    self.circle = CatchUpProgressCircleView(tint: tint, isRead: leading)
    super.init(frame: .zero)
    layer.insertSublayer(wash, at: 0)
    wash.startPoint = CGPoint(x: 0, y: 0)
    wash.endPoint = CGPoint(x: 1, y: 1)

    let label = UILabel()
    label.text = title
    label.font = UIFontMetrics(forTextStyle: .title1).scaledFont(for: .systemFont(ofSize: 28, weight: .bold))
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .white
    label.numberOfLines = 0
    label.textAlignment = leading ? .left : .right

    let stack = UIStackView(arrangedSubviews: [circle, label])
    stack.axis = .vertical
    stack.spacing = 10
    stack.alignment = leading ? .leading : .trailing
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    updateContrast()
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    alpha = 0
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 24),
      leading ? stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24)
        : stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
    ])
  }

  func updateContrast() {
    let opaque = UIAccessibility.isReduceTransparencyEnabled || traitCollection.accessibilityContrast == .high
    guard usesOpaqueWash != opaque else { return }
    usesOpaqueWash = opaque
    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
    tint.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    let depth = UIColor(red: red * 0.70, green: green * 0.70, blue: blue * 0.78, alpha: 1)
    wash.colors = [tint.withAlphaComponent(opaque ? 1 : 0.96).cgColor, depth.withAlphaComponent(opaque ? 1 : 0.96).cgColor]
  }

  func update(distance: CGFloat, threshold: CGFloat, reducedMotion: Bool, animatedPop: Bool = true) {
    updateContrast()
    let clampedDistance = max(distance, 0)
    if clampedDistance == 0, lastDistance == 0 { return }
    lastDistance = clampedDistance
    let ringProgress = min(clampedDistance / max(threshold, 1), 1)
    let washProgress = min(clampedDistance / max(threshold * 0.62, 1), 1)
    alpha = pow(washProgress, 0.85)
    circle.update(progress: ringProgress, reducedMotion: reducedMotion, animatedPop: animatedPop)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    wash.frame = bounds
    CATransaction.commit()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Owns the stack's choreography: the drag, the fling that hands the next
/// card forward, Undo's return flight, and the preview card beneath.
///
/// The live session card is the only interactive card. The card behind it is
/// a preview of the next session; a dismissal flies a snapshot of the live
/// card away while the preview rises into place, and the live card (already
/// showing that same session) replaces the preview once it has landed.
@MainActor
final class CatchUpStackController {
  let previewCard = CatchUpCardSurfaceView()
  let dragCard = CatchUpCardSurfaceView()
  var reducedMotion = false
  var cornerRadius: CGFloat = CatchUpMetrics.cornerRadius {
    didSet {
      guard cornerRadius != oldValue else { return }
      previewCard.layer.cornerRadius = cornerRadius
      dragCard.layer.cornerRadius = cornerRadius
    }
  }

  unowned let container: UIView
  unowned let card: UIView
  unowned let content: UIView
  let showPreview: (String?) -> Void
  private let previewDim = UIView()
  private let readBadge = CatchUpSwipeOverlay(title: "Mark as\nRead", tint: CatchUpMetrics.readColor, leading: true)
  private let keepBadge = CatchUpSwipeOverlay(title: "Keep\nUnread", tint: CatchUpMetrics.keepColor, leading: false)
  var dragContentSnapshot: UIView?
  @Dependency(\.haptics) var haptics
  var stage: CatchUpStage?
  var previewID: String?
  var animator: UIViewPropertyAnimator?
  var flyingAnimator: UIViewPropertyAnimator?
  var activeSnapshot: UIView?
  var settleSpring: CatchUpSpring?
  var settleLink: CADisplayLink?
  var settleTimestamp: CFTimeInterval?
  /// A dismissal reaching the store the frame after its flight starts.
  let dismissal = CatchUpNextFrame()
  /// Closes Catch Up `closeDelay` after another device emptied it, on the
  /// display's (scaled) clock.
  private var finishClock: MotionDisplayLink?
  var isTransitioning = false
  var isFinishingTransition = false
  var isDragging = false
  private(set) var dragOffset: CGPoint = .zero
  var dragStartOffset: CGPoint = .zero
  var armedDisposition: HomeFeature.CatchUpDisposition?
  var lastMovement: CFTimeInterval = 0

  init(container: UIView, card: UIView, content: UIView, showPreview: @escaping (String?) -> Void) {
    self.container = container
    self.card = card
    self.content = content
    self.showPreview = showPreview

    for surface in [previewCard, dragCard] {
      surface.locksSafeAreaInsets = true
      surface.backgroundColor = .systemBackground
      surface.clipsToBounds = true
      surface.layer.cornerRadius = cornerRadius
      surface.layer.cornerCurve = .continuous
      surface.isUserInteractionEnabled = false
      surface.accessibilityElementsHidden = true
      surface.isHidden = true
    }

    previewDim.backgroundColor = .black
    previewDim.isUserInteractionEnabled = false
    previewDim.isAccessibilityElement = false
    previewDim.translatesAutoresizingMaskIntoConstraints = false

    for badge in [readBadge, keepBadge] {
      badge.translatesAutoresizingMaskIntoConstraints = false
      dragCard.addSubview(badge)
      NSLayoutConstraint.activate([
        badge.leadingAnchor.constraint(equalTo: dragCard.leadingAnchor),
        badge.trailingAnchor.constraint(equalTo: dragCard.trailingAnchor),
        badge.topAnchor.constraint(equalTo: dragCard.topAnchor),
        badge.bottomAnchor.constraint(equalTo: dragCard.bottomAnchor),
      ])
    }
  }

  isolated deinit {
    settleLink?.invalidate()
    finishClock?.stop()
  }

  /// Call once the hosted session views are installed: the dim covers the
  /// preview, and the drag surface sits above the live card.
  func installOverlays(above content: UIView) {
    previewCard.addSubview(previewDim)
    NSLayoutConstraint.activate([
      previewDim.leadingAnchor.constraint(equalTo: previewCard.leadingAnchor),
      previewDim.trailingAnchor.constraint(equalTo: previewCard.trailingAnchor),
      previewDim.topAnchor.constraint(equalTo: previewCard.topAnchor),
      previewDim.bottomAnchor.constraint(equalTo: previewCard.bottomAnchor),
    ])
  }

  var isPreviewLocked: Bool { isDragging || isTransitioning || !dragCard.isHidden }

  // MARK: State

  /// The card behind waits for the open card to settle, then rises into view.
  func begin(_ stage: CatchUpStage) {
    self.stage = stage
    cancelFinish()
    finishTransition()
    endDragSurface()
    syncPreview()
    previewCard.alpha = 0
    content.isUserInteractionEnabled = stage.cardID != nil
  }

  func revealPreview(animated: Bool) {
    guard animated else {
      previewCard.alpha = 1
      previewCard.transform = peekTransform(progress: 0)
      setPreviewDepth(progress: 0)
      return
    }
    // Start tucked behind the front surface, then ease down into the stack
    // (`Motion.layout`); under Reduce Motion it fades in where it rests.
    if reducedMotion {
      previewCard.transform = peekTransform(progress: 0)
      previewCard.alpha = 0
    } else {
      previewCard.transform = .identity
    }
    setPreviewDepth(progress: 0)
    let animator = Motion.layout.propertyAnimator(reduceMotion: reducedMotion)
    animator.addAnimations {
      self.previewCard.alpha = 1
      self.previewCard.transform = self.peekTransform(progress: 0)
    }
    run(animator)
  }

  /// `keepsPreview`: the card behind stays to fade out with the stage;
  /// `releasePreview()` once it has. `keepsFlight`: the last card's flight
  /// carries on over the drawer coming back instead of stopping short.
  func end(keepsPreview: Bool = false, keepsFlight: Bool = false) {
    cancelFinish()
    if keepsFlight, let flight = flyingAnimator, flight.state == .active {
      // Its completion removes its snapshot.
      flyingAnimator = nil
      activeSnapshot = nil
    }
    finishTransition()
    // Left mid-drag: the live card shows again, as after Undo.
    if !dragCard.isHidden { card.alpha = stage?.cardID == nil ? 0 : 1 }
    endDragSurface()
    isDragging = false
    dragStartOffset = .zero
    stage = nil
    setFeedback(offset: 0)
    if !keepsPreview { releasePreview() }
  }

  /// Emptied without a flight (another device read the last card): Catch Up
  /// closes itself `closeDelay` later, counted on display frames (slowed
  /// with `AnimationTimeScale`), so the close lands on a frame in step with
  /// the card fading out. A flung last card closes it at once.
  private func scheduleFinish(_ finish: @escaping () -> Void) {
    guard finishClock == nil else { return }
    var remaining = CGFloat(CatchUpFinishTunables.closeDelay.value)
    let clock = MotionDisplayLink(surface: "catch-up.finish") { [weak self] tick in
      remaining -= tick.dt
      guard remaining <= 0 else { return .continue }
      self?.finishClock = nil
      finish()
      return .stop
    }
    finishClock = clock
    clock.start()
  }

  private func cancelFinish() {
    finishClock?.stop()
    finishClock = nil
  }

  func releasePreview() {
    previewCard.isHidden = true
    previewCard.alpha = 1
    previewID = nil
    showPreview(nil)
  }

  func update(_ stage: CatchUpStage) {
    let previous = self.stage
    self.stage = stage
    if stage.cardID == nil { scheduleFinish(stage.onFinish) } else { cancelFinish() }
    // A running flight settles against the latest stage when it lands.
    guard !isPreviewLocked else { return }
    syncPreview()
    guard stage.cardID != previous?.cardID else { return }
    if stage.cardID == nil {
      fade(card, to: 0)
      content.isUserInteractionEnabled = false
    } else if previous?.cardID == nil {
      rise()
    } else {
      // Moved by another device (deleted or reordered): a quiet crossfade.
      crossfadeCard()
    }
  }

  func syncPreview() {
    let next = stage?.nextCardID
    previewCard.isHidden = next == nil
    guard next != previewID else { return }
    previewID = next
    showPreview(next)
    previewCard.transform = peekTransform(progress: 0)
    setPreviewDepth(progress: 0)
  }

  func refreshPreviewAppearance() {
    guard !isPreviewLocked else { return }
    setPreviewDepth(progress: 0)
  }

  /// Re-applies stack geometry when Catch Up tunables change live.
  func refreshTuning() {
    cornerRadius = CatchUpMetrics.cornerRadius
    if isDragging || settleLink != nil {
      applyDrag(dragOffset, isSettling: settleLink != nil)
    } else if !isTransitioning {
      previewCard.transform = peekTransform(progress: 0)
      setPreviewDepth(progress: 0)
    }
  }

  // MARK: Geometry

  var dimAlpha: CGFloat {
    card.traitCollection.userInterfaceStyle == .dark ? 0.62 : 0.24
  }

  func setPreviewDepth(progress: CGFloat) {
    let clamped = min(max(progress, 0), 1)
    previewDim.alpha = dimAlpha * (1 - clamped)
    let borderFactor = 0.42 + 0.58 * clamped
    previewCard.layer.borderColor = CatchUpMetrics.borderColor(for: card.traitCollection, factor: borderFactor)
  }

  var threshold: CGFloat {
    max(container.bounds.width * CatchUpTunables.commitFraction.value, 1)
  }

  var hapticDistance: CGFloat {
    max(threshold * CatchUpTunables.hapticThreshold.value, 1)
  }

  /// The back card scales and brightens across the full card travel rather
  /// than finishing at the commit threshold while still mostly covered.
  private var revealDistance: CGFloat {
    max(container.bounds.width * CatchUpTunables.revealFraction.value, 1)
  }

  /// Smaller and lower, so a band of it shows beneath the open card.
  func peekTransform(progress: CGFloat) -> CGAffineTransform {
    guard !reducedMotion else { return .identity }
    let clamped = min(max(progress, 0), 1)
    let baseScale = CatchUpTunables.backScale.value
    let scale = baseScale + (1 - baseScale) * clamped
    let height = max(card.bounds.height, 1)
    let lift = (height * CatchUpTunables.backLiftRatio.value + CatchUpTunables.backOffset.value) * (1 - clamped)
    let angle = CatchUpTunables.backRotation.value * (1 - clamped)
    let transform = CGAffineTransform(translationX: 0, y: lift).scaledBy(x: scale, y: scale)
    return angle == 0 ? transform : transform.rotated(by: angle)
  }

  private func dragTransform(_ translation: CGPoint) -> CGAffineTransform {
    guard !reducedMotion else { return CGAffineTransform(translationX: translation.x, y: 0) }
    let rotation = -translation.x / max(container.bounds.width, 1) * CatchUpTunables.dragRotation.value
    return CGAffineTransform(
      translationX: translation.x,
      y: translation.y * CatchUpTunables.rubberBand.value
    ).rotated(by: rotation)
  }

  func offscreenTransform(
    _ disposition: HomeFeature.CatchUpDisposition,
    from startOffset: CGPoint = .zero,
    velocity: CGPoint = .zero
  ) -> CGAffineTransform {
    let direction: CGFloat = disposition == .markRead ? 1 : -1
    let width = max(container.bounds.width, 1)
    let targetX = direction * width * 1.85
    let startY = startOffset.y * CatchUpTunables.rubberBand.value
    let remainingX = abs(targetX - startOffset.x)
    let flightTime = min(max(remainingX / max(abs(velocity.x), 900), 0.12), 0.35)
    let targetY = min(max(startY + velocity.y * CatchUpTunables.rubberBand.value * flightTime, -140), 140)
    let maxRotation = max(CatchUpTunables.dragRotation.value * 1.5, 0.08)
    return CGAffineTransform(translationX: targetX, y: targetY)
      .rotated(by: -direction * maxRotation)
  }

  func beginDragSurface(afterScreenUpdates: Bool = false) {
    dragContentSnapshot?.removeFromSuperview()
    dragContentSnapshot = nil
    card.transform = .identity
    let wasHidden = card.alpha < 0.01
    if wasHidden { card.alpha = 1 }
    let updates = afterScreenUpdates || wasHidden
    if let snap = content.snapshotView(afterScreenUpdates: updates) ?? content.snapshotView(afterScreenUpdates: true) {
      snap.frame = dragCard.bounds
      snap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      dragCard.insertSubview(snap, belowSubview: readBadge)
      dragContentSnapshot = snap
    }
    dragCard.layer.cornerRadius = cornerRadius
    dragCard.layer.borderWidth = card.layer.borderWidth
    dragCard.layer.borderColor = card.layer.borderColor
    dragCard.transform = .identity
    dragCard.alpha = 1
    dragCard.isHidden = false
    dragOffset = .zero
    card.alpha = 0
  }

  func endDragSurface() {
    dragContentSnapshot?.removeFromSuperview()
    dragContentSnapshot = nil
    dragCard.isHidden = true
    dragCard.transform = .identity
    dragOffset = .zero
    setFeedback(offset: 0, animatedPop: false)
  }

  private func setFeedback(offset: CGFloat, animatedPop: Bool = true) {
    let targetDistance = hapticDistance
    let progress = min(abs(offset) / targetDistance, 1)
    readBadge.update(distance: offset > 0 ? offset : 0, threshold: targetDistance, reducedMotion: reducedMotion, animatedPop: animatedPop)
    keepBadge.update(distance: offset < 0 ? -offset : 0, threshold: targetDistance, reducedMotion: reducedMotion, animatedPop: animatedPop)
    if progress > 0.01 {
      let tone = (offset >= 0 ? CatchUpMetrics.readColor : CatchUpMetrics.keepColor)
        .resolvedColor(with: card.traitCollection)
      dragCard.layer.borderColor = tone.withAlphaComponent(0.45 + 0.50 * progress).cgColor
    } else {
      dragCard.layer.borderColor = card.layer.borderColor
    }
  }

  func dispositionPastHapticThreshold(for offsetX: CGFloat) -> HomeFeature.CatchUpDisposition? {
    let targetDistance = hapticDistance
    guard abs(offsetX) >= targetDistance else { return nil }
    return offsetX > 0 ? .markRead : .keepUnread
  }

  func applyDrag(_ translation: CGPoint, isSettling: Bool = false) {
    if dragCard.isHidden, translation != .zero {
      beginDragSurface()
    }
    dragOffset = translation
    dragCard.transform = dragTransform(translation)
    let previewProgress = min(abs(translation.x) / revealDistance, 1)
    previewCard.transform = peekTransform(progress: previewProgress)
    setPreviewDepth(progress: previewProgress)
    setFeedback(offset: translation.x, animatedPop: !isSettling)
    guard !isSettling else { return }
    let armed = dispositionPastHapticThreshold(for: translation.x)
    if armed != armedDisposition {
      armedDisposition = armed
      if armed != nil {
        haptics.play(.threshold)
        LabMarks.mark("catch_up_ring_armed")
      }
    }
  }
}
