import Foundation

// The activity glyph's engine, ported from `prototypes/activity-glyph/gyro.js`
// (round 3, Kit's set in `kit-set.json`). Keep it in step with the prototype:
// the per-state designs live in one table, `ActivityGyro.designs`, written
// as close to the JavaScript as Swift allows so tweaks copy straight over.
//
// A glyph is up to four strokes on an LED dot sphere. A stroke is the set of
// dots where dot(p, n) ≈ s: a great circle (s = 0), a smaller circle, or, seen
// edge-on, a straight line. Windows along it make dashes; a pitch term tilts
// it into a spiral stripe. Every design is a pose of these same numbers, so a
// change of state morphs the dots rather than cross-fading them.
//
// Angles never double back. Each is unwrapped: it either spins (its speed a
// spring) or holds a pose. Holding a new pose while moving picks the next
// equivalent angle ahead, far enough that a critically damped spring
// decelerates into it without overshooting.

/// What a glyph shows. The labels are the prototype's.
nonisolated enum AgentActivity: String, CaseIterable, Sendable {
  case idle, startup, thinking, longWork, tool, streaming, waiting, handoff, done, failed

  var label: String {
    switch self {
    case .idle: "Idle"
    case .startup: "Starting Up"
    case .thinking: "Thinking"
    case .longWork: "Long Work"
    case .tool: "Tool Burst"
    case .streaming: "Streaming Output"
    case .waiting: "Waiting for Input"
    case .handoff: "Handing Off"
    case .done: "Done"
    case .failed: "Failed"
    }
  }

  /// Done and Failed settle and hold; everything else keeps moving.
  var isFinal: Bool { self == .done || self == .failed }
}

nonisolated enum ActivityAccent: Int, CaseIterable, Sendable { case orange, red, green, blue }

// MARK: Springs (prototypes/ios-kit/spring.js)

nonisolated struct GyroSpring: Equatable, Sendable {
  var response: Double
  var damping: Double

  static func smooth(_ duration: Double) -> GyroSpring { GyroSpring(response: duration, damping: 1) }

  /// Advances a damped oscillator by `t` from displacement `x0` and velocity `v0`.
  func solve(_ x0: Double, _ v0: Double, _ t: Double) -> (x: Double, v: Double) {
    let w = 2 * .pi / max(1e-4, response)
    let z = damping
    if z < 1 {
      let wd = w * (1 - z * z).squareRoot()
      let e = exp(-z * w * t), c = cos(wd * t), s = sin(wd * t)
      let b = (v0 + z * w * x0) / wd
      return (e * (x0 * c + b * s), e * ((-z * w) * (x0 * c + b * s) + (-x0 * wd * s + b * wd * c)))
    }
    if z == 1 {
      let e = exp(-w * t), b = v0 + w * x0
      return (e * (x0 + b * t), e * (b - w * (x0 + b * t)))
    }
    let r = (z * z - 1).squareRoot()
    let r1 = -w * (z - r), r2 = -w * (z + r)
    let c1 = (v0 - r2 * x0) / (r1 - r2), c2 = x0 - c1
    let e1 = exp(r1 * t), e2 = exp(r2 * t)
    return (c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2)
  }
}

nonisolated struct GyroValue: Sendable {
  var value: Double
  var target: Double
  var velocity: Double = 0
  var config: GyroSpring
  var precision: Double

  init(_ value: Double = 0, config: GyroSpring = Gyro.MOVE, precision: Double = 0.005) {
    self.value = value
    target = value
    self.config = config
    self.precision = precision
  }

  mutating func to(_ target: Double, _ config: GyroSpring? = nil, immediate: Bool = false) {
    if let config { self.config = config }
    self.target = target
    if immediate { value = target; velocity = 0 }
  }

  mutating func set(_ value: Double) { self.value = value; target = value; velocity = 0 }

  var settled: Bool { abs(value - target) < precision && abs(velocity) < precision * 10 }

  /// False once settled.
  @discardableResult
  mutating func step(_ dt: Double) -> Bool {
    if settled { value = target; velocity = 0; return false }
    let (x, v) = config.solve(value - target, velocity, dt)
    value = target + x
    velocity = v
    return true
  }
}

// MARK: Constants and helpers

nonisolated enum Gyro {
  static let TAU = Double.pi * 2
  static let HALF = Double.pi / 2
  static let MOVE = GyroSpring.smooth(0.6)
  static let SLOW = GyroSpring.smooth(1.2)
  static let FAST = GyroSpring.smooth(0.3)
  static let FADE = GyroSpring.smooth(0.45)
  static let RM = GyroSpring.smooth(0.35)
  static let W_MOVE = TAU / 0.6
  static let W_MIN = TAU / 1.6, W_MAX = TAU / 0.22
  /// Below this angular speed (rad/s) a pose change may take the nearest equivalent, either way.
  static let MOVING = 0.6

  static func clamp(_ x: Double, _ a: Double, _ b: Double) -> Double { x < a ? a : x > b ? b : x }
  static func sstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = clamp((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)
  }
  static func wrap(_ a: Double) -> Double { a - TAU * ((a + .pi) / TAU).rounded(.down) }
  static func gauss(_ x: Double, _ s: Double) -> Double { exp(-(x * x) / (2 * s * s)) }
  static func sign(_ x: Double) -> Double { x > 0 ? 1 : x < 0 ? -1 : 0 }

  // Latitude as an angle: S(φ) falls from 1.1 to −1.1 over each turn, so a
  // stroke rolling past one pole comes back from the other.
  static func S(_ phi: Double) -> Double { 1.1 - 2.2 * (phi / TAU - (phi / TAU).rounded(.down)) }
  static func Sinv(_ s: Double) -> Double { TAU * (1.1 - s) / 2.2 }
  /// Strokes fade out towards the wrap at |s| = 1.1 over their own width and pitch.
  static func visS(_ s: Double, _ w: Double, _ pitch: Double) -> Double {
    let fw = min(0.6, 0.06 + 2.2 * w + 0.5 * pitch)
    return sstep(1.1, 1.1 - fw, abs(s))
  }
  static func ringS(_ rho: Double) -> Double { (1 - rho * rho).squareRoot() }
  /// The equivalent of x (mod period) nearest the angle's current value.
  static func near(_ ang: GyroAngle, _ x: Double, _ period: Double = TAU) -> Double {
    x + period * ((ang.value - x) / period).rounded()
  }

  /// n, u, v for angles (θ, e, a, r): n = Rz(r)·Rx(a)·(cos e cos θ, sin e, cos e sin θ); u, v span its circle.
  static func frame(_ th: Double, _ e: Double, _ a: Double, _ r: Double) -> (n: SIMD3<Double>, u: SIMD3<Double>, v: SIMD3<Double>) {
    let ce = cos(e), se = sin(e), ct = cos(th), st = sin(th)
    let ca = cos(a), sa = sin(a), cr = cos(r), sr = sin(r)
    func rot(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
      let y1 = y * ca - z * sa, z1 = y * sa + z * ca
      return SIMD3(x * cr - y1 * sr, x * sr + y1 * cr, z1)
    }
    return (rot(ce * ct, se, ce * st), rot(-st, 0, ct), rot(-se * ct, ce, -se * st))
  }
}

