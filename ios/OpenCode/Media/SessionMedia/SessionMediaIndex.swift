import Foundation

/// One thing a session shared, as a card in Session Media: an attached
/// image or file, a file the agent or a tool pointed at, or a web link.
nonisolated struct SessionMediaItem: Equatable, Identifiable, Sendable {
  enum Content: Equatable, Sendable {
    /// A sent or tool image, inline or a `media:` reference.
    case image(OpenCodeImageAttachment)
    /// A file sent on a user message: a path, an inline file or a paste.
    case attachedFile(OpenCodeTranscriptFile)
    /// Media or a document a reply or tool named, read through the server.
    case agentFile(AgentFileReference)
    /// A public web link, normalised the way reply link previews are, with
    /// the text its Markdown link gave it.
    case link(URL, label: String?)
  }

  /// Who shared it.
  enum Origin: Equatable, Sendable {
    case user, agent, tool
  }

  var id: String
  var content: Content
  var origin: Origin
  /// The transcript row it came from.
  var rowID: String

  var isLink: Bool { category == .link }

  /// Which filter shows it: images, video and audio are media; documents,
  /// other files and pastes are files; web links are links.
  enum Category: Equatable, Sendable {
    case media, file, link
  }

  var category: Category {
    switch content {
    case .image: .media
    case let .agentFile(reference): reference.kind.isMedia ? .media : .file
    case let .attachedFile(file): mediaReference(file) == nil ? .file : .media
    case .link: .link
    }
  }

  /// The file the gallery plays or shows for a sent file: one with a path
  /// whose kind is an image, video or audio. A file whose bytes live only in
  /// the server's media store has nothing the file reader can stream.
  private func mediaReference(_ file: OpenCodeTranscriptFile) -> AgentFileReference? {
    guard file.text == nil, let path = file.path else { return nil }
    let reference = AgentFileReference(path: path)
    return reference.kind.isMedia ? reference : nil
  }

  /// What the full-screen gallery shows for a media item: an image it
  /// already holds, or a file it reads through the server.
  enum MediaPage: Equatable, Sendable {
    case image(OpenCodeImageAttachment)
    case file(AgentFileReference)
  }

  var mediaPage: MediaPage? {
    switch content {
    case let .image(attachment): .image(attachment)
    case let .agentFile(reference): reference.kind.isMedia ? .file(reference) : nil
    case let .attachedFile(file): mediaReference(file).map(MediaPage.file)
    case .link: nil
    }
  }
}

/// Session Media's filters, in this order: images, video and audio; files
/// and pastes; web links. There is no mixed view.
nonisolated enum SessionMediaFilter: String, CaseIterable, Equatable, Sendable {
  case media, files, links

  var title: String {
    switch self {
    case .media: "Media"
    case .files: "Files"
    case .links: "Links"
    }
  }

  func includes(_ item: SessionMediaItem) -> Bool {
    switch self {
    case .media: item.category == .media
    case .files: item.category == .file
    case .links: item.category == .link
    }
  }
}

