import SwiftUI
import UIKit

/// The drawer's grid. Row surfaces (highlights, search, the floating
/// controls) stand `rowEdge` in from the drawer's sides, and everything at a
/// row's start (titles, headers, shortcut symbols) begins `textInset`
/// inside that, on one leading edge 20 pt in. Status sits at the trailing
/// end, `trailingInset` inside the row, under the search button.
enum DrawerMetrics {
  static var rowEdge: CGFloat { DrawerTunables.rowEdge.value }
  static var textInset: CGFloat { DrawerTunables.textInset.value }
  static var trailingInset: CGFloat { DrawerTunables.trailingInset.value }
  /// The one leading edge.
  static var leadingEdge: CGFloat { rowEdge + textInset }
  /// A row's highlight, and the one shape its hold lifts.
  static var rowCornerRadius: CGFloat { DrawerTunables.rowCornerRadius.value }
  /// A session or shortcut row's height.
  static var rowHeight: CGFloat { DrawerTunables.rowHeight.value }
}

/// Pinned or Recents, in the header's size, weight, tone, case and
/// tracking. At the defaults: a semibold heading in secondary.
struct DrawerSectionTitle: View {
  let title: LocalizedStringKey

  var body: some View {
    let style = DrawerTunables.sectionFont.value
    let weight = DrawerTunables.headerWeight.value
    let tracking = DrawerTunables.headerTracking.value
    let text = (tracking > 0 ? Text(title).tracking(tracking) : Text(title))
      .font(font(style: style, weight: weight))
      .foregroundStyle(DrawerTunables.sectionTone.value.style)
    if DrawerTunables.headerCase.value == .uppercase {
      text.textCase(.uppercase)
    } else {
      text
    }
  }

  func font(style: DrawerTextStyle, weight: DrawerFontWeight) -> Font {
    let font = weight == .semibold ? style.heading : style.font.weight(weight.weight)
    return DrawerTunables.headerCase.value == .smallCaps ? font.smallCaps() : font
  }
}

/// A Dynamic Type style for the drawer's text, so tuning a size keeps it
/// scaling.
nonisolated enum DrawerTextStyle: String, TunableChoice {
  case title, title2, title3, headline, body, callout, subheadline, footnote

  var font: Font {
    switch self {
    case .title: .title
    case .title2: .title2
    case .title3: .title3
    case .headline: .headline
    case .body: .body
    case .callout: .callout
    case .subheadline: .subheadline
    case .footnote: .footnote
    }
  }

  /// A heading at this size: Headline is already semibold.
  var heading: Font {
    self == .headline ? .headline : font.weight(.semibold)
  }

  var uiTextStyle: UIFont.TextStyle {
    switch self {
    case .title: .title1
    case .title2: .title2
    case .title3: .title3
    case .headline: .headline
    case .body: .body
    case .callout: .callout
    case .subheadline: .subheadline
    case .footnote: .footnote
    }
  }
}

/// A drawer label's tone: the system's label colours, so Increase
/// Contrast and both appearances come with them.
nonisolated enum DrawerTone: String, TunableChoice {
  case primary, secondary, tertiary

  var style: HierarchicalShapeStyle {
    switch self {
    case .primary: .primary
    case .secondary: .secondary
    case .tertiary: .tertiary
    }
  }

  var uiColor: UIColor {
    switch self {
    case .primary: .label
    case .secondary: .secondaryLabel
    case .tertiary: .tertiaryLabel
    }
  }
}

/// A drawer row title's weight.
nonisolated enum DrawerFontWeight: String, TunableChoice {
  case regular, medium, semibold, bold

  var weight: Font.Weight {
    switch self {
    case .regular: .regular
    case .medium: .medium
    case .semibold: .semibold
    case .bold: .bold
    }
  }

  var uiWeight: UIFont.Weight {
    switch self {
    case .regular: .regular
    case .medium: .medium
    case .semibold: .semibold
    case .bold: .bold
    }
  }
}

