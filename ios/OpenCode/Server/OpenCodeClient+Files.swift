import ComposableArchitecture
import Foundation
import UIKit

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestMarkdownImage(
    _ server: OpenCodeServer,
    directory: String?,
    source: String,
    fallback: AgentFileReference.Target?
  ) async -> UIImage? {
    @Dependency(\.transcriptImageCache) var cache
    return await requestMarkdownImage(server, directory: directory, source: source, fallback: fallback, cache: cache)
  }

  @concurrent
  static func requestMarkdownImage(
    _ server: OpenCodeServer,
    directory: String?,
    source: String,
    fallback: AgentFileReference.Target?,
    cache: DecodedImageCache
  ) async -> UIImage? {
    let cacheKey = "markdown:\(server.persistenceID)|\(directory ?? "")|\(source)"
    if let cached = cache.image(forKey: cacheKey) { return cached }
    @Dependency(\.serverLink) var link
    let server = link.resolve(server)
    if source.hasPrefix("data:image/"), let comma = source.firstIndex(of: ",") {
      let encoded = source[source.index(after: comma)...]
      guard source[..<comma].contains(";base64"),
            encoded.utf8.count <= (25 * 1024 * 1024 + 2) / 3 * 4,
            let data = Data(base64Encoded: String(encoded)),
            data.count <= 25 * 1024 * 1024,
            // Decoded here, off the main actor, so drawing never decompresses it.
            let image = UIImage(data: data).map({ $0.preparingForDisplay() ?? $0 })
      else { return nil }
      cache.insert(image, forKey: cacheKey)
      return image
    }
    let outside = fallback.flatMap {
      server.fileReadRequest(location: $0.location, relativePath: $0.relativePath)
    }
    guard let request = server.imageRequest(for: source, in: directory) ?? outside,
          let requestURL = request.url
    else { return nil }
    let isExternalURL = URL(string: source).map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } ?? false
    let isServerRead = !isExternalURL && requestURL.path.hasPrefix("/api/fs/read/") && server.matchesOrigin(of: requestURL)
    let contact = server.persistenceID
    @Dependency(\.openCodeTransport) var transport
    guard let data = try? await NetworkRetry.run(
      idempotency: .idempotent,
      label: isServerRead ? "GET /api/fs/read" : "GET image",
      reachable: isServerRead ? { @Sendable in await ServerContact.shared.next(from: contact) } : nil,
      operation: { _ throws(OpenCodeClientError) in
        let observation = NetworkObservation(
          request: request, diagnosticPath: isServerRead ? "/api/fs/read/<redacted>" : "/external/image",
          sendsCorrelation: isServerRead
        )
        defer { observation.end() }
        do {
          let (data, response) = try await transport.measuredRequest.data(for: observation.request, delegate: observation.delegate)
          observation.received(data, response: response)
          if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw OpenCodeClientError(
              message: "The server returned HTTP \(http.statusCode).",
              statusCode: http.statusCode,
              retryAfter: OpenCodeClientError.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            )
          }
          if isServerRead {
            ServerContact.shared.heard(from: contact, at: requestURL)
          }
          return data
        } catch let error as OpenCodeClientError {
          throw error
        } catch {
          observation.failed(error)
          let transport = isServerRead ? TransportFailure(error, requestURL: requestURL, contact: .shared) : TransportFailure(error)
          throw transport.map(OpenCodeClientError.unreachable)
            ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        }
      }
    ),
      data.count <= 25 * 1024 * 1024,
      let image = UIImage(data: data).map({ $0.preparingForDisplay() ?? $0 })
    else { return nil }
    cache.insert(image, forKey: cacheKey)
    return image
  }

  // MARK: File uploads

  private struct WrittenFilePayload: Decodable, Sendable { var path: String }

  /// One directory per upload keeps the original name without collisions,
  /// matching desktop's `${tmp}/uploads/${uuid}/${name}`.
  nonisolated static func uploadPath(tmp: String, id: UUID = UUID(), name: String) -> String {
    let base = tmp.hasSuffix("/") ? String(tmp.dropLast()) : tmp
    return "\(base)/uploads/\(id.uuidString.lowercased())/\(AttachmentFileType.sanitizedName(name))"
  }

  static func uploadFile(
    _ server: OpenCodeServer,
    directory: String?,
    file: URL,
    name: String
  ) -> AsyncThrowingStream<OpenCodeUploadEvent, any Error> {
    AsyncThrowingStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
      let task = Task {
        do {
          let path = try await performUpload(server, directory: directory, file: file, name: name) { sent in
            continuation.yield(.progress(sent: sent))
          }
          continuation.yield(.finished(path: path))
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  @concurrent
  private static func performUpload(
    _ server: OpenCodeServer,
    directory: String?,
    file: URL,
    name: String,
    progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> String {
    let info: InfoPayload
    do throws(OpenCodeClientError) {
      info = try await request(path: "/api/info", retry: NetworkRetry.currentPolicy(default: .send), server: server)
    } catch {
      if error.statusCode == 404 { throw OpenCodeClientError.uploadsUnsupported }
      throw error
    }
    // `paths.tmp` arrived just before the write route; without it, uploads have nowhere to go.
    guard let tmp = info.paths?.tmp, !tmp.isEmpty else { throw OpenCodeClientError.uploadsUnsupported }
    let query = locationQuery(directory) + [URLQueryItem(name: "path", value: uploadPath(tmp: tmp, name: name))]
    guard server.endpoint(path: "/api/experimental/fs/write", query: query) != nil else {
      throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
    }
    // The same path on every attempt: a retry overwrites, never duplicates.
    // Like any request, it goes again as soon as the server answers anything,
    // at whichever address answers then.
    // Something the person is sending: it rides out a long drop like a send.
    let contact = server.persistenceID
    @Dependency(\.serverLink) var link
    do {
      return try await NetworkRetry.run(
        NetworkRetry.currentPolicy(default: .send),
        idempotency: .idempotent,
        label: "POST /api/experimental/fs/write",
        reachable: { await ServerContact.shared.next(from: contact) }
      ) { _ throws(OpenCodeClientError) in
        let target = await link.route(server)
        guard let url = target.endpoint(path: "/api/experimental/fs/write", query: query) else {
          throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
        }
        let sentAt = ContinuousClock.now
        do throws(OpenCodeClientError) {
          return try await writeUpload(to: url, file: file, server: target, progress: progress)
        } catch {
          if let transport = error.transport {
            if transport == .notSent { link.invalidate(server, target.url) } else { link.requestFailed(server, target.url, sentAt) }
          }
          throw error
        }
      }
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw error
    }
  }

  @concurrent
  private static func writeUpload(
    to url: URL,
    file: URL,
    server: OpenCodeServer,
    progress: @escaping @Sendable (Int64) -> Void
  ) async throws(OpenCodeClientError) -> String {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    // An idle interval: a stalled body trips it, a slow but moving one doesn't.
    request.timeoutInterval = 120
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    server.authorize(&request)

    let observation = NetworkObservation(request: request, diagnosticPath: "/api/experimental/fs/write")
    defer { observation.end() }
    @Dependency(\.openCodeTransport) var sessions
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await sessions.request.upload(
        for: observation.request,
        fromFile: file,
        delegate: UploadProgressDelegate(report: progress, metrics: observation.delegate)
      )
      observation.received(data, response: response)
    } catch {
      observation.failed(error)
      let transport = TransportFailure(error)
      if !Task.isCancelled {
        AppLog.network.notice("Upload: \(logDescription(error)) → \(transport?.rawValue ?? "not retryable")")
      }
      // Cancellation carries no transport, so it isn't retried.
      throw transport.map(OpenCodeClientError.unreachable)
        ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
    }
    guard let status = (response as? HTTPURLResponse)?.statusCode else {
      throw OpenCodeClientError(message: "The server returned an invalid response.")
    }
    // A missing route is a bare 404; a missing location carries a tagged error body.
    if status == 404, !(String(data: data, encoding: .utf8) ?? "").contains("Location") {
      throw OpenCodeClientError.uploadsUnsupported
    }
    guard (200..<300).contains(status) else {
      throw OpenCodeClientError(
        message: status == 401 ? "The server rejected these credentials." : "The server returned HTTP \(status).",
        statusCode: status,
        retryAfter: OpenCodeClientError.retryAfter((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"))
      )
    }
    ServerContact.shared.heard(from: server.persistenceID)
    return try decoded(DataPayload<WrittenFilePayload>.self, from: MeasuredResponse(
      data: data, requestID: observation.id, correlation: observation.correlation
    )).data.path
  }

  private struct DirectoryListingPayload: Decodable, Sendable {
    struct Location: Decodable, Sendable { var directory: String }
    struct Entry: Decodable, Sendable {
      var path: String
      var type: String
    }
    var location: Location
    var data: [Entry]
  }

  @concurrent
  static func requestListDirectory(
    _ server: OpenCodeServer,
    path: String?
  ) async throws(OpenCodeClientError) -> OpenCodeDirectoryListing {
    let payload: DirectoryListingPayload
    do throws(OpenCodeClientError) {
      // No location: the server's default one, already running, resolves
      // absolute paths anywhere on its disk.
      payload = try await request(path: "/api/fs/list", query: path.map { [URLQueryItem(name: "path", value: $0)] } ?? [], server: server)
    } catch var error where error.statusCode.map { $0 != 401 } == true {
      // A missing folder, or a file, answers 500. Only the words change.
      error.message = "The server couldn’t list this folder"
      throw error
    }
    return directoryListing(payload, path: path)
  }

  /// Entry paths are relative to the location, so they resolve against it.
  /// Folders sort by name, hidden ones after the rest.
  nonisolated static func directoryListing(location: String, path: String?, entries: [(path: String, type: String)]) -> OpenCodeDirectoryListing {
    let resolve = { (relative: String) in ServerPath.resolve(relative, against: location) }
    let directory = resolve(path ?? location)
    let folders = entries.filter { $0.type == "directory" }
      .map { resolve($0.path) }
      .filter { $0 != directory }
    let name = ServerPath.name(of:)
    let sorted = Array(Set(folders)).sorted {
      let (a, b) = (name($0), name($1))
      if a.hasPrefix(".") != b.hasPrefix(".") { return !a.hasPrefix(".") }
      return a.localizedStandardCompare(b) == .orderedAscending
    }
    return OpenCodeDirectoryListing(directory: directory, folders: sorted)
  }

  private static func directoryListing(_ payload: DirectoryListingPayload, path: String?) -> OpenCodeDirectoryListing {
    directoryListing(location: payload.location.directory, path: path, entries: payload.data.map { ($0.path, $0.type) })
  }
}
