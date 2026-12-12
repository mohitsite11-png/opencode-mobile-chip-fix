import ComposableArchitecture
import SwiftUI
import UIKit

struct TranscriptHistoryStatusView: View {
  var isLoading: Bool
  var error: String?
  var retry: () -> Void

  var body: some View {
    VStack(spacing: TranscriptMetrics.clustered) {
      if isLoading {
        // Every open pages once to learn whether history exists; healthy
        // round trips should not flash activity into a settled transcript.
        DelayedProgressView()
          .accessibilityLabel("Loading earlier messages")
      } else if let error {
        Text(error).font(.footnote).foregroundStyle(.secondary)
        Button("Retry", action: retry)
          .buttonStyle(.plain)
          .font(.footnote)
          .frame(minHeight: 44)
      } else {
        Color.clear.frame(height: 1).accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, TranscriptMetrics.standard)
  }
}

/// A spinner that only appears once a wait has lasted long enough to
/// notice, fading in on `Motion.swap`.
struct DelayedProgressView: View {
  var delay: Duration = .milliseconds(400)
  @State private var isVisible = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ProgressView()
      .controlSize(.small)
      .opacity(isVisible ? 1 : 0) // tap-target: ok a spinner, not a control
      .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: isVisible)
      .task {
        // motion-allow: sleep-visual-timer -- the wait before a spinner is worth showing (a dwell, not an exit)
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        isVisible = true
      }
  }
}

/// Tunables for the empty and loading session state (`OC-430`).
nonisolated enum EmptyStateTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Empty"]

  static let breathMinOpacity = Tunable<Double>("transcript.empty.breathMinOpacity", "Empty breath min opacity", default: 0.45, in: 0.1...0.95, step: 0.01)
  static let breathMinScale = Tunable<CGFloat>("transcript.empty.breathMinScale", "Empty breath min scale", default: 0.94, in: 0.8...1.0, step: 0.01)
  static let reducedLoadingOpacity = Tunable<Double>("transcript.empty.reducedLoadingOpacity", "Empty Reduce Motion dim", default: 0.5, in: 0.2...0.9, step: 0.05)
  static let glyphSize = Tunable<CGFloat>("transcript.empty.glyphSize", "Empty glyph size (pt)", default: 48, in: 28...72, step: 1)
  static let glyphSpacing = Tunable<CGFloat>("transcript.empty.glyphSpacing", "Empty glyph-to-title gap (pt)", default: 14, in: 4...32, step: 1)
  static let subtitleSpacing = Tunable<CGFloat>("transcript.empty.subtitleSpacing", "Empty title-to-subtitle gap (pt)", default: 6, in: 2...20, step: 1)
  static let verticalOffset = Tunable<CGFloat>("transcript.empty.verticalOffset", "Empty vertical offset (pt)", default: 0, in: -80...80, step: 2)

  static func register(in store: TuningStore = .shared) {
    store.register(breathMinOpacity, reducedLoadingOpacity)
    store.register(breathMinScale, glyphSize, glyphSpacing, subtitleSpacing, verticalOffset)
    store.register(MarkLoadingTunables.appearDelay, MarkLoadingTunables.minimumTime)
  }
}

