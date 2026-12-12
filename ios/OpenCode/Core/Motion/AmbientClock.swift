import QuartzCore
import SwiftUI

/// The app's one ambient heartbeat (`docs/motion.md`): a breath every
/// `Motion.breathPeriod` and a sweep every `Motion.sweepPeriod`, both phase
/// locked to the render server's clock (slowed with `AnimationTimeScale`), so
/// everything breathing or sweeping on screen moves together, whether it's
/// drawn by `AmbientTimelineView` or a `RenderServerLoop.breath`/`.sweep`.
nonisolated enum AmbientClock {
  static var breathPeriod: Double { max(0.2, Motion.breathPeriod.value) }
  static var sweepPeriod: Double { max(0.2, Motion.sweepPeriod.value) }

  /// The breath's settled excursion, held under Reduce Motion.
  static let settledBreath: Double = 0.5

  /// A sine ease: each half of the breath on Core Animation, matching
  /// `breath(at:)`'s cosine.
  static var breathTimingFunction: CAMediaTimingFunction {
    CAMediaTimingFunction(controlPoints: 0.37, 0, 0.63, 1)
  }

  /// The render server's (scaled) clock at `date`, for a `TimelineView`.
  static func mediaTime(for date: Date) -> CFTimeInterval {
    AnimationTimeScale.shared.now(at: CACurrentMediaTime() + date.timeIntervalSinceNow)
  }

  /// `0..<1` through a cycle of `period` at `mediaTime`.
  static func phase(at mediaTime: CFTimeInterval, period: Double) -> Double {
    let phase = mediaTime.truncatingRemainder(dividingBy: max(period, 0.01)) / max(period, 0.01)
    return phase < 0 ? phase + 1 : phase
  }

  /// The breath's excursion at `mediaTime`: `0` at rest, `1` at the trough.
  static func breath(at mediaTime: CFTimeInterval) -> Double {
    0.5 - 0.5 * cos(2 * .pi * phase(at: mediaTime, period: breathPeriod))
  }

  /// `0..<1` through the sweep at `mediaTime` (a `fraction` of the period
  /// for a small spinner).
  static func sweep(at mediaTime: CFTimeInterval, fraction: Double = 1) -> Double {
    phase(at: mediaTime, period: sweepPeriod * fraction)
  }

  struct Sample: Equatable, Sendable {
    /// `0` at rest, `1` at the trough.
    var breath: Double
    /// `0..<1` through the sweep.
    var sweep: Double
    /// The still pose under Reduce Motion: draw a sweep at rest.
    var isSettled: Bool

    static let settled = Sample(breath: AmbientClock.settledBreath, sweep: 0, isSettled: true)
  }

  static func sample(at date: Date) -> Sample {
    let time = mediaTime(for: date)
    return Sample(breath: breath(at: time), sweep: sweep(at: time), isSettled: false)
  }
}

/// How often an ambient loop draws: small foreground glyphs at 60 Hz, large
/// slow background fields at 30 Hz.
nonisolated enum AmbientRate: Sendable {
  case foreground, background

  var minimumInterval: Double {
    switch self {
    case .foreground: 1.0 / 60.0
    case .background: 1.0 / 30.0
    }
  }
}

/// Draws `content` from the shared `AmbientClock`: paused while `isActive`
/// is false (off screen, covered) or the scene isn't active, and on the
/// settled pose, never moving, under Reduce Motion. In a hosted cell, where
/// `scenePhase` doesn't track the app, gate it with `isActive`.
struct AmbientTimelineView<Content: View>: View {
  var rate: AmbientRate = .foreground
  var isActive = true
  @ViewBuilder let content: (AmbientClock.Sample) -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  init(rate: AmbientRate = .foreground, isActive: Bool = true, @ViewBuilder content: @escaping (AmbientClock.Sample) -> Content) {
    self.rate = rate
    self.isActive = isActive
    self.content = content
  }

  var body: some View {
    TimelineView(.animation(minimumInterval: rate.minimumInterval, paused: reduceMotion || !isActive || scenePhase != .active)) { context in
      content(reduceMotion ? .settled : AmbientClock.sample(at: context.date))
    }
  }
}
