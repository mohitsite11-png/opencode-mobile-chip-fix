import CoreGraphics
import Observation
import SwiftUI

// One Shape (D-138 option 2, OC-577): the orb's own glass and dot field grow
// into a card above the composer, then into a sheet the height of the
// screen, on one vertical drag. One progress value runs 0 (orb), 1 (card)
// and 2 (full); the finger holds the shape's top edge, so every stage is
// scrubbable, and a release carries the finger's speed into the spring.
// Hanging up from any stage flies the shape into the drawer's Call
// button with the drawer open (fading), or shrinks it where it rests. Ported from the round 2 prototype
// (`artifacts/2026-10-24-orb-transitions-r2/app.js`, option B).

nonisolated enum FloatingCallStageTunables {
  static let cardWidth = Tunable<CGFloat>("call.stage.cardWidth", "Card width", default: 416, in: 300...440, step: 2)
  static let cardHeight = Tunable<CGFloat>("call.stage.cardHeight", "Card height", default: 440, in: 300...620, step: 2)
  static let fullTop = Tunable<CGFloat>("call.stage.fullTop", "Full sheet top", default: 70, in: 44...160, step: 1)
  static let margin = Tunable<CGFloat>("call.stage.margin", "Card side margin", default: 12, in: 0...32, step: 1)
  /// The card takes over the screen's foot, the composer and its pills
  /// hidden under it, instead of standing above them (Kit, Nov 1).
  static let covers = Tunable<Bool>("call.stage.covers", "Card covers the composer", default: true)
  static let coverHeight = Tunable<CGFloat>("call.stage.coverHeight", "Covering card height", default: 560, in: 300...720, step: 2)
  static let coverInset = Tunable<CGFloat>("call.stage.coverInset", "Covering card bottom margin", default: 12, in: 0...40, step: 1)
  static let cardRadius = Tunable<CGFloat>("call.stage.cardRadius", "Card corner radius", default: 36, in: 12...56, step: 1)
  static let fullRadius = Tunable<CGFloat>("call.stage.fullRadius", "Sheet corner radius", default: 38, in: 12...56, step: 1)
  static let cardBloomY = Tunable<CGFloat>("call.stage.cardBloomY", "Card bloom centre", default: 166, in: 100...260, step: 1)
  static let cardBloomRadius = Tunable<CGFloat>("call.stage.cardBloomRadius", "Card bloom radius", default: 96, in: 40...160, step: 1)
  static let fullBloomY = Tunable<CGFloat>("call.stage.fullBloomY", "Sheet bloom centre", default: 150, in: 80...260, step: 1)
  static let fullBloomRadius = Tunable<CGFloat>("call.stage.fullBloomRadius", "Sheet bloom radius", default: 76, in: 30...160, step: 1)
  static let cardFill = Tunable<CGFloat>("call.stage.cardFill", "Card backing", default: 0.35, in: 0...1, step: 0.05)
  static let sheetFill = Tunable<CGFloat>("call.stage.sheetFill", "Sheet backing", default: 0.55, in: 0...1, step: 0.05)
  static let dim = Tunable<CGFloat>("call.stage.dim", "Dim behind the sheet", default: 0.4, in: 0...0.8, step: 0.05)
  static let rubberBand = Tunable<CGFloat>("call.stage.rubberBand", "Rubber band past the top", default: 0.55, in: 0.1...1.5, step: 0.05)
  static let flickSpeed = Tunable<CGFloat>("call.stage.flickSpeed", "Flick skips a stage above (pt/s)", default: 450, in: 150...1500, step: 25)
  static let projection = Tunable<CGFloat>("call.stage.projection", "Release projection (s)", default: 0.18, in: 0...0.5, step: 0.01)

  static func register(in store: TuningStore = .shared) {
    store.register(covers)
    store.register(coverHeight, coverInset)
    store.register(cardWidth, cardHeight, fullTop, margin, cardRadius, fullRadius)
    store.register(cardBloomY, cardBloomRadius, fullBloomY, fullBloomRadius)
    store.register(cardFill, sheetFill, dim, rubberBand, flickSpeed, projection)
  }
}

