import ComposableArchitecture
import Foundation
import Synchronization

nonisolated final class LabNetworkMetricsRecorder: NSObject, URLSessionTaskDelegate, Sendable {
  let requestID: String
  let correlation: NetworkRetry.Correlation?
  let diagnosticPath: String?
  let followsRedirects: Bool
  private let unfinishedPhase = Mutex<DiagnosticsFailurePhase?>(nil)
  var failurePhase: DiagnosticsFailurePhase? { unfinishedPhase.withLock { $0 } }

  init(
    requestID: String,
    diagnosticPath: String? = nil,
    correlation: NetworkRetry.Correlation? = NetworkRetry.correlation,
    followsRedirects: Bool = true
  ) {
    self.requestID = requestID
    self.correlation = correlation
    self.diagnosticPath = diagnosticPath
    self.followsRedirects = followsRedirects
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(followsRedirects ? request : nil)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    guard !requestID.isEmpty else { return }
    if let last = metrics.transactionMetrics.last {
      let phases = DiagnosticsNetworkPhases(
        dnsStart: last.domainLookupStartDate, dnsEnd: last.domainLookupEndDate,
        connectStart: last.connectStartDate, connectEnd: last.connectEndDate,
        tlsStart: last.secureConnectionStartDate, tlsEnd: last.secureConnectionEndDate,
        requestStart: last.requestStartDate, requestEnd: last.requestEndDate,
        responseStart: last.responseStartDate, responseEnd: last.responseEndDate
      )
      unfinishedPhase.withLock { $0 = phases.unfinished }
    }
    LabMarks.networkTask(
      requestID: requestID,
      path: diagnosticPath ?? task.originalRequest?.url.map(DiagnosticsRecorder.redactedPath) ?? "unknown",
      metrics: metrics,
      correlation: correlation
    )
  }
}

nonisolated final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  private let report: @Sendable (Int64) -> Void
  private let lastReported = Mutex<Int64>(-1)
  private let metrics: LabNetworkMetricsRecorder?

  init(report: @escaping @Sendable (Int64) -> Void, metrics: LabNetworkMetricsRecorder? = nil) {
    self.report = report
    self.metrics = metrics
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    self.metrics?.urlSession(session, task: task, didFinishCollecting: metrics)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64,
    totalBytesExpectedToSend: Int64
  ) {
    // Bound reducer traffic to roughly one event per percent.
    let step = max(totalBytesExpectedToSend / 100, 64 * 1024)
    let shouldReport = lastReported.withLock { last in
      guard totalBytesSent == totalBytesExpectedToSend || totalBytesSent - last >= step else { return false }
      last = totalBytesSent
      return true
    }
    if shouldReport { report(totalBytesSent) }
  }
}

