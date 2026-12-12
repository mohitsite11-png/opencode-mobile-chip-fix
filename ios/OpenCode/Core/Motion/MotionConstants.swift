import CoreGraphics
import SwiftUI

/// The app's motion vocabulary (`docs/motion.md`): fourteen roles, each a
/// `MotionRole` (`Motion.panelOpen`, `Motion.release`, …) that SwiftUI, UIKit,
/// Core Animation and `SpringSolver` all read, plus the shared geometry,
/// stagger and ambient values the roles use.
///
/// The numbers live here as tunables, grouped in the Tuning Panel's global
/// Motion group (Springs, Fades, Geometry, Ambient) on every screen. Keep each
/// `Tunable` / `TunableSpring` declaration on one line so
/// `bun scripts/tune.ts bake` can rewrite defaults in place.
nonisolated enum Motion {
  static let sectionTitles = ["Springs", "Fades", "Geometry", "Ambient"]

  // MARK: - Springs (duration s, bounce)

  static let microInSpring = TunableSpring("motion.springs.microIn", "Micro in", duration: 0.26, bounce: 0.15)
  static let microOutSpring = TunableSpring("motion.springs.microOut", "Micro out", duration: 0.18, bounce: 0.0)
  static let layoutSpring = TunableSpring("motion.springs.layout", "Layout", duration: 0.34, bounce: 0.0)
  static let collapseSpring = TunableSpring("motion.springs.collapse", "Collapse", duration: 0.26, bounce: 0.0)
  static let panelOpenSpring = TunableSpring("motion.springs.panelOpen", "Panel open", duration: 0.40, bounce: 0.10)
  static let panelCloseSpring = TunableSpring("motion.springs.panelClose", "Panel close", duration: 0.30, bounce: 0.0)
  static let surfaceSpring = TunableSpring("motion.springs.surface", "Surface", duration: 0.44, bounce: 0.0)
  static let flightSpring = TunableSpring("motion.springs.flight", "Flight", duration: 0.38, bounce: 0.0)
  /// Critically damped release stiffness (ω, rad/s): `2π / ω` ≈ 0.22 s.
  static let releaseOmega = Tunable<CGFloat>("motion.springs.releaseOmega", "Release ω", default: 28.5, in: 12...60, step: 0.5)
  /// Fallback for keyboard-riding motion when UIKit's own curve isn't available.
  static let keyboardDuration = Tunable<Double>("motion.springs.keyboard", "Keyboard fallback (s)", default: 0.267, in: 0.15...0.5, step: 0.005)

  // MARK: - Fades & Eases (seconds)

  static let pressDuration = Tunable<Double>("motion.fades.press", "Press down (s)", default: 0.10, in: 0.04...0.25, step: 0.01)
  static let swapInDuration = Tunable<Double>("motion.fades.swapIn", "Swap in (s)", default: 0.22, in: 0.08...0.5, step: 0.01)
  static let swapOutDuration = Tunable<Double>("motion.fades.swapOut", "Swap out (s)", default: 0.14, in: 0.06...0.4, step: 0.01)
  static let dimDuration = Tunable<Double>("motion.fades.dim", "Dim (s)", default: 0.32, in: 0.1...0.8, step: 0.01)
  static let reducedDuration = Tunable<Double>("motion.fades.reduced", "Reduce Motion fade (s)", default: 0.20, in: 0.05...0.5, step: 0.01)
  /// One beat after glass starts growing before its content arrives.
  static let contentDelay = Tunable<Double>("motion.fades.contentDelay", "Content delay (s)", default: 0.05, in: 0...0.2, step: 0.01)
  static let staggerStep = Tunable<Double>("motion.fades.staggerStep", "Stagger step (s)", default: 0.02, in: 0...0.08, step: 0.005)
  static let staggerCap = Tunable<Double>("motion.fades.staggerCap", "Stagger cap (s)", default: 0.10, in: 0.02...0.3, step: 0.01)

  // MARK: - Geometry & Thresholds (points, ratios)

  static let pressScale = Tunable<CGFloat>("motion.geometry.pressScale", "Press scale", default: 0.97, in: 0.90...1.0, step: 0.005)
  static let microInScale = Tunable<CGFloat>("motion.geometry.microInScale", "Micro in scale", default: 0.85, in: 0.5...1.0, step: 0.01)
  static let swapScale = Tunable<CGFloat>("motion.geometry.swapScale", "Swap & exit scale", default: 0.96, in: 0.85...1.0, step: 0.01)
  static let rollDistance = Tunable<CGFloat>("motion.geometry.rollDistance", "Roll (pt)", default: 5, in: 0...16, step: 0.5)
  static let blurSubtle = Tunable<CGFloat>("motion.geometry.blurSubtle", "Subtle blur (pt)", default: 3, in: 0...12, step: 0.5)
  static let blurPanel = Tunable<CGFloat>("motion.geometry.blurPanel", "Panel blur (pt)", default: 8, in: 0...24, step: 0.5)
  static let blurSheet = Tunable<CGFloat>("motion.geometry.blurSheet", "Sheet blur (pt)", default: 14, in: 0...30, step: 0.5)
  static let blurBackdrop = Tunable<CGFloat>("motion.geometry.blurBackdrop", "Backdrop blur (pt)", default: 18, in: 0...40, step: 0.5)
  static let entranceRise = Tunable<CGFloat>("motion.geometry.entranceRise", "Entrance rise (pt)", default: 6, in: 0...20, step: 1)
  static let panelRise = Tunable<CGFloat>("motion.geometry.panelRise", "Panel rise (pt)", default: 10, in: 0...28, step: 1)
  static let widthLead = Tunable<CGFloat>("motion.geometry.widthLead", "Flight width lead (×)", default: 1.65, in: 1.0...2.5, step: 0.05)
  static let flickVelocity = Tunable<CGFloat>("motion.geometry.flickVelocity", "Flick (pt/s)", default: 250, in: 100...900, step: 25)

  // MARK: - Ambient Clock (seconds)

  static let breathPeriod = Tunable<Double>("motion.ambient.breathPeriod", "Breath period (s)", default: 1.70, in: 0.8...3.5, step: 0.05)
  static let sweepPeriod = Tunable<Double>("motion.ambient.sweepPeriod", "Sweep period (s)", default: 1.60, in: 0.6...3.5, step: 0.05)

  // MARK: - Roles

  static let press = MotionRole.press
  static let microIn = MotionRole.microIn
  static let microOut = MotionRole.microOut
  static let swap = MotionRole.swap
  static let layout = MotionRole.layout
  static let collapse = MotionRole.collapse
  static let panelOpen = MotionRole.panelOpen
  static let panelClose = MotionRole.panelClose
  static let surface = MotionRole.surface
  static let release = MotionRole.release
  static let flight = MotionRole.flight
  static let keyboard = MotionRole.keyboard
  static let dim = MotionRole.dim
  static let reduced = MotionRole.reduced

  /// Lists every role's tunables in the panel before anything has animated,
  /// in section order, and drops overrides left on keys this vocabulary
  /// retired.
  static func register(in store: TuningStore = .shared) {
    store.register(microInSpring)
    store.register(microOutSpring)
    store.register(layoutSpring)
    store.register(collapseSpring)
    store.register(panelOpenSpring)
    store.register(panelCloseSpring)
    store.register(surfaceSpring)
    store.register(flightSpring)
    store.register(releaseOmega)
    store.register(keyboardDuration)
    store.register(pressDuration, swapInDuration, swapOutDuration, dimDuration, reducedDuration, contentDelay, staggerStep, staggerCap)
    store.register(pressScale, microInScale, swapScale, rollDistance, blurSubtle, blurPanel, blurSheet, blurBackdrop, entranceRise, panelRise, widthLead, flickVelocity)
    store.register(breathPeriod, sweepPeriod)
    let stale = store.overrides.keys.filter(isRetiredKey)
    if !stale.isEmpty {
      store.set(Dictionary(uniqueKeysWithValues: stale.map { ($0, nil as TuneValue?) }))
    }
  }

  /// The component-named keys the roles replaced (`motion.morphOpen.duration`,
  /// `motion.reducedFade`, …).
  static func isRetiredKey(_ key: String) -> Bool {
    let parts = key.split(separator: ".")
    guard parts.count >= 2, parts[0] == "motion" else { return false }
    return retiredNames.contains(String(parts[1]))
  }

  private static let retiredNames: Set<String> = [
    "morphOpen", "morphClose", "panelOpen", "settle", "disclosureOpen", "microPop", "microExit", "drawerSlide",
    "reducedFade", "fadeFast", "fadeStandard", "fadeSlow", "contentDelay", "handoffDelay", "staggerStep",
    "foldHandoverRatio", "blurSubtle", "blurPanel", "blurSheet", "blurBackdrop", "entranceRise", "panelRise",
  ]

  // MARK: - Deprecated (migrate to roles in Phase 3; removed in Phase 5)

  /// Today's 0.34 s / 0.12 panel spring, kept fixed for the screens that
  /// haven't moved to `Motion.panelOpen` yet.
  @available(*, deprecated, message: "Use Motion.panelOpen")
  static let legacyPanelOpen = MotionSpring(duration: 0.34, bounce: 0.12)
  @available(*, deprecated, renamed: "swapInDuration")
  static var fadeStandard: Tunable<Double> { swapInDuration }
  @available(*, deprecated, renamed: "swapOutDuration")
  static var fadeFast: Tunable<Double> { swapOutDuration }
  @available(*, deprecated, renamed: "dimDuration")
  static var fadeSlow: Tunable<Double> { dimDuration }
  @available(*, deprecated, renamed: "reducedDuration")
  static var reducedFade: Tunable<Double> { reducedDuration }
  @available(*, deprecated, message: "Use Motion.<role>.animation(reduceMotion:)")
  static var reducedFadeAnimation: Animation { reduced.curve().animation }
  @available(*, deprecated, renamed: "microIn")
  static var microPop: MotionRole { microIn }
  @available(*, deprecated, renamed: "microOut")
  static var microExit: MotionRole { microOut }
  @available(*, deprecated, renamed: "panelClose")
  static var morphClose: MotionRole { panelClose }
  @available(*, deprecated, renamed: "layout")
  static var disclosureOpen: MotionRole { layout }
  @available(*, deprecated, renamed: "release")
  static var drawerSlide: MotionRole { release }
}

