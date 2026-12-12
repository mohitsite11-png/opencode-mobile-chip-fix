import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Dynamic Type text styles for the composer's message field and placeholder.
nonisolated enum ComposerTextStyle: String, TunableChoice {
  case footnote, subheadline, callout, body, headline

  var font: Font {
    switch self {
    case .footnote: .footnote
    case .subheadline: .subheadline
    case .callout: .callout
    case .body: .body
    case .headline: .headline
    }
  }

  var uiTextStyle: UIFont.TextStyle {
    switch self {
    case .footnote: .footnote
    case .subheadline: .subheadline
    case .callout: .callout
    case .body: .body
    case .headline: .headline
    }
  }
}

/// The composer's size, spacing, and control geometry (Developer Mode → Tuning Panel → Composer).
/// Grouped into `size`, `spacing`, and `controls` sections so the Mac tune page and
/// the on-phone panel act as a composer configurator gizmo. Visual sizes are
/// separate from hit targets, which stay at least 44 × 44 pt.
nonisolated enum ComposerTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Size", "Spacing", "Controls", "Keyboard", "Lines"]

  static let barHeight = Tunable<CGFloat>("composer.size.barHeight", "Bar height", default: 56, in: 40...72, step: 1)
  static let cornerRadius = Tunable<CGFloat>("composer.size.cornerRadius", "Corner radius", default: 28, in: 16...36, step: 1)
  static let textStyle = Tunable<ComposerTextStyle>("composer.size.textStyle", "Text size", default: .body)

  static let horizontalMargin = Tunable<CGFloat>("composer.spacing.horizontalMargin", "Side margin", default: 20, in: 8...48, step: 1)
  /// With the keyboard up the composer widens to this margin, the same as
  /// its gap above the keys, so a tiny even margin rings it.
  static let keyboardHorizontalMargin = Tunable<CGFloat>("composer.spacing.keyboardHorizontalMargin", "Side margin with keyboard", default: 8, in: 0...48, step: 1)
  /// Added to the home-indicator safe area (34 pt on a Pro Max): below 0 the
  /// composer sits into it, 20 pt off the screen's edge at −14 (p551). Read
  /// it through `restingBottomGap(windowBottom:)`, which never lets it pass
  /// the screen's edge where there's no home indicator.
  static let bottomGap = Tunable<CGFloat>("composer.spacing.bottomGap", "Bottom gap", default: -14, in: -20...44, step: 1)
  static let keyboardGap = Tunable<CGFloat>("composer.spacing.keyboardGap", "Keyboard gap", default: 8, in: 0...24, step: 1)
  static let innerHorizontal = Tunable<CGFloat>("composer.spacing.innerHorizontal", "Inner horizontal padding", default: 6, in: 0...16, step: 1)
  static let innerVertical = Tunable<CGFloat>("composer.spacing.innerVertical", "Inner vertical padding", default: 6, in: 2...14, step: 1)
  static let textLeading = Tunable<CGFloat>("composer.spacing.textLeading", "Collapsed text inset", default: 52, in: 34...72, step: 1)
  static let expandedTextLeading = Tunable<CGFloat>("composer.spacing.expandedTextLeading", "Expanded text inset", default: 11, in: 6...28, step: 1)
  static let expandedTopInset = Tunable<CGFloat>("composer.spacing.expandedTopInset", "Expanded text top inset", default: 16, in: 8...28, step: 1)
  static let expandedRowGap = Tunable<CGFloat>("composer.spacing.expandedRowGap", "Text to controls gap", default: 12, in: 4...24, step: 1)
  static let pillGap = Tunable<CGFloat>("composer.spacing.pillGap", "Pills to composer gap", default: 6, in: 4...24, step: 1)
  /// The attachment tiles' inset from the glass's top and leading edges, the
  /// same both ways and matching the text's leading edge (`innerHorizontal` +
  /// `expandedTextLeading`). Their corners stay concentric with the glass.
  static let attachmentInset = Tunable<CGFloat>("composer.spacing.attachmentInset", "Attachment inset", default: 19, in: 6...28, step: 1)
  /// A typed line's growth or shrink: the composer's height rides it (and a
  /// reader at the end with it), carrying velocity into the next keystroke's.
  static let lineGrowth = TunableSpring("composer.lines.grow", "Line growth", duration: 0.28, bounce: 0)
  /// A multiline send's shrink, as a multiple of the list's arrival ω: above
  /// 1 the composer lands before the glide aiming at the bottom it leaves, so
  /// the bubble lands once (`ImagePasteTextView.sendShrinkAnimation`).
  static let sendShrinkSpeed = Tunable<Double>("composer.lines.sendShrinkSpeed", "Send shrink speed (× arrival)", default: 1.25, in: 1...2, step: 0.05)
  static let emptySendOpacity = Tunable<Double>("composer.send.emptyOpacity", "Empty Send opacity", default: 0.3, in: 0.15...0.6, step: 0.05)

  /// Only the New Plus Menu reads these (`ComposerMorphTunables.registerPlusMenuSheet`).
  static let plusMenuDescriptors = [emptySendOpacity.descriptor]

  static func registerPlusMenu(in store: TuningStore) {
    store.register(emptySendOpacity)
  }

  /// The tiles' corner radius: the glass's, less their inset.
  static var attachmentRadius: CGFloat { max(cornerRadius.value - attachmentInset.value, 6) }

  static let plusOffset = Tunable<CGFloat>("composer.controls.plusOffset", "+ centre from leading", default: 28, in: 16...40, step: 1)
  /// Nudges the glyphs' ink inside their 44 pt targets, which stay put (OC-477):
  /// at rest the +'s ink is as far from the glass's leading edge as from its
  /// top, and the mic's (narrower than it is tall) as far from the trailing
  /// edge as from its top and bottom.
  static let plusInkOffset = Tunable<CGFloat>("composer.controls.plusInkOffset", "+ ink nudge (pt)", default: 0, in: -6...6, step: 0.25)
  /// A composer pill's (queued, background work) glyph frame starts this far
  /// in, so the glyph's ink is as far from the capsule's end as from its top.
  static let pillGlyphLeading = Tunable<CGFloat>("composer.spacing.pillGlyphLeading", "Pill glyph leading (pt)", default: 8, in: 4...16, step: 0.5)
  static let micInkRise = Tunable<CGFloat>("composer.controls.micInkRise", "Trailing mic lift (pt)", default: 1, in: -3...3, step: 0.25)
  /// From a pill's label to its trailing edge (queued, background work, a
  /// call's status): every composer pill ends the same.
  static let pillTrailing = Tunable<CGFloat>("composer.spacing.pillTrailing", "Pill label trailing (pt)", default: 14, in: 6...24, step: 0.5)
  /// Between a pill's glyph and its label (queued, background work).
  static let pillGlyphGap = Tunable<CGFloat>("composer.spacing.pillGlyphGap", "Pill glyph to label (pt)", default: 5, in: 0...12, step: 0.5)
  /// The queued pill's speech bubble: its tail weighs little, so its body
  /// reads high; dropped, its optical centre sits on the end-cap's.
  static let queuedGlyphDrop = Tunable<CGFloat>("composer.spacing.queuedGlyphDrop", "Queued glyph drop (pt)", default: 1, in: -3...3, step: 0.25)
  static let plusScale = Tunable<CGFloat>("composer.controls.plusScale", "+ glyph size", default: 17, in: 13...22, step: 0.5)
  static let buttonDiameter = Tunable<CGFloat>("composer.controls.buttonDiameter", "Send/Call circle size", default: 34, in: 26...44, step: 1)
  static let trailingGap = Tunable<CGFloat>("composer.controls.trailingGap", "Send/Call trailing gap", default: 11, in: 4...20, step: 1)
  static let micScale = Tunable<CGFloat>("composer.controls.micScale", "Mic glyph size", default: 17, in: 13...22, step: 0.5)
  static let trailingSpacing = Tunable<CGFloat>("composer.controls.trailingSpacing", "Mic to Send/Call gap", default: 4, in: -4...16, step: 1)
  static let leadingSpacing = Tunable<CGFloat>("composer.controls.leadingSpacing", "+ to Model gap", default: 9, in: 2...20, step: 1)
  static let swipeUpDistance = Tunable<CGFloat>("composer.controls.swipeUpDistance", "Swipe-up focus distance (pt)", default: 18, in: 8...48, step: 1)
  static let swipeUpVelocity = Tunable<CGFloat>("composer.controls.swipeUpVelocity", "Swipe-up flick velocity (pt/s)", default: 260, in: 80...800, step: 20)

  static let layout = TuningPresets(
    "composer.layout",
    "Layout",
    resetting: [
      textStyle.descriptor, keyboardGap.descriptor, expandedTextLeading.descriptor,
      expandedTopInset.descriptor, expandedRowGap.descriptor, leadingSpacing.descriptor,
    ],
    [
      TuningPreset("Today"),
      TuningPreset(
        "Compact",
        barHeight.preset(46), cornerRadius.preset(23),
        horizontalMargin.preset(38), bottomGap.preset(4),
        innerHorizontal.preset(5), innerVertical.preset(4),
        textLeading.preset(44), pillGap.preset(8),
        plusOffset.preset(23), plusScale.preset(15.5),
        buttonDiameter.preset(32), trailingGap.preset(7),
        micScale.preset(15.5), trailingSpacing.preset(2)
      ),
    ]
  )

  /// How far the resting composer sits off the screen's bottom edge, and the
  /// pills off it (p551). The drawer's New Session and Settings follow the
  /// bottom gap (`drawerFooterBottom`); the keyboard gap stays.
  static let bottomSpacing = TuningPresets("composer.bottomSpacing", "Bottom Spacing", [
    // Snug: 20 pt off the edge, the same as the side margin.
    TuningPreset("Today"),
    // On the home indicator's safe area, 34 pt off the edge.
    TuningPreset("Previous", bottomGap.preset(0), pillGap.preset(10)),
    // 16 pt off the edge, just clear of the home indicator.
    TuningPreset("Tight", bottomGap.preset(-18), pillGap.preset(4)),
  ])

  /// The resting bottom gap, kept from reaching past the screen's edge: no
  /// lower than the window's bottom safe area allows (0 pt where there's no
  /// home indicator). `windowBottom` nil (not measured yet) leaves it as is.
  static func restingBottomGap(_ gap: CGFloat = bottomGap.value, windowBottom: CGFloat?) -> CGFloat {
    guard let windowBottom else { return gap }
    return max(gap, -windowBottom)
  }

  /// The composer area's bottom padding: the resting gap at `keyboard` 0,
  /// the keyboard gap at 1. `safeBottom` is the bottom safe area the area
  /// stands on: the window's, or 0 in Catch Up's card, which stands clear of
  /// it on its own clearance (`CatchUpMetrics.composerClearance`).
  static func bottomPadding(keyboard progress: CGFloat, safeBottom: CGFloat?) -> CGFloat {
    let rest = restingBottomGap(windowBottom: safeBottom)
    return rest + (keyboardGap.value - rest) * progress
  }

  static let cardPresets: [TuningPresets] = [
    TuningPresets("composer.size.presets", "Size", resetting: [barHeight.descriptor, cornerRadius.descriptor, textStyle.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Tight", barHeight.preset(50), cornerRadius.preset(25), textStyle.preset(.callout)),
      TuningPreset("Airy", barHeight.preset(62), cornerRadius.preset(31), textStyle.preset(.body)),
    ]),
    TuningPresets("composer.spacing.presets", "Spacing", resetting: [horizontalMargin.descriptor, keyboardHorizontalMargin.descriptor, bottomGap.descriptor, keyboardGap.descriptor, innerHorizontal.descriptor, innerVertical.descriptor, textLeading.descriptor, expandedTextLeading.descriptor, expandedTopInset.descriptor, expandedRowGap.descriptor, pillGap.descriptor, attachmentInset.descriptor, pillGlyphLeading.descriptor, pillGlyphGap.descriptor, queuedGlyphDrop.descriptor], [
      TuningPreset("Native"),
      // The tiles as before: 6 pt from the leading edge, 8 from the top, radius 22.
      TuningPreset("Old Tiles", attachmentInset.preset(7)),
      TuningPreset("Tight", horizontalMargin.preset(16), innerHorizontal.preset(5), innerVertical.preset(4), keyboardGap.preset(6), expandedTextLeading.preset(11), expandedTopInset.preset(12), expandedRowGap.preset(8), pillGap.preset(8)),
      TuningPreset("Airy", horizontalMargin.preset(24), innerHorizontal.preset(8), innerVertical.preset(8), keyboardGap.preset(10), expandedTextLeading.preset(16), expandedTopInset.preset(20), expandedRowGap.preset(16), pillGap.preset(12)),
    ]),
    TuningPresets("composer.controls.presets", "Controls", resetting: [plusOffset.descriptor, plusInkOffset.descriptor, micInkRise.descriptor, plusScale.descriptor, buttonDiameter.descriptor, trailingGap.descriptor, micScale.descriptor, trailingSpacing.descriptor, leadingSpacing.descriptor, keyboardChipBlur.descriptor, keyboardChipTravel.descriptor, swipeUpDistance.descriptor, swipeUpVelocity.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Subtle", plusScale.preset(15.5), micScale.preset(15.5), buttonDiameter.preset(30), trailingSpacing.preset(3), leadingSpacing.preset(7), keyboardChipBlur.preset(2.5)),
      TuningPreset("Bold", plusScale.preset(19), micScale.preset(19), buttonDiameter.preset(38), trailingSpacing.preset(6), leadingSpacing.preset(10), keyboardChipBlur.preset(4)),
    ]),
  ]

  static func register(in store: TuningStore = .shared) {
    store.register(layout)
    store.register(bottomSpacing)
    if store.isEnabled { for presets in cardPresets { store.register(presets) } }
    store.register(barHeight, cornerRadius)
    store.register(keyboardChipTravel, keyboardChipBlur)
    store.register(textStyle)
    store.register(lineGrowth)
    store.register(sendShrinkSpeed)
    store.register(
      horizontalMargin, keyboardHorizontalMargin, bottomGap, keyboardGap, innerHorizontal, innerVertical,
      textLeading, expandedTextLeading, expandedTopInset, expandedRowGap, pillGap, attachmentInset, pillGlyphLeading,
      pillGlyphGap, pillTrailing, queuedGlyphDrop
    )
    store.register(
      plusOffset, plusInkOffset, plusScale, buttonDiameter, trailingGap,
      micScale, micInkRise, trailingSpacing, leadingSpacing,
      swipeUpDistance, swipeUpVelocity
    )
    ComposerAutocompleteTunables.register(in: store)
  }
}

