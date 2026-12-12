import ComposableArchitecture
import SwiftUI
import UIKit

/// Catch Up's swipe, stack, and card tunables (Developer Mode → Tuning Panel → Catch Up).
/// Sections: `Swipe`, `Stack`, and `Card`. A card's settle and flight run on
/// `Motion.release` and `Motion.flight`.
nonisolated enum CatchUpTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Swipe", "Stack", "Card"]

  // MARK: Swipe
  static let commitFraction = Tunable<CGFloat>("catchUp.swipe.commitFraction", "Commit distance (× width)", default: 0.24, in: 0.10...0.45, step: 0.01)
  static let decelerationRate = Tunable<CGFloat>("catchUp.swipe.decelerationRate", "Projection deceleration", default: 0.994, in: 0.985...0.998, step: 0.001)
  static let velocityThreshold = Tunable<CGFloat>("catchUp.swipe.velocityThreshold", "Flick velocity (pt/s)", default: 500, in: 200...1400, step: 25)
  static let hapticThreshold = Tunable<CGFloat>("catchUp.swipe.hapticThreshold", "Haptic threshold (× commit)", default: 1.0, in: 0.5...1.5, step: 0.05)
  static let rubberBand = Tunable<CGFloat>("catchUp.swipe.rubberBand", "Vertical resistance", default: 0.3, in: 0...0.8, step: 0.05)

  // MARK: Stack
  static let backScale = Tunable<CGFloat>("catchUp.stack.backScale", "Back card scale", default: 0.92, in: 0.80...1.0, step: 0.01)
  static let backOffset = Tunable<CGFloat>("catchUp.stack.backOffset", "Back card offset (pt)", default: 12, in: -24...48, step: 1)
  static let backLiftRatio = Tunable<CGFloat>("catchUp.stack.backLiftRatio", "Back card lift (× height)", default: 0.04, in: 0...0.12, step: 0.005)
  static let backRotation = Tunable<CGFloat>("catchUp.stack.backRotation", "Back card rotation (rad)", default: 0, in: -0.15...0.15, step: 0.01)
  static let revealFraction = Tunable<CGFloat>("catchUp.stack.revealFraction", "Back card reveal (× width)", default: 0.78, in: 0.25...1.0, step: 0.02)

  // MARK: Card
  static let cornerRadius = Tunable<CGFloat>("catchUp.card.cornerRadius", "Card corner radius", default: 40, in: 16...62, step: 1)
  static let dragRotation = Tunable<CGFloat>("catchUp.card.dragRotation", "Drag rotation (rad)", default: 0.16, in: 0...0.40, step: 0.01)
  static let sideInset = Tunable<CGFloat>("catchUp.card.sideInset", "Card side inset", default: 10, in: 0...28, step: 1)

  static let cardPresets: [TuningPresets] = [
    TuningPresets("catchUp.swipe.presets", "Swipe", resetting: [commitFraction.descriptor, decelerationRate.descriptor, velocityThreshold.descriptor, hapticThreshold.descriptor, rubberBand.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Deliberate", commitFraction.preset(0.3), decelerationRate.preset(0.991), velocityThreshold.preset(650)),
      TuningPreset("Easy", commitFraction.preset(0.2), decelerationRate.preset(0.995), velocityThreshold.preset(450)),
    ]),
    TuningPresets("catchUp.stack.presets", "Stack", resetting: [backScale.descriptor, backOffset.descriptor, backLiftRatio.descriptor, backRotation.descriptor, revealFraction.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Tight", backScale.preset(0.95), backOffset.preset(8), backLiftRatio.preset(0.03), revealFraction.preset(0.85)),
      TuningPreset("Airy", backScale.preset(0.88), backOffset.preset(16), backLiftRatio.preset(0.055), revealFraction.preset(0.76)),
    ]),
    TuningPresets("catchUp.card.presets", "Card", resetting: [cornerRadius.descriptor, dragRotation.descriptor, sideInset.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Crisp", cornerRadius.preset(28), dragRotation.preset(0.1), sideInset.preset(8)),
      TuningPreset("Soft", cornerRadius.preset(48), dragRotation.preset(0.12), sideInset.preset(14)),
    ]),
  ]

  static func register(in store: TuningStore = .shared) {
    if store.isEnabled { for presets in cardPresets { store.register(presets) } }
    store.register(commitFraction, decelerationRate, velocityThreshold, hapticThreshold, rubberBand)
    store.register(backScale, backOffset, backLiftRatio, backRotation, revealFraction)
    store.register(cornerRadius, dragRotation, sideInset)
    CatchUpFinishTunables.register(in: store)
  }

  static func layoutSnapshot(in store: TuningStore = .shared) -> CatchUpLayoutTuning {
    CatchUpLayoutTuning(
      backScale: store.value(of: backScale),
      backOffset: store.value(of: backOffset),
      backLiftRatio: store.value(of: backLiftRatio),
      backRotation: store.value(of: backRotation),
      revealFraction: store.value(of: revealFraction),
      cornerRadius: store.value(of: cornerRadius),
      dragRotation: store.value(of: dragRotation),
      sideInset: store.value(of: sideInset)
    )
  }
}