/// Lift and Spin Up (D-144): the drawer's Call button is where the orb
/// starts. Pressed, it dips and its phone glyph starts to spin; it lifts on a
/// spring that starts moving up, turning into the dark Rim Spinner as it
/// grows, the spin speeding up until the call connects. Ported from the Rune
/// prototype (`examples/ios-orb/src/connect.rs`, `Params::default()`).
nonisolated enum FloatingCallConnectTunables {
  static let pressScale = Tunable<CGFloat>("call.connect.pressScale", "Press scale", default: 0.88, in: 0.6...1, step: 0.01)
  static let pressTime = Tunable<Double>("call.connect.pressTime", "Press before lifting (s)", default: 0.07, in: 0...0.3, step: 0.01)
  static let liftKick = Tunable<CGFloat>("call.connect.liftKick", "Lift kick (pt/s)", default: 380, in: 0...1200, step: 10)
  static let arc = Tunable<CGFloat>("call.connect.arc", "Sideways trails the lift", default: 0.35, in: 0...1, step: 0.05)
  static let growDelay = Tunable<Double>("call.connect.growDelay", "Grow after lifting (s)", default: 0.12, in: 0...0.4, step: 0.01)
  static let spinStart = Tunable<Double>("call.connect.spinStart", "Spin at the press (rev/s)", default: 0.55, in: 0...3, step: 0.05)
  static let spinPeak = Tunable<Double>("call.connect.spinPeak", "Spin while connecting (rev/s)", default: 2.1, in: 0.2...4, step: 0.05)
  static let spinRamp = Tunable<Double>("call.connect.spinRamp", "Spin speeds up over (s)", default: 0.9, in: 0.1...3, step: 0.05)
  static let pop = Tunable<CGFloat>("call.connect.pop", "Swell on connect", default: 0.07, in: 0...0.3, step: 0.01)
  static let returnTurn = Tunable<Double>("call.connect.returnTurn", "Hang-up turns into the glyph", default: 0.5, in: 0...2, step: 0.05)
  static let spinSettle = Tunable<Double>("call.connect.spinSettle", "Hang-up spin settles (s)", default: 0.5, in: 0.1...1.5, step: 0.05)

  static let press = TunableSpring("call.connect.press", "Press spring", duration: 0.14, bounce: 0)
  static let lift = TunableSpring("call.connect.lift", "Lift spring", duration: 0.52, bounce: 0.24)
  static let grow = TunableSpring("call.connect.grow", "Grow spring", duration: 0.5, bounce: 0.22)
  /// The white button giving way to the dark spinner.
  static let reveal = TunableSpring("call.connect.reveal", "Button into the spinner", duration: 0.22, bounce: 0)

  static func register(in store: TuningStore = .shared) {
    store.register(pressScale, liftKick, arc, pop)
    store.register(pressTime, growDelay, spinStart, spinPeak, spinRamp, returnTurn, spinSettle)
    store.register(press)
    store.register(lift)
    store.register(grow)
    store.register(reveal)
  }
}

/// Lift and Spin Up's motion, stepped on the display link: the shape from
/// the call button up into the orb's rest, the white button giving way to
/// the dark spinner, the swell on connect, and the call's one spin, which
/// the phone glyph shows while the button does. Events fire at their own
/// time within a frame, so it moves alike at any frame rate.
@MainActor
@Observable
final class FloatingCallConnectMotion {
  /// The shape while it lifts out of the call button or swells on connect;
  /// nil while it rests.
  private(set) var frame: CGRect?
  /// How much of the white call button still shows over the orb, 0 to 1.
  private(set) var button: CGFloat = 0
  /// The call's spin: the glyph's, then the comet's, then the swirl's.
  private(set) var spin: LivingOrbSpin?
  /// The phone glyph's turn, in radians: upright at whole turns.
  private(set) var glyphAngle: Double = 0
  /// Still lifting out of the button, rather than resting or swelling.
  private(set) var isBreakingOut = false
#if DEBUG
  /// `-lab-stage-trace`'s steps so far, set as a lift settles.
  private(set) var labTrace: String?
  @ObservationIgnored private var traces = false
#endif

  private enum Pending { case lift, grow }

  @ObservationIgnored private var x = SpringSolver(FloatingCallConnectTunables.lift)
  @ObservationIgnored private var y = SpringSolver(FloatingCallConnectTunables.lift)
  @ObservationIgnored private var width = SpringSolver(FloatingCallConnectTunables.grow)
  @ObservationIgnored private var height = SpringSolver(FloatingCallConnectTunables.grow)
  @ObservationIgnored private var reveal = SpringSolver(FloatingCallConnectTunables.reveal)
  @ObservationIgnored private var pending: [(at: Double, what: Pending)] = []
  @ObservationIgnored private var lifted = false
  @ObservationIgnored private var grown = false
  @ObservationIgnored private var connected = false
  @ObservationIgnored private var returning = false
  /// Driving the shape's frame: lifting, or swelling on connect.
  @ObservationIgnored private var active = false
  @ObservationIgnored private var rest: @MainActor () -> CGRect = { .zero }
  @ObservationIgnored private var time = 0.0
  @ObservationIgnored private var link: MotionDisplayLink?

  /// Now, on the clock the display link and the orb's field step on.
  static var now: Double { AnimationTimeScale.shared.now() }

