import SwiftUI

/// How the session title animates while syncing or Auto Renaming.
nonisolated enum TitleLoadingStyle: String, TunableChoice {
  /// D-48 Option 4 (Today): opacity breathes smoothly down to 45% and back on the render server.
  case breathing
  /// Wide cosine specular highlight sweeping left-to-right from the leading edge.
  case shimmer
  /// Warm/cool pearl phosphor wave matching the Activity Orb's palette.
  case phosphor
  /// Horizontal travelling cosine wave lifting and brightening each character.
  case wave

  static var current: Self {
    launchOverride ?? TitleLoadingTunables.style.value
  }

  /// A lab run's style from its environment or launch arguments, read once.
  private static let launchOverride: Self? = {
#if DEBUG || PERF
    if let value = ProcessInfo.processInfo.environment["OPENCODE_LAB_TITLE_STYLE"].flatMap(Self.init(rawValue:)) { return value }
    let args = ProcessInfo.processInfo.arguments
    if let idx = args.firstIndex(of: "-lab-title-loading-style"), idx + 1 < args.count { return Self(rawValue: args[idx + 1]) }
#endif
    return nil
  }()
}

/// D-54 (Developer Mode → Tuning → Session → Title). A change restarts a
/// loading title from where it is, so it shows without a relaunch.
nonisolated enum TitleLoadingTunables {
  static let style = Tunable<TitleLoadingStyle>("session.title.loadingStyle", "Title loading style", default: .breathing)
  static let minOpacity = Tunable<Double>("session.titleLoading.minOpacity", "Breath min opacity", default: 0.45, in: 0.1...0.95, step: 0.01)
  static let sweepPeriod = Tunable<Double>("session.titleLoading.sweepPeriod", "Shimmer / wave period (s)", default: 1.45, in: 0.5...4, step: 0.05)
  static let replaySeconds = Tunable<Double>("session.titleLoading.replaySeconds", "Title Loading replay length (s)", default: 4, in: 1...12, step: 0.5)

  /// 1 Today (Breathing) · 2 Shimmer Sweep · 3 Phosphor Pulse · 4 Letter Wave, as recorded for D-54.
  static let options = TuningPresets("session.titleLoading", "Title Loading", [
    TuningPreset("Today"),
    TuningPreset("Shimmer Sweep", style.preset(.shimmer)),
    TuningPreset("Phosphor Pulse", style.preset(.phosphor)),
    TuningPreset("Letter Wave", style.preset(.wave)),
  ])

  /// Breathing (its depth and period still tunable): the shipped modifier draws it.
  static var usesShippedLook: Bool {
    TitleLoadingStyle.current == .breathing
  }

  static func register(in store: TuningStore = .shared) {
    store.register(options)
    store.register(style)
    store.register(minOpacity, sweepPeriod, replaySeconds)
  }
}

/// The playground's Title Loading replay: titles load as if syncing while it runs.
@MainActor @Observable
final class TitleLoadingReplay {
  static let shared = TitleLoadingReplay()
  private(set) var isLoading = false
  private var run = 0

  /// Loads for `replaySeconds` of animation time (slow motion stretches it), then eases back.
  func play() {
    run &+= 1
    let current = run
    isLoading = true
    let wall = AnimationTimeScale.shared.wallSeconds(forVirtual: TitleLoadingTunables.replaySeconds.value)
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(wall))
      guard current == self.run else { return }
      self.isLoading = false
    }
  }
}

