import ComposableArchitecture
import CryptoKit
import Foundation
import Synchronization
import UIKit

/// First-party metadata for recognised links, and domain-only site icons.
nonisolated struct LinkPreviewClient: Sendable {
  /// A fresh result already in memory, without waiting, so a reopened
  /// session draws its cards at once.
  var cached: @Sendable (LinkPreviewTarget) -> LinkPreviewResult? = { _ in nil }
  /// Last known rich metadata, even after its fresh TTL has expired, so an
  /// expired card keeps its rich view while revalidating. Memory only: a cold
  /// miss is nil rather than a disk read.
  var stale: @Sendable (LinkPreviewTarget) -> LinkPreviewMetadata? = { _ in nil }
  var load: @Sendable (LinkPreviewTarget) async -> LinkPreviewResult = { _ in .unavailable }
  /// The same for a registrable domain's icon.
  var cachedIcon: @Sendable (String) -> SiteIconResult? = { _ in nil }
  var loadIcon: @Sendable (String) async -> SiteIconResult = { _ in .missing }
}

nonisolated extension LinkPreviewClient: DependencyKey {
  static var liveValue: Self {
#if DEBUG
    if LinkPreviewLab.isEnabled { return LinkPreviewLab.client }
#endif
#if DEBUG || PERF
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil {
      // Other lab runs never ask the icon service.
      return Self(loader: .shared, icons: SiteIconLoader(fetch: { _ in throw URLError(.notConnectedToInternet) }, directory: nil))
    }
#endif
    return Self(loader: .shared, icons: .shared)
  }

  static let testValue = Self()

  init(loader: LinkPreviewLoader, icons: SiteIconLoader) {
    self.init(
      cached: { loader.cached($0) },
      stale: { loader.stale($0) },
      load: { await loader.load($0) },
      cachedIcon: { icons.cached($0) },
      loadIcon: { await icons.load($0) }
    )
  }
}

extension DependencyValues {
  nonisolated var linkPreviewClient: LinkPreviewClient {
    get { self[LinkPreviewClient.self] }
    set { self[LinkPreviewClient.self] = newValue }
  }
}

nonisolated protocol ExpiringCacheEntry: Sendable {
  var expires: Date { get }
  var retentionDate: Date { get }
}

nonisolated extension ExpiringCacheEntry {
  var retentionDate: Date { expires }
}

/// Memory (`Mutex`) and SHA-256 JSON disk cache shared by `LinkPreviewLoader`
/// and `SiteIconLoader`. Memory keeps at most `memoryLimit` entries, the
/// soonest to expire going first, and a memory warning empties it; every
/// entry stays on disk. Each file carries its record's retention date in an
/// extended attribute, so the sweep never reads a record to find it.
nonisolated final class CoalescedDiskCache<
  MemoryEntry: ExpiringCacheEntry,
  DiskRecord: ExpiringCacheEntry & Codable
