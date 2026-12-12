import ComposableArchitecture
import SwiftUI
import UIKit

/// The composer's pending photos in the transcript's full-screen viewer: the
/// same flight out of the tile and back, paging and zoom, plus each photo's
/// dimensions and size and a Remove action.
enum ComposerPhotoViewer {
  /// The tile's media ID. Prefixed so it never matches a sent image that
  /// keeps the attachment's ID.
  static func mediaID(_ id: UUID) -> String { "composer-photo-" + id.uuidString }

  /// Whether the photo is up full screen, its tile standing aside.
  @MainActor
  static func isShowing(_ id: UUID) -> Bool {
    MediaZoomSources.shared.isHidden([mediaID(id)])
  }

  /// A tile that opens its photo without a press effect, so the flight
  /// leaves from exactly what was drawn.
  struct TileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
  }

  /// The tile's ×, drawn the same on the tile and on the viewer's flight.
  struct RemoveBadge: View {
    var body: some View {
      Image(systemName: "xmark.circle.fill")
        .font(.body.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .symbolRenderingMode(.palette)
        .foregroundStyle(.white, .black.opacity(0.65))
    }
  }

  /// Where the tile's × sits: its 44 pt target nudged out past the corner.
  static let removeBadgeOffset = CGVector(dx: 8, dy: -8)

  /// The tile's × and a video's duration, carried by the viewer's flight at
  /// their own size: they fade out as the photo flies up and back in as it
  /// flies home, while the tile itself stands aside.
  @MainActor
  static func flightAccessories(mediaID: String, attachments: [OpenCodeOutgoingAttachment]) -> [MediaFlightAccessory] {
    guard let id = attachmentID(mediaID: mediaID), let attachment = attachments.first(where: { $0.id == id }) else { return [] }
    let traits = UITraitCollection.current
    let typeSize = DynamicTypeSize(traits.preferredContentSizeCategory) ?? .large
    func render(_ view: some View) -> UIImage? {
      let renderer = ImageRenderer(content: view.environment(\.dynamicTypeSize, typeSize))
      renderer.scale = traits.displayScale > 0 ? traits.displayScale : 3
      return renderer.uiImage
    }
    var accessories: [MediaFlightAccessory] = []
    if let image = render(RemoveBadge().frame(minWidth: 44, minHeight: 44)) {
      accessories.append(MediaFlightAccessory(image: image, corner: .topTrailing, offset: removeBadgeOffset))
    }
    if let duration = attachment.videoDuration,
       let image = render(VideoDurationBadge(duration: LibraryPhoto.formatDuration(duration))) {
      accessories.append(MediaFlightAccessory(image: image, corner: .bottomLeading))
    }
    return accessories
  }

  static func attachmentID(mediaID: String) -> UUID? {
    guard mediaID.hasPrefix("composer-photo-") else { return nil }
    return UUID(uuidString: String(mediaID.dropFirst("composer-photo-".count)))
  }

  /// Inline photos and library posters first, followed by staged or uploaded movies.
  static func preview(
    attachments: [OpenCodeOutgoingAttachment], files: [ComposerFileAttachment] = [], selected: UUID,
    server: OpenCodeServer? = nil, directory: String? = nil
  ) -> TranscriptImagePreview? {
    let images = attachments.filter(\.isImage).compactMap { attachment -> (OpenCodeOutgoingAttachment, UIImage?, Data?)? in
      // A movie keeps its fallback poster; a cache-only draft has no reload address.
      let needsPixels = attachment.id == selected || attachment.videoDuration != nil || (attachment.data.isEmpty && server == nil)
      return MediaReferenceResolver.viewerPage(id: attachment.id.uuidString, data: attachment.data,
                                               mediaHash: attachment.mediaHash, needsPixels: needsPixels)
        .map { (attachment, $0.image, $0.original) }
    }
    var pages = images.enumerated().map { index, page in
      var result = TranscriptImagePreview.Page(
        id: mediaID(page.0.id),
        image: page.1,
        label: page.0.name ?? "Image attachment \(index + 1) of \(images.count)",
        detail: detail(for: page.0, image: page.1),
        mediaHash: page.0.mediaHash,
        original: page.2, reloadBytes: page.0.data.isEmpty ? nil : page.0.data
      )
      result.videoAssetID = page.0.localVideoAssetIdentifier
      result.isVideo = page.0.videoDuration != nil
      return result
    }
    for file in files where isVisualFile(file) {
      let id = mediaID(file.id)
      var page: TranscriptImagePreview.Page
      if let ref = file.reference {
        // Upload completion releases the staging copy.
        page = .init(file: .init(reference: .init(path: ref.path), directory: directory), id: id)
      } else {
        guard let lease = ComposerMovieLease(file.localURL) else { continue }
        page = .init(id: id, image: nil, label: file.name, name: file.name)
        page.movieLease = lease
        page.videoURL = lease.url
      }
      page.isVideo = true
      pages.append(page)
    }
    guard pages.contains(where: { $0.id == mediaID(selected) }) else { return nil }
    return TranscriptImagePreview(id: mediaID(selected), pages: pages, server: server)
  }

  static func isVisualFile(_ file: ComposerFileAttachment) -> Bool {
    file.mime.lowercased().hasPrefix("video/") || AgentFileReference.Kind(fileName: file.name) == .video
  }

  /// “JPEG · 1568 × 1176 · 412 KB”.
  static func detail(for attachment: OpenCodeOutgoingAttachment, image: UIImage?) -> String? {
    // The original's pixels, from its header: the page may show a thumbnail.
    let data = attachment.data.isEmpty ? MediaReferenceResolver.cachedData(attachment.mediaHash) : attachment.data
    guard let pixels = data.flatMap(ImageDownsampling.pixelSize(of:)) ?? image.map({
      CGSize(width: $0.size.width * $0.scale, height: $0.size.height * $0.scale)
    }) else { return nil }
    let format = attachment.mime.split(separator: "/").last.map { $0.uppercased() } ?? "Image"
    let size = ByteCountFormatter.string(fromByteCount: attachment.byteCount ?? Int64(attachment.data.count), countStyle: .file)
    return "\(format) · \(Int(pixels.width)) × \(Int(pixels.height)) · \(size)"
  }

  @MainActor
  static func store(
    preview: TranscriptImagePreview,
    addDrawing: ImageDrawingFeature.Add? = nil,
    remove: @escaping @MainActor @Sendable (UUID) -> Void
  ) -> StoreOf<FullscreenViewerFeature> {
    Store(initialState: FullscreenViewerFeature.State(
      preview: preview, isShowingControls: true, allowsRemove: true, allowsDrawing: addDrawing != nil
    )) {
      ComposerPhotoViewerFeature(remove: remove, addDrawing: addDrawing)
    }
  }
}

