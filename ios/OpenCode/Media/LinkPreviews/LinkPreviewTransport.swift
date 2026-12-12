import Foundation

/// Preview services cannot redirect a request to a page an agent supplied.
/// No cookie jar or app/server credentials are attached, and byte limits
/// apply while receiving (not after an unbounded download has finished).
nonisolated final class LinkPreviewTransport: NSObject, URLSessionTaskDelegate, Sendable {
  static let delegate = LinkPreviewTransport()
  static let live: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.allowsConstrainedNetworkAccess = false
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 6
    config.timeoutIntervalForResource = 10
    config.httpMaximumConnectionsPerHost = 2
    return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
  }()

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  static func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
    var request = request
    request.allowsConstrainedNetworkAccess = false
    let (bytes, response) = try await live.bytes(for: request)
    let limit = request.value(forHTTPHeaderField: "Accept")?.hasPrefix("image/") == true ? 2 << 20 : 1 << 20
    guard response.expectedContentLength <= limit else {
      bytes.task.cancel()
      throw URLError(.dataLengthExceedsMaximum)
    }
    var data = Data()
    data.reserveCapacity(min(max(Int(response.expectedContentLength), 0), limit))
    do {
      for try await byte in bytes {
        guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
        data.append(byte)
      }
      return (data, response)
    } catch {
      bytes.task.cancel()
      throw error
    }
  }
}