>: Sendable {
  let directory: URL?
  let now: @Sendable () -> Date
  let memoryLimit: Int
  let memory = Mutex<[String: MemoryEntry]>([:])
  private let memoryWarning = MemoryWarningObserver()

  init(
    directory: URL?,
    memoryLimit: Int,
    now: @escaping @Sendable () -> Date = Date.init,
    notificationCenter: NotificationCenter = .default
  ) {
    self.directory = directory
    self.memoryLimit = memoryLimit
    self.now = now
    memoryWarning.start(center: notificationCenter) { [weak self] in
      self?.memory.withLock { $0 = [:] }
    }
  }

  func freshMemory(_ key: String) -> MemoryEntry? {
    let current = now()
    return memory.withLock { $0[key] }.flatMap { $0.expires > current ? $0 : nil }
  }

  /// Keeps `entry` in memory, within `memoryLimit`.
  func remember(_ entry: MemoryEntry, key: String) {
    memory.withLock { values in
      values[key] = entry
      guard values.count > memoryLimit else { return }
      for evicted in values.sorted(by: { $0.value.expires < $1.value.expires }).prefix(values.count - memoryLimit).map(\.key) {
        values.removeValue(forKey: evicted)
      }
    }
  }

  func store(_ entry: MemoryEntry, disk record: DiskRecord, key: String) {
    remember(entry, key: key)
    writeDisk(record, key: key)
  }

  func file(_ key: String) -> URL? {
    let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory?.appending(component: "\(digest).json")
  }

  func readDisk(_ key: String) -> DiskRecord? {
    guard let file = file(key) else { return nil }
    return Self.decode(file)
  }

  func writeDisk(_ record: DiskRecord, key: String) {
    guard let directory, let file = file(key), let data = try? JSONEncoder().encode(record) else { return }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
    Self.setRetention(record.retentionDate, of: file)
  }

  /// Deletes expired and unreadable records, then the oldest past `maxBytes`.
  /// Reads only file metadata: a record from before the retention attribute
  /// is decoded once and tagged.
  func sweep(maxBytes: Int? = nil) {
    guard let directory,
          let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: maxBytes == nil ? nil : [.fileSizeKey, .contentModificationDateKey]
          )
    else { return }
    let current = now()
    for file in files where file.pathExtension == "json" {
      let retention = Self.retention(of: file) ?? Self.decode(file).map { record in
        Self.setRetention(record.retentionDate, of: file)
        return record.retentionDate
      }
      if (retention ?? .distantPast) <= current { try? FileManager.default.removeItem(at: file) }
    }
    guard let maxBytes else { return }
    let records = files.compactMap { file -> (URL, Int, Date)? in
      guard file.pathExtension == "json",
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
      else { return nil }
      return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
    }.sorted { $0.2 > $1.2 }
    var size = 0
    for (file, bytes, _) in records {
      size += bytes
      if size > maxBytes { try? FileManager.default.removeItem(at: file) }
    }
  }

  private static func decode(_ file: URL) -> DiskRecord? {
#if DEBUG
    recordReads?.add(1)
#endif
    guard let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(DiskRecord.self, from: data)
  }

  private static var retentionAttribute: String { "ai.opencode.retention" }

  static func retention(of file: URL) -> Date? {
    var seconds = 0.0
    let read = file.withUnsafeFileSystemRepresentation { path in
      path.map { getxattr($0, retentionAttribute, &seconds, MemoryLayout<Double>.size, 0, 0) } ?? -1
    }
    return read == MemoryLayout<Double>.size ? Date(timeIntervalSinceReferenceDate: seconds) : nil
  }

  private static func setRetention(_ date: Date, of file: URL) {
    var seconds = date.timeIntervalSinceReferenceDate
    _ = file.withUnsafeFileSystemRepresentation { path in
      path.map { setxattr($0, retentionAttribute, &seconds, MemoryLayout<Double>.size, 0, 0) }
    }
  }
}

#if DEBUG
/// Counts records read from disk while a test holds it.
nonisolated enum CoalescedDiskCacheReads {
  @TaskLocal static var tally: NewMessagesMark.Tally?
}

nonisolated private extension CoalescedDiskCache {
  static var recordReads: NewMessagesMark.Tally? { CoalescedDiskCacheReads.tally }
}
#endif

protocol CoalescedLoaderActor: Actor {
  associatedtype Output: Sendable
  var inFlight: [String: Task<Output, Never>] { get set }
}

