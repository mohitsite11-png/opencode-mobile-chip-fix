import AVFoundation
import Combine
import Dependencies
import SwiftUI

/// A file target, resolved against the document or session that opened it.
nonisolated struct ViewerFile: Equatable, Sendable {
  var reference: AgentFileReference
  var directory: String?

  var target: AgentFileReference.Target? { reference.target(in: directory) }

  /// The open file's own folder: a document's relative links and images
  /// resolve against it.
  var fileDirectory: String? {
    target.map { ($0.absolutePath as NSString).deletingLastPathComponent }
  }

  /// "opencode-ios/OpenCode", "~/Downloads", or "/tmp": where it lives.
  var locationLabel: String? {
    guard let target else { return nil }
    let parent = (target.absolutePath as NSString).deletingLastPathComponent
    // A Windows target's absolute path is normalized; compare it with the
    // directory normalized the same way.
    let directory = AgentFileReference.comparableDirectory(self.directory)
    if let directory, parent == directory || parent.hasPrefix(directory + "/") {
      let project = (directory as NSString).lastPathComponent
      return parent == directory ? project : project + parent.dropFirst(directory.count)
    }
    if let home = AgentFileReference.home(from: directory), parent == home || parent.hasPrefix(home + "/") {
      return "~" + parent.dropFirst(home.count)
    }
    return parent
  }

  /// The reducer consumes ordered transfer events; cancellation stops the transfer.
  func phases(server: OpenCodeServer, confirmedSize: Int64?, export: Bool = false) -> AsyncStream<Phase> {
    AsyncStream { continuation in
      let work = Task {
        defer { continuation.finish() }
        do {
          if export {
            let url = try await download(server: server) { received, expected in
              continuation.yield(.downloading(received: received, expected: expected))
            }
            continuation.yield(.ready(.quickLook(url), localURL: url))
          } else {
            try await open(server: server, confirmedSize: confirmedSize) { continuation.yield($0) }
          }
        } catch {
          if !Task.isCancelled { continuation.yield(.failed(error as? AgentFileError ?? .network(error.localizedDescription))) }
        }
      }
      continuation.onTermination = { _ in work.cancel() }
    }
  }

  /// "Downloading 1.2 MB of 3.1 MB"; before the first bytes, just the size.
  nonisolated static func progressText(received: Int64, expected: Int64?) -> String {
    let total = expected.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
    guard received > 0 else { return total.map { "Downloading \($0)" } ?? "Downloading…" }
    let done = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
    return total.map { "Downloading \(done) of \($0)" } ?? "Downloading \(done)"
  }

  /// Blob originals use the same authenticated route as the transcript chip, never `/api/fs/read`.
  private func original(server: OpenCodeServer) -> (request: URLRequest, cacheKey: String)? {
    if let blob = reference.movieBlob {
      guard let request = MediaReferenceResolver.originalRequest(server: server, hash: blob.hash) else { return nil }
      return (request, OpenCodeMediaReference.uri(forHash: blob.hash))
    }
    guard let target, let request = server.fileReadRequest(target) else { return nil }
    return (request, target.absolutePath)
  }

  /// The copy already downloaded to Caches, for a file that doesn't stream
  /// (not video or audio) and isn't a media blob.
  func cachedCopy(server: OpenCodeServer) -> URL? {
    guard !reference.kind.isTimeBased, reference.movieBlob == nil, let (_, key) = original(server: server) else { return nil }
    let url = AgentFileLoader.cacheURL(server: server, absolutePath: key, name: reference.name)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  private func open(server: OpenCodeServer, confirmedSize: Int64?, update: @escaping @Sendable (Phase) -> Void) async throws {
    guard let (request, _) = original(server: server) else { throw AgentFileError.unreadable }
    // A file opened again shows its copy at once (no probe or download wait),
    // then one conditional read asks whether it changed: 304 keeps what's
    // shown, a changed file replaces it, a 404 says Not found, and an offline
    // failure keeps the copy.
    if confirmedSize == nil, let copy = cachedCopy(server: server) {
      update(.ready(await content(at: copy), localURL: copy))
      let before = Self.modified(copy)
      let url: URL
      do {
        url = try await download(server: server) { _, _ in }
      } catch AgentFileError.notFound {
        try Task.checkCancellation()
        update(.failed(.notFound))
        return
      } catch {
        try Task.checkCancellation()
        return
      }
      try Task.checkCancellation()
      if Self.modified(url) != before { update(.ready(await content(at: url), localURL: url)) }
      return
    }
    let expectedSize: Int64?
    if let confirmedSize {
      expectedSize = confirmedSize
    } else {
      let probe = try await AgentFileLoader.probe(request, server: server)
      try Task.checkCancellation()
      if reference.kind.isTimeBased, probe.supportsRanges {
        let loader = StreamingFileLoader(request: request, server: server, mime: reference.movieBlob?.mime ?? probe.mime, fileName: reference.name)
        guard let asset = loader.makeAsset() else {
          loader.invalidate()
          throw AgentFileError.unreadable
        }
        let playback = await FilePlayback(player: AVPlayer(playerItem: AVPlayerItem(asset: asset)), loader: loader)
        update(.ready(.player(playback), localURL: nil))
        return
      }
      let size = [reference.movieBlob?.byteCount, probe.size].compactMap { $0 }.filter { $0 >= 0 }.max()
      if reference.movieBlob != nil && size == nil { throw AgentFileError.unreadable }
      if let size, size > AgentFileLoader.confirmationBytes {
        update(.confirmLarge(size: size))
        return
      }
      expectedSize = size
    }
    update(.downloading(received: 0, expected: expectedSize))
    let url = try await download(server: server) { received, expected in
      update(.downloading(received: received, expected: expected ?? expectedSize))
    }
    try Task.checkCancellation()
    let content = await content(at: url)
    try Task.checkCancellation()
    update(.ready(content, localURL: url))
  }

  private func content(at url: URL) async -> Content {
    switch reference.kind {
    case .video, .audio:
      return await .player(FilePlayback(player: AVPlayer(url: url)))
    case .image:
      return await Self.loadImage(at: url).map(Content.image) ?? .quickLook(url)
    case .text:
      let markdown = AgentTextDocument.markdownExtensions.contains(AttachmentFileType.fileExtension(reference.name)) && reference.line == nil
      return await Self.loadTextContent(at: url, fileName: reference.name, focusLine: reference.line, isMarkdown: markdown) ?? .quickLook(url)
    case .pdf, .document:
      return .quickLook(url)
    }
  }

  private static func modified(_ url: URL) -> Date? {
    try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
  }

  func download(server: OpenCodeServer, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
    guard let (request, key) = original(server: server) else { throw AgentFileError.unreadable }
    let url = AgentFileLoader.cacheURL(server: server, absolutePath: key, name: reference.name)
    return try await AgentFileLoader.download(request, to: url, server: server, progress: progress)
  }

  nonisolated enum Content: Equatable, Sendable {
    case player(FilePlayback)
    /// Shown like a transcript image: zoomable, dragged down to dismiss.
    case image(UIImage)
    case quickLook(URL)
    case text(AgentTextDocument)
    /// Rendered like a reply, with the source a toggle away.
    case markdown([OpenCodeMarkdownBlock], source: AgentTextDocument)
  }

  nonisolated enum Phase: Equatable, Sendable {
    case opening
    case downloading(received: Int64, expected: Int64?)
    case confirmLarge(size: Int64)
    /// `localURL` is the downloaded copy, for Share; nil while streaming.
    case ready(Content, localURL: URL?)
    case failed(AgentFileError)
  }

  /// Decoded here, at most `ImageDownsampling.viewerMaxPixels`: a huge
  /// render or panorama never takes hundreds of megabytes. Share sends the
  /// file itself, at full size.
  @concurrent
  static func loadImage(at url: URL) async -> UIImage? {
    ImageDownsampling.viewerImage(contentsOf: url)
  }

  @concurrent
  static func loadTextContent(
    at url: URL,
    fileName: String,
    focusLine: Int?,
    isMarkdown: Bool
  ) async -> Content? {
    autoreleasepool {
      guard let source = AgentFileLoader.readText(at: url) else { return nil }
      let document = AgentTextDocument(source: source, fileName: fileName, focusLine: focusLine)
      let renderMarkdown = isMarkdown && !document.usesLazyTextView
      return renderMarkdown ? .markdown(OpenCodeMarkdownBlock.blocks(from: source), source: document) : .text(document)
    }
  }
}

/// The lifetime of one playback and its audio session follows the loaded content.
@MainActor @Observable final class FilePlayback: Equatable {
  nonisolated static func == (lhs: FilePlayback, rhs: FilePlayback) -> Bool { lhs === rhs }

  let player: AVPlayer
  let loader: StreamingFileLoader?
  private(set) var isItemReady = false
  @ObservationIgnored private var observations = Set<AnyCancellable>()
  private let holder: AudioSessionOwner.Holder
  private let audio: MediaPlaybackAudio

  init(player: AVPlayer, loader: StreamingFileLoader? = nil, audio: MediaPlaybackAudio = .live) {
    @Dependency(\.audioSessionOwner) var owner
    self.player = player
    self.loader = loader
    self.audio = audio
    let sessionOwner = owner
    holder = sessionOwner.holder(deactivate: audio.deactivate)
    player.publisher(for: \.currentItem)
      .map { @Sendable item in
        item?.publisher(for: \.status).eraseToAnyPublisher() ?? Just(.unknown).eraseToAnyPublisher()
      }
      .switchToLatest()
      .sink { @Sendable [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self else { return }
          // A queued notification may belong to the previous item.
          let ready = self.player.currentItem?.status == .readyToPlay
          if isItemReady != ready { isItemReady = ready }
        }
      }
      .store(in: &observations)
    audio.perform { [holder, weak self] in
      do { try holder.activate { try audio.activate(sessionOwner.activeCount > 1) } }
      catch { holder.release() }
      Task { @MainActor [weak self] in self?.player.play() }
    }
  }

  nonisolated deinit {
    player.pause()
    loader?.invalidate()
    audio.perform { [holder] in holder.release() }
  }
}