  /// The call button was pressed: the shape starts as it, exactly, and
  /// lifts into `rest`, read again every frame as the composer moves.
  func start(from button: CGRect, rest: @escaping @MainActor () -> CGRect, at now: Double = FloatingCallConnectMotion.now, runs: Bool = true) {
    typealias T = FloatingCallConnectTunables
    self.rest = rest
    time = now
    lifted = false; grown = false; connected = false; returning = false
    active = true
    isBreakingOut = true
#if DEBUG
    traces = true
#endif
    let press = T.pressScale.value
    x = Self.spring(button.midX)
    y = Self.spring(button.midY)
    width = Self.spring(button.width)
    height = Self.spring(button.height)
    width.retarget(to: button.width * press, spring: T.press)
    height.retarget(to: button.height * press, spring: T.press)
    reveal = SpringSolver(T.reveal, value: 1, target: 0, positionEpsilon: 0.002, velocityEpsilon: 0.02)
    pending = [(now + T.pressTime.value, .lift), (now + T.pressTime.value + T.growDelay.value, .grow)]
    // The glyph starts turning under the finger, quickly up to its first speed.
    spin = LivingOrbSpin(time: now, mode: .ramp(rate: T.spinStart.value * 2 * .pi, tau: 0.06))
    publish(at: now)
    if runs { run() }
  }

  /// The call connected: the spin dies away (time constant 0.8 s / 3) and
  /// the orb swells on the spring it's on.
  func connected(at now: Double = FloatingCallConnectMotion.now, reduceMotion: Bool, runs: Bool = true) {
    guard !connected, !returning else { return }
    connected = true
    advance(to: now)
    spin = spin?.ramping(to: 0, tau: 0.8 / 3, at: now)
    let pop = FloatingCallConnectTunables.pop.value
    guard !reduceMotion, pop > 0 else { return }
    let rest = rest()
    if !active {
      // Resting already: it swells where it is.
      guard rest.width > 0 else { return }
      x = Self.spring(rest.midX); y = Self.spring(rest.midY)
      width = Self.spring(rest.width); height = Self.spring(rest.height)
      reveal = SpringSolver(FloatingCallConnectTunables.reveal, value: 0)
      lifted = true; grown = true; pending = []
      active = true
    }
    // An impulse on the spring it's on, not a new target.
    let duration = 0.42, kick = pop * (2 * .pi / duration) * 1.6
    width.retarget(to: grown ? rest.width : width.target, preservingVelocity: width.velocity + kick * rest.width, duration: duration, bounce: 0.3)
    height.retarget(to: grown ? rest.height : height.target, preservingVelocity: height.velocity + kick * rest.height, duration: duration, bounce: 0.3)
    publish(at: now)
    if runs { run() }
  }

  /// Hung up: hands back where the shape is and how fast it's moving, in
  /// (midX, midY, width, height), when it's still in flight, and winds the
  /// spin down onto an upright glyph as the shape lands in the button.
  func hangUp(at now: Double = FloatingCallConnectMotion.now, reduceMotion: Bool, runs: Bool = true) -> (frame: CGRect, velocity: [CGFloat])? {
    advance(to: now)
    let flight = frame.map { ($0, [x.velocity, y.velocity, width.velocity, height.velocity]) }
    pending = []
    isBreakingOut = false
    active = false
    frame = nil
    guard !reduceMotion else {
      spin = nil
      return flight
    }
    typealias T = FloatingCallConnectTunables
    returning = true
    spin = (spin ?? LivingOrbSpin(time: now)).settling(omega: 2 * .pi / max(0.05, T.spinSettle.value), turn: T.returnTurn.value * 2 * .pi, at: now)
    publish(at: now)
    if runs { run() }
    return flight
  }

  /// A drag or a grow took the shape: it rests where the stages put it.
  func cancel() {
    pending = []
    active = false
    isBreakingOut = false
    if frame != nil { frame = nil }
    if button != 0 { button = 0 }
  }

  /// The surface went: stops stepping and lets go of its `rest`, which
  /// reads the surface's layout.
  func stop() {
    link?.stop()
    rest = { .zero }
  }

  /// One frame at `now`; `.stop` once nothing moves.
  func step(to now: Double) -> MotionDisplayLink.Action {
    while let next = pending.first, next.at <= now {
      pending.removeFirst()
      advance(to: next.at)
      fire(next.what, at: next.at)
    }
    advance(to: now)
    if active, pending.isEmpty, lifted, grown, x.isSettled, y.isSettled, width.isSettled, height.isSettled, reveal.isSettled {
      // Settled exactly on its rest: the resting orb takes over in place.
      active = false
      isBreakingOut = false
      frame = nil
    }
    publish(at: now)
    if returning, let spin, spin.isSettled(at: now) {
      returning = false
      if case let .settle(upright, _) = spin.mode { glyphAngle = upright }
    }
#if DEBUG
    if traces, let trace = FloatingCallStageTrace.recordConnect(frame: frame ?? rest(), spin: spin?.sample(at: now).rate ?? 0, button: button, settled: !active) {
      labTrace = trace
    }
    // Only the lift: a swell on connect isn't traced.
    traces = traces && active
#endif
    return active || returning ? .continue : .stop
  }

