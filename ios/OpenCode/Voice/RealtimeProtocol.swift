import Foundation

// OpenAI Realtime wire protocol (GA shape, `session.type: "realtime"`), and
// xAI's Grok Voice, which speaks it with a flatter `session.update`. Kept free
// of audio and OpenCode knowledge so it can be tested from fixtures.

nonisolated struct RealtimeFunctionTool: Equatable, Sendable {
  var name: String
  var description: String
  var parameters: RealtimeJSON
}

/// Minimal JSON value for tool schemas and function arguments.
nonisolated indirect enum RealtimeJSON: Equatable, Sendable, Codable {
  case string(String)
  case number(Double)
  case bool(Bool)
  case null
  case array([RealtimeJSON])
  case object([String: RealtimeJSON])

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() { self = .null }
    else if let value = try? container.decode(Bool.self) { self = .bool(value) }
    else if let value = try? container.decode(Double.self) { self = .number(value) }
    else if let value = try? container.decode(String.self) { self = .string(value) }
    else if let value = try? container.decode([RealtimeJSON].self) { self = .array(value) }
    else { self = .object(try container.decode([String: RealtimeJSON].self)) }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case let .string(value): try container.encode(value)
    case let .number(value): try container.encode(value)
    case let .bool(value): try container.encode(value)
    case .null: try container.encodeNil()
    case let .array(value): try container.encode(value)
    case let .object(value): try container.encode(value)
    }
  }

  subscript(key: String) -> RealtimeJSON? {
    if case let .object(values) = self { return values[key] }
    return nil
  }

  var stringValue: String? {
    if case let .string(value) = self { return value }
    return nil
  }
}

nonisolated struct RealtimeSessionConfig: Equatable, Sendable {
  static let defaultModel = "gpt-realtime-2.1"
  /// Pinned rather than `grok-voice-latest`, as xAI recommends for production.
  static let grokModel = "grok-voice-3.0"
  var engine: VoiceEngine? = .realtime
  var model = Self.defaultModel
  var voice = CallVoice.default
  var instructions: String
  var tools: [RealtimeFunctionTool]
  var transcriptionModel = "gpt-live-transcribe"
  /// Without a language, short sounds transcribe as other scripts ("嗯").
  var transcriptionLanguages = ["en"]
  /// Semantic turn detection waits for a finished thought instead of a fixed
  /// silence, so a pause mid-sentence doesn't end the user's turn.
  var turnEagerness = "low"
  /// Raise to Talk: whether the call starts at the ear (receiver) rather than on the speaker.
  var isAtEar = false
  /// The server brokering the session through `POST /api/experimental/voice/session`.
  var serverVoice: OpenCodeServer? = nil
  /// The provider the broker runs, while a server brokers the session.
  var provider: ServerVoiceProvider = .openAI
  /// GPT-Live: who runs its delegations (Server Voice runs the delegator on
  /// the server's key through Responses delegation).
  var liveDelegation: LiveDelegation = .client
  /// OpenCode Session Delegator: sends unbound spoken updates (`delegationID == nil`)
  /// via `session.instructions.append` and runs the 900 ms action-claim backstop.
  var unboundSpeechUsesInstructions = false

  func liveSessionConfig(input: [LiveInputMessage] = []) -> LiveSessionConfig {
    LiveSessionConfig(
      model: model == Self.defaultModel ? LiveSessionConfig.defaultModel : model,
      voice: voice,
      instructions: instructions,
      input: input,
      isAtEar: isAtEar,
      serverVoice: serverVoice,
      delegation: liveDelegation,
      unboundSpeechUsesInstructions: unboundSpeechUsesInstructions
    )
  }

  /// The socket address: the model rides in the query on both services.
  var webSocketURL: URL? {
    var components = URLComponents(string: engine == .grok ? "wss://api.x.ai/v1/realtime" : "wss://api.openai.com/v1/realtime")
    components?.queryItems = [URLQueryItem(name: "model", value: model)]
    return components?.url
  }

  /// The `session.update` payload. Server-driven turns: the model responds
  /// when the turn ends and cancels itself on barge-in. No server noise
  /// reduction: the device's voice processing already cleans the input, and
  /// stacking both clipped soft syllables.
  var sessionUpdate: RealtimeJSON { sessionUpdate(includeAudioFormat: true) }

  /// WebRTC negotiates the audio format in SDP, so its updates leave it out.
  func sessionUpdate(includeAudioFormat: Bool) -> RealtimeJSON {
    .object([
      "type": .string("session.update"),
      "session": sessionPayload(includeAudioFormat: includeAudioFormat),
    ])
  }

  func sessionPayload(includeAudioFormat: Bool) -> RealtimeJSON {
    if engine == .grok { return grokSessionPayload }
    var input: [String: RealtimeJSON] = [
      "transcription": .object([
        "model": .string(transcriptionModel),
        "languages": .array(transcriptionLanguages.map { .string($0) }),
      ]),
      "turn_detection": .object([
        "type": .string("semantic_vad"),
        "eagerness": .string(turnEagerness),
        "create_response": .bool(true),
        "interrupt_response": .bool(true),
      ]),
    ]
    var output: [String: RealtimeJSON] = ["voice": .string(voice.rawValue)]
    if includeAudioFormat {
      input["format"] = .object(["type": .string("audio/pcm"), "rate": .number(24_000)])
      output["format"] = .object(["type": .string("audio/pcm"), "rate": .number(24_000)])
    }
    return .object([
        "type": .string("realtime"),
        "model": .string(model),
        "instructions": .string(instructions),
        "output_modalities": .array([.string("audio")]),
        "tool_choice": .string("auto"),
        "tools": .array(tools.map(Self.toolJSON)),
        "audio": .object(["input": .object(input), "output": .object(output)]),
    ])
  }

  /// Grok Voice's documented shape: voice and turn detection at the top and no
  /// session type; it transcribes the user's turns without being asked. Its
  /// turn detection is `server_vad` only; the model is in the socket's query.
  private var grokSessionPayload: RealtimeJSON {
    let format: RealtimeJSON = .object(["type": .string("audio/pcm"), "rate": .number(24_000)])
    return .object([
      "voice": .string(voice.rawValue),
      "instructions": .string(instructions),
      "turn_detection": .object(["type": .string("server_vad")]),
      "tools": .array(tools.map(Self.toolJSON)),
      "audio": .object([
        "input": .object(["format": format]),
        "output": .object(["format": format]),
      ]),
    ])
  }

  private static func toolJSON(_ tool: RealtimeFunctionTool) -> RealtimeJSON {
    .object([
      "type": .string("function"),
      "name": .string(tool.name),
      "description": .string(tool.description),
      "parameters": tool.parameters,
    ])
  }
}

