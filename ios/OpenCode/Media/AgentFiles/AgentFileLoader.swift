import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import UniformTypeIdentifiers

nonisolated extension OpenCodeServer {
  func fileReadRequest(_ target: AgentFileReference.Target) -> URLRequest? {
    fileReadRequest(location: target.location, relativePath: target.relativePath)
  }
}

nonisolated enum AgentFileError: Error, Equatable, Sendable {
  case unreadable
  case notFound
  case unauthorized
  case server(Int)
  case network(String)

  var title: String {
    switch self {
    case .notFound: "File Not Found"
    default: "Couldn’t Open File"
    }
  }

  var detail: String {
    switch self {
    case .unreadable: "This path can’t be read from the server."
    case .notFound: "It may have been moved or deleted."
    case .unauthorized: "The server didn’t accept this device’s password."
    case let .server(status): "The server couldn’t read it (HTTP \(status)). It may be a folder."
    case let .network(message): message
    }
  }

  static func from(status: Int) -> Self? {
    switch status {
    case 200..<300, 304: nil
    case 404: .notFound
    case 401, 403: .unauthorized
    default: .server(status)
    }
  }
}

/// What the server says about a file before the phone commits to it.
nonisolated struct AgentFileProbe: Equatable, Sendable {
  var size: Int64?
  var mime: String?
  /// The server answered a byte range with 206, so media can stream.
  var supportsRanges: Bool
  var entityTag: String?
  var lastModified: String?

  /// Reads the response to `Range: bytes=0-1`. A server without range
  /// support answers 200 with the whole file (the caller cancels it).
  init(response: HTTPURLResponse) {
    let contentRange = response.value(forHTTPHeaderField: "Content-Range")
    supportsRanges = response.statusCode == 206
    if supportsRanges {
      size = contentRange.flatMap(Self.totalLength(contentRange:))
    } else if response.statusCode == 416 {
      size = contentRange.flatMap(Self.totalLength(contentRange:)) ?? 0
    } else {
      size = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
    }
    mime = response.mimeType
    entityTag = response.value(forHTTPHeaderField: "ETag")
    lastModified = response.value(forHTTPHeaderField: "Last-Modified")
  }

  init(size: Int64?, mime: String?, supportsRanges: Bool, entityTag: String? = nil, lastModified: String? = nil) {
    self.size = size
    self.mime = mime
    self.supportsRanges = supportsRanges
    self.entityTag = entityTag
    self.lastModified = lastModified
  }

  /// `bytes 0-1/48213` → 48213; `bytes */48213` → 48213; `*` totals are unknown.
  static func totalLength(contentRange: String) -> Int64? {
    guard let slash = contentRange.lastIndex(of: "/") else { return nil }
    return Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces))
  }
}