/// Continuous cosine breath for the empty-state chat-bubbles glyph while a
/// session loads, one `AmbientClock` breath long, preserving phase,
/// position, and velocity across mid-breath settlement (on `Motion.layout`)
/// and Reduce Motion changes (on `Motion.reduced`).
nonisolated struct EmptyGlyphBreath: Equatable, Sendable {
  var isActive = false
  var reduceMotion = false
  var start: TimeInterval = 0
  var phase: TimeInterval = 0
  var offset = 0.0
  var offsetVelocity = 0.0

  static let rest = EmptyGlyphBreath()

  /// Normalized breath excursion target (`0` at full rest, `1` at trough) and its rate at `time`.
  func targetExcursion(at time: TimeInterval) -> (value: Double, velocity: Double) {
    guard isActive else { return (0, 0) }
    if reduceMotion { return (1, 0) }
    let period = AmbientClock.breathPeriod
    let omega = 2 * Double.pi / period
    let x = omega * (phase + max(0, time - start))
    return (0.5 - 0.5 * cos(x), 0.5 * omega * sin(x))
  }

  /// Normalized breath excursion (`0...1`) and its rate at `time`, including the
  /// critically-damped retargeting spring.
  func excursion(at time: TimeInterval) -> (value: Double, velocity: Double) {
    let target = targetExcursion(at: time)
    let error = settle(at: time)
    return (min(1, max(0, target.value + error.value)), target.velocity + error.velocity)
  }

  func opacity(at time: TimeInterval) -> Double {
    let w = excursion(at: time).value
    let minOpacity = reduceMotion
      ? EmptyStateTunables.reducedLoadingOpacity.value
      : EmptyStateTunables.breathMinOpacity.value
    return 1 - w * (1 - minOpacity)
  }

  func scale(at time: TimeInterval) -> CGFloat {
    guard !reduceMotion else { return 1 }
    let w = excursion(at: time).value
    return 1 - CGFloat(w) * (1 - EmptyStateTunables.breathMinScale.value)
  }

  var restingOpacity: Double {
    isActive && reduceMotion ? EmptyStateTunables.reducedLoadingOpacity.value : 1
  }

  var restingScale: CGFloat { 1 }

  func isSettled(at time: TimeInterval) -> Bool {
    if isActive, !reduceMotion { return false }
    let error = settle(at: time)
    return abs(error.value) < 0.002 && abs(error.velocity) < 0.01
  }

  /// What's left of a retarget's difference: it settles on `Motion.layout`
  /// (`Motion.reduced` under Reduce Motion), critically damped.
  private func settle(at time: TimeInterval) -> (value: Double, velocity: Double) {
    SpringSolver.evaluate(
      from: offset,
      to: 0,
      initialVelocity: offsetVelocity,
      duration: Motion.layout.curve(reduceMotion: reduceMotion).duration,
      bounce: 0,
      elapsed: max(0, time - start)
    )
  }

  func retargeted(active: Bool, reduceMotion: Bool, at time: TimeInterval) -> EmptyGlyphBreath {
    let current = excursion(at: time)
    var next = EmptyGlyphBreath(isActive: active, reduceMotion: reduceMotion, start: time)
    if active, !reduceMotion {
      let period = AmbientClock.breathPeriod
      let w = min(1, max(0, current.value))
      next.phase = acos(1 - 2 * w) / (2 * Double.pi) * period
    }
    let nextTarget = next.targetExcursion(at: time)
    next.offset = current.value - nextTarget.value
    next.offsetVelocity = current.velocity - nextTarget.velocity
    return next
  }
}