/// Three stable children: input, leading controls, trailing control. Only their
/// placement changes, so keyboard focus doesn't move to a replacement field.
struct ComposerLayout: Layout {
  var progress: CGFloat
  var expanded: Bool { progress > 0 }
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }
  init(expanded: Bool, inline: Inline? = nil) {
    self.progress = expanded ? 1 : 0
    self.inline = inline
  }
  init(progress: CGFloat, inline: Inline? = nil) {
    self.progress = progress
    self.inline = inline
  }
  /// Expanded, the text starts where the +'s ink does: the + is centred
  /// 22 pt in (28 pt from the glass, concentric with its corner) and its
  /// large-scale ink is about 18 pt wide, so the text and the row below
  /// share one leading edge.
  static var expandedTextInset: CGFloat { ComposerTunables.expandedTextLeading.value }
  static var collapsedTextInset: CGFloat { ComposerTunables.textLeading.value }
  static var expandedRowGap: CGFloat { ComposerTunables.expandedRowGap.value }
  static var configuredRowHeight: CGFloat {
    max(32, ComposerTunables.barHeight.value - 2 * ComposerTunables.innerVertical.value)
  }
  /// How far the row's pickers (model, agent) sit their 44 pt targets below
  /// their ink: down to the glass's bottom edge (the composer pads its bottom
  /// by `innerVertical`), away from the text above, whose reach takes the
  /// band they leave (`composerTextReach`). Taps aimed at the text kept
  /// opening the model picker (`ComposerTapZoneLabTests`).
  ///
  /// Only the pickers: they're bare text with no visible edge, so where
  /// their target sits can't be seen. + and the mic, Send and Call are glass
  /// or circle faces, and their target stays on the face you can see
  /// (docs/architecture.md §7): don't lower them to match.
  static var pickerTargetDrop: CGFloat { ComposerTunables.innerVertical.value }
  /// Answering a pending request: the field stays on the control row,
  /// between your own answer's mark (when there is one) and Send, and grows
  /// upward a few lines, its first line centred on the controls.
  var inline: Inline?

  struct Inline: Equatable {
    var hasLeading: Bool
    var lineHeight: CGFloat
  }

  private var inputX: CGFloat {
    // On the request panel's edge: titles 12 pt after the marks, or the
    // panel's 20 pt edge (the row is inset 6 pt in the glass).
    if let inline { return inline.hasLeading ? 48 : 14 }
    return Self.collapsedTextInset + (Self.expandedTextInset - Self.collapsedTextInset) * progress
  }

  private func measurements(width: CGFloat, subviews: Subviews) -> (input: CGSize, controls: CGFloat, trailingWidth: CGFloat) {
    _ = subviews[1].sizeThatFits(.init(width: max(44, width - Self.collapsedTextInset), height: nil))
    let trailing = subviews[2].sizeThatFits(.unspecified)
    let collapsedRightPad = Self.collapsedTextInset + 4
    let collapsedWidth = width - collapsedRightPad - trailing.width
    let expandedWidth = width - inputX - Self.expandedTextInset
    let inputWidth = inline != nil ? width - inputX - 4 - trailing.width : collapsedWidth + (expandedWidth - collapsedWidth) * progress
    let input = subviews[0].sizeThatFits(.init(width: max(0, inputWidth), height: nil))
    let rowHeight = Self.configuredRowHeight
    return (input, rowHeight, trailing.width)
  }

  /// Above and below the inline field's lines, so one line centres on the controls.
  private func inlinePad(controls: CGFloat) -> CGFloat {
    max(0, (controls - (inline?.lineHeight ?? 0)) / 2)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 320
    let sizes = measurements(width: width, subviews: subviews)
    if inline != nil {
      return CGSize(width: width, height: max(sizes.controls, sizes.input.height + 2 * inlinePad(controls: sizes.controls)))
    }
    let lines = linesHeight(sizes.input.height)
    let collapsed = max(lines, sizes.controls)
    let expanded = lines + ComposerTextInput.expandedTopInset + Self.expandedRowGap + sizes.controls
    return CGSize(width: width, height: collapsed + (expanded - collapsed) * progress)
  }

  /// The field insets its first line by `expandedTopInset` × `progress`
  /// itself (`KeyboardDrivenTextInset`): its height without that.
  private func linesHeight(_ input: CGFloat) -> CGFloat {
    inline != nil ? input : input - ComposerTextInput.expandedTopInset * progress
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let sizes = measurements(width: bounds.width, subviews: subviews)
    let controlsY = bounds.maxY - sizes.controls / 2
    let inputY = if inline != nil {
      bounds.maxY - inlinePad(controls: sizes.controls) - sizes.input.height
    } else {
      bounds.minY + (sizes.controls - linesHeight(sizes.input.height)) / 2 * (1 - progress)
    }
    subviews[0].place(
      at: CGPoint(x: bounds.minX + inputX, y: inputY),
      proposal: .init(width: sizes.input.width, height: sizes.input.height)
    )
    // The leading row ends 4 pt short of the trailing control, as the
    // trailing group spaces its own: a mic at either end sits in the slot
    // the dictation bar's ■ takes, so tapping it changes nothing's place.
    // Hit targets stay at least 44 pt tall even when the visual bar is compact.
    let targetHeight = max(44, sizes.controls)
    subviews[1].place(at: CGPoint(x: bounds.minX, y: controlsY), anchor: .leading,
      proposal: .init(width: inline == nil ? max(44, bounds.width - sizes.trailingWidth - 4) : 44, height: targetHeight))
    subviews[2].place(at: CGPoint(x: bounds.maxX, y: controlsY), anchor: .trailing,
      proposal: .init(width: sizes.trailingWidth, height: targetHeight))
  }

  /// Folded for dictation, the composer keeps only the control row.
  func explicitAlignment(
    of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) -> CGFloat? {
    guard guide == .composerFoldTop, expanded || inline != nil else { return nil }
    let sizes = measurements(width: bounds.width, subviews: subviews)
    return bounds.maxY - sizes.controls
  }
}

