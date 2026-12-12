import ComposableArchitecture
import SwiftUI

/// A finished Mermaid block as a card showing the diagram at its natural
/// aspect, at most `maxHeight` tall. It holds a steady height while the
/// diagram renders, opens full screen (zoomable, sharp) on a tap, and shows
/// its source from the context menu. A diagram Mermaid rejects shows as the
/// code it is; one whose render was interrupted is tried once more, then
/// shows the code until it appears again or is tapped.
struct MermaidDiagramCard: View {
  let source: String
  var onPreview: (TranscriptImagePreview) -> Void = { _ in }
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The diagram's natural size, once drawn (also cached in the renderer,
  /// so a reused cell lays out at its final height at once).
  @State private var natural: Rendered<CGSize>?
  @State private var image: Rendered<UIImage>?
  @State private var failed: MermaidCacheKey?
  /// Rendered twice without the page holding: shown as code, a tap retries.
  @State private var interrupted: MermaidCacheKey?
  @State private var retries = 0
  /// Marks the hosting row revised before a fallback to code, retry, or uncached size changes height.
  @State private var row = AgentImageRowAnchor()

  nonisolated static let maxHeight: CGFloat = 360
  nonisolated static let placeholderHeight: CGFloat = 180

  private struct Rendered<Value> {
    let key: MermaidCacheKey
    let value: Value
  }

  private var theme: MermaidTheme { colorScheme == .dark ? .dark : .light }
  private var diagramKey: MermaidCacheKey { MermaidCacheKey(source: source, theme: theme) }
  private var mediaID: String { "mermaid|\(diagramKey.string)" }
  private var diagramType: String { MermaidSyntax.diagramType(source) ?? "Mermaid" }

  /// `draw()` sets this, straight from the renderer's cache when it's there.
  private var isRendered: Bool { natural?.key == diagramKey }

  private var naturalSize: CGSize? {
    if let natural, natural.key == diagramKey { return natural.value }
    return MermaidRenderer.shared.naturalSize(source: source, theme: theme)
  }

  private var hasFailed: Bool {
    failed == diagramKey || MermaidRenderer.shared.cachedFailure(source: source, theme: theme)
  }

  /// Fits the card's width and the height cap, never larger than drawn.
  nonisolated static func displaySize(_ natural: CGSize, width: CGFloat) -> CGSize {
    guard natural.width > 0, natural.height > 0, width > 0 else { return .zero }
    let scale = min(1, width / natural.width, maxHeight / natural.height)
    return CGSize(width: (natural.width * scale).rounded(), height: (natural.height * scale).rounded())
  }

  var body: some View {
    Group {
      if hasFailed {
        code
      } else if interrupted == diagramKey {
        code
          .contentShape(.rect)
          .onTapGesture { retry() }
          .accessibilityAction(named: "Retry") { retry() }
      } else {
        card
      }
    }
    .background { AgentImageRowAnchor.Placement(anchor: row) }
  }

  private var code: some View {
    MarkdownBand {
      Text(OpenCodeMarkdownBlock.HighlightedCode(source: source, language: "mermaid").text)
        .font(TranscriptMetrics.codeFont)
        .foregroundStyle(ThemePalette.text)
        .textSelection(.enabled)
    }
    .transcriptDragSource(.code(source: source, language: "mermaid"), cornerRadius: 10, surface: .band)
  }

