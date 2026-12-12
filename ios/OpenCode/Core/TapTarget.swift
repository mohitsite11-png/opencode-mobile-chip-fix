import SwiftUI

/// The one owner of a control's hit shape (OC-471, docs/architecture.md
/// "Tap targets"). A glass circle that lit up across its square while only
/// touches inside the circle counted let a corner tap fall through to the
/// transcript (OC-466); a frame that spread over its neighbour moved
/// VoiceOver's focus onto the mic (OC-465). Every icon or glass control
/// takes its shape from here, so what lights, what takes the tap and what
/// VoiceOver outlines are one rectangle. `scripts/correct-check.py`
/// (`tap-target`) flags controls that don't, and `TapTargetAuditTests`
/// taps each one's centre and corners before every release.
extension View {
  /// At least 44 pt (or `minSize` when larger), taking touches and VoiceOver's frame across
  /// the whole rectangle. Apply it to a control's label, outermost. A label
  /// shared by controls that pin their own VoiceOver frame on the button
  /// (the composer's trailing control) passes `accessibility: false`: a
  /// second accessibility shape inside the button spreads its frame back
  /// over the mic beside it (62e028e9).
  ///
  /// `lowered` moves the whole rectangle that far down without moving the
  /// label, keeping its full size: a control just under text reaches away
  /// from it (the composer's model chip). Only for bare-text labels with no
  /// visible edge; a glass or circle face keeps its target on the face. A
  /// button that pins its own
  /// VoiceOver frame lowers it by the same amount
  /// (`openCodeAccessibilityTarget(lowered:)`).
  @ViewBuilder
  func openCodeTapTarget(minSize: CGFloat = 44, accessibility: Bool = true, lowered: CGFloat = 0) -> some View {
    let minimum = max(44, minSize)
    let shape = Rectangle().offset(y: lowered)
    let target = frame(minWidth: minimum, minHeight: minimum).contentShape(.interaction, shape)
    if accessibility {
      target.contentShape(.accessibility, shape)
    } else {
      target
    }
  }

  /// VoiceOver's frame for a button whose label takes
  /// `openCodeTapTarget(accessibility: false, lowered:)`: the button's own
  /// rectangle, lowered with its target.
  func openCodeAccessibilityTarget(lowered: CGFloat = 0) -> some View {
    contentShape(.accessibility, Rectangle().offset(y: lowered))
  }

  /// A glass circle control's face: the label centred in a `size` square on
  /// interactive glass, its whole square the target.
  func openCodeGlassCircle(_ size: CGFloat = 44, tint: Color? = nil) -> some View {
    frame(width: size, height: size)
      .openCodeGlass(in: .circle, interactive: true, tint: tint)
      .openCodeTapTarget(minSize: size)
  }
}