nonisolated enum RealtimeCommand: Equatable, Sendable {
  case sessionUpdate(RealtimeSessionConfig)
  /// PCM16 mono 24 kHz.
  case appendAudio(Data)
  /// Ends the user's turn now (muting mid-sentence sends no more audio to detect it).
  case commitAudio
  case functionOutput(callID: String, output: String)
  case truncate(itemID: String, audioEndMilliseconds: Int)
  case responseCreate
  case responseCancel
  /// Context the model reads but nobody said: continuity after a reconnect,
  /// or a result whose tool call belonged to an earlier session.
  case systemMessage(String)

  var json: RealtimeJSON {
    switch self {
    case let .sessionUpdate(config):
      return config.sessionUpdate
    case let .appendAudio(data):
      return .object(["type": .string("input_audio_buffer.append"), "audio": .string(data.base64EncodedString())])
    case .commitAudio:
      return .object(["type": .string("input_audio_buffer.commit")])
    case let .functionOutput(callID, output):
      return .object([
        "type": .string("conversation.item.create"),
        "item": .object([
          "type": .string("function_call_output"),
          "call_id": .string(callID),
          "output": .string(output),
        ]),
      ])
    case let .truncate(itemID, audioEndMilliseconds):
      return .object([
        "type": .string("conversation.item.truncate"),
        "item_id": .string(itemID),
        "content_index": .number(0),
        "audio_end_ms": .number(Double(audioEndMilliseconds)),
      ])
    case .responseCreate:
      return .object(["type": .string("response.create")])
    case .responseCancel:
      return .object(["type": .string("response.cancel")])
    case let .systemMessage(text):
      return .object([
        "type": .string("conversation.item.create"),
        "item": .object([
          "type": .string("message"),
          "role": .string("system"),
          "content": .array([.object(["type": .string("input_text"), "text": .string(text)])]),
        ]),
      ])
    }
  }

  func encoded() throws -> Data {
    try JSONEncoder().encode(json)
  }
}

