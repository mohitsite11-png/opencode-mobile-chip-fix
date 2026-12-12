import Dependencies
import Foundation

/// Where the phone offers its tools: one server's location. The server
/// lists them only to sessions in `directory`, as `ios_<tool>`. A change of
/// `tools` reconnects, so the server lists the new set.
nonisolated struct ClientToolsTarget: Equatable, Sendable {
  var server: OpenCodeServer
  var directory: String
  /// What `tools/list` offers there: the experiments that are on.
  var tools: Set<ClientTool>

  /// The same socket: only what the connection is made of, so a renamed
  /// server or a refreshed snapshot never reconnects it. A changed tool
  /// list reconnects, so the server lists it afresh.
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.directory == rhs.directory && lhs.tools == rhs.tools && sameConnection(lhs.server, rhs.server)
  }

  /// The same server as far as a socket goes: address, credentials, headers.
  static func sameConnection(_ lhs: OpenCodeServer, _ rhs: OpenCodeServer) -> Bool {
    lhs.url == rhs.url && lhs.username == rhs.username && lhs.password == rhs.password && lhs.headers == rhs.headers
  }
}

/// The tools the phone hosts, all for a live call: navigation during a
/// session-delegator call, links and audio, and the opt-in screen.
nonisolated enum ClientTool: String, CaseIterable, Sendable {
  case voiceOpenSession = "voice_open_session"
#if !APP_STORE
  case voiceRequestScreen = "voice_request_screen"
#endif
  case voiceOpenURL = "voice_open_url"
  case voicePlayAudio = "voice_play_audio"
  case voiceAudioControl = "voice_audio_control"

  /// The client MCP server's name: agents see `ios_voice_request_screen`.
  static let serverName = "ios"

  var description: String {
    switch self {
    case .voiceOpenSession:
      "Open a session on the phone during a live voice call. Returns opened only after navigation and drawer closure."
#if !APP_STORE
    case .voiceRequestScreen:
      "During a voice call, ask the user to share the OpenCode iOS app's screen. They see a card with Share and Not Now; on Share you get a JPEG of the app's own window (never other apps). Refused when they say no, don't answer within a minute, the call ends, or a password, pairing or Settings screen shows."
#endif
    case .voicePlayAudio:
      "During a live voice call in the OpenCode iOS app, play music or a sound clip on the call (MP3, M4A/AAC, WAV, AIFF or CAF, up to 200 MB). The phone downloads the https URL and returns once it is playing, replacing anything already playing; it ducks while anyone speaks and stops when the call ends. For a file on this machine, make it reachable over https first (upload it, or serve it where the phone can reach it). Refused when there's no live call."
    case .voiceAudioControl:
      "Pause, resume or stop the audio playing on the user's voice call (started with voice_play_audio)."
    case .voiceOpenURL:
      "During a voice call, open a link on the user's iPhone: an https link (universal links open their app when it's installed, such as https://m.uber.com/ul/…, else Safari) or an app's own link scheme. They see a card with Open and Not Now; you hear whether it opened. Refused when they say no, don't answer within a minute, the call ends, the phone isn't showing OpenCode (then text them the link), or the link isn't https or an app link (no http, javascript, file, data, tel, sms, facetime or mailto)."
    }
  }

  /// MCP hints: only the screen request is read-only.
  var annotations: [String: Any] {
    switch self {
#if !APP_STORE
    case .voiceRequestScreen: ["readOnlyHint": true]
#endif
    case .voiceOpenURL: ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": true]
    case .voicePlayAudio, .voiceAudioControl, .voiceOpenSession: ["readOnlyHint": false]
    }
  }

  /// JSON Schema for the tool's arguments.
  var inputSchema: [String: Any] {
    switch self {
    case .voiceOpenSession:
      ["type": "object", "properties": ["session_id": ["type": "string"], "tool_call_id": ["type": "string"]], "required": ["session_id"]]
#if !APP_STORE
    case .voiceRequestScreen:
      [
        "type": "object",
        "properties": [
          "reason": [
            "type": "string",
            "description": "One short sentence the user sees on the card, saying why you want to see the screen.",
          ] as [String: Any],
        ] as [String: Any],
      ]
#endif
    case .voiceOpenURL:
      [
        "type": "object",
        "properties": [
          "url": [
            "type": "string",
            "description": "The link to open: https (a universal link opens its app) or an app's own scheme.",
          ] as [String: Any],
          "title": [
            "type": "string",
            "description": "What it opens, in a word or two, shown on the card as “Open <title>?”, e.g. “Uber”.",
          ] as [String: Any],
        ] as [String: Any],
        "required": ["url"],
      ]
    case .voicePlayAudio:
      [
        "type": "object",
        "properties": [
          "url": ["type": "string", "description": "An https URL of the audio file."] as [String: Any],
          "title": ["type": "string", "description": "A short title the user sees on the player, e.g. the song's name."] as [String: Any],
        ] as [String: Any],
        "required": ["url"],
      ]
    case .voiceAudioControl:
      [
        "type": "object",
        "properties": [
          "action": ["type": "string", "enum": ["pause", "resume", "stop"]] as [String: Any],
        ] as [String: Any],
        "required": ["action"],
      ]
    }
  }
}

