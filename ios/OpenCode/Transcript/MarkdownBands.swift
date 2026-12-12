import SwiftUI

/// Code and tables run the screen's full width on a faint band between
/// hairlines. Content starts at the prose edge and scrolls out to the
/// screen edges, fading where more lies past them.
struct MarkdownBand<Content: View>: View {
  @Environment(\.colorScheme) private var colorScheme
  @ViewBuilder var content: () -> Content

  var body: some View {
    let scroll = ScrollView(.horizontal) {
      content().padding(.horizontal, TranscriptMetrics.contentGutter)
    }
    .scrollIndicators(.hidden)
    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    .horizontalOverflowFade(width: 32)
    return VStack(spacing: 0) {
      HairlineRule()
      scroll
      // Resolve the grid's anchors in this layout, without writing geometry
      // into @State and invalidating the hosting cell being measured. Rules
      // keep the viewport's width while their columns scroll underneath.
      .overlayPreferenceValue(TableRuleBounds.self) { bounds in
        GeometryReader { proxy in
          ForEach(bounds.sorted(by: { $0.key < $1.key }), id: \.key) { index, anchor in
            HairlineRule().opacity(index == 0 ? 1 : 0.6)
              .offset(y: proxy[anchor].minY)
          }
        }
      }
      .padding(.vertical, TranscriptBandStyle.verticalPadding)
      .background(TranscriptBandStyle.fill(colorScheme))
      HairlineRule()
    }
    .padding(.horizontal, -TranscriptMetrics.contentGutter)
  }
}

/// What every transcript band shares: code, tables, and opened inline rows.
enum TranscriptBandStyle {
  /// From a hairline to the content's first line box.
  static let verticalPadding: CGFloat = 12

  static func fill(_ colorScheme: ColorScheme) -> Color {
    ThemePalette.codeBand
  }
}

/// The code and table band without its horizontal scroll, for content that
/// wraps or truncates instead: opened tool groups and answered questions.
///
/// It is laid out at its full height at once (the list's disclosure motion
/// grows the row's edge over it), but drawn only as far as `bandReveal`
/// reaches, which `BandClock` advances on the row's own spring: the fill, its opacity and the bottom hairline grow from the top
/// with the row's edge, never ahead of it, and the content fades and rises
/// in just behind. Under Reduce Motion it only cross-fades.
struct TranscriptBand<Content: View>: View {
  /// Content that brings its own line padding takes less of the band's.
  var verticalPadding = TranscriptBandStyle.verticalPadding
  @ViewBuilder var content: () -> Content
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.bandReveal) private var reveal
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.displayScale) private var scale

  var body: some View {
    let hairline = 1 / scale
    let grow = reduceMotion ? 1 : reveal
    // The content follows a little behind the band's edge.
    let lag = reduceMotion ? reveal : min(max((reveal - 0.25) / 0.75, 0), 1)
    content()
      .opacity(lag)
      .offset(y: reduceMotion ? 0 : (1 - lag) * 6)
      .padding(.horizontal, TranscriptMetrics.contentGutter)
      .padding(.vertical, verticalPadding)
      .padding(.vertical, hairline)
      .frame(maxWidth: .infinity, alignment: .leading)
      .mask(alignment: .top) {
        GeometryReader { proxy in
          Rectangle().frame(height: proxy.size.height * grow)
        }
      }
      .background(alignment: .top) {
        // Fully closed, nothing is drawn: not even a hairline.
        if reveal > 0.001 { GeometryReader { proxy in
          let height = proxy.size.height * grow
          VStack(spacing: 0) {
            HairlineRule()
            TranscriptBandStyle.fill(colorScheme).frame(height: max(0, height - 2 * hairline))
            HairlineRule()
          }
          .frame(height: max(height, hairline), alignment: .top)
          .opacity(reveal)
#if DEBUG
          .background { if BandTraceProbe.isEnabled { BandTraceProbe() } }
#endif
        } }
      }
      .padding(.horizontal, -TranscriptMetrics.contentGutter)
  }
}

extension EnvironmentValues {
  /// How much of a `TranscriptBand` is drawn, 0…1.
  @Entry var bandReveal: Double = 1
}

/// `-lab-scroll-trace` (DEBUG): marks where a band is drawn, fill and
/// hairlines, so the disclosure trace can compare it with the row's edge.
struct BandTraceProbe: UIViewRepresentable {
#if DEBUG
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-scroll-trace")
#else
  static let isEnabled = false
#endif
  static let views = NSHashTable<UIView>.weakObjects()

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    view.isAccessibilityElement = false
    Self.views.add(view)
    return view
  }

  func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Short cells keep their natural width; longer ones wrap at `maxWidth`.
