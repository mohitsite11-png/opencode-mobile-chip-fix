import Foundation

// The shell glyph's engine, ported from `prototypes/shell-glyph/rate.js`
// (round 3, Kit's pick: R1 Glide). Keep it in step with the prototype; the
// tuning lives in one place, `ShellGlyphTuning.glide`.
//
// A `>` prompt on the orb's 7-wide LED disc. The `>` is a body on a 7-cell torus:
// output chunks are impulses that fill a push reservoir, which drains into
// its speed over a fraction of a second; friction (linear drag plus a little
// quadratic, which caps the top speed) slows it. It laps only while the flow
// (a leaky count of chunks per second) is above `enter`, and keeps lapping
// until it falls below `exit`. Below that it rests on the prompt and each
// chunk nudges it on a spring. Coming out of a lap it coasts on friction,
// then brakes forward into the next home position, never backwards. It sits
// centred in the disc, like the subagent orb beside it, with no cursor (Kit,
// Oct 19: "get rid of that flashing bit … so they're both circles").

/// R1 Glide's constants, named as the prototype names them. impulse: speed one
/// chunk adds (cells/s); tau: friction's time constant (s); mu: its dry term
/// when coasting (cells/s²); quad: quadratic drag; push: how long a chunk's
/// push takes to land (s); flowTau: the flow meter's memory (s); enter/exit:
/// flow (chunks/s) that starts and stops lapping; cruise: least lapping speed
/// (cells/s); nudge: a resting chunk's kick.
nonisolated struct ShellGlyphTuning: Equatable, Sendable {
  var impulse, tau, mu, quad, push, flowTau, enter, exit, cruise, nudge: Double

  static let glide = ShellGlyphTuning(
    impulse: 0.75, tau: 0.9, mu: 3, quad: 0.012, push: 0.14, flowTau: 0.9, enter: 3.2, exit: 1.6, cruise: 2.4, nudge: 2.4
  )
}