// MARK: Unwrapped angle with momentum

nonisolated final class GyroAngle {
  enum Mode { case hold, spin }
  var value: Double
  var vel = 0.0
  var mode = Mode.hold
  var anchor: Double
  var cfg = Gyro.MOVE
  var speed = GyroValue(0, config: Gyro.MOVE, precision: 1e-3)
  var last: (angle: Double, period: Double)

  init(_ value: Double = 0) {
    self.value = value
    anchor = value
    last = (value, Gyro.TAU)
  }

  func set(_ v: Double) {
    value = v; anchor = v; vel = 0; mode = .hold; speed.set(0); last = (v, Gyro.TAU)
  }

  func copy(_ o: GyroAngle) {
    value = o.value; vel = o.vel; mode = o.mode; anchor = o.anchor; cfg = o.cfg; speed = o.speed; last = o.last
  }

  /// Spin at w rad/s. A spin never reverses a visible motion: against the current direction it takes w's magnitude, not its sign.
  func spin(_ w: Double, _ cfg: GyroSpring = Gyro.MOVE, immediate: Bool = false) {
    var w = w
    if abs(vel) > Gyro.MOVING, w != 0, Gyro.sign(w) != Gyro.sign(vel) { w = -w }
    if mode != .spin { speed.set(vel); mode = .spin }
    speed.to(w, cfg)
    if immediate { speed.set(w); vel = w }
  }

  /// Come to rest on `angle` or any angle `period` away from it: moving, the
  /// first equivalent ahead by at least the spring's natural stopping
  /// distance, approached by a critically damped spring that never overshoots.
  func hold(_ angle: Double, _ period: Double = Gyro.TAU, immediate: Bool = false, cfg: GyroSpring? = nil, decel: Bool = true) {
    if mode == .spin { vel = speed.value }
    mode = .hold
    last = (angle, period)
    let v = vel
    if immediate {
      anchor = angle + period * ((value - angle) / period).rounded()
      value = anchor; vel = 0
      return
    }
    if abs(v) < Gyro.MOVING {
      anchor = angle + period * ((value - angle) / period).rounded()
      self.cfg = cfg ?? Gyro.MOVE
      return
    }
    let dir = Gyro.sign(v), lead = abs(v) / Gyro.W_MOVE
    let k = dir > 0 ? ((value + lead - angle) / period).rounded(.up) : ((value - lead - angle) / period).rounded(.down)
    anchor = angle + k * period
    let d = abs(anchor - value)
    var w = cfg.map { Gyro.TAU / $0.response } ?? Gyro.W_MOVE
    if decel { w = Gyro.clamp(1.5 * abs(v) / d, Gyro.W_MIN, Gyro.W_MAX) }
    w = max(w, 1.05 * abs(v) / d)
    self.cfg = GyroSpring(response: Gyro.TAU / w, damping: 1)
  }

  /// Start spinning from `value` already moving at `vel`.
  func launch(_ value: Double, _ vel: Double) { self.value = value; self.vel = vel; mode = .spin; speed.set(vel) }

  /// Track a moving target as a spring.
  func follow(_ target: Double, _ cfg: GyroSpring = Gyro.MOVE) {
    if mode == .spin { vel = speed.value }
    mode = .hold; anchor = target; self.cfg = cfg
  }

  /// Push forward by about `d` radians: in a spin, extra travel; holding, on to the next equivalent pose.
  func kick(_ d: Double, cfg: GyroSpring? = nil) {
    if mode == .spin {
      let w = Gyro.TAU / speed.config.response
      speed.velocity += d * w * w
      return
    }
    vel = Gyro.sign(d) * max(abs(vel), Gyro.MOVING + 0.1)
    hold(last.angle, last.period, cfg: cfg, decel: cfg == nil)
  }

  var moving: Bool {
    if mode == .spin { return abs(speed.value) > 1e-3 || !speed.settled }
    return abs(value - anchor) > 1e-4 || abs(vel) > 1e-3
  }

  func step(_ dt: Double) {
    if mode == .spin {
      let v0 = speed.value
      speed.step(dt)
      value += 0.5 * (v0 + speed.value) * dt
      vel = speed.value
      return
    }
    let (x, v) = cfg.solve(value - anchor, vel, dt)
    value = anchor + x; vel = v
    if abs(x) < 1e-4, abs(v) < 1e-3 { value = anchor; vel = 0 }
  }
}

// MARK: Strokes

nonisolated enum GyroAngleKey: Int, CaseIterable { case theta, e, a, r, phi, psi, psiD, psiG, psiN, rho }
nonisolated enum GyroSpringKey: Int, CaseIterable { case w, k, pitch, arc, floor, tail, dash, glint, notch, clip, cone }

nonisolated final class GyroStroke {
  static let neutral: [GyroSpringKey: Double] = [.w: 0.2, .pitch: 0, .arc: 3.6, .floor: 0, .tail: 0, .dash: 0, .glint: 0, .notch: 0, .clip: 2, .cone: 0]

  var angles = GyroAngleKey.allCases.map { _ in GyroAngle() }
  var springs = GyroSpringKey.allCases.map { GyroValue(GyroStroke.neutral[$0] ?? 0, config: Gyro.MOVE, precision: 0.002) }
  var m = 11.0
  var pitch0 = 0.0

  init() {
    self[.a].set(0.45)
    self[.phi].set(Gyro.Sinv(0))
  }

  subscript(_ key: GyroAngleKey) -> GyroAngle { angles[key.rawValue] }
  subscript(_ key: GyroSpringKey) -> GyroValue {
    get { springs[key.rawValue] }
    set { springs[key.rawValue] = newValue }
  }

  func copyPose(_ o: GyroStroke) {
    for key in GyroAngleKey.allCases { self[key].copy(o[key]) }
    for key in GyroSpringKey.allCases where key != .k {
      self[key].value = o[key].value; self[key].velocity = o[key].velocity; self[key].target = o[key].target
    }
    m = o.m; pitch0 = o.pitch0
  }

  var s: Double { Gyro.S(self[.phi].value) }
  var visible: Bool { self[.k].value > 0.02 }
}

