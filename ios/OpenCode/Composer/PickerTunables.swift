import SwiftUI

/// Picker Interactions Lab: the model picker's and the photo picker's knobs
/// as one card (`pickers`), with presets Kit compares live. The photo sheet
/// moves on the shared motion roles (`Motion.panelOpen`, `Motion.layout`).
nonisolated enum PickerTunables {
  /// Providers of 18 models added to the playground's catalogue (14: about
  /// 250 models, a heavy user's list); the picker refetches as it opens.
  static let catalogProviders = Tunable<Double>(
    "pickers.model.catalogProviders", "Playground providers (18 models each)", default: 14, in: 0...30, step: 1
  )

  /// The photo sheet's least height, as a share of the screen (0: as
  /// shipped, the keyboard's place or `leastLift`).
  static let photoHeight = Tunable<CGFloat>(
    "pickers.photos.height", "Photo sheet least height (× screen)", default: 0, in: 0...0.85, step: 0.01
  )
  /// The grabber floats on the photos' top row, the grid inset evenly from
  /// the glass (off: the grabber in its own band above the grid).
  static let photoGrabberOverGrid = Tunable<Bool>("pickers.photos.grabberOver", "Grabber over the photos", default: true)

  static let presets = TuningPresets("pickers.presets", "Pickers", [
    TuningPreset("Today"),
    // Kit's Scrawl against ChatGPT: bigger, the composer staying put.
    TuningPreset(
      "ChatGPT Photos",
      photoHeight.preset(0.6),
      ComposerMorphTunables.composerSink.preset(0)
    ),
  ])

  static func register(in store: TuningStore = .shared) {
    store.register(catalogProviders)
    store.register(photoHeight)
    store.register(photoGrabberOverGrid)
    store.register(presets)
  }
}