/// Downloads into Caches with progress, revalidating with the server's
/// validators when it sends them. One instance per open viewer.
nonisolated enum AgentFileLoader {
  /// Above this, a file that can't stream asks before downloading.
  static let confirmationBytes: Int64 = 100 * 1024 * 1024
  /// Text above this skips per-line highlighting in the code viewer.
  static let maxHighlightedBytes = 2 * 1024 * 1024
  /// Text above this opens in Quick Look rather than the lazy text viewer.
  static let maxTextBytes = 16 * 1024 * 1024

  static func authorizedRequest(_ request: URLRequest, server: OpenCodeServer?) -> URLRequest {
    var request = request
    request.cachePolicy = .reloadIgnoringLocalCacheData
    if let server, let url = request.url, server.matchesOrigin(of: url) {
      server.authorize(&request)
    }
    return request
  }

  private static func noteContact(_ contact: ServerContact, server: OpenCodeServer?, requestURL: URL?, responseURL: URL?) {
    guard let server, let requestURL, server.matchesOrigin(of: requestURL) else { return }
    contact.heard(from: server.persistenceID, at: responseURL ?? requestURL)
  }

  static func probe(
    _ request: URLRequest,
    server: OpenCodeServer? = nil,
    contact: ServerContact = .shared,
    fetch: @Sendable (URLRequest) async throws -> (HTTPURLResponse, @Sendable () -> Void) = { request in
      let (bytes, response) = try await URLSession.shared.bytes(for: request)
      guard let http = response as? HTTPURLResponse else {
        bytes.task.cancel()
        throw AgentFileError.network("The server sent an unexpected response.")
      }
      return (http, { bytes.task.cancel() })
    }
  ) async throws -> AgentFileProbe {
    var request = authorizedRequest(request, server: server)
    request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    do {
      let (http, cancel) = try await NetworkRetry.$policy.withValue(.once) {
        try await fetch(request)
      }
      // Headers are all the probe needs; an old server is already sending
      // the whole file.
      cancel()
      if http.statusCode != 416, let error = AgentFileError.from(status: http.statusCode) { throw error }
      noteContact(contact, server: server, requestURL: request.url, responseURL: http.url)
      return AgentFileProbe(response: http)
    } catch let error as AgentFileError {
      throw error
    } catch {
      throw AgentFileError.network(error.localizedDescription)
    }
  }

  struct Validators: Codable, Equatable, Sendable {
    var entityTag: String?
    var lastModified: String?
  }

  /// Caches/AgentFiles/<hash of server + path>/<name>.
  static func cacheURL(server: OpenCodeServer, absolutePath: String, name: String) -> URL {
    let digest = SHA256.hash(data: Data("\(server.persistenceID)|\(absolutePath)".utf8))
    let key = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    return base.appending(path: "AgentFiles", directoryHint: .isDirectory)
      .appending(path: key, directoryHint: .isDirectory)
      .appending(path: AttachmentFileType.sanitizedName(name), directoryHint: .notDirectory)
  }

  /// Downloads `request` to `destination`, reporting `(received, expected)`.
  /// A cached copy with validators is reused when the server answers 304.
  static func download(
    _ request: URLRequest,
    to destination: URL,
    server: OpenCodeServer? = nil,
    contact: ServerContact = .shared,
    transfer: @Sendable (URLRequest, @escaping @Sendable (Int64, Int64?) -> Void) async throws -> (URL, URLResponse) = { request, progress in
      try await DownloadProgressDelegate.download(request, progress: progress)
    },
    progress: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws -> URL {
    let sidecar = destination.appendingPathExtension("validators")
    var request = authorizedRequest(request, server: server)
    if FileManager.default.fileExists(atPath: destination.path),
       let data = try? Data(contentsOf: sidecar),
       let validators = try? JSONDecoder().decode(Validators.self, from: data) {
      if let tag = validators.entityTag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
      if let date = validators.lastModified { request.setValue(date, forHTTPHeaderField: "If-Modified-Since") }
    }
    let temporary: URL
    let response: URLResponse
    do {
      (temporary, response) = try await NetworkRetry.$policy.withValue(.once) {
        try await transfer(request, progress)
      }
    } catch {
      if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
      throw AgentFileError.network(error.localizedDescription)
    }
    // Moved into the cache on success; removed on every other path.
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard let http = response as? HTTPURLResponse else { throw AgentFileError.network("The server sent an unexpected response.") }
    if http.statusCode == 304, FileManager.default.fileExists(atPath: destination.path) {
      noteContact(contact, server: server, requestURL: request.url, responseURL: http.url)
      return destination
    }
    if let error = AgentFileError.from(status: http.statusCode) { throw error }
    noteContact(contact, server: server, requestURL: request.url, responseURL: http.url)
    let folder = destination.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(at: temporary, to: destination)
    let probe = AgentFileProbe(response: http)
    let validators = Validators(entityTag: probe.entityTag, lastModified: probe.lastModified)
    if validators.entityTag != nil || validators.lastModified != nil, let data = try? JSONEncoder().encode(validators) {
      try? data.write(to: sidecar)
    } else {
      try? FileManager.default.removeItem(at: sidecar)
    }
    return destination
  }

  /// UTF-8 text for the viewer, or nil for binary or oversized files.
  static func readText(at url: URL) -> String? {
    guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxTextBytes,
          let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.prefix(8192).contains(0)
    else { return nil }
    guard var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
    text.makeContiguousUTF8()
    return text
  }
}

/// One download on its own session: the async `download(for:delegate:)`
/// doesn't deliver write progress to a task delegate, a session delegate does.
nonisolated final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
  private let report: @Sendable (Int64, Int64?) -> Void
  private let lastReported = Mutex<Int64>(-1)
  private let continuation = Mutex<CheckedContinuation<(URL, URLResponse), Error>?>(nil)

  init(report: @escaping @Sendable (Int64, Int64?) -> Void) {
    self.report = report
  }

  static func download(
    _ request: URLRequest,
    progress: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws -> (URL, URLResponse) {
    let delegate = DownloadProgressDelegate(report: progress)
    let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.downloadTask(with: request)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.continuation.withLock { $0 = continuation }
        if Task.isCancelled {
          delegate.resume(with: .failure(CancellationError()))
        } else {
          task.resume()
        }
      }
    } onCancel: {
      task.cancel()
    }
  }

  private func resume(with result: Result<(URL, URLResponse), Error>) {
    continuation.withLock { continuation in
      continuation?.resume(with: result)
      continuation = nil
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    // Success already resumed from didFinishDownloadingTo.
    if let error { resume(with: .failure(error)) }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
    let step = max((expected ?? 0) / 200, 128 * 1024)
    let shouldReport = lastReported.withLock { last in
      guard totalBytesWritten == expected || totalBytesWritten - last >= step else { return false }
      last = totalBytesWritten
      return true
    }
    if shouldReport { report(totalBytesWritten, expected) }
  }

  /// The file at `location` is deleted when this returns, so it moves first.
  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let response = downloadTask.response else {
      resume(with: .failure(URLError(.badServerResponse)))
      return
    }
    let kept = FileManager.default.temporaryDirectory.appending(path: "agent-file-\(UUID().uuidString)")
    do {
      try FileManager.default.moveItem(at: location, to: kept)
      resume(with: .success((kept, response)))
    } catch {
      resume(with: .failure(error))
    }
  }
}

