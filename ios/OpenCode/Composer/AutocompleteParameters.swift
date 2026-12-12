import CoreGraphics
import Foundation

/// Parameters snapshot read by `AutocompleteSimulation`.
nonisolated struct AutocompleteParameters: Equatable, Sendable {
  var order: AutocompleteOrder = .bottom
  var exitMode: AutocompleteExitMode = .collapse
  var keysInstant: Bool = true
  var reducedMotion: Bool = false

  // Timing comes from the motion roles (`docs/motion.md`): the glass and
  // its content grow on `panelOpen` and fold on `panelClose`; filtering rows
  // fade in on `microIn` and out on `microOut`, and slots, rows and height
  // reflow on `collapse`, so typing stays crisp; the highlight slides on
  // `swap`; a chosen row flies into its chip on `flight`; a list pulled past
  // its end lets go on `release`.
  var openDuration: Double = Motion.panelOpen.curve().duration
  var openBounce: Double = Motion.panelOpen.curve().bounce
  var closeDuration: Double = Motion.panelClose.curve().duration
  var closeBounce: Double = Motion.panelClose.curve().bounce
  var contentInDuration: Double = Motion.panelOpen.curve().duration
  var contentInBounce: Double = Motion.panelOpen.curve().bounce
  var contentOutDuration: Double = Motion.panelClose.curve().duration
  var contentOutBounce: Double = Motion.panelClose.curve().bounce
  var resizeDuration: Double = Motion.collapse.curve().duration
  var resizeBounce: Double = Motion.collapse.curve().bounce
  var reflowDuration: Double = Motion.collapse.curve().duration
  var reflowBounce: Double = Motion.collapse.curve().bounce
  var rowInDuration: Double = Motion.microIn.curve().duration
  var rowInBounce: Double = Motion.microIn.curve().bounce
  var rowOutDuration: Double = Motion.microOut.curve().duration
  var rowOutBounce: Double = Motion.microOut.curve().bounce
  var highlightDuration: Double = Motion.swap.curve().duration
  var highlightBounce: Double = Motion.swap.curve().bounce
  var flightDuration: Double = Motion.flight.curve().duration
  var flightBounce: Double = Motion.flight.curve().bounce
  var releaseDuration: Double = Motion.release.curve().duration

  var widthLead: CGFloat = Motion.widthLead.value
  var contentDelay: Double = Motion.contentDelay.value
  var coalesce: Double = 0
  var blur: CGFloat = 4
  var scale: CGFloat = 0.96
  var rowBlur: CGFloat = 0
  var rowScale: CGFloat = 1
  var flightArc: CGFloat = 1.4
  /// Under Reduce Motion every fade runs `Motion.reduced`, never slower than its spring.
  var reduceFade: Double = Motion.reduced.curve().duration

  var maxRows: CGFloat = 5.5
  var rowHeight: CGFloat = 40
  var padding: CGFloat = 12
  var rowInset: CGFloat = 7
  var iconSize: CGFloat = 22
  var edgeFade: CGFloat = 24
  var cornerRadius: CGFloat = 28

  static func current(reducedMotion: Bool = false) -> Self {
    Self(
      order: ComposerAutocompleteTunables.order.value,
      exitMode: ComposerAutocompleteTunables.exitMode.value,
      keysInstant: ComposerAutocompleteTunables.keysInstant.value,
      reducedMotion: reducedMotion,
      coalesce: ComposerAutocompleteTunables.coalesce.value,
      blur: ComposerAutocompleteTunables.blur.value,
      scale: ComposerAutocompleteTunables.scale.value,
      rowBlur: ComposerAutocompleteTunables.rowBlur.value,
      rowScale: ComposerAutocompleteTunables.rowScale.value,
      flightArc: ComposerAutocompleteTunables.flightArc.value,
      maxRows: ComposerAutocompleteTunables.maxRows.value,
      rowHeight: ComposerAutocompleteTunables.rowHeight.value,
      padding: ComposerAutocompleteTunables.padding.value,
      rowInset: ComposerAutocompleteTunables.rowInset.value,
      iconSize: ComposerAutocompleteTunables.iconSize.value,
      edgeFade: ComposerAutocompleteTunables.edgeFade.value,
      cornerRadius: ComposerTunables.cornerRadius.value
    )
  }
}