/// The composer's column (attachments, the field and its controls, status
/// lines), stacked like a leading `VStack`. Folded, it's only as tall as what
/// stays: the subviews not marked `composerFolds()`, from their
/// `composerFoldTop` guide down (`ComposerLayout` keeps its control row).
/// Everything else keeps its place, outside the bounds, for the composer's
/// edge to pass over. A one-line live preview would be one more subview that
/// stays.
struct ComposerFoldLayout: Layout, Animatable {
  /// 0 unfolded … 1 folded. Animated, so the column's height (and with it
  /// the glass, the clip, and everything stacked above the composer) passes
  /// through every height in between instead of landing on the folded one
  /// while the contents catch up.
  var foldProgress: CGFloat
  var attachmentRevealProgress: CGFloat = 1
  var spacing: CGFloat = 8

  init(isFolded: Bool, attachmentRevealProgress: CGFloat = 1, spacing: CGFloat = 8) {
    self.foldProgress = isFolded ? 1 : 0
    self.attachmentRevealProgress = attachmentRevealProgress
    self.spacing = spacing
  }

  var animatableData: AnimatablePair<CGFloat, CGFloat> {
    get { AnimatablePair(attachmentRevealProgress, foldProgress) }
    set {
      attachmentRevealProgress = newValue.first
      foldProgress = newValue.second
    }
  }