/// A serial, per-key read queue whose callers own the work. Cancelling one
/// waiter releases it immediately; cancelling the last also stops the transport.
/// Queued reads have no task until admitted, so they never wait on a cancelled
/// predecessor's unstructured task. Progress is replayed to joining waiters.
actor CoalescedReadQueue<Output: Sendable, Progress: Sendable> {
  typealias Report = @Sendable (Progress) -> Void
  typealias Resolve = @Sendable (@escaping Report) async throws -> Output
  private struct Waiter {
    var continuation: CheckedContinuation<Output, any Error>
    var report: Report
  }
  private struct Read {
    var id = UUID()
    var waiters: [UUID: Waiter]
    var resolve: Resolve
    var progress: Progress?
  }
  private var reads: [String: Read] = [:]
  private var queue: [String] = []
  private var active: (key: String, id: UUID, task: Task<Void, Never>)?

  func load(_ key: String, report: @escaping Report, resolve: @escaping Resolve) async throws -> Output {
    let waiter = UUID()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        let consumer = Waiter(continuation: continuation, report: report)
        if var read = reads[key] {
          read.waiters[waiter] = consumer
          reads[key] = read
          if let progress = read.progress { report(progress) }
        } else {
          reads[key] = Read(waiters: [waiter: consumer], resolve: resolve)
          queue.append(key)
        }
        pump()
      }
    } onCancel: {
      Task { await self.cancel(key, waiter: waiter) }
    }
  }

  private func cancel(_ key: String, waiter: UUID) {
    guard let consumer = reads[key]?.waiters.removeValue(forKey: waiter) else { return }
    consumer.continuation.resume(throwing: CancellationError())
    guard reads[key]?.waiters.isEmpty == true else { return }
    if active?.id == reads[key]?.id { active?.task.cancel() }
    reads[key] = nil
    queue.removeAll { $0 == key }
  }

  private func pump() {
    guard active == nil, !queue.isEmpty else { return }
    let key = queue.removeFirst()
    guard let read = reads[key] else { return pump() }
    let task = Task {
      let result: Result<Output, any Error>
      do {
        result = .success(try await read.resolve { value in
          Task { await self.progress(value, key: key, id: read.id) }
        })
      } catch { result = .failure(error) }
      finish(result, key: key, id: read.id)
    }
    active = (key, read.id, task)
  }

  private func progress(_ value: Progress, key: String, id: UUID) {
    guard let read = reads[key], read.id == id else { return }
    reads[key]?.progress = value
    for waiter in read.waiters.values { waiter.report(value) }
  }

  private func finish(_ result: Result<Output, any Error>, key: String, id: UUID) {
    if reads[key]?.id == id, let read = reads.removeValue(forKey: key) {
      for waiter in read.waiters.values { waiter.continuation.resume(with: result) }
    }
    if active?.id == id { active = nil }
    pump()
  }
}

extension CoalescedLoaderActor {
  func coalesce(_ key: String, resolve: @escaping @Sendable () async -> Output) async -> Output {
    if let task = inFlight[key] { return await task.value }
    let task = Task { await resolve() }
    inFlight[key] = task
    let result = await task.value
    inFlight[key] = nil
    return result
  }
}

