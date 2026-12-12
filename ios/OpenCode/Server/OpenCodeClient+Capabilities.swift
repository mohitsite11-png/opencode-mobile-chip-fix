import Foundation

/// An MCP server from `GET /api/mcp` and its connection status.
nonisolated struct OpenCodeMCPServer: Equatable, Identifiable, Sendable {
  enum Status: Equatable, Sendable {
    case connected
    case pending
    case disabled
    case failed(String)
    case needsAuth(String)
    case unknown(String)
  }

  var name: String
  var status: Status
  var integrationID: String?

  var id: String { name }
}

/// A sign-in the server holds for a provider (`GET /api/integration`),
/// such as an OAuth subscription or an API key.
nonisolated struct OpenCodeAccount: Equatable, Identifiable, Sendable {
  enum Method: String, Equatable, Sendable {
    case oauth, key, external, environment
  }

  var integrationID: String
  var provider: String
  /// The credential's label (a Console workspace, or “default”), or the
  /// environment variable's name.
  var label: String
  var method: Method

  var id: String { "\(integrationID)|\(method.rawValue)|\(label)" }
}

/// A sign-in attempt from `POST /api/integration/{id}/connect/oauth`: open
/// `url`; in `code` mode the page shows a code to paste back.
nonisolated struct OpenCodeOAuthAttempt: Equatable, Sendable {
  enum Mode: String, Equatable, Sendable { case auto, code }
  var attemptID: String
  var url: URL
  var instructions: String
  var mode: Mode
}

nonisolated enum OpenCodeOAuthStatus: Equatable, Sendable {
  case pending, complete, expired
  case failed(String)
}

/// What the server can do beyond sessions: its MCP servers, skills, and
/// provider sign-ins, read once for the server's own location.
nonisolated struct OpenCodeServerCapabilities: Equatable, Sendable {
  var location: String?
  var mcpServers: [OpenCodeMCPServer]
  var skills: [OpenCodeAutocompleteSkill]
  var accounts: [OpenCodeAccount]
}

