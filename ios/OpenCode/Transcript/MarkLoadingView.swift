import SwiftUI

/// How long a load waits before the mark shows, and how long it stays once
/// it has. Its fades are `Motion.swap`'s.
nonisolated enum MarkLoadingTunables {
  static let appearDelay = Tunable<Double>("mark.loading.delay", "Wait before showing", default: 0.3, in: 0...1, step: 0.01)
  static let minimumTime = Tunable<Double>("mark.loading.minimum", "Minimum time shown", default: 0.4, in: 0...1, step: 0.01)
}

/// Presentation time only. A nil start is a cached transcript: no loading treatment.
/// Both the live row and its leaving copy use the same start, so rehosting cannot
/// restart the delay or interrupt the fade in.
nonisolated struct MarkLoadingTiming: Equatable {
  var start: TimeInterval?
  var delay: Double = MarkLoadingTunables.appearDelay.value
  var minimum: Double = MarkLoadingTunables.minimumTime.value
  /// The mark arrives on `Motion.swap`'s entrance.
  var fadeIn: Double = Motion.swapInDuration.value
  /// The hand-off: the content arrives on `Motion.swap`'s entrance as the
  /// mark leaves on its quicker exit.
  var fadeOut: Double = Motion.swapInDuration.value

  func opacity(at now: TimeInterval) -> Double {
    guard let start else { return 0 }
    let progress = min(1, max(0, (now - start - delay) / fadeIn))
    return progress * progress * (3 - 2 * progress)
  }

  /// nil means content arrived before the indicator appeared. Never delay it.
  func handoffDelay(at now: TimeInterval) -> Double? {
    guard let start, now > start + delay else { return nil }
    // Even if tuning shortens the minimum, finish the entrance before leaving.
    return max(0, start + delay + max(minimum, fadeIn) - now)
  }

  func isSettled(at now: TimeInterval) -> Bool {
    guard let start else { return true }
    return now >= start + delay + fadeIn
  }
}

/// The chat-bubbles glyph, pulsing while waiting (OC-430's breath) inside 505's
/// delayed fade. Its original loading timestamp also drives the leaving copy,
/// preserving the pulse's phase. Hosted cells can't read `scenePhase`, so the
/// list passes `isHidden` for a background scene, a hidden list or an off-screen row.
struct MarkLoadingView: View {
  var loadingSince: TimeInterval?
  var isHidden = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ScaledMetric(relativeTo: .largeTitle) private var scaledGlyphBase: CGFloat = 48
  @State private var settled = false

  var body: some View {
    let timing = MarkLoadingTiming(start: loadingSince)
    let paused = Self.isPaused(loadingSince: loadingSince, isHidden: isHidden, settled: settled, reducedMotion: isReduced)
    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { context in
      let now = AnimationTimeScale.shared.referenceNow(at: context.date.timeIntervalSinceReferenceDate)
      let elapsed = loadingSince.map { now - $0 - timing.delay }
      Image(systemName: "bubble.left.and.bubble.right")
        .font(.system(size: glyphPointSize, weight: .regular))
        .foregroundStyle(.secondary)
        .scaleEffect(LoadingGlyphPulse.scale(at: elapsed, reducedMotion: isReduced))
        .opacity(timing.opacity(at: now) * LoadingGlyphPulse.opacity(at: elapsed, reducedMotion: isReduced))
        .onChange(of: timing.isSettled(at: now), initial: true) { _, value in settled = value }
    }
    .id(paused)
    .id(loadingSince)
    .onChange(of: loadingSince) { _, _ in settled = false }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// The pulse runs only while a load shows on screen; under Reduce Motion it stops once in.
  nonisolated static func isPaused(loadingSince: TimeInterval?, isHidden: Bool, settled: Bool, reducedMotion: Bool) -> Bool {
    isHidden || loadingSince == nil || (settled && reducedMotion)
  }

  private var glyphPointSize: CGFloat {
    scaledGlyphBase * (EmptyStateTunables.glyphSize.value / EmptyStateTunables.glyphSize.defaultValue)
  }

  private var isReduced: Bool {
    #if DEBUG
    reduceMotion || OpenCodeLab.reducesMotion
    #else
    reduceMotion
    #endif
  }
}

/// A cosine pulse from full (once faded in) down to the breath trough and
/// back, one `AmbientClock` breath long. Reduce Motion holds a steady dim instead.
nonisolated enum LoadingGlyphPulse {
  static func excursion(at elapsed: TimeInterval?) -> Double {
    guard let elapsed else { return 0 }
    let period = AmbientClock.breathPeriod
    return 0.5 - 0.5 * cos(max(0, elapsed) * 2 * .pi / period)
  }

  static func opacity(at elapsed: TimeInterval?, reducedMotion: Bool) -> Double {
    if reducedMotion { return EmptyStateTunables.reducedLoadingOpacity.value }
    return 1 - excursion(at: elapsed) * (1 - EmptyStateTunables.breathMinOpacity.value)
  }

  static func scale(at elapsed: TimeInterval?, reducedMotion: Bool) -> CGFloat {
    guard !reducedMotion else { return 1 }
    return 1 - CGFloat(excursion(at: elapsed)) * (1 - EmptyStateTunables.breathMinScale.value)
  }
}