/// A fixed spring in SwiftUI's terms, for the few deprecated aliases that
/// must keep today's numbers until their screens migrate.
nonisolated struct MotionSpring: Equatable, Sendable {
  var duration: Double
  var bounce: Double

  var animation: Animation { .spring(duration: duration, bounce: bounce) }

  /// The spring, or `Motion.reduced` under Reduce Motion.
  func animation(reduceMotion: Bool, delay: Double = 0) -> Animation {
    let base = reduceMotion ? Motion.reduced.curve().animation : animation
    return delay > 0 ? base.delay(delay) : base
  }
}

extension TunableSpring {
  /// Returns the spring animation, or `Motion.reduced` when `reduceMotion`
  /// is true, optionally delayed by `delay` seconds.
  nonisolated func animation(reduceMotion: Bool, delay: Double = 0) -> Animation {
    let base = reduceMotion ? Motion.reduced.curve().animation : animation
    return delay > 0 ? base.delay(delay) : base
  }

  /// Returns the spring animation, or `Motion.reduced` when `reduceMotion`
  /// is true, delayed by `delay.value` seconds.
  nonisolated func animation(reduceMotion: Bool, delay: Tunable<Double>) -> Animation {
    animation(reduceMotion: reduceMotion, delay: delay.value)
  }
}