  static func attachmentRevealProgress(
    locationMounted: Bool,
    locationPresented: Bool,
    hasNonLocationAttachments: Bool,
    reduceMotion: Bool
  ) -> CGFloat {
    if reduceMotion { return 1 }
    return hasNonLocationAttachments || (locationMounted && locationPresented) ? 1 : 0
  }

  /// `foldProgress` (default: `isFolded`'s end) blends the unfolded and the
  /// folded visible ranges.
  static func frames(
    sizes: [CGSize],
    folds: [Bool],
    firstStayingFoldTop: CGFloat = 0,
    isFolded: Bool,
    foldProgress: CGFloat? = nil,
    attachmentRevealProgress: CGFloat = 1,
    spacing: CGFloat = 8
  ) -> (frames: [CGRect], visible: ClosedRange<CGFloat>) {
    var y: CGFloat = 0
    var frames: [CGRect] = []
    for size in sizes {
      if !frames.isEmpty { y += spacing }
      frames.append(CGRect(origin: CGPoint(x: 0, y: y), size: size))
      y += size.height
    }
    let fold = min(max(foldProgress ?? (isFolded ? 1 : 0), 0), 1)
    let clampedReveal = min(max(attachmentRevealProgress, 0), 1)
    let staying = frames.indices.filter { !folds[$0] }
    let unfolded: ClosedRange<CGFloat>
    if let first = staying.first, clampedReveal < 1 {
      unfolded = range(frames[first].minY * (1 - clampedReveal), y)
    } else {
      unfolded = range(0, y)
    }
    guard fold > 0, let first = staying.first, let last = staying.last else { return (frames, unfolded) }
    let folded = range(frames[first].minY + firstStayingFoldTop, frames[last].maxY)
    guard fold < 1 else { return (frames, folded) }
    let lower = unfolded.lowerBound + (folded.lowerBound - unfolded.lowerBound) * fold
    let upper = unfolded.upperBound + (folded.upperBound - unfolded.upperBound) * fold
    return (frames, range(lower, upper))
  }