/// Streams a file to AVPlayer through authenticated range requests. AVPlayer
/// can't attach the server password itself, so the asset uses a private
/// scheme and this delegate fetches each byte range it asks for.
nonisolated final class StreamingFileLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
  static let scheme = "opencode-stream"

  private let request: URLRequest
  private let serverPersistenceID: String?
  private let contentType: String?
  private let queue = DispatchQueue(label: "ai.opencode.streaming-file-loader")
  /// Touched only on `queue`.
  private var loads: [Int: AVAssetResourceLoadingRequest] = [:]
  private var tasks: [ObjectIdentifier: URLSessionDataTask] = [:]
  private var session: URLSession!

  init(request: URLRequest, server: OpenCodeServer? = nil, mime: String?, fileName: String) {
    self.request = AgentFileLoader.authorizedRequest(request, server: server)
    if let server, let url = request.url, server.matchesOrigin(of: url) {
      self.serverPersistenceID = server.persistenceID
    } else {
      self.serverPersistenceID = nil
    }
    contentType = (mime.flatMap { UTType(mimeType: $0) } ?? UTType(filenameExtension: AttachmentFileType.fileExtension(fileName)))?.identifier
    super.init()
    let operations = OperationQueue()
    operations.underlyingQueue = queue
    operations.maxConcurrentOperationCount = 1
    session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: operations)
  }

  func makeAsset() -> AVURLAsset? {
    guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    components.scheme = Self.scheme
    guard let streamURL = components.url else { return nil }
    let asset = AVURLAsset(url: streamURL)
    asset.resourceLoader.setDelegate(self, queue: queue)
    return asset
  }

  /// Breaks the session's strong reference to this delegate.
  func invalidate() {
    session.invalidateAndCancel()
  }

  /// The Range header for one AVFoundation request.
  static func rangeHeader(offset: Int64, length: Int, toEnd: Bool) -> String {
    if toEnd || length <= 0 { return "bytes=\(offset)-" }
    return "bytes=\(offset)-\(offset + Int64(length) - 1)"
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    var ranged = request
    if let data = loadingRequest.dataRequest {
      ranged.setValue(
        Self.rangeHeader(offset: data.requestedOffset, length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource),
        forHTTPHeaderField: "Range"
      )
    } else {
      ranged.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    }
    let task = session.dataTask(with: ranged)
    loads[task.taskIdentifier] = loadingRequest
    tasks[ObjectIdentifier(loadingRequest)] = task
    task.resume()
    return true
  }

  func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
    guard let task = tasks.removeValue(forKey: ObjectIdentifier(loadingRequest)) else { return }
    loads[task.taskIdentifier] = nil
    task.cancel()
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let loading = loads[dataTask.taskIdentifier] else {
      completionHandler(.cancel)
      return
    }
    guard let http = response as? HTTPURLResponse else {
      finish(dataTask, error: URLError(.badServerResponse))
      completionHandler(.cancel)
      return
    }
    guard http.statusCode == 206 else {
      finish(dataTask, error: AgentFileError.from(status: http.statusCode) ?? AgentFileError.server(http.statusCode))
      completionHandler(.cancel)
      return
    }
    if let serverPersistenceID {
      ServerContact.shared.heard(from: serverPersistenceID, at: http.url ?? request.url)
    }
    if let info = loading.contentInformationRequest {
      let probe = AgentFileProbe(response: http)
      info.contentType = contentType
      if let size = probe.size { info.contentLength = size }
      info.isByteRangeAccessSupported = true
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    loads[dataTask.taskIdentifier]?.dataRequest?.respond(with: data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if (error as? URLError)?.code == .cancelled {
      forget(task)
      return
    }
    finish(task, error: error)
  }

  private func finish(_ task: URLSessionTask, error: Error?) {
    guard let loading = forget(task) else { return }
    if let error { loading.finishLoading(with: error) } else { loading.finishLoading() }
  }

  @discardableResult
  private func forget(_ task: URLSessionTask) -> AVAssetResourceLoadingRequest? {
    guard let loading = loads.removeValue(forKey: task.taskIdentifier) else { return nil }
    tasks[ObjectIdentifier(loading)] = nil
    return loading
  }
}
