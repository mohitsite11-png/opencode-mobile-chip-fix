import Dependencies
import SwiftUI

extension MarkdownBlocksView {
  /// A block an image's growth can start in: only these are ever clipped.
  static func holdsImages(_ block: OpenCodeMarkdownBlock, imageLinks: [URL] = []) -> Bool {
    if !imageLinks.isEmpty { return true }
    return switch block.kind {
    case .files, .image: true
    default: false
    }
  }
}

struct BlockImageLinks: View {
  let block: OpenCodeMarkdownBlock
  let urls: [URL]
  let onPreview: (TranscriptImagePreview) -> Void
  @Environment(\.transcriptLayoutTuning) private var tuning
  @Environment(\.linkPreviewRow) private var row
  var body: some View {
    if !urls.isEmpty {
      ImageLinkPreviews(urls: urls, occurrence: "\(row ?? "")|\(block.id)",
                        maxHeight: tuning.linkMaxHeight, onPreview: onPreview)
    }
  }
}

@MainActor
@Observable
final class ImageLinkThumbnailModel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var image: UIImage?
  var size: CGSize?
  private var generation = UUID()
  private let client: ImageLinkPreviewClient
  init(url: URL) {
    @Dependency(\.imageLinkPreviewClient) var client
    self.client = client
    image = client.cached(url)
    size = image?.size
  }
  func load(_ url: URL, revised: @escaping @MainActor () -> Void) async {
    guard image == nil else { return }
    let generation = UUID()
    self.generation = generation
    defer { if self.generation == generation { self.generation = UUID() } }
    let loaded: UIImage?
    if let cached = client.cached(url) { loaded = cached }
    else {
      loaded = await client.load(url) { [weak self] size in
        Task { @MainActor in
          guard let self, self.generation == generation else { return }
          self.resize(size, revised: revised)
        }
      }
    }
    guard !Task.isCancelled, self.generation == generation else { return }
    // Header dimensions keep their exact aspect through downsampling rounding.
    resize(loaded == nil ? nil : size ?? loaded?.size, revised: revised)
    image = loaded
  }

  private func resize(_ size: CGSize?, revised: () -> Void) {
    guard self.size != size else { return }
    revised()
    self.size = size
  }
}

/// The prose keeps its original links, including while a read fails or waits.
/// A visible image reserves its aspect-fit space as soon as its header arrives.
struct ImageLinkPreviews: View {
  let urls: [URL]
  let occurrence: String
  let maxHeight: CGFloat
  let onPreview: (TranscriptImagePreview) -> Void
  @Environment(\.agentImageBlock) private var block
  @Environment(\.agentImageRowGrowth) private var rowGrowth
  @State private var laidOut: (place: String, height: CGFloat)?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(urls, id: \.self) { url in
        ImageLinkThumbnail(url: url, mediaID: "image-link:\(occurrence)|\(url.absoluteString)",
                           maxHeight: maxHeight, onPreview: onPreview)
      }
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
      if let laidOut, laidOut.place == occurrence, abs(height - laidOut.height) > 0.5, let block {
        rowGrowth?.add(block: block, delta: height - laidOut.height)
      }
      laidOut = (occurrence, height)
    }
  }
}

private struct ImageLinkThumbnail: View {
  let url: URL
  let mediaID: String
  let maxHeight: CGFloat
  let onPreview: (TranscriptImagePreview) -> Void
  @State private var model: ImageLinkThumbnailModel
  @State private var visible = false
  @State private var marker: AgentImageMarkerView?

  init(url: URL, mediaID: String, maxHeight: CGFloat, onPreview: @escaping (TranscriptImagePreview) -> Void) {
    self.url = url
    self.mediaID = mediaID
    self.maxHeight = maxHeight
    self.onPreview = onPreview
    _model = State(initialValue: ImageLinkThumbnailModel(url: url))
  }

  var body: some View {
    Group {
      if let size = model.size {
        ImageLinkThumbnailLayout(size: size, maxHeight: maxHeight) {
          if let image = model.image {
            Button {
              onPreview(.init(id: mediaID, image: image, label: url.lastPathComponent))
            } label: {
              MediaThumbnail(image: image, ids: [mediaID], fits: true, maxHeight: maxHeight,
                             cornerRadius: TranscriptMetrics.cardCornerRadius)
                .clipShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(url.lastPathComponent)")
            .accessibilityIdentifier("image-link-preview")
          } else {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
          }
        }
        .padding(.top, TranscriptMetrics.standard)
      } else {
        Color.clear.frame(height: 0)
      }
    }
    .background {
      ImageLinkVisibilityMarker { shown, view in
        marker = view
        visible = shown
      }
    }
    .task(id: visible) {
      guard visible else { return }
      await model.load(url) { marker?.contentRevised() }
    }
  }
}

/// The header reserves exactly the thumbnail's aspect-fit size before pixels land.
private struct ImageLinkThumbnailLayout: Layout {
  let size: CGSize
  let maxHeight: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    MediaZoomGeometry.fittedSize(size, in: CGSize(width: proposal.width ?? size.width, height: maxHeight))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
  }
}

/// Reuse the transcript's viewport (mounted SwiftUI content can be far offscreen).
private struct ImageLinkVisibilityMarker: UIViewRepresentable {
  let changed: (Bool, AgentImageMarkerView) -> Void
  func makeUIView(context: Context) -> AgentImageMarkerView { AgentImageMarkerView() }
  func updateUIView(_ view: AgentImageMarkerView, context: Context) {
    view.onVisibilityChange = { [weak view] visible in
      guard let view else { return }
      changed(visible, view)
    }
  }
  static func dismantleUIView(_ view: AgentImageMarkerView, coordinator: ()) {
    view.onVisibilityChange = nil
    view.dismantle()
  }
}
