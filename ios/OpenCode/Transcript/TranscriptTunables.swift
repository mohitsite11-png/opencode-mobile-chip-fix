import ComposableArchitecture
import SwiftUI

/// The transcript's layout and motion tunables (Developer Mode → Tuning Panel → Transcript).
/// Sections: `Arrivals`, `Growth`, `Follow`, `Promotion`, `Send`, `Jump`, `Reveal`,
/// `Row`, `Bubble`, `Card`, and `Typography`. Motion parameters are captured when each motion
/// begins, so dragging a slider mid-animation never causes a jump.
nonisolated enum TranscriptTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Arrivals", "Text Reveal", "Growth", "Follow", "Promotion", "Send", "Jump", "Reveal", "Divider", "Typography", "Row", "Bubble", "Card"]

  // MARK: Arrivals
  static let textFadeDuration = Tunable<Double>("transcript.textReveal.duration", "Reveal duration (s)", default: 0.2, in: 0.05...0.8, step: 0.01)
  static let workingFinale = Tunable<Double>("transcript.arrivals.workingFinale", "Working finale flash", default: 0.55, in: 0.15...1.4, step: 0.05)
  static let workingHandoff = Tunable<Double>("transcript.arrivals.workingHandoff", "Working → Copy handoff", default: 0.34, in: 0.1...1.0, step: 0.02)

  // MARK: Growth
  static let growthMinDuration = Tunable<Double>("transcript.growth.minDuration", "Min growth duration", default: 0.22, in: 0.08...0.6, step: 0.02)
  static let growthMaxDuration = Tunable<Double>("transcript.growth.maxDuration", "Max growth duration", default: 0.55, in: 0.2...1.5, step: 0.05)
  static let growthMaxFrameChange = Tunable<CGFloat>("transcript.growth.maxFrameChange", "Max frame Δ (pt/frame²)", default: 1.5, in: 0.25...6.0, step: 0.25)
  static let growthSoftEdge = Tunable<CGFloat>("transcript.growth.softEdge", "Soft edge fade (pt)", default: 28, in: 0...64, step: 2)

  // MARK: Follow
  static let arrivalOmega = Tunable<Double>("transcript.follow.arrivalOmega", "Arrival spring ω", default: 20, in: 10...60, step: 1)
  static let viewportOmega = Tunable<Double>("transcript.follow.viewportOmega", "Viewport/keyboard ω", default: 18, in: 8...50, step: 1)
  static let maxFrameStep = Tunable<Double>("transcript.follow.maxFrameStep", "Max step (pt/frame)", default: 18, in: 4...24, step: 1)
  static let arrivalReach = Tunable<CGFloat>("transcript.follow.arrivalReach", "Glide window (screens)", default: 2.5, in: 0.5...6.0, step: 0.25)

  // MARK: Promotion
  static let promotionLabelRise = Tunable<CGFloat>("transcript.promotion.labelRise", "Label exit rise (pt)", default: 6, in: 0...20, step: 1)

  // MARK: Send
  static let sendFlightOmega = Tunable<Double>("transcript.send.flightOmega", "Send flight ω", default: 14, in: 6...32, step: 0.5)

  // MARK: Jump
  static let jumpDuration = Tunable<Double>("transcript.jump.duration", "Jump glide duration", default: 0.5, in: 0.15...1.2, step: 0.02)
  static let jumpReach = Tunable<CGFloat>("transcript.jump.reach", "Full-glide reach (screens)", default: 2.5, in: 1.0...6.0, step: 0.25)
  static let jumpLead = Tunable<CGFloat>("transcript.jump.lead", "Cut-in lead (screens)", default: 1.5, in: 0.5...4.0, step: 0.25)

  // MARK: Reveal
  static let newMinDuration = Tunable<Double>("transcript.reveal.newMinDuration", "New divider min glide", default: 0.28, in: 0.1...0.8, step: 0.02)
  static let newMaxDuration = Tunable<Double>("transcript.reveal.newMaxDuration", "New divider max glide", default: 0.62, in: 0.2...1.4, step: 0.02)
  static let newOverflow = Tunable<CGFloat>("transcript.reveal.newOverflow", "New divider: overflow before it shows (pt)", default: 120, in: 0...320, step: 10)
  static let agentGlowRise = Tunable<Double>("transcript.reveal.agentGlowRise", "Agent glow rise (s)", default: 0.07, in: 0.02...0.25, step: 0.01)
  static let agentGlowDuration = Tunable<Double>("transcript.reveal.agentGlowDuration", "Agent glow decay (s)", default: 1.39, in: 0.4...3.0, step: 0.05)

  // MARK: Row, Bubble & Card Layout
  static let flowHalf = Tunable<CGFloat>("transcript.row.flowHalf", "Reply row half-gap", default: 8, in: 2...20, step: 1)
  static let turnHalf = Tunable<CGFloat>("transcript.row.turnHalf", "Turn half-gap", default: 12, in: 4...28, step: 1)
  static let sectionHalf = Tunable<CGFloat>("transcript.row.sectionHalf", "Section rule half-gap", default: 16, in: 6...36, step: 1)
  static let contentGutter = Tunable<CGFloat>("transcript.row.contentGutter", "Horizontal gutter", default: 16, in: 8...32, step: 1)
  static let bubbleVertical = Tunable<CGFloat>("transcript.bubble.verticalPadding", "Bubble vertical padding", default: 10, in: 6...20, step: 1)
  static let bubbleCornerRadius = Tunable<CGFloat>("transcript.bubble.cornerRadius", "Bubble corner radius", default: 18, in: 8...28, step: 1)
  static let bubbleMaxFraction = Tunable<CGFloat>("transcript.bubble.maxFraction", "Bubble max width", default: 0.78, in: 0.55...0.95, step: 0.01)
  static let cardCornerRadius = Tunable<CGFloat>("transcript.card.cornerRadius", "Card corner radius", default: 14, in: 6...24, step: 1)

  // MARK: Typography (D-52)
  static let bodySize = Tunable<CGFloat>("transcript.typography.bodySize", "Body size (pt)", default: 17, in: 14...20, step: 0.5)
  static let bodyLeading = Tunable<CGFloat>("transcript.typography.bodyLeading", "Body leading (pt)", default: 4.5, in: 0...8, step: 0.5)
  static let bodyTone = Tunable<Double>("transcript.typography.bodyTone", "Body tone", default: 0.92, in: 0.75...1, step: 0.01)
  static let h1Size = Tunable<CGFloat>("transcript.typography.h1Size", "H1 size (pt)", default: 22, in: 18...28, step: 1)
  static let h2Size = Tunable<CGFloat>("transcript.typography.h2Size", "H2 size (pt)", default: 20, in: 16...24, step: 1)
  static let h3Size = Tunable<CGFloat>("transcript.typography.h3Size", "H3 size (pt)", default: 18, in: 12...20, step: 0.5)
  static let h3Weight = Tunable<DrawerFontWeight>("transcript.typography.h3Weight", "H3 weight", default: .bold)
  static let metaSize = Tunable<CGFloat>("transcript.typography.metaSize", "Used N & Working size (pt)", default: 17, in: 11...17, step: 0.5)
  static let listNumSize = Tunable<CGFloat>("transcript.typography.listNumSize", "List number size (pt)", default: 13, in: 11...17, step: 0.5)
  static let codeLeading = Tunable<CGFloat>("transcript.typography.codeLeading", "Code leading (pt)", default: 3, in: 0...6, step: 0.5)
  /// `0` (`MarkdownStyle.inheritedParagraphGap`) inherits `flowHalf * 2`; any
  /// positive value is used directly, whether tuned live or baked into `default:`.
  static let paragraphGap = Tunable<CGFloat>("transcript.typography.paragraphGap", "Paragraph gap (pt, 0 = 2 × flowHalf)", default: 0, in: 0...24, step: 1)

  /// Backwards-compatible alias for `maxFrameStep * 60` (points per second).
  static var arrivalSpeedPointsPerSecond: Double { maxFrameStep.value * 60 }

  /// Session view typography presets (D-52): 1 is what shipped (Refined
  /// Standard with Used N and Working kept at 17 pt body size), 2 is the
  /// pre-D-52 baseline.
  static let typography = TuningPresets("transcript.typography", "Typography", [
    TuningPreset("Today"),
    TuningPreset(
      "Before D-52",
      bodyLeading.preset(4), bodyTone.preset(1),
      h3Size.preset(17), h3Weight.preset(.semibold),
      codeLeading.preset(0)
    ),
    TuningPreset(
      "Crisp Technical",
      bodySize.preset(16), bodyLeading.preset(3.5), bodyTone.preset(0.88),
      h1Size.preset(20), h2Size.preset(17), h3Size.preset(13), h3Weight.preset(.semibold),
      metaSize.preset(12), codeLeading.preset(4), paragraphGap.preset(14)
    ),
    TuningPreset(
      "Editorial",
      bodyLeading.preset(5), bodyTone.preset(0.9),
      h1Size.preset(23), h3Size.preset(13), h3Weight.preset(.semibold),
      metaSize.preset(13), paragraphGap.preset(18)
    ),
  ])

  /// Card-sized choices: each variant resets only the family it names.
  static let cardPresets: [TuningPresets] = [
    TuningPresets("transcript.arrivals.presets", "Arrivals", resetting: [textFadeDuration.descriptor, workingFinale.descriptor, workingHandoff.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", textFadeDuration.preset(0.14), workingFinale.preset(0.4), workingHandoff.preset(0.24)),
      TuningPreset("Gentle", textFadeDuration.preset(0.26), workingFinale.preset(0.65), workingHandoff.preset(0.4)),
    ]),
    TuningPresets("transcript.growth.presets", "Growth", resetting: [growthMinDuration.descriptor, growthMaxDuration.descriptor, growthMaxFrameChange.descriptor, growthSoftEdge.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", growthMinDuration.preset(0.16), growthMaxDuration.preset(0.4), growthSoftEdge.preset(20)),
      TuningPreset("Gentle", growthMinDuration.preset(0.3), growthMaxDuration.preset(0.65), growthSoftEdge.preset(32)),
    ]),
    TuningPresets("transcript.follow.presets", "Following", resetting: [arrivalOmega.descriptor, viewportOmega.descriptor, maxFrameStep.descriptor, arrivalReach.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", arrivalOmega.preset(26), viewportOmega.preset(24)),
      TuningPreset("Gentle", arrivalOmega.preset(16), viewportOmega.preset(15), maxFrameStep.preset(15), arrivalReach.preset(2.25)),
    ]),
    TuningPresets("transcript.promotion.presets", "Steering", resetting: [promotionLabelRise.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", promotionLabelRise.preset(4)),
      TuningPreset("Gentle", promotionLabelRise.preset(5)),
    ]),
    TuningPresets("transcript.send.presets", "Sending", resetting: [sendFlightOmega.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", sendFlightOmega.preset(18)),
      TuningPreset("Gentle", sendFlightOmega.preset(11)),
    ]),
    TuningPresets("transcript.jump.presets", "Jump to Latest", resetting: [jumpDuration.descriptor, jumpReach.descriptor, jumpLead.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", jumpDuration.preset(0.35), jumpReach.preset(2)),
      TuningPreset("Gentle", jumpDuration.preset(0.65), jumpReach.preset(3), jumpLead.preset(1.75)),
    ]),
    TuningPresets("transcript.reveal.presets", "Return & Glow", resetting: [newMinDuration.descriptor, newMaxDuration.descriptor, agentGlowRise.descriptor, agentGlowDuration.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Snappy", newMinDuration.preset(0.2), newMaxDuration.preset(0.46), agentGlowRise.preset(0.05), agentGlowDuration.preset(1.05)),
      TuningPreset("Gentle", newMinDuration.preset(0.36), newMaxDuration.preset(0.76), agentGlowRise.preset(0.1), agentGlowDuration.preset(1.7)),
    ]),
    TuningPresets(
      "transcript.typography.presets", "Typography",
      resetting: [
        bodySize.descriptor, bodyLeading.descriptor, bodyTone.descriptor,
        h1Size.descriptor, h2Size.descriptor, h3Size.descriptor, h3Weight.descriptor,
        metaSize.descriptor, listNumSize.descriptor, codeLeading.descriptor, paragraphGap.descriptor,
      ],
      [TuningPreset("Native")] + Array(typography.presets.dropFirst())
    ),
  ]

  static func register(in store: TuningStore = .shared) {
    store.register(workingFinale, workingHandoff, textFadeDuration, growthMinDuration, growthMaxDuration)
    store.register(growthMaxFrameChange, growthSoftEdge)
    store.register(arrivalOmega, viewportOmega, maxFrameStep)
    store.register(arrivalReach)
    store.register(promotionLabelRise)
    store.register(sendFlightOmega, sendBubbleWaitMax, sendLiftSoftness, jumpDuration, sendImageDuration)
    store.register(jumpReach, jumpLead)
    store.register(newMinDuration, newMaxDuration, agentGlowRise, agentGlowDuration)
    store.register(dividerGlowLift, dividerGlowDuration)
    store.register(newOverflow)
    store.register(typography)
    AgentImageTunables.register(in: store)
    if store.isEnabled { for presets in cardPresets { store.register(presets) } }
    TextRevealTunables.register(in: store)
    TitleLoadingTunables.register(in: store)
    EmptyStateTunables.register(in: store)
    InlineLinkTunables.register(in: store)
    Motion.register(in: store)
    store.register(
      flowHalf, turnHalf, sectionHalf, contentGutter,
      bubbleVertical, bubbleCornerRadius, bubbleMaxFraction, cardCornerRadius
    )
    store.register(
      bodySize, bodyLeading, h1Size, h2Size, h3Size,
      metaSize, listNumSize, codeLeading, paragraphGap
    )
    store.register(bodyTone)
    store.register(h3Weight)
  }

  static func layoutSnapshot(in store: TuningStore = .shared) -> TranscriptLayoutTuning {
    let flow = store.value(of: flowHalf)
    return TranscriptLayoutTuning(
      flowHalf: flow,
      turnHalf: store.value(of: turnHalf),
      sectionHalf: store.value(of: sectionHalf),
      contentGutter: store.value(of: contentGutter),
      bubbleVertical: store.value(of: bubbleVertical),
      bubbleCornerRadius: store.value(of: bubbleCornerRadius),
      bubbleMaxFraction: store.value(of: bubbleMaxFraction),
      cardCornerRadius: store.value(of: cardCornerRadius),
      bodySize: store.value(of: bodySize),
      bodyLeading: store.value(of: bodyLeading),
      bodyTone: store.value(of: bodyTone),
      h1Size: store.value(of: h1Size),
      h2Size: store.value(of: h2Size),
      h3Size: store.value(of: h3Size),
      h3Weight: store.value(of: h3Weight),
      metaSize: store.value(of: metaSize),
      listNumSize: store.value(of: listNumSize),
      codeLeading: store.value(of: codeLeading),
      paragraphGap: MarkdownStyle.resolvedParagraphGap(
        paragraphGap: store.value(of: paragraphGap),
        flowHalf: flow
      ),
      linkStyle: InlineLinkStyle.resolved(store: store),
      linkMaxHeight: store.value(of: AgentImageTunables.linkMaxHeight)
    )
  }
}

