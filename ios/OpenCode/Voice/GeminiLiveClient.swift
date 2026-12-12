import Dependencies
import Foundation

// Google Gemini Live API wire protocol (`BidiGenerateContent` and
// `BidiGenerateContentConstrained`). Kept free of UI and reducer state so
// setup, input audio, server content, transcriptions, interruptions, and tool
// calls can be tested directly from fixtures.

nonisolated struct GeminiLiveContentTurn: Equatable, Sendable {
  var role: String
  var text: String

  var json: RealtimeJSON {
    .object([
      "role": .string(role),
      "parts": .array([
        .object(["text": .string(text)]),
      ]),
    ])
  }
}

nonisolated struct GeminiLiveFunctionCall: Equatable, Sendable {
  var id: String
  var name: String
  var args: RealtimeJSON
}

nonisolated struct GeminiLiveFunctionResponse: Equatable, Sendable {
  var id: String
  var name: String
  var response: RealtimeJSON
  var scheduling: String? = nil

  var json: RealtimeJSON {
    var fields: [String: RealtimeJSON] = [
      "id": .string(id),
      "name": .string(name),
      "response": response,
    ]
    if let scheduling { fields["scheduling"] = .string(scheduling) }
    return .object(fields)
  }
}

nonisolated struct GeminiLiveSessionConfig: Equatable, Sendable {
  static let defaultModel = "gemini-3.8-live"
  static let defaultWebSocketURL = URL(
    string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained"
  )!

  var model = Self.defaultModel
  var voice = CallVoice.default
  var instructions: String
  var tools: [RealtimeFunctionTool]
  var isAtEar = false
  var serverVoice: OpenCodeServer? = nil

  init(
    model: String = Self.defaultModel,
    voice: CallVoice = .default,
    instructions: String,
    tools: [RealtimeFunctionTool],
    isAtEar: Bool = false,
    serverVoice: OpenCodeServer? = nil
  ) {
    self.model = model
    self.voice = voice
    self.instructions = instructions
    self.tools = tools
    self.isAtEar = isAtEar
    self.serverVoice = serverVoice
  }

  init(from config: RealtimeSessionConfig) {
    let resolvedModel = if config.model == RealtimeSessionConfig.defaultModel
      || config.model == LiveSessionConfig.defaultModel
      || config.model == RealtimeSessionConfig.grokModel {
      Self.defaultModel
    } else {
      config.model
    }
    self.init(
      model: resolvedModel,
      voice: config.voice,
      instructions: config.instructions,
      tools: config.tools,
      isAtEar: config.isAtEar,
      serverVoice: config.serverVoice
    )
  }

  var modelResourceName: String {
    model.hasPrefix("models/") ? model : "models/\(model)"
  }

  var geminiVoiceName: String {
    switch voice {
    case .marin, .coral, .shimmer, .ballad, .sage:
      "Aoede"
    case .cedar, .ash, .echo, .verse:
      "Puck"
    case .alloy:
      "Kore"
    default:
      "Aoede"
    }
  }

  /// The `BidiGenerateContentSetup` object without the outer `"setup"` wrapper,
  /// suitable for both the server's `bidiGenerateContentSetup` token constraint
  /// and the WebSocket's initial `setup` frame.
  var setupBody: RealtimeJSON {
    var body = setupFields
    body["model"] = .string(modelResourceName)
    return .object(body)
  }

  /// Session fields sent to `POST /api/experimental/voice/session` (the server
  /// sets `model: "models/\(model)"` when minting the ephemeral token).
  var serverSessionPayload: RealtimeJSON {
    .object(setupFields)
  }

  private var setupFields: [String: RealtimeJSON] {
    var fields: [String: RealtimeJSON] = [
      "generationConfig": .object([
        "responseModalities": .array([.string("AUDIO")]),
        "speechConfig": .object([
          "voiceConfig": .object([
            "prebuiltVoiceConfig": .object([
              "voiceName": .string(geminiVoiceName),
            ]),
          ]),
        ]),
      ]),
      "systemInstruction": .object([
        "parts": .array([
          .object(["text": .string(instructions)]),
        ]),
      ]),
      "inputAudioTranscription": .object([:]),
      "outputAudioTranscription": .object([:]),
    ]
    if !tools.isEmpty {
      fields["tools"] = .array([
        .object([
          "functionDeclarations": .array(tools.map(Self.toolDeclarationJSON)),
        ]),
      ])
    }
    return fields
  }

  var setupMessage: RealtimeJSON {
    .object(["setup": setupBody])
  }

  static func toolDeclarationJSON(_ tool: RealtimeFunctionTool) -> RealtimeJSON {
    .object([
      "name": .string(tool.name),
      "description": .string(tool.description),
      "parametersJsonSchema": tool.parameters,
    ])
  }

  static func webSocketURL(baseURL: String, token: String) -> URL? {
    guard var components = URLComponents(string: baseURL) else { return nil }
    var items = components.queryItems ?? []
    let paramName = baseURL.contains("BidiGenerateContentConstrained") || token.hasPrefix("auth_tokens/")
      ? "access_token"
      : "key"
    if !items.contains(where: { $0.name == paramName || $0.name == "access_token" || $0.name == "key" }),
       !token.isEmpty {
      items.append(URLQueryItem(name: paramName, value: token))
      components.queryItems = items
    }
    return components.url
  }
}

