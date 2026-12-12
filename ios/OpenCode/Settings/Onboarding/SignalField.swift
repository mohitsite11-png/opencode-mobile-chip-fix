import MetalKit
import SwiftUI

/// The onboarding's values to judge on a phone (OC-351, D-72), live from the
/// Mac's tune page while the Onboarding Playground is open.
nonisolated enum OnboardingTunables {
  static let rippleSpeed = Tunable<Double>("onboarding.ripple.speed", "Ripple speed (pt/s)", default: 120, in: 20...400, step: 5)
  static let rippleAmplitude = Tunable<Double>("onboarding.ripple.amplitude", "Ripple amplitude (pt)", default: 2.6, in: 0...6, step: 0.1)
  static let rippleLight = Tunable<Double>("onboarding.ripple.light", "Ripple light", default: 0.5, in: 0...1, step: 0.01)
  static let rippleSpacing = Tunable<Double>("onboarding.ripple.spacing", "Ring spacing (pt)", default: 70, in: 24...160, step: 2)
  static let heartbeatStrength = Tunable<Double>("onboarding.heartbeat.strength", "Heartbeat strength", default: 1, in: 0...2, step: 0.05)
  static let heartbeatHeight = Tunable<Double>("onboarding.heartbeat.height", "Pulse height (pt)", default: 56, in: 12...120, step: 1)
  static let heartbeatGap = Tunable<Double>("onboarding.heartbeat.gap", "Second beat after (s)", default: 0.22, in: 0...0.6, step: 0.01)
  static let heartbeatEcho = Tunable<Double>("onboarding.heartbeat.echo", "Second beat strength", default: 0.55, in: 0...1, step: 0.05)
  static let restingLight = Tunable<Double>("onboarding.field.rest", "Resting dot light", default: 0.085, in: 0.025...0.18, step: 0.005)
  static let glow = Tunable<Double>("onboarding.field.glow", "Glow", default: 0.24, in: 0...0.5, step: 0.01)
  static let stagger = Tunable<Double>("onboarding.page.stagger", "Stagger (s)", default: 0.05, in: 0...0.2, step: 0.005)
  static let pageBlur = Tunable<Double>("onboarding.page.blur", "Enter blur (pt)", default: 3, in: 0...4, step: 0.5)
  static let pageRise = Tunable<Double>("onboarding.page.rise", "Enter rise (pt)", default: 10, in: 0...30, step: 1)
  static let bandHeight = Tunable<Double>("onboarding.relay.band", "Band height (pt)", default: 65, in: 20...160, step: 1)
}

nonisolated extension OnboardingTunables {
  static let layout = TunableSpring("onboarding.page.layout", "Layout", duration: 0.45, bounce: 0)
  static let heartbeat = TunableSpring("onboarding.heartbeat.spring", "Heartbeat", duration: 0.42, bounce: 0)
  static let sweepRipple = TunableSpring("onboarding.sweep.ripple", "Sweep scan ripple", duration: 0.85, bounce: 0)
  static let sweepWipe = TunableSpring("onboarding.sweep.wipe", "Sweep heartbeat wipe", duration: 0.85, bounce: 0)
  static let relayRipple = TunableSpring("onboarding.relay.ripple", "Relay scan ripple", duration: 0.65, bounce: 0)
  static let relayHandoff = TunableSpring("onboarding.relay.handoff", "Relay header handoff", duration: 0.55, bounce: 0)
  static let echoRipple = TunableSpring("onboarding.echo.ripple", "Echo scan and reply ripples", duration: 0.85, bounce: 0)
  static let echoWipe = TunableSpring("onboarding.echo.wipe", "Echo heartbeat wipe", duration: 1.0, bounce: 0)

  typealias Variant = OnboardingPlaygroundFeature.Variant

  static func ripple(_ variant: Variant) -> TunableSpring {
    switch variant {
    case .signalSweep: sweepRipple
    case .quietRelay: relayRipple
    case .echoHandshake: echoRipple
    }
  }

  /// The move into the first session: the wipe, or Relay's handoff.
  static func landing(_ variant: Variant) -> TunableSpring {
    switch variant {
    case .signalSweep: sweepWipe
    case .quietRelay: relayHandoff
    case .echoHandshake: echoWipe
    }
  }

  /// Lists every knob up front: some are read only mid-animation.
  static func register() {
    let store = TuningStore.shared
    store.register(rippleSpeed, rippleAmplitude, rippleLight, rippleSpacing, heartbeatStrength, heartbeatHeight,
                   heartbeatGap, heartbeatEcho, restingLight, glow, stagger, pageBlur, pageRise, bandHeight)
    for spring in [layout, heartbeat, sweepRipple, sweepWipe, relayRipple, relayHandoff, echoRipple, echoWipe] {
      store.register(spring)
    }
  }
}

