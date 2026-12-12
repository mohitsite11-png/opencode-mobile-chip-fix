import SwiftUI

/// How a session link (`SessionLink`) draws: a small rounded rect in the
/// line with a leading glyph (a session, or a subagent's branch), never blue
/// link text. Kit picked the glyph look on D-131.
nonisolated enum SessionChipLayout {
  /// No-break padding in the surrounding font: the glyph sits in a figure
  /// space, as far from the leading edge as from the top and bottom.
  static let leadingPad = "\u{00A0}\u{2007}\u{00A0}"
  static let trailingPad = "\u{00A0}\u{202F}"
}

/// Developer Mode → Tuning → Transcript → Session Links.
nonisolated enum SessionLinkTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Session Link"]

  /// The chip's corner radius at body size (17 pt); it scales with the text.
  static let radius = Tunable<CGFloat>("transcript.sessionLink.radius", "Chip corner radius (pt at body size)", default: 4.5, in: 0...10, step: 0.25)
  /// The chip's height and how far its centre sits above the baseline, in ems.
  static let height = Tunable<CGFloat>("transcript.sessionLink.height", "Chip height (em)", default: 1.16, in: 0.9...1.3, step: 0.01)
  static let rise = Tunable<CGFloat>("transcript.sessionLink.rise", "Chip centre above baseline (em)", default: 0.31, in: 0.2...0.45, step: 0.005)
  static let fill = Tunable<Double>("transcript.sessionLink.fill", "Chip fill opacity", default: 0.08, in: 0.02...0.25, step: 0.005)

  /// The radius options on the decision after D-131, at body size.
  static let options = TuningPresets("transcript.sessionLink", "Session Links", [
    TuningPreset("3 pt", radius.preset(3)),
    TuningPreset("4.5 pt", radius.preset(4.5)),
    TuningPreset("6 pt", radius.preset(6)),
  ])

  static func register(in store: TuningStore = .shared) {
    store.register(options)
    store.register(radius, height, rise)
    store.register(fill)
  }

  /// The corner radius for text whose em is `em`.
  static func cornerRadius(em: CGFloat) -> CGFloat {
#if DEBUG
    if let launchRadius { return launchRadius * em / 17 }
#endif
    return radius.value * em / 17
  }

#if DEBUG
  /// A lab run's radius: `-lab-session-chip-radius 6`.
  private static let launchRadius: CGFloat? = {
    let args = ProcessInfo.processInfo.arguments
    guard let index = args.firstIndex(of: "-lab-session-chip-radius"), index + 1 < args.count else { return nil }
    return Double(args[index + 1]).map { CGFloat($0) }
  }()
#endif
}

/// One chip in a reply's text, on its padding and label.
nonisolated struct SessionChip: Hashable, Sendable {
  var id: String
  /// The short ID of a session not (or not yet) known.
  var muted: Bool
  var isSubagent: Bool
}

nonisolated enum SessionChipKey: AttributedStringKey {
  typealias Value = SessionChip
  static let name = "OpenCode.sessionChip"
}

/// Tags a chip's glyphs in the `Text` for `SessionChipRenderer`.
nonisolated struct SessionChipTag: TextAttribute {
  var chip: SessionChip
}

/// The chip's box around a run of text, shared by the renderer and the
/// pressed highlight (`LinkHitLayout.sessionChipRects`) so both agree.
nonisolated enum SessionChipMetrics {
  /// SF's ascent plus descent, in ems: a run's em from its typographic bounds.
  static let lineEms: CGFloat = 1.178

  static func box(minX: CGFloat, maxX: CGFloat, baseline: CGFloat, em: CGFloat) -> CGRect {
    let height = em * SessionLinkTunables.height.value
    let centre = baseline - em * SessionLinkTunables.rise.value
    return CGRect(x: minX, y: centre - height / 2, width: maxX - minX, height: height)
  }

  /// Continuous corners, the radius scaled with the text.
  static func shape(_ box: CGRect, em: CGFloat) -> Path {
    RoundedRectangle(cornerRadius: min(SessionLinkTunables.cornerRadius(em: em), box.height / 2), style: .continuous).path(in: box)
  }
}

enum SessionChipText {
  /// `attributed` as `Text`, each chip tagged for `SessionChipRenderer` and
  /// the rest built by `rest` (Link Icons' slots). Nil when it has no chip.
  /// A chip drawn clear (a reveal's held prefix) stays untagged, so only the
  /// layer that shows it draws its capsule.
  static func text(_ attributed: AttributedString, rest: (AttributedString) -> Text) -> Text? {
    var result: Text?
    func add(_ text: Text) {
      result = result.map { Text("\($0)\(text)") } ?? text
    }
    var cursor = attributed.startIndex
    var found = false
    for (chip, range) in attributed.runs[SessionChipKey.self] {
      guard let chip else { continue }
      found = true
      if cursor < range.lowerBound { add(rest(AttributedString(attributed[cursor..<range.lowerBound]))) }
      let piece = AttributedString(attributed[range])
      let drawn = !piece.runs.contains { $0.foregroundColor == .clear }
      add(drawn ? Text(piece).customAttribute(SessionChipTag(chip: chip)) : Text(piece))
      cursor = range.upperBound
    }
    guard found else { return nil }
    if cursor < attributed.endIndex { add(rest(AttributedString(attributed[cursor...]))) }
    return result
  }

