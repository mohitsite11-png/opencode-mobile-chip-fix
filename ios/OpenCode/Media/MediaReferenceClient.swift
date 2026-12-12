import ComposableArchitecture
import Foundation
import Synchronization
import SwiftUI
import UIKit

nonisolated enum MediaReferenceLoadResult: Equatable, Sendable {
  case loaded(Data)
  /// The server answered 404 (blob missing or released).
  case unavailable
  /// Transport or server error after `NetworkRetry` exhausted its GET policy.
  case failed(String)
}

/// Whether the server still has a blob, asked without its bytes.
nonisolated enum MediaReferenceProbeResult: Equatable, Sendable {
  case available
  case unavailable
  case failed
}

nonisolated struct MediaReferenceClient: Sendable {
  var cachedData: @Sendable (_ hash: String) -> Data? = { _ in nil }
  var isUnavailable: @Sendable (_ server: OpenCodeServer?, _ hash: String) -> Bool = { _, _ in false }
  var load: @Sendable (_ server: OpenCodeServer, _ hash: String) async -> MediaReferenceLoadResult = { _, _ in
    .unavailable
  }
  var probe: @Sendable (_ server: OpenCodeServer, _ hash: String) async -> MediaReferenceProbeResult = { _, _ in
    .unavailable
  }

  func isUnavailable(_ server: OpenCodeServer? = nil, hash: String) -> Bool {
    isUnavailable(server, hash)
  }

  func load(_ server: OpenCodeServer, hash: String) async -> MediaReferenceLoadResult {
    await load(server, hash)
  }

  func probe(_ server: OpenCodeServer, hash: String) async -> MediaReferenceProbeResult {
    await probe(server, hash)
  }
}

nonisolated extension MediaReferenceClient: DependencyKey {
  static var liveValue: Self {
    Self(loader: .shared)
  }

  static let testValue = Self()

  static func live(
    directory: URL? = nil,
    maxDiskBytes: Int = MediaReferenceLoader.maxDiskBytes,
    fetch: @escaping MediaReferenceLoader.Fetch = MediaReferenceLoader.liveFetch,
    probe: @escaping MediaReferenceLoader.Probe = MediaReferenceLoader.liveProbe,
    notificationCenter: NotificationCenter = .default
  ) -> Self {
    Self(loader: MediaReferenceLoader(
      directory: directory, maxDiskBytes: maxDiskBytes, fetch: fetch, probe: probe, notificationCenter: notificationCenter
    ))
  }

  init(loader: MediaReferenceLoader) {
    self.init(
      cachedData: { loader.cachedData($0) },
      isUnavailable: { loader.isUnavailable(server: $0, $1) },
      load: { server, hash in
        await loader.load(server: server, hash: hash)
      },
      probe: { server, hash in
        await loader.probe(server: server, hash: hash)
      }
    )
  }
}

nonisolated extension DependencyValues {
  var mediaReferenceClient: MediaReferenceClient {
    get { self[MediaReferenceClient.self] }
    set { self[MediaReferenceClient.self] = newValue }
  }
}