/// Client-to-server Gemini Live WebSocket messages.
nonisolated enum GeminiLiveCommand: Equatable, Sendable {
  case setup(GeminiLiveSessionConfig)
  /// 16-bit PCM mono at 16 kHz (`audio/pcm;rate=16000`).
  case realtimeInputAudio(Data)
  case clientContent(turns: [GeminiLiveContentTurn], turnComplete: Bool)
  case toolResponse([GeminiLiveFunctionResponse])

  var json: RealtimeJSON {
    switch self {
    case let .setup(config):
      config.setupMessage
    case let .realtimeInputAudio(pcm16k):
      .object([
        "realtimeInput": .object([
          "audio": .object([
            "mimeType": .string("audio/pcm;rate=16000"),
            "data": .string(pcm16k.base64EncodedString()),
          ]),
        ]),
      ])
    case let .clientContent(turns, turnComplete):
      .object([
        "clientContent": .object([
          "turns": .array(turns.map(\.json)),
          "turnComplete": .bool(turnComplete),
        ]),
      ])
    case let .toolResponse(responses):
      .object([
        "toolResponse": .object([
          "functionResponses": .array(responses.map(\.json)),
        ]),
      ])
    }
  }

  func encoded() throws -> Data {
    try JSONEncoder().encode(json)
  }
}