/// A target for one of a stroke's angles.
nonisolated enum GyroPose {
  case hold(Double, period: Double = Gyro.TAU, cfg: GyroSpring? = nil)
  /// Spins at the speed; under Reduce Motion it holds `still`.
  case spin(Double, still: Double? = nil, cfg: GyroSpring? = nil)
}

/// One stroke's retarget, like the prototype's spec objects.
nonisolated struct GyroSpec {
  var angles: [GyroAngleKey: GyroPose] = [:]
  /// Latitude: a number holds it there; a pose rolls it.
  var s: GyroPose?
  var springs: [GyroSpringKey: Double] = [:]
  var k: Double?
  var m: Double?
  var pitch0: Double?
  var cfg: GyroSpring?

  static let FACE = GyroSpec(angles: [.theta: .hold(Gyro.HALF), .e: .hold(0), .a: .hold(0), .r: .hold(0)])
  static let LEVEL = GyroSpec(angles: [.theta: .hold(Gyro.HALF), .e: .hold(Gyro.HALF), .a: .hold(0), .r: .hold(0)])
  static func MERIDIAN(_ w: Double = Gyro.TAU / 1.8) -> GyroSpec {
    GyroSpec(angles: [.theta: .spin(w), .e: .hold(0), .a: .hold(0.45), .r: .hold(0)], s: .hold(Gyro.Sinv(0)))
  }

  /// `{ ...self, ...other }`.
  func with(
    angles: [GyroAngleKey: GyroPose] = [:], s: GyroPose? = nil, latitude: Double? = nil,
    springs: [GyroSpringKey: Double] = [:], k: Double? = nil, m: Double? = nil, pitch0: Double? = nil, cfg: GyroSpring? = nil
  ) -> GyroSpec {
    var spec = self
    spec.angles.merge(angles) { $1 }
    if let latitude { spec.s = .hold(Gyro.Sinv(latitude)) }
    if let s { spec.s = s }
    spec.springs.merge(springs) { $1 }
    spec.k = k ?? spec.k
    spec.m = m ?? spec.m
    spec.pitch0 = pitch0 ?? spec.pitch0
    spec.cfg = cfg ?? spec.cfg
    return spec
  }
}

// MARK: Designs

/// One state's design: how it enters, what it does every frame, and how it
/// answers tool calls and output.
nonisolated struct GyroDesign: Sendable {
  var id: String
  var enter: @Sendable (ActivityGyro) -> Void
  var tick: (@Sendable (ActivityGyro, Double) -> Void)? = nil
  var onTool: (@Sendable (ActivityGyro) -> Void)? = nil
  var onOutput: (@Sendable (ActivityGyro) -> Void)? = nil
  /// Where a tick settles under Reduce Motion.
  var stillAge: Double? = nil
  /// Per-dot phosphor while in this state (`GyroPhosphor`); none means dots follow the field at once.
  var afterglow: GyroAfterglow? = nil
  /// Dots drawn over the strokes while in this state.
  var pattern: GyroPattern? = nil
  /// A flash on arrival that cools into the settled pose.
  var flash: GyroFlash? = nil
}