/// Memory and disk caches keyed by the normalised URL, with one request in
/// flight per link however many rows ask.
actor LinkPreviewLoader: CoalescedLoaderActor {
  typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
  typealias Output = LinkPreviewResult

  fileprivate static let shared: LinkPreviewLoader = {
    let loader = LinkPreviewLoader(
      fetch: { try await LinkPreviewTransport.fetch($0) },
      directory: URL.cachesDirectory.appending(component: "link-previews", directoryHint: .isDirectory),
      isConstrained: { NetworkPathMonitor.shared.isConstrained },
      shouldDeferArtwork: { NetworkPathMonitor.shared.shouldDeferLargePrefetch }
    )
    Task.detached(priority: .background) { loader.sweep() }
    return loader
  }()

  /// A post's text rarely changes; a missing post may come back.
  static let loadedLifetime: TimeInterval = 7 * 24 * 3600
  static let unavailableLifetime: TimeInterval = 24 * 3600

  /// How long an answer stays fresh: a post's text a week, a page's metadata (a repository's stars,
  /// a video's title) five minutes. The store reads this for its own retry window.
  nonisolated static func freshLifetime(source: RichLinkSource?) -> TimeInterval {
    source == nil ? loadedLifetime : 5 * 60
  }

  nonisolated struct Record: ExpiringCacheEntry, Codable, Equatable {
    var metadata: LinkPreviewMetadata?
    var expires: Date
    var staleUntil: Date? = nil

    var result: LinkPreviewResult { metadata.map(LinkPreviewResult.loaded) ?? .unavailable }
    var retentionDate: Date { staleUntil ?? expires }
  }

  private let fetch: Fetch
  nonisolated private let cache: CoalescedDiskCache<Record, Record>
  private let isConstrained: @Sendable () -> Bool
  private let shouldDeferArtwork: @Sendable () -> Bool
  var inFlight: [String: Task<LinkPreviewResult, Never>] = [:]
  /// The shared loader sweeps when it's made.
  private var lastSweep: Date

  init(
    fetch: @escaping Fetch,
    directory: URL?,
    now: @escaping @Sendable () -> Date = Date.init,
    isConstrained: @escaping @Sendable () -> Bool = { false },
    shouldDeferArtwork: @escaping @Sendable () -> Bool = { false },
    notificationCenter: NotificationCenter = .default
  ) {
    self.fetch = fetch
    self.cache = CoalescedDiskCache(directory: directory, memoryLimit: 64, now: now, notificationCenter: notificationCenter)
    self.isConstrained = isConstrained
    self.shouldDeferArtwork = shouldDeferArtwork
    self.lastSweep = now()
  }

#if DEBUG
  nonisolated var memoryCount: Int { cache.memory.withLock { $0.count } }
#endif

  nonisolated func cached(_ target: LinkPreviewTarget) -> LinkPreviewResult? {
    cache.freshMemory(target.key)?.result
  }

  /// The last known rich metadata, from memory only: a card asks this while it
  /// draws, so it must never read the disk. A cold miss is nil, and the record
  /// on disk reaches memory inside `load(_:)` on the actor.
  nonisolated func stale(_ target: LinkPreviewTarget) -> LinkPreviewMetadata? {
    guard let record = cache.memory.withLock({ $0[target.key] }), record.retentionDate > cache.now() else {
      return nil
    }
    return record.metadata
  }

  func load(_ target: LinkPreviewTarget) async -> LinkPreviewResult {
    guard target.loadsMetadata else { return .unavailable }
    if let cached = cached(target) { return cached }
    return await coalesce(target.key) { await self.resolve(target) }
  }

  private func resolve(_ target: LinkPreviewTarget) async -> LinkPreviewResult {
    let key = target.key
    let currentTime = cache.now()
    let existing = cache.memory.withLock { $0[key] } ?? cache.readDisk(key)
    if let existing, existing.expires > currentTime {
      cache.remember(existing, key: key)
      return existing.result
    }
    if isConstrained() {
      if let existing, existing.metadata != nil, existing.retentionDate > currentTime {
        cache.remember(existing, key: key)
      }
      return .deferred
    }
    let response: (Data, URLResponse)
    let source = RichLinkSource(target.url)
    let request: URLRequest
    if case let .xPost(handle, id) = target { request = XOEmbed.request(handle: handle, id: id) }
    else if let source { request = source.request }
    else { return .unavailable }
    do {
      response = try await fetch(request)
    } catch {
      // Offline, Low Data Mode, a timeout: keep any stale record in memory/disk
      // and report `.deferred` so callers retry after the short backoff.
      if let existing, existing.metadata != nil, existing.retentionDate > currentTime {
        cache.remember(existing, key: key)
      }
      return .deferred
    }
    let status = (response.1 as? HTTPURLResponse)?.statusCode ?? 0
    let record: Record
    switch status {
    case 200:
      var metadata: LinkPreviewMetadata?
      if case let .xPost(handle, _) = target { metadata = XOEmbed.metadata(from: response.0, handle: handle) }
      else { metadata = source?.metadata(from: response.0) }
      if metadata != nil {
        // Only constructed first-party URLs, never URLs from response fields.
        // A refresh whose picture didn't come keeps the last one.
        metadata?.image = await artwork(source?.imageURL, pixels: 960) ?? existing?.metadata?.image
      }
      let fetchedAt = cache.now()
      let lifetime = Self.freshLifetime(source: source)
      record = Record(
        metadata: metadata,
        expires: fetchedAt + (metadata == nil ? Self.unavailableLifetime : lifetime),
        staleUntil: metadata == nil ? nil : fetchedAt + Self.loadedLifetime
      )
    case 404, 410:
      record = Record(metadata: nil, expires: cache.now() + Self.unavailableLifetime)
    case 403 where source == nil:
      record = Record(metadata: nil, expires: cache.now() + Self.unavailableLifetime)
    default:
      if let existing, existing.metadata != nil, existing.retentionDate > cache.now() {
        cache.remember(existing, key: key)
      }
      return .deferred
    }
    cache.store(record, disk: record, key: key)
    // At most every ten minutes, off the actor: a link coming into view
    // never waits behind housekeeping.
    if cache.now().timeIntervalSince(lastSweep) > 600 {
      lastSweep = cache.now()
      Task.detached(priority: .background) { self.sweep() }
    }
    return record.result
  }

  private func artwork(_ url: URL?, pixels: Int) async -> Data? {
    guard let url, !isConstrained(), !shouldDeferArtwork() else { return nil }
    var request = RichLinkSource.request(url)
    request.setValue("image/*", forHTTPHeaderField: "Accept")
    guard let (data, response) = try? await fetch(request),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return LinkPreviewArtwork.thumbnail(data, pixels: pixels)
  }

  /// Deletes expired and unreadable records, so the disk holds at most a
  /// week of posts: when the shared loader is made, then at most every ten
  /// minutes as links load. Reads file metadata only.
  nonisolated func sweep() {
    // Images live in the same records. Keep the newest 50 MB, even when
    // someone has visited more links than their expiration window.
    cache.sweep(maxBytes: 50 << 20)
  }
}