/// Collects what a session shared from its transcript rows, newest first,
/// each thing once. Reads only what the rows already hold: nothing here
/// fetches, and rows a staged undo hides stay out, as they do on screen.
nonisolated enum SessionMediaIndex {
  /// `rows` oldest first, as the transcript keeps them. `revertMessageID`
  /// is the session's staged undo: its message and everything after are
  /// hidden. `directory`, the session's folder, makes `docs/a.pdf` and
  /// `/work/app/docs/a.pdf` the same file.
  static func items(in rows: [OpenCodeTranscriptItem], revertMessageID: String?, directory: String? = nil) -> [SessionMediaItem] {
    var visible = rows[...]
    if let boundary = revertMessageID, let index = rows.firstIndex(where: { $0.startsMessage(boundary) }) {
      visible = rows[..<index]
    }
    var seen = Set<String>()
    var result: [SessionMediaItem] = []
    // Newest row first; a row's own things keep their order.
    for row in visible.reversed() {
      for item in items(in: row) where seen.insert(dedupeKey(item, directory: directory)).inserted {
        result.append(item)
      }
    }
    return result
  }

  /// Older history pages joined to the rows on screen: rows the screen
  /// already has win, so a page never brings back an older copy of a row.
  static func merged(earlier: [OpenCodeTranscriptItem], loaded: [OpenCodeTranscriptItem]) -> [OpenCodeTranscriptItem] {
    guard !earlier.isEmpty else { return loaded }
    let loadedIDs = Set(loaded.map(\.id))
    var seen = Set<String>()
    let older = earlier.filter { !loadedIDs.contains($0.id) && seen.insert($0.id).inserted }
    return older + loaded
  }

  /// No upper bound beyond the transcript itself: the extractor's default
  /// suits a reply's preview list, not a whole session's links.
  static let linkLimit = 500

  private static func items(in row: OpenCodeTranscriptItem) -> [SessionMediaItem] {
    switch row {
    case let .userText(id, text, _):
      return links(in: [OpenCodeMarkdownBlock(id: 0, kind: .paragraph(AttributedString(text)))], origin: .user, rowID: id)

    case let .userImages(id, images):
      return images.map { image(for: $0, origin: .user, rowID: id) }

    case let .userFiles(id, files):
      return files.map { SessionMediaItem(id: "file:\($0.id)", content: .attachedFile($0), origin: .user, rowID: id) }

    case let .assistantMarkdown(id, blocks, _):
      var files: [SessionMediaItem] = []
      for block in blocks {
        switch block.kind {
        case let .files(references):
          files += references.map { agentFile($0, origin: .agent, rowID: id) }
        case let .image(_, source):
          if let reference = AgentFileReference.fromLink(source), reference.kind.showsCard {
            files.append(agentFile(reference, origin: .agent, rowID: id))
          }
        default:
          break
        }
      }
      return files + links(in: blocks, origin: .agent, rowID: id)

    case let .tool(id, call):
      var result = call.imageAttachments.map { image(for: $0, origin: .tool, rowID: id) }
      // A file a tool wrote or read, when it's one that earns a card: code
      // paths stay in the transcript, as they do under a reply.
      if call.status == .completed, let file = call.fileReference, file.kind.showsCard {
        result.append(agentFile(file, origin: .tool, rowID: id))
      }
      return result

    case .compaction, .info, .modelSwitch, .notice, .sendFailure, .runError, .runRetry, .undone:
      return []
    }
  }

  private static func image(for attachment: OpenCodeImageAttachment, origin: SessionMediaItem.Origin, rowID: String) -> SessionMediaItem {
    SessionMediaItem(id: "image:\(attachment.id)", content: .image(attachment), origin: origin, rowID: rowID)
  }

  private static func agentFile(_ reference: AgentFileReference, origin: SessionMediaItem.Origin, rowID: String) -> SessionMediaItem {
    // Without its `:line`: the same file named twice is one card.
    let file = AgentFileReference(path: reference.path)
    return SessionMediaItem(id: "path:\(file.path)", content: .agentFile(file), origin: origin, rowID: rowID)
  }

  private static func links(in blocks: [OpenCodeMarkdownBlock], origin: SessionMediaItem.Origin, rowID: String) -> [SessionMediaItem] {
    LinkPreviewExtractor.labeledTargets(in: blocks, limit: linkLimit).map { link in
      SessionMediaItem(id: "link:\(link.target.key)", content: .link(link.target.url, label: link.label), origin: origin, rowID: rowID)
    }
  }

  /// One card per thing: an image by its blob when it has one, a file by
  /// its path whoever named it, a link by its normalised URL.
  private static func dedupeKey(_ item: SessionMediaItem, directory: String?) -> String {
    switch item.content {
    case let .image(attachment): attachment.mediaHash.map { "blob:\($0)" } ?? item.id
    case let .attachedFile(file): file.path.map { "path:" + absolute($0, in: directory) } ?? file.mediaHash.map { "blob:\($0)" } ?? item.id
    case let .agentFile(reference): "path:" + absolute(reference.path, in: directory)
    case .link: item.id
    }
  }

  /// A relative path within the session's folder, as the file reader
  /// resolves it; `~/…` and absolute paths as written.
  static func absolute(_ path: String, in directory: String?) -> String {
    guard let directory, !directory.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"),
          path.range(of: #"^[A-Za-z]:[/\\]"#, options: .regularExpression) == nil
    else { return path }
    let relative = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
    return directory.hasSuffix("/") ? directory + relative : directory + "/" + relative
  }
}