  private func fire(_ what: Pending, at t: Double) {
    typealias T = FloatingCallConnectTunables
    let rest = rest()
    switch what {
    case .lift:
      // Released moving up, it overshoots its rest a little; sideways it trails.
      y.retarget(to: rest.midY, spring: T.lift, preservingVelocity: -T.liftKick.value)
      x.retarget(to: rest.midX, duration: T.lift.duration.value * (1 + T.arc.value), bounce: T.lift.bounce.value * 0.5)
      if !connected { spin = spin?.ramping(to: T.spinPeak.value * 2 * .pi, tau: T.spinRamp.value, at: t) }
      lifted = true
    case .grow:
      width.retarget(to: rest.width, spring: T.grow)
      height.retarget(to: rest.height, spring: T.grow)
      grown = true
    }
  }

  private func advance(to t: Double) {
    let dt = CGFloat(t - time)
    guard dt > 0 else { return }
    time = t
    let rest = rest()
    if lifted, rest.width > 0 { x.target = rest.midX; y.target = rest.midY }
    if grown, rest.width > 0 { width.target = rest.width; height.target = rest.height }
    x.step(dt: dt)
    y.step(dt: dt)
    width.step(dt: dt)
    height.step(dt: dt)
    reveal.step(dt: dt)
  }

  private func publish(at now: Double) {
    if active {
      let next = CGRect(x: x.value - max(0, width.value) / 2, y: y.value - max(0, height.value) / 2, width: max(0, width.value), height: max(0, height.value))
      if frame != next { frame = next }
    }
    let shown = active ? min(1, max(0, reveal.value)) : 0
    if button != shown { button = shown }
    if let spin, button > 0 || returning {
      let angle = spin.sample(at: now).angle
      if glyphAngle != angle { glyphAngle = angle }
    }
  }

  private func run() {
    if link == nil {
      link = MotionDisplayLink(surface: "floating-call-connect") { [weak self] tick in
        self?.step(to: tick.now) ?? .stop
      }
    }
    link?.start()
  }

  private static func spring(_ value: CGFloat) -> SpringSolver {
    SpringSolver(value: value, duration: 0.5, positionEpsilon: 0.05, velocityEpsilon: 1)
  }
}

/// Where the shape is at each stage, for one screen and one resting orb.
struct FloatingCallStageGeometry: Equatable {
  struct Bloom: Equatable {
    var y: CGFloat
    var radius: CGFloat
  }

  var screen: CGSize
  /// The orb at rest.
  var rest: CGRect
  /// The card's bottom: near the screen's foot, over the composer, or the
  /// orb's usual rest bottom above it.
  var low: CGFloat
  var trailing = true
  var card = CGSize(width: FloatingCallStageTunables.cardWidth.value, height: FloatingCallStageTunables.cardHeight.value)
  var fullTop = FloatingCallStageTunables.fullTop.value
  /// How far the sheet runs on past the screen's bottom edge, so its glass
  /// rim and shadow never draw a line along the foot of the screen.
  var foot: CGFloat = 48
  var margin = FloatingCallStageTunables.margin.value
  var rubberBand = FloatingCallStageTunables.rubberBand.value
  var cardRadius = FloatingCallStageTunables.cardRadius.value
  var fullRadius = FloatingCallStageTunables.fullRadius.value
  var cardBloom = Bloom(y: FloatingCallStageTunables.cardBloomY.value, radius: FloatingCallStageTunables.cardBloomRadius.value)
  var fullBloom = Bloom(y: FloatingCallStageTunables.fullBloomY.value, radius: FloatingCallStageTunables.fullBloomRadius.value)
  var flickSpeed = FloatingCallStageTunables.flickSpeed.value
  var projection = FloatingCallStageTunables.projection.value

  /// How a drag past the sheet stretches.
  private var stretch: MotionRubberBand { MotionRubberBand(dimension: 100, coefficient: rubberBand) }

  /// The card, clamped to the screen: above the composer, on the orb's side.
  var cardFrame: CGRect {
    let width = max(rest.width, min(card.width, screen.width - 2 * margin))
    let height = max(rest.height + 40, min(card.height, low - fullTop - 40))
    let x = trailing ? screen.width - margin - width : margin
    return CGRect(x: x, y: low - height, width: width, height: height)
  }

  /// The shape's top edge at each stage: the finger drags this edge.
  var tops: [CGFloat] { [rest.minY, cardFrame.minY, fullTop] }

