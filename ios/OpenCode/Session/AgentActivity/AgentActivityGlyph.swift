import SwiftUI

extension EnvironmentValues {
  @Entry var agentActivityScope: String? = nil
}

/// The agent activity glyph: a small round LED orb whose dots draw one of
/// Kit's designs per state (`ActivityGyro`), morphing with momentum from one
/// to the next. The dots and glow are the dot orb's
/// (`prototypes/ios-kit/dot-orb/layer.js`): a 7 × 7 grid masked to a disc.
/// It redraws only while something moves or cools; Done and Failed flash,
/// settle and stop, and Reduce Motion shows each state's still pose.
struct AgentActivityGlyph: View {
  var source: AgentActivitySource = .running
  /// The layout box. The orb is 2 pt narrower (4 pt from 24 pt up), and its glow spills past it.
  var size: CGFloat = 18
  /// Hidden behind something that stands in for it: hold the pose, draw nothing new.
  var isPaused = false
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.transcriptTimelineGate) private var timelineGate
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.agentActivityScope) private var scope
  #if DEBUG
  @Environment(\.glyphStepTrace) private var glyphStepTrace
  #endif
  @State private var localModel = AgentActivityGlyphModel()
  /// Bumped when the glyph comes to rest, to pause or slow the timeline.
  @State private var rests = 0

  var body: some View {
    let model = scope.flatMap { scope in
      source.animationKey.map { AgentActivityGlyphModels.shared.model(for: scope + "|" + $0) }
    } ?? localModel
    let lab = AgentActivityLab.shared.override
    let now = Date.timeIntervalSinceReferenceDate
    let current = source.activity(at: now, lab: lab)
    let _ = rests
    let resting = model.rests(in: current)
    // Done and Failed hold. Under Reduce Motion every state holds a still
    // pose; a slow tick still notices the next state. Hidden or in the
    // background it stops; resuming steps on from the held pose (each step
    // is at most 1/30 s), so nothing jumps. Hosted transcript cells read
    // visibility from `timelineGate` rather than `scenePhase`.
    let hostPaused = timelineGate?.isPaused ?? (scenePhase != .active)
    let paused = isPaused || hostPaused || (current.isFinal && resting)
    // 60 Hz by Kit's choice, Oct 17: looks better than 30; Apple would allow lower
    let interval: Double? = reducedMotion && resting ? 0.5 : AmbientRate.foreground.minimumInterval
    TimelineView(.animation(minimumInterval: interval, paused: paused)) { context in
      let frame = model.advance(
        to: context.date.timeIntervalSinceReferenceDate, source: source, lab: lab, reduceMotion: reducedMotion
      )
      #if DEBUG
      let _ = frame.stepped && !paused ? glyphStepTrace.map(GlyphAdvanceProbe.stepped) : nil
      #endif
      AgentActivityOrb.view(
        field: frame.field,
        size: size,
        dark: colorScheme == .dark,
        scale: displayScale
      )
      .onChange(of: frame.resting) { _, resting in
        if resting { rests += 1 }
      }
    }
    .frame(width: size, height: size)
    .allowsHitTesting(false)
    .accessibilityLabel(current.isFinal ? current.label : "Running")
    .accessibilityValue(current.isFinal ? "" : current.label)
  }
}

extension AgentActivitySource {
  /// How fast the orb's own time runs: the Working line's Done or Failed
  /// plays inside its shorter finale.
  fileprivate var rate: Double {
    guard case let .session(working) = self, working.phase != .running else { return 1 }
    return WorkingActivity.finaleRate
  }

  fileprivate var animationKey: String? {
    switch self {
    case let .subagent(agent): agent.sessionID.map { "subagent|" + $0 }
    case .summary: "summary"
    case let .session(working): "working|" + (working.key ?? "")
    case .running, .lab: nil
    }
  }
}

/// Visual state outlives a mounted glyph, not a reducer or its effects. A
/// returning session resumes its held phase instead of drawing a new seed.
@MainActor
class GlyphModelCache<Model> {
  private let make: @MainActor () -> Model
  private var models: [String: Model] = [:]
  private var order: [String] = []