  static func contains(_ attributed: AttributedString) -> Bool {
    attributed.runs[SessionChipKey.self].contains { $0.0 != nil }
  }
}

/// Draws each tagged chip's rounded rect under its text, and its glyph over
/// the leading end. Layout is the text's own, so taps, holds and selection
/// (`LinkHitLayout`) land where the chip shows.
nonisolated struct SessionChipRenderer: TextRenderer {
  var fill: Double

  private struct Drawn {
    var chip: SessionChip
    var minX: CGFloat
    var maxX: CGFloat
    var baseline: CGFloat
    var em: CGFloat
  }

  func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
    for line in layout {
      var chips: [Drawn] = []
      for run in line {
        guard let tag = run[SessionChipTag.self] else { continue }
        let bounds = run.typographicBounds
        let em = (bounds.ascent + bounds.descent) / SessionChipMetrics.lineEms
        if var last = chips.last, last.chip == tag.chip, abs(last.maxX - bounds.rect.minX) < 1 {
          last.maxX = bounds.rect.maxX
          // The padding's font sets the box, not a smaller code label.
          if em > last.em { last.em = em; last.baseline = bounds.origin.y }
          chips[chips.count - 1] = last
        } else {
          chips.append(Drawn(chip: tag.chip, minX: bounds.rect.minX, maxX: bounds.rect.maxX, baseline: bounds.origin.y, em: em))
        }
      }
      for chip in chips { background(chip, in: &ctx) }
      for run in line {
        guard let tag = run[SessionChipTag.self] else {
          ctx.draw(run)
          continue
        }
        // SwiftUI tints link runs whatever their colour: the glyphs mask
        // the chip's own ink instead.
        let ink = tag.chip.muted ? ThemePalette.secondaryText : ThemePalette.text
        let bounds = run.typographicBounds.rect.insetBy(dx: -4, dy: -4)
        ctx.drawLayer { layer in
          layer.clipToLayer { mask in mask.draw(run) }
          layer.fill(Path(bounds), with: .color(ink))
        }
      }
      for chip in chips { glyph(chip, in: &ctx) }
    }
  }

  private func box(_ chip: Drawn) -> CGRect {
    SessionChipMetrics.box(minX: chip.minX, maxX: chip.maxX, baseline: chip.baseline, em: chip.em)
  }

  /// Ink at `opacity` in light mode; dark mode blooms, so a little more.
  private func ink(_ opacity: Double, _ ctx: GraphicsContext) -> Color {
    let dark = ctx.environment.colorScheme == .dark
    let contrast = ctx.environment.colorSchemeContrast == .increased ? 1.8 : 1
    return ThemePalette.text.opacity(min(1, opacity * (dark ? 1.6 : 1) * contrast))
  }

  private func background(_ chip: Drawn, in ctx: inout GraphicsContext) {
    let shape = SessionChipMetrics.shape(box(chip), em: chip.em)
    ctx.fill(shape, with: .color(ink(fill * (chip.chip.muted ? 0.6 : 1), ctx)))
  }

  private func glyph(_ chip: Drawn, in ctx: inout GraphicsContext) {
    let rect = box(chip)
    // As far from the leading edge as from the top and bottom.
    let centre = CGPoint(x: rect.minX + rect.height / 2, y: rect.midY)
    let name = chip.chip.muted ? "number" : chip.chip.isSubagent ? "arrow.turn.down.right" : "bubble.left.fill"
    var image = ctx.resolve(Image(systemName: name))
    image.shading = .color(ThemePalette.secondaryText.opacity(chip.chip.muted ? 0.7 : 1))
    let side = chip.em * 0.6
    let size = image.size
    let fit = min(side / max(size.width, 1), side / max(size.height, 1))
    let drawn = CGSize(width: size.width * fit, height: size.height * fit)
    ctx.draw(image, in: CGRect(x: centre.x - drawn.width / 2, y: centre.y - drawn.height / 2, width: drawn.width, height: drawn.height))
  }
}

extension View {
  /// Draws `text`'s session chips; leaves text without them alone.
  func sessionChips(_ text: AttributedString) -> some View {
    sessionChips(drawn: SessionChipText.contains(text))
  }

  @ViewBuilder
  func sessionChips(drawn: Bool) -> some View {
    if drawn {
      textRenderer(SessionChipRenderer(fill: SessionLinkTunables.fill.value))
    } else {
      self
    }
  }
}

/// A sent message's body text with its `@session:<id>` mentions (as desktop
/// sends them) drawn as session chips showing their titles.
struct SessionMentionText: View {
  let text: String
  @Environment(\.sessionLinks) private var sessionLinks

  static func chips(_ text: String, context: SessionLinkContext) -> SessionLinkText? {
    SessionLink.marked(plain: text).flatMap { SessionLinkText.present($0, targets: context.targets) }
  }

  /// The text as shown, titles in place of the tokens.
  static func shown(_ text: String, context: SessionLinkContext) -> String {
    chips(text, context: context).map { String($0.text.characters) } ?? text
  }

  var body: some View {
    let mentions = Self.chips(text, context: sessionLinks)
    (mentions.flatMap { SessionChipText.text($0.text) { Text($0) } } ?? Text(text))
      .font(.body)
      .sessionChips(mentions?.text ?? AttributedString())
      .reportsSessionLinks(mentions?.ids ?? [], to: sessionLinks)
  }
}
