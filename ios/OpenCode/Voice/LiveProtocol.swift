import Foundation

/// Which voice engine new calls use.
nonisolated enum VoiceEngine: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
  case gptLive = "gpt-live"
  case realtime = "realtime"
  /// xAI's Grok Voice. It speaks the Realtime protocol, so it runs on the
  /// Realtime coordinator and delegates straight into the session on screen.
  case grok = "grok"

  var id: Self { self }

  var title: String {
    switch self {
    case .gptLive: "GPT-Live"
    case .realtime: "Realtime"
    case .grok: "Grok Voice"
    }
  }

  var modelID: String {
    switch self {
    case .gptLive: LiveSessionConfig.defaultModel
    case .realtime: RealtimeSessionConfig.defaultModel
    case .grok: RealtimeSessionConfig.grokModel
    }
  }

  var provider: VoiceProvider {
    switch self {
    case .gptLive, .realtime: .openAI
    case .grok: .xAI
    }
  }

  /// How the voice model names itself when asked (Realtime and Grok Voice;
  /// GPT-Live's instructions have their own).
  var selfDescription: String {
    switch self {
    case .gptLive: "GPT-Live (\(modelID))"
    case .realtime: "the Realtime model (\(modelID))"
    case .grok: "Grok Voice (\(modelID)) from xAI"
    }
  }

  /// The saved key this engine's calls use.
  func apiKey(openAI: String?, xAI: String?) -> String? {
    switch provider {
    case .openAI: openAI
    case .xAI: xAI
    }
  }

  /// Whether this engine's saved key is non-empty and matches the stored
  /// preflight fingerprint for this engine's model.
  func hasVerifiedAPIKey(openAI: String?, xAI: String?, verifiedFingerprint: String?) -> Bool {
    let key = (apiKey(openAI: openAI, xAI: xAI) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty, let verifiedFingerprint else { return false }
    return verifiedFingerprint == VoiceKeyFingerprint.make(key: key, model: modelID)
  }

  /// The engine to move to during the one-time GPT-Live default migration:
  /// Realtime always moves (same OpenAI provider); Grok Voice moves only when
  /// the saved OpenAI key is already verified for GPT-Live, so a Grok-only or
  /// unverified OpenAI setup keeps working.
  func migratedToGPTLive(openAI: String?, verifiedFingerprint: String?) -> Self {
    switch self {
    case .gptLive, .realtime:
      .gptLive
    case .grok:
      Self.gptLive.hasVerifiedAPIKey(openAI: openAI, xAI: nil, verifiedFingerprint: verifiedFingerprint) ? .gptLive : .grok
    }
  }
}

/// Whose API a voice engine calls, and so whose key it needs.
nonisolated enum VoiceProvider: String, Equatable, Sendable {
  case openAI
  case xAI

  var name: String {
    switch self {
    case .openAI: "OpenAI"
    case .xAI: "xAI"
    }
  }
}

/// One startup history item in `session.input` (`live-conversations.md`).
/// Developer and user messages use `input_text`; assistant messages use `output_text`.
nonisolated struct LiveInputMessage: Equatable, Sendable {
  enum Role: String, Equatable, Sendable, Codable {
    case developer, user, assistant
  }

  var role: Role
  var text: String

  var json: RealtimeJSON {
    let partType = role == .assistant ? "output_text" : "input_text"
    return .object([
      "type": .string("message"),
      "role": .string(role.rawValue),
      "content": .array([
        .object(["type": .string(partType), "text": .string(text)]),
      ]),
    ])
  }
}

/// Who runs GPT-Live's delegations (`live-delegation.md`): the app (`client`),
/// or a Responses model OpenAI runs with the session's own key (`responses`),
/// which Server Voice uses so the phone needs no key. Either way the phone
/// runs the delegator's OpenCode tools.
nonisolated enum LiveDelegation: Equatable, Sendable {
  case client
  case responses(LiveResponsesDelegation)

  var json: RealtimeJSON {
    switch self {
    case .client:
      .object(["type": .string("client")])
    case let .responses(backend):
      .object(["type": .string("responses"), "responses": backend.json])
    }
  }
}

/// `delegation.responses`: the backend model, its prompt, and its tools.
nonisolated struct LiveResponsesDelegation: Equatable, Sendable {
  var model: String
  var instructions: String
  /// Function tools, Responses shape (`{type: "function", name, description, parameters, strict}`).
  var tools: RealtimeJSON
  var reasoningEffort: String?

  var json: RealtimeJSON {
    var backend: [String: RealtimeJSON] = [
      "model": .string(model),
      "instructions": .string(instructions),
      "tools": tools,
    ]
    if let reasoningEffort {
      backend["reasoning"] = .object(["effort": .string(reasoningEffort)])
    }
    return .object(backend)
  }
}