/// How a title looks while it loads (D-48 Breathing): its opacity breathes
/// slowly down to 45% and back, starting from full, and eases back to full
/// from wherever it is when the loading ends. Under Reduce Motion it holds a
/// steady dim that fades in and out.
///
/// Every change of state carries on from what's on screen: the new curve
/// starts at the old one's opacity and speed, and the difference decays on a
/// critically damped spring, so nothing ever jumps.
nonisolated struct TitleBreath: Equatable {
  /// Seconds per breath: the app's one breath (`AmbientClock`).
  static var period: Double { AmbientClock.breathPeriod }
  /// How far a breath dims: full down to 45%.
  static var depth: Double { 1 - TitleLoadingTunables.minOpacity.value }
  /// Reduce Motion's steady dim.
  static let reducedOpacity = 0.5
  /// The spring's response as it eases in and out of a breath.
  static let response = 0.3
  /// How long the ease back to full takes, within half a percent.
  static let settleSeconds: TimeInterval = 0.34

  var isActive = false
  var reduceMotion = false
  /// When this curve began.
  var start: TimeInterval = 0
  /// Seconds into the breath at `start`.
  var phase: TimeInterval = 0
  /// What was on screen minus this curve's target at `start`, and its rate.
  var offset = 0.0
  var offsetVelocity = 0.0

  /// The resting title: full opacity, still.
  static let rest = TitleBreath()

  /// The opacity this curve heads for, and its rate, at `time`.
  func target(at time: TimeInterval) -> (opacity: Double, velocity: Double) {
    guard isActive else { return (1, 0) }
    if reduceMotion { return (Self.reducedOpacity, 0) }
    let omega = 2 * Double.pi / Self.period
    let x = omega * (phase + time - start)
    return (1 - Self.depth * (0.5 - 0.5 * cos(x)), -Self.depth * 0.5 * omega * sin(x))
  }

  /// The title's opacity, and its rate, at `time`.
  func value(at time: TimeInterval) -> (opacity: Double, velocity: Double) {
    let (opacity, velocity) = target(at: time)
    let omega = 2 * Double.pi / Self.response
    let t = max(0, time - start)
    let b = offsetVelocity + omega * offset
    let decay = exp(-omega * t)
    let error = (offset + b * t) * decay
    let errorVelocity = (b - omega * (offset + b * t)) * decay
    return (min(1, max(0, opacity + error)), velocity + errorVelocity)
  }

  func opacity(at time: TimeInterval) -> Double { value(at: time).opacity }

  /// Whether the title has come to rest: a breath never does; a steady dim
  /// or full opacity does once the spring has settled.
  func isSettled(at time: TimeInterval) -> Bool {
    if isActive, !reduceMotion { return false }
    return time - start >= Self.settleSeconds - 1e-9
  }

  /// Where a settled title rests: a steady dim, or full.
  var restingOpacity: Double { isActive && reduceMotion ? Self.reducedOpacity : 1 }

  /// Describes how the render server animates `TitleBreath` from `time` onward
  /// without a main-actor `TimelineView`, preserving phase and opacity continuity
  /// across starts, mid-breath stops, mid-ease-back resumes, and Reduce Motion toggles.
  struct RenderServerPlan: Equatable {
    /// Immediate opacity at `time` (matches `opacity(at: time)` so nothing jumps).
    var initialOpacity: Double
    /// Optional first leg to the `0.45` trough when resuming with `phase > 0`
    /// (e.g. mid-ease-back or after turning off Reduce Motion while active).
    var leadInToTroughDuration: TimeInterval?
    /// Half-period (`period / 2 = 0.85 s`) for the repeating render-server breath
    /// (`0.45 ↔ 1.0`), or `nil` when settling to a steady `targetOpacity`.
    var repeatingHalfPeriod: TimeInterval?
    /// Final or repeating target opacity (`0.45`, `1.0`, or `0.5` under Reduce Motion).
    var targetOpacity: Double
    /// Spring response when settling to `1.0` or `reducedOpacity`.
    var springResponse: Double?
  }

  /// Computes the continuous render-server animation plan starting at `time`.
  func renderServerPlan(at time: TimeInterval) -> RenderServerPlan {
    let current = opacity(at: time)
    let trough = 1 - Self.depth
    guard isActive else {
      return RenderServerPlan(
        initialOpacity: current,
        leadInToTroughDuration: nil,
        repeatingHalfPeriod: nil,
        targetOpacity: 1.0,
        springResponse: Self.response
      )
    }
    if reduceMotion {
      return RenderServerPlan(
        initialOpacity: current,
        leadInToTroughDuration: nil,
        repeatingHalfPeriod: nil,
        targetOpacity: Self.reducedOpacity,
        springResponse: Self.response
      )
    }
    let half = Self.period / 2
    let wrappedPhase = phase.truncatingRemainder(dividingBy: Self.period)
    if wrappedPhase > 0.01, wrappedPhase < half - 0.01 {
      // Mid-way down (e.g. resumed while easing back or leaving Reduce Motion):
      // glide from `current` down to the `0.45` trough over the remaining
      // `half - wrappedPhase`, then repeat `0.45 ↔ 1.0` across the full range.
      return RenderServerPlan(
        initialOpacity: current,
        leadInToTroughDuration: half - wrappedPhase,
        repeatingHalfPeriod: half,
        targetOpacity: 1.0,
        springResponse: nil
      )
    }
    return RenderServerPlan(
      initialOpacity: current,
      leadInToTroughDuration: nil,
      repeatingHalfPeriod: half,
      targetOpacity: trough,
      springResponse: nil
    )
  }

  /// Smooth `0 ↔ 1` intensity envelope (using `reduceMotion`'s critically-damped
  /// spring between `1.0` and `reducedOpacity`) for the drawn loading styles.
  func envelope(at time: TimeInterval) -> Double {
    let span = max(1e-6, 1 - Self.reducedOpacity)
    return min(1, max(0, (1 - opacity(at: time)) / span))
  }

  /// The curve from `time` on, toward breathing or resting, carrying on from
  /// what's on screen. A breath picks up where the title already is on its
  /// way down, so easing back in never restarts it from full.
  func retargeted(active: Bool, reduceMotion: Bool, at time: TimeInterval) -> TitleBreath {
    let (opacity, velocity) = value(at: time)
    var next = TitleBreath(isActive: active, reduceMotion: reduceMotion, start: time)
    if active, !reduceMotion {
      let dimmed = min(1, max(0, (1 - opacity) / Self.depth))
      next.phase = acos(1 - 2 * dimmed) / (2 * Double.pi) * Self.period
    }
    let target = next.target(at: time)
    next.offset = opacity - target.opacity
    next.offsetVelocity = velocity - target.velocity
    return next
  }
}