/// Memory (`Mutex`) and disk cache for immutable `media:<hash>` blobs,
/// coalescing concurrent in-flight fetches per hash via `CoalescedLoaderActor`.
actor MediaReferenceLoader: CoalescedLoaderActor {
  typealias Output = MediaReferenceLoadResult
  typealias Fetch = @Sendable (_ server: OpenCodeServer, _ hash: String) async throws(OpenCodeClientError) -> FetchResponse
  /// A bodiless existence check; throws the server's 404 when it's gone.
  typealias Probe = @Sendable (_ server: OpenCodeServer, _ hash: String) async throws(OpenCodeClientError) -> Void

  nonisolated struct FetchResponse: Equatable, Sendable {
    var statusCode: Int
    var data: Data
  }

  private nonisolated struct UnavailableKey: Hashable, Sendable {
    var serverID: String
    var hash: String
  }

  private nonisolated struct MemoryState: Sendable {
    var entries: [String: Data] = [:]
    var order: [String] = []
    var totalBytes = 0
    /// Per-server 404 cache in memory only; never persisted across launches.
    var unavailable: Set<UnavailableKey> = []
    /// Per-server blobs a probe found, so a remounted chip doesn't ask again.
    var present: Set<UnavailableKey> = []
  }

  nonisolated static let maxMemoryBytes = 48 * 1024 * 1024
  nonisolated static let maxMemoryEntries = 64
  nonisolated static let maxBlobBytes = 25 * 1024 * 1024
  /// The disk tier's budget. Past it, least recently used blobs go until a
  /// quarter of it is free. Every blob here came from a server and can be
  /// fetched again; unsent composer photos live in the draft store.
  nonisolated static let maxDiskBytes = 256 * 1024 * 1024

  fileprivate static let shared = MediaReferenceLoader(
    directory: URL.cachesDirectory.appending(component: "media-references", directoryHint: .isDirectory)
  )

  nonisolated private let directory: URL?
  private let fetch: Fetch
  private let probeFetch: Probe
  nonisolated let maxDiskBytes: Int
  nonisolated private let memory = Mutex(MemoryState())
  nonisolated private let memoryWarning = Mutex<(center: NotificationCenter, token: any NSObjectProtocol)?>(nil)
  var inFlight: [String: Task<MediaReferenceLoadResult, Never>] = [:]
  /// Bytes on disk, counted once from metadata, then kept by writes.
  private var diskBytes: Int?

  init(
    directory: URL?,
    maxDiskBytes: Int = MediaReferenceLoader.maxDiskBytes,
    fetch: @escaping Fetch = MediaReferenceLoader.liveFetch,
    probe: @escaping Probe = MediaReferenceLoader.liveProbe,
    notificationCenter: NotificationCenter = .default
  ) {
    self.directory = directory
    self.maxDiskBytes = maxDiskBytes
    self.fetch = fetch
    self.probeFetch = probe
    // A memory warning drops the blobs held in memory; the disk tier stays.
    memoryWarning.withLock { observer in
      let token = notificationCenter.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
      ) { [weak self] _ in
        self?.purgeMemory()
      }
      observer = (notificationCenter, token)
    }
  }

  deinit {
    memoryWarning.withLock { observer in
      if let observer { observer.center.removeObserver(observer.token) }
    }
  }

  /// Per-server 404s are kept: they're tiny and would only be fetched again.
  nonisolated func purgeMemory() {
    memory.withLock { state in
      state.entries = [:]
      state.order = []
      state.totalBytes = 0
    }
  }

  nonisolated static func shortHash(_ hash: String) -> String {
    String(hash.prefix(12))
  }

  /// Synchronous in-memory cache lookup only; disk reads run off the main
  /// thread inside `load(server:hash:)`.
  nonisolated func cachedData(_ rawHash: String) -> Data? {
    let hash = rawHash.lowercased()
    guard OpenCodeMediaReference.isValidHash(hash) else { return nil }
    return memory.withLock { state -> Data? in
      guard let data = state.entries[hash] else { return nil }
      state.order.removeAll { $0 == hash }
      state.order.append(hash)
      return data
    }
  }

  nonisolated func isUnavailable(server: OpenCodeServer?, _ rawHash: String) -> Bool {
    guard let server else { return false }
    let hash = rawHash.lowercased()
    let key = UnavailableKey(serverID: server.persistenceID, hash: hash)
    return memory.withLock { state in
      state.entries[hash] == nil && state.unavailable.contains(key)
    }
  }

  func load(server: OpenCodeServer, hash rawHash: String) async -> MediaReferenceLoadResult {
    let hash = rawHash.lowercased()
    let prefix = Self.shortHash(hash)
    guard OpenCodeMediaReference.isValidHash(hash) else {
      AppLog.network.notice("Media ref \(prefix): invalid hash")
      return .unavailable
    }

    let unavailableKey = UnavailableKey(serverID: server.persistenceID, hash: hash)
    switch memory.withLock({ state -> MediaReferenceLoadResult? in
      if let data = state.entries[hash] {
        state.order.removeAll { $0 == hash }
        state.order.append(hash)
        return .loaded(data)
      }
      if state.unavailable.contains(unavailableKey) {
        return .unavailable
      }
      return nil
    }) {
    case let .loaded(data)?:
      AppLog.network.info("Media ref \(prefix): cache hit (memory, \(data.count) bytes, status 200)")
      return .loaded(data)
    case .unavailable?:
      AppLog.network.info("Media ref \(prefix): cache hit (memory unavailable, 0 bytes, status 404)")
      return .unavailable
    case .failed?, nil:
      break
    }

    if let data = readDisk(hash) {
      storeMemory(hash: hash, data: data)
      AppLog.network.info("Media ref \(prefix): cache hit (disk, \(data.count) bytes, status 200)")
      return .loaded(data)
    }

    let key = "\(server.persistenceID)|\(hash)"
    return await coalesce(key) {
      await self.resolve(server: server, hash: hash)
    }
  }

  /// Whether `server` still has the blob, for a chip that shows only its
  /// name: memory, then disk, then a conditional GET the server answers
  /// 304 with no body (its ETag is the hash), so no bytes are fetched.
  func probe(server: OpenCodeServer, hash rawHash: String) async -> MediaReferenceProbeResult {
    let hash = rawHash.lowercased()
    let prefix = Self.shortHash(hash)
    guard OpenCodeMediaReference.isValidHash(hash) else { return .unavailable }
    let key = UnavailableKey(serverID: server.persistenceID, hash: hash)
    if let known = memory.withLock({ state -> MediaReferenceProbeResult? in
      if state.entries[hash] != nil || state.present.contains(key) { return .available }
      if state.unavailable.contains(key) { return .unavailable }
      return nil
    }) {
      return known
    }
    if let directory, FileManager.default.fileExists(atPath: directory.appending(component: "\(hash).blob").path) {
      return .available
    }
    do throws(OpenCodeClientError) {
      try await probeFetch(server, hash)
      memory.withLock { _ = $0.present.insert(key) }
      AppLog.network.info("Media ref \(prefix): probe found (0 bytes)")
      return .available
    } catch {
      if error.statusCode == 404 {
        markUnavailable(serverID: server.persistenceID, hash: hash)
        AppLog.network.notice("Media ref \(prefix): probe HTTP 404")
        return .unavailable
      }
      AppLog.network.notice("Media ref \(prefix): probe failed (\(error.statusCode.map { "HTTP \($0)" } ?? OpenCodeClient.logDescription(error)))")
      return .failed
    }
  }

  private func resolve(server: OpenCodeServer, hash: String) async -> MediaReferenceLoadResult {
    let prefix = Self.shortHash(hash)
    let unavailableKey = UnavailableKey(serverID: server.persistenceID, hash: hash)
    if let cached = memory.withLock({ state -> MediaReferenceLoadResult? in
      if let data = state.entries[hash] { return .loaded(data) }
      if state.unavailable.contains(unavailableKey) { return .unavailable }
      return nil
    }) {
      return cached
    }
    if let data = readDisk(hash) {
      storeMemory(hash: hash, data: data)
      AppLog.network.info("Media ref \(prefix): cache hit (disk, \(data.count) bytes, status 200)")
      return .loaded(data)
    }

    do throws(OpenCodeClientError) {
      let response = try await fetch(server, hash)
      guard response.data.count <= Self.maxBlobBytes else {
        AppLog.network.notice("Media ref \(prefix): HTTP \(response.statusCode) (\(response.data.count) bytes exceeds limit, cache miss)")
        return .failed("Couldn’t load media")
      }
      storeMemory(hash: hash, data: response.data)
      writeDisk(hash: hash, data: response.data)
      AppLog.network.info("Media ref \(prefix): HTTP \(response.statusCode) (\(response.data.count) bytes, cache miss)")
      return .loaded(response.data)
    } catch {
      if error.statusCode == 404 {
        markUnavailable(serverID: server.persistenceID, hash: hash)
        AppLog.network.notice("Media ref \(prefix): HTTP 404 (0 bytes, cache miss)")
        return .unavailable
      }
      let statusSummary = error.statusCode.map { "HTTP \($0)" } ?? OpenCodeClient.logDescription(error)
      AppLog.network.notice("Media ref \(prefix): failed (\(statusSummary), 0 bytes, cache miss)")
      return .failed(error.message)
    }
  }

  nonisolated private func storeMemory(hash: String, data: Data) {
    let bytes = data.count
    memory.withLock { state in
      if let previousData = state.entries.removeValue(forKey: hash) {
        state.totalBytes -= previousData.count
      }
      state.order.removeAll { $0 == hash }
      state.unavailable = state.unavailable.filter { $0.hash != hash }
      guard bytes <= Self.maxMemoryBytes else { return }
      while state.totalBytes > Self.maxMemoryBytes - bytes || state.order.count >= Self.maxMemoryEntries {
        let oldest = state.order.removeFirst()
        if let removedData = state.entries.removeValue(forKey: oldest) {
          state.totalBytes -= removedData.count
        }
      }
      state.entries[hash] = data
      state.order.append(hash)
      state.totalBytes += bytes
    }
  }

  nonisolated private func markUnavailable(serverID: String, hash: String) {
    let key = UnavailableKey(serverID: serverID, hash: hash)
    memory.withLock { state in
      state.unavailable.insert(key)
    }
  }

  nonisolated private func readDisk(_ hash: String) -> Data? {
    guard let directory else { return nil }
    let blobURL = directory.appending(component: "\(hash).blob")
    guard let data = try? Data(contentsOf: blobURL), data.count <= Self.maxBlobBytes else { return nil }
    // A read is a use: the trim goes by modification date.
    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: blobURL.path)
    return data
  }

  private func writeDisk(hash: String, data: Data) {
    guard let directory else { return }
    let blobURL = directory.appending(component: "\(hash).blob")
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: blobURL, options: .atomic)
    } catch {
      AppLog.network.error("Media ref \(Self.shortHash(hash)): couldn’t write disk cache (\((error as NSError).code))")
      return
    }
    let total = diskBytes.map { $0 + data.count } ?? Self.trim(directory, to: .max, keeping: hash)
    diskBytes = total > maxDiskBytes ? Self.trim(directory, to: maxDiskBytes / 4 * 3, keeping: hash) : total
  }

  /// Deletes the least recently used blobs, reading only file metadata,
  /// until at most `limit` bytes remain (never `keeping`, just written).
  /// Returns the bytes left.
  nonisolated static func trim(_ directory: URL, to limit: Int, keeping: String) -> Int {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
    let blobs = files.compactMap { url -> (url: URL, bytes: Int, used: Date)? in
      guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
      return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
    }
    var total = blobs.reduce(0) { $0 + $1.bytes }
    guard total > limit else { return total }
    for blob in blobs.sorted(by: { $0.used < $1.used }) where total > limit && blob.url.lastPathComponent != "\(keeping).blob" {
      do {
        try FileManager.default.removeItem(at: blob.url)
        total -= blob.bytes
      } catch {
        AppLog.network.error("Media refs: couldn’t trim a blob (\((error as NSError).code))")
      }
    }
    AppLog.network.info("Media refs: trimmed disk cache to \(total) bytes")
    return total
  }

  @concurrent
  static func liveFetch(
    server: OpenCodeServer,
    hash: String
  ) async throws(OpenCodeClientError) -> FetchResponse {
    try await liveRequest(server: server, hash: hash, conditional: false)
  }

  /// Sends the hash as `If-None-Match`: the server's ETag is the hash, so a
  /// blob it still has answers 304 with no body.
  @concurrent
  static func liveProbe(server: OpenCodeServer, hash: String) async throws(OpenCodeClientError) {
    _ = try await liveRequest(server: server, hash: hash, conditional: true)
  }

  @concurrent
  private static func liveRequest(
    server: OpenCodeServer,
    hash: String,
    conditional: Bool
  ) async throws(OpenCodeClientError) -> FetchResponse {
    @Dependency(\.serverLink) var link
    let server = link.resolve(server)
    guard let original = MediaReferenceResolver.originalRequest(server: server, hash: hash), let url = original.url else {
      throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
    }
    let contact = server.persistenceID
    @Dependency(\.openCodeTransport) var sessions
    return try await NetworkRetry.run(
      NetworkRetry.currentPolicy,
      idempotency: .idempotent,
      label: "GET /api/experimental/media/\(shortHash(hash))",
      reachable: { await ServerContact.shared.next(from: contact) }
    ) { _ throws(OpenCodeClientError) in
      var request = original
      if conditional { request.setValue("\"\(hash)\"", forHTTPHeaderField: "If-None-Match") }

      let observation = OpenCodeClient.NetworkObservation(
        request: request,
        diagnosticPath: "/api/experimental/media/<hash>"
      )
      defer { observation.end() }

      do {
        let (data, response): (Data, URLResponse)
        if let delegate = observation.delegate {
          (data, response) = try await sessions.media.data(for: observation.request, delegate: delegate)
        } else {
          (data, response) = try await sessions.media.data(for: observation.request)
        }
        observation.received(data, response: response)
        guard let http = response as? HTTPURLResponse else {
          throw OpenCodeClientError(message: "The server returned an invalid response.")
        }
        let status = http.statusCode
        if (200..<300).contains(status) || (conditional && status == 304) {
          ServerContact.shared.heard(from: contact, at: response.url)
          return FetchResponse(
            statusCode: status,
            data: data
          )
        }
        throw OpenCodeClientError(
          message: status == 401 ? "The server rejected these credentials." : "The server returned HTTP \(status).",
          statusCode: status,
          retryAfter: OpenCodeClientError.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
        )
      } catch let error as OpenCodeClientError {
        throw error
      } catch {
        observation.failed(error)
        let transport = TransportFailure(error, requestURL: url, contact: .shared)
        var failure = transport.map(OpenCodeClientError.unreachable)
          ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        let nsError = error as NSError
        failure.urlErrorCode = nsError.domain == NSURLErrorDomain ? nsError.code : nil
        throw failure
      }
    }
  }
}

