import Foundation
import ImageIO
import Synchronization
import UIKit

/// The pixel size an image will show at, read from its first bytes: PNG,
/// JPEG, HEIC, GIF and WebP headers through ImageIO's incremental source,
/// with EXIF orientation applied, so a preview can hold its final shape
/// before its pixels arrive.
nonisolated enum AgentImageHeader {
  static func size(of data: Data, final: Bool = false) -> CGSize? {
    guard !data.isEmpty else { return nil }
    let source = CGImageSourceCreateIncremental(nil)
    CGImageSourceUpdateData(source, data as CFData, final)
    return size(of: source) ?? pngSize(data) ?? jpegSize(data)
  }

  static func size(of source: CGImageSource) -> CGSize? {
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          width > 0, height > 0
    else { return nil }
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    // 5–8 are the quarter turns: the picture shows rotated.
    return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
  }

  /// `IHDR` follows the 8-byte signature: width and height, big-endian.
  static func pngSize(_ data: Data) -> CGSize? {
    let bytes = [UInt8](data.prefix(24))
    guard bytes.count == 24, bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
          bytes[12...15] == [0x49, 0x48, 0x44, 0x52] else { return nil }
    func word(_ at: Int) -> Int { bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
    let width = word(16), height = word(20)
    return width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
  }

  /// The first start-of-frame marker's height and width. Orientation is left
  /// to ImageIO; this only answers when it couldn't.
  static func jpegSize(_ data: Data) -> CGSize? {
    let bytes = [UInt8](data.prefix(256 * 1024))
    guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
    var index = 2
    while index + 9 < bytes.count {
      guard bytes[index] == 0xFF else { return nil }
      let marker = bytes[index + 1]
      if marker == 0xFF { index += 1; continue }
      let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
      // Baseline, extended, progressive and lossless frames; not DHT (C4), JPG (C8) or DAC (CC).
      if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
        let height = Int(bytes[index + 5]) << 8 | Int(bytes[index + 6])
        let width = Int(bytes[index + 7]) << 8 | Int(bytes[index + 8])
        return width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
      }
      guard length >= 2 else { return nil }
      index += 2 + length
    }
    return nil
  }
}

/// What a read answered: the file, or that the copy already shown is current.
nonisolated enum AgentImageResponse: Equatable, Sendable {
  case file(Data, AgentImageValidators)
  case notModified
}

/// The server's validators for a file, sent back to recheck it cheaply.
nonisolated struct AgentImageValidators: Equatable, Sendable {
  var entityTag: String?
  var lastModified: String?

  var isEmpty: Bool { entityTag == nil && lastModified == nil }

  func apply(to request: inout URLRequest) {
    if let entityTag { request.setValue(entityTag, forHTTPHeaderField: "If-None-Match") }
    if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
  }
}

/// One image's read: its size as soon as the header arrives, then the bytes.
/// One request, so the shape is known about as early as the first byte. It
/// goes through its own ephemeral session with no URL cache, so nothing is
/// kept on disk and a render overwritten in place is never served stale.
nonisolated final class AgentImageDownload: NSObject, URLSessionDataDelegate, Sendable {
  enum Failure: Error, Equatable {
    case notFound
    case tooLarge
    case notImage
    /// Low Data Mode refused an automatic prefetch (`allowsConstrainedNetworkAccess = false`);
    /// not retried automatically, and shown as Tap to load until the person asks for it.
    case constrained
    /// The network, or the server, failed this time: worth another try.
    case failed
  }

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: configuration)
  }()

  /// How much of a growing read is searched for the header. PNG, GIF, WebP and
  /// JPEG headers are all within this; past it the shape comes from the
  /// finished file, so the buffer is never copied out again.
  static let headerInspectionBytes = 256 * 1024

  private struct State {
    var data = Data()
    var sizeKnown = false
    var validators = AgentImageValidators()
  }

  private let state = Mutex(State())
  private let gate = CancellableTaskGate<AgentImageResponse>()
  private let maxBytes: Int
  private let requiresImageContentType: Bool
  private let onSize: @Sendable (CGSize) -> Void

  init(maxBytes: Int, requiresImageContentType: Bool = false, onSize: @escaping @Sendable (CGSize) -> Void) {
    self.maxBytes = maxBytes
    self.requiresImageContentType = requiresImageContentType
    self.onSize = onSize
  }

  /// The whole file, after `onSize` has heard its shape (when the header
  /// could be read before the end), or `.notModified` for `validators`.
  static func load(
    _ request: URLRequest,
    validators: AgentImageValidators?,
    maxBytes: Int,
    requiresImageContentType: Bool = false,
    session: URLSession = AgentImageDownload.session,
    onSize: @escaping @Sendable (CGSize) -> Void
  ) async throws -> AgentImageResponse {
    try Task.checkCancellation()
    var request = request
    request.cachePolicy = .reloadIgnoringLocalCacheData
    validators?.apply(to: &request)
    let download = AgentImageDownload(maxBytes: maxBytes, requiresImageContentType: requiresImageContentType, onSize: onSize)
    return try await download.gate.run(session.dataTask(with: request), delegate: download)
  }

  func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<AgentImageResponse, any Error>) {
    gate.start(task, delegate: self, continuation: continuation)
  }

  func finish(_ result: Result<AgentImageResponse, any Error>) {
    gate.finish(result)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 200
    if status == 304 {
      completionHandler(.cancel)
      finish(.success(.notModified))
    } else if status == 404 {
      completionHandler(.cancel)
      finish(.failure(Failure.notFound))
    } else if !(200..<300).contains(status) {
      completionHandler(.cancel)
      finish(.failure(Failure.failed))
    } else if requiresImageContentType && !Self.isImageResponse(response) {
      completionHandler(.cancel)
      finish(.failure(Failure.notImage))
    } else if response.expectedContentLength > Int64(maxBytes) {
      completionHandler(.cancel)
      finish(.failure(Failure.tooLarge))
    } else {
      state.withLock {
        $0.validators = AgentImageValidators(
          entityTag: http?.value(forHTTPHeaderField: "ETag"),
          lastModified: http?.value(forHTTPHeaderField: "Last-Modified")
        )
      }
      completionHandler(.allow)
    }
  }

  static func isImageResponse(_ response: URLResponse) -> Bool {
    guard let mime = response.mimeType?.lowercased() else { return false }
    return mime.hasPrefix("image/") && mime.count > "image/".count
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(requiresImageContentType ? nil : request)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let (size, oversized) = state.withLock { state -> (CGSize?, Bool) in
      state.data.append(data)
      guard state.data.count <= maxBytes else { return (nil, true) }
      guard !state.sizeKnown else { return (nil, false) }
      // Only the first bytes are inspected, so a long read doesn't copy the
      // whole buffer out of the lock on every chunk. A header past this point
      // is read from the finished file instead.
      let size = AgentImageHeader.size(of: state.data.prefix(Self.headerInspectionBytes))
      if size != nil { state.sizeKnown = true }
      return (size, false)
    }
    if oversized {
      finish(.failure(Failure.tooLarge))
      return
    }
    if let size { onSize(size) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if let error {
      if TransportFailure.isConstrainedNetworkRefusal(error) {
        finish(.failure(Failure.constrained))
      } else {
        finish(.failure(Failure.failed))
      }
      return
    }
    let (data, validators) = state.withLock { ($0.data, $0.validators) }
    finish(.success(.file(data, validators)))
  }
}

