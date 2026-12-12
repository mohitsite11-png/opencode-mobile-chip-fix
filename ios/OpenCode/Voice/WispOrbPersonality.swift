import Foundation
import simd

// Wisp's in-call personality: the ponder gaze (gaze.rs, ponder path only),
// Attentive Presence (attentive.rs), Thinking Fidgets (fidget.rs) and the
// Breathing Ember idle (idle.rs). A one-for-one port; Wisp's window-look,
// cursor and other idle variants have no phone equivalent and are left out.

nonisolated func wispHash01(_ seq: UInt32) -> Float {
  var x = (seq &* 0x9E37_79B9) ^ 0xC2B2_AE35
  x ^= x >> 16
  x = x &* 0x7FEB_352D
  x ^= x >> 15
  return Float(x >> 8) / Float(1 << 24)
}

/// Kit's side of the lens (his ribbon enters from the left).
nonisolated let wispKitLook = SIMD2<Float>(-0.12, -0.04)

// MARK: Gaze

/// The eye the field gathers into while Thinking ponders (`GazeSim`).
nonisolated struct WispGazeSim {
  static let horizonPark: Float = 1.97

  var axis = SIMD3<Float>(0, 0, 1)
  var theta: Float = horizonPark
  var dir = SIMD2<Float>(-0.62, -0.78)
  var mix: Float = 0
  var clock: Float = 0
  var ponderOffset = SIMD2<Float>(-0.24, -0.18)
  var ponderWeight: Float = 0

  mutating func setPonder(_ offset: SIMD2<Float>, _ weight: Float) {
    ponderOffset = offset
    ponderWeight = weight.isFinite ? wispClamp(weight, 0, 1) : 0
  }

  private static func unit2(_ v: SIMD2<Float>) -> SIMD2<Float>? {
    let len = simd_length(v)
    return len.isFinite && len > 1e-3 ? v / len : nil
  }

  private mutating func syncAxis() {
    let d = Self.unit2(dir) ?? SIMD2(0, -1)
    axis = SIMD3(sin(theta) * d.x, sin(theta) * d.y, cos(theta))
  }

  private mutating func applyPonder() {
    theta = wispClamp(simd_length(ponderOffset) * ponderWeight, 0, 1.2)
    dir = Self.unit2(ponderOffset) ?? SIMD2(-0.8, -0.6)
    syncAxis()
    mix = wispClamp(0.68 * ponderWeight, 0, 1)
  }

  private mutating func park() {
    mix = 0
    theta = Self.horizonPark
    axis = SIMD3(0, 0, 1)
  }

  mutating func tick(_ h: Float) {
    if ponderWeight > 1e-4 {
      applyPonder()
      clock = fmodf(clock + h, 600)
    } else {
      park()
    }
  }

  /// Reduce Motion: the eye sits still.
  mutating func snap() {
    if ponderWeight > 1e-4 { applyPonder() } else { park() }
    clock = 0
  }

  var horizonVisibility: Float { 1 - wispSmoothstep(1.36, 1.98, theta) }

  /// `GazeFrame`, Refractive Lens, no live window cue.
  func frame(_ t: WispOrbTuning) -> WispGazeFrame {
    let effMix = mix * horizonVisibility
    guard effMix > 1e-4 || mix > 1e-3 else { return WispGazeFrame() }
    let len = simd_length(axis)
    let a = len.isFinite && len > 1e-5 ? axis / len : SIMD3(0, 0, 1)
    let k = 1 / max(1 + a.z, 1e-4)
    let e1 = SIMD3<Float>(1 - a.x * a.x * k, -a.x * a.y * k, -a.x)
    let e2 = SIMD3<Float>(-a.x * a.y * k, 1 - a.y * a.y * k, -a.y)
    let limbDir = Self.unit2(dir) ?? SIMD2(-0.62, -0.78)
    let d = SIMD3<Float>(limbDir.x, limbDir.y, 0)
    let toward = Self.unit2(SIMD2(simd_dot(d, e1), simd_dot(d, e2))) ?? SIMD2(1, 0)
    let reach = max(t.gazeReachDeg * .pi / 180, 0.05)
    let ringScale = 1 + 0.022 * sin(WispOrb.tau * 5.7 * clock) * sin(WispOrb.tau * 0.8 * clock + 0.6)
    let limbEnv = wispSmoothstep(2.10, reach, theta) * mix * 0.36
    var f = WispGazeFrame()
    f.mix = effMix
    f.warp = effMix * t.gazeBlend
    f.blend = t.gazeBlend
    f.axis = a
    f.e1 = e1
    f.e2 = e2
    f.toward = toward
    f.pupilR = t.pupilSize
    f.irisW = t.irisWidth * ringScale
    f.pupilWell = t.pupilWell
    f.bright = 1 + 0.07 * sin(WispOrb.tau * 3.1 * clock + 1.1)
    f.clock = clock
    f.limb = limbEnv * t.rimGlow
    f.limbDir = limbDir
    return f
  }
}

