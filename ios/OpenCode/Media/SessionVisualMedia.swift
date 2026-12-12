import Dependencies
import UIKit

/// An ordered snapshot of the current session window. Collection never reads a
/// file, fetches a URL, or decodes all the other photos to open the tapped one.
@MainActor
struct SessionVisualMedia {
  let items: [OpenCodeTranscriptItem]
  let server: OpenCodeServer
  let directory: String?

  typealias Page = TranscriptImagePreview.Page

  func preview(opening: TranscriptImagePreview) -> TranscriptImagePreview {
    var gallery = Gallery()
    for page in pages() { gallery.add(page) }
    for page in opening.pages { gallery.add(page, prefer: page.id == opening.id) }
    return gallery.preview(id: opening.id, server: server, directory: directory)
  }

  /// `file.directory` is where the tapped link lives; the transcript continues
  /// to resolve against its own directory, never the linked document’s folder.
  func preview(file: ViewerFile) -> TranscriptImagePreview? {
    guard isVisual(file.reference) else { return nil }
    var tapped = Page(file: file)
    var gallery = Gallery()
    for page in pages() { gallery.add(page) }
    if let existing = gallery.index(of: tapped), gallery.pages[existing].isUnavailable {
      return gallery.preview(id: gallery.pages[existing].id, server: server, directory: directory)
    }
    if file.directory != directory {
      // A link has no thumbnail. Use the existing transcript anchor if there
      // is one, not a same-spelled relative path in some other directory.
      if let index = gallery.index(of: tapped) {
        return gallery.preview(id: gallery.pages[index].id, server: server, directory: directory)
      }
      if let absolute = file.reference.target(in: file.directory)?.absolutePath {
        tapped = Page(file: file, id: "file:" + absolute)
      }
    }
    gallery.add(tapped, prefer: true)
    return gallery.preview(id: tapped.id, server: server, directory: directory)
  }

  private struct Gallery {
    var pages: [Page] = []
    var byID: [String: Int] = [:]
    var byPath: [String: Int] = [:]

    func preview(id: String, server: OpenCodeServer, directory: String?) -> TranscriptImagePreview {
      // A swipe isn't permission to start another server location. Filter after
      // merging so a direct tap keeps its slot and confirmed pixels can stay.
      let allowed = pages.compactMap { page -> Page? in
        if let file = page.file {
          if page.id == id || file.reference.movieBlob != nil { return page }
          guard let target = file.target, AgentImagePlan.isInside(target, directory: directory) else { return nil }
        }
        if case let .markdown(source, base) = page.imageSource,
           let target = AgentFileReference.fromLink(source)?.target(in: base),
           !AgentImagePlan.isInside(target, directory: directory) {
          guard page.image != nil else { return page.id == id ? page : nil }
          // Keep confirmed pixels: eviction must not turn a later swipe into a file read.
          var confirmed = page
          confirmed.imageSource = nil
          return confirmed
        }
        return page
      }
      return .init(id: id, pages: allowed, server: server)
    }

    func index(of page: Page) -> Int? {
      if let path = Self.path(page) { return byPath[path] }
      return byID[page.id]
    }

    static func path(_ page: Page) -> String? {
      guard let file = page.file else { return nil }
      return file.reference.target(in: file.directory)?.absolutePath
    }

    mutating func add(_ page: Page, prefer: Bool = false) {
      let path = Self.path(page)
      if let index = path.flatMap({ byPath[$0] }) ?? byID[page.id] {
        if prefer || (pages[index].image == nil && page.image != nil) {
          var replacement = page
          // A bento tile already supplied its confirmed pixels. Keep that
          // image for paging, drawing and sharing rather than reopening the path.
          if replacement.image == nil { replacement.file = replacement.file ?? pages[index].file }
          replacement.image = replacement.image ?? pages[index].image
          replacement.imageSource = replacement.imageSource ?? pages[index].imageSource
          pages[index] = replacement
        }
        byID[page.id] = index
        if let path { byPath[path] = index }
      } else {
        byID[page.id] = pages.count
        if let path { byPath[path] = pages.count }
        pages.append(page)
      }
    }
  }

  private func isVisual(_ reference: AgentFileReference) -> Bool {
    reference.kind == .image || reference.kind == .video
  }