nonisolated extension ActivityGyro {
  /// Kit's set (`prototypes/activity-glyph/kit-set.json`), one design per state.
  static let designs: [AgentActivity: GyroDesign] = {
    typealias G = Gyro
    let TAU = G.TAU, HALF = G.HALF
    return [
      // Shimmer (round 5, F): no band, a sparse slow glitter across a dimmed orb; Done cools into it slowly.
      .idle: GyroDesign(id: "shimmer", enter: { g in
        g.stroke(0, GyroSpec(angles: [.theta: .spin(0, still: 0.55)], k: 0)); g.off(1, 2, 3); g.global([.body: 0.68, .glow: 0.14, .ring: 0])
      }, afterglow: GyroAfterglow(attack: 0.15, decay: 0.5), pattern: .shimmer),
      // Condense (round 4, H): dots sparkle in at random and gather onto Thinking's band, which
      // turns underneath at Thinking's speed and brightens, so Thinking takes over in motion.
      .startup: GyroDesign(id: "condense", enter: { g in
        g.stroke(0, .MERIDIAN().with(k: 0.02)); g.off(1, 2, 3); g.global([.body: 0.8, .glow: 0.5, .ring: 0])
      }, tick: { g, age in
        g.strokes[0][.k].to(0.95 * G.sstep(0.2, 1.1, age), GyroSpring.smooth(0.25))
      }, stillAge: 1.4, afterglow: GyroAfterglow(attack: 0.05, decay: 0.35), pattern: .condense),
      // Comet: the band trails phosphor afterglow behind its motion.
      .thinking: GyroDesign(id: "comet", enter: { g in
        g.stroke(0, .MERIDIAN().with(k: 0.95)); g.off(1, 2, 3); g.global([.body: 1, .glow: 0.5, .ring: 0.1, .comet: 1])
      }),
      // Spiral churn: a three-stripe spiral turns on a tilted axis, its pitch slowly breathing.
      .longWork: GyroDesign(id: "helix", enter: { g in
        for i in 0..<3 {
          g.stroke(i, GyroSpec(angles: [.theta: .hold(HALF), .e: .hold(HALF), .a: .hold(0.4), .r: .hold(0.2)], springs: [.w: 0.13, .pitch: 0.5], k: 0.8))
        }
        g.stroke(0, GyroSpec(s: .spin(TAU / 3, still: G.Sinv(0.2))))
        g.off(3); g.global([.body: 0.9, .glow: 0.55, .ring: 0])
      }, tick: { g, age in
        ActivityGyro.train(g, 3, TAU / 3)
        for i in 0..<3 { g.strokes[i][.pitch].to(0.5 + 0.25 * sin(age * 0.7), G.SLOW) }
      }, stillAge: 2),
      // Spin kick: each call kicks the turning band faster and flashes the orb.
      .tool: GyroDesign(id: "kick", enter: { g in
        g.stroke(0, .MERIDIAN().with(k: 0.95)); g.off(1, 2, 3); g.global([.body: 1, .glow: 0.55, .ring: 0.2])
      }, onTool: { g in
        g.strokes[0][.theta].kick(TAU * 0.45); g.impulse(.flash, 0.08)
      }),
      // Spiral: tilted stripes rise out of the lower pole and into the upper, faster as output pours in.
      .streaming: GyroDesign(id: "spiral", enter: { g in
        for i in 0..<3 { g.stroke(i, GyroSpec.LEVEL.with(springs: [.w: 0.12, .pitch: 0.55], k: 0.85)) }
        g.stroke(0, GyroSpec(s: .spin(TAU / 2.2, still: G.Sinv(0.3))))
        g.off(3); g.global([.body: 0.85, .glow: 0.45, .ring: 0])
      }, tick: { g, _ in ActivityGyro.train(g, 3, TAU / 3) }, onOutput: { g in g.strokes[0][.phi].kick(0.35) }),
      // Rim chase: the band turns face-on and breaks into three bright clusters that chase slowly round the rim.
      .waiting: GyroDesign(id: "chase", enter: { g in
        // A turning band's front arc moves left for θ increasing; the clusters peel off at the top
        // going the same way (anticlockwise), at the band's speed, then ease down to the chase.
        let b = g.strokes[0], w = b[.theta].mode == .spin ? b[.theta].speed.value : b[.theta].vel
        let dir = abs(w) > G.MOVING ? G.sign(w) : -1
        if !g.immediate, !g.reduceMotion, b.visible, b[.dash].value < 0.05, abs(w) > G.MOVING {
          b[.psiD].launch(-HALF, dir * min(abs(w), TAU / 0.8))
        }
        g.stroke(0, GyroSpec.FACE.with(
          angles: [.psiD: .spin(dir * TAU / 4.5, still: -HALF, cfg: G.SLOW)], latitude: G.ringS(0.8),
          springs: [.w: 0.24, .dash: 0.8], k: 1, m: 3
        ))
        g.off(1, 2, 3); g.global([.body: 0.9, .glow: 0.45, .ring: 0])
        if !g.immediate, !g.reduceMotion { ActivityGyro.chaseGate(g) }
      }, tick: { g, _ in if !g.reduceMotion { ActivityGyro.chaseGate(g) } }),
      // Slide right: upright bands slide off to the right, one after another.
      .handoff: GyroDesign(id: "slide", enter: { g in
        let upright: [GyroAngleKey: GyroPose] = [.theta: .hold(.pi), .e: .hold(0), .a: .hold(0), .r: .hold(0.16)]
        g.stroke(0, GyroSpec(angles: upright, s: .spin(TAU / 1.15, still: G.Sinv(0.2)), springs: [.w: 0.17], k: 0.9))
        g.stroke(1, GyroSpec(angles: upright, springs: [.w: 0.17], k: 0.9))
        g.off(2, 3); g.global([.body: 0.9, .glow: 0.45, .ring: 0])
      }, tick: { g, _ in ActivityGyro.train(g, 2, .pi) }),
      // Ring: the band sweeps on, face-on, into a green ring; a flash sweeps round it (round 4, K).
      .done: GyroDesign(id: "ring", enter: { g in
        g.stroke(0, GyroSpec.FACE.with(latitude: 0.5, springs: [.w: 0.2], k: 1)); g.off(1, 2, 3)
        g.global([.body: 0.75, .glow: 0.6, .ring: 0])
      }, flash: GyroFlash(amount: 0.8, decay: 0.9, spread: .sweep, bloom: 0.1)),
      // ×: the band levels, splits and rolls into a red ×; a soft ember flash fades slowly (round 4, P).
      .failed: GyroDesign(id: "cross", enter: { g in
        g.stroke(0, GyroSpec.LEVEL.with(angles: [.r: .hold(.pi / 4, period: .pi)], latitude: 0, springs: [.w: 0.11], k: 0.95))
        g.stroke(1, GyroSpec.LEVEL.with(angles: [.r: .hold(-.pi / 4, period: .pi)], latitude: 0, springs: [.w: 0.11], k: 0.95))
        g.off(2, 3); g.global([.body: 0.8, .glow: 0.45, .ring: 0])
      }, flash: GyroFlash(amount: 0.6, decay: 1.2, spread: .all, bloom: 0.06)),
    ]
  }()

  static let stateAccent: [AgentActivity: ActivityAccent] = [.waiting: .orange, .failed: .red, .done: .green, .handoff: .blue]

  /// Rim chase entering from a band: the band lies down onto the rim, then
  /// draws in to its ring and breaks into clusters. Nothing sweeps through the centre.
  fileprivate static func chaseGate(_ g: ActivityGyro) {
    let b = g.strokes[0]
    // Only ever grows, so a band that must turn the long way round doesn't push the ring out and back.
    let now = Gyro.sstep(0.55, 0.97, cos(Gyro.wrap(b[.theta].value - Gyro.HALF)) * cos(b[.a].value) * cos(b[.e].value))
    let facing = g.age == 0 ? now : max(g.chaseFacing ?? 0, now)
    g.chaseFacing = facing
    // Entering while the stripes roll: commit once to the ring's latitude ahead of them and decelerate
    // into it. Otherwise follow the band down onto the rim and in to its ring.
    if g.age == 0 || g.chaseRolls == nil { g.chaseRolls = abs(b[.phi].vel) > Gyro.MOVING }
    if g.chaseRolls == true {
      if b[.phi].mode != .hold || g.age == 0 { b[.phi].hold(Gyro.Sinv(Gyro.ringS(0.8)), Gyro.TAU) }
    } else {
      if g.age == 0 { g.chaseS0 = Gyro.clamp(b.s, -1, 1) }
      let s0 = g.chaseS0 ?? 0
      b[.phi].follow(Gyro.near(b[.phi], Gyro.Sinv(s0 + (Gyro.ringS(0.8) - s0) * facing)), Gyro.FAST)
    }
    b[.dash].to(0.8 * Gyro.sstep(0.4, 1, facing), Gyro.FAST)
  }

  /// Strokes 1…n−1 follow stroke 0's latitude, each `offset` further on. Trains only run forward.
  fileprivate static func train(_ g: ActivityGyro, _ n: Int, _ offset: Double, _ cfg: GyroSpring = Gyro.FAST) {
    let lead = g.strokes[0][.phi].value, w = Gyro.TAU / cfg.response
    for i in 1..<n {
      let b = g.strokes[i][.phi]
      let target = Gyro.near(b, lead + Double(i) * offset)
      b.follow(max(target, b.value + max(0, b.vel) / w), cfg)
    }
  }
}