/// How a session row's title reads (D-51, Quiet Hierarchy): the selected
/// row semibold; unread, waiting and running rows at `unreadWeight` in full
/// primary; read rows regular, dimmed to `readOpacity` (full primary under
/// Increase Contrast); muted rows secondary.
nonisolated enum DrawerRowEmphasis: Equatable {
  case selected, active, read, muted

  init(selected: Bool, muted: Bool, indicator: HomeFeature.State.Indicator) {
    if selected { self = .selected }
    else if muted { self = .muted }
    else if indicator == .none { self = .read }
    else { self = .active }
  }

  var weight: UIFont.Weight { weight() }

  func weight(
    unread: DrawerFontWeight = DrawerTunables.unreadWeight.value,
    read: DrawerFontWeight = DrawerTunables.readWeight.value
  ) -> UIFont.Weight {
    switch self {
    case .selected: .semibold
    case .active: unread.uiWeight
    case .read: read.uiWeight
    case .muted: .regular
    }
  }

  func opacity(
    increasedContrast: Bool,
    readOpacity: CGFloat = DrawerTunables.readOpacity.value
  ) -> CGFloat {
    self == .read && !increasedContrast ? readOpacity : 1
  }
}

/// How the Pinned and Recents headers are cased.
nonisolated enum DrawerHeaderCase: String, TunableChoice {
  case titleCase, smallCaps, uppercase
}

/// How the selected row is marked: a quiet fill (shipped), the accent
/// colour's fill with white text (an iPad sidebar), an outline, or a bar
/// at the leading edge.
nonisolated enum DrawerSelectionStyle: String, TunableChoice {
  case fill, tint, outline, bar
}

/// How a held row looks while its menu is up: its own size and place on a
/// raised surface with the dragged row's shadow, or as it is, no surface or
/// shadow.
nonisolated enum DrawerHoldStyle: String, TunableChoice {
  case inPlace, flat
}

/// What sits between the shortcuts, Pinned and Recents: a header, a gap
/// alone, or a hairline.
nonisolated enum DrawerSectionBreak: String, TunableChoice {
  case header, gap, hairline
}