extension TuningContext {
  static let onboardingPlayground = TuningContext("onboardingPlayground", label: "Onboarding", groups: ["onboarding"])
}

/// What the dot field draws: SwiftUI's coarse scene. The renderer springs
/// its own channels toward it every frame, so a change mid-flight retargets
/// from where the light is, with its velocity.
nonisolated struct SignalFieldScene: Equatable, Sendable {
  var phase: OnboardingPlaygroundFeature.Phase
  var variant: OnboardingPlaygroundFeature.Variant
  var heartbeats: Int
  /// The camera aperture, in the field's points: the scan ripples start here.
  var aperture: CGRect
  /// Where the trace runs: the pages' shared centre, or for Quiet Relay's
  /// first session, under its header.
  var traceY: CGFloat
}

/// The full-screen LED field behind the onboarding (D-67 option 5): a fixed
/// grid of dots, the EKG trace, scan ripples, the server's answering ripple
/// and the heartbeat wipe, in one Metal pass. Text and controls stay SwiftUI
/// above it. Once its springs settle (and always under Reduce Motion) it
/// draws only when the scene changes.
struct SignalFieldView: View {
  var scene: SignalFieldScene

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.tuningStore) private var tuning

  var body: some View {
    let highContrast = contrast == .increased
    DotScopeMetalView(
      // A settled field draws only when what it draws changes, a live tune included.
      state: Drawn(scene: scene, highContrast: highContrast, tuning: tuning.revision),
      isStill: reduceMotion,
      isPaused: scenePhase != .active,
      isDark: colorScheme == .dark,
      makeRenderer: SignalFieldRenderer.make
    ) { renderer in
      renderer.highContrast = highContrast
      renderer.scene = scene
      return true
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private struct Drawn: Equatable {
    var scene: SignalFieldScene
    var highContrast: Bool
    var tuning: Int
  }
}

/// A spring in duration and bounce (ω = 2π / duration, ζ = 1 − bounce),
/// stepped at a fixed 480 Hz like knobs' solver: a new target keeps the
/// position and velocity it has.
nonisolated struct FieldSpring: Equatable, Sendable {
  var value: Double
  var velocity: Double = 0
  var target: Double

  init(_ value: Double) {
    self.value = value
    self.target = value
  }

  mutating func step(_ dt: Double, _ spring: TunableSpring) {
    let omega = 2 * Double.pi / max(spring.duration.value, 0.02)
    let zeta = max(0.05, 1 - spring.bounce.value)
    var remaining = dt
    let h = 1.0 / 480
    while remaining > 1e-9 {
      let step = min(h, remaining)
      let acceleration = -omega * omega * (value - target) - 2 * zeta * omega * velocity
      velocity += acceleration * step
      value += velocity * step
      remaining -= step
    }
    if abs(value - target) < 1e-4, abs(velocity) < 1e-3 {
      value = target
      velocity = 0
    }
  }

  mutating func snap() {
    value = target
    velocity = 0
  }

  var isAtRest: Bool { value == target && velocity == 0 }
}

/// Springs the field's channels toward the scene and draws them.
final class SignalFieldRenderer: NSObject, MTKViewDelegate, DotScopeMetalRenderer {
  private struct Uniforms {
    var grid: SIMD4<Float>      // pitch (px), scale (px per pt), width, height (pt)
    var ink: SIMD4<Float>       // dot colour, dark
    var field: SIMD4<Float>     // resting light, glow, beat, failed
    var trace: SIMD4<Float>     // light, y, blip height, centre x (pt)
    var scan: SIMD4<Float>      // ring light, ring travel, ring spacing, displacement (pt)
    var aperture: SIMD4<Float>  // centre x, y, half size (pt), unused
    var waves: SIMD4<Float>     // found ripple, reply ripple, reach (pt), echo weight
    var reply: SIMD4<Float>     // the reply's origin (pt), unused, unused
    var wipe: SIMD4<Float>      // progress, covers, front wiggle (pt), field light
    var band: SIMD4<Float>      // quiet weight, band half height (pt), unused, unused
  }

  /// Every channel the field draws, each its own spring.
  private struct Channels {
    var traceLight = FieldSpring(1)
    var traceY = FieldSpring(0)
    var blip = FieldSpring(0.6)
    var scanning = FieldSpring(0)
    var found = FieldSpring(0)
    var reply = FieldSpring(0)
    var wipe = FieldSpring(0)
    var fieldLight = FieldSpring(1)
    var failed = FieldSpring(0)
    var quiet = FieldSpring(0)
    var echo = FieldSpring(0)
    var beat = FieldSpring(0)

    var isAtRest: Bool {
      traceLight.isAtRest && traceY.isAtRest && blip.isAtRest && scanning.isAtRest && found.isAtRest && reply.isAtRest
        && wipe.isAtRest && fieldLight.isAtRest && failed.isAtRest && quiet.isAtRest && echo.isAtRest && beat.isAtRest
    }
  }

  let shared: DotScopeMetalShared
  var device: MTLDevice { shared.device }
  var isDark = true
  var isStill = false
  var highContrast = false
  var scene: SignalFieldScene?

  private var channels = Channels()
  private var hasStarted = false
  private var lastFrame: CFTimeInterval?
  /// How far the scan rings have travelled (pt); it only advances while they show.
  private var ringTravel: Double = 0
  private var heartbeats = 0
  /// The heartbeat's second beat, still to come.
  private var pendingEcho: Double?

  /// Nothing moves until the scene does: every spring at rest, no second
  /// beat to come, no scan rings travelling. The field's last frame holds.
  var isSettled: Bool {
    hasStarted && pendingEcho == nil && channels.isAtRest && channels.scanning.value <= 0.001
  }

  nonisolated private static let pipeline = DotScopeMetalShared.make(fragment: "signalFieldFragment")

  static func make() -> SignalFieldRenderer? {
    pipeline.map(SignalFieldRenderer.init)
  }

  private init(_ shared: DotScopeMetalShared) {
    self.shared = shared
    super.init()
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    if isStill { view.setNeedsDisplay() }
  }

  func resetClock() { lastFrame = nil }

  func draw(in view: MTKView) {
    guard let scene else { return }
    let scale = Double(view.contentScaleFactor)
    let size = CGSize(width: view.drawableSize.width / scale, height: view.drawableSize.height / scale)
    guard size.width > 1, size.height > 1, let commands = shared.queue.makeCommandBuffer() else { return }

    retarget(scene)
    let now = CACurrentMediaTime()
    if !hasStarted || isStill {
      // The first frame is the resting state; Reduce Motion never travels.
      snapAll()
      heartbeats = scene.heartbeats
      hasStarted = true
      lastFrame = now
    } else {
      let dt = AnimationTimeScale.shared.scaledDelta(min(0.05, now - (lastFrame ?? now)))
      lastFrame = now
      step(dt, scene: scene)
    }
    shared.encodeTriangle(in: view, commands: commands, uniforms: uniforms(scene, size: size, scale: scale))
  }

  private func retarget(_ scene: SignalFieldScene) {
    let phase = scene.phase
    let quiet = scene.variant == .quietRelay
    channels.traceLight.target = switch phase {
    case .welcome, .story, .waiting, .connected: 1
    case .camera: 0.8
    case .failed: 0.35
    case .session: quiet ? 0.4 : 0
    }
    channels.traceY.target = Double(scene.traceY)
    channels.blip.target = switch phase {
    case .welcome, .story: 0.6
    case .camera: 0.3
    case .waiting, .failed: 0
    case .connected: 0.8
    case .session: quiet ? 0.25 : 0.8
    }
    channels.scanning.target = switch phase {
    case .camera: 1
    case .waiting: 0.3
    default: 0
    }
    channels.found.target = [.waiting, .connected, .failed, .session].contains(phase) ? 1 : 0
    channels.reply.target = [.connected, .session].contains(phase) ? 1 : 0
    channels.wipe.target = phase == .session && !quiet ? 1 : 0
    channels.fieldLight.target = phase == .session && quiet ? 0 : 1
    channels.failed.target = phase == .failed ? 1 : 0
    channels.quiet.target = quiet ? 1 : 0
    channels.echo.target = scene.variant == .echoHandshake ? 1 : 0
  }

  private func step(_ dt: Double, scene: SignalFieldScene) {
    let layout = OnboardingTunables.layout
    let ripple = OnboardingTunables.ripple(scene.variant)
    let landing = OnboardingTunables.landing(scene.variant)
    channels.traceLight.step(dt, layout)
    channels.traceY.step(dt, scene.phase == .session ? landing : layout)
    channels.blip.step(dt, layout)
    channels.scanning.step(dt, layout)
    channels.found.step(dt, ripple)
    channels.reply.step(dt, ripple)
    channels.wipe.step(dt, landing)
    channels.fieldLight.step(dt, landing)
    channels.failed.step(dt, layout)
    channels.quiet.step(dt, layout)
    channels.echo.step(dt, layout)

    // The server's reply earns one heartbeat: a kick from rest that rises
    // and falls on its own spring, then a softer second beat.
    let beat = OnboardingTunables.heartbeat
    let omega = 2 * Double.pi / max(beat.duration.value, 0.02)
    let peak = omega * M_E
    if scene.heartbeats > heartbeats {
      channels.beat.velocity += OnboardingTunables.heartbeatStrength.value * peak
      pendingEcho = OnboardingTunables.heartbeatGap.value
    }
    heartbeats = scene.heartbeats
    if let wait = pendingEcho {
      if wait <= dt {
        channels.beat.velocity += OnboardingTunables.heartbeatStrength.value * OnboardingTunables.heartbeatEcho.value * peak
        pendingEcho = nil
      } else {
        pendingEcho = wait - dt
      }
    }
    channels.beat.step(dt, beat)

    if channels.scanning.value > 0.001 {
      ringTravel += dt * OnboardingTunables.rippleSpeed.value
      let spacing = OnboardingTunables.rippleSpacing.value
      if ringTravel > spacing * 1000 { ringTravel = ringTravel.truncatingRemainder(dividingBy: spacing) }
    }
  }

  private func snapAll() {
    channels.traceLight.snap()
    channels.traceY.snap()
    channels.blip.snap()
    channels.scanning.snap()
    channels.found.snap()
    channels.reply.snap()
    channels.wipe.snap()
    channels.fieldLight.snap()
    channels.failed.snap()
    channels.quiet.snap()
    channels.echo.snap()
    channels.beat = FieldSpring(0)
    pendingEcho = nil
  }

  private func uniforms(_ scene: SignalFieldScene, size: CGSize, scale: Double) -> Uniforms {
    let ink: SIMD3<Float> = switch (isDark, highContrast) {
    case (true, false): [0.886, 0.906, 0.945]
    case (true, true): [1, 1, 1]
    case (false, false): [0.137, 0.169, 0.227]
    case (false, true): [0.03, 0.05, 0.10]
    }
    let c = channels
    let w = Float(size.width), h = Float(size.height)
    let pitch = Float((7 * scale).rounded())
    // Reduce Motion keeps the field's shapes and drops the travel: no rings in flight.
    let rings = isStill ? 0 : Float(c.scanning.value * OnboardingTunables.rippleLight.value)
    let height = Float(OnboardingTunables.heartbeatHeight.value)
    let blip = height * Float(c.blip.value + max(0, c.beat.value))
    return Uniforms(
      grid: [pitch, Float(scale), w, h],
      ink: [ink.x, ink.y, ink.z, isDark ? 1 : 0],
      field: [
        Float(OnboardingTunables.restingLight.value) * (highContrast ? 1.4 : 1),
        Float(OnboardingTunables.glow.value),
        Float(max(0, c.beat.value)),
        Float(c.failed.value),
      ],
      trace: [Float(c.traceLight.value), Float(c.traceY.value), blip, w * 0.5],
      scan: [rings, Float(ringTravel), Float(OnboardingTunables.rippleSpacing.value), isStill ? 0 : Float(OnboardingTunables.rippleAmplitude.value)],
      aperture: [Float(scene.aperture.midX), Float(scene.aperture.midY), Float(min(scene.aperture.width, scene.aperture.height) / 2), 0],
      waves: [Float(c.found.value), Float(c.reply.value), max(w, h) * 0.85, Float(c.echo.value)],
      reply: [w * 0.79, h * 0.2, 0, 0],
      wipe: [Float(c.wipe.value), 1 - Float(c.quiet.value), isStill ? 0 : height, Float(c.fieldLight.value)],
      band: [Float(c.quiet.value), Float(OnboardingTunables.bandHeight.value), 0, 0]
    )
  }
}