/// Non-View helpers so SwiftUI views can read and load `media:<hash>` blobs
/// without holding `@Dependency` properties on `View` structs.
nonisolated enum MediaReferenceResolver {
  /// The same authenticated original for small cached reads and the viewer’s
  /// range probe / streaming download. Constructing a request performs no I/O.
  static func originalRequest(server: OpenCodeServer, hash: String) -> URLRequest? {
    guard OpenCodeMediaReference.isValidHash(hash), let url = server.endpoint(path: "/api/experimental/media/\(hash)") else { return nil }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.httpShouldHandleCookies = false
    request.setValue("*/*", forHTTPHeaderField: "Accept")
    server.authorize(&request)
    return request
  }

  static func cachedData(_ hash: String?) -> Data? {
    guard let hash else { return nil }
    @Dependency(\.mediaReferenceClient) var client
    return client.cachedData(hash)
  }

  static func isUnavailable(_ attachment: OpenCodeImageAttachment, server: OpenCodeServer? = nil) -> Bool {
    if attachment.isUnavailable { return true }
    guard let hash = attachment.mediaHash else { return false }
    @Dependency(\.mediaReferenceClient) var client
    return client.isUnavailable(server, hash)
  }

  static func isUnavailable(file: OpenCodeTranscriptFile, server: OpenCodeServer? = nil) -> Bool {
    if file.isUnavailable { return true }
    guard let hash = file.mediaHash else { return false }
    @Dependency(\.mediaReferenceClient) var client
    return client.isUnavailable(server, hash)
  }

  static func resolvedData(for attachment: OpenCodeImageAttachment) -> Data? {
    if !attachment.data.isEmpty { return attachment.data }
    return cachedData(attachment.mediaHash)
  }

  /// An inline thumbnail (`ImageDownsampling.thumbnail`) from the shared
  /// cache, else decoded from bytes already in memory; nil while they load.
  /// The viewer, Save and Share decode the original (`CachedImage.decoded`).
  static func thumbnail(id: String, data: Data, mediaHash: String?) -> UIImage? {
    @Dependency(\.transcriptImageCache) var cache
    let key = "thumb:" + CachedImage.cacheKey(id: id, mediaHash: mediaHash)
    if let hit = cache.image(forKey: key) { return hit }
    let resolved = data.isEmpty ? cachedData(mediaHash) : data
    guard let resolved, !resolved.isEmpty, let image = ImageDownsampling.thumbnail(resolved) else { return nil }
    cache.insert(image, forKey: key)
    return image
  }

  static func thumbnail(for attachment: OpenCodeImageAttachment) -> UIImage? {
    thumbnail(id: attachment.id, data: attachment.data, mediaHash: attachment.mediaHash)
  }

  /// What the viewer opens a page on, at once: the cached original, else the
  /// thumbnail its row shows (the same point size). A thumbnail with fewer
  /// pixels than its original comes with `original`, the inline bytes (empty
  /// for a `media:` hash) its original decodes from off the main actor.
  static func viewerPage(id: String, data: Data, mediaHash: String?, needsPixels: Bool) -> (image: UIImage?, original: Data?)? {
    if !needsPixels {
      if !data.isEmpty { return (nil, data) }
      if mediaHash != nil { return (nil, nil) }
      // With no backing, a cached image might be the only copy.
    }
    @Dependency(\.transcriptImageCache) var cache
    if let hit = cache.image(forKey: CachedImage.cacheKey(id: id, mediaHash: mediaHash)) { return (hit, nil) }
    guard let image = thumbnail(id: id, data: data, mediaHash: mediaHash) else { return mediaHash == nil ? nil : (nil, nil) }
    return (image, image.scale < 1 ? data : nil)
  }

  /// A viewer page's original, decoded off the main actor so it draws
  /// without decompressing at commit: from `data`, else the `media:` blob.
  @concurrent
  static func original(data: Data, mediaHash: String?, server: OpenCodeServer?) async -> UIImage? {
    var bytes = data
    if bytes.isEmpty, let mediaHash {
      @Dependency(\.mediaReferenceClient) var client
      if let cached = client.cachedData(mediaHash) {
        bytes = cached
      } else if let server, case let .loaded(loaded) = await client.load(server, hash: mediaHash) {
        bytes = loaded
      }
    }
    guard !bytes.isEmpty, !Task.isCancelled else { return nil }
    return UIImage(data: bytes).map { $0.preparingForDisplay() ?? $0 }
  }

  @MainActor
  static func isZoomHidden(_ id: String) -> Bool {
    MediaZoomSources.shared.isHidden([id])
  }

  @concurrent
  static func loadData(server: OpenCodeServer, hash: String) async -> MediaReferenceLoadResult {
    @Dependency(\.mediaReferenceClient) var client
    return await client.load(server, hash: hash)
  }

  @concurrent
  static func probe(server: OpenCodeServer, hash: String) async -> MediaReferenceProbeResult {
    @Dependency(\.mediaReferenceClient) var client
    return await client.probe(server, hash: hash)
  }

  /// A plain-text file's text and card summary, read off the main actor
  /// (a pasted log can be megabytes); nil for any other file.
  @concurrent
  static func pastedText(mime: String, data: Data) async -> (text: String, summary: PastedTextSummary)? {
    PastedText.text(mime: mime, data: data).map { ($0, PastedTextSummary($0)) }
  }

  @concurrent
  static func loadImage(
    server: OpenCodeServer?,
    attachment: OpenCodeImageAttachment
  ) async -> Result<UIImage, MediaAttachmentFailure> {
    if attachment.isUnavailable { return .failure(.unavailable) }
    if let image = thumbnail(for: attachment) { return .success(image) }
    guard let server, let hash = attachment.mediaHash else { return .failure(.unavailable) }
    @Dependency(\.mediaReferenceClient) var client
    switch await client.load(server, hash: hash) {
    case let .loaded(data):
      guard let image = thumbnail(id: attachment.id, data: data, mediaHash: hash) else {
        return .failure(.failed)
      }
      return .success(image)
    case .unavailable:
      return .failure(.unavailable)
    case .failed:
      return .failure(.failed)
    }
  }
}