/// OpenAI GPT-Live session startup configuration (`wss://api.openai.com/v1/live/sessions`).
nonisolated struct LiveSessionConfig: Equatable, Sendable {
  static let defaultModel = "gpt-live-1.1"
  var model = Self.defaultModel
  var voice = CallVoice.default
  var instructions: String
  var input: [LiveInputMessage] = []
  var sampleRate = 24_000
  /// Raise to Talk: whether the call starts at the ear (receiver) rather than on the speaker.
  var isAtEar = false
  /// The server brokering the session through `POST /api/experimental/voice/session`.
  var serverVoice: OpenCodeServer? = nil
  var delegation: LiveDelegation = .client
  /// OpenCode Session Delegator: sends unbound spoken updates (`delegationID == nil`)
  /// via `session.instructions.append` because GPT-Live (measured on `gpt-live-1`) rejects `commentary`
  /// without an active `delegation_id`.
  var unboundSpeechUsesInstructions = false

  func sessionStart(eventID: String = "event_start") -> RealtimeJSON {
    .object([
      "type": .string("session.start"),
      "event_id": .string(eventID),
      "session": sessionPayload(includeAudioFormat: true),
    ])
  }

  /// The `session` object. WebRTC negotiates the audio format in SDP, so it
  /// leaves `audio.format` out.
  func sessionPayload(includeAudioFormat: Bool) -> RealtimeJSON {
    var audio: [String: RealtimeJSON] = ["output": .object(["voice": .string(voice.rawValue)])]
    if includeAudioFormat {
      audio["format"] = .object(["type": .string("audio/pcm"), "rate": .number(Double(sampleRate))])
    }
    var session: [String: RealtimeJSON] = [
      "model": .string(model),
      "instructions": .string(instructions),
      "audio": .object(audio),
      "delegation": delegation.json,
    ]
    if !input.isEmpty {
      session["input"] = .array(Array(input.prefix(128)).map(\.json))
    }
    return .object(session)
  }
}

nonisolated enum LiveCommand: Equatable, Sendable {
  case sessionStart(LiveSessionConfig, eventID: String = "event_start")
  /// Mono PCM16 little-endian at 24 kHz; must be an even number of bytes.
  case appendAudio(Data)
  case appendInstructions(eventID: String, delegationID: String?, content: String)
  case appendThinking(eventID: String, delegationID: String?, content: String)
  case appendCommentary(eventID: String, delegationID: String?, content: String)
  case mute(eventID: String)
  case unmute(eventID: String)
  case close(eventID: String = "event_close")
  /// Responses delegation: a new prompt for the backend (`session.update`).
  case updateDelegatorInstructions(eventID: String, instructions: String)
  /// Responses delegation: an item for the backend, such as a tool result.
  case responseItemCreate(eventID: String, item: RealtimeJSON)
  /// Responses delegation: continue the backend once every tool result is in.
  case responseCreate(eventID: String)

  var json: RealtimeJSON {
    switch self {
    case let .sessionStart(config, eventID):
      return config.sessionStart(eventID: eventID)
    case let .appendAudio(data):
      let evenCount = data.count - (data.count % 2)
      let aligned = evenCount == data.count ? data : data.prefix(evenCount)
      return .object([
        "type": .string("session.input_audio.append"),
        "audio": .string(aligned.base64EncodedString()),
      ])
    case let .appendInstructions(eventID, delegationID, content):
      return Self.appendJSON(
        type: "session.instructions.append",
        eventID: eventID,
        delegationID: delegationID,
        content: content
      )
    case let .appendThinking(eventID, delegationID, content):
      return Self.appendJSON(
        type: "session.thinking.append",
        eventID: eventID,
        delegationID: delegationID,
        content: content
      )
    case let .appendCommentary(eventID, delegationID, content):
      return Self.appendJSON(
        type: "session.commentary.append",
        eventID: eventID,
        delegationID: delegationID,
        content: content
      )
    case let .mute(eventID):
      return .object([
        "type": .string("session.input_audio.mute"),
        "event_id": .string(eventID),
      ])
    case let .unmute(eventID):
      return .object([
        "type": .string("session.input_audio.unmute"),
        "event_id": .string(eventID),
      ])
    case let .close(eventID):
      return .object([
        "type": .string("session.close"),
        "event_id": .string(eventID),
      ])
    case let .updateDelegatorInstructions(eventID, instructions):
      return .object([
        "type": .string("session.update"),
        "event_id": .string(eventID),
        "session": .object([
          "delegation": .object([
            "type": .string("responses"),
            "responses": .object(["instructions": .string(instructions)]),
          ]),
        ]),
      ])
    case let .responseItemCreate(eventID, item):
      return .object([
        "type": .string("response.item.create"),
        "event_id": .string(eventID),
        "item": item,
      ])
    case let .responseCreate(eventID):
      return .object([
        "type": .string("response.create"),
        "event_id": .string(eventID),
      ])
    }
  }

  private static func appendJSON(
    type: String,
    eventID: String,
    delegationID: String?,
    content: String
  ) -> RealtimeJSON {
    .object([
      "type": .string(type),
      "event_id": .string(eventID),
      "delegation_id": delegationID.map(RealtimeJSON.string) ?? .null,
      "content": .string(content),
    ])
  }

  func encoded() throws -> Data {
    try JSONEncoder().encode(json)
  }
}