extension View {
  /// The loading look of a title: it breathes (`TitleBreath`) on the render
  /// server, or draws the loading style tuning picked. Used
  /// while a session resyncs and while the server writes a title.
  func titleBreathing(_ active: Bool) -> some View {
    modifier(TitleLoadingLook(isActive: active))
  }
}

/// Today's look (Breathing, `TitleLoadingTunables` at their defaults, which
/// is what everyone without tuning reads) draws with the modifier that
/// shipped before D-54; a tuned style uses `TitleBreathing`.
private struct TitleLoadingLook: ViewModifier {
  let isActive: Bool

  func body(content: Content) -> some View {
    if TitleLoadingTunables.usesShippedLook {
      content.modifier(ShippedTitleBreathing(isActive: isActive || TitleLoadingReplay.shared.isLoading))
    } else {
      content.modifier(TitleBreathing(isActive: isActive))
    }
  }
}

/// The breathing that shipped before D-54, unchanged (`TitleBreath` drawn by
/// a `TimelineView` while the opacity moves).
private struct ShippedTitleBreathing: ViewModifier {
  let isActive: Bool
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var breath = TitleBreath.rest
  /// Frames are drawn only while the opacity changes.
  @State private var isMoving = false

  func body(content: Content) -> some View {
    TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: !isMoving || scenePhase != .active)) { context in
      // Dim with opacity, not a foreground style: the title's own style
      // (inner) would win over one applied here.
      content.opacity(isMoving
        ? breath.opacity(at: context.date.timeIntervalSinceReferenceDate)
        : breath.restingOpacity)
    }
    .onChange(of: isActive, initial: true) { _, _ in retarget() }
    .onChange(of: reducedMotion) { _, _ in retarget() }
    .task(id: breath) {
      // Stop drawing once a fade has settled; a breath runs until it ends.
      guard isMoving, !(breath.isActive && !breath.reduceMotion) else { return }
      // motion-allow: sleep-visual-timer -- stops the clock once TitleBreath's analytic ease has settled; nothing is timed by it
      try? await Task.sleep(for: .seconds(TitleBreath.settleSeconds))
      guard !Task.isCancelled else { return }
      isMoving = false
    }
  }

  private func retarget() {
    guard isActive != breath.isActive || reducedMotion != breath.reduceMotion else { return }
    breath = breath.retargeted(active: isActive, reduceMotion: reducedMotion, at: Date.timeIntervalSinceReferenceDate)
    isMoving = true
  }
}

private struct TitleBreathing: ViewModifier {
  let ownActive: Bool
  init(isActive: Bool) { ownActive = isActive }
  private var isActive: Bool { ownActive || TitleLoadingReplay.shared.isLoading }
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @State private var breath = TitleBreath.rest
  @State private var envelopeBreath = TitleBreath.rest
  /// Render-server opacity target for Option 1 (`.breathing`) and Reduce Motion.
  /// Driven by `withAnimation` so RenderBox / Core Animation steps opacity on
  /// the render server with zero main-actor `TimelineView` wakeups.
  @State private var renderServerOpacity = 1.0
  /// Token for the two-leg handoff when a resumed breath glides from an
  /// intermediate opacity down to the `0.45` trough before repeating `0.45 ↔ 1.0`.
  @State private var leadInToken = 0
  @State private var leadInDuration: TimeInterval = 0
  /// Frames are drawn on the main actor only for the drawn styles while active/settling.
  @State private var shaderMoving = false
  @State private var shaderCycleStart: TimeInterval = 0