nonisolated enum MediaAttachmentFailure: Error, Equatable, Sendable {
  case unavailable
  case failed
}

nonisolated struct MediaAttachmentRetryState: Equatable, Sendable {
  var failure: MediaAttachmentFailure?
  var attempt = 0

  var isTransientFailure: Bool {
    failure == .failed
  }

  mutating func beginLoad() {
    failure = nil
  }

  mutating func retry() {
    failure = nil
    attempt += 1
  }
}

/// Shown when a `media:<hash>` reference answers 404 or arrives as the
/// server's `[media unavailable: <name> (<mime>)]` placeholder.
struct MediaAttachmentUnavailableView: View {
  var name: String?
  var compact = false
  var onRetry: (() -> Void)? = nil
  var isTransientFailure = false

  private var displayTitle: String {
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
      return name
    }
    return "Image"
  }

  private var subtitle: String {
    isTransientFailure ? "Couldn’t load image" : "Media unavailable"
  }

  var body: some View {
    if compact {
      ZStack {
        Color(.secondarySystemBackground)
        Image(systemName: "photo.badge.exclamationmark")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(displayTitle)
      .accessibilityValue(subtitle)
      .accessibilityIdentifier("media-unavailable")
    } else {
      let content = VStack(spacing: 6) {
        Image(systemName: isTransientFailure ? "arrow.clockwise" : "photo.badge.exclamationmark")
          .font(.title3)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(displayTitle)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(subtitle)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(10)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(.secondarySystemBackground))
      if let onRetry, isTransientFailure {
        Button(action: onRetry) { content }
          .buttonStyle(.plain)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(displayTitle)
          .accessibilityValue(subtitle)
          .accessibilityHint("Tries again")
          .accessibilityIdentifier("media-unavailable")
      } else {
        content
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(displayTitle)
          .accessibilityValue(subtitle)
          .accessibilityIdentifier("media-unavailable")
      }
    }
  }
}

