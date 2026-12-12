import Foundation
import simd

// The pieces `WispOrbSim` steps at 240 Hz: a one-for-one port of Wisp's
// `wisp-orb` crate (voice.rs, mode.rs, power.rs, coupling.rs, choreo.rs).
// Names and constants follow the Rust so the two can be read side by side.

nonisolated enum WispOrb {
  static let step: Float = 1.0 / 240.0
  static let history = 512
  static let attackSecs: Float = 0.035
  static let releaseSecs: Float = 0.095
  static let kickOmega: Float = 2 * .pi * 1.3
  static let kickZeta: Float = 0.22
  static let cometRevPerSec: Float = 1.1
  static let breathPeriod: Float = 5.5
  static let speeds: [Float] = [0.8, 1.25, 1.85, 2.6]
  static let base: [Float] = [0.55, 0.42, 0.30, 0.20]
  static let userSeeds: [Float] = [0.15, 1.72, 3.31, 4.64]
  static let agentSeeds: [Float] = [2.42, 0.63, 5.12, 1.91]
  /// Clear margin (points) around the diameter for the shadow, glow and rim.
  static let bleed: Float = 10
  static let tau: Float = 2 * .pi
}

/// Wisp's `OrbState`, without the two the phone never shows (Pulsing's beacon
/// rings and Error's red wash).
nonisolated enum WispOrbState: Equatable, Sendable {
  case sleeping, connecting, listening, speaking, bothSpeaking, thinking, confirming

  var isRest: Bool { self == .sleeping }
}

/// How the dot sphere hands motion from one state to the next. Wisp ships
/// Harmonic Twist; Voice Carry is the other coupled medium.
nonisolated enum WispOrbCoupling: String, TunableChoice {
  case harmonicTwist
  case voiceCarry
}

/// Thinking's running-tool look (`ToolChoreoKind`).
nonisolated enum WispOrbChoreo: Equatable, Sendable {
  case reasoning, scan, spark

  private static let scanWords: Set<String> = [
    "read", "reading", "grep", "glob", "look", "looking", "search", "searching", "context", "find",
    "websearch", "webfetch", "fetch", "fetching", "inspect", "inspecting", "scan", "scanning",
    "check", "checking", "snapshot", "snapshotting", "list", "listing", "browse", "browsing",
    "doctor", "xray",
  ]
  private static let sparkWords: Set<String> = [
    "edit", "editing", "write", "writing", "run", "running", "click", "clicking", "move", "moving",
    "bash", "shell", "computer", "act", "acting", "choose", "execute", "executing", "spotlight",
    "spotlighting", "guide", "guiding", "patch", "patching", "control", "controlling", "update",
    "updating", "type", "typing", "press", "pressing", "scroll", "scrolling", "drag", "dragging",
    "mac", "seer",
  ]
  private static let reasoningWords: Set<String> = [
    "thinking", "think", "delegating", "delegate", "subagent", "researching", "research", "asking",
    "planning", "reasoning", "pondering", "task", "agent", "sessions", "say", "confirm",
  ]

  /// `classify_orb_tool_choreo`: the first keyword token in the tool name wins.
  static func classify(_ tool: String?) -> Self {
    guard let raw = tool?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return .reasoning }
    let tokens = raw.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
    for token in tokens {
      let word = token.lowercased()
      if scanWords.contains(word) { return .scan }
      if sparkWords.contains(word) { return .spark }
      if reasoningWords.contains(word) { return .reasoning }
    }
    return .reasoning
  }
}

@inline(__always) nonisolated func wispSmoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
  let t = min(max((x - a) / (b - a), 0), 1)
  return t * t * (3 - 2 * t)
}

@inline(__always) nonisolated func wispMix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
  a + (b - a) * min(max(t, 0), 1)
}

@inline(__always) nonisolated func wispClamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
  min(max(v, lo), hi)
}

@inline(__always) nonisolated func wispEuclid(_ v: Float, _ m: Float) -> Float {
  let r = fmodf(v, m)
  return r < 0 ? r + m : r
}

