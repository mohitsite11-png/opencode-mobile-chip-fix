import Foundation
import Synchronization

nonisolated struct OpenCodeClientError: Error, Equatable, Sendable {
  var message: String
  var statusCode: Int? = nil
  /// Seconds the server asked to wait before trying again (`Retry-After`).
  var retryAfter: TimeInterval? = nil
  /// The server predates the route; callers hide the feature rather than retry.
  var isUnsupported = false
  /// Set when no HTTP status arrived: how the connection failed.
  var transport: TransportFailure? = nil
  /// How many times the request was sent before this error ended it.
  var attempts = 1
  /// An earlier attempt failed after it may have reached the server, so
  /// the request may have been carried out whatever the last one says.
  var earlierAttemptMayHaveArrived = false
  /// A prompt whose sending ended in doubt and that the server didn't show
  /// when read back: it may still arrive (`sendPromptConfirming`).
  var unconfirmedPromptID: String? = nil
  var connectionFailures: [ConnectionFailureDetail] = []
  /// Retained through retries without storing raw NSError userInfo or its URL.
  var urlErrorCode: Int? = nil
  /// The request this answered was already settled, or is gone, on the
  /// server: trying again can't help.
  var requestSettled = false
  /// The server answered `LocationNotFoundError`: the folder the request is
  /// scoped to (a session's, say) no longer exists on the computer.
  var isLocationMissing: Bool { message == Self.folderGoneMessage }

  static let unreachableMessage = "Couldn’t reach the OpenCode server"
  static let folderGoneMessage = "The folder is gone"

  /// A 404 whose body is the server's tagged `LocationNotFoundError`.
  static func isLocationMissing(status: Int, body: Data) -> Bool {
    struct Tagged: Decodable { var _tag: String }
    guard status == 404, let tagged = try? JSONDecoder().decode(Tagged.self, from: body) else { return false }
    return tagged._tag == "LocationNotFoundError"
  }

  /// A request that got no answer from the server.
  static func unreachable(_ transport: TransportFailure) -> Self {
    Self(message: unreachableMessage, transport: transport)
  }

  var isRetryableWaitError: Bool {
    if isUnsupported { return false }
    if let statusCode {
      return statusCode == 408 || statusCode == 429 || statusCode >= 500
    }
    let lowercased = message.lowercased()
    return !lowercased.hasPrefix("run failed:")
      && !lowercased.contains("no longer in the recent transcript")
      && !lowercased.contains("does not match the current opencode")
  }

  private static let httpDateFormatter = Mutex<DateFormatter>({
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter
  }())

  /// A `Retry-After` value: seconds, or an HTTP date.
  static func retryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
    guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
    if let seconds = TimeInterval(header) { return max(0, seconds) }
    let parsed = httpDateFormatter.withLock { $0.date(from: header) }
    return parsed.map { max(0, $0.timeIntervalSince(now)) }
  }

  static let uploadsUnsupported = Self(
    message: "This server doesn’t support file attachments. Update OpenCode on your computer.",
    isUnsupported: true
  )
}