/// The transcript's complete spacing vocabulary. Rows own their outer rhythm;
/// individual renderers only use values from this scale, so hosting-cell and
/// SwiftUI padding cannot accidentally compound.
enum TranscriptMetrics {
  static let compact: CGFloat = 4
  static let clustered: CGFloat = 8
  static var bubbleVertical: CGFloat { TranscriptTunables.bubbleVertical.value }
  static let standard: CGFloat = 12
  static var contentGutter: CGFloat { TranscriptTunables.contentGutter.value }
  static let turn: CGFloat = 20

  static var bubbleCornerRadius: CGFloat { TranscriptTunables.bubbleCornerRadius.value }
  /// Content surfaces: code, tables, cards, and images.
  static var cardCornerRadius: CGFloat { TranscriptTunables.cardCornerRadius.value }
  /// Controls inside sheets and cards: choices and fields.
  static let controlCornerRadius: CGFloat = 10
  /// Markdown code blocks and request commands: one mono family, sized to
  /// sit beside 17 pt body text.
  static let codeFont = Font.subheadline.monospaced()
  /// Denser tool commands, arguments, and output (the desktop app's 13 pt).
  static let toolFont = Font.footnote.monospaced()

  /// Used N, answered question rows, and Working (`metaSize`; 17 pt body by default).
  static func metaFont(weight: Font.Weight = .regular, dynamicTypeSize: DynamicTypeSize = .large) -> Font {
    let size = TranscriptTunables.metaSize.value
    if size == 17 { return weight == .regular ? .body : .body.weight(weight) }
    return MarkdownStyle.scaledFont(size: size, weight: weight, relativeTo: .body, dynamicTypeSize: dynamicTypeSize)
  }