/// Critically damped spring (ζ = 1), integrated analytically.
nonisolated struct WispSpring: Equatable {
  var x: Float = 0
  var v: Float = 0

  static func at(_ x: Float) -> Self { Self(x: x, v: 0) }

  /// Steps toward `target` with visual `duration` seconds (ω = 2π / duration).
  mutating func settle(_ target: Float, _ duration: Float, _ h: Float) {
    let w = WispOrb.tau / max(duration, 1e-3)
    let y = x - target
    let c = v + w * y
    let decay = exp(-w * h)
    x = target + (y + c * h) * decay
    v = (v - w * c * h) * decay
  }
}

// MARK: Voice

/// 35 ms attack / 95 ms release envelope, onset kick and band follower.
nonisolated struct WispVoiceChannel {
  var level: Float = 0
  var reservoir: Float = 0
  var energy: Float = 0
  var kick: Float = 0
  var kickVelocity: Float = 0
  var band: Float = 0

  mutating func setStill(_ rawInput: Float) {
    let lvl = rawInput.isFinite ? wispClamp(rawInput, 0, 1) : 0
    level = lvl
    reservoir = 1.75 * lvl * lvl * 1.8
    energy = 1 - exp(-reservoir * 1.45)
    kick = 0
    kickVelocity = 0
    band = lvl
  }

  mutating func step(_ rawInput: Float, _ h: Float) {
    let raw = rawInput.isFinite ? wispClamp(rawInput, 0, 1) : 0
    let previous = level
    let tau = raw > level ? WispOrb.attackSecs : WispOrb.releaseSecs
    level += (raw - level) * (1 - exp(-h / tau))
    let rise = max((level - previous) / h, 0)
    reservoir = max(reservoir + (1.75 * level * level - reservoir / 1.8) * h, 0)
    energy = 1 - exp(-reservoir * 1.45)
    let w = WispOrb.kickOmega, z = WispOrb.kickZeta
    kickVelocity += (-w * w * kick - 2 * z * w * kickVelocity + 15 * rise + 2.2 * level) * h
    kick = wispClamp(kick + kickVelocity * h, -1.5, 2.5)
    let bandTau: Float = raw > band ? 0.025 : 0.14
    band += (raw - band) * (1 - exp(-h / bandTau))
  }
}