nonisolated final class ShellPromptGlyph {
  /// Output: the capture grew in the last 3 s. Idle: it didn't.
  enum State: Sendable { case idle, output }
  enum Phase: Sendable { case rest, lap, coast }

  /// One lap is the grid's width: the field is a torus left to right.
  static let lap = 7.0
  /// Centred on the disc's middle cell (3, 3): its two arms' mass at x = 3.
  private static let chevron = Stroke([SIMD2(2, 1), SIMD2(4, 3), SIMD2(2, 5)])

  private static let fade = GyroSpring.smooth(0.45)
  private static let still = GyroSpring.smooth(0.35)
  private static let nudgeSpring = GyroSpring(response: 0.38, damping: 0.72)

  let tuning: ShellGlyphTuning
  let reduceMotion: Bool
  private(set) var state: State
  private(set) var phase = Phase.rest
  /// The chevron's offset in cells (a whole number of laps when it is home), and its speed.
  private(set) var x = 0.0
  private(set) var v = 0.0
  /// Cells travelled in all, for measuring laps.
  private(set) var travelled = 0.0
  /// The flow meter: a leaky, saturating count of chunks per second.
  private(set) var flow = 0.0
  private var reservoir = 0.0
  private var lapAge = 0.0
  private var home: Double?
  private var nudge = GyroValue(0, config: ShellPromptGlyph.nudgeSpring, precision: 0.001)
  private var body = GyroValue(0, config: ShellPromptGlyph.fade, precision: 0.002)
  private var glow = GyroValue(0, config: ShellPromptGlyph.fade, precision: 0.002)
  private var chev = GyroValue(0, config: ShellPromptGlyph.fade, precision: 0.002)
  /// Each dot's phosphor.
  private var light: [Double] = []
  /// The last `fill` left every dot's phosphor where it was heading.
  private var phosphorSettled = false

  init(_ state: State, reduceMotion: Bool = false, tuning: ShellGlyphTuning = .glide) {
    self.state = state
    self.reduceMotion = reduceMotion
    self.tuning = tuning
    set(state, immediate: true)
  }

  var isLapping: Bool { phase != .rest }
  /// Nothing moves or cools: home on the prompt, every spring and dot settled,
  /// and the flow meter drained, so stepping on draws the same field. Only a
  /// chunk of output moves it again.
  var isResting: Bool {
    phase == .rest && flow < 0.01 && phosphorSettled
      && nudge.settled && body.settled && glow.settled && chev.settled
  }
  /// The chevron's offset as drawn, nudge included.
  var offset: Double { x + nudge.value }

  func set(_ state: State, immediate: Bool = false) {
    self.state = state
    let now = immediate || reduceMotion
    let cfg = reduceMotion ? Self.still : Self.fade
    // The orb's resting grid, at the orb's level, so the two discs match.
    body.to(state == .idle ? 0.68 : 0.85, cfg, immediate: now)
    chev.to(state == .idle ? 0.82 : 1, cfg, immediate: now)
    glow.to(state == .idle ? 0.16 : 0.3, cfg, immediate: now)
  }

  /// A chunk of output, `w` its weight (about 1). Reduce Motion holds still.
  func event(_ w: Double = 1) {
    guard !reduceMotion else { return }
    let C = tuning
    // The flow meter is a gate, not a speed: it saturates, so it falls below `exit` soon after a burst ends.
    flow = min(C.enter * 1.6, flow + w / C.flowTau)
    if phase == .rest {
      if flow >= C.enter { startLap(w) } else { nudge.velocity += C.nudge * w }
    } else {
      reservoir += C.impulse * w
      if phase == .coast { home = nil }
    }
  }

  /// Distance to stop from speed v under dv/dt = −v/τ − μ.
  static func stopDistance(_ v: Double, _ tau: Double, _ mu: Double) -> Double {
    tau * v - mu * tau * tau * log(1 + v / (mu * tau))
  }

  /// The dry friction μ that stops a chevron at speed v in exactly d (d < τv).
  static func friction(_ v: Double, _ tau: Double, _ d: Double) -> Double {
    var lo = 1e-3, hi = 1e3
    for _ in 0..<40 {
      let m = (lo * hi).squareRoot()
      if stopDistance(v, tau, m) > d { lo = m } else { hi = m }
    }
    return (lo * hi).squareRoot()
  }

  /// Where a coast ends: the home ahead whose friction is closest to the
  /// tuning's own, or nil when none is in reach yet (a slow chevron cruises
  /// on until one is).
  private func plan() -> Double? {
    let C = tuning, first = Self.lap * ((x + 0.05) / Self.lap).rounded(.up)
    var best: Double?, score = Double.infinity
    for k in 0..<5 {
      let H = first + Double(k) * Self.lap, d = H - x
      // Too little friction leaves a long exponential tail: only homes it can stop on with at least 0.6 μ.
      if d >= Self.stopDistance(v, C.tau, C.mu * 0.6) { break }
      let mu = Self.friction(v, C.tau, d)
      if mu > C.mu * 12 { continue }
      let sc = abs(log(mu / C.mu))
      if sc < score { score = sc; best = H }
    }
    return best
  }

  private func startLap(_ w: Double) {
    // Continue from wherever the nudge has the chevron, so nothing jumps.
    x += nudge.value
    v = max(0, nudge.velocity)
    nudge.set(0)
    reservoir += tuning.impulse * w
    phase = .lap
    lapAge = 0
  }

  /// The chevron arrives home: it seats with a small overshoot.
  private func land() {
    let vIn = v
    // Home is a whole number of laps, which draws as zero: rebase there.
    x = 0
    v = 0
    reservoir = 0
    phase = .rest
    home = nil
    nudge.velocity += Gyro.clamp(vIn * 0.6 + 0.9, 0.9, 2.2)
  }

  func step(_ dt: Double) {
    let C = tuning
    flow *= exp(-dt / C.flowTau)

    if phase != .rest {
      lapAge += dt
      let start = x
      // The push reservoir drains into speed; friction takes it away.
      let v0 = v, dR = reservoir * (1 - exp(-dt / C.push))
      reservoir -= dR
      v += dR
      // Lapping, friction only takes the speed above the cruise floor; coasting, all of it.
      let base = phase == .lap ? min(v, C.cruise) : 0
      v = base + (v - base) * exp(-dt / C.tau)
      if phase == .lap {
        v -= C.quad * v * v * dt
        if v < C.cruise { v += (C.cruise - v) * (1 - exp(-dt / 0.35)) }
        if flow < C.exit && lapAge > 0.8 { phase = .coast; home = nil }
      } else if flow >= C.enter {
        phase = .lap
      }
      if phase == .coast {
        // Friction with a dry term, so it stops in a finite distance; re-solved every frame so it stops on a home.
        if home == nil { home = plan() }
        if let H = home {
          let d = H - x
          let mu = d > 1e-3 && v > 1e-3 ? min(Self.friction(v, C.tau, d), C.mu * 12) : C.mu
          v = max(0, v - mu * dt)
          x = min(H, x + v * dt)
          travelled += x - start
          if H - x < 0.006 || v < 0.03 { land() }
        } else {
          // No home in friction's reach yet: it carries on at no less than the cruise speed until one is.
          v = max(v, v0)
          x += v * dt
          travelled += x - start
        }
      } else {
        x += v * dt
        travelled += x - start
      }
    }

    if state == .output && !reduceMotion { glow.to(0.3 + 0.2 * Gyro.clamp(v / 20, 0, 1)) }

    nudge.step(dt)
    body.step(dt)
    glow.step(dt)
    chev.step(dt)
  }

  /// The LED field for `cells`, through each dot's phosphor.
  func fill(_ cells: [GyroCell], dt: Double = 1.0 / 60) -> GyroField {
    let off = offset
    let vel = phase == .rest ? nudge.velocity : v
    let speed = abs(vel)
    let comet = reduceMotion ? 0 : Gyro.clamp((speed - 1) / 7, 0, 1)
    let wM = 0.3 + 0.08 * Gyro.clamp(speed / 6, 0, 1)
    let mk = chev.value
    let bodyLight = body.value
    // Ink lifts any afterglow to its floor, so the faster it goes the shorter the afterglow: a short tail, not a smear.
    let decay = 0.12 / (1 + speed / 4)
    let first = light.count != cells.count
    if first { light = Array(repeating: 0, count: cells.count) }
    var dots: [GyroField.Dot] = []
    dots.reserveCapacity(cells.count)
    var unsettled = 0.0
    for (i, cell) in cells.enumerated() {
      let x = Double(cell.column), y = Double(cell.row)
      var lit = 0.0, fresh = 0.0
      if mk > 0.003 {
        let g = Self.chevron.wrappedLight(x, y, wM, off) * mk
        lit = combine(lit, g)
        fresh = max(fresh, g * 0.6)
        if comet > 0.01 {
          for j in 1...2 {
            let behind = off - min(1.2, vel * 0.03) * Double(j)
            lit = combine(lit, Self.chevron.wrappedLight(x, y, wM, behind) * mk * comet * pow(0.4, Double(j)))
          }
        }
      }
      // The orb's resting grid under the chevron.
      let P = (0.14 + 0.4 * pow(cell.shade, 1.2)) * bodyLight + 0.95 * lit
      if first || reduceMotion { light[i] = P }
      let v = light[i]
      let nv = v + (P - v) * (1 - exp(-dt / (P > v ? 0.03 : decay)))
      light[i] = nv
      unsettled = max(unsettled, abs(P - nv))
      dots.append(GyroField.Dot(light: nv, fresh: fresh * 0.4, accent: 0, size: cell.size))
    }
    phosphorSettled = unsettled < 0.001
    return GyroField(dots: dots, glow: glow.value, weights: [:])
  }

  private func combine(_ a: Double, _ b: Double) -> Double { 1 - (1 - a) * (1 - min(1, b)) }

  /// A polyline of three points, lit as a gaussian of the distance to it.
  private struct Stroke {
    var points: [SIMD2<Double>]
    var lengths: (Double, Double)

    init(_ points: [SIMD2<Double>]) {
      self.points = points
      lengths = (
        ((points[1] - points[0]) * (points[1] - points[0])).sum().squareRoot(),
        ((points[2] - points[1]) * (points[2] - points[1])).sum().squareRoot()
      )
    }

    func light(_ x: Double, _ y: Double, _ w: Double) -> Double {
      var best = 0.0
      for s in 0..<2 {
        let A = points[s], B = points[s + 1], l = s == 0 ? lengths.0 : lengths.1
        var t = 0.0
        if l > 1e-4 { t = Gyro.clamp(((x - A.x) * (B.x - A.x) + (y - A.y) * (B.y - A.y)) / (l * l), 0, 1) }
        let px = A.x + (B.x - A.x) * t, py = A.y + (B.y - A.y) * t
        best = max(best, Gyro.gauss(((x - px) * (x - px) + (y - py) * (y - py)).squareRoot(), w))
      }
      return best
    }

    /// Shifted right by `offset` on the torus: what leaves the right edge enters on the left.
    func wrappedLight(_ x: Double, _ y: Double, _ w: Double, _ offset: Double) -> Double {
      if abs(offset) < 1e-4 { return light(x, y, w) }
      let lap = ShellPromptGlyph.lap
      let o = (offset.truncatingRemainder(dividingBy: lap) + lap).truncatingRemainder(dividingBy: lap)
      return max(light(x - o, y, w), light(x - o + lap, y, w))
    }
  }
}