/// Snapshot of layout- and stack-pose-affecting Catch Up tunables so live
/// slider adjustments update the resting stack in place.
nonisolated struct CatchUpLayoutTuning: Equatable, Sendable {
  var backScale: CGFloat = CatchUpTunables.backScale.defaultValue
  var backOffset: CGFloat = CatchUpTunables.backOffset.defaultValue
  var backLiftRatio: CGFloat = CatchUpTunables.backLiftRatio.defaultValue
  var backRotation: CGFloat = CatchUpTunables.backRotation.defaultValue
  var revealFraction: CGFloat = CatchUpTunables.revealFraction.defaultValue
  var cornerRadius: CGFloat = CatchUpTunables.cornerRadius.defaultValue
  var dragRotation: CGFloat = CatchUpTunables.dragRotation.defaultValue
  var sideInset: CGFloat = CatchUpTunables.sideInset.defaultValue
}

/// Projected-landing math and release decision for Catch Up card swipes.
nonisolated enum CatchUpSwipeMath {
  /// Standard `UIScrollView` projection: distance travelled by `initialVelocity`
  /// (pt/s) before coming to rest at `decelerationRate` (per millisecond).
  static func project(
    initialVelocity: CGFloat,
    decelerationRate: CGFloat = CatchUpTunables.decelerationRate.value
  ) -> CGFloat {
    let rate = min(max(decelerationRate, 0.9), 0.9995)
    return (initialVelocity / 1_000) * rate / (1 - rate)
  }

  /// Projected horizontal landing coordinate from `translationX` and `velocityX`.
  static func projectedLanding(
    translationX: CGFloat,
    velocityX: CGFloat,
    decelerationRate: CGFloat = CatchUpTunables.decelerationRate.value
  ) -> CGFloat {
    translationX + project(initialVelocity: velocityX, decelerationRate: decelerationRate)
  }

  /// Decides whether a drag released at `translation` with `velocity` in a
  /// container of `width` commits to `.markRead` (right), `.keepUnread` (left),
  /// or snaps back (`nil`).
  static func decision(
    translation: CGPoint,
    velocity: CGPoint,
    width: CGFloat,
    commitFraction: CGFloat = CatchUpTunables.commitFraction.value,
    decelerationRate: CGFloat = CatchUpTunables.decelerationRate.value,
    velocityThreshold: CGFloat = CatchUpTunables.velocityThreshold.value
  ) -> HomeFeature.CatchUpDisposition? {
    let dir: CGFloat = if abs(translation.x) >= 1 {
      translation.x > 0 ? 1 : -1
    } else if abs(velocity.x) >= 1 {
      velocity.x > 0 ? 1 : -1
    } else {
      0
    }
    guard dir != 0 else { return nil }
    let signedX = translation.x * dir
    let signedV = velocity.x * dir
    guard signedX > 0 else { return nil }

    // A flick back toward center cancels the commit.
    if signedV <= -velocityThreshold { return nil }

    let commitDistance = max(width * commitFraction, 1)
    let projected = signedX + project(initialVelocity: signedV, decelerationRate: decelerationRate)
    let commitsByProjection = projected >= commitDistance
    let commitsByFlick = signedX >= 12 && signedV >= velocityThreshold
    guard commitsByProjection || commitsByFlick else { return nil }
    return dir > 0 ? .markRead : .keepUnread
  }
}