  /// How far a finger travels up for each step, orb to card and card to
  /// sheet: the distance its top edge moves, never less than `minSpan` (an
  /// orb carried up near or above the card's top would otherwise flip the
  /// order and a drag would jump).
  var spans: (card: CGFloat, full: CGFloat) {
    let tops = tops
    return (max(Self.minSpan, tops[0] - tops[1]), max(Self.minSpan, tops[1] - tops[2]))
  }

  static let minSpan: CGFloat = 120

  /// How far up from the orb a drag has carried the shape at `progress`:
  /// the finger's travel. With the orb resting below the card it's how far
  /// the top edge has risen, so the finger holds the edge. Past the sheet
  /// it's the travel that stretches this far, so a finger catching the shape
  /// on its way back holds it where it's drawn.
  func lift(at progress: CGFloat) -> CGFloat {
    let spans = spans
    if progress <= 1 { return progress * spans.card }
    if progress <= 2 { return spans.card + (progress - 1) * spans.full }
    return spans.card + spans.full + stretch.excess(forStretch: (progress - 2) * spans.full)
  }

  /// The progress `lift` points of travel give, rubber-banding past the sheet.
  func progress(atLift lift: CGFloat) -> CGFloat {
    let spans = spans
    if lift <= spans.card { return max(0, lift / spans.card) }
    if lift <= spans.card + spans.full { return 1 + (lift - spans.card) / spans.full }
    return 2 + stretch.stretch(lift - spans.card - spans.full) / spans.full
  }

  /// The shape at `progress`. Growing from the orb, the width leads on the
  /// way up and trails on the way down (one path both ways); past the card it
  /// widens to the screen's edges and its top rises to the sheet's.
  func frame(at progress: CGFloat) -> CGRect {
    let card = cardFrame
    if progress <= 1 {
      let wide = 1 - (1 - progress) * (1 - progress)
      let width = max(0, lerp(rest.width, card.width, wide))
      let height = max(0, lerp(rest.height, card.height, progress))
      let bottom = lerp(rest.maxY, low, progress)
      let x = trailing ? lerp(rest.maxX, card.maxX, wide) - width : lerp(rest.minX, card.minX, wide)
      return CGRect(x: x, y: bottom - height, width: width, height: height)
    }
    let k = progress - 1, edges = min(1, k)
    let minX = lerp(card.minX, 0, edges), maxX = lerp(card.maxX, screen.width, edges)
    let top = lerp(card.minY, fullTop, k), bottom = lerp(low, screen.height + foot, edges)
    return CGRect(x: minX, y: top, width: maxX - minX, height: bottom - top)
  }

  /// The part of `frame` on screen: what the card's and sheet's content lay out in.
  func visible(_ frame: CGRect) -> CGRect {
    CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: max(0, min(frame.maxY, screen.height) - frame.minY))
  }

  /// 0 at the card's height or less, 1 at the full sheet's.
  func fullness(of frame: CGRect) -> CGFloat {
    let card = cardFrame.height
    return clamp((frame.height - card) / max(1, screen.height + foot - fullTop - card))
  }

  /// 0 at the orb's height, 1 at the card's.
  func cardness(of frame: CGRect) -> CGFloat {
    clamp((frame.height - rest.height) / max(1, cardFrame.height - rest.height))
  }

  /// Top and bottom corner radii: round as the orb, the card's corners, then
  /// square at the bottom as the sheet meets the screen's edge.
  func radii(of frame: CGRect) -> (top: CGFloat, bottom: CGFloat) {
    let round = max(0, min(frame.width, frame.height) / 2)
    let squared = clamp((min(frame.width, frame.height) - rest.height) / 40)
    let full = fullness(of: frame)
    return (
      lerp(round, min(round, lerp(cardRadius, fullRadius, full)), squared),
      lerp(round, min(round, lerp(cardRadius, 0, full)), squared)
    )
  }

  /// The dot field's bloom in the shape: filling the orb, centred near the
  /// card's top, then smaller and higher as the sheet fills.
  func bloom(in frame: CGRect) -> (center: CGPoint, radius: CGFloat) {
    let card = cardness(of: frame), full = fullness(of: frame)
    let y = lerp(cardBloom.y, fullBloom.y, full), radius = lerp(cardBloom.radius, fullBloom.radius, full)
    let cy = lerp(lerp(frame.midY, frame.minY + cardBloom.y, card), frame.minY + y, full)
    let r = lerp(lerp(min(frame.width, frame.height) / 2, cardBloom.radius, card), radius, full)
    return (CGPoint(x: frame.midX, y: cy), max(0, r))
  }

  /// The stage a release settles on with nothing carrying it.
  func nearest(to progress: CGFloat) -> FloatingCallStage {
    FloatingCallStage(rawValue: Int(clamp(progress, 0, 2).rounded())) ?? .orb
  }

  /// Where a release at `progress` lands, with the finger moving at
  /// `velocity` (points a second, down positive), and the speed it carries
  /// into the progress spring. A flick skips at least to the next stage.
  func settle(progress: CGFloat, velocity: CGFloat) -> (stage: FloatingCallStage, velocity: CGFloat) {
    let spans = spans
    let lifts = [0, spans.card, spans.card + spans.full]
    let projected = lift(at: progress) - max(-4000, min(4000, velocity)) * projection
    var near = 0
    for index in 1...2 where abs(lifts[index] - projected) < abs(lifts[near] - projected) { near = index }
    if abs(velocity) > flickSpeed {
      if velocity < 0 {
        near = max(near, min(2, Int((progress + 0.04).rounded(.down)) + 1))
      } else {
        near = min(near, max(0, Int((progress - 0.04).rounded(.up)) - 1))
      }
    }
    let span = progress <= 1 ? spans.card : spans.full
    // Past the sheet the shape moves slower than the finger: it carries the
    // speed it's drawn moving.
    let drawn = progress > 2 ? velocity * stretch.slope(at: stretch.excess(forStretch: (progress - 2) * spans.full)) : velocity
    return (FloatingCallStage(rawValue: near) ?? .orb, -drawn / span)
  }

  private func clamp(_ value: CGFloat, _ low: CGFloat = 0, _ high: CGFloat = 1) -> CGFloat { min(high, max(low, value)) }
  private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
}