// MARK: The glyph

nonisolated final class ActivityGyro {
  enum Global: Int, CaseIterable { case body, flash, glow, ring, comet, orange, red, green, blue }

  private(set) var op: AgentActivity
  private(set) var design: GyroDesign
  let strokes = (0..<4).map { _ in GyroStroke() }
  var globals = Global.allCases.map { _ in GyroValue(0, config: Gyro.FADE, precision: 0.002) }
  let reduceMotion: Bool
  var immediate = false
  private var snap = false
  var age = 0.0
  private var t: Double
  /// Nothing will change until the next `set` or `event`.
  private(set) var isStatic = false
  // Rim chase's entry state.
  var chaseFacing: Double?
  var chaseRolls: Bool?
  var chaseS0: Double?
  /// Afterglow and flash heat over the field, advanced by `render`.
  let phosphor = GyroPhosphor()

  init(_ op: AgentActivity = .idle, reduceMotion: Bool = false, seed: Double = 0) {
    self.op = op
    design = Self.designs[op]!
    self.reduceMotion = reduceMotion
    t = seed
    for (i, b) in strokes.enumerated() { b[.theta].set(seed + Double(i) * 1.1) }
    globals[Global.flash.rawValue].config = .smooth(0.32)
    set(op, immediate: true)
  }

  subscript(_ key: Global) -> GyroValue {
    get { globals[key.rawValue] }
    set { globals[key.rawValue] = newValue }
  }

  func set(_ op: AgentActivity, immediate: Bool = false) {
    self.op = op
    design = Self.designs[op]!
    age = 0
    self.immediate = immediate
    for accent in ActivityAccent.allCases {
      global([Global(accentOf: accent): Self.stateAccent[op] == accent ? 1 : 0])
    }
    // Afterglow decays rather than switching off: it shrinks with the band's speed as it goes.
    global([.comet: 0], Gyro.SLOW)
    for b in strokes {
      for (key, value) in GyroStroke.neutral { b[key].to(value, reduceMotion ? Gyro.RM : Gyro.MOVE, immediate: immediate) }
    }
    design.enter(self)
    phosphor.enter(design, reduceMotion: reduceMotion, immediate: immediate)
    if reduceMotion || immediate { design.tick?(self, reduceMotion ? design.stillAge ?? 0.5 : 0) }
    if immediate {
      for b in strokes {
        for angle in b.angles where angle.mode == .hold { angle.value = angle.anchor; angle.vel = 0 }
        for i in b.springs.indices { b.springs[i].set(b.springs[i].target) }
      }
    }
    self.immediate = false
    isStatic = false
  }

  /// Retargets one stroke. A hidden stroke about to show starts as a copy of
  /// stroke 0, so new strokes split off the band rather than fading in.
  func stroke(_ i: Int, _ spec: GyroSpec) {
    let b = strokes[i]
    if !b.visible, (spec.k ?? 0) > 0, !immediate {
      let lead = strokes[0]
      if i > 0, lead.visible { b.copyPose(lead); b[.k].set(0) } else { snap = true }
    }
    let cfg = reduceMotion ? Gyro.RM : spec.cfg ?? Gyro.MOVE
    let now = immediate || snap
    if let m = spec.m { b.m = m }
    if let pitch0 = spec.pitch0 { b.pitch0 = pitch0 }
    for (key, pose) in spec.angles.sorted(by: { $0.key.rawValue < $1.key.rawValue }) { angle(b[key], pose, cfg, now, i) }
    if let s = spec.s {
      // A number holds the latitude with the stroke's spring; a pose rolls it.
      if case let .hold(value, _, holdCfg) = s, holdCfg == nil {
        b[.phi].hold(value, Gyro.TAU, immediate: now, cfg: cfg)
      } else {
        angle(b[.phi], s, cfg, now, i)
      }
    }
    for (key, value) in spec.springs { b[key].to(value, cfg, immediate: now) }
    if let k = spec.k { b[.k].to(k, reduceMotion ? Gyro.RM : Gyro.FADE, immediate: immediate) }
    snap = false
  }

  private func angle(_ ang: GyroAngle, _ pose: GyroPose, _ cfg: GyroSpring, _ now: Bool, _ i: Int) {
    switch pose {
    case let .spin(w, still, spinCfg):
      if reduceMotion { ang.hold(still ?? 0.55 + Double(i) * 0.9, Gyro.TAU, immediate: now, cfg: Gyro.RM) }
      else { ang.spin(w, spinCfg ?? cfg, immediate: now) }
    case let .hold(value, period, holdCfg):
      ang.hold(value, period, immediate: now, cfg: holdCfg ?? (reduceMotion ? Gyro.RM : nil))
    }
  }

  /// Fades strokes out while drawing them toward stroke 0, so they merge rather than vanish in place.
  func off(_ indices: Int...) {
    let lead = strokes[0]
    for i in indices {
      let b = strokes[i]
      b[.k].to(0, reduceMotion ? Gyro.RM : Gyro.FADE, immediate: immediate)
      if !b.visible || immediate { continue }
      for key in [GyroAngleKey.e, .a, .r] { b[key].hold(lead[key].anchor, Gyro.TAU) }
      if lead[.theta].mode == .spin { b[.theta].spin(lead[.theta].speed.target) } else { b[.theta].hold(lead[.theta].anchor, Gyro.TAU) }
      // Stripes carry on the way they were going and settle onto the lead's latitude.
      if lead[.phi].mode == .hold { b[.phi].hold(lead[.phi].anchor, Gyro.TAU) }
    }
  }

  func global(_ values: [Global: Double], _ cfg: GyroSpring? = nil) {
    for (key, value) in values { self[key].to(value, reduceMotion ? Gyro.RM : cfg ?? Gyro.FADE, immediate: immediate) }
  }

  /// Adds roughly `peak` to a global spring and lets it decay.
  func impulse(_ key: Global, _ peak: Double) {
    guard !reduceMotion, !immediate else { return }
    let w = Gyro.TAU / self[key].config.response
    self[key].velocity += peak * M_E * w
  }

  enum Event { case tool, output }

  func event(_ kind: Event) {
    if reduceMotion { return }
    isStatic = false
    switch kind {
    case .tool: design.onTool?(self)
    case .output: design.onOutput?(self)
    }
  }

  /// Advances by dt. False once nothing will change until the next `set` or `event`.
  @discardableResult
  func step(_ dt: Double) -> Bool {
    if isStatic { return false }
    t += dt
    age += dt
    if !reduceMotion { design.tick?(self, age) }
    var moving = !reduceMotion && design.tick != nil
    for b in strokes {
      for angle in b.angles {
        angle.step(dt)
        if b[.k].value > 0.003 || b[.k].target > 0 { moving = angle.moving || moving }
      }
      for i in b.springs.indices { moving = b.springs[i].step(dt) || moving }
    }
    for i in globals.indices { moving = globals[i].step(dt) || moving }
    isStatic = !moving
    return true
  }
}