/// The transcript viewer, whose Remove hands the photo back to the composer
/// (`remove`, on the main actor).
struct ComposerPhotoViewerFeature: Reducer {
  typealias State = FullscreenViewerFeature.State
  typealias Action = FullscreenViewerFeature.Action

  let remove: @MainActor @Sendable (UUID) -> Void
  var addDrawing: ImageDrawingFeature.Add?

  var body: some Reducer<FullscreenViewerFeature.State, FullscreenViewerFeature.Action> {
    FullscreenViewerFeature(addDrawing: addDrawing)
    Reduce { _, action in
      guard case let .delegate(.removed(mediaID)) = action,
            let id = ComposerPhotoViewer.attachmentID(mediaID: mediaID)
      else { return .none }
      return .run { [remove] _ in await remove(id) }
    }
  }
}

/// A gallery snapshot may sit on a different page while upload releases the
/// staging directory. Keep a second name for the same inode, not a movie copy.
nonisolated final class ComposerMovieLease: Sendable {
  let url: URL

  init?(_ staged: URL) {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    url = folder.appending(component: staged.lastPathComponent)
    do {
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    } catch { return nil }
    do {
      try fm.linkItem(at: staged, to: url)
    } catch {
      Self.remove(folder)
      return nil
    }
  }

  deinit { Self.remove(url.deletingLastPathComponent()) }

  private static func remove(_ folder: URL) {
    do { try FileManager.default.removeItem(at: folder) }
    catch { AppLog.app.error("Could not clean up gallery movie lease: code=\((error as NSError).code)") }
  }
}