/// The 512-sample delayed wave history a voice leaves across the lens.
/// Only channels 0 (amplitude) and 1 (first harmonic) are ever read.
nonisolated struct WispWaveTrace {
  var envelope: Float = 0
  var amplitude: Float = 0
  var amplitudeVelocity: Float = 0
  var glowFast: Float = 0
  var glowSpring: Float = 0
  var glowSpringVelocity: Float = 0
  var glowSlow: Float = 0
  var glow: Float = 0
  var phases: [Float]
  /// (amplitude, first harmonic) per step, ring buffer.
  private(set) var history: [SIMD2<Float>]
  private(set) var head = 0

  init(seeds: [Float]) {
    phases = seeds
    history = Array(repeating: .zero, count: WispOrb.history)
  }

  private static func slot(_ voice: WispVoiceChannel, amplitude: Float, gate: Float) -> SIMD2<Float> {
    let emphasis = 0.35 + 0.65 * min(voice.band / (voice.band + 0.06), 2)
    let amp = max(amplitude, 0) * gate
    return SIMD2(amp, amp * WispOrb.base[0] * emphasis)
  }

  mutating func setStill(_ voice: WispVoiceChannel, gate: Float, seeds: [Float]) {
    envelope = voice.level
    amplitude = voice.level
    amplitudeVelocity = 0
    glowFast = voice.level
    glowSpring = voice.level
    glowSpringVelocity = 0
    glowSlow = voice.level
    let swell = 0.8 * max(glowSpring - 0.22, 0)
    glow = min(swell + 0.42 * glowSlow + 0.22 * voice.energy, 1.25) * gate
    phases = seeds
    let s = Self.slot(voice, amplitude: amplitude, gate: gate)
    for i in history.indices { history[i] = s }
    head = 0
  }

  mutating func tick(_ voice: WispVoiceChannel, gate: Float, motionSpeed: Float, phosphor: Float, response: Float, _ h: Float) {
    func follow(_ value: inout Float, _ target: Float, _ rise: Float, _ fall: Float) {
      let tau = target > value ? rise : fall
      value += (target - value) * (1 - exp(-h / tau))
    }
    let release = wispClamp(0.06 + 0.12 * phosphor, 0.05, 0.30)
    follow(&envelope, voice.level, 0.022, release)
    let w = WispOrb.tau * wispClamp(response, 0.5, 6), z: Float = 0.52
    amplitudeVelocity += (-w * w * (amplitude - envelope) - 2 * z * w * amplitudeVelocity) * h
    amplitude += amplitudeVelocity * h

    follow(&glowFast, voice.level, 0.045, 0.13)
    let gw = WispOrb.tau * 3.6, gz: Float = 0.5
    glowSpringVelocity += (-gw * gw * (glowSpring - glowFast) - 2 * gz * gw * glowSpringVelocity) * h
    glowSpring += glowSpringVelocity * h
    follow(&glowSlow, voice.level, 0.15, 0.70)

    let swell = 0.8 * max(glowSpring - 0.22, 0) + 0.05 * max(voice.kick, -0.5)
    glow = min(max(swell, 0) + 0.42 * glowSlow + 0.22 * voice.energy, 1.25) * gate

    let go = 0.6 + 1.1 * min(envelope * 1.6, 1)
    for i in 0..<4 {
      phases[i] = wispEuclid(phases[i] + h * WispOrb.tau * WispOrb.speeds[i] * go * motionSpeed, WispOrb.tau)
    }
    history[head] = Self.slot(voice, amplitude: amplitude, gate: gate)
    head = (head + 1) % WispOrb.history
  }

  /// The step `i` steps before the newest, so `past(delay)` on the GPU is a
  /// lerp between `i = delay / STEP` and `i + 1`.
  func newest(_ i: Int) -> SIMD2<Float> {
    let n = WispOrb.history
    return history[(head + 2 * n - 1 - i) % n]
  }
}

// MARK: Mode