/// The drawer's spacing (Tuning Panel → Drawer). The defaults are what
/// shipped; the leading edge is derived (`rowEdge + textInset`), so the
/// title, headers, shortcuts and rows stay on one edge however they're set.
nonisolated extension DrawerTunables {
  static let rowHeight = Tunable<CGFloat>("drawer.row.height", "Row height", default: 44, in: 28...72, step: 1)
  static let rowGap = Tunable<CGFloat>("drawer.row.gap", "Gap between rows", default: 0, in: 0...16, step: 1)
  static let rowEdge = Tunable<CGFloat>("drawer.row.edge", "Highlight from the sides", default: 10, in: 0...32, step: 1)
  static let textInset = Tunable<CGFloat>("drawer.row.textInset", "Text inside the highlight", default: 10, in: 0...24, step: 1)
  static let trailingInset = Tunable<CGFloat>("drawer.row.trailingInset", "Status inside the highlight", default: 12, in: 0...32, step: 1)
  static let rowCornerRadius = Tunable<CGFloat>("drawer.row.cornerRadius", "Highlight corner radius", default: 10, in: 0...24, step: 1)
  static let rowFont = Tunable<DrawerTextStyle>("drawer.row.font", "Row text", default: .body)
  static let sectionAbove = Tunable<CGFloat>("drawer.section.above", "Room above a header", default: 18, in: 0...40, step: 1)
  static let sectionHeight = Tunable<CGFloat>("drawer.section.height", "Header height", default: 34, in: 16...60, step: 1)
  static let sectionBelow = Tunable<CGFloat>("drawer.section.below", "Room below a header", default: 4, in: 0...24, step: 1)
  static let sectionFont = Tunable<DrawerTextStyle>("drawer.section.font", "Header text", default: .headline)
  static let sectionTone = Tunable<DrawerTone>("drawer.section.tone", "Header tone", default: .secondary)
  static let unreadWeight = Tunable<DrawerFontWeight>("drawer.row.unreadWeight", "Unread and waiting weight", default: .medium)
  static let readOpacity = Tunable<CGFloat>("drawer.row.readOpacity", "Read row tone", default: 0.86, in: 0.65...1, step: 0.01)
  static let countFont = Tunable<DrawerTextStyle>("drawer.shortcuts.countFont", "Catch Up count", default: .subheadline)
  static let shortcutsTop = Tunable<CGFloat>("drawer.shortcuts.top", "Room above Catch Up", default: 4, in: 0...24, step: 1)
  static let shortcutsGap = Tunable<CGFloat>("drawer.shortcuts.gap", "Catch Up to What’s New", default: 0, in: 0...16, step: 1)
  static let shortcutsBelow = Tunable<CGFloat>("drawer.shortcuts.below", "Room below the shortcuts", default: 0, in: 0...32, step: 1)
  static let headerBottom = Tunable<CGFloat>("drawer.header.bottom", "Title band below", default: 4, in: 0...24, step: 1)
  static let searchGap = Tunable<CGFloat>("drawer.header.searchGap", "Title to search", default: 12, in: 0...32, step: 1)
  static let titleFont = Tunable<DrawerTextStyle>("drawer.header.font", "Title text", default: .title)
  static let footerHeight = Tunable<CGFloat>("drawer.footer.height", "Button height", default: 50, in: 44...64, step: 1)
  static let footerPadding = Tunable<CGFloat>("drawer.footer.padding", "New Session padding", default: 18, in: 8...32, step: 1)
  /// New Session's symbol starts as far from the pill's end as it sits from
  /// the top: `(height − glyph) / 2` less the symbol's own side bearing, both
  /// scaled with the text (OC-477).
  static let footerGlyphBearing = Tunable<CGFloat>("drawer.footer.glyphBearing", "New Session glyph bearing (pt)", default: 2.75, in: -4...8, step: 0.25)
  static let footerGlyphRise = Tunable<CGFloat>("drawer.footer.glyphRise", "New Session glyph lift (pt)", default: 0.75, in: -3...3, step: 0.25)

  // The list's style beyond spacing (Sidebar Style, below). Each default is
  // what shipped, and each takes the shipped code path at its default.
  static let headerWeight = Tunable<DrawerFontWeight>("drawer.list.headerWeight", "Header weight", default: .semibold)
  static let headerCase = Tunable<DrawerHeaderCase>("drawer.list.headerCase", "Header case", default: .titleCase)
  static let headerTracking = Tunable<CGFloat>("drawer.list.headerTracking", "Header tracking", default: 0, in: 0...3, step: 0.1)
  static let sectionBreak = Tunable<DrawerSectionBreak>("drawer.list.sectionBreak", "Pinned and Recents", default: .header)
  static let sectionGap = Tunable<CGFloat>("drawer.list.sectionGap", "Gap between sections", default: 16, in: 0...48, step: 1)
  static let unreadTone = Tunable<DrawerTone>("drawer.list.unreadTone", "Unread and waiting tone", default: .primary)
  static let readWeight = Tunable<DrawerFontWeight>("drawer.list.readWeight", "Read weight", default: .regular)
  static let selection = Tunable<DrawerSelectionStyle>("drawer.list.selection", "Selected row", default: .fill)
  static let selectionOpacity = Tunable<Double>("drawer.list.selectionOpacity", "Selected fill", default: 0.14, in: 0.04...0.4, step: 0.01)
  static let searchSize = Tunable<CGFloat>("drawer.list.searchSize", "Search button size", default: 44, in: 44...56, step: 1)
  static let projectIconSize = Tunable<CGFloat>("drawer.projectIcon.size", "Project icon size", default: 20, in: 16...28, step: 1)
  static let projectIconCornerRadius = Tunable<CGFloat>("drawer.projectIcon.cornerRadius", "Project icon corner radius", default: 5.5, in: 2...10, step: 0.5)
  static let projectIconGap = Tunable<CGFloat>("drawer.projectIcon.gap", "Project icon to title", default: 9, in: 4...16, step: 0.5)
  /// The tile's lighting (D-137 Lit Glass Edge): a specular highlight from
  /// the top, a 0.5 pt white edge fading toward the bottom, a contact shadow.
  static let projectIconHighlight = Tunable<Double>("drawer.projectIcon.highlight", "Project icon highlight", default: 0.3, in: 0...0.6, step: 0.01)
  static let projectIconEdgeOpacity = Tunable<Double>("drawer.projectIcon.edgeOpacity", "Project icon edge", default: 0.6, in: 0...1, step: 0.05)
  static let projectIconShadow = Tunable<Double>("drawer.projectIcon.shadow", "Project icon shadow", default: 1, in: 0...2, step: 0.05)
  /// A long title fades out over its last `titleFade` points instead of an
  /// ellipsis, ending at the row's trailing inset, or `statusGap` before a
  /// status indicator.
  static let titleFade = Tunable<CGFloat>("drawer.row.titleFade", "Title fade width", default: 20, in: 0...64, step: 1)
  static let statusGap = Tunable<CGFloat>("drawer.row.statusGap", "Title fade to status", default: 4, in: 0...20, step: 1)
  /// While the time reveal slides the rows, they fade out at the card's edge
  /// (`DrawerListSessionCell`): the fade moves onto the edge over the first
  /// `revealFadeRamp` points of slide and reaches full strength on
  /// `Motion.swap`.
  static let revealFadeRamp = Tunable<CGFloat>("drawer.row.revealFadeRamp", "Card fade slide-in", default: 32, in: 1...80, step: 1)
  /// The dragged row (`DrawerLiftedRow`): it grows by `pinLiftScale` and
  /// casts a shadow as it lifts (`Motion.microIn`), then springs from the
  /// finger's release velocity into its slot (`Motion.release`).
  static let pinLiftScale = Tunable<CGFloat>("drawer.pin.liftScale", "Dragged row grow", default: 1.03, in: 1...1.12, step: 0.005)
  static let pinLiftShadow = Tunable<Double>("drawer.pin.liftShadow", "Dragged row shadow", default: 0.3, in: 0...0.8, step: 0.01)
  static let pinLiftShadowY = Tunable<CGFloat>("drawer.pin.liftShadowY", "Dragged row shadow drop", default: 6, in: 0...24, step: 0.5)
  static let pinLiftShadowRadius = Tunable<CGFloat>("drawer.pin.liftShadowRadius", "Dragged row shadow blur", default: 14, in: 0...40, step: 0.5)
  /// Holding the dragged row within `pinEdgeBand` of the list's top or
  /// bottom scrolls it, up to `pinEdgeSpeed` points a second at the edge.
  static let pinEdgeBand = Tunable<CGFloat>("drawer.pin.edgeBand", "Drag scroll edge", default: 64, in: 24...140, step: 1)
  static let pinEdgeSpeed = Tunable<CGFloat>("drawer.pin.edgeSpeed", "Drag scroll speed", default: 900, in: 100...2400, step: 10)
  static let holdStyle = Tunable<DrawerHoldStyle>("drawer.hold.style", "Held row", default: .inPlace)
  /// How long a held row's menu takes to fold away once an action is
  /// chosen (UIKit's own fold; it reports the menu's end much later). Then
  /// the list applies the change and the row moves.
  static let holdFold = Tunable<Double>("drawer.hold.fold", "Menu fold before the row moves", default: 0.14, in: 0...0.6, step: 0.01)

  /// Whole layouts to compare, by number; 1 is what shipped.
  static let spacing = TuningPresets("drawer.spacing", "Spacing", [
    TuningPreset("Today"),
    TuningPreset(
      "Compact",
      rowHeight.preset(38), rowEdge.preset(8), textInset.preset(8), rowFont.preset(.callout),
      sectionAbove.preset(4), sectionHeight.preset(28), sectionBelow.preset(2), sectionFont.preset(.footnote),
      shortcutsTop.preset(2), headerBottom.preset(2), searchGap.preset(8), titleFont.preset(.title3),
      footerHeight.preset(44), footerPadding.preset(14), topGap.preset(2), bottomGap.preset(8),
      // Less room under the title: a shorter fade, so the first row isn't in it.
      fade.preset(16)
    ),
    TuningPreset(
      "Comfortable",
      rowHeight.preset(48), rowGap.preset(2), rowEdge.preset(12), rowCornerRadius.preset(14),
      sectionAbove.preset(14), sectionHeight.preset(36), sectionBelow.preset(6), sectionFont.preset(.subheadline),
      shortcutsTop.preset(6), shortcutsGap.preset(2), shortcutsBelow.preset(4),
      headerBottom.preset(6), titleFont.preset(.title2), topGap.preset(6), bottomGap.preset(14)
    ),
    TuningPreset(
      "Airy",
      rowHeight.preset(52), rowGap.preset(4), rowEdge.preset(16), textInset.preset(12), trailingInset.preset(14),
      rowCornerRadius.preset(16), sectionAbove.preset(22), sectionHeight.preset(40), sectionBelow.preset(8), sectionFont.preset(.title3),
      shortcutsTop.preset(8), shortcutsGap.preset(4), shortcutsBelow.preset(10), headerBottom.preset(8),
      searchGap.preset(16), footerHeight.preset(54), footerPadding.preset(22),
      topGap.preset(10), bottomGap.preset(18)
    ),
  ])

  /// Whole sidebar styles (the Mac page's Sidebar Style card, and chips on
  /// the phone), each one coherent: 1 is what shipped (D-66's Sidebar Grey),
  /// 2 the D-51 Quiet Hierarchy it replaced. They own every knob of the
  /// list's look, rows, headers, shortcuts and the title row alike.
  static let listStyles = TuningPresets(
    "drawer.list.presets", "Sidebar Style",
    resetting: [
      rowHeight, rowGap, rowEdge, textInset, trailingInset, rowCornerRadius, sectionAbove, sectionHeight, sectionBelow,
      readOpacity, shortcutsTop, shortcutsGap, shortcutsBelow, headerBottom, searchGap, headerTracking, sectionGap,
      searchSize,
    ].map(\.descriptor) + [rowFont, sectionFont, countFont, titleFont].map(\.descriptor)
      + [sectionTone.descriptor, unreadTone.descriptor, unreadWeight.descriptor, readWeight.descriptor, headerWeight.descriptor,
         headerCase.descriptor, sectionBreak.descriptor, selection.descriptor, selectionOpacity.descriptor],
    [
      TuningPreset("Today"),
      // D-51's list, shipped until D-66: subheadline headers, less room
      // above them, a title2 title.
      TuningPreset(
        "Quiet Hierarchy",
        rowEdge.preset(12), textInset.preset(8), rowCornerRadius.preset(12), sectionFont.preset(.subheadline),
        sectionAbove.preset(8), sectionHeight.preset(36), titleFont.preset(.title2)
      ),
      // Slack's and Linear's lists: short rows, small headers, a smaller title.
      TuningPreset(
        "Compact",
        rowHeight.preset(38), rowEdge.preset(8), textInset.preset(8), trailingInset.preset(10), rowCornerRadius.preset(9), rowFont.preset(.callout),
        sectionAbove.preset(6), sectionHeight.preset(26), sectionBelow.preset(2), sectionFont.preset(.footnote), countFont.preset(.footnote),
        shortcutsTop.preset(2), headerBottom.preset(2), searchGap.preset(8), titleFont.preset(.title3)
      ),
      // Things: taller rows and a lot more room between sections.
      TuningPreset(
        "Airy",
        rowHeight.preset(52), rowGap.preset(4), rowEdge.preset(16), textInset.preset(12), trailingInset.preset(14), rowCornerRadius.preset(16),
        sectionAbove.preset(28), sectionHeight.preset(40), sectionBelow.preset(8),
        shortcutsTop.preset(8), shortcutsGap.preset(4), shortcutsBelow.preset(10), headerBottom.preset(8),
        searchGap.preset(16), searchSize.preset(48), selectionOpacity.preset(0.1)
      ),
      // Reader: small tracked capitals over the sections, a bar for the
      // selected row, and read rows set well back from unread ones.
      TuningPreset(
        "Editorial",
        rowHeight.preset(46), rowEdge.preset(12), textInset.preset(8), rowCornerRadius.preset(12),
        sectionAbove.preset(22), sectionHeight.preset(30), sectionBelow.preset(6), sectionFont.preset(.footnote),
        headerCase.preset(.uppercase), headerTracking.preset(1.2), unreadWeight.preset(.semibold), readOpacity.preset(0.72),
        selection.preset(.bar), countFont.preset(.footnote)
      ),
      // Mail: taller rows, unread set by weight rather than read rows dimmed,
      // and hairlines between sections.
      TuningPreset(
        "Mail",
        rowHeight.preset(60), rowEdge.preset(12), textInset.preset(8), sectionBreak.preset(.hairline), sectionGap.preset(12),
        sectionFont.preset(.subheadline), sectionAbove.preset(8), sectionHeight.preset(36), titleFont.preset(.title2),
        unreadWeight.preset(.semibold), readOpacity.preset(1), selectionOpacity.preset(0.12)
      ),
      // An iPad sidebar: Today with bold primary headers and the accent
      // colour behind the selected row.
      TuningPreset("Sidebar", sectionTone.preset(.primary), headerWeight.preset(.bold), selection.preset(.tint)),
    ]
  )

  static let layoutCardPresets: [TuningPresets] = [
    listStyles,
    TuningPresets("drawer.footer.presets", "Footer", resetting: [footerHeight.descriptor, footerPadding.descriptor, footerGlyphBearing.descriptor, footerGlyphRise.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Tight", footerHeight.preset(44), footerPadding.preset(14)),
      TuningPreset("Airy", footerHeight.preset(54), footerPadding.preset(22)),
    ]),
  ]
}

