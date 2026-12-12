import SwiftUI

extension View {
  /// The morph's source under it: it hands its glass over to the morph as
  /// the morph starts to grow, and takes it back as the morph lands on it.
  func handsGlassOver(
    to morph: ComposerMorph, reduceMotion: Bool, isEnabled: Bool = true,
    returnsImmediately: Bool = false, closeDelay: Double? = nil,
    sinksUnderSheet: Bool = false, pulledDown: (() -> CGFloat)? = nil
  ) -> some View {
    modifier(
      HandsGlassOver(
        morph: morph, reduceMotion: reduceMotion, isEnabled: isEnabled,
        returnsImmediately: returnsImmediately, closeDelay: closeDelay,
        sinksUnderSheet: sinksUnderSheet, pulledDown: pulledDown
      )
    )
  }
}

private struct HandsGlassOver: ViewModifier {
  let morph: ComposerMorph
  let reduceMotion: Bool
  let isEnabled: Bool
  let returnsImmediately: Bool
  let closeDelay: Double?
  let sinksUnderSheet: Bool
  /// Points the sheet is pulled down past its resting place: the composer
  /// rises back with the finger instead of popping in on release.
  let pulledDown: (() -> CGFloat)?

  func body(content: Content) -> some View {
    if !isEnabled {
      content
    } else if sinksUnderSheet {
      let hidden = morph.isOpen && !morph.foldPending
      // It sinks as the sheet grows over it and rises as the sheet folds.
      let motion = ComposerMorph.scaled(Motion.panelOpen.animation(hidden ? .enter : .exit, reduceMotion: reduceMotion))
      let pulled = hidden && !reduceMotion ? (pulledDown?() ?? 0) : 0
      let rise = min(max(pulled / max(ComposerMorphTunables.composerRise.value, 1), 0), 1)
      content
        .modifier(ComposerUnderSheetPlacement(progress: hidden ? 1 - rise : 0, reduceMotion: reduceMotion))
        .animation(motion, value: hidden)
        .environment(\.attachmentMenuAnchorHold, anchorHold)
    } else {
      let open = morph.isOpen
      // Back as the fold lands on it: most of the way through `panelClose`.
      let delay = open || returnsImmediately ? 0 : closeDelay ?? Motion.panelClose.curve().duration * 0.62
      content.animation(Motion.swap.animation(open ? .exit : .enter, reduceMotion: reduceMotion, delay: delay)) {
        $0.opacity(open ? 0 : 1)
      }
      // Handed over, the source is invisible: the composer hides itself from
      // VoiceOver under the sheet (SessionView+Composer). Any accessibility
      // modifier here spans its backgrounds and stretched the composer's frame.
    }
  }
}

extension HandsGlassOver {
  private var anchorHold: AttachmentMenuAnchorHold {
    guard morph.isShown, !reduceMotion else { return .follows }
    return morph.phase == .closing || morph.foldPending ? .folding : .resting
  }
}

private struct ComposerUnderSheetPlacement: ViewModifier, Animatable {
  var progress: CGFloat
  let reduceMotion: Bool

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func body(content: Content) -> some View {
    let clamped = min(max(progress, 0), 1)
    let offsetY = reduceMotion ? 0 : clamped * ComposerMorphGeometry.composerSink
    let opacity = reduceMotion ? Double(1 - clamped) : Double(1 - min(max(clamped / 0.65, 0), 1))
    content
      .opacity(opacity)
      .visualEffect { content, _ in content.offset(y: offsetY) }
      // Once faded out (`opacity == 0`), hide from accessibility without
      // turning off `isUserInteractionEnabled` so `raiseMessageKeyboard`
      // (`isReachable(ignoringFade: true)`) can reclaim first responder
      // in the tap before the fold starts.
      .accessibilityHidden(clamped >= 0.65)
  }
}
