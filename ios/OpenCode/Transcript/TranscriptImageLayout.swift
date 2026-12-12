import ComposableArchitecture
import SwiftUI

/// Every image a tool read, whole and in order, so it can be read without
/// opening it: justified rows (`JustifiedImageRows`) where each row's images
/// share a height and together fill the width, nothing cropped or hidden.
/// Tapping one opens them all in the native gallery.
struct ToolImageMosaic: View {
  let images: [OpenCodeImageAttachment]
  let onPreview: (String) -> Void
  /// Shapes of `media:` tiles, as they loaded or were first shown. The server
  /// sends no dimensions for tool images, so without these they'd be square
  /// until loaded, and again after a memory warning empties the caches.
  @State private var loadedAspects: [String: CGFloat] = [:]
  /// The row's place in the transcript, to say its height is about to change.
  @State private var row = AgentImageRowAnchor()

  var body: some View {
    let decoded = images.map { MediaReferenceResolver.thumbnail(for: $0) }
    let aspects = Self.aspects(images, decoded: decoded.map { $0?.size }, loaded: loadedAspects)
    JustifiedImagesLayout(aspects: aspects) {
      ForEach(Array(images.enumerated()), id: \.element.id) { index, attachment in
        ToolImageMosaicTile(
          attachment: attachment, initialImage: decoded[index], index: index, total: images.count, onPreview: onPreview,
          onLoad: { size in loaded(size, for: attachment.id, laidOutAt: aspects[index]) }
        )
      }
    }
    .background { AgentImageRowAnchor.Placement(anchor: row) }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("tool-image-mosaic")
  }

  /// Each tile's shape: its decoded image, else the size it loaded at, else
  /// the server's dimensions, else square.
  nonisolated static func aspects(_ images: [OpenCodeImageAttachment], decoded: [CGSize?], loaded: [String: CGFloat]) -> [CGFloat] {
    zip(images, decoded).map { attachment, size in
      if let size, size.width > 0, size.height > 0 { return size.width / size.height }
      return loaded[attachment.id] ?? attachment.aspectRatio ?? 1
    }
  }

  /// What a tile's image of `size` changes: the shape to remember (nil when
  /// already known), and whether the row's height may change, as it does
  /// when a new shape differs from the one the tile was laid out at. A known
  /// shape is already in the layout, whatever `laidOutAt` was captured.
  nonisolated static func change(
    for size: CGSize, known: CGFloat?, laidOutAt: CGFloat
  ) -> (record: CGFloat?, revisesRow: Bool) {
    guard size.width > 0, size.height > 0 else { return (nil, false) }
    let aspect = size.width / size.height
    let isKnown = known.map { abs($0 - aspect) < 0.001 } ?? false
    if isKnown { return (nil, false) }
    return (aspect, abs(laidOutAt - aspect) >= 0.001)
  }

  /// A new shape marks the row revised first (`imageContentRevised`), so the
  /// list eases it, or lands it with the offset compensated above the
  /// reader, and takes the height through the cell's self-sizing, never a
  /// SwiftUI height animation as well.
  private func loaded(_ size: CGSize, for id: String, laidOutAt: CGFloat) {
    let change = Self.change(for: size, known: loadedAspects[id], laidOutAt: laidOutAt)
    if change.revisesRow { row.revised() }
    guard let aspect = change.record else { return }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { loadedAspects[id] = aspect }
  }
}

/// Lays out images by `JustifiedImageRows`, each at its exact frame.
struct JustifiedImagesLayout: Layout {
  let aspects: [CGFloat]
  /// How tall a lone image may stand.
  var loneMaxHeight = JustifiedImageRows.singleMaxHeight

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 360
    let rows = JustifiedImageRows(aspects: aspects, width: width, loneMaxHeight: loneMaxHeight)
    return CGSize(width: width, height: rows.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let rows = JustifiedImageRows(aspects: aspects, width: bounds.width, loneMaxHeight: loneMaxHeight)
    for (index, subview) in subviews.enumerated() where index < rows.frames.count {
      let frame = rows.frames[index]
      subview.place(
        at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
        proposal: ProposedViewSize(frame.size)
      )
    }
  }
}