/// Coordinates the glyph's loading breath and the `PresenceGate` +
/// `MotionBlurReveal` reveal of "No messages yet" and its subtitle when
/// the transcript load settles empty.
nonisolated struct EmptyStateMotion: Equatable, Sendable {
  struct Sample: Equatable, Sendable {
    var glyphOpacity: Double
    var glyphScale: CGFloat
    var titleProgress: CGFloat
    var subtitleProgress: CGFloat
  }

  var isLoading = false
  var showsEmptyState = true
  var usesMarkLoading = false
  var reduceMotion = false
  var breath = EmptyGlyphBreath.rest
  var gate = PresenceGate(isOpen: true)
  var revealStart: TimeInterval = 0
  var revealTarget: Double = 1
  var titleFrom: Double = 1
  var titleVelocity: Double = 0
  var subtitleFrom: Double = 1
  var subtitleVelocity: Double = 0

  init(
    isLoading: Bool = false,
    showsEmptyState: Bool = true,
    usesMarkLoading: Bool = false,
    reduceMotion: Bool = false,
    now: TimeInterval = 0
  ) {
    let showsText = !isLoading && showsEmptyState
    let initialProgress = showsText ? 1.0 : 0.0
    self.isLoading = isLoading
    self.showsEmptyState = showsEmptyState
    self.usesMarkLoading = usesMarkLoading
    self.reduceMotion = reduceMotion
    self.breath = EmptyGlyphBreath(isActive: isLoading && !usesMarkLoading, reduceMotion: reduceMotion, start: now)
    self.gate = PresenceGate(isOpen: showsText)
    self.revealStart = now
    self.revealTarget = initialProgress
    self.titleFrom = initialProgress
    self.subtitleFrom = initialProgress
  }

  var showsEmptyText: Bool { !isLoading && showsEmptyState }

  /// The text reveals on `Motion.layout` and leaves on its exit
  /// (`Motion.collapse`); `Motion.reduced` under Reduce Motion.
  private var revealCurve: MotionCurve {
    Motion.layout.curve(revealTarget > 0.5 ? .enter : .exit, reduceMotion: reduceMotion)
  }

  /// The subtitle follows the title one stagger step behind, arriving.
  private var subtitleDelay: Double {
    !reduceMotion && revealTarget > 0.5 ? MotionRole.staggerDelay(index: 1) : 0
  }

  func titleState(at time: TimeInterval) -> (value: Double, velocity: Double) {
    let curve = revealCurve
    let evaluated = SpringSolver.evaluate(
      from: titleFrom,
      to: revealTarget,
      initialVelocity: titleVelocity,
      duration: curve.duration,
      bounce: curve.bounce,
      elapsed: max(0, time - revealStart)
    )
    return (min(1, max(0, evaluated.value)), evaluated.velocity)
  }

  func subtitleState(at time: TimeInterval) -> (value: Double, velocity: Double) {
    let curve = revealCurve
    let elapsed = max(0, time - revealStart) - subtitleDelay
    guard elapsed > 0 else { return (min(1, max(0, subtitleFrom)), subtitleVelocity) }
    let evaluated = SpringSolver.evaluate(
      from: subtitleFrom,
      to: revealTarget,
      initialVelocity: subtitleVelocity,
      duration: curve.duration,
      bounce: curve.bounce,
      elapsed: elapsed
    )
    return (min(1, max(0, evaluated.value)), evaluated.velocity)
  }

  func sample(at time: TimeInterval) -> Sample {
    Sample(
      glyphOpacity: breath.opacity(at: time),
      glyphScale: breath.scale(at: time),
      titleProgress: CGFloat(titleState(at: time).value),
      subtitleProgress: CGFloat(subtitleState(at: time).value)
    )
  }

  var restingSample: Sample {
    let progress = CGFloat(revealTarget)
    return Sample(
      glyphOpacity: breath.restingOpacity,
      glyphScale: breath.restingScale,
      titleProgress: progress,
      subtitleProgress: progress
    )
  }

  func isSettled(at time: TimeInterval) -> Bool {
    guard breath.isSettled(at: time) else { return false }
    let title = titleState(at: time)
    let subtitle = subtitleState(at: time)
    return abs(title.value - revealTarget) < 0.002
      && abs(title.velocity) < 0.01
      && abs(subtitle.value - revealTarget) < 0.002
      && abs(subtitle.velocity) < 0.01
  }

  /// Seconds until both the glyph breath and the text reveal settle, or `nil`
  /// while a continuous breath is running.
  func remainingSettleSeconds(at time: TimeInterval) -> TimeInterval? {
    if breath.isActive, !reduceMotion { return nil }
    if isSettled(at: time) { return 0 }
    let breathWindow = Motion.layout.curve(reduceMotion: reduceMotion).duration
    let revealWindow = revealCurve.duration + subtitleDelay
    let totalWindow = max(breathWindow, revealWindow) * 1.5
    let elapsed = max(0, time - max(breath.start, revealStart))
    return max(0.05, totalWindow - elapsed)
  }

  mutating func retarget(
    isLoading: Bool,
    showsEmptyState: Bool,
    usesMarkLoading: Bool = false,
    reduceMotion: Bool,
    at time: TimeInterval
  ) {
    guard isLoading != self.isLoading
      || showsEmptyState != self.showsEmptyState
      || usesMarkLoading != self.usesMarkLoading
      || reduceMotion != self.reduceMotion
    else { return }
    let currentTitle = titleState(at: time)
    let currentSubtitle = subtitleState(at: time)
    self.isLoading = isLoading
    self.showsEmptyState = showsEmptyState
    self.usesMarkLoading = usesMarkLoading
    self.reduceMotion = reduceMotion
    self.breath = breath.retargeted(active: isLoading && !usesMarkLoading, reduceMotion: reduceMotion, at: time)
    let showsText = !isLoading && showsEmptyState
    _ = gate.request(showsText)
    _ = gate.beginAnimation(to: showsText)
    self.revealStart = time
    self.revealTarget = showsText ? 1 : 0
    self.titleFrom = currentTitle.value
    self.titleVelocity = currentTitle.velocity
    self.subtitleFrom = currentSubtitle.value
    self.subtitleVelocity = currentSubtitle.velocity
  }

  mutating func completeGateIfSettled(at time: TimeInterval) {
    guard isSettled(at: time), !showsEmptyText else { return }
    _ = gate.complete(generation: gate.generation)
  }
}

