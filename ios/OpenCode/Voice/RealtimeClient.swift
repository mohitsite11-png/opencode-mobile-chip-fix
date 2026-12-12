import Dependencies
import Foundation

nonisolated struct RealtimePreflightClient: Sendable {
  var verify: @Sendable (_ apiKey: String, _ model: String) async throws -> Void
}

nonisolated enum RealtimePreflightError: Error, Equatable, LocalizedError {
  case rejectedAPIKey
  case noConnection
  case service(String)

  var errorDescription: String? {
    switch self {
    case .rejectedAPIKey: "OpenAI rejected the API key."
    case .noConnection: "No connection."
    case let .service(message): message
    }
  }

  static func response(statusCode: Int, data: Data) -> Self {
    if statusCode == 401 { return .rejectedAPIKey }
    if let payload = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data),
       !payload.error.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return .service(payload.error.message)
    }
    return .service("OpenAI couldn’t verify this key (HTTP \(statusCode)).")
  }

  static func transport(_ error: any Error) -> Self {
    error is URLError ? .noConnection : .service(error.localizedDescription)
  }

  private struct OpenAIErrorEnvelope: Decodable {
    struct Payload: Decodable { var message: String }
    var error: Payload
  }
}

nonisolated extension RealtimePreflightClient: DependencyKey {
  static var liveValue: Self {
#if DEBUG
    if VoiceLabDemo.isEnabled || VoiceLabDemo.hasStandInServer { return VoiceLabDemo.preflight }
#endif
    return network
  }

  private static let network = Self(verify: { apiKey, model in
    if model == VoiceEngine.grok.modelID { return try await verifyXAI(apiKey: apiKey) }
    guard let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
          let url = URL(string: "https://api.openai.com/v1/models/\(encodedModel)")
    else { throw RealtimePreflightError.service("The voice model address is invalid.") }
    let (data, http) = try await fetchPreflight(url: url, apiKey: apiKey, provider: "OpenAI")
    guard (200..<300).contains(http.statusCode) else {
      throw RealtimePreflightError.response(statusCode: http.statusCode, data: data)
    }
  })

  static let testValue = Self(verify: { _, _ in })

  /// xAI lists no voice models, so this checks the key itself: `GET /v1/api-key`
  /// answers for any working key, with flags for a blocked or disabled one.
  private static func verifyXAI(apiKey: String) async throws {
    let (data, http) = try await fetchPreflight(
      url: URL(string: "https://api.x.ai/v1/api-key")!,
      apiKey: apiKey,
      provider: "xAI"
    )
    try RealtimePreflightError.checkXAI(statusCode: http.statusCode, data: data)
  }

  private static func fetchPreflight(url: URL, apiKey: String, provider: String) async throws -> (Data, HTTPURLResponse) {
    var request = URLRequest(url: url)
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 15
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await URLSession.shared.data(for: request)
    } catch {
      throw RealtimePreflightError.transport(error)
    }
    guard let http = response as? HTTPURLResponse else {
      throw RealtimePreflightError.service("\(provider) returned an invalid response.")
    }
    return (data, http)
  }
}

nonisolated extension RealtimePreflightError {
  /// xAI answers a bad key with 400 `invalid-argument` (“Incorrect API key
  /// provided”), not 401.
  static func checkXAI(statusCode: Int, data: Data) throws {
    struct KeyInfo: Decodable {
      var team_blocked: Bool?
      var api_key_blocked: Bool?
      var api_key_disabled: Bool?
    }
    struct Failure: Decodable {
      var error: String?
    }
    guard (200..<300).contains(statusCode) else {
      let failure = try? JSONDecoder().decode(Failure.self, from: data)
      if [400, 401, 403].contains(statusCode), failure?.error?.localizedCaseInsensitiveContains("api key") == true {
        throw Self.service("xAI rejected the API key.")
      }
      if let message = failure?.error?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
        throw Self.service(message)
      }
      throw Self.service("xAI couldn’t verify this key (HTTP \(statusCode)).")
    }
    let info = try? JSONDecoder().decode(KeyInfo.self, from: data)
    if info?.api_key_disabled == true { throw Self.service("This xAI API key is disabled.") }
    if info?.api_key_blocked == true || info?.team_blocked == true { throw Self.service("This xAI API key is blocked.") }
  }
}

nonisolated extension DependencyValues {
  var realtimePreflight: RealtimePreflightClient {
    get { self[RealtimePreflightClient.self] }
    set { self[RealtimePreflightClient.self] = newValue }
  }
}

/// One open Realtime WebSocket. Commands are encoded here; events are decoded
/// here; nothing above this layer sees JSON or base64.
nonisolated struct RealtimeConnection: Sendable {
  var events: AsyncThrowingStream<RealtimeServerEvent, any Error>
  var send: @Sendable (RealtimeCommand) async throws -> Void
  var close: @Sendable () async -> Void
}