/// Offline link preview fixtures shared by the session lab (`-lab-link-previews`)
/// and the in-app tuning playgrounds. Fictional authors and example domains only.
nonisolated enum LinkPreviewFixtures {
  static func load(for target: LinkPreviewTarget) -> LinkPreviewResult {
    if let source = RichLinkSource(target.url) {
      switch source {
      case let .github(link):
        return github[link.reference ?? ""].map(LinkPreviewResult.loaded) ?? .unavailable
      case .youtube:
        return .loaded(LinkPreviewMetadata(kind: .video, title: "Resilient uploads on bad networks", text: "Example Talks", site: "YouTube", image: videoPoster))
      }
    }
    guard case let .xPost(handle, _) = target else { return .unavailable }
    return posts[handle].map(LinkPreviewResult.loaded) ?? .unavailable
  }

  static func iconData(for hostOrFile: String) -> Data? {
    let key = hostOrFile.hasSuffix(".ico") ? hostOrFile : "\(hostOrFile).ico"
    switch key {
    case "example.com.ico": return iconPNG(side: 64, letter: "E")
    case "example.org.ico": return iconPNG(side: 16, letter: "D")
    case "github.com.ico": return iconPNG(side: 64, letter: "G", color: UIColor(white: 0.14, alpha: 1))
    case "youtube.com.ico": return iconPNG(side: 64, letter: "Y", color: UIColor(red: 1, green: 0, blue: 0.2, alpha: 1))
    // Link Icons' lab reply (OC-348): a dark mark like the real one.
    case "vercel.com.ico": return iconPNG(side: 64, letter: "▲", color: UIColor(white: 0.06, alpha: 1))
    // Linear issue links (OC-443): a round white mark with diagonal stripes on a dark square.
    case "linear.app.ico": return linearIconPNG(side: 48)
    default: return nil
    }
  }

  private static let immediateIcons = SiteIconLoader(
    fetch: { request in
      let url = request.url!
      let icon = url.host() == SiteIconService.host ? iconData(for: url.lastPathComponent) : nil
      let response = HTTPURLResponse(url: url, statusCode: icon == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
      return (icon ?? Data(), response)
    },
    directory: nil
  )

  /// Immediate, offline client for tuning playgrounds: returns rich cards and
  /// domain icons with no network requests or artificial delay.
  static let immediateClient = LinkPreviewClient(
    cached: { load(for: $0) },
    stale: {
      if case let .loaded(metadata) = load(for: $0) { return metadata }
      return nil
    },
    load: { load(for: $0) },
    cachedIcon: { immediateIcons.cached($0) },
    loadIcon: { await immediateIcons.load($0) }
  )

  static let videoPoster: Data = {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: 960, height: 540), format: format).jpegData(withCompressionQuality: 0.8) { context in
      UIColor(red: 0.08, green: 0.17, blue: 0.23, alpha: 1).setFill()
      context.fill(context.format.bounds)
      for index in 0..<7 {
        UIColor(red: 0.35, green: 0.8, blue: 0.75, alpha: 0.2 + Double(index) * 0.1).setStroke()
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 80 + index * 100, y: 420))
        path.addLine(to: CGPoint(x: 80 + index * 100, y: 330 - index * 35))
        path.lineWidth = 38
        path.lineCapStyle = .round
        path.stroke()
      }
      NSAttributedString(string: "Resilient uploads", attributes: [.font: UIFont.systemFont(ofSize: 48, weight: .semibold), .foregroundColor: UIColor.white]).draw(at: CGPoint(x: 60, y: 48))
    }
  }()

  /// A rounded square, orange unless told otherwise, with a white letter.
  static func iconPNG(side: CGFloat, letter: String, color: UIColor = UIColor(red: 1, green: 0.42, blue: 0.1, alpha: 1)) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
      color.setFill()
      UIBezierPath(roundedRect: context.format.bounds, cornerRadius: side * 0.22).fill()
      let text = NSAttributedString(string: letter, attributes: [
        .font: UIFont.systemFont(ofSize: side * 0.6, weight: .bold), .foregroundColor: UIColor.white,
      ])
      let size = text.size()
      text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
    }
  }

  /// Linear's favicon shape: a dark square with a centered white circle and
  /// three diagonal stripes across its lower-left half.
  static func linearIconPNG(side: CGFloat) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let dark = UIColor(white: 0.06, alpha: 1)
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
      dark.setFill()
      UIBezierPath(roundedRect: context.format.bounds, cornerRadius: side * 0.18).fill()
      let inset = side * 0.135
      let circle = UIBezierPath(ovalIn: CGRect(x: inset, y: inset, width: side - 2 * inset, height: side - 2 * inset))
      context.cgContext.saveGState()
      circle.addClip()
      UIColor.white.setFill()
      circle.fill()
      dark.setStroke()
      for offset in [-0.26, -0.13, 0.0] {
        let stripe = UIBezierPath()
        let d = side * offset
        stripe.move(to: CGPoint(x: d, y: side * 0.28 - d))
        stripe.addLine(to: CGPoint(x: side * 0.72 + d, y: side - d))
        stripe.lineWidth = side * 0.068
        stripe.stroke()
      }
      context.cgContext.restoreGState()
    }
  }

  /// GitHub answers by reference; the repository's is "".
  static let github: [String: LinkPreviewMetadata] = [
    "": LinkPreviewMetadata(
      kind: .github, title: "acme/widget", text: "A small, resumable upload client for Swift.", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .repository, author: "acme", stars: 4200, language: "Swift")
    ),
    "1234": LinkPreviewMetadata(
      kind: .github, title: "Upload retries forever on flaky networks", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .issue, reference: "1234", state: .open, author: "mlee", labels: ["bug", "networking"], comments: 12)
    ),
    "1240": LinkPreviewMetadata(
      kind: .github, title: "Move the upload queue to a background session", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .pullRequest, reference: "1240", state: .open, author: "kai", additions: 412, deletions: 198)
    ),
    "1251": LinkPreviewMetadata(
      kind: .github, title: "Add jittered backoff to upload retries", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .pullRequest, reference: "1251", state: .merged, author: "alex", labels: ["networking"], additions: 84, deletions: 12)
    ),
    "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678": LinkPreviewMetadata(
      kind: .github, title: "Retry with full jitter instead of a fixed delay", site: "GitHub",
      github: GitHubPreview(repository: "acme/widget", kind: .commit, reference: "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678", author: "janedoe", additions: 41, deletions: 9)
    ),
  ]

  static let posts: [String: LinkPreviewMetadata] = [
    "example_dev": LinkPreviewMetadata(
      kind: .post, title: "Example Dev", handle: "example_dev",
      text: "Spent the week tuning rubber-band scrolling. The trick: let the spring keep its velocity when the target moves, and never snap. Demo below."
    ),
    "pixel_fixture": LinkPreviewMetadata(
      kind: .post, title: "Pixel Fixture", handle: "pixel_fixture",
      text: "Hot take: overscroll should feel like pulling a sheet of paper, not a rubber band. Less stretch, more friction."
    ),
    "labnotes_demo": LinkPreviewMetadata(
      kind: .post, title: "Lab Notes", handle: "labnotes_demo",
      text: "We measured 40 apps. The ones that feel fastest settle within 350 ms of the finger lifting, whatever their curve."
    ),
  ]
}

