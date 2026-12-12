import Foundation
import Testing
@testable import OpenCode

/// What reaches the unified log about a failed request: statuses and error
/// codes, never messages, URLs, or pairing codes.
@Suite struct AppLogTests {
  @Test func errorsReadAsStatusesNeverMessages() {
    #expect(OpenCodeClientError(message: "Secret server text", statusCode: 503, retryAfter: 2).logSummary == "HTTP 503, Retry-After 2 s")
    var lost = OpenCodeClientError.unreachable(.interrupted)
    lost.attempts = 3
    #expect(lost.logSummary == "transport interrupted, after 3 attempts")
    #expect(OpenCodeClientError(message: OpenCodeClientError.unreachableMessage).logSummary == "unclassified connection error")
    #expect(OpenCodeClientError(message: "The transcript was unreadable").logSummary == "client error")
    #expect(Duration.milliseconds(320).logSummary == "320 ms")
    #expect(Duration.milliseconds(1250).logSummary == "1.25 s")
  }

  @Test func aPairingCodeNeverReachesTheLog() {
    #expect(OpenCodeClient.loggablePath("/auth/connect/abc-123") == "/auth/…")
    #expect(OpenCodeClient.loggablePath("/api/session/ses_1/prompt") == "/api/session/ses_1/prompt")
    let error = NSError(domain: NSURLErrorDomain, code: -1005, userInfo: [
      NSURLErrorFailingURLStringErrorKey: "https://user:secret@example.ts.net/api",
      NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 53),
    ])
    #expect(OpenCodeClient.logDescription(error) == "URLError -1005 (NSPOSIXErrorDomain 53)")
  }

  /// The message goes to `os.Logger` unevaluated: built at most once, and
  /// only while its level is collected (the closure never outlives the call,
  /// or `withoutActuallyEscaping` would trap).
  @Test func messagesAreBuiltAtMostOnce() {
    var built = 0
    func message() -> String { built += 1; return "line \(built)" }
    let log = AppLog("tests")
    log.debug(message())
    log.info(message())
    log.notice(message())
    log.error(message())
    AppLog.perf.info(message())
    #expect(built <= 5)
  }
}