nonisolated struct RealtimeClient: Sendable {
  var connect: @Sendable (_ apiKey: String, _ config: RealtimeSessionConfig) async throws -> RealtimeConnection
}

nonisolated extension RealtimeClient: DependencyKey {
  /// WebRTC first (`RealtimeRTC`); a WebSocket when WebRTC can't get
  /// through (see `LiveTransportChoice`). Grok Voice is WebSocket only: its
  /// WebRTC isn't OpenAI's `/v1/realtime/calls`.
  static let liveValue = Self(connect: { apiKey, config in
    if config.engine == .grok { return try await RealtimeSocket(apiKey: apiKey, config: config).open() }
    @Dependency(\.liveTransportChoice) var transportChoice
    return try await transportChoice.connect(
      webRTC: { try await RealtimeRTC.connect(apiKey: apiKey, config: config) },
      webSocket: { try await RealtimeSocket(apiKey: apiKey, config: config).open() }
    )
  })

  static let testValue = Self(connect: { _, _ in
    RealtimeConnection(events: .finished(), send: { _ in }, close: {})
  })
}

nonisolated extension DependencyValues {
  var realtime: RealtimeClient {
    get { self[RealtimeClient.self] }
    set { self[RealtimeClient.self] = newValue }
  }
}

/// What a failed or closed Realtime socket reported, for diagnostics: the
/// error's domain and code (and the network error under it), and the
/// WebSocket close code and reason when the service sent them.
nonisolated struct RealtimeTransportDiagnostic: Equatable, Sendable {
  var domain: String
  var code: Int
  var closeCode: Int
  var underlyingDomain: String?
  var underlyingCode: Int?
  var closeReason: String?

  init(
    domain: String,
    code: Int,
    closeCode: Int = URLSessionWebSocketTask.CloseCode.invalid.rawValue,
    underlyingDomain: String? = nil,
    underlyingCode: Int? = nil,
    closeReason: String? = nil
  ) {
    self.domain = domain
    self.code = code
    self.closeCode = closeCode
    self.underlyingDomain = underlyingDomain
    self.underlyingCode = underlyingCode
    let trimmed = closeReason?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.closeReason = trimmed?.isEmpty == false ? trimmed : nil
  }

  init(error: any Error, closeCode: URLSessionWebSocketTask.CloseCode = .invalid, closeReason: String? = nil) {
    switch error as? RealtimeClientError {
    case let .sessionEnded(diagnostic), let .transportLost(diagnostic):
      self = diagnostic
      return
    default:
      break
    }
    let error = error as NSError
    let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
    self.init(
      domain: error.domain,
      code: error.code,
      closeCode: closeCode.rawValue,
      underlyingDomain: underlying?.domain,
      underlyingCode: underlying?.code,
      closeReason: closeReason
    )
  }

  /// The error's own category, or the network error's under a generic one.
  var errorCategory: DiagnosticsErrorCategory {
    let category = DiagnosticsErrorCategory(NSError(domain: domain, code: code))
    guard category == .transport, let underlyingDomain, let underlyingCode else { return category }
    return DiagnosticsErrorCategory(NSError(domain: underlyingDomain, code: underlyingCode))
  }

  /// For the app log: codes only, never the close reason, which is the
  /// service's own text.
  var logSummary: String {
    var parts = ["domain=\(domain)", "code=\(code)", "closeCode=\(closeCode)"]
    if let underlyingDomain, let underlyingCode {
      parts.append("underlying=\(underlyingDomain):\(underlyingCode)")
    }
    return parts.joined(separator: " ")
  }

  var summary: String {
    var parts = ["domain=\(domain)", "code=\(code)", "closeCode=\(closeCode)"]
    if let underlyingDomain, let underlyingCode {
      parts.append("underlying=\(underlyingDomain):\(underlyingCode)")
    }
    if let closeReason {
      parts.append("closeReason=\(closeReason)")
    }
    return parts.joined(separator: " ")
  }
}

nonisolated enum RealtimeClientError: Error, LocalizedError {
  case invalidURL
  case closed(String)
  /// The service ended the session: its time limit, or a going-away close.
  case sessionEnded(RealtimeTransportDiagnostic)
  /// The socket failed or closed under the call.
  case transportLost(RealtimeTransportDiagnostic)
  /// Reconnecting failed; the call is over.
  case dropped

  var errorDescription: String? {
    switch self {
    case .invalidURL: "The voice service address is invalid."
    case let .closed(reason): reason
    case .transportLost: "The voice connection was lost."
    case .sessionEnded, .dropped: "Call ended"
    }
  }
}