nonisolated struct WispModeMix {
  var sleep: Float = 0
  var comet: Float = 0
  var think: Float = 0
  var confirm: Float = 0
  var live: Float = 0
  var muted: Float = 0
  var uGain: Float = 0
  var aGain: Float = 0
  var vel = [Float](repeating: 0, count: 8)

  static func gains(_ state: WispOrbState) -> (Float, Float) {
    switch state {
    case .sleeping: (0.38, 0.08)
    case .connecting: (0.25, 0.25)
    case .listening: (1.0, 0.35)
    case .speaking: (0.35, 1.0)
    case .bothSpeaking: (1.0, 1.0)
    case .thinking: (0.30, 0.20)
    case .confirming: (0.35, 0.20)
    }
  }

  static func target(_ state: WispOrbState, muted: Bool) -> Self {
    let (u, a) = gains(state)
    var m = Self()
    m.sleep = state == .sleeping ? 1 : 0
    m.comet = state == .connecting ? 1 : 0
    m.think = state == .thinking ? 1 : 0
    m.confirm = state == .confirming ? 1 : 0
    m.live = [.listening, .speaking, .bothSpeaking, .thinking, .confirming].contains(state) ? 1 : 0
    m.muted = muted ? 1 : 0
    m.uGain = u
    m.aGain = a
    return m
  }

  mutating func follow(_ target: Self, reduceMotion: Bool, _ h: Float) {
    if reduceMotion {
      vel = [Float](repeating: 0, count: 10)
      muted = target.muted
      func ease(_ v: inout Float, _ goal: Float) {
        v += (goal - v) * (1 - exp(-h / 0.055))
        if abs(v - goal) < 5e-4 { v = goal }
      }
      ease(&sleep, target.sleep)
      ease(&comet, target.comet)
      ease(&think, target.think)
      ease(&confirm, target.confirm)
      ease(&live, target.live)
      ease(&uGain, target.uGain)
      ease(&aGain, target.aGain)
      return
    }
    func spring(_ val: inout Float, _ i: Int, _ goal: Float, _ dur: Float) {
      var s = WispSpring(x: val, v: vel[i])
      s.settle(goal, dur, h)
      if abs(s.x - goal) < 5e-4, abs(s.v) < 2e-3 {
        val = goal
        vel[i] = 0
      } else {
        val = s.x
        vel[i] = s.v
      }
    }
    spring(&sleep, 0, target.sleep, 0.38)
    spring(&comet, 1, target.comet, 0.34)
    spring(&think, 2, target.think, 0.34)
    spring(&confirm, 3, target.confirm, 0.30)
    spring(&muted, 4, target.muted, 0.30)
    spring(&live, 5, target.live, 0.36)
    spring(&uGain, 6, target.uGain, 0.32)
    spring(&aGain, 7, target.aGain, 0.32)
  }

  var activeGate: Float { wispClamp(0.25 + 0.75 * live, 0, 1) }

  func effectiveInputs(_ state: WispOrbState, user: Float, agent: Float, reduceMotion: Bool) -> (Float, Float) {
    if reduceMotion {
      switch state {
      case .listening: return (0.36, 0)
      case .speaking: return (0, 0.42)
      case .bothSpeaking: return (0.38, 0.40)
      default: return (0, 0)
      }
    }
    return (user * uGain, agent * aGain)
  }

  /// `state_palette` with split thinking (every coupled medium).
  static func palette(_ state: WispOrbState, running: Float) -> (SIMD3<Float>, SIMD3<Float>) {
    switch state {
    case .sleeping: (SIMD3(0.52, 0.70, 0.65), SIMD3(0.84, 0.93, 0.90))
    case .connecting: (SIMD3(0.56, 0.85, 0.95), SIMD3(0.93, 0.98, 1.00))
    case .listening: (SIMD3(0.64, 0.90, 0.96), SIMD3(0.97, 0.99, 1.00))
    case .thinking:
      (wispMix3(SIMD3(0.55, 0.72, 0.98), SIMD3(0.66, 0.54, 0.98), running),
       wispMix3(SIMD3(0.93, 0.96, 1.00), SIMD3(0.94, 0.89, 1.00), running))
    case .speaking: (SIMD3(0.44, 0.91, 0.68), SIMD3(0.99, 0.93, 0.72))
    case .bothSpeaking: (SIMD3(0.56, 0.92, 0.82), SIMD3(0.99, 0.96, 0.82))
    case .confirming: (SIMD3(0.96, 0.35, 0.28), SIMD3(1.00, 0.78, 0.60))
    }
  }
}

// MARK: Power