/// Lays a row out at its natural height for self-sizing and centers it
/// vertically inside the cell's fitted viewport height.
struct CenteredRow: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let subview = subviews.first else { return .zero }
    let size = subview.sizeThatFits(.init(width: proposal.width, height: nil))
    let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? size.height
    return CGSize(width: proposal.width ?? size.width, height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(
      at: CGPoint(x: bounds.midX, y: bounds.midY),
      anchor: .center,
      proposal: .init(width: bounds.width, height: nil)
    )
  }
}

/// The inputs a hosted `TranscriptEmptyView` was built from.
nonisolated struct TranscriptEmptyRow: Equatable {
  var isLoading: Bool
  var showsEmptyState: Bool
  var loadingSince: TimeInterval?
}

struct TranscriptEmptyView: View {
  var isLoading = false
  var showsEmptyState = true
  var loadingSince: TimeInterval?
  var pulsePaused = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ScaledMetric(relativeTo: .largeTitle) private var scaledGlyphBase: CGFloat = 48
  @State private var motion = EmptyStateMotion()
  @State private var hasInitialized = false
  @State private var isMoving = false

  init(isLoading: Bool = false, showsEmptyState: Bool = true, loadingSince: TimeInterval? = nil, pulsePaused: Bool = false) {
    self.isLoading = isLoading
    self.showsEmptyState = showsEmptyState
    self.loadingSince = loadingSince
    self.pulsePaused = pulsePaused
    let usesMarkLoading = true
    let initial = EmptyStateMotion(
      isLoading: isLoading,
      showsEmptyState: showsEmptyState,
      usesMarkLoading: usesMarkLoading,
      reduceMotion: false,
      now: AnimationTimeScale.shared.referenceNow()
    )
    self._motion = State(initialValue: initial)
    self._isMoving = State(initialValue: !initial.isSettled(at: initial.revealStart))
  }

  /// Settled empty sessions keep their bubble glyph; only a load uses the mark.
  nonisolated static func showsMarkLoading(
    isLoading: Bool,
    showsEmptyState: Bool
  ) -> Bool {
    let showsText = !isLoading && showsEmptyState
    return !showsText
  }

  private struct Input: Equatable {
    var isLoading: Bool
    var showsEmptyState: Bool
    var usesMarkLoading: Bool
    var reduceMotion: Bool
  }

  private var glyphPointSize: CGFloat {
    scaledGlyphBase * (EmptyStateTunables.glyphSize.value / EmptyStateTunables.glyphSize.defaultValue)
  }