/// Justified rows: images keep their shapes, a row's images share one
/// height and fill the width, and the breaks between rows are chosen (in
/// order) to keep every row near a comfortable height. A wide panorama
/// gets a row to itself; a tall screenshot pairs with something square.
/// A row that can't fill the width without growing past the cap (a lone
/// tall screenshot) stays at the cap, leading-aligned.
nonisolated struct JustifiedImageRows: Equatable {
  static let spacing: CGFloat = 4
  static let cornerRadius: CGFloat = 14
  /// Shapes are laid out within this range: a stranger one gets a tile at its edge.
  static let aspects: ClosedRange<CGFloat> = 0.2...8
  /// A lone image may stand this tall (a phone screenshot would otherwise
  /// run to two screens).
  static let singleMaxHeight: CGFloat = 520

  let frames: [CGRect]
  let height: CGFloat

  init(aspects raw: [CGFloat], width: CGFloat, loneMaxHeight: CGFloat = Self.singleMaxHeight) {
    let aspects = raw.map { $0.isFinite && $0 > 0 ? min(max($0, Self.aspects.lowerBound), Self.aspects.upperBound) : 1 }
    guard !aspects.isEmpty, width > 0 else {
      frames = []
      height = 0
      return
    }
    let spacing = Self.spacing
    if aspects.count == 1 {
      let h = min(width / aspects[0], loneMaxHeight)
      frames = [CGRect(x: 0, y: 0, width: min(width, h * aspects[0]), height: h)]
      height = h
      return
    }
    let target = width * 0.6
    let maxHeight = width * 0.9
    /// A row's height when it fills the width, and its cost: how far it is
    /// from the target, and a steep price for a row that can't fill.
    func rowHeight(_ range: Range<Int>) -> CGFloat {
      let gaps = spacing * CGFloat(range.count - 1)
      return (width - gaps) / aspects[range].reduce(0, +)
    }
    func cost(_ range: Range<Int>) -> CGFloat {
      let h = rowHeight(range)
      var c = (h - target) * (h - target)
      if h > maxHeight { c += (h - maxHeight) * (h - maxHeight) * 20 }
      if range.count > 4 { c += 1e9 }
      return c
    }
    // Best breaks for the first i images, then walk back.
    let n = aspects.count
    var best = [CGFloat](repeating: .infinity, count: n + 1)
    var from = [Int](repeating: 0, count: n + 1)
    best[0] = 0
    for end in 1...n {
      for start in max(0, end - 4)..<end where best[start] < .infinity {
        let total = best[start] + cost(start..<end)
        if total < best[end] {
          best[end] = total
          from[end] = start
        }
      }
    }
    var ranges: [Range<Int>] = []
    var end = n
    while end > 0 {
      ranges.insert(from[end]..<end, at: 0)
      end = from[end]
    }
    var frames: [CGRect] = []
    var y: CGFloat = 0
    for range in ranges {
      let h = min(rowHeight(range), maxHeight)
      var x: CGFloat = 0
      for index in range {
        let w = h * aspects[index]
        frames.append(CGRect(x: x, y: y, width: w, height: h))
        x += w + spacing
      }
      y += h + spacing
    }
    self.frames = frames
    height = max(0, y - spacing)
  }
}

struct MarkdownImage: View {
  let source: String
  let alt: String
  let server: OpenCodeServer
  let directory: String?
  let onPreview: (TranscriptImagePreview) -> Void
  /// The local file a failed load shows as a card instead.
  var fallbackFile: AgentFileReference?
  var onOpenFile: (AgentFileReference) -> Void = { _ in }
  /// A `data:` source can be megabytes, so the key is built once per view value.
  private let cacheKey: String
  @Dependency(\.openCodeClient) private var openCodeClient
  @State private var image: UIImage?
  /// Bumped by Try Again, to load once more.
  @State private var attempt = 0
  @State private var failed = false
  /// A file outside the session's folder was tapped to load.
  @State private var allowsOutside = false
  /// Marks the hosting row revised before an async load, failure, or retry resizes it.
  @State private var row = AgentImageRowAnchor()

  init(
    source: String,
    alt: String,
    server: OpenCodeServer,
    directory: String?,
    onPreview: @escaping (TranscriptImagePreview) -> Void,
    fallbackFile: AgentFileReference? = nil,
    onOpenFile: @escaping (AgentFileReference) -> Void = { _ in }
  ) {
    self.source = source
    self.alt = alt
    self.server = server
    self.directory = directory
    self.onPreview = onPreview
    self.fallbackFile = fallbackFile
    self.onOpenFile = onOpenFile
    cacheKey = "\(server.persistenceID)|\(directory ?? "")|\(source)"
  }

