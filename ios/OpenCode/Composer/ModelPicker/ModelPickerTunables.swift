import SwiftUI

/// The model list's rests and glass, which One Picker's detents and the
/// call's composer expansion still read (`ModelListDetent`, `VoiceView`).
nonisolated enum ModelPickerTunables {
  static let settle = Tunable<Double>("modelPicker.glass.settle", "Grow/fold settle (s)", default: 0.6, in: 0.1...2, step: 0.05)
  static let dimDark = Tunable<CGFloat>("modelPicker.glass.dimDark", "Dim outside (dark)", default: 0.35, in: 0...0.8, step: 0.01)
  static let dimLight = Tunable<CGFloat>("modelPicker.glass.dimLight", "Dim outside (light)", default: 0.18, in: 0...0.8, step: 0.01)
  static let mediumFraction = Tunable<CGFloat>("modelPicker.rests.mediumFraction", "Medium × large", default: 0.5, in: 0.25...0.95, step: 0.01)
  static let mediumMinimum = Tunable<CGFloat>("modelPicker.rests.mediumMinimum", "Medium at least", default: 300, in: 120...600, step: 5)
  static let headerGap = Tunable<CGFloat>("modelPicker.rests.headerGap", "Large gap below header", default: 6, in: 0...60, step: 1)
  static let rubberMax = Tunable<CGFloat>("modelPicker.rests.rubberMax", "Rubber-band max", default: 48, in: 0...160, step: 1)
  static let rubberSoftness = Tunable<CGFloat>("modelPicker.rests.rubberSoftness", "Rubber-band softness", default: 160, in: 20...480, step: 5)
  static let closeBelow = Tunable<CGFloat>("modelPicker.rests.closeBelow", "Throw closes below medium ×", default: 0.55, in: 0...1, step: 0.01)
  static let flickCloses = Tunable<CGFloat>("modelPicker.sheet.flickCloses", "Sheet: flick down from full closes at (pt/s)", default: 800, in: 200...3_000, step: 50)
  static let barFadeStart = Tunable<CGFloat>("modelPicker.reveal.barFadeStart", "Bar row gone at", default: 10, in: 0...120, step: 1)
  static let barFadeEnd = Tunable<CGFloat>("modelPicker.reveal.barFadeEnd", "Bar row whole below", default: 50, in: 0...200, step: 1)
  static let contentFadeStart = Tunable<CGFloat>("modelPicker.reveal.contentFadeStart", "List starts at", default: 34, in: 0...200, step: 1)
  static let contentFadeEnd = Tunable<CGFloat>("modelPicker.reveal.contentFadeEnd", "List whole at", default: 150, in: 10...400, step: 1)
  static let revealBlur = Tunable<CGFloat>("modelPicker.reveal.blur", "Arrival blur", default: 8, in: 0...24, step: 0.5)
  /// How high the photo sheet first rests with the keyboard down.
  static let mediumMax = Tunable<CGFloat>("modelPicker.fused.mediumMax", "First height (medium)", default: 470, in: 320...640, step: 5)

  /// The glass grows on `Motion.panelOpen` and folds on `Motion.panelClose`.
  static func glass(opening: Bool) -> Animation {
    Motion.panelOpen.animation(opening ? .enter : .exit, reduceMotion: false)
  }

  static func register(in store: TuningStore = .shared) {
    ComposerMorphTunables.register(in: store)
    store.register(settle)
    store.register(dimDark, dimLight, mediumMax, mediumFraction, mediumMinimum, headerGap, rubberMax, rubberSoftness, closeBelow, flickCloses)
    store.register(barFadeStart, barFadeEnd, contentFadeStart, contentFadeEnd, revealBlur)
  }

  static func unregister(in store: TuningStore = .shared) {
    store.unregister(prefix: "modelPicker.")
    store.unregister(prefix: "composer.morph.", excluding: "composer.morph.photo")
  }
}
