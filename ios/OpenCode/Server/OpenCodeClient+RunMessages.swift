import Foundation

/// A message as a voice watch reads a run: its text, the background
/// subagents it launched, and the subagent whose completion it reports.
nonisolated struct OpenCodeRunMessage: Equatable, Sendable {
  struct Launch: Equatable, Sendable {
    var sessionID: String
    var description: String?
  }

  struct ToolCall: Equatable, Sendable {
    var id: String
    var name: String
    var input: OpenCodeJSONValue
  }

  var id: String
  var type: String
  var text = ""
  var launches: [Launch] = []
  /// A `synthetic` subagent completion: the child session it reports.
  var completedChildID: String? = nil
  var toolCalls: [ToolCall] = []
}

nonisolated struct OpenCodeRunMessagesPage: Equatable, Sendable {
  /// Oldest first.
  var messages: [OpenCodeRunMessage]
  /// The cursor of the older page, nil at the start of the history.
  var next: String?
}

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestRunMessages(_ server: OpenCodeServer, _ sessionID: String, _ cursor: String?) async throws(OpenCodeClientError) -> OpenCodeRunMessagesPage {
    let response = try await perform(
      path: "/api/session/\(sessionID)/message",
      query: [URLQueryItem(name: "limit", value: "40"),
              cursor.map { URLQueryItem(name: "cursor", value: $0) } ?? URLQueryItem(name: "order", value: "desc")],
      server: server
    )
    return try response.decoding { data throws(OpenCodeClientError) in try decodeRunMessages(data) }
  }

  /// A newest-first `/message` page, oldest first. Parts it can't read are
  /// skipped: a launch it misses is only unwatched, never a failed read.
  nonisolated static func decodeRunMessages(_ data: Data) throws(OpenCodeClientError) -> OpenCodeRunMessagesPage {
    struct Payload: Decodable {
      struct Message: Decodable {
        struct Part: Decodable {
          struct State: Decodable {
            var input: OpenCodeJSONValue?
            var metadata: [String: OpenCodeJSONValue]?
          }
          var id: String?
          var type: String
          var text: String?
          var name: String?
          var state: State?
          private enum CodingKeys: String, CodingKey { case id, type, text, name, state }
          init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            id = type == "tool" ? try? c.decodeIfPresent(String.self, forKey: .id) : nil
            text = type == "text" ? try? c.decodeIfPresent(String.self, forKey: .text) : nil
            name = type == "tool" ? try? c.decodeIfPresent(String.self, forKey: .name) : nil
            state = type == "tool" ? try? c.decodeIfPresent(State.self, forKey: .state) : nil
          }
        }
        var id: String
        var type: String
        var text: String?
        var content: [Part]?
        var metadata: [String: OpenCodeJSONValue]?
        private enum CodingKeys: String, CodingKey { case id, type, text, content, metadata }
        init(from decoder: any Decoder) throws {
          let c = try decoder.container(keyedBy: CodingKeys.self)
          id = try c.decode(String.self, forKey: .id)
          type = try c.decode(String.self, forKey: .type)
          text = try? c.decodeIfPresent(String.self, forKey: .text)
          content = try? c.decodeIfPresent([Part].self, forKey: .content)
          metadata = try? c.decodeIfPresent([String: OpenCodeJSONValue].self, forKey: .metadata)
        }
      }
      struct Cursor: Decodable { var next: String? }
      var data: [Message]
      var cursor: Cursor?
    }
    let payload = try decoded(Payload.self, from: data, describing: "transcript")
    let messages = payload.data.reversed().map { message in
      let parts = (message.content ?? []).compactMap(\.text).joined(separator: "\n")
      let text = message.type == "user" ? (message.text?.nonEmpty ?? parts) : message.type == "assistant" ? parts : ""
      let launches = (message.content ?? []).compactMap { part -> OpenCodeRunMessage.Launch? in
        let input = part.state?.input?.object
        guard part.type == "tool", part.name == "subagent" || part.name == "task",
              input?["notify"] != .bool(false),
              part.state?.metadata?["status"] == .string("running") || input?["background"] == .bool(true),
              let sessionID = part.state?.metadata?["sessionID"]?.string
        else { return nil }
        return .init(sessionID: sessionID, description: input?["description"]?.string)
      }
      let toolCalls = (message.content ?? []).enumerated().compactMap { index, part -> OpenCodeRunMessage.ToolCall? in
        guard part.type == "tool",
              let name = part.name,
              name.hasPrefix("ios_voice_")
        else { return nil }
        return .init(
          id: part.id ?? "\(message.id)-tool-\(index)",
          name: name,
          input: (part.state?.input ?? .object([:])).bounded()
        )
      }
      let child = message.type == "synthetic" && message.metadata?["source"]?.string == "subagent"
        ? message.metadata?["childID"]?.string
        : nil
      return OpenCodeRunMessage(
        id: message.id,
        type: message.type,
        text: text.trimmingCharacters(in: .whitespacesAndNewlines),
        launches: launches,
        completedChildID: child,
        toolCalls: toolCalls
      )
    }
    return OpenCodeRunMessagesPage(messages: messages, next: payload.cursor?.next)
  }
}