/// A drawer shortcut row in the session rows’ style: a tinted symbol that
/// starts on the drawer's leading edge, its title, and a trailing accessory
/// in the session rows' status place.
struct DrawerShortcutLabel<Title: View, Accessory: View>: View {
  let systemImage: String
  @ViewBuilder let title: Title
  @ViewBuilder let accessory: Accessory
  @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: systemImage)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.tint)
        .frame(width: min(symbolWidth, 30), alignment: .leading)
        .accessibilityHidden(true)
      title
        .lineLimit(1)
      Spacer(minLength: 4)
      accessory
        .frame(minWidth: 18)
    }
    .font(DrawerTunables.rowFont.value.font)
    .padding(.leading, DrawerMetrics.textInset)
    .padding(.trailing, DrawerMetrics.trailingInset)
    .frame(maxWidth: .infinity, minHeight: DrawerMetrics.rowHeight, alignment: .leading)
    .contentShape(.rect(cornerRadius: DrawerMetrics.rowCornerRadius))
  }
}

extension DrawerShortcutLabel where Title == Text {
  init(title: LocalizedStringKey, systemImage: String, @ViewBuilder accessory: () -> Accessory) {
    self.init(systemImage: systemImage, title: { Text(title) }, accessory: accessory)
  }
}

/// The Catch Up row's hold menu (Mark All as Read), offered only while it
/// has something to do. Session rows use `DrawerRowInteraction` instead.
struct RecentRowMenu<Items: View>: ViewModifier {
  let enabled: Bool
  @ViewBuilder let items: () -> Items