/// A JSON-RPC request ID, number or string, echoed in the reply.
nonisolated enum JSONRPCID: Hashable, Sendable {
  case number(Int)
  case string(String)

  init?(_ value: Any?) {
    if let string = value as? String { self = .string(string); return }
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { self = .number(number.intValue); return }
    return nil
  }

  var json: Any {
    switch self {
    case let .number(number): number
    case let .string(string): string
    }
  }
}

/// A tool call from the server, answered on the socket it came in on.
nonisolated struct ClientToolCall: Equatable, Sendable {
  var connection: UUID
  var id: JSONRPCID
  var tool: ClientTool
  /// The OpenCode session that called it.
  var sessionID: String?
  /// `ios_voice_request_screen`'s `reason`, trimmed; nil when empty.
  var reason: String? = nil
  /// `ios_voice_play_audio`'s `url` and `title`, trimmed; nil when empty.
  var url: String? = nil
  var title: String? = nil
  /// `ios_voice_audio_control`'s `action`.
  var action: String? = nil
  /// Navigation destination; distinct from the caller's sessionID metadata.
  var targetSessionID: String? = nil
  /// Original server tool-call ID, shared by MCP and the SSE fallback.
  var toolCallID: String? = nil
}

#if DEBUG
nonisolated extension ClientToolCall {
  /// The voice lab's stand-in socket (`VoiceLabTrigger.playAudio`): its
  /// replies count as sent.
  static let labConnection = UUID(uuidString: "00000000-0000-0000-0000-00000000AB1E")!
}
#endif

nonisolated struct ClientToolResult: Equatable, Sendable {
  enum Content: Equatable, Sendable {
    case text(String)
    case jpeg(Data)
  }

  var content: [Content]
  var isError = false

  static func failure(_ message: String) -> Self { Self(content: [.text(message)], isError: true) }
}

nonisolated enum ClientToolsEvent: Equatable, Sendable {
  /// The server finished its handshake on `connection` and lists the tools.
  case attached(connection: UUID)
  case call(ClientToolCall)
  /// The socket ended; `reason` carries no address or credentials. Its
  /// unanswered calls were refused on the way out.
  case closed(connection: UUID, reason: String)
  /// The handshake failed for good: the server has no such route
  /// (`ClientMcpProtocol.permanentStatuses`). Trying again won't help.
  case unavailable(connection: UUID, status: Int)
}

/// Hosts the phone's tools over OpenCode's client MCP socket
/// (`/api/experimental/client-mcp`): the server is the MCP client and the
/// phone answers its JSON-RPC, one message per text frame. `connect` runs
/// one socket until it closes (its last event) or the stream is cancelled;
/// reconnecting is the reducer's (`ClientToolsFeature`).
nonisolated struct ClientToolsClient: Sendable {
  var connect: @Sendable (ClientToolsTarget) -> AsyncStream<ClientToolsEvent>
  /// A call's one reply: true when it went out, false when the call was
  /// already answered or its socket is gone. Runs to the end even when the
  /// caller is cancelled.
  var reply: @Sendable (ClientToolCall, ClientToolResult) async -> Bool
}

nonisolated extension ClientToolsClient: DependencyKey {
  static let liveValue: Self = {
    let sockets = ClientMcpSockets()
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 60
    let session = URLSession(configuration: configuration)
    return Self(
      connect: { target in
        // To whichever of the server's addresses answers now (waiting for a
        // race in flight, or running one when none has answered yet).
        @Dependency(\.serverLink) var serverLink
        let link = serverLink
        return AsyncStream { continuation in
          let dial = Task { [link, session, sockets] in
            var routed = target
            routed.server = await link.route(target.server)
            guard !Task.isCancelled else { return continuation.finish() }
            for await event in ClientMcpSocket.connect(routed, session: session, sockets: sockets) {
              continuation.yield(event)
            }
            continuation.finish()
          }
          continuation.onTermination = { _ in dial.cancel() }
        }
      },
      // Unstructured, so a cancelled caller (a call torn down) still replies.
      reply: { call, result in
#if DEBUG
        if call.connection == ClientToolCall.labConnection { return true }
#endif
        return await Task { await sockets.reply(call, result) }.value
      }
    )
  }()

  static let testValue = Self(
    connect: { _ in AsyncStream { $0.finish() } },
    reply: { _, _ in false }
  )
}