  var body: some View {
    let shown = image ?? openCodeClient.cachedMarkdownImage(cacheKey)
    let outside = allowsOutside ? nil : Self.outsideFile(source: source, file: fallbackFile, server: server, directory: directory)
    Group {
      if let shown {
        Button {
          onPreview(.init(id: cacheKey, image: shown, label: alt.isEmpty ? "Image" : alt))
        } label: {
          MediaThumbnail(image: shown, ids: [cacheKey], fits: true, maxHeight: 360, cornerRadius: TranscriptMetrics.cardCornerRadius)
            .frame(maxWidth: .infinity, maxHeight: 360)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
            .clipShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
        }
        .buttonStyle(.plain)
        .transcriptDragSource(
          .image(
            image: shown,
            name: fallbackFile?.name ?? (alt.isEmpty ? "image" : alt),
            file: fallbackFile,
            server: server,
            directory: directory
          ),
          cornerRadius: TranscriptMetrics.cardCornerRadius
        )
        .accessibilityLabel("Open \(alt.isEmpty ? "image" : alt)")
      } else if let outside {
        Button { allowOutside() } label: {
          AgentImageStatusCard(file: outside, status: .outside)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(outside.name)
        .accessibilityValue(AgentImagePlan.outsideAccessibilityValue(for: outside, in: directory))
        .accessibilityHint("Loads the image")
        .accessibilityIdentifier("markdown-image-outside")
      } else if failed {
        failedCard
      } else {
        ProgressView()
          .frame(maxWidth: .infinity, minHeight: 120)
          .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
      }
    }
    .background { AgentImageRowAnchor.Placement(anchor: row) }
    .task(id: "\(cacheKey)#\(attempt)|\(outside == nil)") {
      if let cached = openCodeClient.cachedMarkdownImage(cacheKey) {
        applyState(image: cached, failed: false, hadImage: shown != nil)
        return
      }
      guard outside == nil else { return }
      if failed {
        applyState(image: nil, failed: false, hadImage: shown != nil)
      }
      guard let loaded = await openCodeClient.markdownImage(
        server,
        directory,
        source,
        fallbackFile?.target(in: directory)
      ) else {
        applyState(image: nil, failed: true, hadImage: shown != nil)
        return
      }
      applyState(image: loaded, failed: false, hadImage: shown != nil)
    }
  }

  /// The file when it's outside the session's folder: reading it would boot
  /// that folder's whole server graph, so it waits for a tap, as an agent
  /// image there does (`AgentImageGallery`).
  nonisolated static func outsideFile(
    source: String, file: AgentFileReference?, server: OpenCodeServer, directory: String?
  ) -> AgentFileReference? {
    guard let file, let target = file.target(in: directory), !AgentImagePlan.isInside(target, directory: directory),
          server.imageRequest(for: source, in: directory) == nil
    else { return nil }
    return file
  }

  private func allowOutside() {
    row.revised()
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { allowsOutside = true }
  }

  /// Whether changing between placeholder, loaded image, and failed card alters row height.
  nonisolated static func revisesRow(
    hadImage: Bool,
    wasFailed: Bool,
    nextImage: Bool,
    nextFailed: Bool
  ) -> Bool {
    hadImage != nextImage || (!nextImage && wasFailed != nextFailed)
  }

  private func applyState(image nextImage: UIImage?, failed nextFailed: Bool, hadImage: Bool) {
    if Self.revisesRow(hadImage: hadImage, wasFailed: failed, nextImage: nextImage != nil, nextFailed: nextFailed) {
      row.revised()
    }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      image = nextImage
      failed = nextFailed
    }
  }

  private func retry() {
    if failed { row.revised() }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      failed = false
      attempt += 1
    }
  }

  /// An image that didn't load says so: a broken-photo glyph, its name, and
  /// “Couldn’t load image”. A tap tries again; holding offers Open (the
  /// viewer explains what went wrong) when it's a file.
  private var failedCard: some View {
    let name = fallbackFile?.name ?? (alt.isEmpty ? "Image" : alt)
    return Button { retry() } label: {
      FileAttachmentCard(name: name, symbolName: "photo.badge.exclamationmark", width: 260, trailingSymbolName: "arrow.clockwise") {
        Text("Couldn’t load image")
      }
      .frame(minHeight: 44)
      .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
      .contentShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Try Again", systemImage: "arrow.clockwise") { retry() }
      if let fallbackFile {
        Button("Open", systemImage: "doc.text.magnifyingglass") { onOpenFile(fallbackFile) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityLabel(name)
    .accessibilityValue("Couldn’t load image")
    .accessibilityHint("Tries again")
    .accessibilityIdentifier("markdown-image-failed")
  }
}