/// Splits or summarizes `session.*.append` text to stay within GPT-Live's
/// 500-token per-append limit (`live-delegation.md`).
nonisolated enum LiveContentChunker {
  /// Conservative character ceiling well under 500 tokens even for dense prose.
  static let maxCharactersPerAppend = 1_400

  /// Cleans up a session reply for spoken commentary and splits it into
  /// chunks within the 500-token limit. Every chunk is kept, so a long reply
  /// is read in full; `VoiceHandoff.replyLimit` bounds its length.
  static func commentaryChunks(from rawOutput: String, maxCharacters: Int = maxCharactersPerAppend) -> [String] {
    var text = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("[COMPLETE]") {
      text = String(text.dropFirst("[COMPLETE]".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    text = collapseCodeBlocks(in: text)
    return chunks(text, maxCharacters: maxCharacters)
  }

  /// Splits arbitrary text into chunks of at most `maxCharacters`, preferring
  /// paragraph, newline, sentence, or word boundaries.
  static func chunks(_ text: String, maxCharacters: Int = maxCharactersPerAppend) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, maxCharacters > 0 else { return [] }
    guard trimmed.count > maxCharacters else { return [trimmed] }

    var remaining = trimmed[...]
    var result: [String] = []
    while !remaining.isEmpty {
      remaining = remaining.drop(while: \.isWhitespace)
      guard !remaining.isEmpty else { break }
      if remaining.count <= maxCharacters {
        result.append(String(remaining))
        break
      }
      let windowEnd = remaining.index(remaining.startIndex, offsetBy: maxCharacters)
      let window = remaining[..<windowEnd]
      let splitAt = bestBoundary(in: window) ?? windowEnd
      let chunk = remaining[..<splitAt].trimmingCharacters(in: .whitespacesAndNewlines)
      if !chunk.isEmpty { result.append(chunk) }
      remaining = remaining[splitAt...]
    }
    return result
  }

  private static func bestBoundary(in window: Substring) -> Substring.Index? {
    let minOffset = max(1, window.count / 3)
    let floor = window.index(window.startIndex, offsetBy: minOffset)
    if let newline = window[floor...].lastIndex(of: "\n") {
      return window.index(after: newline)
    }
    for index in window[floor...].indices.reversed() {
      let char = window[index]
      if char == "." || char == "!" || char == "?" {
        let next = window.index(after: index)
        if next == window.endIndex || window[next].isWhitespace {
          return next
        }
      }
    }
    if let space = window[floor...].lastIndex(where: \.isWhitespace) {
      return space
    }
    return nil
  }

  static func collapseCodeBlocks(in text: String) -> String {
    guard text.contains("```") else { return text }
    var output = ""
    var remainder = text[...]
    while let open = remainder.range(of: "```") {
      output += remainder[..<open.lowerBound]
      let afterOpen = remainder[open.upperBound...]
      if let close = afterOpen.range(of: "```") {
        remainder = afterOpen[close.upperBound...]
      } else {
        remainder = ""
      }
    }
    output += remainder
    let cleaned = output.trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? "The session returned a code block in the transcript." : cleaned
  }
}

nonisolated enum LiveAppendKind: String, Equatable, Sendable {
  case instructions
  case thinking
  case commentary
}

nonisolated enum LiveCloseReason: Equatable, Sendable {
  case closeRequested
  case expired
  case content
  case remoteHangup
  case connectionLost
  case other(String)

  init(rawValue: String?) {
    switch rawValue {
    case "close_requested": self = .closeRequested
    case "expired": self = .expired
    case "content": self = .content
    case "remote_hangup": self = .remoteHangup
    case "connection_lost": self = .connectionLost
    case let value?: self = .other(value)
    case nil: self = .other("unknown")
    }
  }

  var rawValue: String {
    switch self {
    case .closeRequested: "close_requested"
    case .expired: "expired"
    case .content: "content"
    case .remoteHangup: "remote_hangup"
    case .connectionLost: "connection_lost"
    case let .other(value): value
    }
  }
}

nonisolated enum LiveServerEvent: Equatable, Sendable {
  case sessionStarted(id: String, expiresAt: Date?)
  case inputTranscriptDelta(delta: String, startMilliseconds: Int?, endMilliseconds: Int?)
  case outputTranscriptDelta(delta: String, startMilliseconds: Int?, endMilliseconds: Int?)
  case outputAudio(pcm: Data, startMilliseconds: Int?, endMilliseconds: Int?)
  case delegationCreated(id: String, target: String, offsetMilliseconds: Int?)
  /// Responses delegation: one event from the backend's stream (`response.event`).
  case responseEvent(delegationID: String?, LiveResponseEvent)
  case inputAudioMuted(clientEventID: String?)
  case inputAudioUnmuted(clientEventID: String?)
  case contextAppended(kind: LiveAppendKind, clientEventID: String?, startMilliseconds: Int?, endMilliseconds: Int?)
  case usageUpdated(seconds: Int, contextUsageRatio: Double?)
  case sessionClosed(reason: LiveCloseReason, usageSeconds: Int?)
  case error(LiveServerError)
  /// From the WebRTC transport, not the service: the path is losing or
  /// delaying audio (true), or healthy again.
  case linkQuality(poor: Bool)
  case ignored

  private struct Envelope: Decodable {
    var type: String
    var client_event_id: String?
    var delta: String?
    var start_ms: Int?
    var end_ms: Int?
    var offset_ms: Int?
    var reason: String?
    var session: SessionPayload?
    var delegation: DelegationPayload?
    var usage: UsagePayload?
    var context_window: ContextWindowPayload?
    var error: ErrorPayload?
    var delegation_id: String?
    var event: LiveResponseEvent?

    struct SessionPayload: Decodable {
      var id: String?
      var expires_at: Double?
    }

    struct DelegationPayload: Decodable {
      var id: String?
      var target: String?
    }

    struct UsagePayload: Decodable {
      var seconds: Int?
    }

    struct ContextWindowPayload: Decodable {
      var usage_ratio: Double?
    }

    struct ErrorPayload: Decodable {
      var message: String?
      var code: String?
      var type: String?
      var client_event_id: String?
    }
  }

  static func decode(_ data: Data) throws -> LiveServerEvent {
    let envelope = try JSONDecoder().decode(Envelope.self, from: data)
    switch envelope.type {
    case "session.started":
      return .sessionStarted(
        id: envelope.session?.id ?? "",
        expiresAt: envelope.session?.expires_at.map { Date(timeIntervalSince1970: $0) }
      )
    case "session.input_transcript.delta":
      return .inputTranscriptDelta(
        delta: envelope.delta ?? "",
        startMilliseconds: envelope.start_ms,
        endMilliseconds: envelope.end_ms
      )
    case "session.output_transcript.delta":
      return .outputTranscriptDelta(
        delta: envelope.delta ?? "",
        startMilliseconds: envelope.start_ms,
        endMilliseconds: envelope.end_ms
      )
    case "session.output_audio.delta":
      guard let encoded = envelope.delta, let pcm = Data(base64Encoded: encoded) else {
        return .ignored
      }
      return .outputAudio(pcm: pcm, startMilliseconds: envelope.start_ms, endMilliseconds: envelope.end_ms)
    case "session.delegation.created":
      return .delegationCreated(
        id: envelope.delegation?.id ?? "",
        target: envelope.delegation?.target ?? "client",
        offsetMilliseconds: envelope.offset_ms
      )
    case "response.event":
      guard let event = envelope.event, event != .ignored else { return .ignored }
      return .responseEvent(delegationID: envelope.delegation_id, event)
    case "session.input_audio.muted":
      return .inputAudioMuted(clientEventID: envelope.client_event_id)
    case "session.input_audio.unmuted":
      return .inputAudioUnmuted(clientEventID: envelope.client_event_id)
    case "session.instructions.appended":
      return .contextAppended(
        kind: .instructions,
        clientEventID: envelope.client_event_id,
        startMilliseconds: envelope.start_ms,
        endMilliseconds: envelope.end_ms
      )
    case "session.thinking.appended":
      return .contextAppended(
        kind: .thinking,
        clientEventID: envelope.client_event_id,
        startMilliseconds: envelope.start_ms,
        endMilliseconds: envelope.end_ms
      )
    case "session.commentary.appended":
      return .contextAppended(
        kind: .commentary,
        clientEventID: envelope.client_event_id,
        startMilliseconds: envelope.start_ms,
        endMilliseconds: envelope.end_ms
      )
    case "session.usage.updated":
      return .usageUpdated(
        seconds: envelope.usage?.seconds ?? 0,
        contextUsageRatio: envelope.context_window?.usage_ratio
      )
    case "session.closed":
      return .sessionClosed(
        reason: LiveCloseReason(rawValue: envelope.reason),
        usageSeconds: envelope.usage?.seconds
      )
    case "error":
      return .error(LiveServerError(
        message: envelope.error?.message ?? "The voice service reported an error.",
        code: envelope.error?.code,
        type: envelope.error?.type,
        clientEventID: envelope.error?.client_event_id
      ))
    default:
      return .ignored
    }
  }
}

/// The parts of a Responses delegation's nested stream the phone acts on
/// (`live-delegation.md`, Handle Responses delegation). Function calls come
/// only from `response.output_item.done`: the forwarded lifecycle snapshots
/// carry an empty `output`.
nonisolated enum LiveResponseEvent: Equatable, Sendable, Decodable {
  case created(responseID: String)
  case functionCall(VoiceDelegator.ToolCall)
  /// The backend's text, which GPT-Live speaks itself.
  case message(String)
  /// `completed`, `failed`, `incomplete`, or `cancelled`, with the reason when it didn't complete.
  case finished(responseID: String?, status: String, error: String?)
  case ignored

  private struct Payload: Decodable {
    var type: String?
    var response: Response?
    var item: Item?
    var message: String?
    var code: String?

    struct Response: Decodable {
      var id: String?
      var status: String?
      var error: Detail?
      var incomplete_details: Incomplete?
    }

    struct Detail: Decodable {
      var message: String?
      var code: String?
    }

    struct Incomplete: Decodable {
      var reason: String?
    }

    struct Item: Decodable {
      var type: String?
      var call_id: String?
      var name: String?
      var arguments: String?
      var content: [Content]?
    }

    struct Content: Decodable {
      var type: String?
      var text: String?
    }
  }

  init(from decoder: any Decoder) throws {
    guard let payload = try? Payload(from: decoder), let type = payload.type else {
      self = .ignored
      return
    }
    switch type {
    case "response.created":
      self = payload.response?.id.map { .created(responseID: $0) } ?? .ignored
    case "response.output_item.done":
      guard let item = payload.item else { self = .ignored; return }
      switch item.type {
      case "function_call":
        guard let callID = item.call_id, let name = item.name else { self = .ignored; return }
        self = .functionCall(VoiceDelegator.ToolCall(callID: callID, name: name, arguments: item.arguments ?? "{}"))
      case "message":
        let text = (item.content ?? [])
          .filter { $0.type == "output_text" }
          .compactMap(\.text)
          .joined(separator: " ")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        self = text.isEmpty ? .ignored : .message(text)
      default:
        self = .ignored
      }
    case "response.completed", "response.failed", "response.incomplete", "response.cancelled":
      let status = payload.response?.status ?? String(type.dropFirst("response.".count))
      let error = payload.response?.error?.message ?? payload.response?.incomplete_details?.reason
      self = .finished(responseID: payload.response?.id, status: status, error: error)
    case "error":
      self = .finished(responseID: nil, status: "failed", error: payload.message ?? payload.code ?? "The delegator reported an error.")
    default:
      self = .ignored
    }
  }
}

nonisolated struct LiveServerError: Equatable, Sendable {
  var message: String
  var code: String?
  var type: String?
  var clientEventID: String?

  var disposition: RealtimeServerError.Disposition {
    .classify(type: type, code: code, message: message)
  }

  /// `live-conversations.md`: non-terminal moderation/output errors cut off
  /// assistant audio for the remainder of its current speech without ending
  /// the session; rejected client commands carry `clientEventID` instead.
  var cutsOffOutputAudio: Bool {
    guard clientEventID == nil, disposition == .harmless else { return false }
    let classification = [type, code, message].compactMap { $0?.lowercased() }.joined(separator: " ")
    let markers = ["moderation", "content_filter", "safety", "output_audio", "interrupted", "cut_off", "truncated"]
    return markers.contains(where: classification.contains) || code == nil
  }
}