nonisolated extension ActivityGyro.Global {
  init(accentOf accent: ActivityAccent) {
    switch accent {
    case .orange: self = .orange
    case .red: self = .red
    case .green: self = .green
    case .blue: self = .blue
    }
  }
}

// MARK: The LED field

/// One dot of the orb: its place in the grid, the sphere normal under it, a
/// top-left key light, and a size that shrinks towards the limb.
nonisolated struct GyroCell: Sendable {
  var column: Int, row: Int
  var nx: Double, ny: Double, nz: Double
  var shade: Double
  var size: Double

  /// The orb's cells for an n × n grid (n odd), masked to a disc.
  static func orb(_ n: Int) -> [GyroCell] {
    let half = Double(n - 1) / 2, R = Double(n) / 2 + 0.1
    let L = SIMD3<Double>(-0.42, -0.52, 0.74), ln = (L * L).sum().squareRoot()
    var cells: [GyroCell] = []
    for row in 0..<n {
      for column in 0..<n {
        let x = Double(column) - half, y = Double(row) - half
        if (x * x + y * y).squareRoot() > Double(n) / 2 { continue }
        let nx = x / R, ny = y / R, nz = max(0, 1 - nx * nx - ny * ny).squareRoot()
        let shade = max(0, (nx * L.x + ny * L.y + nz * L.z) / ln)
        cells.append(GyroCell(column: column, row: row, nx: nx, ny: ny, nz: nz, shade: shade, size: 0.7 + 0.3 * nz))
      }
    }
    return cells
  }

  static let seven = orb(7)
}

/// What one frame draws: per dot its light, freshness, accent and size, and
/// the orb's glow and accent colour weights.
nonisolated struct GyroField: Sendable {
  struct Dot: Sendable { var light: Double, fresh: Double, accent: Double, size: Double }
  var dots: [Dot]
  var glow: Double
  var weights: [ActivityAccent: Double]
  /// How hot the orb's hottest dot is (0…1): the renderer warms its neutral colour toward the flash's.
  var heat = 0.0
}

nonisolated extension ActivityGyro {
  func fill(_ cells: [GyroCell]) -> GyroField {
    struct Live {
      var b: GyroStroke, k: Double, s: Double, w: Double, n: SIMD3<Double>, u: SIMD3<Double>, v: SIMD3<Double>
      var taps: [SIMD3<Double>], pitch: Double, arc: Double, floor: Double, tail: Double, dir: Double
      var dash: Double, glint: Double, notch: Double, clip: Double, psi: Double, psiD: Double, psiG: Double, psiN: Double
    }
    let comet = max(0, self[.comet].value)
    var live: [Live] = []
    for b in strokes {
      let k = b[.k].value * Gyro.visS(b.s, b[.w].value, b[.pitch].value)
      if k < 0.003 { continue }
      let cone = b[.cone].value
      let a = b[.a].value + cone * sin(b[.rho].value), r = b[.r].value + cone * cos(b[.rho].value)
      let (n, u, v) = Gyro.frame(b[.theta].value, b[.e].value, a, r)
      var taps: [SIMD3<Double>] = []
      if comet > 0.01 {
        for j in 1...3 {
          let lag = Double(j) * 0.05
          taps.append(Gyro.frame(b[.theta].value - b[.theta].vel * lag, b[.e].value - b[.e].vel * lag, a - b[.a].vel * lag, r - b[.r].vel * lag).n)
        }
      }
      live.append(Live(
        b: b, k: k, s: b.s, w: b[.w].value, n: n, u: u, v: v, taps: taps,
        pitch: b[.pitch].value, arc: b[.arc].value, floor: b[.floor].value, tail: b[.tail].value,
        dir: Gyro.sign(b[.psi].vel) == 0 ? -1 : Gyro.sign(b[.psi].vel),
        dash: b[.dash].value, glint: b[.glint].value, notch: b[.notch].value, clip: b[.clip].value,
        psi: b[.psi].value, psiD: b[.psiD].value, psiG: b[.psiG].value, psiN: b[.psiN].value
      ))
    }
    let ring = self[.ring].value, flash = max(0, self[.flash].value), body = self[.body].value
    let ringN = ring > 1e-3 ? Gyro.frame(0, Gyro.HALF, strokes[0][.a].value, 0).n : .zero
    let accent = Gyro.clamp(ActivityAccent.allCases.reduce(0) { $0 + max(0, self[Global(accentOf: $1)].value) }, 0, 1)
    var dots: [GyroField.Dot] = []
    dots.reserveCapacity(cells.count)
    for cell in cells {
      let p = SIMD3(cell.nx, cell.ny, cell.nz)
      var lit = 0.0, fresh = 0.0
      for L in live {
        let dn = (p * L.n).sum()
        let needLam = L.pitch > 1e-3 || L.arc < 3.4 || L.dash > 1e-3 || L.glint > 1e-3 || L.notch > 1e-3
        let pu = (p * L.u).sum(), pv = (p * L.v).sum()
        let lam = needLam ? atan2(pv, pu) : 0
        // Angle along the stroke is undefined on its axis; windows fade out there instead of flipping.
        let on = needLam ? Gyro.sstep(0.04, 0.3, (pu * pu + pv * pv).squareRoot()) : 1
        let d = dn - L.s + (L.pitch > 1e-3 ? 0.5 * on * L.pitch * cos(lam - L.b.pitch0) : 0)
        var g = Gyro.gauss(d, L.w) * L.k * (0.65 + 0.35 * cell.nz)
        if L.arc < 3.4 {
          let ds = Gyro.wrap(lam - L.psi)
          var win = Gyro.sstep(L.arc + 0.12, L.arc - 0.12, abs(ds))
          if L.tail > 1e-3, ds * L.dir < 0 { win = max(win, L.tail * exp(-max(0, abs(ds) - L.arc) / 0.55)) }
          g *= 1 - on * (1 - max(L.floor, win))
        }
        // A few dashes are clusters a couple of dots long; many are single dots.
        if L.dash > 1e-3 {
          g *= 1 - on * L.dash * (1 - pow(0.5 + 0.5 * cos(L.b.m * (lam - L.psiD)), L.b.m <= 4 ? 1.5 : 4))
        }
        if L.glint > 1e-3 { g *= 1 - on * L.glint * (1 - Gyro.gauss(Gyro.wrap(lam - L.psiG), 0.42)) }
        if L.notch > 1e-3 { g *= 1 - on * L.notch * Gyro.gauss(Gyro.wrap(lam - L.psiN), 0.5) }
        if L.clip < 1.5 { g *= Gyro.sstep(0.12, -0.12, cell.nx - L.clip) }
        for (j, tap) in L.taps.enumerated() {
          let dt = (p * tap).sum() - L.s
          g = max(g, Gyro.gauss(dt, L.w) * L.k * comet * pow(0.5, Double(j + 1)) * 0.9)
        }
        lit = 1 - (1 - lit) * (1 - min(1, g))
        fresh = max(fresh, g)
      }
      var extra = 0.0
      if ring > 1e-3 { let d = (p * ringN).sum(); extra += ring * exp(-d * d / 0.045) }
      let P = (0.14 + 0.4 * pow(cell.shade, 1.2)) * body + 0.95 * lit + extra + flash * (0.25 + 0.45 * cell.shade)
      dots.append(GyroField.Dot(light: P, fresh: fresh * 0.8, accent: accent * Gyro.sstep(0.3, 0.65, P), size: cell.size))
    }
    var weights: [ActivityAccent: Double] = [:]
    for accent in ActivityAccent.allCases { weights[accent] = max(0, self[Global(accentOf: accent)].value) }
    return GyroField(dots: dots, glow: self[.glow].value + 0.6 * flash, weights: weights)
  }
}