  func body(content: Content) -> some View {
    let style = TitleLoadingStyle.current
    if style == .breathing || reducedMotion {
      // Dim with opacity on the render server, not a foreground style: the
      // title's own style (inner) would win over one applied here, and
      // RenderBox / Core Animation advances `.opacity` even if the main thread
      // is busy decoding a sync snapshot.
      content
        .opacity(renderServerOpacity)
        .onChange(of: isActive, initial: true) { _, _ in retargetRenderServer() }
        .onChange(of: reducedMotion) { _, _ in retargetRenderServer() }
        .onChange(of: BreathShape(period: TitleBreath.period, depth: TitleBreath.depth)) { _, _ in
          if isActive { retargetRenderServer(forceRestart: true) }
        }
        .onChange(of: scenePhase) { _, phase in
          if phase == .active, isActive { retargetRenderServer(forceRestart: true) }
        }
        .task(id: leadInToken) {
          guard leadInToken > 0, isActive, !reducedMotion, leadInDuration > 0 else { return }
          // motion-allow: sleep-visual-timer -- the render-server breath's lead-in leg hands over to its loop
          try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: leadInDuration)))
          guard !Task.isCancelled, isActive, !reducedMotion else { return }
          // motion-allow: bare-system-curve -- the render-server breath: half an AmbientClock breath each way
          withAnimation(.easeInOut(duration: TitleBreath.period / 2).repeatForever(autoreverses: true)) {
            renderServerOpacity = 1.0
          }
        }
    } else {
      let dark: Float = colorScheme == .dark ? 1 : 0
      TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: !shaderMoving || scenePhase != .active)) { context in
        let now = AnimationTimeScale.shared.referenceNow(at: context.date.timeIntervalSinceReferenceDate)
        let intensity = Float(shaderMoving ? envelopeBreath.envelope(at: now) : (isActive ? 1 : 0))
        let elapsed = Float(max(0, now - shaderCycleStart))
        shaderBody(content: content, style: style, elapsed: elapsed, intensity: intensity, dark: dark)
      }
      .onChange(of: isActive, initial: true) { _, _ in retargetShader() }
      .onChange(of: reducedMotion) { _, _ in retargetShader() }
      .task(id: envelopeBreath) {
        guard shaderMoving, !envelopeBreath.isActive else { return }
        // motion-allow: sleep-visual-timer -- stops the clock once TitleBreath's analytic ease has settled; nothing is timed by it
        try? await Task.sleep(for: .seconds(AnimationTimeScale.shared.wallSeconds(forVirtual: TitleBreath.settleSeconds)))
        guard !Task.isCancelled else { return }
        shaderMoving = false
      }
    }
  }

  // The styles draw with gradients and copies of the title masked to its
  // glyphs, not Metal: the title sits on Liquid Glass, which drops a
  // `colorEffect` or `layerEffect` layer inside it (D-54 recorded the
  // styles as plain dims because of it).
  @ViewBuilder
  private func shaderBody(content: Content, style: TitleLoadingStyle, elapsed: Float, intensity: Float, dark: Float) -> some View {
    // One structure at every intensity: switching to the bare title at rest
    // would give it a new identity as the look starts and stops.
    let k = Double(min(1, max(0, intensity)))
    let t = Double(elapsed)
    switch style {
    case .breathing:
      content.opacity(1 - k * TitleBreath.depth)
    case .shimmer:
      // Base eases to 38% while a wide soft highlight sweeps left to right
      // from the leading edge, once per `sweepPeriod`.
      let phase = (t / TitleLoadingTunables.sweepPeriod.value).truncatingRemainder(dividingBy: 1)
      content
        .opacity(1 - 0.62 * k)
        .overlay {
          GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let band = width * 0.72
            LinearGradient(
              stops: [
                .init(color: .primary.opacity(0), location: 0),
                .init(color: .primary.opacity(0.5), location: 0.25),
                .init(color: .primary, location: 0.5),
                .init(color: .primary.opacity(0.5), location: 0.75),
                .init(color: .primary.opacity(0), location: 1),
              ],
              startPoint: .leading, endPoint: .trailing
            )
            .frame(width: band, height: geometry.size.height)
            .offset(x: (-0.36 + 1.72 * phase) * width - band / 2)
          }
          .opacity(k)
          .mask(content)
          .allowsHitTesting(false)
        }
    case .phosphor:
      // A warm and cool pearl wash, the Activity Orb's palette, drifting
      // across the glyphs while the title breathes gently.
      let breathWave = 0.5 - 0.5 * cos(t * (2 * Double.pi / 1.6))
      let drift = (t / 2.3).truncatingRemainder(dividingBy: 1)
      let warm = dark > 0.5 ? Color(red: 1.0, green: 0.78, blue: 0.5) : Color(red: 0.88, green: 0.5, blue: 0.12)
      let cool = dark > 0.5 ? Color(red: 0.5, green: 0.78, blue: 1.0) : Color(red: 0.16, green: 0.45, blue: 0.92)
      content
        .opacity(1 - k * (0.28 + 0.34 * breathWave))
        .overlay {
          GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            LinearGradient(colors: [warm, cool, warm, cool, warm], startPoint: .leading, endPoint: .trailing)
              .frame(width: width * 2, height: geometry.size.height)
              .offset(x: (drift - 1) * width)
          }
          .opacity(k * (0.55 + 0.35 * breathWave))
          .mask(content)
          .allowsHitTesting(false)
        }
    case .wave:
      // A travelling wave across the title's letters: each lifts and
      // brightens as a crest passes, left to right, drawn by the title's
      // own text renderer.
      content.textRenderer(TitleWaveRenderer(
        time: t * 1.45 / TitleLoadingTunables.sweepPeriod.value,
        intensity: k
      ))
    }
  }

  private func retargetRenderServer(forceRestart: Bool = false) {
    let now = AnimationTimeScale.shared.referenceNow()
    guard forceRestart || isActive != breath.isActive || reducedMotion != breath.reduceMotion else { return }
    breath = breath.retargeted(active: isActive, reduceMotion: reducedMotion, at: now)
    let plan = breath.renderServerPlan(at: now)
    leadInToken = 0
    leadInDuration = 0

    // Sync `renderServerOpacity` to the exact on-screen opacity `plan.initialOpacity`
    // before starting the new animation so transitions (including stopping from a
    // `1.0`-targeted repeating loop or leaving Reduce Motion) never jump or no-op.
    var snap = Transaction(animation: nil)
    snap.disablesAnimations = true
    withTransaction(snap) {
      renderServerOpacity = plan.initialOpacity
    }

    if let springResponse = plan.springResponse {
      // motion-allow: raw-spring -- lands where TitleBreath's analytic settle (`response`) does, so nothing jumps
      withAnimation(.spring(duration: springResponse, bounce: 0)) {
        renderServerOpacity = plan.targetOpacity
      }
    } else if let leadIn = plan.leadInToTroughDuration {
      let trough = 1 - TitleBreath.depth
      // motion-allow: bare-system-curve -- the breath's first leg down to its trough, then the loop
      withAnimation(.easeOut(duration: leadIn)) {
        renderServerOpacity = trough
      }
      leadInDuration = leadIn
      leadInToken &+= 1
    } else if let half = plan.repeatingHalfPeriod {
      // motion-allow: bare-system-curve -- the render-server breath: half an AmbientClock breath each way
      withAnimation(.easeInOut(duration: half).repeatForever(autoreverses: true)) {
        renderServerOpacity = plan.targetOpacity
      }
    }
  }

  private func retargetShader() {
    let now = AnimationTimeScale.shared.referenceNow()
    guard isActive != envelopeBreath.isActive else { return }
    if isActive, envelopeBreath.isSettled(at: now) {
      shaderCycleStart = now
    }
    // `reduceMotion: true` on `TitleBreath` steps a critically-damped 0.30 s
    // spring between `1.0` and `reducedOpacity`, which `envelope(at:)` maps to `0 ↔ 1`.
    envelopeBreath = envelopeBreath.retargeted(active: isActive, reduceMotion: true, at: now)
    shaderMoving = true
  }
}