  init(_ make: @escaping @MainActor () -> Model) {
    self.make = make
  }

  func model(for key: String) -> Model {
    let model = models[key] ?? make()
    models[key] = model
    if order.last != key {
      order.removeAll { $0 == key }
      order.append(key)
    }
    while order.count > 64 { models[order.removeFirst()] = nil }
    return model
  }
}

@MainActor
final class AgentActivityGlyphModels: GlyphModelCache<AgentActivityGlyphModel> {
  fileprivate static let shared = AgentActivityGlyphModels()

  init() {
    super.init(AgentActivityGlyphModel.init)
  }
}

/// The glyph's simulation, kept across body updates: purely visual state.
@MainActor
final class AgentActivityGlyphModel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  struct Frame {
    var field: GyroField?
    /// Nothing moves until the state changes or an event arrives.
    var resting = false
    /// Time moved on since the last frame.
    var stepped = false
  }

  private var gyro: ActivityGyro?
  private var reduceMotion = false
  private var last: TimeInterval?
  private var counts = AgentActivityCounts()

  /// Showing `activity` and still.
  func rests(in activity: AgentActivity) -> Bool { gyro?.op == activity && gyro?.isResting == true }

  func advance(to now: TimeInterval, source: AgentActivitySource, lab: AgentActivityOverride?, reduceMotion: Bool) -> Frame {
    let activity = source.activity(at: now, lab: lab)
    let counts = source.counts(at: now, lab: lab)
    if gyro == nil || reduceMotion != self.reduceMotion {
      // First sight: the state as it stands, settled, never an entrance.
      gyro = ActivityGyro(activity, reduceMotion: reduceMotion, seed: Double(abs(ObjectIdentifier(self).hashValue % 97)) / 13)
      self.reduceMotion = reduceMotion
      self.counts = counts
      last = now
    }
    guard let gyro else { return Frame() }
    if gyro.op != activity { gyro.set(activity) }
    let new = counts.since(self.counts)
    self.counts = counts
    // A burst after a pause arrives a few at a time, as it would have live.
    for _ in 0..<min(new.tool, 3) { gyro.event(.tool) }
    for _ in 0..<min(new.output, 3) { gyro.event(.output) }
    // The Working line's finale plays faster, in steps no longer than usual.
    let rawDt = min(1 / 30, max(0, now - (last ?? now))) * source.rate
    let dt = AnimationTimeScale.shared.scaledDelta(rawDt)
    last = now
    var remaining = dt
    while remaining > 1e-6 {
      let step = min(1 / 30, remaining)
      gyro.step(step)
      remaining -= step
    }
    return Frame(field: gyro.render(GyroCell.seven, dt: dt), resting: gyro.isResting, stepped: dt > 0)
  }
}

