import ComposableArchitecture
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers

nonisolated enum ProjectIconResult: Equatable, Sendable {
  case icon(ProjectIcon)
  /// No usable icon (404, unsupported format, blank): remembered until expiry.
  case missing
  /// Deferred (offline, Low Data Mode); a later drawer open tries again.
  case deferred

  var icon: ProjectIcon? {
    if case let .icon(value) = self { return value }
    return nil
  }
}

/// Memory (`Mutex`) and SHA-256 disk cache for project icons, coalescing
/// in-flight fetches per project icon key and decoding off the main thread.
actor ProjectIconLoader: CoalescedLoaderActor {
  typealias Fetch = @Sendable (_ request: URLRequest, _ server: OpenCodeServer, _ isServerRoute: Bool) async throws -> (Data, URLResponse)
  typealias Output = ProjectIconResult

  fileprivate static let shared: ProjectIconLoader = {
    let loader = ProjectIconLoader(
      fetch: liveFetch,
      directory: URL.cachesDirectory.appending(component: "project-icons", directoryHint: .isDirectory),
      isConstrained: { NetworkPathMonitor.shared.isConstrained }
    )
    Task(priority: .background) { await loader.sweep() }
    return loader
  }()

  static let immutableLifetime: TimeInterval = 365 * 24 * 3600
  static let iconLifetime: TimeInterval = 14 * 24 * 3600
  static let missingLifetime: TimeInterval = 12 * 3600

  nonisolated struct Record: ExpiringCacheEntry, Codable, Equatable {
    var png: Data?
    var backing: ProjectIcon.Backing?
    var etag: String? = nil
    var revalidates: Bool = false
    var expires: Date
  }

  nonisolated struct Entry: ExpiringCacheEntry {
    var icon: ProjectIcon?
    var etag: String? = nil
    var revalidates: Bool = false
    var expires: Date
    var result: ProjectIconResult { icon.map(ProjectIconResult.icon) ?? .missing }
  }

  private let fetch: Fetch
  nonisolated private let cache: CoalescedDiskCache<Entry, Record>
  private let isConstrained: @Sendable () -> Bool
  var inFlight: [String: Task<ProjectIconResult, Never>] = [:]

  init(
    fetch: @escaping Fetch,
    directory: URL?,
    now: @escaping @Sendable () -> Date = Date.init,
    isConstrained: @escaping @Sendable () -> Bool = { false }
  ) {
    self.fetch = fetch
    self.cache = CoalescedDiskCache(directory: directory, memoryLimit: 128, now: now)
    self.isConstrained = isConstrained
  }

  nonisolated func cached(_ request: ProjectIconRequest) -> ProjectIconResult? {
    guard let entry = cache.freshMemory(request.cacheKey), !entry.revalidates else {
      return nil
    }
    return entry.result
  }

  func load(_ request: ProjectIconRequest) async -> ProjectIconResult {
    let key = request.cacheKey
    if let cached = cached(request) { return cached }
    return await coalesce(key) { await self.resolve(request, key: key) }
  }

  private func resolve(_ request: ProjectIconRequest, key: String) async -> ProjectIconResult {
    var priorIcon: ProjectIcon?
    var priorETag: String?
    if let mem = cache.memory.withLock({ $0[key] }) {
      if !mem.revalidates, mem.expires > cache.now() {
        return mem.result
      }
      priorIcon = mem.icon
      priorETag = mem.etag
    } else if let record = cache.readDisk(key), record.expires > cache.now() {
      let decoded = await Self.decodeDiskRecord(record)
      if !record.revalidates {
        let entry = Entry(icon: decoded, etag: record.etag, revalidates: false, expires: record.expires)
        cache.remember(entry, key: key)
        return entry.result
      }
      priorIcon = decoded
      priorETag = record.etag
    }

    return await resolveSource(
      request.source,
      isVersioned: request.isVersioned,
      server: request.server,
      key: key,
      priorIcon: priorIcon,
      priorETag: priorETag
    )
  }

  private func resolveSource(
    _ rawSource: String,
    isVersioned: Bool,
    server: OpenCodeServer,
    key: String,
    priorIcon: ProjectIcon?,
    priorETag: String?
  ) async -> ProjectIconResult {
    let source = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
    if source == ProjectMark.openCodeFaviconURL {
      let icon = await Self.decodeBytes(ProjectMark.openCodeFaviconSVG)
      let entry = Entry(icon: icon, expires: cache.now() + Self.immutableLifetime)
      cache.store(
        entry,
        disk: Record(png: icon?.png, backing: icon?.backing, expires: entry.expires),
        key: key
      )
      return entry.result
    }
    if source.lowercased().hasPrefix("data:image/") {
      let icon = await Self.decodeDataURI(source)
      let lifetime = icon == nil ? Self.missingLifetime : Self.immutableLifetime
      let entry = Entry(icon: icon, expires: cache.now() + lifetime)
      cache.store(
        entry,
        disk: Record(png: icon?.png, backing: icon?.backing, expires: entry.expires),
        key: key
      )
      return entry.result
    }

    guard let built = Self.buildURLRequest(
      for: source,
      server: server,
      ifNoneMatch: isVersioned ? nil : priorETag
    ) else {
      return .missing
    }
    guard !isConstrained() else {
      return priorIcon.map(ProjectIconResult.icon) ?? .deferred
    }

    let response: (Data, URLResponse)
    do {
      response = try await fetch(built.request, server, built.isServerRoute)
    } catch {
      return priorIcon.map(ProjectIconResult.icon) ?? .deferred
    }

    let http = response.1 as? HTTPURLResponse
    let statusCode = http?.statusCode ?? 200
    let responseETag = http?.value(forHTTPHeaderField: "ETag") ?? priorETag
    let cacheControl = http?.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
    let isImmutable = isVersioned || cacheControl.contains("immutable")
    let revalidates = !isImmutable && cacheControl.contains("no-cache")

    if statusCode == 304, let priorIcon {
      let entry = Entry(
        icon: priorIcon,
        etag: responseETag,
        revalidates: revalidates,
        expires: cache.now() + (isImmutable ? Self.immutableLifetime : Self.iconLifetime)
      )
      cache.store(
        entry,
        disk: Record(
          png: priorIcon.png,
          backing: priorIcon.backing,
          etag: responseETag,
          revalidates: revalidates,
          expires: entry.expires
        ),
        key: key
      )
      return .icon(priorIcon)
    }

    let icon: ProjectIcon?
    switch statusCode {
    case 200..<300:
      icon = await Self.decodeBytes(response.0)
    case 400, 403, 404, 410, 422:
      icon = nil
    default:
      return priorIcon.map(ProjectIconResult.icon) ?? .deferred
    }

    let lifetime: TimeInterval = if icon == nil {
      Self.missingLifetime
    } else if isImmutable {
      Self.immutableLifetime
    } else {
      Self.iconLifetime
    }
    let entry = Entry(
      icon: icon,
      etag: icon == nil ? nil : responseETag,
      revalidates: icon != nil && revalidates,
      expires: cache.now() + lifetime
    )
    cache.store(
      entry,
      disk: Record(
        png: icon?.png,
        backing: icon?.backing,
        etag: entry.etag,
        revalidates: entry.revalidates,
        expires: entry.expires
      ),
      key: key
    )
    return entry.result
  }

  func sweep() {
    cache.sweep(maxBytes: 8 * 1024 * 1024)
  }

  @concurrent
  private static func decodeDiskRecord(_ record: Record) async -> ProjectIcon? {
    guard let png = record.png else { return nil }
    return ProjectIcon(data: png, precomputedBacking: record.backing ?? .fullBleed)
  }

  @concurrent
  private static func decodeDataURI(_ dataURL: String) async -> ProjectIcon? {
    ProjectIcon(dataURL: dataURL)
  }

  @concurrent
  private static func decodeBytes(_ data: Data) async -> ProjectIcon? {
    ProjectIcon(data: data)
  }

  static func buildURLRequest(
    for source: String,
    server: OpenCodeServer,
    ifNoneMatch: String? = nil
  ) -> (request: URLRequest, isServerRoute: Bool)? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let resolvedURL: URL
    let isServerRoute: Bool
    if trimmed.hasPrefix("/") {
      guard !trimmed.hasPrefix("//"),
            let components = URLComponents(string: trimmed),
            components.scheme == nil,
            components.host == nil,
            !components.path.isEmpty,
            let endpoint = server.endpoint(path: components.path, query: components.queryItems ?? [])
      else { return nil }
      resolvedURL = endpoint
      isServerRoute = true
    } else if let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false
    {
      resolvedURL = url
      isServerRoute = server.matchesOrigin(of: url)
    } else {
      return nil
    }

    var request = URLRequest(url: resolvedURL)
    request.timeoutInterval = 10
    request.httpShouldHandleCookies = false
    request.allowsConstrainedNetworkAccess = false
    request.setValue("image/svg+xml,image/*;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")
    if let ifNoneMatch, !ifNoneMatch.isEmpty {
      request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
    }
    if isServerRoute {
      server.authorize(&request)
    }
    return (request, isServerRoute)
  }

  @Sendable
  private static func liveFetch(
    request: URLRequest,
    server: OpenCodeServer,
    isServerRoute: Bool
  ) async throws -> (Data, URLResponse) {
    guard let requestURL = request.url else {
      throw URLError(.badURL)
    }
#if DEBUG || PERF
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil, !isServerRoute {
      throw URLError(.notConnectedToInternet)
    }
#endif
    let contact = server.persistenceID
    return try await NetworkRetry.run(
      idempotency: .idempotent,
      label: "GET project icon",
      reachable: isServerRoute ? { @Sendable in await ServerContact.shared.next(from: contact) } : nil
    ) { _ throws(OpenCodeClientError) in
      do {
        // Both server and external icon fetches use LinkPreviewTransport.fetch,
        // which refuses HTTP redirects (so auth headers never follow a redirect)
        // and enforces a 2 MB streaming byte cap.
        let (data, response) = try await LinkPreviewTransport.fetch(request)
        if let http = response as? HTTPURLResponse {
          if isServerRoute {
            ServerContact.shared.heard(from: contact, at: requestURL)
          }
          if http.statusCode == 408 || http.statusCode == 429 || (500...599).contains(http.statusCode) {
            throw OpenCodeClientError(
              message: "Couldn’t load project icon",
              statusCode: http.statusCode,
              retryAfter: OpenCodeClientError.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            )
          }
        }
        return (data, response)
      } catch let error as OpenCodeClientError {
        throw error
      } catch {
        if TransportFailure.isConstrainedNetworkRefusal(error) {
          throw OpenCodeClientError(message: "Project icon deferred on Low Data Mode")
        }
        let failure = isServerRoute
          ? TransportFailure(error, requestURL: requestURL, contact: .shared)
          : TransportFailure(error)
        throw failure.map(OpenCodeClientError.unreachable)
          ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
      }
    }
  }
}

/// Dependency client for loading and caching project icons.
nonisolated struct ProjectIconClient: Sendable {
  var cached: @Sendable (ProjectIconRequest) -> ProjectIconResult? = { _ in nil }
  var load: @Sendable (ProjectIconRequest) async -> ProjectIconResult = { _ in .missing }
}

nonisolated extension ProjectIconClient: DependencyKey {
  static var liveValue: Self {
    Self(loader: .shared)
  }

  static let testValue = Self()

  init(loader: ProjectIconLoader) {
    self.init(
      cached: { loader.cached($0) },
      load: { await loader.load($0) }
    )
  }
}

extension DependencyValues {
  nonisolated var projectIconClient: ProjectIconClient {
    get { self[ProjectIconClient.self] }
    set { self[ProjectIconClient.self] = newValue }
  }
}