/// Renders one image attachment in a user message strip: inline bytes, a
/// `media:<hash>` reference loaded through `MediaReferenceClient`, or a
/// clear unavailable state on 404 / `[media unavailable: ...]`.
struct UserImageAttachmentTile: View {
  let messageID: String
  let images: [OpenCodeImageAttachment]
  let attachment: OpenCodeImageAttachment
  let index: Int
  let side: CGFloat
  let corners: UserSurfaceCorners
  let isPending: Bool
  let isZoomHidden: Bool
  let onPreviewImage: (TranscriptImagePreview) -> Void

  @Environment(\.transcriptDragContext) private var dragContext
  @State private var loadedImage: UIImage?
  @State private var retryState = MediaAttachmentRetryState()

  private var resolvedImage: UIImage? {
    loadedImage ?? MediaReferenceResolver.thumbnail(for: attachment)
  }

  private var isUnavailable: Bool {
    attachment.isUnavailable
      || retryState.failure == .unavailable
      || MediaReferenceResolver.isUnavailable(attachment, server: dragContext.server)
  }

  var body: some View {
    let shape = corners.shape(radius: TranscriptMetrics.cardCornerRadius)
    if let image = resolvedImage, !isUnavailable {
      let dragData = MediaReferenceResolver.resolvedData(for: attachment)
      Button {
        if let preview = TranscriptImagePreview(
          attachments: images,
          selectedID: attachment.id,
          label: "Attached image",
          server: dragContext.server
        ) {
          onPreviewImage(preview)
        }
      } label: {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
          .opacity(isZoomHidden ? 0 : 1) // tap-target: ok full-screen media zooms out of this image; it's back when the viewer closes
          .frame(width: side, height: side)
          .clipShape(shape)
          .mediaZoomSource(id: attachment.id, cornerRadius: TranscriptMetrics.cardCornerRadius)
          .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
      }
      .buttonStyle(.plain)
      .disabled(isPending)
      .transcriptDragSource(
        isPending || dragData == nil
          ? nil
          : .imageAttachment(id: attachment.id, data: dragData!, name: attachment.name ?? "image-\(index + 1)"),
        cornerRadius: TranscriptMetrics.cardCornerRadius
      )
      .accessibilityLabel(images.count == 1 ? "Open attached image" : "Open attached image \(index + 1) of \(images.count)")
    } else if isUnavailable {
      MediaAttachmentUnavailableView(name: attachment.name)
        .frame(width: side, height: side)
        .clipShape(shape)
        .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
    } else if retryState.isTransientFailure {
      MediaAttachmentUnavailableView(name: attachment.name, onRetry: { retryState.retry() }, isTransientFailure: true)
        .frame(width: side, height: side)
        .clipShape(shape)
        .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
    } else {
      ZStack {
        Color(.secondarySystemBackground)
        ProgressView().controlSize(.small)
      }
      .frame(width: side, height: side)
      .clipShape(shape)
      .background(SendLandingProbe(itemID: SendLandingProbe.imageID(messageID, index: index)).accessibilityHidden(true))
      .task(id: "\(dragContext.server?.persistenceID ?? "")|\(attachment.mediaHash ?? attachment.id)#\(retryState.attempt)") {
        retryState.beginLoad()
        switch await MediaReferenceResolver.loadImage(server: dragContext.server, attachment: attachment) {
        case let .success(image):
          loadedImage = image
        case let .failure(reason):
          retryState.failure = reason
        }
      }
    }
  }
}