  var body: some View {
    let showsText = !isLoading && showsEmptyState
    let usesMarkLoading = true
    CenteredRow {
      // Never paused on `scenePhase`: transcript rows are `UIHostingConfiguration`
      // cells where `scenePhase` reads `.background`.
      TimelineView(.animation(paused: !isMoving)) { context in
        let now = AnimationTimeScale.shared.referenceNow(at: context.date.timeIntervalSinceReferenceDate)
        let currentMotion = hasInitialized
          ? motion
          : EmptyStateMotion(
              isLoading: isLoading,
              showsEmptyState: showsEmptyState,
              usesMarkLoading: usesMarkLoading,
              reduceMotion: reduceMotion,
              now: now
            )
        let active = hasInitialized ? isMoving : !currentMotion.isSettled(at: now)
        let sample = active ? currentMotion.sample(at: now) : currentMotion.restingSample
        VStack(spacing: EmptyStateTunables.glyphSpacing.value) {
          Group {
            if Self.showsMarkLoading(
              isLoading: isLoading,
              showsEmptyState: showsEmptyState
            ) {
              MarkLoadingView(
                loadingSince: loadingSince,
                isHidden: pulsePaused
              )
              .accessibilityElement(children: .ignore)
              .accessibilityLabel("Loading session")
              .accessibilityHidden(!isLoading)
            } else {
              Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: glyphPointSize, weight: .regular))
                .foregroundStyle(.secondary)
                .scaleEffect(sample.glyphScale)
                .opacity(sample.glyphOpacity)
                .accessibilityLabel("Loading session")
                .accessibilityHidden(!isLoading)
            }
          }

          VStack(spacing: EmptyStateTunables.subtitleSpacing.value) {
            Text("No messages yet")
              .font(.title2.weight(.bold))
              .foregroundStyle(.primary)
              .multilineTextAlignment(.center)
              .motionBlurReveal(
                progress: sample.titleProgress,
                blur: Motion.blurPanel.value,
                rise: Motion.entranceRise.value
              )

            Text("Start the session below")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
              .motionBlurReveal(
                progress: sample.subtitleProgress,
                blur: Motion.blurPanel.value,
                rise: Motion.entranceRise.value
              )
          }
          .accessibilityHidden(!showsText)
        }
        .offset(y: EmptyStateTunables.verticalOffset.value)
        .frame(maxWidth: .infinity)
        .padding(.vertical, TranscriptMetrics.standard)
      }
    }
    .onChange(
      of: Input(
        isLoading: isLoading,
        showsEmptyState: showsEmptyState,
        usesMarkLoading: usesMarkLoading,
        reduceMotion: reduceMotion
      ),
      initial: true
    ) { _, input in
      let now = AnimationTimeScale.shared.referenceNow()
      if !hasInitialized {
        hasInitialized = true
        motion = EmptyStateMotion(
          isLoading: input.isLoading,
          showsEmptyState: input.showsEmptyState,
          usesMarkLoading: input.usesMarkLoading,
          reduceMotion: input.reduceMotion,
          now: now
        )
      } else {
        motion.retarget(
          isLoading: input.isLoading,
          showsEmptyState: input.showsEmptyState,
          usesMarkLoading: input.usesMarkLoading,
          reduceMotion: input.reduceMotion,
          at: now
        )
      }
      isMoving = !motion.isSettled(at: now)
    }
    .task(id: motion) {
      let startNow = AnimationTimeScale.shared.referenceNow()
      guard isMoving, let wait = motion.remainingSettleSeconds(at: startNow) else { return }
      if wait > 0 {
        try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: wait)))
      }
      guard !Task.isCancelled else { return }
      let endNow = AnimationTimeScale.shared.referenceNow()
      motion.completeGateIfSettled(at: endNow)
      isMoving = !motion.isSettled(at: endNow)
    }
  }
}

/// Pending compaction; plain pending messages render through
/// `TranscriptUserMessageView`, and pending notices fold into the
/// transcript's Used N groups.
struct TranscriptQueuedInputView: View {
  let input: OpenCodeQueuedInput

  var body: some View {
    if input.isCompaction {
      // Admitted but not started; the durable row takes over while running.
      TranscriptRule(labelStyle: AnyShapeStyle(.tertiary)) {
        Image(systemName: "diamond").imageScale(.small)
        Text("Compaction queued")
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Compaction queued")
    }
  }
}
