import Foundation

/// The dot grid the scope draws on, laid out pixel-exact for one drawable.
nonisolated struct DotScopeGrid: Equatable, Sendable {
  /// Device pixels per point.
  let scale: Float
  /// The bar in points.
  let width: Float, height: Float
  /// Device pixels between dot centres.
  let pitch: Float
  let columns: Int, rows: Int
  /// The first dot cell's corner, in device pixels.
  let originX: Float, originY: Float

  init(pixelWidth: Int, pixelHeight: Int, scale: Float, pitch requestedPitch: Float = 3.5) {
    let pitch = max(3, (requestedPitch * scale).rounded())
    let w = Float(pixelWidth), h = Float(pixelHeight)
    self.scale = scale
    self.width = w / scale
    self.height = h / scale
    self.pitch = pitch
    // Odd, so the centre line sits on a row: a flat trace is one dot high, not two.
    let fit = max(5, Int(floor(h / pitch)) - 1)
    rows = fit % 2 == 0 ? fit - 1 : fit
    columns = max(1, Int(floor(w / pitch)))
    originX = floor((w - Float(columns) * pitch) / 2)
    originY = floor((h - Float(rows) * pitch) / 2)
  }

  var count: Int { columns * rows }

  /// A (fractional) column's centre, in points.
  func columnX(_ column: Float) -> Float { (originX + (column + 0.5) * pitch) / scale }
}

/// Haptic events for a voice call's lifecycle and controls.
nonisolated enum VoiceCallHaptic: String, Equatable, Sendable, Codable {
  case callStarted
  case sweepPass
  case connected
  case muted
  case unmuted
  case ended

  /// Maps a scheduler sound cue to its synchronized haptic feedback.
  static func forCue(_ cue: DotScopeSimulation.Cue) -> Self {
    switch cue {
    case .sweepRight, .sweepLeft: .sweepPass
    case .connected: .connected
    case .ended: .ended
    }
  }

  /// Maps a mute toggle to its haptic feedback.
  static func forMute(isMuted: Bool) -> Self {
    isMuted ? .muted : .unmuted
  }
}