/// One tile in `ToolImageMosaic`, supporting inline bytes, `media:<hash>`
/// references, and unavailable placeholders.
struct ToolImageMosaicTile: View {
  let attachment: OpenCodeImageAttachment
  let initialImage: UIImage?
  let index: Int
  let total: Int
  let onPreview: (String) -> Void
  /// The loaded image's size, for the mosaic to lay out its shape.
  var onLoad: (CGSize) -> Void = { _ in }

  @Environment(\.transcriptDragContext) private var dragContext
  @State private var loadedImage: UIImage?
  @State private var retryState = MediaAttachmentRetryState()

  private var resolvedImage: UIImage? {
    loadedImage ?? initialImage ?? MediaReferenceResolver.thumbnail(for: attachment)
  }

  /// The load task's identity. It includes whether the image is shown, so
  /// the task runs again when a memory warning empties the caches under a
  /// tile shown warm, not only for a new hash or a retry.
  nonisolated static func loadKey(server: OpenCodeServer?, hash: String?, attempt: Int, hasImage: Bool) -> String {
    "\(server?.persistenceID ?? "")|\(hash ?? "")#\(attempt)|\(hasImage)"
  }

  private var isUnavailable: Bool {
    attachment.isUnavailable
      || retryState.failure == .unavailable
      || MediaReferenceResolver.isUnavailable(attachment, server: dragContext.server)
  }