nonisolated extension DependencyValues {
  var clientTools: ClientToolsClient {
    get { self[ClientToolsClient.self] }
    set { self[ClientToolsClient.self] = newValue }
  }
}

/// The JSON-RPC the phone speaks on the socket, kept pure for tests:
/// `initialize`, `ping` and `tools/list` are answered here; `tools/call`
/// goes to the reducer.
nonisolated enum ClientMcpProtocol {
  static let protocolVersion = "2025-11-25"
  /// Handshake answers that mean the server has no client MCP route, not a
  /// passing failure.
  static let permanentStatuses: Set<Int> = [404, 405, 501]
  static let sessionIDMetaKey = "ai.opencode/sessionID"

  enum Step: Equatable, Sendable {
    case send(String)
    case attached
    case call(ClientToolCall)
  }

  static func handle(_ text: String, connection: UUID, tools offered: Set<ClientTool> = Set(ClientTool.allCases)) -> Step? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let method = object["method"] as? String
    else { return nil }
    let params = object["params"] as? [String: Any]
    guard let id = JSONRPCID(object["id"]) else {
      return method == "notifications/initialized" ? .attached : nil
    }
    switch method {
    case "initialize":
      return .send(encode([
        "jsonrpc": "2.0",
        "id": id.json,
        "result": [
          "protocolVersion": params?["protocolVersion"] as? String ?? protocolVersion,
          "capabilities": ["tools": [String: Any]()],
          "serverInfo": ["name": ClientTool.serverName, "version": "1.0.0"],
        ] as [String: Any],
      ]))
    case "ping":
      return .send(encode(["jsonrpc": "2.0", "id": id.json, "result": [String: Any]()]))
    case "tools/list":
      let tools = ClientTool.allCases.filter(offered.contains).map { tool -> [String: Any] in
        [
          "name": tool.rawValue,
          "description": tool.description,
          "inputSchema": tool.inputSchema,
          "annotations": tool.annotations,
        ]
      }
      return .send(encode(["jsonrpc": "2.0", "id": id.json, "result": ["tools": tools]]))
    case "tools/call":
      let name = params?["name"] as? String ?? ""
      guard let tool = ClientTool(rawValue: name), offered.contains(tool) else {
        return .send(error(id: id, code: -32602, message: "Unknown tool: \(name)"))
      }
      let meta = params?["_meta"] as? [String: Any]
      let arguments = params?["arguments"] as? [String: Any]
      func argument(_ key: String) -> String? {
        let value = (arguments?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
      }
      return .call(ClientToolCall(
        connection: connection,
        id: id,
        tool: tool,
        sessionID: meta?[sessionIDMetaKey] as? String,
        reason: argument("reason"),
        url: argument("url"),
        title: argument("title"),
        action: argument("action"),
        targetSessionID: argument("session_id"),
        toolCallID: argument("tool_call_id")
      ))
    default:
      return .send(error(id: id, code: -32601, message: "Method not found: \(method)"))
    }
  }

  static func reply(id: JSONRPCID, result: ClientToolResult) -> String {
    let content = result.content.map { item -> [String: Any] in
      switch item {
      case let .text(text): ["type": "text", "text": text]
      case let .jpeg(data): ["type": "image", "data": data.base64EncodedString(), "mimeType": "image/jpeg"]
      }
    }
    return encode(["jsonrpc": "2.0", "id": id.json, "result": ["content": content, "isError": result.isError] as [String: Any]])
  }

  /// `ws(s)://…/api/experimental/client-mcp?location[directory]=…&name=ios`,
  /// authorized like every other request (Basic and the server's headers).
  static func request(for target: ClientToolsTarget) -> URLRequest? {
    guard let http = target.server.endpoint(
      path: "/api/experimental/client-mcp",
      query: [
        URLQueryItem(name: "location[directory]", value: target.directory),
        URLQueryItem(name: "name", value: ClientTool.serverName),
      ]
    ), var components = URLComponents(url: http, resolvingAgainstBaseURL: false)
    else { return nil }
    components.scheme = components.scheme?.lowercased() == "https" ? "wss" : "ws"
    guard let url = components.url else { return nil }
    var request = URLRequest(url: url)
    target.server.authorize(&request)
    return request
  }

  private static func error(id: JSONRPCID, code: Int, message: String) -> String {
    encode(["jsonrpc": "2.0", "id": id.json, "error": ["code": code, "message": message] as [String: Any]])
  }

  private static func encode(_ object: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }
}