// MARK: Afterglow and flash (round 4, `prototypes/activity-glyph/round4.html`)

/// A phosphor's time constants (seconds): light rises toward the field over
/// `attack` and falls behind it over `decay`; after the state, the afterglow
/// itself eases off over `release`, so its trail outlives the hand-off.
nonisolated struct GyroAfterglow: Equatable, Sendable {
  var attack: Double
  var decay: Double
  var release = 0.35
}

/// A flash on arrival: each dot is driven hot for `window`, starting `start`
/// after the state begins plus its place in the spread, rises over `attack`,
/// then cools over `decay`. `amount` scales how far it overshoots the settled
/// pose; `bloom` how much larger a hot dot draws.
nonisolated struct GyroFlash: Equatable, Sendable {
  enum Spread: Sendable { case all, ripple, sweep }
  var amount: Double
  var decay: Double
  var spread: Spread
  var bloom: Double

  static let start = 0.2, window = 0.1, attack = 0.03

  /// When the flash reaches this dot, after `start`: at once, outward from the centre, or clockwise from the top.
  func delay(_ cell: GyroCell) -> Double {
    switch spread {
    case .all:
      return 0
    case .ripple:
      return min(1, (cell.nx * cell.nx + cell.ny * cell.ny).squareRoot()) * 0.24
    case .sweep:
      let a = atan2(cell.ny, cell.nx) + Gyro.HALF
      return (a - Gyro.TAU * (a / Gyro.TAU).rounded(.down)) / Gyro.TAU * 0.36
    }
  }

  /// The last dot's flash has been driven.
  var driven: Double { Self.start + Self.window + (spread == .sweep ? 0.36 : spread == .ripple ? 0.24 : 0) }
}

/// Dots drawn over the strokes, from each cell, how much of the strokes'
/// shape covers it (0…1), and the pattern's own clock. A state names one;
/// each fades in over 60 ms and out over 200 ms on its own clock, so one
/// state's pattern turns into the next's.
nonisolated enum GyroPattern: Hashable, Sendable {
  /// Starting Up (round 4, H): dots sparkle in at random, then only on the band's shape, as it condenses.
  case condense
  /// Idle (round 5, F): every dot drifts on its own slow sine and only the crests show, so a few glint at once.
  case shimmer

  static let fadeIn = 0.06, fadeOut = 0.2

  func light(_ cell: GyroCell, shape: Double, t: Double) -> Double {
    switch self {
    case .condense:
      let phase = t * 3 + Self.hash(cell)
      let sparkle = Gyro.gauss(phase - phase.rounded(.down) - 0.5, 0.06)
      return sparkle * (1 - Gyro.sstep(0.1, 1.0, t) * (1 - shape))
    case .shimmer:
      return Self.shimmer(cell, t) * Gyro.sstep(0, 0.6, t)
    }
  }

  /// The still pose under Reduce Motion.
  func still(_ cell: GyroCell) -> Double {
    switch self {
    case .condense: Self.hash(cell) > 0.72 ? 0.8 : 0
    case .shimmer: Self.shimmer(cell, 2.4)
    }
  }

  /// 0.22 · s¹⁰ of a sine at 0.14–0.24 Hz with its own phase per dot.
  static func shimmer(_ cell: GyroCell, _ t: Double) -> Double {
    let i = cell.row * 7 + cell.column
    let f = 0.14 + 0.1 * hash(i + 17), s = 0.5 + 0.5 * sin(Gyro.TAU * (t * f + hash(i)))
    return 0.22 * pow(s, 10)
  }

  /// A fixed pseudo-random number per cell (the prototypes' `hash(row × 7 + column)`).
  static func hash(_ cell: GyroCell) -> Double { hash(cell.row * 7 + cell.column) }
  static func hash(_ i: Int) -> Double {
    let x = sin(Double(i) * 12.9898 + 4.1) * 43758.5453
    return x - x.rounded(.down)
  }
}

