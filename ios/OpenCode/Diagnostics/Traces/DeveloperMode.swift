import Foundation
import Sharing

/// Developer Mode: finished voice calls and explicit problem reports
/// (`TraceUploadsFeature`) go to the log server (`packages/voice-logs`) under
/// this iPhone's random owner key. Anyone with `webURL` can view them; they
/// expire after 30 days. Off by default; while it's on, diagnostics recording
/// stays on too, so reports have a timeline.
#if APP_STORE
/// The App Store build has no Developer Mode: nothing uploads.
nonisolated enum DeveloperMode {
  static var isEnabled: Bool { false }

  @discardableResult
  static func upload(_ log: VoiceCallLog) async -> Bool { false }
}
#else
nonisolated enum DeveloperMode {
  static let base = URL(string: "https://opencode-voice-logs.anomalyco.workers.dev")!

  static var isEnabled: Bool {
    @Shared(.developerMode) var enabled
    return enabled
  }

  /// This iPhone's owner key, made once.
  @MainActor static func owner() -> String {
    @Shared(.developerModeOwner) var owner
    if let owner, owner.count == 64 { return owner }
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let made = bytes.map { String(format: "%02x", $0) }.joined()
    $owner.withLock { $0 = made }
    return made
  }

  @MainActor static var webURL: URL { base.appending(path: "c/\(owner())") }

  /// One trace's page. Carries the owner key: never log it.
  @MainActor static func traceURL(_ id: UUID) -> URL { webURL.appending(path: "t/\(id.uuidString)") }

  @discardableResult
  static func upload(_ log: VoiceCallLog) async -> Bool {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let body = try? encoder.encode(log) else { return false }
    return await put("v1/logs", id: log.id, body: body, policy: .request)
  }

  @discardableResult
  static func upload(
    _ bundle: ProblemReportBundle,
    perform: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil
  ) async -> Bool {
    guard let body = try? JSONSerialization.data(withJSONObject: traceBody(bundle)) else { return false }
    return await put("v1/traces", id: bundle.report.id, body: body, policy: .send, perform: perform)
  }

  /// The worker's trace shape: the report, a readable summary, and its files
  /// (text as text, the screenshot as base64).
  static func traceBody(_ bundle: ProblemReportBundle) -> [String: Any] {
    var report = bundle.report
    report.context.serverID = ProblemReportBuilder.safeServerID(report.context.serverID)
    var files: [String: String] = [:]
    for (name, data) in bundle.files {
      files[name] = name.hasSuffix(".jpg") ? data.base64EncodedString() : String(decoding: data, as: UTF8.self)
    }
    var body: [String: Any] = [
      "id": report.id.uuidString,
      "createdAt": report.createdAt.formatted(.iso8601),
      "trigger": report.crashedLastRun ? "crash" : "report",
      "title": report.title,
      "summary": ProblemReportBuilder.summary(report, hasScreenshot: bundle.files[ProblemReportBundle.File.screenshot] != nil),
      "device": jsonObject(report.device),
      "context": jsonObject(report.context),
      "highlights": report.highlights,
      "files": files,
    ]
    let note = report.note.trimmingCharacters(in: .whitespacesAndNewlines)
    if !note.isEmpty { body["note"] = note }
    if let sessionID = report.context.sessionID { body["sessionID"] = sessionID }
    if !report.context.serverID.isEmpty { body["serverID"] = report.context.serverID }
    return body
  }

  private static func jsonObject<Value: Encodable>(_ value: Value) -> Any {
    (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value))) ?? [:]
  }

  private static func put(
    _ path: String,
    id: UUID,
    body: Data,
    policy: RetryPolicy,
    perform: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil
  ) async -> Bool {
    let owner = await MainActor.run { Self.owner() }
    var request = URLRequest(url: base.appending(path: "\(path)/\(owner)/\(id.uuidString)"), timeoutInterval: 30)
    request.httpMethod = "PUT"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let session = perform == nil ? URLSession(configuration: .ephemeral) : nil
    defer { session?.finishTasksAndInvalidate() }
    do {
      return try await NetworkRetry.run(
        NetworkRetry.currentPolicy(default: policy),
        idempotency: .idempotent,
        label: "PUT /\(path)"
      ) { _ throws(OpenCodeClientError) in
        let response: URLResponse
        do {
          if let perform {
            (_, response) = try await perform(request)
          } else if let session {
            (_, response) = try await session.data(for: request)
          } else {
            throw OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
          }
        } catch {
          if let clientError = error as? OpenCodeClientError { throw clientError }
          let transport = TransportFailure(error)
          throw transport.map(OpenCodeClientError.unreachable)
            ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard status == 201 else {
          throw OpenCodeClientError(
            message: "The server returned HTTP \(status).",
            statusCode: status,
            retryAfter: OpenCodeClientError.retryAfter(http?.value(forHTTPHeaderField: "Retry-After"))
          )
        }
        return true
      }
    } catch {
      return false
    }
  }
}
#endif
