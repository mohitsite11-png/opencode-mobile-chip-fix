import CoreGraphics
import SwiftUI

nonisolated enum AutocompleteOrder: String, TunableChoice {
  case top
  case bottom
}

nonisolated enum AutocompleteExitMode: String, TunableChoice {
  case fade
  case collapse
}

nonisolated enum AutocompleteCommandAction: String, TunableChoice {
  case fill
  case run
}

/// Tunables for Composer Autocomplete (D-105 option 3, "Composer Grows"),
/// matching the Round 2 web study keys and values under `composer.autocomplete.*`.
/// Its timing is the motion roles' (`AutocompleteParameters`); these are its
/// shape, layout and behaviour.
nonisolated enum ComposerAutocompleteTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  static let sectionTitles = ["Autocomplete"]

  static let order = Tunable<AutocompleteOrder>("composer.autocomplete.order", "Best match", default: .bottom)

  static let blur = Tunable<CGFloat>("composer.autocomplete.blur", "Entrance blur (pt)", default: 4, in: 0...16, step: 0.5)
  static let scale = Tunable<CGFloat>("composer.autocomplete.scale", "Entrance scale", default: 0.96, in: 0.8...1, step: 0.01)

  static let rowBlur = Tunable<CGFloat>("composer.autocomplete.rowBlur", "New row blur (pt)", default: 0, in: 0...8, step: 0.25)
  static let rowScale = Tunable<CGFloat>("composer.autocomplete.rowScale", "Row scale", default: 1, in: 0.6...1, step: 0.01)
  static let exitMode = Tunable<AutocompleteExitMode>("composer.autocomplete.exitMode", "Leaving row", default: .collapse)
  static let coalesce = Tunable<Double>("composer.autocomplete.coalesce", "Commit bursts every (s)", default: 0, in: 0...0.3, step: 0.01)

  static let keysInstant = Tunable<Bool>("composer.autocomplete.keysInstant", "Arrow keys move it at once", default: true)

  static let flightArc = Tunable<CGFloat>("composer.autocomplete.flightArc", "Height leads", default: 1.4, in: 1...3, step: 0.05)
  static let commandAction = Tunable<AutocompleteCommandAction>("composer.autocomplete.commandAction", "A / command", default: .fill)
  static let runDelay = Tunable<Double>("composer.autocomplete.runDelay", "Runs after landing (s)", default: 0.35, in: 0...1, step: 0.01)

  static let rowHeight = Tunable<CGFloat>("composer.autocomplete.rowHeight", "Row height (pt)", default: 40, in: 36...56, step: 1)
  static let iconSize = Tunable<CGFloat>("composer.autocomplete.iconSize", "Icon (pt)", default: 22, in: 16...32, step: 1)
  static let maxRows = Tunable<CGFloat>("composer.autocomplete.maxRows", "Rows before scrolling", default: 5.5, in: 2...8, step: 0.5)
  static let padding = Tunable<CGFloat>("composer.autocomplete.padding", "Highlight inset (pt)", default: 12, in: 2...20, step: 1)
  static let rowInset = Tunable<CGFloat>("composer.autocomplete.rowInset", "Icon inset in highlight (pt)", default: 7, in: 2...24, step: 1)
  static let edgeFade = Tunable<CGFloat>("composer.autocomplete.edgeFade", "Scroll edge fade (pt)", default: 24, in: 0...60, step: 1)


  static func register(in store: TuningStore = .shared) {
    store.register(order)
    store.register(blur, scale, rowBlur, rowScale, flightArc)
    store.register(coalesce, runDelay)
    store.register(exitMode)
    store.register(keysInstant)
    store.register(commandAction)
    store.register(rowHeight, iconSize, maxRows, padding, rowInset, edgeFade)
  }
}