private actor RealtimeSocket {
  private let apiKey: String
  private let config: RealtimeSessionConfig
  private var task: URLSessionWebSocketTask?
  private var session: URLSession?

  init(apiKey: String, config: RealtimeSessionConfig) {
    self.apiKey = apiKey
    self.config = config
  }

  func open() async throws -> RealtimeConnection {
    let targetURL: URL
    let bearerToken: String
    if let server = config.serverVoice {
      @Dependency(\.serverVoice) var serverVoice
      let transport: ServerVoiceTransportResponse
      do {
        transport = try await serverVoice.createSession(
          server,
          ServerVoiceSessionRequest(
            model: config.model,
            session: config.sessionPayload(includeAudioFormat: true),
            transport: .websocket
          )
        )
      } catch {
        throw RealtimeClientError.closed(error.localizedDescription)
      }
      guard case let .websocket(urlString, token, _) = transport,
            let resolvedURL = URL(string: urlString)
      else {
        throw RealtimeClientError.invalidURL
      }
      targetURL = resolvedURL
      bearerToken = token
    } else {
#if DEBUG
      let url = VoiceLabDemo.realtimeURL.map { lab in
        var components = URLComponents(url: lab, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "model", value: config.model)]
        return components?.url
      } ?? config.webSocketURL
#else
      let url = config.webSocketURL
#endif
      guard let url else { throw RealtimeClientError.invalidURL }
      targetURL = url
      bearerToken = apiKey
    }

    let (session, task) = URLSession.openVoiceWebSocket(url: targetURL, apiKey: bearerToken)
    self.session = session
    self.task = task

    do {
      try await task.sendVoiceHandshake(session: session, named: "realtime.session_update") {
        try await self.send(.sessionUpdate(self.config))
      }
    } catch {
      self.task = nil
      self.session = nil
      throw error
    }

    let events = task.voiceEventStream { [try RealtimeServerEvent.decode($0)] }

    // The connection owns the socket; the coordinator drops the connection on finish.
    return RealtimeConnection(
      events: events,
      send: { command in try await self.send(command) },
      close: { await self.close() }
    )
  }

  private func send(_ command: RealtimeCommand) async throws {
    guard let task else { throw RealtimeClientError.closed("The voice connection is closed.") }
    // Real-time audio must not pile up behind a stalled socket.
    if case .appendAudio = command, task.state != .running { return }
    try await task.sendUTF8(try command.encoded())
  }

  private func close() {
    session?.closeVoiceWebSocket(task)
    task = nil
    session = nil
  }
}

nonisolated extension URLSession {
  static func openVoiceWebSocket(url: URL, apiKey: String? = nil) -> (URLSession, URLSessionWebSocketTask) {
    var request = URLRequest(url: url)
    if let apiKey {
      request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    let configuration = URLSessionConfiguration.default
    // Offline, fail at once so the call's backoff (and Call Ended) runs on time.
    configuration.waitsForConnectivity = false
    let session = URLSession(configuration: configuration)
    let task = session.webSocketTask(with: request)
    task.maximumMessageSize = 8 * 1024 * 1024
    task.resume()
    return (session, task)
  }

  func closeVoiceWebSocket(_ task: URLSessionWebSocketTask?) {
    task?.cancel(with: .normalClosure, reason: nil)
    invalidateAndCancel()
  }
}

nonisolated extension URLSessionWebSocketTask {
  func sendUTF8(_ data: Data) async throws {
    try await send(.string(String(decoding: data, as: UTF8.self)))
  }

  func sendVoiceHandshake(
    session: URLSession,
    named name: StaticString,
    operation: @Sendable () async throws -> Void
  ) async throws {
    do {
      try await withTaskCancellationHandler {
        try await operation()
      } onCancel: {
        session.closeVoiceWebSocket(self)
      }
    } catch {
      VoiceControlSend.recordFailure(name, error: error)
      session.closeVoiceWebSocket(self)
      throw error
    }
  }

  func voiceEventStream<Event: Sendable>(
    decode: @escaping @Sendable (Data) async throws -> [Event],
    onError: (@Sendable () async -> Void)? = nil
  ) -> AsyncThrowingStream<Event, any Error> {
    AsyncThrowingStream { continuation in
      let receiver = Task {
        do {
          while !Task.isCancelled {
            guard let data = try await self.receive().utf8Data else { continue }
            for event in try await decode(data) {
              continuation.yield(event)
            }
          }
          continuation.finish()
        } catch {
          await onError?()
          continuation.finish(throwing: RealtimeClientError.from(error: error, task: self))
        }
      }
      continuation.onTermination = { _ in receiver.cancel() }
    }
  }
}

nonisolated extension URLSessionWebSocketTask.Message {
  var utf8Data: Data? {
    switch self {
    case let .data(payload): payload
    case let .string(text): Data(text.utf8)
    @unknown default: nil
    }
  }
}

nonisolated extension RealtimeClientError {
  static func from(error: any Error, task: URLSessionWebSocketTask) -> Self {
    let diagnostic = RealtimeTransportDiagnostic(
      error: error,
      closeCode: task.closeCode,
      closeReason: task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
    )
    // 1001: the service is going away (its time limit or a restart), not a network failure.
    return task.closeCode == .goingAway ? .sessionEnded(diagnostic) : .transportLost(diagnostic)
  }
}