nonisolated enum RealtimeServerEvent: Equatable, Sendable {
  /// `expiresAt` is when the service will end this session (60 minutes after it opened).
  case sessionCreated(expiresAt: Date?)
  case speechStarted
  case speechStopped
  case inputTranscript(itemID: String, text: String, final: Bool)
  case outputAudio(responseID: String?, itemID: String?, pcm: Data)
  case outputTranscriptDelta(itemID: String?, delta: String)
  case outputTranscriptDone(itemID: String?, text: String)
  case functionCall(callID: String, name: String, arguments: RealtimeJSON)
  case responseCreated(id: String?)
  case responseDone(id: String?)
  case error(RealtimeServerError)
  /// From the WebRTC transport, not the service: the path is losing or
  /// delaying audio (true), or healthy again.
  case linkQuality(poor: Bool)
  case ignored

  private struct Envelope: Decodable {
    var type: String
    var item_id: String?
    var response_id: String?
    var transcript: String?
    var delta: String?
    var call_id: String?
    var name: String?
    var arguments: String?
    var response: ResponsePayload?
    var error: ErrorPayload?
    var session: SessionPayload?

    struct SessionPayload: Decodable {
      var expires_at: Double?
    }

    struct ResponsePayload: Decodable {
      var id: String?
    }

    struct ErrorPayload: Decodable {
      var message: String?
      var code: String?
      var type: String?
    }
  }

  static func decode(_ data: Data) throws -> RealtimeServerEvent {
    let envelope = try JSONDecoder().decode(Envelope.self, from: data)
    switch envelope.type {
    case "session.created":
      return .sessionCreated(expiresAt: envelope.session?.expires_at.map { Date(timeIntervalSince1970: $0) })
    case "input_audio_buffer.speech_started":
      return .speechStarted
    case "input_audio_buffer.speech_stopped":
      return .speechStopped
    case "conversation.item.input_audio_transcription.completed":
      return .inputTranscript(itemID: envelope.item_id ?? "", text: envelope.transcript ?? "", final: true)
    case "conversation.item.input_audio_transcription.delta":
      return .inputTranscript(itemID: envelope.item_id ?? "", text: envelope.delta ?? "", final: false)
    case "response.output_audio.delta":
      guard let encoded = envelope.delta, let pcm = Data(base64Encoded: encoded) else {
        return .ignored
      }
      return .outputAudio(responseID: envelope.response_id, itemID: envelope.item_id, pcm: pcm)
    case "response.output_audio_transcript.delta":
      return .outputTranscriptDelta(itemID: envelope.item_id, delta: envelope.delta ?? "")
    case "response.output_audio_transcript.done":
      return .outputTranscriptDone(itemID: envelope.item_id, text: envelope.transcript ?? "")
    case "response.function_call_arguments.done":
      let arguments = envelope.arguments.flatMap { $0.data(using: .utf8) }
        .flatMap { try? JSONDecoder().decode(RealtimeJSON.self, from: $0) } ?? .object([:])
      return .functionCall(callID: envelope.call_id ?? "", name: envelope.name ?? "", arguments: arguments)
    case "response.created":
      return .responseCreated(id: envelope.response?.id)
    case "response.done":
      return .responseDone(id: envelope.response?.id)
    case "error":
      return .error(RealtimeServerError(
        message: envelope.error?.message ?? "The voice service reported an error.",
        code: envelope.error?.code,
        type: envelope.error?.type
      ))
    default:
      return .ignored
    }
  }
}

nonisolated struct RealtimeServerError: Equatable, Sendable {
  var message: String
  var code: String?
  var type: String?

  enum Disposition: Equatable, Sendable {
    /// A race the call shrugs off (a truncate after a short item drained, a
    /// cancel crossing `response.done`): log it, show nothing.
    case harmless
    /// The session hit its time limit; the call has ended.
    case sessionExpired
    /// The credentials or account can't continue.
    case fatal

    static func classify(type: String?, code: String?, message: String?) -> Self {
      let classification = [type, code, message].compactMap { $0?.lowercased() }.joined(separator: " ")
      if code == "session_expired" || code == "expired" || classification.contains("maximum duration") {
        return .sessionExpired
      }
      let fatalMarkers = [
        "authentication", "invalid_api_key", "api key", "permission", "insufficient_quota", "quota", "billing",
        "model_not_found",
      ]
      return fatalMarkers.contains(where: classification.contains) ? .fatal : .harmless
    }
  }

  var disposition: Disposition {
    .classify(type: type, code: code, message: message)
  }
}