nonisolated extension OpenCodeClient {
  struct LocatedPayload<Value: Decodable & Sendable>: Decodable, Sendable {
    struct Location: Decodable, Sendable { var directory: String? }
    var location: Location?
    var data: Value
  }

  struct MCPServerPayload: Decodable, Sendable {
    struct Status: Decodable, Sendable {
      var status: String
      var error: String?
    }
    var name: String
    var status: Status
    var integrationID: String?

    var server: OpenCodeMCPServer {
      let error = status.error ?? ""
      let mapped: OpenCodeMCPServer.Status = switch status.status {
      case "connected": .connected
      case "pending": .pending
      case "disabled": .disabled
      case "failed": .failed(error)
      case "needs_auth": .needsAuth(error)
      default: .unknown(status.status)
      }
      return OpenCodeMCPServer(name: name, status: mapped, integrationID: integrationID)
    }
  }

  struct IntegrationPayload: Decodable, Sendable {
    struct Connection: Decodable, Sendable {
      var type: String
      var label: String?
      var method: String?
      var name: String?
    }
    var id: String
    var name: String
    var connections: [Connection]

    var accounts: [OpenCodeAccount] {
      connections.compactMap { connection in
        switch connection.type {
        case "credential":
          guard let method = connection.method.flatMap(OpenCodeAccount.Method.init(rawValue:)) else { return nil }
          return OpenCodeAccount(integrationID: id, provider: name, label: connection.label ?? "", method: method)
        case "env":
          return OpenCodeAccount(integrationID: id, provider: name, label: connection.name ?? "", method: .environment)
        default:
          return nil
        }
      }
    }
  }

  struct OAuthMethodPayload: Decodable, Sendable {
    var id: String?
    var type: String
  }

  struct IntegrationMethodsPayload: Decodable, Sendable {
    var methods: [OAuthMethodPayload]
  }

  struct OAuthAttemptPayload: Decodable, Sendable {
    var attemptID: String
    var url: String
    var instructions: String
    var mode: String
  }

  struct OAuthStatusPayload: Decodable, Sendable {
    var status: String
    var message: String?
  }

  /// Starts the integration's first OAuth method (`GET /api/integration/{id}`
  /// for its methods, then `POST …/connect/oauth`).
  @concurrent
  static func requestStartIntegrationOAuth(
    _ server: OpenCodeServer,
    integrationID: String
  ) async throws(OpenCodeClientError) -> OpenCodeOAuthAttempt {
    let id = pathComponent(integrationID)
    let info: DataPayload<IntegrationMethodsPayload> = try await request(path: "/api/integration/\(id)", timeout: 20, server: server)
    guard let methodID = info.data.methods.first(where: { $0.type == "oauth" })?.id else {
      throw OpenCodeClientError(message: "This integration has no sign-in method.")
    }
    struct Body: Encodable { var methodID: String }
    let payload: DataPayload<OAuthAttemptPayload> = try await request(
      path: "/api/integration/\(id)/connect/oauth",
      method: "POST",
      body: encodedBody(Body(methodID: methodID)),
      timeout: 30,
      idempotency: .unsafe,
      server: server
    )
    guard let url = URL(string: payload.data.url), url.scheme == "https" || url.scheme == "http" else {
      throw OpenCodeClientError(message: "The sign-in page address isn’t valid.")
    }
    return OpenCodeOAuthAttempt(
      attemptID: payload.data.attemptID,
      url: url,
      instructions: payload.data.instructions,
      mode: OpenCodeOAuthAttempt.Mode(rawValue: payload.data.mode) ?? .auto
    )
  }

  @concurrent
  static func requestIntegrationOAuthStatus(
    _ server: OpenCodeServer,
    integrationID: String,
    attemptID: String
  ) async throws(OpenCodeClientError) -> OpenCodeOAuthStatus {
    let payload: DataPayload<OAuthStatusPayload> = try await request(
      path: "/api/integration/\(pathComponent(integrationID))/connect/oauth/\(pathComponent(attemptID))",
      timeout: 15,
      server: server
    )
    return switch payload.data.status {
    case "complete": .complete
    case "expired": .expired
    case "failed": .failed(payload.data.message ?? "")
    default: .pending
    }
  }

  @concurrent
  static func requestCompleteIntegrationOAuth(
    _ server: OpenCodeServer,
    integrationID: String,
    attemptID: String,
    code: String
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var code: String }
    _ = try await perform(
      path: "/api/integration/\(pathComponent(integrationID))/connect/oauth/\(pathComponent(attemptID))/complete",
      method: "POST",
      body: encodedBody(Body(code: code)),
      timeout: 30,
      idempotency: .unsafe,
      server: server
    )
  }

  @concurrent
  static func requestCancelIntegrationOAuth(
    _ server: OpenCodeServer,
    integrationID: String,
    attemptID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(
      path: "/api/integration/\(pathComponent(integrationID))/connect/oauth/\(pathComponent(attemptID))",
      method: "DELETE",
      timeout: 15,
      server: server
    )
  }

  static func pathComponent(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? value
  }

  /// No `location`: the server answers for its own working directory, one
  /// location whatever the person has open, so this never fans out.
  @concurrent
  static func requestServerCapabilities(
    _ server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> OpenCodeServerCapabilities {
    async let mcp: LocatedPayload<[MCPServerPayload]> = request(path: "/api/mcp", timeout: 20, server: server)
    async let skills: LocatedPayload<[OpenCodeAutocompleteSkill]> = request(path: "/api/skill", timeout: 20, server: server)
    async let integrations: LocatedPayload<[IntegrationPayload]> = request(path: "/api/integration", timeout: 20, server: server)
    do {
      let (mcpPayload, skillPayload, integrationPayload) = try await (mcp, skills, integrations)
      return OpenCodeServerCapabilities(
        location: mcpPayload.location?.directory,
        mcpServers: mcpPayload.data.map(\.server),
        skills: skillPayload.data.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
        accounts: integrationPayload.data.flatMap(\.accounts)
      )
    } catch let error as OpenCodeClientError {
      throw error
    } catch {
      throw OpenCodeClientError(message: error.localizedDescription)
    }
  }

  /// `POST /api/experimental/mcp/{server}/connect` or `/disconnect`.
  @concurrent
  static func requestSetMCPConnected(
    _ server: OpenCodeServer,
    name: String,
    connected: Bool
  ) async throws(OpenCodeClientError) {
    _ = try await perform(
      path: "/api/experimental/mcp/\(pathComponent(name))/\(connected ? "connect" : "disconnect")",
      method: "POST",
      timeout: 30,
      idempotency: mcpConnectionIdempotency(connected: connected),
      server: server
    )
  }

  /// Connect stops then starts the MCP server, so a repeat after a lost answer
  /// restarts it again: retried only when provably unsent. Disconnect stops a
  /// server that may already be stopped and sets it Off, the same either way.
  static func mcpConnectionIdempotency(connected: Bool) -> RequestIdempotency {
    connected ? .unsafe : .idempotent
  }
}