  var body: some View {
    let resolved = resolvedImage
    if isUnavailable {
      MediaAttachmentUnavailableView(name: attachment.name)
        .clipShape(.rect(cornerRadius: JustifiedImageRows.cornerRadius, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: JustifiedImageRows.cornerRadius, style: .continuous)
            .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5)
        }
    } else if retryState.isTransientFailure, resolved == nil {
      MediaAttachmentUnavailableView(name: attachment.name, onRetry: { retryState.retry() }, isTransientFailure: true)
        .clipShape(.rect(cornerRadius: JustifiedImageRows.cornerRadius, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: JustifiedImageRows.cornerRadius, style: .continuous)
            .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5)
        }
    } else {
      let dragData = MediaReferenceResolver.resolvedData(for: attachment)
      // SwiftUI starts `.task` outside the dependencies this body is drawn
      // with (a test's or preview's `withDependencies`), so carry them in.
      let dependencies = withEscapedDependencies { $0 }
      Button { onPreview(attachment.id) } label: {
        ZStack {
          Color(.secondarySystemBackground)
          if let image = resolved {
            MediaThumbnail(image: image, ids: [attachment.id], fits: true, cornerRadius: JustifiedImageRows.cornerRadius)
          } else if attachment.mediaHash != nil {
            ProgressView().controlSize(.small)
          }
        }
        .clipShape(.rect(cornerRadius: JustifiedImageRows.cornerRadius, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: JustifiedImageRows.cornerRadius, style: .continuous)
            .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5)
        }
      }
      .buttonStyle(.plain)
      .transcriptDragSource(
        dragData.map { .imageAttachment(id: attachment.id, data: $0, name: attachment.name ?? "tool-image-\(index + 1)") },
        cornerRadius: JustifiedImageRows.cornerRadius
      )
      .accessibilityLabel("Open tool image \(index + 1) of \(total)")
      .task(id: Self.loadKey(
        server: dragContext.server, hash: attachment.mediaHash, attempt: retryState.attempt, hasImage: resolved != nil
      )) {
        await dependencies.yield {
          guard attachment.mediaHash != nil else { return }
          // Shown warm: the mosaic keeps the shape for when the caches are emptied.
          if let image = resolved {
            onLoad(image.size)
            return
          }
          retryState.beginLoad()
          switch await MediaReferenceResolver.loadImage(server: dragContext.server, attachment: attachment) {
          case let .success(image):
            loadedImage = image
            onLoad(image.size)
          case let .failure(reason):
            retryState.failure = reason
          }
        }
      }
    }
  }
}