  @ViewBuilder func body(content: Content) -> some View {
    if enabled { content.contextMenu { items() } }
    else { content }
  }
}

nonisolated enum DrawerSectionHeaderKind: Hashable, Sendable {
  case pinned
  case recents
}

/// Marks a Pinned or Recents section header cell so `DrawerPinDrag` can measure
/// and shift section headers in lockstep with session rows.
enum DrawerSectionHeaderTag {
  final class MarkerView: UIView {
    var kind: DrawerSectionHeaderKind = .recents
  }
}

/// The empty-pins drop zone shown at the top of the session list while dragging
/// an unpinned row upward when nothing is pinned yet.
struct DrawerEmptyPinDropZone: View {
  let openProgress: CGFloat
  let hoverProgress: CGFloat
  let headerHeight: CGFloat
  let reducedMotion: Bool

  var body: some View {
    let rowGap = DrawerTunables.rowGap.value
    let rowHeight = DrawerMetrics.rowHeight
    let cornerRadius = DrawerMetrics.rowCornerRadius
    let hovered = hoverProgress >= 0.45
    VStack(spacing: 0) {
      headerView(progress: openProgress)
      HStack(spacing: 8) {
        Image(systemName: hovered ? "pin.fill" : "pin")
          .font(DrawerTunables.rowFont.value.font.weight(.medium))
          .foregroundStyle(hovered ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
          .scaleEffect(reducedMotion ? 1 : (0.9 + 0.14 * hoverProgress))
          .rotationEffect(.degrees(reducedMotion ? 0 : Double((1 - hoverProgress) * 16)))
          .frame(width: 20, alignment: .leading)
        Text("Drop to Pin")
          .font(DrawerTunables.rowFont.value.font.weight(hovered ? .medium : .regular))
          .foregroundStyle(hovered ? .primary : .secondary)
          .lineLimit(1)
        Spacer(minLength: 4)
      }
      .padding(.leading, DrawerMetrics.textInset)
      .padding(.trailing, DrawerMetrics.trailingInset)
      .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
      .background {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
          .fill(
            hovered
              ? Color.accentColor.opacity(0.11 * Double(hoverProgress))
              : Color.primary.opacity(0.04 * Double(openProgress))
          )
          .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
              .strokeBorder(
                hovered
                  ? Color.accentColor.opacity(0.32 * Double(hoverProgress))
                  : Color.primary.opacity(0.11 * Double(openProgress)),
                style: StrokeStyle(lineWidth: 1, dash: hovered ? [] : [4, 3])
              )
          }
      }
      .padding(.horizontal, DrawerMetrics.rowEdge)
      .padding(.vertical, rowGap / 2)
      .opacity(Double(openProgress))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Drop to Pin")
    .accessibilityIdentifier("drawer-empty-pin-drop-zone")
  }

  @ViewBuilder
  private func headerView(progress: CGFloat) -> some View {
    if DrawerTunables.sectionBreak.value == .header {
      DrawerSectionTitle(title: "Pinned")
        .opacity(Double(progress))
        .frame(maxWidth: .infinity, minHeight: DrawerTunables.sectionHeight.value, alignment: .bottomLeading)
        .padding(.top, DrawerTunables.sectionAbove.value)
        .padding(.bottom, DrawerTunables.sectionBelow.value)
        .padding(.leading, DrawerMetrics.leadingEdge)
        .padding(.trailing, DrawerMetrics.rowEdge)
        .frame(height: headerHeight, alignment: .bottomLeading)
    } else {
      Color.clear.frame(height: headerHeight)
    }
  }
}

/// Exposes per-frame row motion metrics for `-lab-pin-drag-trace` UI tests.
#if DEBUG || PERF
struct DrawerPinDragTraceView: View {
  let pinDrag: DrawerPinDrag

  var body: some View {
    Color.clear
      .frame(width: 1, height: 1)
      .accessibilityElement()
      .accessibilityLabel("Drawer pin drag trace")
      .accessibilityValue(pinDrag.traceSummary)
      .accessibilityIdentifier("drawer-pin-drag-trace")
  }
}
#endif