/// Server-to-client Gemini Live WebSocket events.
nonisolated enum GeminiLiveServerEvent: Equatable, Sendable {
  case setupComplete
  case interrupted
  case inputTranscription(text: String, finished: Bool)
  case outputTranscription(text: String, finished: Bool)
  /// 16-bit PCM mono at 24 kHz (`audio/pcm;rate=24000`).
  case audio(Data)
  case modelText(String)
  case functionCall(GeminiLiveFunctionCall)
  case toolCallCancellation([String])
  case turnComplete
  case goAway(timeLeft: String?)
  case error(String)
  case unknown

  static func decode(_ data: Data) throws -> Self {
    let events = try decodeAll(data)
    return events.first ?? .unknown
  }

  /// A single `BidiGenerateContentServerMessage` frame can carry multiple
  /// semantic events (for example, the final audio chunk alongside
  /// `turnComplete: true`). Returns them in causal order.
  static func decodeAll(_ data: Data) throws -> [Self] {
    let envelope = try JSONDecoder().decode(ServerMessageEnvelope.self, from: data)
    var events: [Self] = []

    if envelope.setupComplete != nil {
      events.append(.setupComplete)
    }

    if let error = envelope.error {
      let message = error.message?.trimmingCharacters(in: .whitespacesAndNewlines)
      events.append(.error(message?.isEmpty == false ? message! : "The Gemini Live session failed."))
    }

    if let content = envelope.serverContent {
      if content.interrupted == true {
        events.append(.interrupted)
      }
      if let input = content.inputTranscription, let text = input.text, !text.isEmpty {
        events.append(.inputTranscription(text: text, finished: input.finished ?? false))
      }
      if let parts = content.modelTurn?.parts {
        for part in parts {
          if let inline = part.inlineData,
             let base64 = inline.data,
             !base64.isEmpty,
             let mime = inline.mimeType,
             mime.hasPrefix("audio/pcm"),
             let pcm = Data(base64Encoded: base64),
             !pcm.isEmpty {
            events.append(.audio(pcm))
          }
          if let text = part.text, !text.isEmpty, part.thought != true {
            events.append(.modelText(text))
          }
          if let call = part.functionCall?.functionCall {
            events.append(.functionCall(call))
          }
        }
      }
      if let output = content.outputTranscription, let text = output.text, !text.isEmpty {
        events.append(.outputTranscription(text: text, finished: output.finished ?? false))
      }
      if content.turnComplete == true || content.generationComplete == true {
        events.append(.turnComplete)
      }
    }

    if let calls = envelope.toolCall?.functionCalls {
      for call in calls.compactMap(\.functionCall) {
        events.append(.functionCall(call))
      }
    }

    if let ids = envelope.toolCallCancellation?.ids, !ids.isEmpty {
      events.append(.toolCallCancellation(ids))
    }

    if let goAway = envelope.goAway {
      events.append(.goAway(timeLeft: goAway.timeLeft))
    }

    if events.isEmpty {
      events.append(.unknown)
    }
    return events
  }

  private struct ServerMessageEnvelope: Decodable {
    struct EmptyObject: Decodable {}

    struct Transcription: Decodable {
      var text: String?
      var finished: Bool?
    }

    struct InlineData: Decodable {
      var mimeType: String?
      var data: String?
    }

    struct WireFunctionCall: Decodable {
      var id: String?
      var name: String?
      var args: RealtimeJSON?

      var functionCall: GeminiLiveFunctionCall? {
        guard let name, !name.isEmpty else { return nil }
        return GeminiLiveFunctionCall(
          id: id ?? "gemini-call-\(UUID().uuidString)",
          name: name,
          args: args ?? .object([:])
        )
      }
    }

    struct Part: Decodable {
      var text: String?
      var thought: Bool?
      var inlineData: InlineData?
      var functionCall: WireFunctionCall?
    }

    struct ModelTurn: Decodable {
      var role: String?
      var parts: [Part]?
    }

    struct ServerContent: Decodable {
      var modelTurn: ModelTurn?
      var turnComplete: Bool?
      var generationComplete: Bool?
      var interrupted: Bool?
      var inputTranscription: Transcription?
      var outputTranscription: Transcription?
    }

    struct ToolCall: Decodable {
      var functionCalls: [WireFunctionCall]?
    }

    struct ToolCallCancellation: Decodable {
      var ids: [String]?
    }

    struct GoAway: Decodable {
      var timeLeft: String?
    }

    struct WireError: Decodable {
      var code: Int?
      var message: String?
      var status: String?
    }

    var setupComplete: EmptyObject?
    var serverContent: ServerContent?
    var toolCall: ToolCall?
    var toolCallCancellation: ToolCallCancellation?
    var goAway: GoAway?
    var error: WireError?
  }
}

