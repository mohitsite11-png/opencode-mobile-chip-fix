import Dependencies
import Foundation
import UIKit

/// Direct image links are an opt-in exception to page-metadata fetching.
/// The exact URL is used (query intact); it never goes to an icon service.
nonisolated enum ImageLinkPolicy {
  private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

  /// One plan for the entire message, before rendering its individual blocks.
  static func plan(_ blocks: [OpenCodeMarkdownBlock], growing: Bool) -> [Int: [URL]] {
    var seen = Set<URL>()
    var result: [Int: [URL]] = [:]
    for block in blocks {
      for url in links(in: block.kind, growing: growing && block.id == blocks.last?.id) {
        guard seen.count < 3 else { return result }
        if seen.insert(url).inserted { result[block.id, default: []].append(url) }
      }
    }
    return result
  }

  static func allows(_ url: URL) -> Bool {
    ["png", "jpg", "jpeg", "gif", "webp"].contains(url.pathExtension.lowercased())
      && LinkPreviewPolicy.isPublicWebURL(url, allowsTailnetImages: true)
  }

  /// A growing block's last link may still gain a query or path suffix.
  /// Keep it as text until another character, or settlement, proves it whole.
  static func links(in kind: OpenCodeMarkdownBlock.Kind, growing: Bool) -> [URL] {
    let text: AttributedString
    switch kind {
    case let .paragraph(value), let .numberedItem(_, value), let .listItem(_, _, value),
         let .blockquote(value), let .heading(_, value): text = value
    default: return []
    }
    var seen = Set<URL>()
    var result: [URL] = []
    func add(_ link: URL, endsText: Bool) {
      guard result.count < 3, allows(link), !(growing && endsText), seen.insert(link).inserted else { return }
      result.append(link)
    }
    for run in text.runs {
      if let link = run.link {
        add(link, endsText: run.range.upperBound == text.endIndex)
      } else if run.inlinePresentationIntent?.contains(.code) != true {
        let plain = String(text[run.range].characters)
        guard plain.contains("://") else { continue }
        for match in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
          if let url = match.url, let range = Range(match.range, in: plain), plain[range].contains("://") {
            add(url, endsText: run.range.upperBound == text.endIndex && NSMaxRange(match.range) == plain.utf16.count)
          }
        }
      }
    }
    return result
  }
}

nonisolated struct ImageLinkPreviewClient: Sendable {
  var cached: @Sendable (URL) -> UIImage? = { _ in nil }
  var load: @Sendable (URL, @escaping @Sendable (CGSize) -> Void) async -> UIImage? = { _, _ in nil }
}

nonisolated extension ImageLinkPreviewClient: DependencyKey {
  static var liveValue: Self {
    @Dependency(\.transcriptImageCache) var cache
#if DEBUG
    if let base = ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"], let server = URL(string: base) {
      // All lab image traffic stays on the fixture, never on a public host.
      let loader = ImageLinkLoader(cache: cache, fetch: { request, onSize in
        guard request.url?.host == "images.example.com", let name = request.url?.lastPathComponent else { throw URLError(.unsupportedURL) }
        var local = request
        local.url = server.appending(path: "lab/image-link/\(name)")
        return try await AgentImageDownload.load(local, validators: nil, maxBytes: 25 * 1024 * 1024,
                                                 requiresImageContentType: true, session: LinkPreviewTransport.live, onSize: onSize)
      })
      return Self(cached: { cache.image(forKey: ImageLinkLoader.key($0)) }, load: { await loader.load($0, onSize: $1) })
    }
#endif
    let loader = ImageLinkLoader.shared
    return Self(cached: { cache.image(forKey: ImageLinkLoader.key($0)) }, load: { await loader.load($0, onSize: $1) })
  }
  static let testValue = Self()
}

extension DependencyValues {
  nonisolated var imageLinkPreviewClient: ImageLinkPreviewClient {
    get { self[ImageLinkPreviewClient.self] }
    set { self[ImageLinkPreviewClient.self] = newValue }
  }
}

/// Reuses the metadata pipeline's request coalescing and the Markdown pixel
/// cache. One download at a time across hosts, at most three links per message.
actor ImageLinkLoader {
  typealias Fetch = @Sendable (URLRequest, @escaping @Sendable (CGSize) -> Void) async throws -> AgentImageResponse
  /// Enough for the inline display at 3× without decoding a full-size original.
  nonisolated static let maxPixelSize = 1200
  fileprivate static let shared: ImageLinkLoader = {
    @Dependency(\.transcriptImageCache) var cache
    return ImageLinkLoader(cache: cache, deferred: { NetworkPathMonitor.shared.shouldDeferLargePrefetch })
  }()
  private let queue = CoalescedReadQueue<UIImage?, CGSize>()
  private var failures: [URL: Date] = [:]
  private let cache: DecodedImageCache
  private let fetch: Fetch
  private let deferred: @Sendable () -> Bool

  init(cache: DecodedImageCache, deferred: @escaping @Sendable () -> Bool = { false },
       fetch: @escaping Fetch = { request, onSize in
         try await AgentImageDownload.load(request, validators: nil, maxBytes: 25 * 1024 * 1024,
                                            requiresImageContentType: true, session: LinkPreviewTransport.live, onSize: onSize)
       }) {
    self.cache = cache
    self.fetch = fetch
    self.deferred = deferred
  }

  nonisolated static func key(_ url: URL) -> String { "image-link:" + url.absoluteString }

  func load(_ url: URL, onSize: @escaping @Sendable (CGSize) -> Void = { _ in }) async -> UIImage? {
    guard ImageLinkPolicy.allows(url) else { return nil }
    let key = Self.key(url)
    if let image = cache.image(forKey: key) { return image }
    guard !deferred(), !Task.isCancelled, failures[url].map({ Date().timeIntervalSince($0) < 30 }) != true else { return nil }
    return try? await queue.load(key, report: onSize) { report in
      try await self.resolve(url, onSize: report)
    }
  }

  private func resolve(_ url: URL, onSize: @escaping @Sendable (CGSize) -> Void) async throws -> UIImage? {
    try Task.checkCancellation()
    let key = Self.key(url)
    if let image = cache.image(forKey: key) { return image }
    guard !deferred() else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.allowsConstrainedNetworkAccess = false
    request.httpShouldHandleCookies = false
    request.setValue("image/*", forHTTPHeaderField: "Accept")
    do {
      let response = try await NetworkRetry.$policy.withValue(.once) { try await fetch(request, onSize) }
      try Task.checkCancellation()
      guard case let .file(data, _) = response,
            let image = await AgentImagePreviews.decode(data, maxPixelSize: Self.maxPixelSize)
      else { throw AgentImageDownload.Failure.notImage }
      try Task.checkCancellation()
      cache.insert(image, forKey: key)
      return image
    } catch AgentImageDownload.Failure.constrained {
      return nil
    } catch {
      // Off-screen cancellation and network deferrals never poison the next sighting.
      try Task.checkCancellation()
      if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
      AppLog.network.debug("Image link preview unavailable")
      failures[url] = Date()
      if failures.count > 64, let oldest = failures.min(by: { $0.value < $1.value })?.key { failures[oldest] = nil }
      return nil
    }
  }
}