  private func pages() -> [Page] {
    @Dependency(\.openCodeClient) var client
    @Dependency(\.imageLinkPreviewClient) var imageLinks
    var pages: [Page] = []
    func attachments(_ images: [OpenCodeImageAttachment], label: String) {
      for (index, image) in images.enumerated() {
        guard image.mediaHash != nil || !image.data.isEmpty || image.isUnavailable else { continue }
        pages.append(Page(id: image.id, image: nil, label: image.name ?? "\(label) \(index + 1) of \(images.count)",
                          mediaHash: image.mediaHash, name: image.name, isUnavailable: image.isUnavailable,
                          original: image.data.isEmpty ? nil : image.data))
      }
    }
    func appendFile(_ reference: AgentFileReference, occurrence: String? = nil) {
      guard isVisual(reference) else { return }
      let destination = ViewerFile(reference: reference, directory: directory)
      var id = reference.zoomSourceID
      if reference.kind == .image, let occurrence, let target = reference.target(in: directory) {
        let key = AgentImagePreviews.Key(server: server.persistenceID, path: target.absolutePath)
        id = AgentImageSighting(key: key, occurrence: occurrence).mediaID
      }
      pages.append(Page(file: destination, id: id))
    }
    func transcriptFile(_ file: OpenCodeTranscriptFile) {
      if let path = file.path { appendFile(.init(path: path)); return }
      guard file.mime.lowercased().hasPrefix("video/") else { return }
      if MediaReferenceResolver.isUnavailable(file: file, server: server) {
        var page = Page(id: file.movieReference?.zoomSourceID ?? file.id, image: nil, label: file.name, name: file.name, isUnavailable: true)
        page.isVideo = true
        pages.append(page)
      } else if let reference = file.movieReference { appendFile(reference) }
    }
    for item in items {
      switch item {
      case let .userImages(_, images): attachments(images, label: "Attached image")
      case let .userFiles(_, files):
        files.forEach(transcriptFile)
      case let .tool(_, call):
        if let file = call.fileReference { appendFile(file) }
        attachments(call.imageAttachments, label: "Tool image")
        call.movies?.forEach(transcriptFile)
      case let .assistantMarkdown(id, blocks, growing):
        let links = ImageLinkPolicy.plan(blocks, growing: growing == true)
        for block in blocks {
          switch block.kind {
          case let .files(files):
            for file in files { appendFile(file, occurrence: id) }
          case let .image(alt, source):
            let key = "\(server.persistenceID)|\(directory ?? "")|\(source)"
            let ref = AgentFileReference.fromLink(source)
            let file = ref.map { ViewerFile(reference: $0, directory: directory) }
            if let file, isVisual(file.reference) {
              pages.append(Page(file: file, id: key))
            } else {
              let image = client.cachedMarkdownImage(key)
              var page = Page(id: key, image: image, label: alt.isEmpty ? "Image" : alt)
              page.imageSource = .markdown(source, directory: directory)
              pages.append(page)
            }
          case let .mermaid(source):
            let theme: MermaidTheme = UITraitCollection.current.userInterfaceStyle == .dark ? .dark : .light
            let key = MermaidCacheKey(source: source, theme: theme)
            var page = Page(id: "mermaid|\(key.string)", image: nil, label: "Diagram, \(MermaidSyntax.diagramType(source) ?? "Mermaid")")
            page.imageSource = .diagram(source, theme)
            pages.append(page)
          default: break
          }
          for url in links[block.id] ?? [] {
            var page = Page(id: "image-link:\(id)|\(block.id)|\(url.absoluteString)", image: imageLinks.cached(url), label: url.lastPathComponent)
            page.imageSource = .link(url)
            pages.append(page)
          }
        }
      default: break
      }
    }
    return pages
  }
}

extension TranscriptImagePreview.Page {
  init(file: ViewerFile, id: String? = nil) {
    let reference = file.reference
    self.init(id: id ?? reference.zoomSourceID, image: nil, label: reference.name, name: reference.name)
    self.file = file
    detail = file.locationLabel
    isVideo = reference.kind == .video
  }
}

/// Cold image pages keep a description, not a task. The viewer resolves just
/// the selected page through the same clients as its row.
nonisolated enum SessionVisualImageSource: Equatable, Sendable {
  case markdown(String, directory: String?)
  case link(URL)
  case diagram(String, MermaidTheme)

  @MainActor
  func load(server: OpenCodeServer?) async -> UIImage? {
    switch self {
    case let .markdown(source, directory):
      guard let server else { return nil }
      @Dependency(\.openCodeClient) var client
      return await client.markdownImage(server, directory, source, AgentFileReference.fromLink(source)?.target(in: directory))
    case let .link(url):
      @Dependency(\.imageLinkPreviewClient) var client
      return await client.load(url) { _ in }
    case let .diagram(source, theme):
      let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
      return try? await MermaidRenderer.shared.viewerImage(source: source, theme: theme, scale: scene?.traitCollection.displayScale ?? 2,
                                                           screen: scene?.screen.bounds.size ?? CGSize(width: 440, height: 956))
    }
  }
}