/// Output as chunks: Poisson arrivals at a rate, each with a weight, as the
/// prototype's output simulator feeds its glyphs.
nonisolated struct ShellOutputFeed: Sendable {
  private var seed: UInt32

  init(seed: UInt32 = 7) { self.seed = seed }

  /// Chunks per second for a byte rate: a trickle of log lines (100 B/s) is
  /// about one, steady output (800 B/s) about four, which laps every 1.5 s,
  /// and a burst (30 KB/s) about forty, which whips it round.
  static func chunkRate(bytesPerSecond: Double) -> Double {
    bytesPerSecond < 1 ? 0 : min(48, pow(bytesPerSecond / 100, 0.68))
  }

  /// The chunks that arrive in `dt` at `rate` per second, as weights.
  mutating func chunks(rate: Double, dt: Double) -> [Double] {
    guard rate > 0, dt > 0 else { return [] }
    var k = 0
    let L = exp(-rate * dt)
    var p = random()
    while p > L && k < 12 { k += 1; p *= random() }
    // A trickle comes in small chunks.
    let (lo, hi) = rate < 3 ? (0.5, 1.0) : (0.6, 1.4)
    return (0..<k).map { _ in lo + (hi - lo) * random() }
  }

  /// mulberry32, as the prototype's `rng`.
  private mutating func random() -> Double {
    seed = seed &+ 0x6D2B79F5
    var t = (seed ^ (seed >> 15)) &* (1 | seed)
    t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
    return Double(t ^ (t >> 14)) / 4_294_967_296
  }
}