  static var metaRollingFont: RollingNumberFont {
    let size = TranscriptTunables.metaSize.value
    return size == 17
      ? .textStyle(.body, monospacedDigits: true)
      : .system(size: size, relativeTo: .body, monospacedDigits: true)
  }
  static var maximumUserBubbleFraction: CGFloat { TranscriptTunables.bubbleMaxFraction.value }
  /// The widest the transcript and composer grow, gutters included. On an
  /// iPad's wider window they centre at this width, so lines stay readable;
  /// a phone is always narrower.
  static let readableColumnWidth: CGFloat = 720

  /// Rows meet at the sum of their halves, measured between line boxes:
  /// every row's frame is its content, with no hidden padding, and a larger
  /// hit target extends into the row's own halves (`rowHitTarget`).
  ///
  /// Within a reply, paragraphs, Used N, notices, and Working are 16 apart,
  /// like paragraphs inside one Markdown message.
  static var flowHalf: CGFloat { TranscriptTunables.flowHalf.value }
  /// A user message is 20 from the reply around it.
  static var turnHalf: CGFloat { TranscriptTunables.turnHalf.value }
  /// A compaction is a context boundary: 24 from its neighbours.
  static var sectionHalf: CGFloat { TranscriptTunables.sectionHalf.value }
}