/// Wake bloom and hang-up contraction of the sphere inside the fixed lattice.
nonisolated struct WispPowerSim {
  static let anticipate: Float = 0.035
  static let gatherDip: Float = 0.038
  static let gatherDuration: Float = 0.042
  static let wakeSpring: Float = 0.36
  static let sleepSpring: Float = 0.42
  static let wakeWave: Float = 0.52
  static let sleepWave: Float = 0.68

  var scale = WispSpring.at(0.76)
  var gatherFrom: Float = 0.76
  var wakeAge: Float?
  var sleepAge: Float?
  var coolEmber: Float = 0

  static func targetScale(_ state: WispOrbState, restScale: Float) -> Float {
    state.isRest ? wispClamp(restScale, 0.55, 1) : 1
  }

  mutating func snap(_ state: WispOrbState, restScale: Float) {
    let target = Self.targetScale(state, restScale: restScale)
    scale = .at(target)
    gatherFrom = target
    wakeAge = nil
    sleepAge = nil
    coolEmber = 0
  }

  /// Returns a forward angular-velocity impulse for the swirl.
  mutating func onStateChange(from prev: WispOrbState, to next: WispOrbState, maxEnergy: Float, restScale: Float) -> Float {
    if prev.isRest, !next.isRest {
      gatherFrom = scale.x
      wakeAge = 0
      return 2.35
    }
    if !prev.isRest, next.isRest {
      sleepAge = 0
      coolEmber = min(max(coolEmber, 0.40 + 0.36 * wispClamp(maxEnergy, 0, 1)), 0.84)
    }
    return 0
  }

  mutating func kick(_ v: Float) { scale.v = min(scale.v + v, 1.4) }

  mutating func tick(_ h: Float, _ state: WispOrbState, restScale: Float) {
    let restTarget = Self.targetScale(state, restScale: restScale)
    if var age = wakeAge {
      age += h
      if age < Self.anticipate {
        scale.settle(max(gatherFrom - Self.gatherDip, 0.5), Self.gatherDuration, h)
      } else {
        scale.settle(1, Self.wakeSpring, h)
      }
      wakeAge = age >= Self.wakeWave && abs(scale.x - 1) < 8e-4 ? nil : age
    } else {
      scale.settle(restTarget, state.isRest ? Self.sleepSpring : Self.wakeSpring, h)
    }
    if var age = sleepAge {
      age += h
      sleepAge = age >= Self.sleepWave ? nil : age
    }
    if coolEmber > 0 {
      coolEmber *= exp(-h / 0.22)
      if coolEmber < 1e-3 { coolEmber = 0 }
    }
  }

  /// (scale, wake age, sleep age, cool ember); ages are -1 when idle.
  func frame(reduceMotion: Bool) -> SIMD4<Float> {
    let s = wispClamp(scale.x, 0.5, 1.08)
    if reduceMotion { return SIMD4(s, -1, -1, 0) }
    return SIMD4(s, wakeAge ?? -1, sleepAge ?? -1, coolEmber)
  }

  /// `PowerFrame::ambient_boost`.
  static func ambientBoost(_ f: SIMD4<Float>) -> Float {
    var wake: Float = 0
    if f.y >= anticipate {
      let t = f.y - anticipate
      wake = 0.28 * wispSmoothstep(0, 0.09, t) * (1 - wispSmoothstep(0.18, 0.46, t))
    }
    let sleepRise = f.z >= 0 ? wispSmoothstep(0, 0.08, f.z) : 1
    return wake + 0.22 * f.w * sleepRise
  }
}

// MARK: Coupling

nonisolated struct WispToolPulse {
  static let life: Float = 0.78
  static let dead = WispToolPulse(axis: SIMD3(0, 0, 1), age: life, strength: 0)

  var axis: SIMD3<Float>
  var age: Float
  var strength: Float

  var env: Float {
    guard strength > 0, age < Self.life else { return 0 }
    return strength * wispSmoothstep(0, 0.06, age) * (1 - wispSmoothstep(0.26 * Self.life, Self.life, age))
  }
}