/// Downsamples 24 kHz 16-bit mono PCM from `VoiceAudioClient` to 16 kHz 16-bit
/// mono PCM for Gemini Live's `realtimeInput.audio` (an exact 3:2 ratio).
nonisolated struct GeminiPCMResampler: Equatable, Sendable {
  private var remainder: [Int16] = []

  mutating func downsample24kTo16k(_ pcm24k: Data) -> Data {
    let sampleCount = pcm24k.count / 2
    guard sampleCount > 0 else { return Data() }

    var samples: [Int16] = []
    samples.reserveCapacity(remainder.count + sampleCount)
    samples.append(contentsOf: remainder)
    pcm24k.withUnsafeBytes { raw in
      let buffer = raw.bindMemory(to: Int16.self)
      for i in 0..<sampleCount {
        samples.append(Int16(littleEndian: buffer[i]))
      }
    }

    let triplets = samples.count / 3
    let consumed = triplets * 3
    remainder = Array(samples[consumed...])
    guard triplets > 0 else { return Data() }

    var output = Data(capacity: triplets * 4)
    for t in 0..<triplets {
      let idx = t * 3
      let s0 = Int32(samples[idx])
      let s1 = Int32(samples[idx + 1])
      let s2 = Int32(samples[idx + 2])
      let out0 = Int16(clamping: (2 * s0 + s1) / 3).littleEndian
      let out1 = Int16(clamping: (s1 + 2 * s2) / 3).littleEndian
      withUnsafeBytes(of: out0) { output.append(contentsOf: $0) }
      withUnsafeBytes(of: out1) { output.append(contentsOf: $0) }
    }
    return output
  }
}

nonisolated struct GeminiLiveConnection: VoiceSocketConnection, Sendable {
  var events: AsyncThrowingStream<GeminiLiveServerEvent, any Error>
  var send: @Sendable (GeminiLiveCommand) async throws -> Void
  var close: @Sendable () async -> Void
}

nonisolated struct GeminiLiveClient: Sendable {
  var connect: @Sendable (_ apiKey: String, _ config: GeminiLiveSessionConfig) async throws -> GeminiLiveConnection
}

nonisolated extension GeminiLiveClient: DependencyKey {
  static let liveValue = Self(connect: { apiKey, config in
    try await GeminiLiveSocket(apiKey: apiKey, config: config).open()
  })

  static let testValue = Self(connect: { _, _ in
    GeminiLiveConnection(events: .finished(), send: { _ in }, close: {})
  })
}

nonisolated extension DependencyValues {
  var geminiLive: GeminiLiveClient {
    get { self[GeminiLiveClient.self] }
    set { self[GeminiLiveClient.self] = newValue }
  }
}

private actor GeminiLiveSocket {
  private let apiKey: String
  private let config: GeminiLiveSessionConfig
  private var task: URLSessionWebSocketTask?
  private var session: URLSession?

  init(apiKey: String, config: GeminiLiveSessionConfig) {
    self.apiKey = apiKey
    self.config = config
  }

  func open() async throws -> GeminiLiveConnection {
    let targetURL: URL
    if let server = config.serverVoice {
      @Dependency(\.serverVoice) var serverVoice
      let transport: ServerVoiceTransportResponse
      do {
        transport = try await serverVoice.createSession(
          server,
          ServerVoiceSessionRequest(
            model: config.model,
            session: config.serverSessionPayload,
            transport: .websocket
          )
        )
      } catch {
        throw RealtimeClientError.closed(error.localizedDescription)
      }
      guard case let .websocket(urlString, token, _) = transport,
            let resolvedURL = GeminiLiveSessionConfig.webSocketURL(baseURL: urlString, token: token)
      else {
        throw RealtimeClientError.invalidURL
      }
      targetURL = resolvedURL
    } else {
      guard let resolvedURL = GeminiLiveSessionConfig.webSocketURL(
        baseURL: GeminiLiveSessionConfig.defaultWebSocketURL.absoluteString,
        token: apiKey
      ) else {
        throw RealtimeClientError.invalidURL
      }
      targetURL = resolvedURL
    }

    let (session, task) = URLSession.openVoiceWebSocket(url: targetURL)
    self.session = session
    self.task = task

    do {
      try await task.sendVoiceHandshake(session: session, named: "gemini.setup") {
        try await self.send(.setup(self.config))
      }
    } catch {
      self.task = nil
      self.session = nil
      throw error
    }

    let events = task.voiceEventStream { try GeminiLiveServerEvent.decodeAll($0) }

    return GeminiLiveConnection(
      events: events,
      send: { command in try await self.send(command) },
      close: { await self.close() }
    )
  }

  private func send(_ command: GeminiLiveCommand) async throws {
    guard let task else { throw RealtimeClientError.closed("The voice connection is closed.") }
    if case .realtimeInputAudio = command, task.state != .running { return }
    try await task.sendUTF8(try command.encoded())
  }

  private func close() {
    session?.closeVoiceWebSocket(task)
    task = nil
    session = nil
  }
}

