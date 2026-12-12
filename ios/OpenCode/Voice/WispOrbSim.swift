import Foundation
import simd

/// Wisp's `OrbSim` (`wisp-orb/src/sim.rs`): the 240 Hz state machine that
/// steps voices, mode mixes, power, gaze and the coupled medium, then hands
/// one frame of uniforms to `wispOrbCells` and `wispOrbFragment`. A plain
/// object stepped by the renderer at display rate; nothing here touches the
/// store.
nonisolated struct WispOrbSim {
  private(set) var state = WispOrbState.sleeping
  private(set) var reduceMotion = false
  private var initialized = false
  private var pending: Float = 0
  private var renderDt: Float = WispOrb.step
  private var timeAcc: Double = 0
  private var phaseAcc: Double = 0
  private var stateElapsed: Float = 0
  private var cometAngle: Float = 0
  private var swirlVelocity: Float = 0
  private var pourActive = false
  private var pourProgress: Float = 0

  private var userVoice = WispVoiceChannel()
  private var agentVoice = WispVoiceChannel()
  private(set) var userTrace = WispWaveTrace(seeds: WispOrb.userSeeds)
  private(set) var agentTrace = WispWaveTrace(seeds: WispOrb.agentSeeds)

  private var mix = WispModeMix.target(.sleeping, muted: false)
  private var muted = false
  private var workingRunning = false
  private var toolHash: UInt64?
  private var toolStepSeq: UInt32 = 0
  private var runningTint: Float = 0

  private var tintBase: SIMD3<Float>
  private var tintCore: SIMD3<Float>
  private var tintBaseVel = SIMD3<Float>.zero
  private var tintCoreVel = SIMD3<Float>.zero
  private var rimUserTint: Float = 0
  private var rimAgentTint: Float = 0
  private var ambientGlowBase: Float = 0
  private var power = WispPowerSim()
  private var gaze = WispGazeSim()
  private var coupling = WispCouplingSim()
  private var idle = WispIdleSim()
  private var choreo = WispChoreoSim()
  private var attentive = WispAttentiveSim()
  private var fidget = WispFidgetSim()
  private var ignition: Float = 0
  private var duck: Float = 0
  private var voicePush: Float = 0

  init() {
    (tintBase, tintCore) = WispModeMix.palette(.sleeping, running: 0)
  }

  // MARK: Inputs

  /// `set_working_tool`: a running tool name (nil while delegating or
  /// reasoning) lights Phase B, picks its choreography, and a new tool
  /// fires a cadence pulse.
  mutating func setWorkingTool(_ tool: String?) {
    let next = Self.hashTool(tool)
    if let prev = toolHash, let next, prev != next { toolStepSeq &+= 1 }
    toolHash = next
    workingRunning = next != nil
    choreo.target = WispOrbChoreo.classify(tool)
  }

  mutating func setMuted(_ muted: Bool) { self.muted = muted }

  static func hashTool(_ tool: String?) -> UInt64? {
    guard let s = tool?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 {
      h ^= UInt64(b)
      h = h &* 0x0100_0000_01b3
    }
    return h
  }

  // MARK: Step

  /// Advances by `dtSecs` (clamped to 0…0.25) in fixed 1/240 s steps.
  mutating func step(_ dtSecs: Float, user: Float, agent: Float, state next: WispOrbState, reduceMotion rm: Bool, tuning: WispOrbTuning) {
    let dt = dtSecs.isFinite ? wispClamp(dtSecs, 0, 0.25) : 0
    let (u, a) = (Self.clean(user), Self.clean(agent))
    let wasInitialized = initialized
    if !wasInitialized {
      state = next
      runningTint = next == .thinking && workingRunning ? 1 : 0
      (tintBase, tintCore) = WispModeMix.palette(next, running: runningTint)
      tintBaseVel = .zero
      tintCoreVel = .zero
      mix = .target(next, muted: muted)
      power.snap(next, restScale: tuning.restScale)
      choreo.snap(workingRunning)
      attentive.snapInitial(listening: next == .listening, reduceMotion: rm)
      fidget.snapInitial(thinking: next == .thinking, reduceMotion: rm)
      let (offset, weight) = fidget.ponderGaze
      gaze.setPonder(offset, weight)
      if !rm, weight > 1e-4 { gaze.snap() }
      ambientGlowBase = rawAmbientGlowBase(tuning)
      initialized = true
    } else if next != state {
      if state == .connecting, [.listening, .bothSpeaking, .speaking, .thinking].contains(next), !rm {
        swirlVelocity = min(swirlVelocity + WispOrb.cometRevPerSec * WispOrb.tau * 0.62, 14)
        pourActive = true
        pourProgress = 0
      }
      if !rm {
        let wake = power.onStateChange(
          from: state, to: next, maxEnergy: max(userVoice.energy, agentVoice.energy), restScale: tuning.restScale
        )
        if wake > 0 { swirlVelocity = min(swirlVelocity + wake, 14) }
      }
      if next == .sleeping, mix.sleep < 0.02 { idle.restart() }
      if next == .connecting, mix.comet < 0.02 { ignition = 0 }
      if next != .listening { attentive.onLeaveListening() }
      if next != .thinking { fidget.onLeaveThinking() }
      state = next
      stateElapsed = 0
    }

    reduceMotion = rm
    if rm {
      stepStill(dt, user: u, agent: a, wasInitialized: wasInitialized, tuning: tuning)
      return
    }

    renderDt = min(renderDt + dt, 0.25)
    pending += dt
    while pending >= WispOrb.step {
      pending -= WispOrb.step
      tick(user: u, agent: a, tuning)
    }
  }

  private static func clean(_ v: Float) -> Float { v.isFinite ? wispClamp(v, 0, 1) : 0 }

  /// The Reduce Motion branch of `step`: everything snaps still.
  private mutating func stepStill(_ dt: Float, user: Float, agent: Float, wasInitialized: Bool, tuning: WispOrbTuning) {
    pending = 0
    renderDt = 0
    timeAcc = 0
    phaseAcc = 0
    stateElapsed = 0
    cometAngle = 0.35
    swirlVelocity = 0
    pourActive = false
    pourProgress = 0
    voicePush = 0
    choreo.snap(workingRunning)
    attentive.resetStill()
    fidget.resetStill()
    gaze.setPonder(.zero, 0)
    ignition = 1
    duck = 0
    tintBaseVel = .zero
    tintCoreVel = .zero
    power.snap(state, restScale: tuning.restScale)
    coupling = WispCouplingSim()
    runningTint = state == .thinking && workingRunning ? 1 : 0
    let (goalBase, goalCore) = WispModeMix.palette(state, running: runningTint)
    let goalMix = WispModeMix.target(state, muted: muted)
    if !wasInitialized || dt <= 0 {
      tintBase = goalBase
      tintCore = goalCore
      mix = goalMix
    } else {
      mix.follow(goalMix, reduceMotion: true, dt)
      let alpha = 1 - exp(-dt / 0.055)
      tintBase += (goalBase - tintBase) * alpha
      tintCore += (goalCore - tintCore) * alpha
      for c in 0..<3 {
        if abs(tintBase[c] - goalBase[c]) < 5e-4 { tintBase[c] = goalBase[c] }
        if abs(tintCore[c] - goalCore[c]) < 5e-4 { tintCore[c] = goalCore[c] }
      }
    }
    let gate = mix.activeGate
    let (uRaw, aRaw) = mix.effectiveInputs(state, user: user, agent: agent, reduceMotion: true)
    userVoice.setStill(uRaw)
    agentVoice.setStill(aRaw)
    rimUserTint = wispSmoothstep(0.02, 0.30, userVoice.level)
    rimAgentTint = wispSmoothstep(0.02, 0.30, agentVoice.level)
    userTrace.setStill(userVoice, gate: gate, seeds: WispOrb.userSeeds)
    agentTrace.setStill(agentVoice, gate: gate, seeds: WispOrb.agentSeeds)
    gaze.snap()
    ambientGlowBase = rawAmbientGlowBase(tuning)
  }

  private func rawAmbientGlowBase(_ tuning: WispOrbTuning) -> Float {
    let gazeMix = gaze.frame(tuning).mix
    let p = power.frame(reduceMotion: reduceMotion)
    let comet = 0.30 * mix.comet
    let think = 0.35 * mix.think
    let confirm = 0.42 * mix.confirm
    let awake = 0.08 * (1 - mix.sleep)
    let personality = 0.10 * wispClamp(attentive.mix.x, 0, 1) + 0.12 * wispClamp(fidget.mix.x, 0, 1)
    return (userTrace.glow + agentTrace.glow) * 0.55 + comet + think + confirm + awake
      + personality + 0.22 * gazeMix + WispPowerSim.ambientBoost(p)
  }

  private mutating func tick(user: Float, agent: Float, _ tuning: WispOrbTuning) {
    let h = WispOrb.step
    mix.follow(.target(state, muted: muted), reduceMotion: false, h)
    let (uRaw, aRaw) = mix.effectiveInputs(state, user: user, agent: agent, reduceMotion: false)
    userVoice.step(uRaw, h)
    agentVoice.step(aRaw, h)

    let rimAlpha = 1 - exp(-h / 0.18)
    rimUserTint += (wispSmoothstep(0.02, 0.30, userVoice.level) - rimUserTint) * rimAlpha
    rimAgentTint += (wispSmoothstep(0.02, 0.30, agentVoice.level) - rimAgentTint) * rimAlpha

    power.tick(h, state, restScale: tuning.restScale)
    choreo.tick(h, workingRunning)
    attentive.tick(h, user: user, agent: agent, listening: state == .listening)
    fidget.tick(h, thinking: state == .thinking)
    let (offset, weight) = fidget.ponderGaze
    gaze.setPonder(offset, weight)
    idle.tick(h, user: user, sleeping: state == .sleeping)
    gaze.tick(h)
    let gazeMix = gaze.frame(tuning).mix
    let speech = wispSmoothstep(0.03, 0.22, userVoice.level + agentVoice.level)
    let duckGoal = wispClamp(max(0.80 * gazeMix, 0.55 * speech), 0, 1)
    duck += (duckGoal - duck) * (1 - exp(-h / 0.16))

    let gate = mix.activeGate
    userTrace.tick(userVoice, gate: gate, motionSpeed: 1, phosphor: tuning.phosphor, response: tuning.response, h)
    agentTrace.tick(agentVoice, gate: gate, motionSpeed: 1, phosphor: tuning.phosphor, response: tuning.response, h)

    let runGoal: Float = state == .thinking && workingRunning ? 1 : 0
    runningTint += (runGoal - runningTint) * (1 - exp(-h / 0.18))
    let (goalBase, goalCore) = WispModeMix.palette(state, running: runningTint)
    let w = WispOrb.tau / 0.34
    let decay = exp(-w * h)
    let yb = tintBase - goalBase, cb = tintBaseVel + w * yb
    tintBase = goalBase + (yb + cb * h) * decay
    tintBaseVel = (tintBaseVel - w * cb * h) * decay
    let yc = tintCore - goalCore, cc = tintCoreVel + w * yc
    tintCore = goalCore + (yc + cc * h) * decay
    tintCoreVel = (tintCoreVel - w * cc * h) * decay

    timeAcc += Double(h)
    stateElapsed += h
    if state == .connecting { ignition = wispSmoothstep(0, 1.6, stateElapsed) }
    let spin = WispOrb.cometRevPerSec * (0.45 + 0.55 * ignition)
    cometAngle = wispEuclid(cometAngle + h * WispOrb.tau * spin, WispOrb.tau)

    if pourActive {
      pourProgress += h / 0.46
      if pourProgress >= 1 {
        pourProgress = 1
        pourActive = false
      }
    }

    let carry = coupling.tick(
      h, mode: tuning.coupling, state: state, workingRunning: workingRunning, toolSeq: toolStepSeq,
      user: userVoice, agent: agentVoice, userAmp: userTrace.amplitude
    )

    swirlVelocity *= exp(-h / 0.42)
    let glowGoal = rawAmbientGlowBase(tuning)
    ambientGlowBase += (glowGoal - ambientGlowBase) * (1 - exp(-h / 0.18))

    let drift = 0.30 * mix.sleep + 0.88 * (1 - mix.sleep)
    let voice = (userVoice.level + agentVoice.level) * tuning.response
    let pushTau: Float = voice > voicePush ? 0.14 : 0.45
    voicePush += (voice - voicePush) * (1 - exp(-h / pushTau))
    let thinkDrive = 0.36 * mix.think
    let voiceDrive = voice + (voicePush - voice) * mix.think
    let stillness = 1 - 0.8 * mix.muted
    let dPhase = (drift + voiceDrive + thinkDrive + swirlVelocity * 0.42 + carry) * stillness
    phaseAcc += Double(h * dPhase)
  }

  // MARK: Frame

  /// `render_rgba`'s frame assembly: consumes the time since the last frame
  /// for the phosphor fall-off and returns the uniforms both shaders read.
  mutating func frame(_ tuning: WispOrbTuning, view: WispOrbPlacement) -> WispOrbUniforms {
    let dt = wispClamp(renderDt, 0, 0.25)
    renderDt = 0
    let fastTau = max(0.045 + 0.04 * tuning.phosphor, 0.015)
    let slowTau = max(0.14 + 0.58 * tuning.phosphor, 0.05)
    let trail = wispClamp(0.18 + 0.34 * tuning.phosphor, 0, 0.72)
    let still = reduceMotion || dt <= 0
    let fastFall: Float = still ? 0 : exp(-dt / fastTau)
    let slowFall: Float = still ? 0 : exp(-dt / slowTau)

    let p = power.frame(reduceMotion: reduceMotion)
    let coupled = !reduceMotion
    let g = gaze.frame(tuning)
    let choreoActive = coupled && mix.think > 2e-3
    let att = attentive.frame(gazeMix: g.mix, reduceMotion: reduceMotion)
    let fid = fidget.frame(reduceMotion: reduceMotion)
    let idl = idle.frame(weight: mix.sleep, reduceMotion: reduceMotion)

    var u = WispOrbUniforms()
    let radius = max(tuning.diameter * 0.5 * p.x * (1 - 0.045 * g.mix), 4)
    let cols = Float(tuning.columns)
    let maxNormR = max(1 - 0.85 / radius, 0)
    u.grid = [cols, tuning.dotPitch, radius, maxNormR * maxNormR]
    u.clock = [Float(timeAcc.truncatingRemainder(dividingBy: 3600)), Float(phaseAcc.truncatingRemainder(dividingBy: Double(WispOrb.tau) * 512)), cometAngle, ignition]
    u.levels = [userVoice.level, agentVoice.level, userVoice.kick, agentVoice.kick]
    u.mixA = [mix.sleep, mix.comet, mix.think, 0]
    u.mixB = [mix.confirm, mix.muted, 0, 0]
    u.tintBase = SIMD4(tintBase, reduceMotion ? 1 : 0)
    u.tintCore = SIMD4(tintCore, pourActive ? pourProgress : -1)
    u.phosphor = [fastFall, slowFall, trail, wispClamp(duck, 0, 1)]
    u.tuneA = [tuning.contrast, tuning.brightness, tuning.response, tuning.interference]
    u.tuneB = [tuning.dotSize, tuning.glow, userTrace.phases[0] - agentTrace.phases[0], tuning.diameter]
    u.power = p
    u.rim = [rimUserTint, rimAgentTint, 0, 0]

    u.gazeA = [g.mix, g.warp, g.blend, g.pupilR]
    u.gazeB = [g.irisW, g.pupilWell, g.bright, g.limb]
    u.gazeAxis = SIMD4(g.axis, g.clock)
    u.gazeE1 = SIMD4(g.e1, 0)
    u.gazeE2 = SIMD4(g.e2, 0)
    u.gazeDir = [g.toward.x, g.toward.y, g.limbDir.x, g.limbDir.y]

    if coupled {
      let c = coupling
      let userAmp = max(userTrace.amplitude, 0), agentAmp = max(agentTrace.amplitude, 0)
      let liftU = max(c.memoryU - userAmp, 0) * wispClamp(c.holdGate.x, 0, 1)
      let unwindA = max(0.28 * min(c.release, 1) - agentAmp, 0) * wispClamp(c.speakGate.x, 0, 1)
      u.couplingA = [1, tuning.coupling == .voiceCarry ? 1 : 0, c.twist.x, c.spin]
      u.couplingB = [c.pushU.x, c.pushA.x, c.radU, c.radA]
      u.couplingC = [liftU * tuning.response * 0.88, unwindA * tuning.response * 0.72, c.runningMix, c.open.x]
      u.couplingTilt = [c.tiltU[0].x, c.tiltU[1].x, c.tiltA[0].x, c.tiltA[1].x]
      u.couplingBand = [c.bandU.x, c.bandA.x, c.bandPhaseU, c.bandPhaseA]
      u.toolPulse0 = SIMD4(c.pulses[0].axis, c.pulses[0].age * 2.35)
      u.toolPulse1 = SIMD4(c.pulses[1].axis, c.pulses[1].age * 2.35)
      u.toolPulseEnv = [c.pulses[0].env, c.pulses[1].env, 0, 0]
    } else {
      u.couplingC = [0, 0, 0, 1]
      u.toolPulse0 = [0, 0, 1, 0]
      u.toolPulse1 = [0, 0, 1, 0]
    }

    if choreoActive {
      let w = choreo.weights
      u.choreoA = [1, w.x, w.y, w.z]
      u.choreoB = [w.w, choreo.relayPhase, choreo.orbitPhases[0], choreo.orbitPhases[1]]
      u.choreoC = [choreo.sparkPhases[0], choreo.sparkPhases[1], choreo.sparkPhases[2], 0]
      u.choreoD = [choreo.ringPhases[0], choreo.ringPhases[1], 0, 0]
      let bases = choreo.rings + choreo.scanOrbits + choreo.meridians
      withUnsafeMutableBytes(of: &u.circles) { raw in
        let out = raw.bindMemory(to: SIMD4<Float>.self)
        for (i, b) in bases.enumerated() {
          out[3 * i] = SIMD4(b.normal, 0)
          out[3 * i + 1] = SIMD4(b.e1, 0)
          out[3 * i + 2] = SIMD4(b.e2, 0)
        }
      }
    } else {
      u.choreoA = [0, 1, 0, 0]
    }

    (u.attentiveA, u.attentiveB, u.attentiveC) = att
    (u.fidgetA, u.fidgetB, u.fidgetC) = fid
    (u.idleA, u.idleB) = idl

    let glowSource = initialized ? ambientGlowBase : rawAmbientGlowBase(tuning)
    let ambient = glowSource * tuning.glow * (1 - 0.85 * mix.muted)
    let ptPerPx = 1 / view.pixelsPerPoint
    let aa = max(0.78 * ptPerPx, 1e-4)
    let maxHaloR = 2 * 0.42 * tuning.dotPitch * (tuning.dotSize / 0.78)
    u.view = [view.center.x, view.center.y, view.pixelsPerPoint, aa]
    u.glow = [0.17 * wispClamp(ambient, 0, 1.2), max(radius * (0.82 + 0.35 * min(ambient, 1)), 1e-3), (maxHaloR + aa) / tuning.dotPitch, 2.8 * p.x]
    return u
  }
}