private struct CappedWidthLayout: Layout {
  let maxWidth: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let subview = subviews.first else { return .zero }
    let width = min(subview.sizeThatFits(.unspecified).width, maxWidth)
    return CGSize(width: width, height: subview.sizeThatFits(.init(width: width, height: nil)).height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: .init(width: bounds.width, height: bounds.height))
  }
}

/// One device pixel, snapped to the pixel grid. Unsnapped, a hairline at a
/// fractional position renders two pixels wide (brighter) or not at all.
struct HairlineRule: View {
  @Environment(\.displayScale) private var scale

  var body: some View {
    // The reader's frame never moves. Only its painted child is snapped;
    // scrolling a fractional point must not schedule another layout pass.
    GeometryReader { proxy in
      Rectangle()
        .fill(ThemePalette.border)
        .offset(y: Self.pixelOffset(y: proxy.frame(in: .global).minY, scale: scale))
    }
    .frame(height: 1 / scale)
  }

  static func pixelOffset(y: CGFloat, scale: CGFloat) -> CGFloat {
    (y * scale).rounded() / scale - y
  }
}

/// A table on the full-width band. Rules under the header and between
/// rows run the band's full width and stay put while the columns scroll.
struct MarkdownTable: View {
  let header: [AttributedString]
  let rows: [[AttributedString]]
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.sessionLinks) private var sessionLinks
  private var style: MarkdownStyle {
    MarkdownStyle(contrast: contrast, dynamicTypeSize: dynamicTypeSize)
  }

  var body: some View {
    MarkdownBand {
      grid
    }
    .reportsSessionLinks((header + rows.flatMap { $0 }).flatMap(SessionLink.ids(in:)), to: sessionLinks)
  }

  private var grid: some View {
    Grid(
      alignment: .topLeading,
      horizontalSpacing: TranscriptMetrics.turn,
      verticalSpacing: TranscriptMetrics.bubbleVertical
    ) {
      GridRow {
        ForEach(Array(header.enumerated()), id: \.offset) { column, cell in
          self.cell(cell, isHeader: true).selectableTranscriptText(part: Self.part(row: 0, column: column), selectableAlone: false)
        }
      }
      ruleSlot(0)
      ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
        if index > 0 { ruleSlot(index) }
        GridRow {
          ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
            self.cell(cell, isHeader: false).selectableTranscriptText(part: Self.part(row: index + 1, column: column), selectableAlone: false)
          }
        }
      }
    }
  }

  /// Holds a rule's place in the grid. An anchor, not a state update, places
  /// its full-width painted rule in the band's current layout.
  private func ruleSlot(_ index: Int) -> some View {
    Color.clear.frame(height: 0.5)
      .gridCellUnsizedAxes(.horizontal)
      .anchorPreference(key: TableRuleBounds.self, value: .bounds) { [index: $0] }
  }

  /// A cell's leaf in the reply's selection: row 0 is the header.
  nonisolated static func part(row: Int, column: Int) -> Int {
    row * 1_000 + column
  }

  static func cellFont(isHeader: Bool) -> Font {
    (isHeader ? Font.subheadline.weight(.semibold) : .subheadline).monospacedDigit()
  }

  private func cell(_ text: AttributedString, isHeader: Bool) -> some View {
    CappedWidthLayout(maxWidth: 220) {
      Group {
        if InlineMath.contains(text) {
          InlineMath.text(style.styled(text, tonesBody: false), fontSize: InlineMath.fontSize(.subheadline, dynamicTypeSize))
            .accessibilityLabel(InlineMath.spoken(text))
        } else {
          let styled = style.styled(text, tonesBody: false)
          if let shown = SessionLinkText.present(styled, targets: sessionLinks.targets)?.text {
            (SessionChipText.text(shown) { Text($0) } ?? Text(shown)).sessionChips(shown)
          } else {
            Text(styled)
          }
        }
      }
        .font(Self.cellFont(isHeader: isHeader))
        .monospacedDigit()
        .foregroundStyle(isHeader ? AnyShapeStyle(ThemePalette.secondaryText) : AnyShapeStyle(ThemePalette.text))
    }
  }
}

private struct TableRuleBounds: PreferenceKey {
  static let defaultValue: [Int: Anchor<CGRect>] = [:]
  static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
    value.merge(nextValue()) { $1 }
  }
}