nonisolated extension OpenCodeClient {
  static let emptyJSONObject = Data("{}".utf8)

  static func locationQuery(_ directory: String?) -> [URLQueryItem] {
    directory.map { [URLQueryItem(name: "location[directory]", value: $0)] } ?? []
  }

  @concurrent
  static func capturedRequest<Value: Decodable & Sendable>(
    _ type: Value.Type,
    path: String,
    query: [URLQueryItem] = [],
    timeout: TimeInterval = 10,
    server: OpenCodeServer
  ) async -> Result<Value, OpenCodeClientError> {
    do throws(OpenCodeClientError) { return .success(try await request(path: path, query: query, timeout: timeout, server: server)) }
    catch { return .failure(error) }
  }

  static func encodedBody(_ value: some Encodable, describing name: String = "request") throws(OpenCodeClientError) -> Data {
    do { return try JSONEncoder().encode(value) }
    catch { throw OpenCodeClientError(message: "The \(name) could not be encoded.") }
  }

  private struct DecodeIdentity: Sendable {
    var requestID: String
    var correlation: NetworkRetry.Correlation
  }

  /// One actual task, including otherwise uninstrumented binary/stream paths.
  /// The diagnostic URL is synthetic and contains only a constant route.
  struct NetworkObservation: Sendable {
    let id: String
    let correlation: NetworkRetry.Correlation
    let request: URLRequest
    let delegate: LabNetworkMetricsRecorder?
    let diagnosticURL: URL
    let recordsAttempt: Bool

    init(
      request: URLRequest, diagnosticPath: String, sendsCorrelation: Bool = true,
      correlation: NetworkRetry.Correlation = NetworkRetry.correlation ?? .init(), recordsAttempt: Bool = true
    ) {
      id = UUID().uuidString
      self.correlation = correlation
      self.recordsAttempt = recordsAttempt
      var request = request
      if sendsCorrelation {
        correlation.identify(&request, requestID: id)
        OpenCodeClient.applyCapabilities(&request)
      }
      if !recordsAttempt { request.setValue(nil, forHTTPHeaderField: "X-OpenCode-Attempt") }
      self.request = request
      diagnosticURL = URL(string: "https://redacted.invalid" + diagnosticPath)!
      delegate = LabMarks.needsNetworkMetrics
        ? LabNetworkMetricsRecorder(requestID: id, diagnosticPath: diagnosticPath, correlation: correlation) : nil
      let inFlight = DiagnosticsNetworkActivity.begin()
      if delegate != nil {
        DiagnosticsRecorder.shared.requestStarted(
          id: id, method: request.httpMethod ?? "GET", url: diagnosticURL, reason: nil,
          correlation: correlation, inFlightRequests: inFlight, recordsAttempt: recordsAttempt
        )
      }
    }

    func received(_ data: Data?, response: URLResponse) {
      guard delegate != nil else { return }
      let http = response as? HTTPURLResponse
      let failed = http.map { !(200..<300).contains($0.statusCode) } ?? true
      DiagnosticsRecorder.shared.requestEnded(
        id: id, method: request.httpMethod ?? "GET", url: diagnosticURL, statusCode: http?.statusCode,
        errorCategory: failed ? http.map { DiagnosticsErrorCategory(status: $0.statusCode) } ?? .transport : nil,
        decodedBytes: data.map { Int64($0.count) }, contentEncoding: http?.value(forHTTPHeaderField: "Content-Encoding"),
        correlation: correlation, failurePhase: failed && http != nil ? .httpStatus : nil, recordsAttempt: recordsAttempt
      )
    }

    func failed(_ error: any Error, response: URLResponse? = nil) {
      guard delegate != nil else { return }
      let status = (response as? HTTPURLResponse)?.statusCode
      let httpFailure = status.map { !(200..<300).contains($0) } ?? false
      let category = httpFailure ? DiagnosticsErrorCategory(status: status!) : DiagnosticsErrorCategory(error)
      DiagnosticsRecorder.shared.requestEnded(
        id: id, method: request.httpMethod ?? "GET", url: diagnosticURL, statusCode: status,
        errorCategory: category, decodedBytes: nil, contentEncoding: nil, correlation: correlation,
        failurePhase: category == .cancelled ? .cancelled : (httpFailure ? .httpStatus : delegate?.failurePhase), recordsAttempt: recordsAttempt
      )
    }

    func end() { DiagnosticsNetworkActivity.end() }
  }

  @TaskLocal private static var decodeContext: DecodeIdentity?

  /// Carries identity alongside bytes, without a global response cache or
  /// guesses based on matching payloads. Pure decode helpers keep their API.
  struct MeasuredResponse: Sendable {
    var data: Data
    var requestID: String
    var correlation: NetworkRetry.Correlation
    var count: Int { data.count }

    func decoding<Value>(_ body: (Data) throws(OpenCodeClientError) -> Value) throws(OpenCodeClientError) -> Value {
      let result: Result<Value, OpenCodeClientError> = OpenCodeClient.$decodeContext.withValue(
        DecodeIdentity(requestID: requestID, correlation: correlation)
      ) {
        do throws(OpenCodeClientError) { return .success(try body(data)) }
        catch { return .failure(error) }
      }
      return try result.get()
    }
  }

  static func decoded<Value: Decodable>(
    _ type: Value.Type = Value.self, from response: MeasuredResponse, describing name: String = "server response"
  ) throws(OpenCodeClientError) -> Value {
    try response.decoding { data throws(OpenCodeClientError) in try decoded(type, from: data, describing: name) }
  }

  static func decodeTranscript(_ response: MeasuredResponse) throws(OpenCodeClientError) -> [OpenCodeTranscriptItem] {
    try response.decoding(decodeTranscript)
  }

  static func decodeTranscriptPage(_ response: MeasuredResponse) throws(OpenCodeClientError) -> OpenCodeTranscriptPage {
    try response.decoding(decodeTranscriptPage)
  }

  static func decodeContextUsage(_ response: MeasuredResponse) throws(OpenCodeClientError) -> OpenCodeContextReading {
    try response.decoding(decodeContextUsage)
  }

  static func assistantReply(
    messagesJSON response: MeasuredResponse, afterMessageID: String, acrossSteers: Bool = false
  ) throws(OpenCodeClientError) -> String? {
    try response.decoding { data throws(OpenCodeClientError) in
      try assistantReply(messagesJSON: data, afterMessageID: afterMessageID, acrossSteers: acrossSteers)
    }
  }

  static func decoded<Value: Decodable>(
    _ type: Value.Type = Value.self,
    from data: Data,
    describing name: String = "server response"
  ) throws(OpenCodeClientError) -> Value {
    let started = ContinuousClock.now
    var failed = true
    defer {
      if let context = decodeContext {
        DiagnosticsRecorder.shared.decoded(
          requestID: context.requestID, correlation: context.correlation,
          milliseconds: (ContinuousClock.now - started).diagnosticsMilliseconds, failed: failed
        )
      }
    }
    do {
      let value = try JSONDecoder().decode(type, from: data)
      failed = false
      return value
    }
    catch { throw OpenCodeClientError(message: "The \(name) does not match the current OpenCode V2 contract.") }
  }

  @concurrent
  static func request<Value: Decodable & Sendable>(
    path: String,
    query: [URLQueryItem] = [],
    method: String = "GET",
    body: Data? = nil,
    timeout: TimeInterval = 10,
    idempotency: RequestIdempotency? = nil,
    retry: RetryPolicy? = nil,
    followsRedirects: Bool = true,
    isConnectionProbe: Bool = false,
    server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> Value {
    let data = try await perform(
      path: path, query: query, method: method, body: body, timeout: timeout,
      idempotency: idempotency, retry: retry, followsRedirects: followsRedirects,
      isConnectionProbe: isConnectionProbe, server: server
    )
    return try decoded(from: data)
  }

  /// Sends one request under the shared retry policy (`NetworkRetry`):
  /// transient failures are sent again with backoff, a non-idempotent
  /// request only when it provably never reached the server. `idempotency`
  /// defaults from the method; POSTs the server dedupes opt in.
  @concurrent
  static func perform(
    path: String,
    query: [URLQueryItem] = [],
    method: String = "GET",
    body: Data? = nil,
    timeout: TimeInterval = 10,
    idempotency: RequestIdempotency? = nil,
    retry: RetryPolicy? = nil,
    followsRedirects: Bool = true,
    longPoll: Bool = false,
    isConnectionProbe: Bool = false,
    server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> MeasuredResponse {
    guard let url = server.endpoint(path: path, query: query) else {
      throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
    }
    let contact = server.persistenceID
    let idempotency = idempotency ?? RequestIdempotency(method: method)
    // Only a read that can be sent again is cut off when the link changes:
    // not a send or a reply (whether it acted would be unknown), not a GET
    // that spends something (a pairing code), not a long poll, and not a
    // probe, which tests the one address it was given.
    let interruptible = method == "GET" && !longPoll && !isConnectionProbe && idempotency == .idempotent
    @Dependency(\.serverLink) var link
    do {
      return try await NetworkRetry.run(
        retry ?? NetworkRetry.currentPolicy,
        idempotency: idempotency,
        label: "\(method) \(loggablePath(path))",
        reachable: { await ServerContact.shared.next(from: contact) }
      ) { _ throws(OpenCodeClientError) in
        // Each attempt goes to whichever address answers now, so a retry
        // follows the server to the address a race just found. A probe
        // tests the one address it was given.
        // Read before routing, so a change while the route is found counts.
        let epoch = link.epoch()
        let target = isConnectionProbe ? server : await link.route(server)
        let url = target.endpoint(path: path, query: query) ?? url
        let sentAt = ContinuousClock.now
        do throws(OpenCodeClientError) {
          return try await performOnce(
            url: url, path: path, method: method, body: body, timeout: timeout,
            followsRedirects: followsRedirects, longPoll: longPoll, isConnectionProbe: isConnectionProbe,
            interruptibleSince: interruptible ? epoch : nil, server: target
          )
        } catch {
          // The address in use didn't answer: the next attempt races again.
          if !isConnectionProbe, let transport = error.transport {
            if transport == .notSent { link.invalidate(server, target.url) } else { link.requestFailed(server, target.url, sentAt) }
          }
          throw error
        }
      }
    } catch {
      var failure = error
      if isConnectionProbe, !Task.isCancelled {
        let addresses = failure.statusCode == nil ? await ConnectionFailureDetail.resolve(url.host() ?? "") : []
        if !Task.isCancelled {
          let detail = ConnectionFailureDetail(url: url, error: failure, addresses: addresses)
          failure.connectionFailures = [detail]
          AppLog.network.notice("Connection probe: \(detail.logSummary)")
        }
      }
      throw failure
    }
  }

  @concurrent
  private static func performOnce(
    url: URL,
    path: String,
    method: String,
    body: Data?,
    timeout: TimeInterval,
    followsRedirects: Bool = true,
    longPoll: Bool = false,
    isConnectionProbe: Bool = false,
    interruptibleSince epoch: ServerLinkEpoch? = nil,
    server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> MeasuredResponse {

    let collectsMetrics = LabMarks.needsNetworkMetrics
    let requestID = UUID().uuidString
    let correlation = NetworkRetry.correlation ?? NetworkRetry.Correlation()
    let started = ContinuousClock.now
    let delegate: LabNetworkMetricsRecorder? = if collectsMetrics {
      LabNetworkMetricsRecorder(requestID: requestID, correlation: correlation, followsRedirects: followsRedirects)
    } else if !followsRedirects {
      LabNetworkMetricsRecorder(requestID: "", correlation: nil, followsRedirects: false)
    } else {
      nil
    }
    @Dependency(\.openCodeTransport) var sessions
    @Dependency(\.serverLink) var link
    // A read hung on a socket the phone has moved away from goes again on
    // fresh pools or the server's new address instead of waiting out its
    // timeout (`perform` decides which requests may be cut off).
    do {
      var request = URLRequest(url: url)
      request.httpMethod = method
      request.timeoutInterval = timeout
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      if let body {
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      }
      server.authorize(&request)
      Self.applyCapabilities(&request)

      correlation.identify(&request, requestID: requestID)

      let (data, response): (Data, URLResponse)
      let inFlight = DiagnosticsNetworkActivity.begin()
      defer { DiagnosticsNetworkActivity.end() }
      if collectsMetrics {
        DiagnosticsRecorder.shared.requestStarted(id: requestID, method: method, url: url, reason: path, correlation: correlation, inFlightRequests: inFlight)
      }
      let send: @Sendable () async throws -> (Data, URLResponse) = { [request] in
        if collectsMetrics {
          return try await (longPoll ? sessions.longPoll : sessions.measuredRequest).data(for: request, delegate: delegate)
        } else if let delegate {
          return try await (longPoll ? sessions.longPoll : sessions.request).data(for: request, delegate: delegate)
        } else {
          return try await (longPoll ? sessions.longPoll : sessions.request).data(for: request)
        }
      }
      (data, response) = if let epoch {
        try await untilLinkChanges(since: epoch, server: server, link: link, send)
      } else {
        try await send()
      }
      let http = response as? HTTPURLResponse
      let status = http?.statusCode
      let failureCategory: DiagnosticsErrorCategory? = switch status {
      case nil: .transport
      case let status? where !(200..<300).contains(status): DiagnosticsErrorCategory(status: status)
      default: nil
      }
      if collectsMetrics {
        DiagnosticsRecorder.shared.requestEnded(
          id: requestID, method: method, url: url, statusCode: status,
          errorCategory: failureCategory, decodedBytes: Int64(data.count),
          contentEncoding: http?.value(forHTTPHeaderField: "Content-Encoding"),
          correlation: correlation,
          failurePhase: failureCategory == nil ? nil : (status == nil ? nil : .httpStatus)
        )
      }
      guard let status else {
        AppLog.network.error("\(method) \(loggablePath(path)): no HTTP response after \((ContinuousClock.now - started).logSummary)")
        throw OpenCodeClientError(message: "The server returned an invalid response.")
      }
      if failureCategory != nil {
        let locationMissing = OpenCodeClientError.isLocationMissing(status: status, body: data)
        AppLog.network.notice("\(method) \(loggablePath(path)): HTTP \(status)\(locationMissing ? " (location missing)" : "") after \((ContinuousClock.now - started).logSummary)")
        throw OpenCodeClientError(
          message: status == 401 ? "The server rejected these credentials."
            : locationMissing ? OpenCodeClientError.folderGoneMessage
            : "The server returned HTTP \(status).",
          statusCode: status,
          retryAfter: OpenCodeClientError.retryAfter(http?.value(forHTTPHeaderField: "Retry-After"))
        )
      }
      ServerContact.shared.heard(from: server.persistenceID, at: response.url)
      link.noteAnswer(isConnectionProbe ? nil : server.persistenceID)
      return MeasuredResponse(data: data, requestID: requestID, correlation: correlation)
    } catch let error as OpenCodeClientError {
      throw error
    } catch {
      if collectsMetrics {
        DiagnosticsRecorder.shared.requestEnded(
          id: requestID, method: method, url: url, statusCode: nil,
          errorCategory: DiagnosticsErrorCategory(error), decodedBytes: nil, contentEncoding: nil,
          correlation: correlation,
          failurePhase: DiagnosticsErrorCategory(error) == .cancelled ? .cancelled : delegate?.failurePhase
        )
      }
      let interrupted = error is LinkChanged && !Task.isCancelled
      let transport = interrupted ? TransportFailure.interrupted : TransportFailure(error, requestURL: url, contact: .shared)
      if transport == .timedOut, !longPoll, !isConnectionProbe, !NetworkRetry.environment.isOffline() { link.noteTimeout() }
      if interrupted {
        AppLog.network.notice("\(method) \(loggablePath(path)): interrupted by a route or pool change after \((ContinuousClock.now - started).logSummary)")
      } else if !Task.isCancelled {
        AppLog.network.notice("\(method) \(loggablePath(path)): \(Self.logDescription(error)) → \(transport?.rawValue ?? "not retryable") after \((ContinuousClock.now - started).logSummary)")
      }
      // Cancellation (and failures sending again can't fix) carry no
      // transport, so no loop retries them.
      var failure = transport.map(OpenCodeClientError.unreachable)
        ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
      let nsError = error as NSError
      failure.urlErrorCode = nsError.domain == NSURLErrorDomain ? nsError.code : nil
      throw failure
    }
  }

  private struct LinkChanged: Error {}

  /// `work`, unless the connection pools are reset or `server` moves to
  /// another address after `start` (read before the address was chosen):
  /// then it's cancelled and `LinkChanged` thrown.
  @concurrent
  static func untilLinkChanges<T: Sendable>(
    since start: ServerLinkEpoch,
    server: OpenCodeServer,
    link: ServerLinkClient,
    _ work: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask { try await work() }
      group.addTask {
        var seen = start.changes
        while true {
          // Checked before waiting too: a change may already have landed.
          let now = link.epoch()
          if now.pools != start.pools || link.resolve(server).url != server.url { throw LinkChanged() }
          seen = now.changes
          await link.changed(seen)
          try Task.checkCancellation()
        }
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else { throw CancellationError() }
      return first
    }
  }

  /// Advertises `X-OpenCode-Capabilities: experimental-media-uri`; the server
  /// decides whether to answer with media references or inline data.
  nonisolated static func applyCapabilities(_ request: inout URLRequest) {
    let capability = OpenCodeMediaReference.capability
    if let existing = request.value(forHTTPHeaderField: "X-OpenCode-Capabilities")?.trimmingCharacters(in: .whitespacesAndNewlines),
       !existing.isEmpty {
      let values = existing.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      guard !values.contains(capability) else { return }
      request.setValue((values + [capability]).joined(separator: ", "), forHTTPHeaderField: "X-OpenCode-Capabilities")
    } else {
      request.setValue(capability, forHTTPHeaderField: "X-OpenCode-Capabilities")
    }
  }

  /// A route as the log shows it: IDs stay, a pairing code doesn't.
  nonisolated static func loggablePath(_ path: String) -> String {
    path.hasPrefix("/auth/") ? "/auth/…" : path
  }

  /// An error's domain and code, and its underlying error's: never its
  /// description, which can carry the URL.
  nonisolated static func logDescription(_ error: any Error) -> String {
    if error is CancellationError { return "cancelled" }
    let error = error as NSError
    let domain = error.domain == NSURLErrorDomain ? "URLError" : error.domain
    var description = "\(domain) \(error.code)"
    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
      description += " (\(underlying.domain) \(underlying.code))"
    }
    return description
  }
}