  private func retry() {
    row.revised()
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      interrupted = nil
      retries += 1
    }
  }

  private struct DrawID: Equatable {
    let key: MermaidCacheKey
    let retries: Int
  }

  private struct ContentTaskID: Equatable {
    let key: MermaidCacheKey
    let isRendered: Bool
  }

  private var card: some View {
    MermaidCardLayout(natural: naturalSize) {
      GeometryReader { proxy in
        content(width: proxy.size.width)
      }
    }
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    .clipShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    .contentShape(.contextMenuPreview, .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    .contextMenu {
      Button("View Source", systemImage: "chevron.left.forwardslash.chevron.right") { showSource() }
    }
    .task(id: DrawID(key: diagramKey, retries: retries)) { await draw() }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Diagram")
    .accessibilityValue(!isRendered ? "\(diagramType), loading" : diagramType)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { Task { await open() } }
    .accessibilityAction(named: "View Source") { showSource() }
    .accessibilityIdentifier("mermaid-diagram")
  }

  @ViewBuilder
  private func content(width: CGFloat) -> some View {
    let display = naturalSize.map { Self.displaySize($0, width: width) } ?? .zero
    let key = MermaidCacheKey(source: source, theme: theme, width: display.width)
    let shown = image.flatMap { $0.key == key ? $0.value : nil } ?? MermaidRenderer.shared.cachedImage(key)
    ZStack {
      if let shown {
        Button { Task { await open() } } label: {
          MediaThumbnail(
            image: shown, ids: [mediaID], fits: true, maxHeight: display.height,
            cornerRadius: display.width >= width - 1 ? TranscriptMetrics.cardCornerRadius : 0
          )
          .frame(width: display.width, height: display.height)
        }
        .buttonStyle(.plain)
        .transcriptDragSource(.image(image: shown, name: "diagram.png"), cornerRadius: TranscriptMetrics.cardCornerRadius)
      } else {
        ProgressView()
      }
    }
    .frame(width: width, height: naturalSize == nil ? Self.placeholderHeight : display.height)
    // Waits for `draw()`: the size is known before the diagram renders, so a
    // failed first render followed by a good retry wouldn't change `key`.
    .task(id: ContentTaskID(key: key, isRendered: isRendered)) {
      guard isRendered, shown == nil, display.width > 0 else { return }
      guard let drawn = try? await MermaidRenderer.shared.image(source: source, theme: theme, size: display, scale: displayScale),
            !Task.isCancelled
      else { return }
      image = Rendered(key: key, value: drawn)
    }
  }

  /// Whether a completed diagram render alters the laid-out height from `laidOutSize`.
  nonisolated static func revisesRow(laidOutSize: CGSize?, renderedSize: CGSize) -> Bool {
    guard let laidOutSize else { return true }
    return abs(laidOutSize.width - renderedSize.width) >= 0.5
      || abs(laidOutSize.height - renderedSize.height) >= 0.5
  }

  private func draw() async {
    let key = diagramKey
    guard !isRendered, !hasFailed else { return }
    let initialSize = naturalSize
    for attempt in 0..<2 {
      do {
        let diagram = try await MermaidRenderer.shared.diagram(source: source, theme: theme)
        guard !Task.isCancelled else { return }
        if Self.revisesRow(laidOutSize: initialSize, renderedSize: diagram.size) {
          row.revised()
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
          natural = Rendered(key: key, value: diagram.size)
        }
        return
      } catch MermaidRenderError.invalidDiagram {
        guard !Task.isCancelled else { return }
        row.revised()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
          failed = key
        }
        return
      } catch {
        // Interrupted (or the page couldn't load): once more, then code.
        guard !Task.isCancelled else { return }
        if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
      }
    }
    guard !Task.isCancelled else { return }
    row.revised()
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      interrupted = key
    }
  }

  /// Full screen at a resolution that stays sharp when zoomed.
  private func open() async {
    let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.size }.first ?? CGSize(width: 440, height: 956)
    guard let full = try? await MermaidRenderer.shared.viewerImage(source: source, theme: theme, scale: displayScale, screen: screen) else { return }
    onPreview(TranscriptImagePreview(id: mediaID, image: full, label: "Diagram, \(diagramType)"))
  }

  private func showSource() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    let source = source
    MediaPresenter.present(sourceID: mediaID, isMedia: false, reducesMotion: reduceMotion, screenName: "Diagram Viewer") { viewer in
      MermaidSourceView(source: source, viewer: viewer)
    }
  }
}

/// The card's width is what it's offered; its height follows the diagram's
/// aspect (a steady placeholder height until that's known).
private struct MermaidCardLayout: Layout {
  let natural: CGSize?

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 320
    guard let natural else { return CGSize(width: width, height: MermaidDiagramCard.placeholderHeight) }
    return CGSize(width: width, height: max(MermaidDiagramCard.displaySize(natural, width: width).height, 44))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

/// A diagram's Mermaid source, highlighted and selectable.
private struct MermaidSourceView: View {
  let source: String
  let viewer: MediaViewerState
  @Dependency(\.haptics) private var haptics
  @Dependency(\.pasteboard) private var pasteboard

  var body: some View {
    NavigationStack {
      ScrollView([.vertical, .horizontal]) {
        Text(OpenCodeMarkdownBlock.HighlightedCode(source: source, language: "mermaid").text)
          .font(TranscriptMetrics.codeFont)
          .foregroundStyle(ThemePalette.text)
          .textSelection(.enabled)
          .fixedSize()
          .padding(TranscriptMetrics.contentGutter)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .accessibilityIdentifier("mermaid-source")
      .navigationTitle("Diagram Source")
      .screenName("Diagram Source")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Copy", systemImage: "doc.on.doc") {
            haptics.play(.tap)
            let pasteboard = pasteboard
            let source = source
            Task { await pasteboard.setString(source) }
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") { viewer.dismiss() }
        }
      }
    }
  }
}