  /// `lower...upper`, but never a trap: a fold top below the staying rows
  /// (seen on iPad mid-layout) collapses to an empty range at `lower`, as
  /// the mid-fold blend always did, and a non-finite bound (a NaN or
  /// infinite measurement) falls back to 0.
  private static func range(_ lower: CGFloat, _ upper: CGFloat) -> ClosedRange<CGFloat> {
    let lower = lower.isFinite ? lower : 0
    let upper = upper.isFinite ? upper : 0
    return lower...max(lower, upper)
  }

  private func frames(width: CGFloat?, subviews: Subviews) -> (frames: [CGRect], visible: ClosedRange<CGFloat>) {
    let sizes = subviews.map { $0.sizeThatFits(.init(width: width, height: nil)) }
    let folds = subviews.map { $0[ComposerFolds.self] }
    let clampedReveal = min(max(attachmentRevealProgress, 0), 1)
    let firstStayingFoldTop: CGFloat
    if foldProgress > 0, let first = folds.firstIndex(where: { !$0 }) {
      firstStayingFoldTop = subviews[first].dimensions(in: .init(width: width, height: nil))[.composerFoldTop]
    } else {
      firstStayingFoldTop = 0
    }
    return Self.frames(
      sizes: sizes,
      folds: folds,
      firstStayingFoldTop: firstStayingFoldTop,
      isFolded: foldProgress >= 1,
      foldProgress: foldProgress,
      attachmentRevealProgress: clampedReveal,
      spacing: spacing
    )
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let (frames, visible) = frames(width: proposal.width, subviews: subviews)
    let width = proposal.width ?? frames.map(\.width).max() ?? 0
    return CGSize(width: width, height: visible.upperBound - visible.lowerBound)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let (frames, visible) = frames(width: bounds.width, subviews: subviews)
    for (subview, frame) in zip(subviews, frames) {
      subview.place(
        at: CGPoint(x: bounds.minX, y: bounds.minY + frame.minY - visible.lowerBound),
        proposal: .init(width: bounds.width, height: frame.height)
      )
    }
  }
}

private nonisolated struct ComposerFolds: LayoutValueKey {
  static let defaultValue = false
}

private extension VerticalAlignment {
  private nonisolated enum ComposerFoldTop: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
  }

  /// Where a subview of a folded `ComposerFoldLayout` starts to stay.
  nonisolated static let composerFoldTop = VerticalAlignment(ComposerFoldTop.self)
}