#if DEBUG
/// `-lab-link-previews`: the session lab's fictional X posts, answered after
/// a short delay so the placeholder shows, without touching the network.
/// Site icons go through the real loader, from a stand-in for the icon
/// service: `example.com` has an icon, `example.org` only a 16 px one (so
/// its card keeps the globe). `-lab-link-preview-icons NO` serves none.
nonisolated enum LinkPreviewLab {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-link-previews")
  static let delay = Duration.milliseconds(UserDefaults.standard.integer(forKey: "lab-link-preview-delay").nonZero ?? 700)
  static let servesIcons = UserDefaults.standard.object(forKey: "lab-link-preview-icons") == nil
    || UserDefaults.standard.bool(forKey: "lab-link-preview-icons")

  private static let icons = SiteIconLoader(
    fetch: { request in
      await LinkPreviewLabGate.shared.wait()
      try await Task.sleep(for: delay)
      let url = request.url!
      let icon = servesIcons && url.host() == SiteIconService.host ? LinkPreviewFixtures.iconData(for: url.lastPathComponent) : nil
      let response = HTTPURLResponse(url: url, statusCode: icon == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
      return (icon ?? Data(), response)
    },
    directory: nil
  )

  static let client = LinkPreviewClient(
    cached: { _ in nil },
    load: { target in
      await LinkPreviewLabGate.shared.wait()
      try? await Task.sleep(for: delay)
      return LinkPreviewFixtures.load(for: target)
    },
    cachedIcon: { icons.cached($0) },
    loadIcon: { await icons.load($0) }
  )
}

/// A lab-only barrier so both comparison builds receive metadata at the marked
/// frame, independently of launch, navigation, and simulator scheduling time.
@MainActor
private final class LinkPreviewLabGate {
  fileprivate static let shared = LinkPreviewLabGate()
  private var released = !UserDefaults.standard.bool(forKey: "lab-link-preview-held")
  private var waiters: [CheckedContinuation<Void, Never>] = []

  private init() {
    LabDarwinNotifications.observe(["ai.opencode.lab-link-previews.release"]) { _ in LinkPreviewLabGate.shared.release() }
  }

  func wait() async {
    guard !released else { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    released = true
    let waiting = waiters
    waiters = []
    waiting.forEach { $0.resume() }
  }
}

private extension Int {
  nonisolated var nonZero: Int? { self == 0 ? nil : self }
}
#endif
