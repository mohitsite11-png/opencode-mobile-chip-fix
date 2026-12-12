import Dependencies
import Foundation
import Sharing

/// Which voice provider new calls use when a server brokers them.
nonisolated enum ServerVoiceProvider: String, CaseIterable, Codable, Equatable, Hashable, Sendable, Identifiable {
  case openAI = "openai"
  case geminiLive = "gemini-live"

  var id: Self { self }

  var title: String {
    switch self {
    case .openAI: "OpenAI"
    case .geminiLive: "Gemini Live"
    }
  }
}

/// Whether the connected OpenCode server offers `POST /api/experimental/voice/session`.
nonisolated enum ServerVoiceSupport: Equatable, Sendable {
  case unknown
  case checking
  case supported
  case unsupported
}

/// Request body for `POST /api/experimental/voice/session`.
nonisolated struct ServerVoiceSessionRequest: Equatable, Sendable, Encodable {
  var model: String
  var session: RealtimeJSON?
  var transport: ServerVoiceTransportRequest

  enum CodingKeys: String, CodingKey {
    case model
    case session
    case transport
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(model, forKey: .model)
    if let session {
      try container.encode(session, forKey: .session)
    }
    try container.encode(transport, forKey: .transport)
  }
}

/// Transport negotiation input for `POST /api/experimental/voice/session`.
nonisolated enum ServerVoiceTransportRequest: Equatable, Sendable, Encodable {
  case webrtc(sdp: String, dcid: Int?)
  case websocket

  private enum CodingKeys: String, CodingKey {
    case type
    case sdp
    case dcid
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case let .webrtc(sdp, dcid):
      try container.encode("webrtc", forKey: .type)
      try container.encode(sdp, forKey: .sdp)
      if let dcid {
        try container.encode(dcid, forKey: .dcid)
      }
    case .websocket:
      try container.encode("websocket", forKey: .type)
    }
  }
}

/// Transport negotiation output from `POST /api/experimental/voice/session`.
nonisolated enum ServerVoiceTransportResponse: Equatable, Sendable, Decodable {
  case webrtc(sdp: String)
  case websocket(url: String, token: String, expiresAt: Int64?)

  private enum CodingKeys: String, CodingKey {
    case type
    case sdp
    case url
    case token
    case expiresAt
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let type = try container.decode(String.self, forKey: .type)
    switch type {
    case "webrtc":
      let sdp = try container.decode(String.self, forKey: .sdp)
      self = .webrtc(sdp: sdp)
    case "websocket":
      let url = try container.decode(String.self, forKey: .url)
      let token = try container.decode(String.self, forKey: .token)
      let expiresAt = try container.decodeIfPresent(Int64.self, forKey: .expiresAt)
      self = .websocket(url: url, token: token, expiresAt: expiresAt)
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .type,
        in: container,
        debugDescription: "Unknown voice transport type: \(type)"
      )
    }
  }
}

nonisolated struct ServerVoiceSessionEnvelope: Equatable, Sendable, Decodable {
  struct Payload: Equatable, Sendable, Decodable {
    var transport: ServerVoiceTransportResponse
  }
  var data: Payload
}

/// One model `GET /api/experimental/voice/models` lists. `available` means
/// the server holds a key for it; `provider` is who runs it ("openai",
/// "opencode" for OpenCode-hosted, "xai", "google").
nonisolated struct ServerVoiceModel: Equatable, Sendable, Decodable {
  var model: String
  var provider: String?
  var available: Bool
}

/// `GET /api/experimental/voice/models`: the voice models a server knows, and
/// which it holds a key for.
nonisolated enum ServerVoiceModels {
  static let routePath = "/api/experimental/voice/models"
  /// A call that asks before it starts waits this long at most (one try).
  static let timeout: TimeInterval = 5

  struct Envelope: Decodable {
    struct Payload: Decodable { var models: [ServerVoiceModel] }
    var data: Payload
  }

  /// Whether a server listing `models` starts `call` through its OpenCode
  /// Console connection, which bills that connection's workspace.
  static func hostedByOpenCode(_ call: VoiceRoute.Server, in models: [ServerVoiceModel]) -> Bool {
    models.contains { $0.available && $0.provider == "opencode" && brokered($0.model) == call }
  }

  /// Whether a server listing `models` holds a key for `call`.
  static func offers(_ call: VoiceRoute.Server, in models: [ServerVoiceModel]) -> Bool {
    models.contains { $0.available && brokered($0.model) == call }
  }

  /// The call a server's model brokers, by family, as the server resolves a
  /// model it's asked for: any `gpt-live-…` (`gpt-live-1`, `gpt-live-1.1`) for GPT-Live.
  private static func brokered(_ model: String) -> VoiceRoute.Server? {
    if model.hasPrefix("gpt-live") { return .openAI(.gptLive) }
    if model.hasPrefix("gpt-realtime") { return .openAI(.realtime) }
    if model.hasPrefix("gemini-"), model.contains("live") { return .geminiLive }
    return nil
  }
}