extension View {
  /// The field's touches reach `gap` down, across the row gap to the top of
  /// the pickers' lowered targets, so a tap between the text and the row
  /// focuses the text (`onTap`, the composer's own tap) instead of landing
  /// on a control. On a phone SwiftUI hit-tests a cloud of points around the
  /// finger and hands a touch near a button to it unless the view under the
  /// finger has a gesture of its own (docs/architecture.md §7). The gap
  /// belonged only to the composer's background tap, which loses to any
  /// nearby control, so the row's 44 pt targets won every tap a little below
  /// the text: the reach takes the tap itself. Not a `Button`, so VoiceOver
  /// and XCTest see no extra control (the field is the element). A
  /// background of the field, it stays under the row's controls, which keep
  /// their whole targets where they overlap it.
  func composerTextReach(_ gap: CGFloat, onTap: @escaping () -> Void) -> some View {
    background(alignment: .bottom) {
      Color.clear
        .frame(height: max(0, gap))
        .contentShape(.rect)
        .onTapGesture(perform: onTap)
        .offset(y: max(0, gap))
        .allowsHitTesting(gap > 0.5)
        .accessibilityHidden(true)
    }
  }

  /// Folds away with the composer while dictating.
  func composerFolds() -> some View { layoutValue(key: ComposerFolds.self, value: true) }
}

enum ComposerTrailingControl: Equatable {
  case send(enabled: Bool)
  case stop
  case mic
}

extension ComposerTrailingControl {
  var symbolName: String {
    switch self {
    case .send: "arrow.up"
    case .stop: "stop.fill"
    case .mic: "mic"
    }
  }

  var foreground: Color {
    switch self {
    case .mic: .secondary
    case .send(enabled: false): Color(.secondaryLabel)
    case .send(enabled: true): ThemePalette.sendButtonForeground
    case .stop: Color(.systemBackground)
    }
  }

  var background: AnyShapeStyle {
    switch self {
    case .send(enabled: true): AnyShapeStyle(ThemePalette.sendButtonBackground)
    case .stop: AnyShapeStyle(Color(.label))
    case .send, .mic: AnyShapeStyle(Color.clear)
    }
  }

  var accessibilityLabel: String {
    switch self {
    case .send: "Send message"
    case .stop: "Stop"
    case .mic: "Dictate message"
    }
  }
}

struct ComposerControls: Equatable {
  enum MicPlacement: Equatable { case none, leading, trailing }
  struct DictationControls: Equatable { var isFinishing: Bool }

  var trailing: ComposerTrailingControl
  var secondaryMic: MicPlacement
  var dictation: DictationControls?

  /// The composer offers no call: calls start from the drawer's Call button.
  /// Empty and idle, a dimmed Send holds its place with dictation beside it
  /// and lights up as you type; during a run Stop takes the place.
  static func make(
    isDictating: Bool,
    isFinishing: Bool,
    isRunning: Bool,
    canSend: Bool,
    expanded: Bool,
    keepsSendVisible: Bool = false
  ) -> Self {
    let dictation = isDictating || isFinishing ? DictationControls(isFinishing: isFinishing) : nil
    let trailing: ComposerTrailingControl = if canSend {
      .send(enabled: true)
    } else if isRunning {
      .stop
    } else if keepsSendVisible && dictation == nil {
      .send(enabled: false)
    } else {
      .mic
    }
    let secondaryMic: MicPlacement = if dictation != nil || trailing == .mic {
      .none
    } else if expanded {
      .leading
    } else {
      .trailing
    }
    return Self(trailing: trailing, secondaryMic: secondaryMic, dictation: dictation)
  }
}

extension View {
  /// Folded away once faded out (under the dictation bar, or a request's +
  /// until it's the recording's ×): out of VoiceOver, Voice Control and
  /// touch. Views inside the composer's glass stay visible to accessibility
  /// whatever their opacity or `accessibilityHidden`, so the control leaves
  /// and an empty space its size holds its place.
  func composerHidden(_ hidden: Bool, fadesOnReveal: Bool = true) -> some View {
    modifier(ComposerFoldedControl(isFolded: hidden, fadesOnReveal: fadesOnReveal))
  }
}

private struct ComposerFoldedControl: ViewModifier {
  let isFolded: Bool
  let fadesOnReveal: Bool
  @Environment(\.accessibilityReduceMotion) var reducedMotion
  @State var size: CGSize?
  @State var isPresented: Bool

  init(isFolded: Bool, fadesOnReveal: Bool = true) {
    self.isFolded = isFolded
    self.fadesOnReveal = fadesOnReveal
    _isPresented = State(initialValue: !isFolded || !fadesOnReveal)
  }

  private var revealAnimation: Animation {
    Motion.swap.animation(reduceMotion: reducedMotion, delay: Motion.contentDelay.value)
  }

  /// Folding out happens once the row has already faded to 0; unfolding
  /// mounts the control at 0 and fades it in with the row.
  func body(content: Content) -> some View {
    Group {
      if isFolded, let size {
        Color.clear.frame(width: size.width, height: size.height).transition(.identity)
      } else {
        content
          .opacity(!fadesOnReveal || isPresented ? 1 : 0) // tap-target: ok mounts at 0 and fades in with the row on appear
          .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
          .transition(.identity)
          .onAppear {
            guard fadesOnReveal, !isFolded, !isPresented else { return }
            withAnimation(revealAnimation) {
              isPresented = true
            }
          }
      }
    }
    .onChange(of: isFolded) { _, folded in
      guard fadesOnReveal else { return }
      if folded {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { isPresented = false }
      } else if !isPresented {
        withAnimation(revealAnimation) {
          isPresented = true
        }
      }
    }
  }
}