/// The shared wave medium (`CouplingSim`), Voice Carry and Harmonic Twist.
nonisolated struct WispCouplingSim {
  static let golden: Float = 2.399_963
  static let cadence: Float = 1.35
  static let kitDir = SIMD2<Float>(-0.94, -0.34)
  static let wispDir = SIMD2<Float>(0.94, 0.30)

  var momentum: Float = 0
  var release: Float = 0
  var speakGate = WispSpring()
  var carry = WispSpring()
  var twist = WispSpring()
  var spin: Float = 0
  var pushU = WispSpring()
  var pushA = WispSpring()
  var radU: Float = 0
  var radA: Float = 0
  var memoryU: Float = 0
  var holdGate = WispSpring()
  var running = WispSpring()
  var tiltU = [WispSpring(), WispSpring()]
  var tiltA = [WispSpring(), WispSpring()]
  var open = WispSpring.at(1)
  var bandU = WispSpring()
  var bandA = WispSpring()
  var bandPhaseU: Float = 0
  var bandPhaseA: Float = 0
  var precess: Float = 0
  var wasThinking = false
  var wasRunning = false
  var seenToolSeq: UInt32 = 0
  var cadenceClock: Float = 0
  var pulseSeq: UInt32 = 0
  var pulses = [WispToolPulse.dead, WispToolPulse.dead]

  private mutating func fire(_ axis: SIMD3<Float>, _ strength: Float) {
    let slot = pulses[0].env <= pulses[1].env ? 0 : 1
    pulses[slot] = WispToolPulse(axis: axis, age: 0, strength: strength)
    cadenceClock = 0
  }

  private mutating func tickCadence(_ h: Float, thinking: Bool, workingRunning: Bool, toolSeq: UInt32) {
    let activeRun = thinking && workingRunning
    running.settle(activeRun ? 1 : 0, 0.38, h)
    for i in 0..<2 { pulses[i].age = min(pulses[i].age + h, WispToolPulse.life) }
    if activeRun, !wasRunning {
      fire(SIMD3(0, 0, 1), 0.78)
    } else if activeRun, toolSeq != seenToolSeq {
      pulseSeq &+= 1
      let a = Float(pulseSeq) * Self.golden
      fire(SIMD3(0.24 * cos(a), 0.24 * sin(a), 0.970_773), 0.66)
    } else if activeRun {
      cadenceClock += h
      if cadenceClock >= Self.cadence {
        pulseSeq &+= 1
        let a = Float(pulseSeq) * Self.golden
        fire(SIMD3(0.18 * cos(a), 0.18 * sin(a), 0.983_667), 0.38)
      }
    } else {
      cadenceClock = 0
    }
    wasRunning = activeRun
    seenToolSeq = toolSeq
  }

  /// One fixed step; returns the extra forward phase velocity.
  mutating func tick(
    _ h: Float, mode: WispOrbCoupling, state: WispOrbState, workingRunning: Bool, toolSeq: UInt32,
    user: WispVoiceChannel, agent: WispVoiceChannel, userAmp: Float
  ) -> Float {
    let listening = state == .listening || state == .bothSpeaking
    let thinking = state == .thinking
    let speaking = state == .speaking || state == .bothSpeaking
    tickCadence(h, thinking: thinking, workingRunning: workingRunning, toolSeq: toolSeq)

    let du = min(user.energy + 0.22 * max(user.kick, 0), 1.4)
    let da = min(agent.energy + 0.22 * max(agent.kick, 0), 1.4)
    let charge: Float = listening ? 1.5 * du : thinking ? 0.22 : 0
    let tau: Float = thinking ? 3.4 : speaking ? 0.72 : listening ? 2.4 : 1.0
    speakGate.settle(speaking ? 1 : 0, 0.28, h)
    let speakW = wispClamp(speakGate.x, 0, 1)
    release = (momentum / 0.72) * speakW
    momentum = wispClamp(momentum + (charge - momentum / tau) * h, 0, 1.6)
    let stored = min(momentum, 1)
    let run = wispClamp(running.x, 0, 1)

    let amp = max(userAmp, 0)
    let hold: Float = thinking ? (0.22 + 0.14 * stored) * (1 - 0.35 * run) : 0
    let target = max(amp, hold)
    let memTau: Float = target > memoryU ? 0.06 : thinking ? 0.85 : 0.30
    memoryU += (target - memoryU) * (1 - exp(-h / memTau))
    holdGate.settle(thinking ? 1 : 0, 0.28, h)

    let rel = min(release, 1.2)
    switch mode {
    case .voiceCarry:
      let carryGoal: Float =
        thinking ? (0.55 - 0.28 * run) + 0.35 * stored
        : speaking ? 0.18 + 0.58 * rel
        : listening ? 0.26 * stored : 0.20 * stored
      carry.settle(carryGoal, 0.42, h)
      let twistGoal: Float =
        thinking ? (0.66 - 0.22 * run) + 0.36 * stored
        : (listening && !speaking) ? 0.18 * du : 0
      twist.settle(twistGoal, 0.50, h)
      spin = wispEuclid(spin + h * (0.65 + 0.35 * run) * twist.x, WispOrb.tau)
      pushU.settle(thinking ? 0.22 + 0.18 * stored : 0.9 * du, 0.24, h)
      pushA.settle(thinking ? 0.35 * run : da + 0.8 * rel, 0.24, h)
      let thinkURate: Float = thinking ? 1.1 + 0.7 * stored : 0
      let thinkARate: Float = thinking ? 1.3 * run : 0
      radU = wispEuclid(radU + h * (0.9 + 4.5 * du + thinkURate), WispOrb.tau)
      radA = wispEuclid(radA + h * (0.9 + 4.5 * da + 3.0 * rel + thinkARate), WispOrb.tau)
    case .harmonicTwist:
      let carryGoal: Float =
        thinking ? (0.58 - 0.30 * run) + 0.34 * stored
        : speaking ? 0.16 + 0.52 * rel
        : listening ? 0.28 * stored : 0.16 * stored
      carry.settle(carryGoal, 0.42, h)
      tickHarmonicTwist(h, state: state, du: du, da: da, stored: stored, release: rel, run: run)
    }
    wasThinking = thinking
    return carry.x
  }

  private mutating func tickHarmonicTwist(
    _ h: Float, state: WispOrbState, du: Float, da: Float, stored: Float, release: Float, run: Float
  ) {
    let thinking = state == .thinking
    if thinking, !wasThinking {
      let tx = tiltU[0].x, ty = tiltU[1].x
      precess = hypot(tx, ty) > 0.04 ? atan2(ty, tx) : atan2(Self.kitDir.y, Self.kitDir.x)
    }
    var tu = SIMD2<Float>.zero, ta = SIMD2<Float>.zero
    var openGoal: Float = 1, bu: Float = 0, ba: Float = 0, tw: Float = 0
    switch state {
    case .listening:
      tu = Self.kitDir * (0.32 + 0.45 * du)
      ta = tu
      bu = 0.22 + 0.50 * du
      tw = 0.16 * du
    case .thinking:
      let rate = (1.85 - 0.48 * run) + (0.72 - 0.30 * run) * stored
      precess = wispEuclid(precess + h * rate, WispOrb.tau)
      let s = sin(precess), c = cos(precess)
      let cone = 0.44 + 0.12 * run
      tu = SIMD2(cone * c, cone * s)
      let opp = 1 - 1.92 * run
      ta = SIMD2(0.48 * opp * c, 0.48 * opp * s)
      openGoal = 1.22 - 0.28 * run
      bu = 0.56 - 0.10 * run
      ba = 0.14 + 0.36 * run
      tw = (0.68 + 0.26 * stored) * (1 - 0.65 * run)
    case .speaking:
      ta = Self.wispDir * (0.20 + 0.36 * da + 0.14 * release)
      openGoal = 0.84
      ba = 0.32 + 0.50 * da + 0.24 * release
    case .bothSpeaking:
      tu = Self.kitDir * (0.30 + 0.40 * du)
      ta = Self.wispDir * (0.30 + 0.40 * da)
      openGoal = 0.92
      bu = 0.22 + 0.40 * du
      ba = 0.22 + 0.40 * da
      tw = 0.08 * (du + da)
    default:
      break
    }
    for k in 0..<2 {
      tiltU[k].settle(tu[k], 0.52, h)
      tiltA[k].settle(ta[k], 0.52, h)
    }
    open.settle(openGoal, 0.42, h)
    bandU.settle(bu, 0.36, h)
    bandA.settle(ba, 0.36, h)
    twist.settle(tw, 0.44, h)
    spin = wispEuclid(spin + h * 0.55 * twist.x, WispOrb.tau)
    let thinkU: Float = thinking ? 1.35 - 0.40 * run : 0
    let thinkA: Float = thinking ? 0.85 + 0.65 * run : 0
    bandPhaseU = wispEuclid(bandPhaseU + h * (1.2 + 3.0 * du + thinkU), WispOrb.tau)
    bandPhaseA = wispEuclid(bandPhaseA + h * (1.2 + 3.0 * da + 1.6 * release + thinkA), WispOrb.tau)
  }

  var runningMix: Float { wispClamp(running.x, 0, 1) }
}