/// The CPU half of the dot scope: an LED-matrix oscilloscope whose two traces,
/// you and the agent, braid like a double helix. Each voice is a sum of four
/// travelling sines whose amplitudes follow its loudness through a struck
/// spring, shaped by its spectrum. Amplitudes go into a short history that
/// each point reads delayed by its distance from the voice's own end, so
/// syllables roll outward from their side. Quiet, only the shared carrier is
/// left: two near-flat lines of dim dots crossing with a slow breath.
///
/// The LEDs behave like CRT phosphor: the beam is sampled at 120 Hz, and lit
/// dots fade over a few hundred milliseconds instead of switching off, burning
/// brightest where the beam lingers, so speech leaves soft trails. Behind
/// them, each voice has a glow centred behind its button that swells with it.
///
/// The traces are built here; lighting the dots from them (the per-dot
/// distance to each trace and the phosphor) runs either here (`render`) or,
/// with `beamsOnGPU`, in `dotScopeBeam` (DotScopeShaders.metal) from the
/// samples `takeBeams` hands over. Both do the same arithmetic.
///
/// The call only shares the retired call bar's sweep geometry (`Scan`): its
/// cues and haptics are still timed from where the beam would turn. Nothing
/// here draws a call.
///
/// Stepped at a fixed 240 Hz, so the same inputs always give the same picture.
nonisolated struct DotScopeSimulation: Sendable {
  /// The call's stage on its cue clock, for `VoiceCallSounds`.
  enum Stage: Equatable, Sendable {
    case connecting, live, ending
  }

  /// Synthesized sound cues timed by the call's stage clock.
  enum Cue: String, Equatable, Sendable, Codable {
    /// An odd connecting pass, from Mute's turnaround toward End.
    case sweepRight
    /// An even connecting pass, from End's turnaround toward Mute.
    case sweepLeft
    case connected
    case ended
  }

  /// Pure scheduler mapping the call's stage clock to scanner sweep pings, the
  /// connect chord, and the hang-up glide. Sweep pings mark the beam's
  /// turnarounds (pass 0 launches out of the call button, so it has none) and,
  /// like the connect chord, play only before the call first connects: a
  /// mid-call reconnect (`live → connecting → live`) is silent, and `.ended`
  /// plays only when a call that connected hangs up.
  struct SoundScheduler: Equatable, Sendable {
    static let passDuration: Double = Double(Scan.sweepPass)
    static let passOffset: Double = 0.02

    private(set) var stage: Stage?
    private(set) var elapsed: Double = 0
    private(set) var hasConnected = false
    private var pending: [Cue] = []

    init(stage: Stage? = nil) {
      self.stage = stage
    }

    /// When pass `pass`'s ping plays on the stage clock.
    static func pingTime(_ pass: Int) -> Double { passOffset + Double(pass) * passDuration }

    static func cue(forPass pass: Int) -> Cue { pass % 2 == 1 ? .sweepRight : .sweepLeft }

    /// Moves to `newStage`, `elapsed` seconds into it. The visuals start
    /// connecting at the tap and the audio engine joins their timeline
    /// later: turnarounds it missed stay silent.
    mutating func setStage(_ newStage: Stage, elapsed: Double = 0) {
      guard newStage != stage else { return }
      let previous = stage
      stage = newStage
      self.elapsed = max(0, elapsed)
      switch newStage {
      case .connecting:
        break
      case .live:
        if previous == .connecting, !hasConnected {
          pending.append(.connected)
        }
        hasConnected = true
      case .ending:
        if hasConnected {
          pending.append(.ended)
        }
      }
    }

    /// Advances the stage clock by `delta` seconds and schedules a ping for
    /// each scanner pass threshold crossed before the call first connects.
    mutating func advance(by delta: Double) {
      guard delta > 0 else { return }
      let previous = elapsed
      let next = previous + delta
      elapsed = next
      guard stage == .connecting, !hasConnected, next >= Self.pingTime(1) else { return }
      let firstPass = Int(floor((previous - Self.passOffset) / Self.passDuration)) + 1
      let lastPass = Int(floor((next - Self.passOffset) / Self.passDuration))
      // A late wake (suspension, a stalled pool) crosses several passes at
      // once; ping only the latest so cues and haptics never burst.
      guard lastPass >= max(1, firstPass) else { return }
      pending.append(Self.cue(forPass: lastPass))
    }

    /// Drains cues scheduled since the last poll.
    mutating func poll() -> [Cue] {
      guard !pending.isEmpty else { return [] }
      defer { pending.removeAll() }
      return pending
    }

    /// The next sweep pass ping while `.connecting` before first connect: its
    /// pass, its cue, and when it plays on the stage clock.
    var nextRing: (pass: Int, cue: Cue, elapsed: Double)? {
      guard stage == .connecting, !hasConnected else { return nil }
      let pass = max(1, Int(floor((elapsed - Self.passOffset) / Self.passDuration)) + 1)
      return (pass, Self.cue(forPass: pass), Self.pingTime(pass))
    }

    /// Seconds until the next sweep pass ping while `.connecting` before first connect.
    var nextRingDelay: Double? {
      nextRing.map { max(0.001, $0.elapsed - elapsed) }
    }
  }

  /// How long the ending sweep takes; the bar stays up this long after End.
  static let exitDuration: Double = 0.55

  static let bandCount = 16
  static let stepDuration: Double = 1 / 240

  /// One voice: smoothed level, an energy reservoir that builds over phrases,
  /// an underdamped kick struck by syllable onsets, and a smoothed spectrum.
  struct Voice: Sendable {
    var level: Float = 0
    var reservoir: Float = 0
    var energy: Float = 0
    var kick: Float = 0, kickVelocity: Float = 0
    var rawBands = [Float](repeating: 0, count: DotScopeSimulation.bandCount)
    var bands = [Float](repeating: 0, count: DotScopeSimulation.bandCount)
  }

  /// One voice's strand on the scope.
  struct Trace: Sendable {
    var envelope: Float = 0
    var amplitude: Float = 0, amplitudeVelocity: Float = 0
    /// The glow: a syllable follower into a calm spring, and a slow body that coasts through pauses.
    var glowFollower: Float = 0, glowSpring: Float = 0, glowSpringVelocity: Float = 0, glowBody: Float = 0
    var glow: Float = 0
    var phases: SIMD4<Float>
    /// Per sample: the overall amplitude, then one per travelling sine.
    var history = [Float](repeating: 0, count: DotScopeSimulation.historyLength * 5)
    var head = 0
  }

  private static let historyLength = 512
  private static let rate: Float = 240
  /// Spatial frequency in cycles across the bar, temporal in cycles per second, and relative size.
  private static let spatial: SIMD4<Float> = [3.3, 5.7, 9.1, 13.7]
  private static let speeds: SIMD4<Float> = [0.8, 1.25, 1.85, 2.6]
  private static let base: SIMD4<Float> = [0.55, 0.42, 0.3, 0.2]
  /// The shared carrier, cycles across the bar.
  private static let helix: Float = 2.2
  /// Outward roll, points per second.
  private static let velocity: Float = 430
  /// The scope's room in the bar: the same inset from both ends (just past
  /// Mute's edge at 50 pt), fading out over `windowFade` toward each button.
  static let windowInset: Float = 50
  static let windowFade: Float = 30
  /// Leading and trailing window insets; dictation widens the timer side so
  /// the digits and the scope never overlap.
  var windowInsets: SIMD2<Float> = [DotScopeSimulation.windowInset, DotScopeSimulation.windowInset]
  /// How far in from the window's edge the traces stay flat.
  private static let flatten: Float = 46
  /// Phosphor: the beam is sampled every other step (120 Hz) and decays in
  /// two stages, a bright head and a dimmer, slower tail.
  private static let beamEvery = 2
  private static let headDecay: Float = 0.15, tailDecay: Float = 0.6, tailBrightness: Float = 0.55
  /// How much a fast-moving beam dims, so it burns brightest where it lingers.
  private static let dwell: Float = 0.55
  /// Trace samples per column.
  private static let subsamples = 3
  private static let tau: Float = 2 * .pi

  private(set) var you = Voice()
  private(set) var agent = Voice()
  private var traces = [Trace(phases: [0.1, 1.7, 3.3, 4.6]), Trace(phases: [2.4, 0.6, 5.1, 1.9])]
  private(set) var live: Float = 0
  private(set) var carrier: Float = 0
  private(set) var time: Double = 0
  private var pending: Double = 0
  private var ys: [[Float]] = [[], []]
  private var brightness: [[Float]] = [[], []]
  private var previousYs: [[Float]] = [[], []]
  private var speeds: [[Float]] = [[], []]
  /// Per dot and voice: the beam now (with its spill onto neighbours), its core, and the two afterglow stages.
  private var instant: [Float] = [], core: [Float] = [], head: [Float] = [], tail: [Float] = []
  /// Per dot: your light, the agent's, and how fresh it is (1 on the beam, toward 0 in the afterglow).
  private var lit: [SIMD4<Float>] = []
  private var beamGrid: DotScopeGrid?
  private var primed = false
  private var steps = 0
  /// Queue beam samples for the GPU (`takeBeams`) instead of lighting the
  /// dots here.
  var beamsOnGPU = false
  private var queued = Beams()

  /// Beam samples since the last `takeBeams`, oldest first: each is
  /// `4 * samples` floats, your trace's rows, the agent's, then your
  /// brightness and the agent's.
  struct Beams: Equatable, Sendable {
    /// Start the phosphor over (a new grid, or a first frame).
    var reset = false
    var samples = 0
    var trace: [Float] = []
    /// Per beam sample: whether the phosphor decays first (not on a priming one).
    var decays: [Bool] = []
    var count: Int { decays.count }
    static let capacity = 32
  }
  /// The retired call bar's sweep, kept because the call's cues and haptics are
  /// still timed from it (`VoiceCallSounds`, `VoiceHapticDesign`). Nothing
  /// draws it.
  enum Scan {
    /// One pass of the connecting beam across the window, in seconds.
    static let sweepPass: Float = 0.55
    /// How long the connect bloom takes to unveil the full braid.
    static let bloomDuration: Float = 0.48
    /// Turnaround inset from each end of the bar, inside the visible scope window.
    static let edgeInset: Float = 62
    /// The call button's centre from the trailing end (End takes its place),
    /// where the connecting beam starts: the bar's 6 pt padding plus half a 44 pt button.
    static let launchInset: Float = 28
    /// How long the launching beam takes to reach full brightness.
    static let launchIgnition: Float = 0.24

    static func beamX(progress: Float, width: Float, leftInset: Float = edgeInset, rightInset: Float = edgeInset) -> Float {
      leftInset + max(0, width - leftInset - rightInset) * min(1, max(0, progress))
    }

    static func passPosition(_ p: Float) -> Float {
      let clamped = min(1, max(0, p))
      return 0.5 - 0.5 * cos(.pi * clamped)
    }

    static func connectingHead(along: Float) -> Float {
      2.5 + 1.0 * sin(.pi * min(1, max(0, along)))
    }

    /// How long the ending pulse takes to cross the bar.
    static let endingPass: Float = 0.48
    /// The ending pulse ignites this far in from the left end and comes to rest this far from the right.
    static let endingStart: Float = 44, endingStop: Float = 36

    /// The connecting beam `elapsed` seconds in: its place across the sweep
    /// span (`0…1`) plus its `overshoot` past End's turnaround, how far
    /// through its pass, and its brightness. The first pass launches out of
    /// the call button already moving, igniting as it leaves, and settles
    /// into Mute's turnaround; after that the beam sweeps harmonically, at
    /// rest on each turnaround when its ping plays, with a pulse flare
    /// through the middle of every pass.
    static func connectingBeam(
      elapsed: Float,
      leftInset: Float = edgeInset,
      rightInset: Float = edgeInset
    ) -> (progress: Float, along: Float, overshoot: Float, head: Float) {
      let _ = leftInset
      let t = max(0, elapsed)
      let pass = t / sweepPass
      let along = pass - floor(pass)
      let index = Int(floor(pass))
      let head = connectingHead(along: along)
      guard index > 0 else {
        // Half an ease-out, half the harmonic sweep: moving from the first
        // frame, it crosses the window's fade without popping out of the button.
        let left = 1 - 0.5 * (sin(.pi / 2 * along) + passPosition(along))
        let ignition = 0.35 + 0.65 * DotScopeSimulation.smoothstep(0, launchIgnition, t)
        return (left, along, (rightInset - launchInset) * left, head * ignition)
      }
      return (passPosition(index % 2 == 1 ? along : 1 - along), along, 0, head)
    }

    /// Inverse of `passPosition`: how far through a pass the beam has covered `distance` (`0…1`) of it.
    static func passTime(covering distance: Float) -> Float {
      acos(1 - 2 * min(1, max(0, distance))) / .pi
    }

    /// Seconds after connect until the bloom's two fronts, unfolding from the
    /// beam at `origin` (and `overshoot`), reach the scope window's edge at Mute and at End.
    static func bloomArrivals(origin: Float, overshoot: Float = 0, width: Float) -> (mute: Float, end: Float) {
      let x0 = beamX(progress: origin, width: width) + overshoot, span = width + 20
      let edge = DotScopeSimulation.windowInset
      return (
        bloomDuration * passTime(covering: (x0 - edge) / span),
        bloomDuration * passTime(covering: (width - edge - x0) / span)
      )
    }

    /// Seconds after hang-up until the ending pulse reaches the scope window's
    /// edge at End: across the braid when it was `drawn`, else from the beam at `origin` (and `overshoot`).
    static func endingArrival(drawn: Bool, origin: Float, overshoot: Float = 0, width: Float) -> Float {
      let target = width - DotScopeSimulation.windowInset
      let start = drawn ? endingStart : beamX(progress: origin, width: width) + overshoot
      let span = width - endingStop - start
      guard span > 0 else { return 0 }
      return endingPass * passTime(covering: (target - start) / span)
    }

    private static func bump(_ d: Float, _ width: Float) -> Float { exp(-(d / width) * (d / width)) }
  }

  /// Each voice's glow, 0…~1.
  var glow: SIMD2<Float> { [traces[0].glow, traces[1].glow] }
  /// The slow breath of the quiet state, 0…1.
  var breath: Float { 0.5 + 0.5 * sin(Float(time) * Self.tau / 5.5) }

  /// Advances by `duration` in whole 240 Hz steps, carrying the remainder to
  /// the next call. Bands are 16 log-spaced 0…1 values per voice; without them
  /// a speech-shaped stand-in is made from the level.
  mutating func advance(
    by duration: Double, you youLevel: Float, agent agentLevel: Float,
    youBands: [Float]? = nil, agentBands: [Float]? = nil, connected: Bool
  ) {
    pending += min(duration, 0.25)
    while pending >= Self.stepDuration - 1e-9 {
      step(you: youLevel, agent: agentLevel, youBands: youBands, agentBands: agentBands, connected: connected)
      pending -= Self.stepDuration
    }
  }

  /// A simulation that queues its beams for `dotScopeBeam`.
  static func lightingOnGPU() -> DotScopeSimulation {
    var simulation = DotScopeSimulation()
    simulation.beamsOnGPU = true
    return simulation
  }

  /// The quiet state frozen at the bottom of a breath, its flattest, for
  /// Reduce Motion.
  static func still(connected: Bool) -> DotScopeSimulation {
    var simulation = DotScopeSimulation()
    simulation.live = connected ? 1 : 0
    simulation.time = 5.5 * 3 / 4
    return simulation
  }

  private mutating func step(you youLevel: Float, agent agentLevel: Float, youBands: [Float]?, agentBands: [Float]?, connected: Bool) {
    let h = Float(Self.stepDuration)
    Self.fillBands(&you.rawBands, from: youBands, level: youLevel, time: Float(time))
    Self.fillBands(&agent.rawBands, from: agentBands, level: agentLevel, time: Float(time))
    Self.step(&you, raw: youLevel, h: h)
    Self.step(&agent, raw: agentLevel, h: h)
    live += ((connected ? 1 : 0) - live) * (1 - exp(-h / 0.55))
    tick(&traces[0], voice: you, h: h)
    tick(&traces[1], voice: agent, h: h)
    carrier = (carrier + h * Self.tau * (0.14 + 0.22 * max(you.energy, agent.energy))).truncatingRemainder(dividingBy: Self.tau)
    time += Self.stepDuration
    steps += 1
    if steps % Self.beamEvery == 0, let grid = beamGrid { beam(grid: grid, decays: true) }
  }

  private static func fillBands(_ out: inout [Float], from bands: [Float]?, level: Float, time t: Float) {
    if let bands, bands.count >= bandCount {
      for j in 0..<bandCount { out[j] = bands[j] }
      return
    }
    for j in 0..<bandCount {
      let fj = Float(j)
      out[j] = level * (0.55 + 0.45 * sin(fj * 0.9 + t * 7 + sin(t * 3.1 + fj)))
    }
  }

  private static func step(_ v: inout Voice, raw: Float, h: Float) {
    let previous = v.level
    v.level += (raw - v.level) * (1 - exp(-h / (raw > v.level ? 0.035 : 0.095)))   // quick attack, smooth release
    let rise = max(0, (v.level - previous) / h)
    v.reservoir += (1.75 * v.level * v.level - v.reservoir / 1.8) * h                // builds over phrases, coasts ~1.8 s
    v.energy = 1 - exp(-v.reservoir * 1.45)
    let w: Float = tau * 1.3, z: Float = 0.22                                          // underdamped kick struck by onsets
    v.kickVelocity += (-w * w * v.kick - 2 * z * w * v.kickVelocity + 15 * rise + 2.2 * v.level) * h
    v.kick += v.kickVelocity * h
    for j in 0..<bandCount {                                                           // 25 ms attack, 140 ms release
      let x = v.rawBands[j], y = v.bands[j]
      v.bands[j] = y + (x - y) * (1 - exp(-h / (x > y ? 0.025 : 0.14)))
    }
  }

  private func tick(_ f: inout Trace, voice v: Voice, h: Float) {
    f.envelope += (v.level - f.envelope) * (1 - exp(-h / (v.level > f.envelope ? 0.022 : 0.15)))   // fast attack, soft release
    let w: Float = Self.tau * 6.5, z: Float = 0.52                                                    // a struck spring: slight overshoot
    f.amplitudeVelocity += (-w * w * (f.amplitude - f.envelope) - 2 * z * w * f.amplitudeVelocity) * h
    f.amplitude += f.amplitudeVelocity * h
    // The glow breathes rather than flickers: syllables swell it with a slight
    // overshoot, the body coasts through short gaps, and the reservoir builds over phrases.
    f.glowFollower += (v.level - f.glowFollower) * (1 - exp(-h / (v.level > f.glowFollower ? 0.045 : 0.13)))
    let gw: Float = Self.tau * 3.6, gz: Float = 0.5
    f.glowSpringVelocity += (-gw * gw * (f.glowSpring - f.glowFollower) - 2 * gz * gw * f.glowSpringVelocity) * h
    f.glowSpring += f.glowSpringVelocity * h
    f.glowBody += (v.level - f.glowBody) * (1 - exp(-h / (v.level > f.glowBody ? 0.15 : 0.7)))
    let swell = 0.8 * max(0, f.glowSpring - 0.25) + 0.04 * max(-0.5, v.kick)
    f.glow = min(1.15, max(0, swell) + 0.42 * f.glowBody + 0.2 * v.energy) * live
    let go = 0.6 + 1.1 * min(1, f.envelope * 1.6)
    for c in 0..<4 { f.phases[c] = (f.phases[c] + h * Self.tau * Self.speeds[c] * go).truncatingRemainder(dividingBy: Self.tau) }
    // Spectrum shape: four groups of four bands, relative to their mean.
    var groups = SIMD4<Float>(repeating: 0)
    for c in 0..<4 { for j in 0..<4 { groups[c] += v.bands[c * 4 + j] / 4 } }
    let mean = groups.sum() / 4
    let o = f.head * 5, a = max(0, f.amplitude) * live
    f.history[o] = a
    for c in 0..<4 { f.history[o + 1 + c] = a * Self.base[c] * (0.35 + 0.65 * min(2, groups[c] / (mean + 0.06))) }
    f.head = (f.head + 1) % Self.historyLength
  }

  /// Lights the grid: per dot, how strongly your trace (x) and the agent's (y)
  /// light it, phosphor afterglow included, and how fresh that light is (z).
  mutating func render(grid: DotScopeGrid, into field: UnsafeMutableBufferPointer<SIMD4<Float>>) {
    precondition(field.count >= grid.count)
    if grid != beamGrid {
      beamGrid = grid
      primed = false
    }
    if !primed { beam(grid: grid, decays: false) }
    for n in 0..<grid.count { field[n] = lit[n] }
  }

  /// The beam samples since the last call, for `dotScopeBeam`; primes a
  /// first frame like `render`.
  mutating func takeBeams(grid: DotScopeGrid) -> Beams {
    if grid != beamGrid {
      beamGrid = grid
      primed = false
    }
    if !primed { beam(grid: grid, decays: false) }
    defer { queued = Beams(samples: queued.samples) }
    return queued
  }

  /// How much of each afterglow stage one decaying beam sample keeps.
  static var phosphorKeeps: (head: Float, tail: Float) {
    let hb = Float(beamEvery) * Float(stepDuration)
    return (exp(-hb / headDecay), exp(-hb / tailDecay))
  }

  static var phosphorTailBrightness: Float { tailBrightness }
  static var subsamplesPerColumn: Int { subsamples }

  /// The samples per trace on `grid`.
  static func beamSamples(_ grid: DotScopeGrid) -> Int { (grid.columns - 1) * subsamples + 1 }

  /// One beam sample: the traces now, rasterised, with the afterglow decayed
  /// and only the beam's core max-blended in, so trails stay thin. Without
  /// `decays` it only primes a first frame.
  private mutating func beam(grid: DotScopeGrid, decays: Bool) {
    let sub = Self.subsamples, samples = Self.beamSamples(grid)
    if !primed || ys[0].count != samples {
      for k in 0..<2 {
        ys[k] = [Float](repeating: 0, count: samples)
        brightness[k] = ys[k]; previousYs[k] = ys[k]; speeds[k] = ys[k]
      }
      if beamsOnGPU {
        queued = Beams(reset: true, samples: samples)
      } else {
        let zeros = [Float](repeating: 0, count: grid.count * 2)
        instant = zeros; core = zeros; head = zeros; tail = zeros
        lit = [SIMD4<Float>](repeating: .zero, count: grid.count)
      }
    }
    buildTraces(grid: grid, samples: samples)
    let hb = Float(Self.beamEvery) * Float(Self.stepDuration)
    for k in 0..<2 {
      for s in 0..<samples {
        if decays, primed { speeds[k][s] += (abs(ys[k][s] - previousYs[k][s]) / hb - speeds[k][s]) * (1 - exp(-hb / 0.05)) }
        previousYs[k][s] = ys[k][s]
      }
      for s in 0..<samples {
        let slope = (ys[k][min(samples - 1, s + 1)] - ys[k][max(0, s - 1)]) * Float(sub) / 2   // rows per column
        let lingering = 1 / ((1 + speeds[k][s] / 22) * (1 + 0.22 * slope * slope)).squareRoot()
        brightness[k][s] *= 1 - Self.dwell + Self.dwell * lingering
      }
    }
    if beamsOnGPU {
      queue(decays: decays)
      primed = true
      return
    }
    raster(grid: grid, samples: samples)
    let headKeep = decays ? exp(-hb / Self.headDecay) : 1, tailKeep = decays ? exp(-hb / Self.tailDecay) : 1
    for n in 0..<grid.count {
      var now: Float = 0, total: Float = 0
      var value = SIMD4<Float>.zero
      for k in 0..<2 {
        let m = n * 2 + k
        head[m] = max(head[m] * headKeep, core[m])
        tail[m] = max(tail[m] * tailKeep, core[m])
        let light = max(instant[m], head[m], Self.tailBrightness * tail[m])
        value[k] = light
        now += instant[m]
        total += light
      }
      value.z = min(1, now / max(total, 1e-4))
      lit[n] = value
    }
    primed = true
  }

  private mutating func queue(decays: Bool) {
    if queued.count == Beams.capacity {
      // Only a stalled renderer gets here: keep the newest.
      queued.trace.removeFirst(4 * queued.samples)
      queued.decays.removeFirst()
    }
    queued.trace += ys[0]
    queued.trace += ys[1]
    queued.trace += brightness[0]
    queued.trace += brightness[1]
    queued.decays.append(decays)
  }

  private mutating func raster(grid: DotScopeGrid, samples: Int) {
    let sub = Self.subsamples, columns = grid.columns, rows = grid.rows
    let dx = 1 / Float(sub)
    for k in 0..<2 {
      ys[k].withUnsafeBufferPointer { ys in
        brightness[k].withUnsafeBufferPointer { br in
          for i in 0..<columns {
            let s0 = max(0, (i - 3) * sub), s1 = min(samples - 1, (i + 3) * sub)
            for j in 0..<rows {
              var best: Float = 1e9, nearest = i * sub
              let py0 = Float(j)
              for s in s0..<s1 {
                let ay = ys[s], dy = ys[s + 1] - ay
                let px = Float(i) - Float(s) * dx, py = py0 - ay
                let t = min(1, max(0, (px * dx + py * dy) / (dx * dx + dy * dy)))
                let ex = px - t * dx, ey = py - t * dy, d2 = ex * ex + ey * ey
                if d2 < best { best = d2; nearest = s }
              }
              let m = (j * columns + i) * 2 + k
              let onBeam = exp(-best / 0.25)
              instant[m] = min(1.2, onBeam + 0.5 * exp(-best.squareRoot() / 0.8)) * br[nearest]
              core[m] = onBeam * br[nearest]
            }
          }
        }
      }
    }
  }

  private mutating func buildTraces(grid: DotScopeGrid, samples: Int) {
    let width = grid.width
    let mid = Float(grid.rows - 1) / 2, half = mid - 0.55
    let rest = (0.55 + 0.35 * breath) * (0.4 + 0.6 * live)
    let leftInset = windowInsets.x, rightInset = windowInsets.y
    let leftCalm = leftInset + Self.flatten, rightCalm = rightInset + Self.flatten
    let reachNear: Float = 100, reachFar = width - 16, brightNear: Float = 110, brightFar = width - 6
    for k in 0..<2 {
      let f = traces[k], sign: Float = k == 0 ? 1 : -1
      let delayInset = Self.windowInset
      for s in 0..<samples {
        let x = grid.columnX(Float(s) / Float(Self.subsamples))
        let own = k == 0 ? x : width - x                                  // distance from this voice's end
        let xn = own / width
        let ends = min(
          Self.smoothstep(leftInset, leftCalm, x),
          Self.smoothstep(rightInset, rightCalm, width - x)
        )                                                                 // flat where the window fades
        let reach = 1 - 0.8 * Self.smoothstep(reachNear, reachFar, own)     // strongest at home, thin far away
        let delay = max(0, own - delayInset) / Self.velocity
        let a = Self.past(f, delay: delay, component: 0)
        var spread: Float = 0
        for c in 0..<4 { spread += Self.past(f, delay: delay, component: 1 + c) * sin(Self.tau * Self.spatial[c] * xn - f.phases[c]) }
        let helix = (rest + half * 0.55 * a * reach) * sin(Self.tau * Self.helix * (x / width) - carrier)
        let y = half * tanh((helix + half * 0.7 * spread * reach) / half) * ends
        ys[k][s] = mid - sign * y
        brightness[k][s] = (0.3 + 0.7 * min(1, a * 1.8)) * (0.3 + 0.7 * (1 - Self.smoothstep(brightNear, brightFar, own))) * (0.45 + 0.55 * ends)
      }
    }
  }

  /// The history read `delay` seconds ago.
  private static func past(_ f: Trace, delay: Float, component c: Int) -> Float {
    let d = min(Float(historyLength - 2), delay * rate), i = Int(d), k = d - Float(i)
    let a = ((f.head - 1 - i) % historyLength + historyLength) % historyLength
    let b = (a - 1 + historyLength) % historyLength
    return f.history[a * 5 + c] * (1 - k) + f.history[b * 5 + c] * k
  }

  fileprivate static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = min(1, max(0, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)
  }
}