/// The open sockets and each one's unanswered calls. Every `tools/call`
/// gets exactly one reply: the phone's, or, when its socket closes first,
/// a refusal sent just before it goes.
actor ClientMcpSockets {
  typealias Send = @Sendable (String) async throws -> Void

  private var senders: [UUID: Send] = [:]
  private var unanswered: [UUID: Set<JSONRPCID>] = [:]

  func add(_ connection: UUID, send: @escaping Send) { senders[connection] = send }

  func received(_ call: ClientToolCall) {
    guard senders[call.connection] != nil else { return }
    unanswered[call.connection, default: []].insert(call.id)
  }

  func reply(_ call: ClientToolCall, _ result: ClientToolResult) async -> Bool {
    guard unanswered[call.connection]?.remove(call.id) != nil, let send = senders[call.connection] else {
      AppLog.network.info("client tools: reply dropped, already answered or socket gone")
      return false
    }
    do {
      try await send(ClientMcpProtocol.reply(id: call.id, result: result))
      return true
    } catch {
      AppLog.network.notice("client tools: reply failed \(OpenCodeClient.logDescription(error))")
      return false
    }
  }

  /// Refuses what's still unanswered, then forgets the socket: a reply
  /// after this finds nothing to answer.
  func close(_ connection: UUID, refusal: String) async {
    let calls = unanswered.removeValue(forKey: connection) ?? []
    guard let send = senders.removeValue(forKey: connection) else { return }
    if !calls.isEmpty { AppLog.network.info("client tools: refusing \(calls.count) unanswered on close") }
    for id in calls {
      do {
        try await send(ClientMcpProtocol.reply(id: id, result: .failure(refusal)))
      } catch {
        AppLog.network.notice("client tools: refusal on close failed \(OpenCodeClient.logDescription(error))")
      }
    }
  }
}

private nonisolated enum ClientMcpSocket {
  /// Keeps NAT and proxy paths open between the server's own pings.
  static let keepAlive: Duration = .seconds(25)
  /// A torn-down socket stays this long, so replies already on their way
  /// (a call's own reason) land before the generic refusal.
  static let closeGrace: Duration = .milliseconds(250)
  static let refusal = "The OpenCode iOS app disconnected before the user answered."

  static func connect(_ target: ClientToolsTarget, session: URLSession, sockets: ClientMcpSockets) -> AsyncStream<ClientToolsEvent> {
    AsyncStream { continuation in
      let id = UUID()
      guard let request = ClientMcpProtocol.request(for: target) else {
        continuation.yield(.closed(connection: id, reason: "invalid server address"))
        continuation.finish()
        return
      }
      let task = session.webSocketTask(with: request)
      task.maximumMessageSize = 1 << 20
      let runner = Task {
        await sockets.add(id) { text in try await task.send(.string(text)) }
        task.resume()
        AppLog.network.info("client tools: socket opening")
        let pinger = Task {
          while !Task.isCancelled {
            try? await Task.sleep(for: keepAlive)
            guard !Task.isCancelled else { return }
            // A failed ping means a dead path: close, and the reducer reconnects.
            task.sendPing { error in if error != nil { task.cancel(with: .goingAway, reason: nil) } }
          }
        }
        var reason = "closed"
        var unavailable: Int?
        do {
          while !Task.isCancelled {
            let message = try await task.receive()
            let text = switch message {
            case let .string(string): string
            case let .data(data): String(decoding: data, as: UTF8.self)
            @unknown default: ""
            }
            switch ClientMcpProtocol.handle(text, connection: id, tools: target.tools) {
            case let .send(reply): try await task.send(.string(reply))
            case .attached: continuation.yield(.attached(connection: id))
            case let .call(call):
              await sockets.received(call)
              continuation.yield(.call(call))
            case nil: break
            }
          }
        } catch {
          if let status = (task.response as? HTTPURLResponse)?.statusCode, status != 101 {
            reason = "HTTP \(status)"
            if ClientMcpProtocol.permanentStatuses.contains(status) { unavailable = status }
          } else if task.closeCode != .invalid {
            reason = "close code \(task.closeCode.rawValue)"
          } else {
            reason = OpenCodeClient.logDescription(error)
          }
        }
        pinger.cancel()
        await sockets.close(id, refusal: refusal)
        task.cancel(with: .normalClosure, reason: nil)
        continuation.yield(unavailable.map { .unavailable(connection: id, status: $0) } ?? .closed(connection: id, reason: reason))
        continuation.finish()
      }
      continuation.onTermination = { _ in
        // Torn down (a new target, off, backgrounded): the receive loop ends
        // when the socket does, after unanswered calls are refused.
        Task {
          try? await Task.sleep(for: closeGrace)
          await sockets.close(id, refusal: refusal)
          task.cancel(with: .normalClosure, reason: nil)
          runner.cancel()
        }
      }
    }
  }
}