// MARK: Choreography

nonisolated struct WispCircleBasis {
  var normal = SIMD3<Float>(0, 0, 1)
  var e1 = SIMD3<Float>(1, 0, 0)
  var e2 = SIMD3<Float>(0, 1, 0)

  static func ring(tilt: Float, az: Float) -> Self {
    let st = sin(tilt), ct = cos(tilt), sa = sin(az), ca = cos(az)
    return Self(normal: SIMD3(st * ca, st * sa, ct), e1: SIMD3(-sa, ca, 0), e2: SIMD3(-ct * ca, -ct * sa, st))
  }

  static func meridian(az: Float) -> Self {
    let sa = sin(az), ca = cos(az)
    let rawN = SIMD3<Float>(0.96 * ca, 0.22 * sa, -0.96 * sa)
    let normal = rawN / max(simd_dot(rawN, rawN), 1e-6).squareRoot()
    let proj = -normal.y
    let rawE1 = SIMD3<Float>(-proj * normal.x, -1 - proj * normal.y, -proj * normal.z)
    let e1 = rawE1 / max(simd_dot(rawE1, rawE1), 1e-6).squareRoot()
    let e2 = SIMD3<Float>(
      normal.y * e1.z - normal.z * e1.y,
      normal.z * e1.x - normal.x * e1.z,
      normal.x * e1.y - normal.y * e1.x
    )
    return Self(normal: normal, e1: e1, e2: e2)
  }
}