/// Draws the orb: its soft radial glow, then each dot with its white-hot
/// core and a faint halo, in one GPU pass via `ShaderLibrary.activityOrbField`.
nonisolated enum AgentActivityOrb {
  static func margin(_ size: CGFloat) -> CGFloat { (size * 0.42).rounded() }
  static func diameter(_ size: CGFloat) -> CGFloat { size - (size >= 24 ? 4 : 2) }

  // `prototypes/ios-kit/dot-orb/index.js`'s palette: the scope's cool pearl and four phosphor accents.
  // Done's green and Failed's red are round 4's settled solids (Deep green, Warm red), and `hot` is the
  // flash they cool from (`prototypes/activity-glyph/round4.html`).
  typealias RGB = SIMD3<Double>
  struct Palette {
    var base: RGB, core: RGB
    var accents: [ActivityAccent: (RGB, RGB)]
    var hot: [ActivityAccent: (RGB, RGB)]
  }

  static let dark = Palette(
    base: DotScopeMetalShared.coolPearlDark.base, core: DotScopeMetalShared.coolPearlDark.core,
    accents: [
      .orange: (RGB(1.0, 0.64, 0.30), RGB(1.0, 0.88, 0.70)), .red: (RGB(1.0, 0.32, 0.24), RGB(1.0, 0.56, 0.46)),
      .green: (RGB(0.20, 0.80, 0.42), RGB(0.50, 0.93, 0.62)), .blue: (RGB(0.42, 0.66, 1.0), RGB(0.80, 0.90, 1.0)),
    ],
    hot: [.green: (RGB(0.86, 1.0, 0.90), RGB(1, 1, 1)), .red: (RGB(1.0, 0.90, 0.84), RGB(1, 1, 1))]
  )
  // A step darker than the scope's light ink, to carry beside 15 pt text.
  static let light = Palette(
    base: RGB(0.27, 0.32, 0.42), core: RGB(0.09, 0.12, 0.2),
    accents: [
      .orange: (RGB(0.95, 0.52, 0.12), RGB(0.78, 0.36, 0.02)), .red: (RGB(0.85, 0.17, 0.12), RGB(0.66, 0.08, 0.05)),
      .green: (RGB(0.06, 0.55, 0.26), RGB(0.02, 0.42, 0.18)), .blue: (RGB(0.1, 0.45, 0.95), RGB(0.02, 0.28, 0.72)),
    ],
    hot: [.green: (RGB(0.36, 0.86, 0.52), RGB(0.22, 0.76, 0.40)), .red: (RGB(1.0, 0.46, 0.36), RGB(0.96, 0.32, 0.24))]
  )

  // The layer's look: glow sigma (cells), unlit grid, dot scale, glow strength and its light-mode share.
  static let sigma = 2.2, unlit = 1.0, dotScale = 1.0, glowStrength = 1.5, lightGlow = 0.45, shaderGlow = 0.55

  private static func saturate(_ c: RGB, _ k: Double) -> RGB {
    let l = c.x * 0.299 + c.y * 0.587 + c.z * 0.114
    return RGB(repeating: l) + (c - RGB(repeating: l)) * k
  }

  private static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB { a + (b - a) * t }

  /// Glow colour, as the scope derives it from a trace's two colours.
  private static func glowColor(_ a: RGB, _ b: RGB, dark: Bool) -> RGB {
    let c = dark ? saturate(mix(a, b, 0.5), 1.5) : mix(saturate(a, 1.95), RGB(1, 1, 1), 0.15)
    return c.clamped(lowerBound: .zero, upperBound: RGB(1, 1, 1))
  }

  /// Single-pass GPU quad rendered by `ShaderLibrary.activityOrbField` (`AgentActivityShaders.metal`).
  /// `cells` places the field's dots: the orb's disc (`GyroCell.seven`), which the shell glyph shares.
  @MainActor
  @ViewBuilder
  static func view(
    field: GyroField?,
    cells: [GyroCell] = GyroCell.seven,
    size: CGFloat,
    dark: Bool,
    scale: CGFloat
  ) -> some View {
    let side = size + 2 * margin(size)
    if let field {
      let packed = pack(
        field,
        cells: cells,
        area: CGSize(width: side, height: side),
        layout: size,
        dark: dark,
        scale: scale
      )
      Rectangle()
        .fill(.white)
        .frame(width: side, height: side)
        .colorEffect(ShaderLibrary.activityOrbField(.floatArray(packed)))
    } else {
      Color.clear
        .frame(width: side, height: side)
    }
  }

  /// Packs the simulation field into the 268-float uniform array for `ShaderLibrary.activityOrbField`.
  nonisolated static func pack(
    _ field: GyroField,
    cells: [GyroCell] = GyroCell.seven,
    area: CGSize,
    layout size: CGFloat,
    dark: Bool,
    scale: CGFloat
  ) -> [Float] {
    let palette = dark ? Self.dark : Self.light
    // The accent blended by the state's colour weights.
    var sum = 0.0, accent = RGB.zero, accentCore = RGB.zero
    for (key, weight) in field.weights where weight > 1e-3 {
      guard let pair = palette.accents[key] else { continue }
      sum += weight; accent += pair.0 * weight; accentCore += pair.1 * weight
    }
    let tint = min(1, sum)
    if sum >= 1e-3 { accent /= sum; accentCore /= sum } else { accent = palette.base; accentCore = palette.core }
    var glowRGB = mix(glowColor(palette.base, palette.core, dark: dark), glowColor(accent, accentCore, dark: dark), sum >= 1e-3 ? tint : 0)
    // A flash warms the neutral pair toward its hot colour: lit dots cool from it into the accent, dim ones back to pearl.
    var neutral = palette.base, neutralCore = palette.core
    let heat = Gyro.clamp(field.heat, 0, 1)
    if heat > 1e-3, let hot = palette.hot(for: field.weights) {
      neutral = mix(neutral, hot.0, heat); neutralCore = mix(neutralCore, hot.1, heat)
      glowRGB = mix(glowRGB, glowColor(hot.0, hot.1, dark: dark), heat)
    }

    // The grid snaps to device pixels: a whole number of pixels per cell.
    let n = 7.0
    let pitchPixels = max(2, (diameter(size) * scale / n).rounded())
    let pitch = pitchPixels / scale
    let gridSide = n * pitch
    let originX = ((area.width * scale - gridSide * scale) / 2).rounded(.down) / scale
    let originY = ((area.height * scale - gridSide * scale) / 2).rounded(.down) / scale
    let peak = (dark ? 0.3 : 0.19) * shaderGlow * glowStrength * (dark ? 1 : lightGlow)
    let a0 = (dark ? 0.06 : 0.075) * unlit

    return [Float](unsafeUninitializedCapacity: 23 + 49 * 5) { buffer, initializedCount in
      buffer.initialize(repeating: 0)
      buffer[0] = Float(originX)
      buffer[1] = Float(originY)
      buffer[2] = Float(pitch)
      buffer[3] = Float(scale)
      buffer[4] = Float(field.glow)
      buffer[5] = Float(peak)
      buffer[6] = dark ? 1.0 : 0.0
      buffer[7] = Float(a0)
      buffer[8] = Float(glowRGB.x)
      buffer[9] = Float(glowRGB.y)
      buffer[10] = Float(glowRGB.z)
      buffer[11] = Float(neutral.x)
      buffer[12] = Float(neutral.y)
      buffer[13] = Float(neutral.z)
      buffer[14] = Float(neutralCore.x)
      buffer[15] = Float(neutralCore.y)
      buffer[16] = Float(neutralCore.z)
      buffer[17] = Float(accent.x)
      buffer[18] = Float(accent.y)
      buffer[19] = Float(accent.z)
      buffer[20] = Float(accentCore.x)
      buffer[21] = Float(accentCore.y)
      buffer[22] = Float(accentCore.z)

      let count = min(cells.count, field.dots.count)
      var i = 0
      while i < count {
        let cell = cells[i]
        let dot = field.dots[i]
        let idx = cell.row * 7 + cell.column
        if idx >= 0, idx < 49 {
          let base = 23 + idx * 5
          buffer[base] = Float(dot.light)
          buffer[base + 1] = Float(dot.fresh)
          buffer[base + 2] = Float(dot.accent)
          buffer[base + 3] = Float(dot.size * dotScale)
          buffer[base + 4] = 1.0
        }
        i += 1
      }
      initializedCount = 23 + 49 * 5
    }
  }
}

nonisolated extension AgentActivityOrb.Palette {
  /// The flash colour for the state's accents, blended by their weights; nil when none flashes.
  func hot(for weights: [ActivityAccent: Double]) -> (AgentActivityOrb.RGB, AgentActivityOrb.RGB)? {
    var sum = 0.0, a = AgentActivityOrb.RGB.zero, b = AgentActivityOrb.RGB.zero
    for (key, weight) in weights where weight > 1e-3 {
      guard let pair = hot[key] else { continue }
      sum += weight; a += pair.0 * weight; b += pair.1 * weight
    }
    return sum < 1e-3 ? nil : (a / sum, b / sum)
  }
}