/// Settings › Voice › Voice Provider: where Server Voice calls go. Stored
/// without addresses: a saved server by `VoiceDelegatorWorkspace.serverID`.
nonisolated enum VoiceServerChoice: RawRepresentable, Hashable, Sendable {
  /// The first provider that can place the call (`VoicePick.resolve`). The
  /// default, and what earlier builds' “connected server” reads as: it
  /// already moved to the phone's key when the server couldn't.
  case automatic
  /// Read only: an earlier pin of “whichever server is connected”.
  /// `pinningConnected(to:)` turns it into that server's own pin, so a
  /// pick never follows a server switch.
  case connected
  /// None: calls use this iPhone's own OpenAI or xAI key.
  case phone
  case saved(serverID: String)

  init(rawValue: String) {
    switch rawValue {
    case "": self = .automatic
    case "connected": self = .connected
    case "phone": self = .phone
    default: self = .saved(serverID: rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .automatic: ""
    case .connected: "connected"
    case .phone: "phone"
    case let .saved(serverID): serverID
    }
  }

  init(_ server: OpenCodeServer) {
    self = .saved(serverID: VoiceDelegatorWorkspace.serverID(server))
  }

  /// A legacy `.connected` pin as the server connected now; any other
  /// choice as it is.
  func pinningConnected(to server: OpenCodeServer?) -> Self {
    guard self == .connected, let server else { return self }
    return Self(server)
  }

  /// The saved server this choice names, if it's still saved.
  func savedServer(in servers: [OpenCodeServer]) -> OpenCodeServer? {
    guard case let .saved(serverID) = self else { return nil }
    return servers.first { VoiceDelegatorWorkspace.serverID($0) == serverID }
  }
}

extension SharedKey where Self == AppStorageKey<VoiceServerChoice>.Default {
  /// Settings › Voice › Voice Provider. Automatic by default.
  nonisolated static var voiceServerChoice: Self {
    Self[.appStorage("voice-server"), default: .automatic]
  }
}

nonisolated enum ServerVoiceError: Error, Equatable, LocalizedError, Sendable {
  case unsupportedRoute
  case invalidServerURL
  case rejected(status: Int, message: String)
  case invalidResponse

  static let unsupportedServerNotice = "This server needs a newer OpenCode for voice calls"
  /// A call that didn't start because the server's voice models list no key for it.
  static let missingKeyNotice = "This server doesn’t have a key for voice calls"

  var errorDescription: String? {
    switch self {
    case .unsupportedRoute:
      Self.unsupportedServerNotice
    case .invalidServerURL:
      "Couldn’t start voice: Enter a valid HTTP or HTTPS server URL."
    case let .rejected(_, message):
      message
    case .invalidResponse:
      "Couldn’t start voice: The server returned an invalid response."
    }
  }

  static func fromHTTPResponse(statusCode: Int, data: Data) -> Self {
    if statusCode == 404 {
      return .unsupportedRoute
    }
    let extracted = extractServerMessage(from: data)
    return .rejected(
      status: statusCode,
      message: formattedMessage(serverMessage: extracted, statusCode: statusCode)
    )
  }

  static func formattedMessage(serverMessage: String?, statusCode: Int) -> String {
    guard let raw = serverMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty
    else {
      return "Couldn’t start voice (HTTP \(statusCode))."
    }
    let normalized = raw.replacingOccurrences(of: "'", with: "’")
    if normalized.hasPrefix("Couldn’t start voice") {
      return normalized
    }
    return "Couldn’t start voice: \(normalized)"
  }

  static func extractServerMessage(from data: Data) -> String? {
    guard !data.isEmpty else { return nil }
    if let json = try? JSONDecoder().decode(RealtimeJSON.self, from: data) {
      if let message = extractMessage(from: json) {
        return message
      }
    }
    if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
       !text.isEmpty,
       !text.hasPrefix("<") {
      return text
    }
    return nil
  }

  private static func extractMessage(from json: RealtimeJSON) -> String? {
    switch json {
    case let .string(text):
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    case let .object(dict):
      for key in ["message", "detail", "reason"] {
        if let value = dict[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
          return value
        }
      }
      for key in ["error", "data"] {
        if let nested = dict[key], let value = extractMessage(from: nested) {
          return value
        }
      }
      return nil
    default:
      return nil
    }
  }
}

nonisolated enum ServerVoiceSupportDetector {
  static let routePath = "/api/experimental/voice/session"

  /// Parses an OpenAPI 3 document to determine whether `POST /api/experimental/voice/session` is supported.
  static func support(openAPIJSON data: Data) -> ServerVoiceSupport {
    guard let root = try? JSONDecoder().decode(RealtimeJSON.self, from: data),
          case let .object(top) = root,
          case let .object(paths)? = top["paths"]
    else {
      return .unknown
    }
    if case let .object(operations)? = paths[routePath], operations["post"] != nil {
      return .supported
    }
    return .unsupported
  }
}

nonisolated struct ServerVoiceClient: Sendable {
  var checkSupport: @Sendable (_ server: OpenCodeServer) async -> ServerVoiceSupport
  /// The voice models the server lists: empty from a server without the list
  /// (a 404), nil when it doesn't answer or answers otherwise.
  var models: @Sendable (_ server: OpenCodeServer) async -> [ServerVoiceModel]?
  var createSession: @Sendable (_ server: OpenCodeServer, _ request: ServerVoiceSessionRequest) async throws -> ServerVoiceTransportResponse
}

nonisolated extension ServerVoiceClient: DependencyKey {
  private static func makeRequest(
    server: OpenCodeServer,
    path: String,
    method: String = "GET",
    timeout: TimeInterval = 10,
    body: Data? = nil
  ) -> URLRequest? {
    @Dependency(\.serverLink) var link
    guard let url = link.resolve(server).endpoint(path: path) else { return nil }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.timeoutInterval = timeout
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = body
    }
    server.authorize(&request)
    return request
  }

  static let liveValue = Self(
    checkSupport: { server in
      guard let request = makeRequest(server: server, path: "/openapi.json") else { return .unknown }
      @Dependency(\.openCodeTransport) var transport
      do {
        let (data, response) = try await transport.request.data(for: request)
        guard let http = response as? HTTPURLResponse else {
          return .unknown
        }
        if http.statusCode == 404 {
          return .unsupported
        }
        guard (200..<300).contains(http.statusCode) else {
          return .unknown
        }
        return ServerVoiceSupportDetector.support(openAPIJSON: data)
      } catch {
        return .unknown
      }
    },
    models: { server in
      guard let request = makeRequest(server: server, path: ServerVoiceModels.routePath, timeout: ServerVoiceModels.timeout) else { return nil }
      @Dependency(\.openCodeTransport) var transport
      guard let (data, response) = try? await transport.request.data(for: request),
            let http = response as? HTTPURLResponse
      else { return nil }
      // No models list (a server that predates it): it can't say, never “no key”.
      if http.statusCode == 404 { return [] }
      guard (200..<300).contains(http.statusCode) else { return nil }
      return try? JSONDecoder().decode(ServerVoiceModels.Envelope.self, from: data).data.models
    },
    createSession: { server, sessionRequest in
      let body = try JSONEncoder().encode(sessionRequest)
      guard let request = makeRequest(
        server: server,
        path: ServerVoiceSupportDetector.routePath,
        method: "POST",
        timeout: 15,
        body: body
      ) else {
        throw ServerVoiceError.invalidServerURL
      }
      @Dependency(\.openCodeTransport) var transport
      let data: Data
      let response: URLResponse
      do {
        (data, response) = try await transport.request.data(for: request)
      } catch {
        throw ServerVoiceError.rejected(
          status: 0,
          message: ServerVoiceError.formattedMessage(serverMessage: error.localizedDescription, statusCode: 0)
        )
      }
      guard let http = response as? HTTPURLResponse else {
        throw ServerVoiceError.invalidResponse
      }
      guard (200..<300).contains(http.statusCode) else {
        AppLog.voice.notice("Server voice session HTTP \(http.statusCode)")
        throw ServerVoiceError.fromHTTPResponse(statusCode: http.statusCode, data: data)
      }
      do {
        return try JSONDecoder().decode(ServerVoiceSessionEnvelope.self, from: data).data.transport
      } catch {
        throw ServerVoiceError.invalidResponse
      }
    }
  )

  static let testValue = Self(
    checkSupport: { _ in .unknown },
    models: { _ in nil },
    createSession: { _, _ in
      throw ServerVoiceError.unsupportedRoute
    }
  )
}

nonisolated extension DependencyValues {
  var serverVoice: ServerVoiceClient {
    get { self[ServerVoiceClient.self] }
    set { self[ServerVoiceClient.self] = newValue }
  }
}