/// The shape's motion between stages, stepped on the display link. The shape
/// is the stage geometry at `progress`, plus an offset that decays to zero:
/// a hang-up re-bases onto the call button and keeps its position and speed.
@MainActor
@Observable
final class FloatingCallStageMotion {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var progress: CGFloat = 0
  private(set) var target: FloatingCallStage = .orb
  private(set) var isDragging = false
  /// Where the shape lands once the call has ended.
  private(set) var landing: CGRect?
  /// The card and sheet's content, fading out as the shape leaves.
  private(set) var content: CGFloat = 1
  /// The whole shape's opacity: Reduce Motion's fades, or a leave with
  /// nowhere to land.
  private(set) var opacity: CGFloat = 1
  private(set) var hasLanded = false
  /// The offset from the base shape, in (midX, midY, width, height).
  private(set) var offset: [CGFloat] = [0, 0, 0, 0]
#if DEBUG
  /// `-lab-stage-trace`'s steps so far, set as each motion settles.
  private(set) var labTrace: String?
#endif

  /// Landing in the call button, rather than fading where it rests.
  var landsInButton: Bool { landing != nil && !fadesOnLanding }

  /// Driving the shape: anywhere but resting as the orb.
  var isActive: Bool { progress != 0 || target != .orb || isDragging || landing != nil || reduced != nil }

  private enum Reduced: Equatable { case stage, end }
  @ObservationIgnored private var reduced: Reduced?
  @ObservationIgnored private var reducedTime: CGFloat = 0
  @ObservationIgnored private var spring = SpringSolver(.surface, positionEpsilon: 0.0005, velocityEpsilon: 0.005)
  @ObservationIgnored private var offsets = Array(repeating: SpringSolver(.flight, positionEpsilon: 0.05, velocityEpsilon: 1), count: 4)
  @ObservationIgnored private var fadesOnLanding = false
  /// Where the landing is now: the call button, read each frame.
  @ObservationIgnored private var landingTarget: (@MainActor () -> CGRect?)?
  @ObservationIgnored private var anchor: (finger: CGFloat, lift: CGFloat)?
  @ObservationIgnored private var link: MotionDisplayLink?

  /// The shape now.
  func frame(in geometry: FloatingCallStageGeometry) -> CGRect {
    let base = landing ?? geometry.frame(at: progress)
    let width = max(0, base.width + offset[2]), height = max(0, base.height + offset[3])
    return CGRect(x: base.midX + offset[0] - width / 2, y: base.midY + offset[1] - height / 2, width: width, height: height)
  }

  /// Grows on `Motion.surface` or shrinks on `Motion.panelClose` to `stage`
  /// (a let-go drag passes `Motion.release`). Without a `velocity` it keeps
  /// the speed it has, so a retarget mid-flight carries on from where it is.
  func animate(to stage: FloatingCallStage, velocity: CGFloat? = nil, role: MotionRole? = nil, reduceMotion: Bool) {
    guard landing == nil else { return }
    target = stage
    if reduceMotion {
      startReduced(.stage)
      return
    }
#if DEBUG
    FloatingCallStageTrace.begin()
#endif
    let goal = CGFloat(stage.rawValue)
    spring.value = progress
    spring.retarget(to: goal, role: role ?? (goal > progress ? .surface : .panelClose), preservingVelocity: velocity)
    run()
  }

  /// Straight to `stage`, no motion: the call carried over to a new screen.
  func jump(to stage: FloatingCallStage) {
    guard landing == nil else { return }
    target = stage
    setProgress(CGFloat(stage.rawValue))
    spring.value = progress
    spring.target = progress
    spring.velocity = 0
  }