/// D-54 Letter Wave: each glyph's opacity and height follow a cosine wave
/// travelling left to right.
nonisolated struct TitleWaveRenderer: TextRenderer {
  var time: Double
  var intensity: Double

  func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
    for line in layout {
      for run in line {
        for slice in run {
          let x = slice.typographicBounds.rect.midX
          let phase = time * 4.654 - Double(x / 105) * (2 * Double.pi)
          let crest = 0.5 + 0.5 * cos(phase)
          var glyph = ctx
          glyph.opacity = 1 - intensity * 0.65 * (1 - crest)
          glyph.translateBy(x: 0, y: sin(phase) * 1.45 * intensity)
          glyph.draw(slice)
        }
      }
    }
  }
}

private struct BreathShape: Equatable {
  var period: Double
  var depth: Double
}

/// Which title a header shows while titles change under a breath: a new
/// title waits while the old one breathes, and until that breath has eased
/// back to full, so the swap never blurs out a dimmed title. Another
/// identity (a session switched in place) shows its own title at once.
nonisolated struct TitleHold<Identity: Hashable>: Equatable {
  private(set) var identity: Identity
  private(set) var shown: String
  private var latest: String
  private var isBreathing: Bool
  /// When the last breath finishes easing back to full.
  private var settlesAt = -Double.infinity
  /// When a held title may show: look again then.
  private(set) var wakeAt: TimeInterval?

  init(identity: Identity, title: String, isBreathing: Bool) {
    self.identity = identity
    shown = title
    latest = title
    self.isBreathing = isBreathing
  }

  /// What to show for `identity` right now: before `update` has seen a new
  /// identity, its own latest title, never the last one's.
  func title(for identity: Identity, latest title: String) -> String {
    identity == self.identity ? shown : title
  }

  /// Takes the inputs of one update together, so a title arriving in the
  /// same update its breath ends still waits for the ease back.
  mutating func update(identity: Identity, title: String, isBreathing: Bool, now: TimeInterval) {
    guard identity == self.identity else {
      self = TitleHold(identity: identity, title: title, isBreathing: isBreathing)
      return
    }
    if self.isBreathing, !isBreathing { settlesAt = now + TitleBreath.settleSeconds }
    self.isBreathing = isBreathing
    latest = title
    settle(now: now)
  }

  /// Shows the held title once nothing breathes and the ease back is over.
  mutating func settle(now: TimeInterval) {
    wakeAt = nil
    guard latest != shown, !isBreathing else { return }
    // A wake that lands a hair early still counts: it never comes again.
    if now >= settlesAt - 0.02 { shown = latest } else { wakeAt = settlesAt }
  }
}

