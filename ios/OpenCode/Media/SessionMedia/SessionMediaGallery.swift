import UIKit

/// Session Media's full screen: the session's images, video and audio as the
/// pages of the shared full-screen viewer (`FullscreenViewer`), newest first,
/// opened on the one tapped. Images the session holds page like transcript
/// images; image, video and audio files open as file pages, so video and
/// audio stream and play as they do from a reply, and the viewer stops a
/// page's playback when it's left.
nonisolated enum SessionMediaGalleryPlan {
  /// The page an item opens as, and the view the viewer flies out of and back
  /// into: a held image's thumbnail by its own ID, a file's tile by the file
  /// viewer's (`file:<path>`, which the tile also registers).
  static func sourceID(_ item: SessionMediaItem) -> String {
    switch item.mediaPage {
    case let .image(attachment): attachment.id
    case let .file(reference): reference.zoomSourceID
    case nil: SessionMediaCard.sourceID(item)
    }
  }

  /// The viewer's pages for `items` (the Media filter's, newest first),
  /// opened on `startID`. Only the tapped image comes with pixels (its
  /// thumbnail, so it flies from its tile); the rest load when shown.
  @MainActor
  static func preview(items: [SessionMediaItem], startID: String, server: OpenCodeServer, directory: String?) -> TranscriptImagePreview? {
    var pages: [TranscriptImagePreview.Page] = []
    var opening: String?
    for item in items {
      guard let page = page(item, isStart: item.id == startID, directory: directory) else { continue }
      if item.id == startID { opening = page.id }
      pages.append(page)
    }
    guard let opening else { return nil }
    return TranscriptImagePreview(id: opening, pages: pages, server: server)
  }

  @MainActor
  private static func page(_ item: SessionMediaItem, isStart: Bool, directory: String?) -> TranscriptImagePreview.Page? {
    switch item.mediaPage {
    case let .image(attachment):
      // Pixels only for the tapped page; the rest keep their bytes or hash.
      let resolved = MediaReferenceResolver.viewerPage(
        id: attachment.id, data: attachment.data, mediaHash: attachment.mediaHash, needsPixels: isStart
      )
      return TranscriptImagePreview.Page(
        id: attachment.id,
        image: resolved?.image,
        label: SessionMediaCard.title(of: item),
        mediaHash: attachment.mediaHash,
        name: attachment.name,
        isUnavailable: attachment.isUnavailable,
        original: resolved?.original ?? nil
      )
    case let .file(reference):
      return TranscriptImagePreview.Page(file: reference, directory: directory)
    case nil:
      return nil
    }
  }
}