  /// A finger took the shape, mid-flight or at rest: it holds where it is.
  func beginDrag(at fingerY: CGFloat, in geometry: FloatingCallStageGeometry) {
    guard landing == nil else { return }
    if reduced == .stage {
      reduced = nil
      setOpacity(1)
      setProgress(CGFloat(target.rawValue))
    }
    isDragging = true
    spring.value = progress
    spring.velocity = 0
    anchor = (fingerY, geometry.lift(at: progress))
  }

  /// The finger holds the shape's top edge.
  func drag(to fingerY: CGFloat, in geometry: FloatingCallStageGeometry) {
    guard isDragging, let anchor else { return }
    setProgress(geometry.progress(atLift: anchor.lift + anchor.finger - fingerY))
    spring.value = progress
  }

  func endDrag(to stage: FloatingCallStage, velocity: CGFloat, reduceMotion: Bool) {
    guard isDragging else { return }
    isDragging = false
    anchor = nil
    animate(to: stage, velocity: velocity, role: .release, reduceMotion: reduceMotion)
  }

  /// The call ended: fly from `current` into `rect` (the call button, or
  /// half the orb where it rests, fading, when there's no button to land
  /// in), keeping the shape's speed (or `velocity`, in (midX, midY, width,
  /// height), from a lift), while the content fades and any sheet shrinks
  /// away. `target` is where the button is now, read every frame: a
  /// keyboard or composer moving under it carries the landing along. It
  /// never passes the button, and settles on it exactly.
  func land(
    in rect: CGRect, from current: CGRect, velocity carried: [CGFloat]? = nil, fades: Bool,
    target: (@MainActor () -> CGRect?)? = nil, geometry: FloatingCallStageGeometry, reduceMotion: Bool, runs: Bool = true
  ) {
    guard landing == nil, !hasLanded else { return }
    let velocity = carried ?? (isActive && !isDragging ? rectVelocity(in: geometry) : [0, 0, 0, 0])
    isDragging = false
    anchor = nil
    self.target = .orb
    landing = rect
    landingTarget = target
    let from = [current.midX - rect.midX, current.midY - rect.midY, current.width - rect.width, current.height - rect.height]
    offset = from
    if reduceMotion {
      // It fades where it is.
      startReduced(.end)
      return
    }
    fadesOnLanding = fades
#if DEBUG
    FloatingCallStageTrace.begin()
#endif
    // Tuned or not, `flight`'s bounce stays at 0 or less here: the shape
    // lands without passing the button.
    let flight = Motion.flight.curve()
    let duration = flight.duration, bounce = min(0, flight.bounce)
    let omega = CGFloat(2 * Double.pi / max(0.01, duration))
    for index in offsets.indices {
      offsets[index].value = from[index]
      // Heading in faster than a critically damped spring can stop from
      // here would carry it past the button: it comes in no faster.
      var speed = velocity[index]
      if from[index] == 0 { speed = 0 } else if speed / from[index] < -omega { speed = -omega * from[index] }
      offsets[index].retarget(to: 0, preservingVelocity: speed, duration: duration, bounce: bounce)
    }
    spring.value = progress
    spring.retarget(to: 0, role: .panelClose)
    if runs { run() }
  }

  func stop() {
    link?.stop()
    landingTarget = nil
  }

  private func run() {
    if link == nil {
      link = MotionDisplayLink(surface: "floating-call-stages") { [weak self] tick in
        guard let self else { return .stop }
        let action = step(tick.dt)
#if DEBUG
        let landingFrame = landing.map { CGRect(x: $0.midX + offset[0] - ($0.width + offset[2]) / 2, y: $0.midY + offset[1] - ($0.height + offset[3]) / 2, width: $0.width + offset[2], height: $0.height + offset[3]) }
        // Landing, where the button is this frame too.
        let button = landing.map { [Double($0.midX), Double($0.midY), Double($0.width)] } ?? []
        if let trace = FloatingCallStageTrace.record(progress: progress, frame: landingFrame, extra: button, settled: action == .stop) { labTrace = trace }
#endif
        return action
      }
    }
    link?.start()
  }

  private func startReduced(_ kind: Reduced) {
    reduced = kind
    reducedTime = 0
    run()
  }

