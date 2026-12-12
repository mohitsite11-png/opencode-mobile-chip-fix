import Foundation
import OSLog

/// The app's own log in the unified log: what happened to sends, requests,
/// the event stream, and voice calls. Lines carry IDs, counts, lengths,
/// status codes, and timings, never tokens, credentials, server addresses,
/// message text, or file contents.
///
/// The message is handed to `os.Logger` unevaluated, so a line at a level
/// that isn't being collected (debug and info, usually) never builds its
/// string.
nonisolated struct AppLog: Sendable {
  static let subsystem = "ai.opencode.mobilecode"

  static let send = AppLog("send")
  static let network = AppLog("network")
  static let stream = AppLog("stream")
  static let voice = AppLog("voice")
  static let app = AppLog("app")
  /// The responsiveness gauntlet's timing marks (`LabMarks`), under the
  /// `opencode.perf` subsystem its tools stream.
  static let perf = AppLog("session", subsystem: "opencode.perf")

  let category: String
  private let logger: Logger

  init(_ category: String, subsystem: String = AppLog.subsystem) {
    self.category = category
    logger = Logger(subsystem: subsystem, category: category)
  }

  /// Signposts in this category's log, for Instruments (`PerfTimeline`).
  var signposter: OSSignposter { OSSignposter(logger: logger) }

  // `Logger` evaluates an interpolated autoclosure only while its level is
  // enabled, and before the call returns, so it never really escapes.
  func info(_ message: @autoclosure () -> String) {
    withoutActuallyEscaping(message) { message in logger.info("\(message(), privacy: .public)") }
  }

  func notice(_ message: @autoclosure () -> String) {
    withoutActuallyEscaping(message) { message in logger.notice("\(message(), privacy: .public)") }
  }

  func error(_ message: @autoclosure () -> String) {
    withoutActuallyEscaping(message) { message in logger.error("\(message(), privacy: .public)") }
  }

  func debug(_ message: @autoclosure () -> String) {
    withoutActuallyEscaping(message) { message in logger.debug("\(message(), privacy: .public)") }
  }

  /// Recent `AppLog` lines from this process's unified log, oldest first.
  static func recentLines(since date: Date) -> [String] {
    guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
          let entries = try? store.getEntries(
            at: store.position(date: date),
            matching: NSPredicate(format: "subsystem == %@", subsystem)
          )
    else { return [] }
    var lines: [String] = []
    for case let entry as OSLogEntryLog in entries where entry.subsystem == subsystem {
      let level = switch entry.level {
      case .debug: "debug"
      case .info: "info"
      case .notice: "notice"
      case .error: "error"
      case .fault: "fault"
      default: "log"
      }
      let message = entry.composedMessage
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
      lines.append("\(entry.date.formatted(.iso8601)) \(level) \(entry.category): \(message)")
    }
    return lines
  }
}

/// How a failed request reads in the log: its status or how the
/// connection failed, never the server's message text.
nonisolated extension OpenCodeClientError {
  var logSummary: String {
    var parts: [String] = []
    if let statusCode { parts.append("HTTP \(statusCode)") }
    if let transport { parts.append("transport \(transport.rawValue)") }
    if isUnsupported { parts.append("unsupported") }
    if parts.isEmpty { parts.append(message == Self.unreachableMessage ? "unclassified connection error" : "client error") }
    if let retryAfter { parts.append("Retry-After \(retryAfter.formatted(.number.precision(.fractionLength(0...1)).locale(.posix))) s") }
    if attempts > 1 { parts.append("after \(attempts) attempts") }
    return parts.joined(separator: ", ")
  }
}

nonisolated extension RetryVerdict {
  var logSummary: String {
    switch self {
    case .transient: "transient"
    case .permanent: "permanent"
    }
  }
}

nonisolated extension RetryPause.Kind {
  var logSummary: String {
    switch self {
    case let .sleep(delay): "retry in \(delay.logSummary)"
    case let .network(limit): "wait for the network" + (limit.map { " (up to \($0.logSummary))" } ?? "")
    }
  }
}

nonisolated extension Duration {
  /// "1.25 s", "320 ms".
  var logSummary: String {
    let milliseconds = Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    if milliseconds < 1_000 { return "\(Int(milliseconds.rounded())) ms" }
    return "\((milliseconds / 1_000).formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(.posix))) s"
  }
}

private extension Locale {
  nonisolated static let posix = Locale(identifier: "en_US_POSIX")
}