/// Non-image `media:<hash>` or unavailable file chip in `TranscriptFileChips`.
struct TranscriptMediaFileChip: View {
  let file: OpenCodeTranscriptFile
  let corners: UserSurfaceCorners
  var onOpen: ((AgentFileReference) -> Void)? = nil

  @Environment(\.transcriptDragContext) private var dragContext
  @State private var loadedText: (text: String, summary: PastedTextSummary)?
  @State private var unavailable = false

  private var isUnavailable: Bool {
    file.isUnavailable || unavailable || MediaReferenceResolver.isUnavailable(file: file, server: dragContext.server)
  }

  var body: some View {
    if let loaded = loadedText {
      PastedTextCard(text: loaded.text, summary: loaded.summary, id: "pasted-\(file.id)", corners: corners)
    } else {
      let symbol = isUnavailable ? "exclamationmark.triangle" : file.symbolName
      let label = isUnavailable ? "Media unavailable" : file.typeLabel
      // As in `ToolImageMosaicTile`: the task runs with this body's dependencies.
      let dependencies = withEscapedDependencies { $0 }
      let card = FileAttachmentCard(name: file.name, symbolName: symbol) {
        Text(label)
      }
      .background(Color(.secondarySystemBackground), in: corners.shape(radius: TranscriptMetrics.cardCornerRadius))
      Group {
        if !isUnavailable, let reference = file.movieReference, let onOpen {
          Button { onOpen(reference) } label: {
            card.mediaZoomSource(id: reference.zoomSourceID, cornerRadius: TranscriptMetrics.cardCornerRadius)
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens the file")
        } else {
          card.accessibilityElement(children: .ignore)
        }
      }
      .accessibilityLabel("Attached file \(file.name)")
      .accessibilityValue(label)
      .accessibilityIdentifier(isUnavailable ? "media-unavailable" : "attached-file-\(file.name)")
      .task(id: "\(dragContext.server?.persistenceID ?? "")|\(file.mediaHash ?? "")") {
        await dependencies.yield {
          guard !file.isUnavailable, let hash = file.mediaHash else { return }
          // Only plain text shows its bytes; any other file only asks whether
          // the server still has it, so a PDF's megabytes never download.
          guard PastedText.isText(mime: file.mime) else {
            guard let server = dragContext.server else { return }
            if await MediaReferenceResolver.probe(server: server, hash: hash) == .unavailable { unavailable = true }
            return
          }
          if let data = MediaReferenceResolver.cachedData(hash) {
            await showText(data)
            return
          }
          guard let server = dragContext.server else { return }
          switch await MediaReferenceResolver.loadData(server: server, hash: hash) {
          case let .loaded(data):
            await showText(data)
          case .unavailable:
            unavailable = true
          case .failed:
            break
          }
        }
      }
    }
  }

  private func showText(_ data: Data) async {
    guard let loaded = await MediaReferenceResolver.pastedText(mime: file.mime, data: data), !Task.isCancelled else { return }
    loadedText = loaded
  }
}