  func step(_ dt: CGFloat) -> MotionDisplayLink.Action {
    var busy = false
    if let reduced {
      // Reduce Motion: no travel. It fades out, changes while hidden, and
      // fades back in; a hang-up just fades.
      reducedTime = min(1, reducedTime + dt / CGFloat(max(0.01, Motion.reduced.curve().duration)))
      if reduced == .stage {
        if reducedTime >= 0.5 { setProgress(CGFloat(target.rawValue)) }
        setOpacity(abs(1 - 2 * reducedTime))
      } else {
        setOpacity(1 - reducedTime)
        if content != 0 { content = 0 }
      }
      if reducedTime >= 1 {
        self.reduced = nil
        spring.value = progress
        spring.target = progress
        spring.velocity = 0
        if reduced == .end { hasLanded = true }
      } else {
        busy = true
      }
      return busy ? .continue : .stop
    }
    if !isDragging, !(spring.isSettled && spring.value == spring.target) {
      let step = spring.step(dt: dt)
      setProgress(step.value)
      busy = busy || !step.isSettled
    }
    if let landed = landing, !hasLanded {
      if let moved = landingTarget?(), moved != landed, moved.width > 0 {
        // The button moved: re-based on it, the shape stays where it is
        // this frame and its spring chases the button from there.
        let shift = [moved.midX - landed.midX, moved.midY - landed.midY, moved.width - landed.width, moved.height - landed.height]
        for index in offsets.indices { offsets[index].value -= shift[index] }
        landing = moved
      }
      var settled = true
      var next = offset
      for index in offsets.indices {
        let before = offsets[index].value
        var step = offsets[index].step(dt: dt)
        if before != 0, step.value != 0, (before > 0) != (step.value > 0) {
          // Never past the button, even chasing one that moved.
          offsets[index].value = 0
          offsets[index].velocity = 0
          step = SpringSolver.Step(value: 0, velocity: 0, isSettled: true)
        }
        next[index] = step.value
        settled = settled && step.isSettled
      }
      if next != offset { offset = next }
      let fade = max(0, content - dt / CGFloat(max(0.01, Motion.swapOutDuration.value)))
      if fade != content { content = fade }
      if fadesOnLanding {
        let duration = max(0.05, Motion.flight.curve().duration)
        setOpacity(max(0, opacity - dt / CGFloat(duration)))
      }
      if settled {
        hasLanded = true
      } else {
        busy = true
      }
    }
    return busy ? .continue : .stop
  }

  /// How fast the shape is moving now, in (midX, midY, width, height).
  private func rectVelocity(in geometry: FloatingCallStageGeometry) -> [CGFloat] {
    let dt: CGFloat = 1 / 240
    let a = geometry.frame(at: progress), b = geometry.frame(at: progress + spring.velocity * dt)
    return [(b.midX - a.midX) / dt, (b.midY - a.midY) / dt, (b.width - a.width) / dt, (b.height - a.height) / dt]
  }

  private func setProgress(_ value: CGFloat) {
    if progress != value { progress = value }
  }

  private func setOpacity(_ value: CGFloat) {
    if opacity != value { opacity = value }
  }
}

#if DEBUG
/// `-lab-stage-trace`: each display-link step of the shape's motion as
/// `[ms since the motion began, ms since the step before, progress]`, then
/// the shape's `midX, midY, width, height` while it lands or lifts, and for
/// a lift the spin's speed and the white button's opacity, so a lab test can
/// read hitches and jumps that a simulator recording drops
/// (`floating-call-stage-trace`).
@MainActor
enum FloatingCallStageTrace {
  static let isActive = ProcessInfo.processInfo.arguments.contains("-lab-stage-trace")
  private static var began: CFTimeInterval = 0
  private static var last: CFTimeInterval = 0
  private static var runs: [[[Double]]] = []

  static func begin() {
    guard isActive else { return }
    let now = CACurrentMediaTime()
    if runs.isEmpty || runs[runs.count - 1].count > 0 { runs.append([]) }
    began = now
    last = now
  }

  /// The runs so far as JSON once this one settles.
  static func record(progress: CGFloat, frame: CGRect? = nil, extra: [Double] = [], settled: Bool) -> String? {
    guard isActive, !runs.isEmpty else { return nil }
    let now = CACurrentMediaTime()
    var step = [((now - began) * 1000).rounded(), ((now - last) * 1000 * 10).rounded() / 10, (Double(progress) * 1000).rounded() / 1000]
    if let frame {
      step += [frame.midX, frame.midY, frame.width, frame.height].map { (Double($0) * 100).rounded() / 100 }
      step += extra.map { ($0 * 1000).rounded() / 1000 }
    }
    runs[runs.count - 1].append(step)
    last = now
    guard settled, let data = try? JSONSerialization.data(withJSONObject: Array(runs.suffix(12))) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// A lift out of the call button (progress -1), its own run from the press.
  static func recordConnect(frame: CGRect?, spin: Double, button: CGFloat, settled: Bool) -> String? {
    guard isActive else { return nil }
    if !inConnect { begin(); inConnect = true }
    if settled { inConnect = false }
    return record(progress: -1, frame: frame ?? .zero, extra: [spin, Double(button)], settled: settled)
  }

  private static var inConnect = false
}
#endif