extension Tunable where Value == Double {
  /// `.easeOut(duration: value)` (or `Motion.reduced` when `reduceMotion` is true).
  nonisolated func easeOut(delay: Double = 0, reduceMotion: Bool = false) -> Animation {
    let base: Animation = reduceMotion ? Motion.reduced.curve().animation : .easeOut(duration: value)
    return delay > 0 ? base.delay(delay) : base
  }

  /// `.easeOut(duration: value)` delayed by `delay.value`.
  nonisolated func easeOut(delay: Tunable<Double>, reduceMotion: Bool = false) -> Animation {
    easeOut(delay: delay.value, reduceMotion: reduceMotion)
  }

  /// `.easeInOut(duration: value)` (or `Motion.reduced` when `reduceMotion` is true).
  nonisolated func easeInOut(delay: Double = 0, reduceMotion: Bool = false) -> Animation {
    let base: Animation = reduceMotion ? Motion.reduced.curve().animation : .easeInOut(duration: value)
    return delay > 0 ? base.delay(delay) : base
  }

  /// `.easeInOut(duration: value)` delayed by `delay.value`.
  nonisolated func easeInOut(delay: Tunable<Double>, reduceMotion: Bool = false) -> Animation {
    easeInOut(delay: delay.value, reduceMotion: reduceMotion)
  }
}