nonisolated struct WispGazeFrame {
  var mix: Float = 0
  var warp: Float = 0
  var blend: Float = 0
  var axis = SIMD3<Float>(0, 0, 1)
  var e1 = SIMD3<Float>(1, 0, 0)
  var e2 = SIMD3<Float>(0, 1, 0)
  var toward = SIMD2<Float>(1, 0)
  var pupilR: Float = 0.19
  var irisW: Float = 0.22
  var pupilWell: Float = 0
  var bright: Float = 1
  var clock: Float = 0
  var limb: Float = 0
  var limbDir = SIMD2<Float>(0, -1)
}

// MARK: Attentive Presence

/// Quiet open-call pauses (Listening, quiet over 4 s): blinking eyes that
/// glance toward Kit and perk up when he speaks.
nonisolated struct WispAttentiveSim {
  static let delay: Float = 4.0
  static let enterSecs: Float = 0.55
  static let perkDissolveSecs: Float = 0.46
  static let exitSecs: Float = 0.34
  static let perkAttackSecs: Float = 0.22
  static let perkReleaseSecs: Float = 0.58
  static let lookSecs: Float = 0.34

  var quietSecs: Float = 0
  var t: Float = 0
  var mix = WispSpring()
  var perk = WispSpring()
  var look = [WispSpring(), WispSpring()]
  var blinkAge: Float = 1
  var nextBlink: Float = 5.8
  var seq: UInt32 = 0

  mutating func snapInitial(listening: Bool, reduceMotion: Bool) {
    guard listening, !reduceMotion else {
      quietSecs = 0
      mix = .at(0)
      perk = .at(0)
      return
    }
    mix = .at(wispSmoothstep(Self.delay, Self.delay + Self.enterSecs, quietSecs))
    let g = glanceGoal(0)
    look = [.at(g.x), .at(g.y)]
  }

  mutating func resetStill() { self = Self() }
  mutating func onLeaveListening() { quietSecs = 0 }

  private func glanceGoal(_ perk: Float) -> SIMD2<Float> {
    let wander = SIMD2<Float>(0.045 * sin(0.41 * t), 0.026 * sin(0.31 * t + 1.1))
    let base = wispKitLook * 0.65 + wander * (1 - 0.5 * perk)
    return base * (1 - perk) + wispKitLook * perk
  }

  mutating func tick(_ h: Float, user: Float, agent: Float, listening: Bool) {
    let quiet = listening && user <= 0.04 && agent <= 0.03
    let heard = listening && user > 0.04
    quietSecs = quiet ? min(quietSecs + h, 3_600) : 0
    let activeOrCooling = listening || mix.x > 1e-4 || abs(mix.v) > 1e-3 || perk.x > 1e-4
    guard activeOrCooling else {
      t = 0
      blinkAge = 1
      nextBlink = 5.8
      seq = 0
      look = [.at(0), .at(0)]
      return
    }
    t += h
    blinkAge += h
    perk.settle(heard ? 1 : 0, heard ? Self.perkAttackSecs : Self.perkReleaseSecs, h)
    let p = wispClamp(perk.x, 0, 1)
    let want = listening && quietSecs > Self.delay
    mix.settle(want ? 1 : 0, want ? Self.enterSecs : listening ? Self.perkDissolveSecs : Self.exitSecs, h)
    let goal = glanceGoal(p)
    look[0].settle(goal.x, Self.lookSecs, h)
    look[1].settle(goal.y, Self.lookSecs, h)
    if want, t >= nextBlink {
      blinkAge = 0
      seq &+= 1
      nextBlink = t + 3.0 + 2.6 * wispHash01(seq &+ 19)
    }
  }

  private var blink: Float {
    let a = blinkAge
    let closed = a < 0.055 ? a / 0.055 : 1 - (a - 0.055) / 0.115
    return wispSmoothstep(0, 1, closed)
  }

  /// (weight, t, blink, perk), (look x, y), yaw (sin, cos), pitch (sin, cos).
  func frame(gazeMix: Float, reduceMotion: Bool) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
    let off = (SIMD4<Float>.zero, SIMD4<Float>(0, 0, 0, 0), SIMD4<Float>(0, 1, 0, 1))
    guard !reduceMotion else { return off }
    let weight = wispClamp(wispClamp(mix.x, 0, 1) * (1 - wispClamp(gazeMix, 0, 1)), 0, 1)
    guard weight > 1e-3 else { return off }
    let lx = look[0].x, ly = look[1].x
    let yaw = 0.45 * lx + 0.08 * sin(0.23 * t)
    let pitch = -0.38 * ly + 0.06 * sin(0.19 * t + 0.8)
    return (
      SIMD4(weight, t, blink, wispClamp(perk.x, 0, 1)),
      SIMD4(lx, ly, 0, 0),
      SIMD4(sin(yaw), cos(yaw), sin(pitch), cos(pitch))
    )
  }
}