/// What a header probe found.
nonisolated enum AgentImageProbeResult: Equatable, Sendable {
  case size(CGSize, entityTag: String?)
  /// The shape remembered for this ETag still holds.
  case notModified
  case notFound
  /// The first bytes didn't say (an unusual header, a server error, the network).
  case unknown
}

/// A header-only read: the first bytes of an image (`Range`, which V2's
/// `/api/fs/read` honours; a server that ignores it sends the whole file and
/// the probe stops once it has the header), through its own connections so
/// it never waits behind pixel reads. It ends as soon as the shape is known.
nonisolated final class AgentImageProbe: NSObject, URLSessionDataDelegate, Sendable {
  /// Enough for PNG, GIF and WebP headers and a JPEG's EXIF before its frame.
  static let bytes = 128 * 1024

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    // Header reads are small and many arrive at once (a session opening);
    // one held by a silent server mustn't keep the rest waiting.
    configuration.httpMaximumConnectionsPerHost = 8
    configuration.timeoutIntervalForRequest = 20
    return URLSession(configuration: configuration)
  }()

  private struct State {
    var data = Data()
    var entityTag: String?
  }

  private let state = Mutex(State())
  private let gate = CancellableTaskGate<AgentImageProbeResult>()

  /// The image's shape from its first bytes; `entityTag`, when given, asks
  /// the server to answer 304 if the file hasn't changed.
  static func load(_ request: URLRequest, entityTag: String?) async throws -> AgentImageProbeResult {
    try Task.checkCancellation()
    var request = request
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
    if let entityTag { request.setValue(entityTag, forHTTPHeaderField: "If-None-Match") }
    let probe = AgentImageProbe()
    return try await probe.gate.run(session.dataTask(with: request), delegate: probe)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let http = response as? HTTPURLResponse
    switch http?.statusCode ?? 200 {
    case 304:
      completionHandler(.cancel)
      gate.finish(.success(.notModified))
    case 404:
      completionHandler(.cancel)
      gate.finish(.success(.notFound))
    case 200..<300:
      state.withLock { $0.entityTag = http?.value(forHTTPHeaderField: "ETag") }
      completionHandler(.allow)
    default:
      completionHandler(.cancel)
      gate.finish(.success(.unknown))
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let (buffer, tag) = state.withLock { state -> (Data, String?) in
      state.data.append(data)
      return (state.data, state.entityTag)
    }
    if let size = AgentImageHeader.size(of: buffer) {
      gate.finish(.success(.size(size, entityTag: tag)))
    } else if buffer.count >= Self.bytes {
      gate.finish(.success(AgentImageHeader.size(of: buffer, final: true).map { .size($0, entityTag: tag) } ?? .unknown))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let (buffer, tag) = state.withLock { ($0.data, $0.entityTag) }
    guard error == nil, let size = AgentImageHeader.size(of: buffer, final: true) else { return gate.finish(.success(.unknown)) }
    gate.finish(.success(.size(size, entityTag: tag)))
  }
}