extension ComposerTunables {
  /// The composer's mic glyph. The Call Tray's Mute wears the same one, so
  /// the handoff between them reads as one icon (OC-473).
  static let micSymbol = "mic"
  static let micImageScale: Image.Scale = .large

  static var micFont: Font {
    let size = micScale.value
    return size == 17 ? .body.weight(.medium) : .system(size: size, weight: .medium)
  }
}

/// The Call Tray lifts the call button the moment it's tapped, as a white
/// disc at full strength: dimmed while pressed, the button went grey under the
/// finger and flashed back to white as the disc took over (OC-473).
struct UndimmedWhilePressed: ViewModifier {
  let isOn: Bool

  private struct Style: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
  }

  func body(content: Content) -> some View {
    if isOn { content.buttonStyle(Style()) } else { content }
  }
}

struct ComposerControlLabel: View {
  let systemImage: String
  let showsProgress: Bool
  let font: Font
  /// Large for the mic, so it balances the call button's circle (D-37).
  var imageScale: Image.Scale = .medium
  let foreground: Color
  let background: AnyShapeStyle
  let reducedMotion: Bool
  var visualOffsetX: CGFloat = 0
  /// Lifts the glyph, not its circle, in proportion to its size.
  var glyphRise: CGFloat = 0
  @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
  /// The circle grows with the glyph up to the 44 pt slot, so large text
  /// never clips it or spills it past the composer. The metric reads the
  /// incoming size; the `.dynamicTypeSize` cap below only reaches the glyph.
  @ScaledMetric(relativeTo: .body) var diameter: CGFloat = 34

  private var tunedDiameter: CGFloat {
    min(diameter * (ComposerTunables.buttonDiameter.value / 34), 44)
  }

  var body: some View {
    Group {
      if showsProgress {
        ProgressView().controlSize(.small).tint(foreground)
      } else {
        Image(systemName: systemImage)
          .font(font)
          .imageScale(imageScale)
          .contentTransition(reducedMotion ? .identity : .symbolEffect(.replace))
          // Body grows 28 / 17 by Accessibility 1, where the glyph stops.
          .offset(y: -glyphRise * min(textScale, 28.0 / 17))
      }
    }
    .foregroundStyle(foreground)
    .frame(width: tunedDiameter, height: tunedDiameter)
    .background(background, in: .circle)
    .offset(x: visualOffsetX)
    // Its buttons pin their own VoiceOver frames.
    .openCodeTapTarget(accessibility: false)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
  }
}

/// One fixed control: composite the enabled disc and arrow before dimming it,
/// so the black arrow stays black as the empty button fades to 30%.
struct ComposerSendLabel: View {
  let enabled: Bool
  let showsProgress: Bool
  let reducedMotion: Bool
  let visualOffsetX: CGFloat

  var body: some View {
    ComposerControlLabel(
      systemImage: "arrow.up", showsProgress: showsProgress,
      font: .body.weight(.medium), foreground: ThemePalette.sendButtonForeground,
      background: AnyShapeStyle(ThemePalette.sendButtonBackground), reducedMotion: reducedMotion,
      visualOffsetX: visualOffsetX
    )
    .compositingGroup()
    .opacity(enabled ? 1 : ComposerTunables.emptySendOpacity.value)
    .accessibilityElement(children: .ignore)
    .animation(Motion.swap.animation(enabled ? .enter : .exit, reduceMotion: reducedMotion), value: enabled)
  }
}

/// A glass pill above the composer: background work or pending messages.
struct ComposerPillLabel<Leading: View>: View {
  let title: String
  var rolls = false
  @ViewBuilder let leading: Leading

  var body: some View {
    ComposerPillContent(title: title, rolls: rolls) { leading }
      .openCodeGlass(in: .capsule, interactive: true)
      // Slim glass, full 44 pt target.
      .padding(.vertical, 5)
      .openCodeTapTarget()
  }
}

/// A composer pill's glyph and title, without its glass. No chevron: a
/// glass pill already reads as a button.
struct ComposerPillContent<Leading: View>: View {
  let title: String
  var rolls = false
  @ViewBuilder let leading: Leading

  var body: some View {
    HStack(spacing: ComposerTunables.pillGlyphGap.value) {
      leading
        .font(.subheadline)
        // Larger, it outgrows the slim capsule's round end and crowds the
        // curve and its label (OC-477).
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .frame(width: 18)
        .accessibilityHidden(true)
      if rolls {
        RollingNumber(
          text: title,
          font: .textStyle(.subheadline, weight: .medium, monospacedDigits: true)
        )
      } else {
        Text(title)
          .font(.subheadline.weight(.medium).monospacedDigit())
          .lineLimit(1)
      }
    }
    .padding(.leading, ComposerTunables.pillGlyphLeading.value)
    .padding(.trailing, ComposerTunables.pillTrailing.value)
    .frame(minHeight: 34)
  }
}