/// The 2D `Motion.release` spring stepped by the display link for Catch Up
/// card snap-back. Starts from the finger's release position and velocity and
/// steps every visual property (card transform, rotation, badge ring, and
/// back-card peek) in lockstep so catching a card mid-flight takes over from
/// where it's drawn.
nonisolated struct CatchUpSpring: Equatable, Sendable {
  var position: CGPoint
  var velocity: CGPoint
  let target: CGPoint
  let omega: CGFloat
  let zeta: CGFloat
  private let initialSignX: CGFloat
  private let initialSignY: CGFloat

  var isSettled: Bool {
    hypot(position.x - target.x, position.y - target.y) < 0.5 && hypot(velocity.x, velocity.y) < 12
  }

  init(position: CGPoint, velocity: CGPoint, target: CGPoint = .zero) {
    self.position = position
    self.velocity = velocity
    self.target = target
    let release = Motion.release.curve().springParameters
    omega = release.omega
    zeta = release.zeta
    let dx = position.x - target.x
    let dy = position.y - target.y
    self.initialSignX = abs(dx) > 0.001 ? (dx > 0 ? 1 : -1) : 0
    self.initialSignY = abs(dy) > 0.001 ? (dy > 0 ? 1 : -1) : 0
  }

  mutating func step(_ dt: CGFloat) -> Bool {
    guard dt > 0 else { return isSettled }
    let clampedDt = min(dt, 1.0 / 20.0)
    let (nx, nvx) = Self.stepAxis(
      x0: position.x - target.x,
      v0: velocity.x,
      omega: omega,
      zeta: zeta,
      dt: clampedDt,
      initialSign: initialSignX
    )
    let (ny, nvy) = Self.stepAxis(
      x0: position.y - target.y,
      v0: velocity.y,
      omega: omega,
      zeta: zeta,
      dt: clampedDt,
      initialSign: initialSignY
    )
    position = CGPoint(x: target.x + nx, y: target.y + ny)
    velocity = CGPoint(x: nvx, y: nvy)
    if isSettled {
      position = target
      velocity = .zero
      return true
    }
    return false
  }

  private static func stepAxis(
    x0: CGFloat,
    v0: CGFloat,
    omega: CGFloat,
    zeta: CGFloat,
    dt: CGFloat,
    initialSign: CGFloat
  ) -> (x: CGFloat, v: CGFloat) {
    var (x, v) = SpringSolver.evaluate(from: x0, to: 0, initialVelocity: v0, omega: omega, zeta: zeta, elapsed: dt)
    // Critically damped or overdamped springs never cross the target when
    // driven inward faster than natural decay: clamp on arrival at the target.
    if zeta >= 0.99, initialSign != 0, x * initialSign < 0 {
      x = 0
      v = 0
    }
    return (x, v)
  }
}

/// Layout shared by the catch-up chrome (SwiftUI) and the inset cards (UIKit).
enum CatchUpMetrics {
  static let readColor = UIColor(red: 0.08, green: 0.57, blue: 0.42, alpha: 1)
  static let readControlColor = UIColor(red: 0.06, green: 0.46, blue: 0.34, alpha: 1)
  static let keepColor = UIColor(red: 0.34, green: 0.38, blue: 0.52, alpha: 1)
  static let headerHeight: CGFloat = 52
  static let footerHeight: CGFloat = 74
  static var sideInset: CGFloat { CatchUpTunables.sideInset.value }
  static let composerInset: CGFloat = 12
  /// Concentric with the 28 pt composer capsule inset 12 pt from the card's
  /// leading, trailing, and bottom edges (`28 + 12 = 40`).
  static var cornerRadius: CGFloat { CatchUpTunables.cornerRadius.value }
  /// Keeps the composer concentric with the card's rounded bottom corners.
  static let composerClearance = UIEdgeInsets(
    top: 0, left: composerInset, bottom: composerInset, right: composerInset
  )

  /// Opening a card into its session, where the composer strip's snapshot
  /// (the composer and the card's clearance below it) lands: its composer
  /// where the session's rests, the full-screen resting gap off the safe area.
  static func composerLandingTop(screenHeight: CGFloat, safeBottom: CGFloat, stripHeight: CGFloat) -> CGFloat {
    screenHeight - safeBottom - ComposerTunables.restingBottomGap(windowBottom: safeBottom)
      + composerClearance.bottom - stripHeight
  }

  /// A glass-like specular rim in dark mode so the inset card stands clear of
  /// the dark backdrop; standard separator in light mode.
  static func borderColor(for traits: UITraitCollection, factor: CGFloat = 1) -> CGColor {
    let base: UIColor = traits.userInterfaceStyle == .dark
      ? UIColor.white.withAlphaComponent(0.16)
      : UIColor.separator.resolvedColor(with: traits)
    return base.withAlphaComponent(base.cgColor.alpha * factor).cgColor
  }
}