/// Shows a title through `TitleHold`. `content` gets the title to show and
/// whether its change may animate: not on the first frame of another
/// identity, which swaps in place.
struct BreathingTitleHold<Identity: Hashable, Content: View>: View {
  let identity: Identity
  let title: String
  let isBreathing: Bool
  @ViewBuilder let content: (_ title: String, _ animates: Bool) -> Content
  @State private var hold: TitleHold<Identity>?

  var body: some View {
    let isCurrent = hold?.identity == identity
    content(hold?.title(for: identity, latest: title) ?? title, isCurrent)
      .onChange(of: Input(identity: identity, title: title, isBreathing: isBreathing), initial: true) { _, input in
        let now = Date.timeIntervalSinceReferenceDate
        if hold == nil {
          hold = TitleHold(identity: input.identity, title: input.title, isBreathing: input.isBreathing)
        } else {
          hold?.update(identity: input.identity, title: input.title, isBreathing: input.isBreathing, now: now)
        }
      }
      .task(id: hold?.wakeAt) {
        guard let wakeAt = hold?.wakeAt else { return }
        let wait = wakeAt - Date.timeIntervalSinceReferenceDate
        if wait > 0 {
          try? await Task.sleep(for: .seconds(wait))
          guard !Task.isCancelled else { return }
        }
        hold?.settle(now: Date.timeIntervalSinceReferenceDate)
      }
  }

  private struct Input: Equatable {
    var identity: Identity
    var title: String
    var isBreathing: Bool
  }
}

extension AnyTransition {
  /// A title replacing another (`MotionPose.roll`): the old one rolls up and
  /// out as the new one rises in from below, through the swap's scale and
  /// blur; a cross-fade under Reduce Motion. Timed by the caller's
  /// transaction (`Motion.swap`), so a title swapped in place without one
  /// doesn't move.
  static func titleRoll(reduceMotion: Bool) -> AnyTransition {
    guard !reduceMotion else { return .opacity }
    let distance = Motion.rollDistance.value
    return AnyTransition(MotionPoseTransition(inserted: .roll(distance), removed: .roll(-distance)))
  }
}