/// Jump to latest scales and fades in and out on `microIn` and `microOut`, so a change of
/// mind mid-flight carries on from where it is rather than restarting; it
/// leaves the view tree (and accessibility) only once its outro settles. In a
/// pill row beside the queued pill its slot (the gap before it included)
/// opens and closes on the same spring, so the queued pill slides as it comes
/// and goes. Reduce Motion cross-fades.
struct JumpToLatestPill: View {
  let isShown: Bool
  var collapsesSlot = false
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) var reducedMotion
  /// Each starts where it's asked to be: moving between the floating slot
  /// and a pill row (the same place on screen) mustn't replay the entrance.
  @State private var wantsShown: Bool
  @State var presented: Bool
  @State var mounted: Bool
  /// Only the latest motion's completion may unmount: an earlier one it
  /// retargeted still completes on its own clock.
  @State var motion = 0

  static let gap: CGFloat = 8

  init(isShown: Bool, collapsesSlot: Bool = false, action: @escaping () -> Void) {
    self.isShown = isShown
    self.collapsesSlot = collapsesSlot
    self.action = action
    _wantsShown = State(initialValue: isShown)
    _presented = State(initialValue: isShown)
    _mounted = State(initialValue: isShown)
  }

  var body: some View {
    ZStack {
      if mounted {
        Button(action: action) {
          Image(systemName: "arrow.down")
            .font(.subheadline.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(.primary)
            .frame(width: 34, height: 34)
            .openCodeGlass(in: .circle, interactive: true) // tap-target: ok slim 34 pt glass in a 44 pt rect target; OC-470 owns this control
            .padding(5)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scroll to latest")
        .accessibilityShowsLargeContentViewer {
          Label("Scroll to latest", systemImage: "arrow.down")
        }
        .accessibilityIdentifier("scroll-to-latest")
        .coveredByBackgroundWork()
        .scaleEffect(presented || reducedMotion ? 1 : 0.5)
        .opacity(presented ? 1 : 0) // tap-target: ok the jump arrow's own hit test follows `isShown` below; OC-470 owns its VoiceOver state
        .allowsHitTesting(isShown)
        .transition(.identity)
        // Mounted at rest, the entrance runs from here.
        .onAppear { animate(to: wantsShown) }
      }
    }
    .frame(width: collapsesSlot ? (slotOpen ? 44 + Self.gap : 0) : 44, height: 44, alignment: .trailing)
    .onChange(of: isShown) { _, shown in present(shown) }
  }

  /// Under Reduce Motion the slot changes at once and only the glass fades.
  private var slotOpen: Bool { reducedMotion ? isShown : presented }

  private func present(_ shown: Bool) {
    wantsShown = shown
    if shown, !mounted {
      mounted = true
    } else {
      animate(to: shown)
    }
  }

  private func animate(to shown: Bool) {
    guard presented != shown else {
      // Hidden again before its entrance began.
      if !shown { mounted = false }
      return
    }
    motion += 1
    let current = motion
    withAnimation(Motion.microIn.animation(shown ? .enter : .exit, reduceMotion: reducedMotion)) {
      presented = shown
    } completion: {
      if current == motion, !wantsShown { mounted = false }
    }
  }
}

/// A full-width bar that takes the composer's place, on its same surface.
struct ComposerBanner: View {
  let systemImage: String
  var iconStyle: Color = .secondary
  let title: String
  var detail: String? = nil
  let action: String
  let perform: () -> Void

  var body: some View {
    Button(action: perform) {
      HStack(spacing: 12) {
        Image(systemName: systemImage)
          .font(.subheadline)
          .foregroundStyle(iconStyle)
          .frame(width: 18)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.subheadline.weight(.medium))
          if let detail {
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
          }
        }
        Spacer(minLength: 8)
        Text(action).font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
      // The pressed glass radius must fit even the minimum-height banner.
      .openCodeGlass(in: .rect(cornerRadius: GlassGeometry.radius(28, height: 52)), interactive: true)
      .openCodeTapTarget()
    }
    .buttonStyle(.plain)
  }
}

struct ComposerPasteDestination: ViewModifier {
  let action: ([ComposerImageTransfer]) -> Void

  @ViewBuilder
  func body(content: Content) -> some View {
#if compiler(>=6.4)
    if #available(iOS 27.0, *) {
      content.pasteDestination(for: ComposerImageTransfer.self, action: action)
    } else {
      content
    }
#else
    content
#endif
  }
}

/// Fades a horizontal scroll view's leading and trailing edges, each only
/// while content runs past it, instead of clipping hard.
struct HorizontalScrollEdgeFade: ViewModifier {
  var width: CGFloat = 20
  var isEnabled = true
  @State private var overflow = Overflow()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  struct Overflow: Equatable {
    var leading = false
    var trailing = false
  }

  @ViewBuilder func body(content: Content) -> some View {
    if isEnabled { faded(content) } else { content }
  }

  private func faded(_ content: Content) -> some View {
    content
      .onScrollGeometryChange(for: Overflow.self) { geometry in
        let offset = geometry.contentOffset.x + geometry.contentInsets.leading
        let hidden = geometry.contentSize.width + geometry.contentInsets.leading + geometry.contentInsets.trailing
          - geometry.containerSize.width - offset
        return Overflow(leading: offset > 1, trailing: hidden > 1)
      } action: { _, now in
        withAnimation(Motion.swap.animation(reduceMotion: reduceMotion)) { overflow = now }
      }
      .mask {
        HStack(spacing: 0) {
          LinearGradient(colors: [.black.opacity(overflow.leading ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing)
            .frame(width: width)
          Color.black
          LinearGradient(colors: [.black, .black.opacity(overflow.trailing ? 0 : 1)], startPoint: .leading, endPoint: .trailing)
            .frame(width: width)
        }
      }
  }
}