/// Coordinates a Gemini Live voice call over `VoiceSessionCoordinator`, reusing
/// the existing audio engine, meters, playback tracking, and call UI.
actor GeminiCallCoordinator: VoiceSessionCoordinator {
  typealias Connection = GeminiLiveConnection
  typealias PendingAppend = GeminiLiveContentTurn

  let timing: VoiceCallTiming
  let diagnostics: DiagnosticsRecorder
  var lifecycle = VoiceSessionLifecycle<GeminiLiveConnection, GeminiLiveContentTurn>()
  var defaultSessionLimit: TimeInterval { 15 * 60 }
  var defaultDiagnosticDomain: String { "GeminiLiveClient" }
  var expiredDiagnosticDomain: String { "GeminiLive" }
  var canSwapToStandby: Bool {
    !assistantSpeaking && openCalls.isEmpty
  }

  private var apiKey = ""
  private var gemini: GeminiLiveClient?
  private var config: GeminiLiveSessionConfig?
  private var resampler = GeminiPCMResampler()
  private var history = VoiceTurnHistory()
  private var openCalls: [String: String] = [:]
  private var orphanCalls: [String: String] = [:]
  private var undelivered: [String] = []
  private var currentUserItemID: String?
  private var currentUserText = ""
  private var currentAssistantItemID: String?
  private var currentAssistantText = ""
  private var assistantSpeaking = false
  private var nextItemSequence = 0
  private var attachingSocketID: Int?

  init(timing: VoiceCallTiming = .live, diagnostics: DiagnosticsRecorder = .shared) {
    self.timing = timing
    self.diagnostics = diagnostics
  }

  func start(
    apiKey: String,
    config: GeminiLiveSessionConfig,
    gemini: GeminiLiveClient,
    audio audioClient: VoiceAudioClient
  ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    self.apiKey = apiKey
    self.gemini = gemini
    self.config = config
    return try await startAudioThenSocket(atEar: config.isAtEar, audio: audioClient)
  }

  func open(seeded: Bool) async throws -> Socket {
    guard let gemini, let config else {
      throw RealtimeClientError.closed("The voice connection is closed.")
    }
    return try await openSocket(seeded: seeded) {
      try await gemini.connect(apiKey, config)
    }
  }

  func activate(_ socket: Socket) async {
    let previous = active
    active = socket
    if standby?.id == socket.id { standby = nil }
    if let previous, previous.id != socket.id {
      await discard(previous)
    }
    if socket.ready {
      await attachActiveSocket()
    }
  }

  func retireSessionState() {
    for (id, name) in openCalls {
      orphanCalls[id] = name
    }
    openCalls.removeAll()
    currentUserItemID = nil
    currentUserText = ""
    currentAssistantItemID = nil
    currentAssistantText = ""
    assistantSpeaking = false
  }

  func forwardCapture(_ chunk: Data) async {
    guard let socket = active, socket.ready, socket.attached else { return }
    let pcm16k = resampler.downsample24kTo16k(chunk)
    guard !pcm16k.isEmpty else { return }
    uplinkSendStarted()
    defer { uplinkSendFinished() }
    try? await socket.connection.send(.realtimeInputAudio(pcm16k))
  }

  func handle(_ event: VoiceAudioEvent) async {
    switch event {
    case .playbackDrained:
      assistantSpeaking = false
      continuation?.yield(.assistantPlaybackFinished)
      await swapToStandby()
    case .interrupted, .mediaServicesReset:
      assistantSpeaking = false
      continuation?.yield(.audioInterrupted)
    case .resumed:
      continuation?.yield(.audioResumed)
    case .routeChanged:
      continuation?.yield(.routeChanged)
    }
  }

  func handle(_ event: GeminiLiveServerEvent, socket id: Int) async {
    if standby?.id == id {
      switch event {
      case .setupComplete:
        standby?.ready = true
      case .error, .goAway:
        await discardStandbyAndRescheduleRotation()
      default:
        break
      }
      return
    }
    guard active?.id == id else { return }

    switch event {
    case .setupComplete:
      await noteSessionConfirmed(expiresAt: nil)
      if let active {
        scheduleRotation(for: active)
      }
      await attachActiveSocket()

    case .interrupted:
      assistantSpeaking = false
      _ = await audio?.flush()
      flushAssistantTextIfNeeded()
      continuation?.yield(.userSpeechStarted)

    case let .inputTranscription(text, finished):
      if currentUserItemID == nil {
        nextItemSequence += 1
        currentUserItemID = "gemini-user-\(nextItemSequence)"
        if assistantSpeaking {
          assistantSpeaking = false
          _ = await audio?.flush()
        }
        continuation?.yield(.userSpeechStarted)
      }
      currentUserText += text
      if finished {
        flushUserTurnIfNeeded()
      }

    case let .audio(pcm):
      flushUserTurnIfNeeded()
      let itemID = ensureAssistantItemID()
      assistantSpeaking = true
      await audio?.enqueue(pcm, itemID)

    case let .outputTranscription(text, finished):
      appendAssistantText(text)
      if finished {
        flushAssistantTextIfNeeded()
      }

    case let .modelText(text):
      appendAssistantText(text)

    case let .functionCall(call):
      flushUserTurnIfNeeded()
      openCalls[call.id] = call.name
      continuation?.yield(.functionCall(callID: call.id, name: call.name, arguments: call.args))

    case let .toolCallCancellation(ids):
      for callID in ids {
        openCalls.removeValue(forKey: callID)
        orphanCalls.removeValue(forKey: callID)
      }

    case .turnComplete:
      flushUserTurnIfNeeded()
      flushAssistantTextIfNeeded()
      await swapToStandby()

    case .goAway:
      await prepareStandby()
      await swapToStandby(force: true)

    case let .error(message):
      continuation?.yield(.serviceError(message))
      await finish(error: RealtimeClientError.closed(message))

    case .unknown:
      break
    }
  }

  func completeFunction(callID: String, output: String) async {
    let orphanName = orphanCalls.removeValue(forKey: callID)
    let activeName = openCalls.removeValue(forKey: callID)
    let context = "Result of an earlier request, made before the call moved to this connection:\n\(output)"
    guard orphanName == nil,
          let name = activeName,
          let socket = active,
          socket.ready
    else {
      await deliverContext(context, turnComplete: true)
      return
    }
    do {
      try await socket.connection.sendControl(
        .toolResponse([
          GeminiLiveFunctionResponse(
            id: callID,
            name: name,
            response: .object(["result": .string(output)])
          ),
        ]), named: "gemini.tool_response"
      )
    } catch {
      await deliverContext(context, turnComplete: true)
    }
  }

  func closeDelegation(callID: String, reason: VoiceDelegationCloseReason) async {
    let activeName = openCalls.removeValue(forKey: callID)
    let wasOrphan = orphanCalls.removeValue(forKey: callID) != nil
    if let name = activeName, let socket = active, socket.ready {
      _ = await socket.connection.sendControlIfPossible(
        .toolResponse([
          GeminiLiveFunctionResponse(
            id: callID,
            name: name,
            response: .object(["status": .string(reason.rawValue)]),
            scheduling: "SILENT"
          ),
        ]),
        named: "gemini.tool_response"
      )
    }
    if activeName != nil || wasOrphan {
      await discardStandbyAndRescheduleRotation()
    }
  }

  func announce(_ text: String) async {
    await deliverContext(text, turnComplete: true)
  }

  func setMuted(_ muted: Bool) async {
    await audio?.setMuted(muted)
    if muted {
      flushUserTurnIfNeeded()
    }
  }

  func updateInstructions(full: String, delta: String?) async {
    guard var config else { return }
    config.instructions = full
    self.config = config
    if let delta, !delta.isEmpty {
      await deliverContext(delta, turnComplete: false)
    }
  }

  func finish(error: (any Error)?) async {
    guard !finished else { return }
    finished = true
    await finishLifecycle(error: error)
  }

  private func appendAssistantText(_ text: String) {
    flushUserTurnIfNeeded()
    let itemID = ensureAssistantItemID()
    currentAssistantText += text
    continuation?.yield(.assistantDelta(itemID: itemID, delta: text))
  }

  private func ensureAssistantItemID() -> String {
    if let currentAssistantItemID { return currentAssistantItemID }
    nextItemSequence += 1
    let id = "gemini-assistant-\(nextItemSequence)"
    currentAssistantItemID = id
    return id
  }

  private func flushUserTurnIfNeeded() {
    guard let itemID = currentUserItemID else { return }
    let trimmed = currentUserText.trimmingCharacters(in: .whitespacesAndNewlines)
    currentUserItemID = nil
    currentUserText = ""
    guard !trimmed.isEmpty else { return }
    history.upsert(id: itemID, role: .user, text: trimmed)
    continuation?.yield(.userTranscript(itemID: itemID, text: trimmed, final: true))
  }

  private func flushAssistantTextIfNeeded() {
    let itemID = currentAssistantItemID
    let trimmed = currentAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
    currentAssistantItemID = nil
    currentAssistantText = ""
    guard let itemID, !trimmed.isEmpty else { return }
    history.upsert(id: itemID, role: .assistant, text: trimmed)
    continuation?.yield(.assistantDone(itemID: itemID, text: trimmed))
  }

  private func attachActiveSocket() async {
    guard let socket = active, socket.ready, !socket.attached,
          attachingSocketID != socket.id else { return }
    attachingSocketID = socket.id
    defer {
      if attachingSocketID == socket.id { attachingSocketID = nil }
    }
    do {
      if socket.seeded {
        let mark = history.mark
        let seed = history.seedText()
        try await socket.connection.sendControl(
          .clientContent(turns: [GeminiLiveContentTurn(role: "user", text: seed)], turnComplete: false),
          named: "gemini.seed"
        )
        guard !finished, active?.id == socket.id else { return }
        history.noteSeeded(at: mark)
      }

      while let text = undelivered.first {
        guard !finished, active?.id == socket.id else { return }
        try await socket.connection.sendControl(
          .clientContent(turns: [GeminiLiveContentTurn(role: "user", text: text)], turnComplete: true),
          named: "gemini.queued_context"
        )
        guard !finished, active?.id == socket.id else { return }
        undelivered.removeFirst()
      }
    } catch {
      // Leave the seed watermark and unsent queue intact for the replacement.
      await socketLost(socket.id, .closed(error))
      return
    }
    guard !finished, active?.id == socket.id else { return }
    active?.attached = true
    noteSocketAttached(resetLinkQuality: true)
  }

  private func deliverContext(_ text: String, turnComplete: Bool) async {
    guard let socket = active, socket.ready, socket.attached else {
      undelivered.append(text)
      return
    }
    do {
      try await socket.connection.sendControl(
        .clientContent(turns: [GeminiLiveContentTurn(role: "user", text: text)], turnComplete: turnComplete),
        named: "gemini.context"
      )
    } catch {
      undelivered.append(text)
    }
  }
}