/// Thinking's Delegating handoff and Reasoning / Scan / Spark crossfade.
nonisolated struct WispChoreoSim {
  static let springSecs: Float = 0.26
  static let relayRate: Float = 3.10
  static let orbitRates: [Float] = [1.85, 1.48]
  static let sparkRates: [Float] = [1.65, 2.05, 2.42]
  static let ringRates: [Float] = [1.28, 0.88]

  var target = WispOrbChoreo.reasoning
  var wDelegate = WispSpring.at(1)
  var wReason = WispSpring.at(0)
  var wScan = WispSpring.at(0)
  var wSpark = WispSpring.at(0)
  var relayPhase: Float = 0
  var orbitPhases: [Float] = [0.40, 3.35]
  var sparkPhases: [Float] = [0.35, 2.45, 4.55]
  var ringPhases: [Float] = [0.20, 1.85]

  private func desired(_ running: Bool) -> SIMD4<Float> {
    if !running, target == .reasoning { return SIMD4(1, 0, 0, 0) }
    switch target {
    case .reasoning: return SIMD4(0, 1, 0, 0)
    case .scan: return SIMD4(0, 0, 1, 0)
    case .spark: return SIMD4(0, 0, 0, 1)
    }
  }

  mutating func snap(_ running: Bool) {
    let g = desired(running)
    wDelegate = .at(g.x)
    wReason = .at(g.y)
    wScan = .at(g.z)
    wSpark = .at(g.w)
  }

  mutating func tick(_ h: Float, _ running: Bool) {
    let g = desired(running)
    wDelegate.settle(g.x, Self.springSecs, h)
    wReason.settle(g.y, Self.springSecs, h)
    wScan.settle(g.z, Self.springSecs, h)
    wSpark.settle(g.w, Self.springSecs, h)
    relayPhase = wispEuclid(relayPhase + h * Self.relayRate, WispOrb.tau)
    for i in 0..<2 { orbitPhases[i] = wispEuclid(orbitPhases[i] + h * Self.orbitRates[i], WispOrb.tau) }
    for i in 0..<3 { sparkPhases[i] = wispEuclid(sparkPhases[i] + h * Self.sparkRates[i], WispOrb.tau) }
    for i in 0..<2 { ringPhases[i] = wispEuclid(ringPhases[i] + h * Self.ringRates[i], WispOrb.tau) }
  }

  /// Normalised weights (delegate, reason, scan, spark).
  var weights: SIMD4<Float> {
    let w = simd_clamp(SIMD4(wDelegate.x, wReason.x, wScan.x, wSpark.x), .zero, SIMD4(repeating: 1))
    return w / max(w.sum(), 1e-4)
  }

  var rings: [WispCircleBasis] {
    [.ring(tilt: 0.92, az: ringPhases[0]), .ring(tilt: 0.96, az: -ringPhases[1] + 1.92)]
  }

  var scanOrbits: [WispCircleBasis] {
    [.ring(tilt: 0.68, az: 0.35 + 0.22 * ringPhases[0]), .ring(tilt: 0.68, az: 2.25 - 0.18 * ringPhases[1])]
  }

  var meridians: [WispCircleBasis] {
    [-0.88, 0.16, 1.06].map { WispCircleBasis.meridian(az: $0 + 0.16 * ringPhases[1]) }
  }
}