/// Where the orb sits in the drawable: its centre in pixels and how many
/// pixels one of Wisp's points spans.
nonisolated struct WispOrbPlacement: Equatable {
  var center: SIMD2<Float>
  var pixelsPerPoint: Float
}

/// One frame for `WispOrb.metal` (same layout, every field a `float4`).
nonisolated struct WispOrbUniforms {
  /// Columns, pitch (pt), lens radius (pt), max normalised r².
  var grid = SIMD4<Float>.zero
  /// Time, phase, comet angle, ignition.
  var clock = SIMD4<Float>.zero
  /// User and agent level, then kick.
  var levels = SIMD4<Float>.zero
  /// Sleep, comet, think, think swirl.
  var mixA = SIMD4<Float>.zero
  /// Confirm, muted, then two unused.
  var mixB = SIMD4<Float>.zero
  /// Tint base, Reduce Motion.
  var tintBase = SIMD4<Float>.zero
  /// Tint core, pour progress (-1 when not pouring).
  var tintCore = SIMD4<Float>.zero
  /// Fast and slow fall, trail mix, band duck.
  var phosphor = SIMD4<Float>.zero
  /// Contrast, brightness, response, interference.
  var tuneA = SIMD4<Float>.zero
  /// Dot size, glow, phase difference of the voices' first harmonics, diameter.
  var tuneB = SIMD4<Float>.zero
  /// Scale, wake age, sleep age, cool ember.
  var power = SIMD4<Float>.zero
  /// Rim user and agent tint.
  var rim = SIMD4<Float>.zero
  var gazeA = SIMD4<Float>.zero
  var gazeB = SIMD4<Float>.zero
  var gazeAxis = SIMD4<Float>(0, 0, 1, 0)
  var gazeE1 = SIMD4<Float>(1, 0, 0, 0)
  var gazeE2 = SIMD4<Float>(0, 1, 0, 0)
  var gazeDir = SIMD4<Float>(1, 0, 0, -1)
  /// Active, mode (0 Harmonic Twist, 1 Voice Carry), twist, spin.
  var couplingA = SIMD4<Float>.zero
  var couplingB = SIMD4<Float>.zero
  /// Lift u, lift a, running, open.
  var couplingC = SIMD4<Float>.zero
  var couplingTilt = SIMD4<Float>.zero
  var couplingBand = SIMD4<Float>.zero
  /// Axis and front of the two tool pulses, then their envelopes.
  var toolPulse0 = SIMD4<Float>.zero
  var toolPulse1 = SIMD4<Float>.zero
  var toolPulseEnv = SIMD4<Float>.zero
  /// Active, delegate, reason, scan weights.
  var choreoA = SIMD4<Float>.zero
  /// Spark weight, relay phase, orbit phases.
  var choreoB = SIMD4<Float>.zero
  var choreoC = SIMD4<Float>.zero
  var choreoD = SIMD4<Float>.zero
  /// Two rings, two scan orbits, three meridians: (normal, e1, e2) each.
  var circles: (
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
  ) = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)
  var attentiveA = SIMD4<Float>.zero
  var attentiveB = SIMD4<Float>.zero
  var attentiveC = SIMD4<Float>(0, 1, 0, 1)
  var fidgetA = SIMD4<Float>.zero
  var fidgetB = SIMD4<Float>.zero
  var fidgetC = SIMD4<Float>.zero
  var idleA = SIMD4<Float>.zero
  var idleB = SIMD4<Float>(0, 1, 0, 1)
  /// Centre (px), pixels per point, anti-alias width (pt).
  var view = SIMD4<Float>.zero
  /// Glow strength, glow reach (pt), dot search reach (cells), shadow drop (pt).
  var glow = SIMD4<Float>.zero
  /// The glass a grown orb feathers into (px: min x, y, max x, y).
  var clipRect = SIMD4<Float>.zero
  /// Its corner and feather (px; corner -1 for none), and the bottom the
  /// dots fade out above, over how many pixels.
  var clipShape = SIMD4<Float>(-1, 0, 1e9, 1)
}
