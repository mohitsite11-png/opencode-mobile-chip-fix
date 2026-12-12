import CoreGraphics
import Foundation

/// The voice orb's look, at Wisp's `OrbTuning` defaults.
nonisolated enum WispOrbTunables {
  static let size = Tunable<CGFloat>("call.wispOrb.size", "Orb Size", default: 87, in: 44...120, step: 1)
  static let diameter = Tunable<Double>("call.wispOrb.diameter", "Lattice Size (pt)", default: 88, in: 60...128, step: 1)
  static let restScale = Tunable<Double>("call.wispOrb.restScale", "Rest Scale", default: 0.76, in: 0.6...1, step: 0.01)
  static let pitch = Tunable<Double>("call.wispOrb.pitch", "Dot Pitch", default: 2.2, in: 1.5...4, step: 0.05)
  static let dotSize = Tunable<Double>("call.wispOrb.dotSize", "Dot Size", default: 0.78, in: 0.4...1.2, step: 0.02)
  static let glow = Tunable<Double>("call.wispOrb.glow", "Glow", default: 0.42, in: 0...1.2, step: 0.02)
  static let brightness = Tunable<Double>("call.wispOrb.brightness", "Brightness", default: 1.15, in: 0.4...2.2, step: 0.05)
  static let contrast = Tunable<Double>("call.wispOrb.contrast", "Contrast", default: 2.6, in: 1...4.5, step: 0.05)
  static let response = Tunable<Double>("call.wispOrb.response", "Voice Response", default: 2.9, in: 0.5...5, step: 0.05)
  static let interference = Tunable<Double>("call.wispOrb.interference", "Interference", default: 0.68, in: 0...1.5, step: 0.02)
  static let phosphor = Tunable<Double>("call.wispOrb.phosphor", "Phosphor Trail", default: 0.62, in: 0.1...1.4, step: 0.02)
  static let coupling = Tunable<WispOrbCoupling>("call.wispOrb.coupling", "Transition Coupling", default: .harmonicTwist)
  static let gazeBlend = Tunable<Double>("call.wispOrb.gazeBlend", "Eye Blend", default: 0.92, in: 0...1, step: 0.02)
  static let gazeReach = Tunable<Double>("call.wispOrb.gazeReach", "Eye Reach (°)", default: 40, in: 5...75, step: 1)
  static let pupilSize = Tunable<Double>("call.wispOrb.pupilSize", "Pupil Size", default: 0.19, in: 0.06...0.42, step: 0.01)
  static let pupilWell = Tunable<Double>("call.wispOrb.pupilWell", "Pupil Well", default: 0.96, in: 0...1, step: 0.02)
  static let irisWidth = Tunable<Double>("call.wispOrb.irisWidth", "Iris Width", default: 0.30, in: 0.04...0.6, step: 0.01)
  static let rimGlow = Tunable<Double>("call.wispOrb.rimGlow", "Rim Glow", default: 0.85, in: 0...2, step: 0.05)

  static func register(in store: TuningStore = .shared) {
    store.register(size)
    store.register(diameter, restScale, pitch, dotSize, glow, brightness, contrast, response, interference, phosphor)
    store.register(coupling)
    store.register(gazeBlend, gazeReach, pupilSize, pupilWell, irisWidth, rimGlow)
  }
}

/// Wisp's `OrbTuning`, read once per frame and clamped to its ranges.
nonisolated struct WispOrbTuning: Equatable {
  var diameter: Float = 88
  var restScale: Float = 0.76
  var dotPitch: Float = 2.2
  var dotSize: Float = 0.78
  var glow: Float = 0.42
  var brightness: Float = 1.15
  var contrast: Float = 2.6
  var response: Float = 2.9
  var interference: Float = 0.68
  var phosphor: Float = 0.62
  var coupling = WispOrbCoupling.harmonicTwist
  var gazeBlend: Float = 0.92
  var gazeReachDeg: Float = 40
  var pupilSize: Float = 0.19
  var pupilWell: Float = 0.96
  var irisWidth: Float = 0.30
  var rimGlow: Float = 0.85

  static var current: Self {
    typealias T = WispOrbTunables
    return Self(
      diameter: Float(T.diameter.value), restScale: Float(T.restScale.value), dotPitch: Float(T.pitch.value),
      dotSize: Float(T.dotSize.value), glow: Float(T.glow.value), brightness: Float(T.brightness.value),
      contrast: Float(T.contrast.value), response: Float(T.response.value), interference: Float(T.interference.value),
      phosphor: Float(T.phosphor.value), coupling: T.coupling.value, gazeBlend: Float(T.gazeBlend.value),
      gazeReachDeg: Float(T.gazeReach.value), pupilSize: Float(T.pupilSize.value), pupilWell: Float(T.pupilWell.value),
      irisWidth: Float(T.irisWidth.value), rimGlow: Float(T.rimGlow.value)
    ).clamped()
  }

  func clamped() -> Self {
    func c(_ v: Float, _ lo: Float, _ hi: Float, _ fallback: Float) -> Float { v.isFinite ? min(max(v, lo), hi) : fallback }
    var t = self
    t.diameter = c(diameter, 32, 220, 88)
    t.restScale = c(restScale, 0.55, 1, 0.76)
    t.dotPitch = c(dotPitch, 1.2, 6, 2.2)
    t.dotSize = c(dotSize, 0.3, 1.5, 0.78)
    t.glow = c(glow, 0, 2, 0.42)
    t.brightness = c(brightness, 0.2, 3, 1.15)
    t.contrast = c(contrast, 0.6, 6, 2.6)
    t.response = c(response, 0.2, 8, 2.9)
    t.interference = c(interference, 0, 2.5, 0.68)
    t.phosphor = c(phosphor, 0.05, 2, 0.62)
    t.gazeBlend = c(gazeBlend, 0, 1, 0.92)
    t.gazeReachDeg = c(gazeReachDeg, 5, 75, 40)
    t.pupilSize = c(pupilSize, 0.06, 0.42, 0.19)
    t.pupilWell = c(pupilWell, 0, 1, 0.96)
    t.irisWidth = c(irisWidth, 0.04, 0.6, 0.30)
    t.rimGlow = c(rimGlow, 0, 2, 0.85)
    return t
  }

  /// Columns (and rows) of the dot lattice.
  var columns: Int { min(max(Int((diameter / dotPitch).rounded(.up)), 8), 160) }
}