/// Per-dot afterglow and flash heat over the engine's field. Light follows
/// the field through a phosphor while a state has an afterglow (each state
/// its own attack and decay; one without eases back to none, so a trail
/// outlives the hand-off). Colour fades with the light: each dot's accent
/// mix comes from its afterglowed light, and the accent weights fall over
/// the same decay, so Done's ring cooling into Idle stays green as it dims
/// rather than flashing grey. A flash is energy in each dot that rises fast
/// and cools over its decay, overshooting the light, warming the colour
/// toward the hot one and blooming the dot. Under Reduce Motion there is
/// neither, and patterns hold their still poses.
nonisolated final class GyroPhosphor {
  private(set) var light: [Double] = []
  private(set) var heat: [Double] = []
  /// The accent weights as drawn.
  private(set) var weights: [ActivityAccent: Double] = [:]
  private(set) var attack = 0.0
  private(set) var decay = 0.0
  private var release = 0.35
  /// Each pattern showing: how much (fading in and out with its state) and its own clock.
  private(set) var patterns: [GyroPattern: (amount: Double, age: Double)] = [:]
  /// The flash that heat cools by; kept after its state so heat decays on.
  private var flash: GyroFlash?
  private var flashPending = false
  private var design: GyroDesign?
  private var reduceMotion = false
  /// Since the state began.
  private(set) var age = 0.0
  /// Nothing will change until the next state.
  private(set) var isSettled = true

  func amount(of pattern: GyroPattern) -> Double { patterns[pattern]?.amount ?? 0 }

  func enter(_ design: GyroDesign, reduceMotion: Bool, immediate: Bool) {
    self.design = design
    self.reduceMotion = reduceMotion
    age = 0
    isSettled = false
    if let afterglow = design.afterglow { attack = afterglow.attack; decay = afterglow.decay; release = afterglow.release }
    if let next = design.pattern {
      let amount = immediate || reduceMotion ? 1 : patterns[next]?.amount ?? 0
      patterns[next] = (amount, amount < 1e-3 ? 0 : patterns[next]?.age ?? 0)
    }
    if let next = design.flash { flash = next }
    // First sight is the settled state, never an entrance.
    flashPending = design.flash != nil && !immediate && !reduceMotion
    if immediate { light = []; heat = []; weights = [:]; patterns = patterns.filter { $0.key == design.pattern } }
  }

  /// The field as drawn after `dt` more seconds.
  func apply(_ field: inout GyroField, cells: [GyroCell], dt: Double) {
    guard let design else { return }
    age += dt
    let rm = reduceMotion
    if design.afterglow == nil {
      let k = 1 - exp(-dt / release)
      attack -= attack * k; decay -= decay * k
      if decay < 0.005 { attack = 0; decay = 0 }
    }
    for (pattern, state) in patterns {
      let on = pattern == design.pattern, target = on ? 1.0 : 0.0
      let amount = rm ? target : state.amount + (target - state.amount) * (1 - exp(-dt / (on ? GyroPattern.fadeIn : GyroPattern.fadeOut)))
      patterns[pattern] = !on && amount < 0.002 ? nil : (amount, state.age + dt)
    }
    if light.count != field.dots.count { light = field.dots.map(\.light); heat = Array(repeating: 0, count: field.dots.count) }

    // The accent weights fall over the afterglow's decay, never faster than the light.
    var lag = 0.0, hottest = 0.0
    let fall = rm || decay < 1e-3 ? 1 : 1 - exp(-dt / decay)
    for accent in ActivityAccent.allCases {
      let target = field.weights[accent] ?? 0, held = weights[accent] ?? target
      let next = target >= held ? target : held + (target - held) * fall
      weights[accent] = next
      lag = max(lag, next - target)
    }
    field.weights = weights
    let tint = Gyro.clamp(weights.values.reduce(0) { $0 + max(0, $1) }, 0, 1)

    var maxFresh = 1e-3
    for dot in field.dots { maxFresh = max(maxFresh, dot.fresh) }
    let flashing = flashPending && !rm ? design.flash : nil
    let inFlashState = design.flash != nil
    for (i, cell) in cells.enumerated() where i < field.dots.count {
      var dot = field.dots[i]
      let shape = dot.fresh / maxFresh
      var P = dot.light, fresh = dot.fresh
      for (pattern, state) in patterns where state.amount > 1e-3 {
        let p = state.amount * (rm ? pattern.still(cell) : pattern.light(cell, shape: shape, t: state.age))
        P = min(1.2, P + 0.95 * p); fresh = max(fresh, 0.8 * p)
      }
      let v = light[i], tau = rm ? 0 : P > v ? attack : decay
      let next = tau < 1e-3 ? P : v + (P - v) * (1 - exp(-dt / tau))
      light[i] = next
      lag = max(lag, abs(next - P))

      var drive = 0.0
      if let flashing {
        let x = age - GyroFlash.start - flashing.delay(cell)
        if x >= 0, x < GyroFlash.window { drive = 0.15 + 0.85 * shape }
      }
      let h = heat[i], ht = drive > h ? GyroFlash.attack : flash?.decay ?? 1
      let hot = rm ? 0 : h + (drive - h) * (1 - exp(-dt / ht))
      heat[i] = hot < 1e-4 && drive == 0 ? 0 : hot
      let a = (flash?.amount ?? 0) * heat[i]
      hottest = max(hottest, a)
      dot.light = next + 0.7 * a
      // Settled, a flash state's dots keep a quieter core, so the colour reads full rather than pale.
      dot.fresh = inFlashState ? max(fresh * (0.3 + 0.7 * a), a) : max(fresh, a)
      // The accent mix follows the afterglowed light, so colour cools with it.
      dot.accent = tint * Gyro.sstep(0.3, 0.65, next) * (1 - a)
      dot.size *= 1 + (flash?.bloom ?? 0) * heat[i]
      field.dots[i] = dot
    }
    if let flashing, age >= flashing.driven { flashPending = false }
    field.heat = hottest
    field.glow += 0.9 * hottest
    isSettled = rm || (!flashPending && hottest < 0.005 && lag < 0.002 && patterns.isEmpty)
  }
}

nonisolated extension ActivityGyro {
  /// The field as drawn: the engine's, through the afterglow and flash, `dt` after the last frame.
  func render(_ cells: [GyroCell], dt: Double) -> GyroField {
    var field = fill(cells)
    phosphor.apply(&field, cells: cells, dt: dt)
    return field
  }

  /// Nothing moves or cools until the next state or event.
  var isResting: Bool { isStatic && phosphor.isSettled }
}