// MARK: Thinking Fidgets

/// Past 5 s of Thinking, 4.2 s beats: ponder gaze, pole bounce, aurora.
nonisolated struct WispFidgetSim {
  static let start: Float = 5.0
  static let beat: Float = 4.2
  static let enterSecs: Float = 0.45
  static let yieldSecs: Float = 0.20
  static let ponderSecs: Float = 0.20
  static let ponderBase = SIMD2<Float>(-0.24, -0.18)

  var thinkingElapsed: Float = 0
  var clock: Float = 0
  var mix = WispSpring()
  var ponder = WispSpring()

  mutating func snapInitial(thinking: Bool, reduceMotion: Bool) {
    guard thinking, !reduceMotion else {
      self = Self()
      return
    }
    let w = wispSmoothstep(Self.start, Self.start + Self.enterSecs, thinkingElapsed)
    clock = max(thinkingElapsed - Self.start, 0)
    mix = .at(w)
    ponder = .at(rawPonderGoal(thinking: thinking) * w)
  }

  mutating func resetStill() { self = Self() }
  mutating func onLeaveThinking() { thinkingElapsed = 0 }

  private var beatAndU: (Int, Float) {
    let cycles = max(clock / Self.beat, 0)
    return (Int(cycles.rounded(.down)) % 3, cycles - cycles.rounded(.down))
  }

  private func rawPonderGoal(thinking: Bool) -> Float {
    guard thinking, thinkingElapsed > Self.start else { return 0 }
    let (beat, u) = beatAndU
    return beat == 0 ? wispSmoothstep(0, 0.18, u) * (1 - wispSmoothstep(0.80, 1, u)) : 0
  }

  mutating func tick(_ h: Float, thinking: Bool) {
    if thinking {
      thinkingElapsed = min(thinkingElapsed + h, 3_600)
      if thinkingElapsed > Self.start {
        clock = thinkingElapsed - Self.start
        mix.settle(1, Self.enterSecs, h)
      } else {
        mix.settle(0, Self.yieldSecs, h)
      }
    } else {
      thinkingElapsed = 0
      mix.settle(0, Self.yieldSecs, h)
      if mix.x > 1e-4 || abs(mix.v) > 1e-3 || ponder.x > 1e-4 {
        clock += h
      } else {
        mix = .at(0)
        clock = 0
      }
    }
    let goal = rawPonderGoal(thinking: thinking) * wispClamp(mix.x, 0, 1)
    ponder.settle(goal, goal > ponder.x ? 0.30 : Self.ponderSecs, h)
  }

  var ponderGaze: (SIMD2<Float>, Float) {
    let w = wispClamp(ponder.x, 0, 1)
    guard w > 1e-4 else { return (Self.ponderBase, 0) }
    let offset = Self.ponderBase + SIMD2(0.032 * sin(1.45 * clock), 0.024 * sin(1.05 * clock + 0.7))
    return (offset, w)
  }

  /// Kind (0 off, 1 bounce, 2 aurora) and envelope, then the beat's shape:
  /// bounce (pos x, y, 1/rx, 1/ry), (vel y, pole y, pole glow, 0);
  /// aurora n1 (xyz, phase), n2.
  func frame(reduceMotion: Bool) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
    let off = (SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero)
    guard !reduceMotion else { return off }
    let m = wispClamp(mix.x, 0, 1)
    guard m > 1e-3 else { return off }
    let (beat, u) = beatAndU
    let env = m * wispSmoothstep(0, 0.16, u) * (1 - wispSmoothstep(0.84, 1, u))
    guard env > 1e-3, beat != 0 else { return off }
    if beat == 1 {
      let phase = WispOrb.tau * 1.5 * u
      let s = sin(phase), c = cos(phase)
      let y = -0.76 * (0.90 * c + 0.10 * cos(3 * phase))
      let x = 0.11 * s
      let speed = abs(s)
      let rx = 0.138 - 0.056 * speed
      let ry = 0.072 + 0.076 * speed
      let contact = pow(1 - speed, 3)
      return (
        SIMD4(1, env, 0, 0),
        SIMD4(x, y, 1 / rx, 1 / ry),
        SIMD4(0.76 * s, c >= 0 ? -0.80 : 0.80, 0.34 * contact, 0)
      )
    }
    let phase = WispOrb.tau * u
    let a1 = 0.42 + 0.28 * sin(phase)
    let a2 = -0.38 + 0.24 * cos(phase + 1.2)
    return (
      SIMD4(2, env, 0, 0),
      SIMD4(0.32 * cos(a1), 0.90, -0.28 * sin(a1), phase),
      SIMD4(-0.36 * sin(a2), 0.88, 0.30 * cos(a2), 0)
    )
  }
}

// MARK: Breathing Ember

/// The sleeping orb's calm tide and drifting ember (`IdleSim`, Breathing Ember).
nonisolated struct WispIdleSim {
  var t: Float = 0
  var perk = WispSpring()

  mutating func restart() { self = Self() }

  mutating func tick(_ h: Float, user: Float, sleeping: Bool) {
    t += h
    let heard = sleeping && user > 0.04
    perk.settle(heard ? 1 : 0, heard ? 0.25 : 0.6, h)
  }

  /// (weight, t, perk, 0), yaw/pitch (sin, cos, sin, cos).
  func frame(weight: Float, reduceMotion: Bool) -> (SIMD4<Float>, SIMD4<Float>) {
    let tt = reduceMotion ? 0 : t
    let yaw = 0.16 * sin(0.21 * tt)
    let pitch = 0.09 * sin(0.17 * tt + 1)
    return (
      SIMD4(wispClamp(weight, 0, 1), tt, wispClamp(perk.x, 0, 1), 0),
      SIMD4(sin(yaw), cos(yaw), sin(pitch), cos(pitch))
    )
  }
}
