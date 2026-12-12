import Foundation
import Synchronization

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestTranscript(
    _ server: OpenCodeServer,
    sessionID: String,
    limit: Int
  ) async throws(OpenCodeClientError) -> [OpenCodeTranscriptItem] {
    LabMarks.mark("transcript_request", sessionID: sessionID)
    let data = try await perform(
      path: "/api/session/\(sessionID)/message",
      query: [
        URLQueryItem(name: "order", value: "desc"),
        URLQueryItem(name: "limit", value: "\(limit)"),
      ],
      server: server
    )
    LabMarks.mark("transcript_response", sessionID: sessionID)
    LabMarks.mark("transcript_bytes(\(data.count))", sessionID: sessionID)
    LabMarks.mark("transcript_decode_start", sessionID: sessionID)
    let items = try decodeTranscript(data)
    LabMarks.mark("transcript_decode_end", sessionID: sessionID)
    return items
  }

  @concurrent
  static func requestMessage(
    _ server: OpenCodeServer,
    sessionID: String,
    messageID: String
  ) async throws(OpenCodeClientError) -> [OpenCodeTranscriptItem] {
    LabMarks.mark("message_request", sessionID: sessionID)
    let data = try await perform(
      path: "/api/session/\(sessionID)/message/\(messageID)",
      server: server
    )
    LabMarks.mark("message_response", sessionID: sessionID)
    LabMarks.mark("message_bytes(\(data.count))", sessionID: sessionID)
    let message = try decoded(DataPayload<MessagePayload>.self, from: data, describing: "message").data
    return parsedItems(for: message)
  }

  nonisolated static func decodeTranscript(_ data: Data) throws(OpenCodeClientError) -> [OpenCodeTranscriptItem] {
    try decodeTranscriptPage(data).items
  }

  /// Messages per older page: two of the reader's top-edge steps
  /// (`showEarlierTapped`), so every other step pages from memory.
  static let historyPageLimit = 80

  @concurrent
  static func requestHistoryPage(_ server: OpenCodeServer, _ sessionID: String, _ cursor: String?) async throws(OpenCodeClientError) -> OpenCodeTranscriptPage {
    LabMarks.mark("history_page_request", sessionID: sessionID)
    let data = try await perform(
      path: "/api/session/\(sessionID)/message",
      query: [URLQueryItem(name: "limit", value: "\(historyPageLimit)"),
              cursor.map { URLQueryItem(name: "cursor", value: $0) } ?? URLQueryItem(name: "order", value: "desc")],
      // 80 messages can be a few hundred KB on a slow link.
      timeout: 20,
      server: server
    )
    LabMarks.mark("history_page_response", sessionID: sessionID)
    LabMarks.mark("history_page_bytes(\(data.count))", sessionID: sessionID)
    LabMarks.mark("history_page_decode_start", sessionID: sessionID)
    let page = try decodeTranscriptPage(data)
    LabMarks.mark("history_page_decode_end", sessionID: sessionID)
    return page
  }

  nonisolated static func decodeTranscriptPage(_ data: Data) throws(OpenCodeClientError) -> OpenCodeTranscriptPage {
    let payload = try decoded(MessagesPayload.self, from: data, describing: "transcript")
    let next = payload.cursor?.next
    TranscriptContextCapture.current?.record(contextUsage(from: payload), nextCursor: next)
    return OpenCodeTranscriptPage(items: payload.data.reversed().flatMap(parsedItems(for:)), next: next)
  }

  /// Rows parsed from messages already read, keyed by message ID and the
  /// message's content: a refresh of 30 messages where one changed parses
  /// (Markdown, syntax highlighting) only that one.
  private static let parsedMessages = ParsedMessageCache()

  static func parsedItems(for message: MessagePayload) -> [OpenCodeTranscriptItem] {
    parsedMessages.items(id: message.id, key: message.hashValue) {
      ParsedMessageCache.noteParsed()
      return transcriptItems(for: message)
    }
  }

  /// Benchmarks of a cold decode start from nothing.
  static func clearParsedMessages() { parsedMessages.clear() }

  private static func runErrorText(_ error: ErrorPayload) -> String {
    // Provider errors embed raw JSON; keep only the human-readable prefix.
    let raw = error.message ?? ""
    let human = raw.split(separator: "{").first.map(String.init)?
      .trimmingCharacters(in: CharacterSet(charactersIn: " :")) ?? raw
    let kind = error.type ?? "error"
    return human.isEmpty ? "Run failed: \(kind)" : "Run failed: \(kind) — \(human)"
  }

  /// A run the user stopped ends on this line, never a failure.
  static let stoppedRunText = "Interrupted"

  private static func runError(_ error: ErrorPayload, beforeReply: Bool = false) -> OpenCodeRunError {
    OpenCodeRunError(type: error.type ?? "unknown", message: error.message ?? "", status: error.status, beforeReply: beforeReply)
  }

  private static func transcriptItems(for message: MessagePayload) -> [OpenCodeTranscriptItem] {
    switch message.type {
    case "user":
      var items: [OpenCodeTranscriptItem] = []
      let images = FilePayload.attachedImages(message.files ?? [], messageID: message.id)
      if !images.isEmpty {
        items.append(.userImages(id: "\(message.id)-images", images: images))
      }
      let references = OpenCodePromptPresentation.files(in: message.metadata)
      let inlineFiles = FilePayload.attachedFiles(message.files ?? [], messageID: message.id)
      let files = references.enumerated().map { index, file in
        OpenCodeTranscriptFile(id: "\(message.id)-file-\(index)", name: file.name, mime: file.mime, path: file.path)
      } + inlineFiles
      if !files.isEmpty {
        items.append(.userFiles(id: "\(message.id)-files", files: files))
      }
      let text = OpenCodePromptPresentation.displayText(message.text ?? "", files: references, metadata: message.metadata)
      if let text = text.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
        items.append(.userText(id: message.id, text: text, source: OpenCodePromptSource(text: message.text, metadata: message.metadata)))
      }
      return items

    case "assistant":
      var textOrdinal = 0
      var parts: [OpenCodeTranscriptItem] = (message.content ?? []).compactMap { part in
        switch part.type {
        case "text":
          let partID = "\(message.id)-text-\(textOrdinal)"
          textOrdinal += 1
          guard let text = part.text?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else { return nil }
          return .assistantMarkdown(id: partID, blocks: OpenCodeMarkdownBlock.blocks(from: text))
        case "tool":
          let partID = "\(message.id)-tool-\(part.id ?? "unknown")"
          let state = part.state
          return .tool(id: partID, call: OpenCodeToolCall(
            callID: part.id ?? partID,
            messageID: message.id,
            name: part.name ?? "tool",
            status: .tool(state?.status),
            input: (state?.input ?? .null).bounded(),
            output: OpenCodeToolBounds.output(state?.content?.compactMap { $0.type == "text" ? $0.text : nil } ?? []),
            error: state?.error?.message,
            errorType: state?.error?.type,
            metadata: state?.metadata.map(OpenCodeToolBounds.metadata) ?? [:],
            images: toolImages(in: state?.content, idPrefix: partID),
            movies: toolMovies(in: state?.content, idPrefix: partID),
            startedAt: (part.time?.ran ?? part.time?.created).map { Date(timeIntervalSince1970: $0 / 1_000) },
            completedAt: part.time?.completed.map { Date(timeIntervalSince1970: $0 / 1_000) }
          ))
        default:
          return nil
        }
      }
      if let error = message.error {
        parts.append(.runError(id: "\(message.id)-error", error: runError(error)))
      } else if let retry = message.retry, let error = retry.error {
        parts.append(.runRetry(id: "\(message.id)-retry", retry: OpenCodeRunRetry(
          attempt: retry.attempt ?? 1, at: Date(timeIntervalSince1970: retry.at / 1_000), error: runError(error)
        )))
      }
      return parts

    case "shell":
      return [.tool(id: message.id, call: OpenCodeToolCall(
        callID: message.shellID ?? message.id,
        name: "shell",
        status: .shell(message.status, exit: message.exit),
        input: .object(["command": .string(message.command ?? "")]),
        output: [message.output?.output].compactMap { $0?.bounded(to: 20_000) },
        error: message.status == "killed" ? "Shell was killed" : message.exit.flatMap { $0 == 0 ? nil : "Command exited with code \($0)" },
        metadata: message.exit.map { ["exit": .number(Double($0))] } ?? [:]
      ))]

    case "skill":
      return [.tool(id: message.id, call: OpenCodeToolCall(
        callID: message.id,
        name: "skill",
        status: .completed,
        input: message.name.map { .object(["name": .string($0)]) } ?? .null,
        output: [],
        error: nil,
        metadata: [:]
      ))]

    case "compaction":
      return [.compaction(id: message.id, info: compaction(message))]

    case "model-switched":
      guard let model = message.model?.ref else { return [] }
      return [.modelSwitch(id: message.id, model: model, previous: message.previous?.ref)]

    case "synthetic":
      return syntheticNotice(id: message.id, description: message.description, metadata: message.metadata).map { [$0] } ?? []

    case "idle":
      // The run's end. A failed one repeats its last step's error, which that
      // step already shows; only a run that failed before any step (a model
      // that can't be reached) is new here. `TranscriptEntry.build` keeps one.
      guard message.outcome == "failed", let error = message.error else { return [] }
      return [.runError(id: message.id, error: runError(error, beforeReply: true))]

    default:
      return []
    }
  }

  private static func toolMovies(in content: [ToolContentPayload]?, idPrefix: String) -> [OpenCodeTranscriptFile]? {
    let movies = (content ?? []).enumerated().compactMap { index, part -> OpenCodeTranscriptFile? in
      let id = "\(idPrefix)-movie-\(index)"
      if part.type == "text", let text = part.text, let missing = OpenCodeMediaReference.unavailablePlaceholder(from: text),
         missing.mime.lowercased().hasPrefix("video/") {
        return .init(id: id, name: missing.name ?? "Video", mime: missing.mime, isUnavailable: true)
      }
      guard part.type == "file", let mime = part.mime, mime.lowercased().hasPrefix("video/"),
            let hash = OpenCodeMediaReference.hash(from: part.uri) else { return nil }
      return .init(id: id, name: part.name?.split(separator: "/").last.map(String.init) ?? "Video", mime: mime, mediaHash: hash, byteCount: part.bytes)
    }
    return movies.isEmpty ? nil : movies
  }

  /// Tool results encode screenshots as `file` blocks with data-URI sources.
  /// Decode at the protocol boundary, never in the reducer or a SwiftUI body.
  /// Keep a tool's total resident image bytes bounded on long transcripts.
  private static func toolImages(
    in content: [ToolContentPayload]?, idPrefix: String
  ) -> [OpenCodeImageAttachment] {
    let maxImages = 16
    let maxImageBytes = 20_000_000
    let maxTotalBytes = 32_000_000
    var totalBytes = 0
    var images: [OpenCodeImageAttachment] = []
    for (index, part) in (content ?? []).enumerated() {
      guard images.count < maxImages else { continue }
      if part.type == "text",
         let text = part.text,
         let placeholder = OpenCodeMediaReference.unavailablePlaceholder(from: text),
         placeholder.mime.lowercased().hasPrefix("image/") {
        images.append(
          .init(
            id: "\(idPrefix)-image-\(index)",
            data: Data(),
            name: placeholder.name,
            mime: placeholder.mime,
            isUnavailable: true
          )
        )
        continue
      }
      guard part.type == "file", let mime = part.mime, mime.lowercased().hasPrefix("image/"),
            let uri = part.uri else { continue }
      if let hash = OpenCodeMediaReference.hash(from: uri) {
        let cleanName = (part.name ?? "").split(separator: "/").last.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
        images.append(
          .init(
            id: "\(idPrefix)-image-\(index)",
            data: Data(),
            mediaHash: hash,
            name: cleanName,
            mime: mime,
            byteCount: part.bytes,
            pixelWidth: part.width,
            pixelHeight: part.height
          )
        )
        continue
      }
      guard let comma = uri.firstIndex(of: ",") else { continue }
      let header = uri[..<comma].lowercased()
      guard header.hasPrefix("data:\(mime.lowercased())"), header.hasSuffix(";base64") else { continue }
      let encoded = uri[uri.index(after: comma)...]
      guard encoded.utf8.count <= (maxImageBytes * 4 / 3) + 4,
            let data = Data(base64Encoded: String(encoded)),
            data.count <= maxImageBytes, totalBytes + data.count <= maxTotalBytes else { continue }
      totalBytes += data.count
      images.append(.init(id: "\(idPrefix)-image-\(index)", data: data))
    }
    return images
  }

  @concurrent
  static func requestAssistantReply(
    _ server: OpenCodeServer,
    sessionID: String,
    afterMessageID: String
  ) async throws(OpenCodeClientError) -> String? {
    try assistantReply(messagesJSON: await recentMessages(server, sessionID: sessionID), afterMessageID: afterMessageID)
  }

  @concurrent
  static func requestRunReply(
    _ server: OpenCodeServer,
    sessionID: String,
    afterMessageID: String
  ) async throws(OpenCodeClientError) -> String? {
    try assistantReply(messagesJSON: await recentMessages(server, sessionID: sessionID), afterMessageID: afterMessageID, acrossSteers: true)
  }

  private static func recentMessages(_ server: OpenCodeServer, sessionID: String) async throws(OpenCodeClientError) -> MeasuredResponse {
    try await perform(
      path: "/api/session/\(sessionID)/message",
      query: [URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "limit", value: "40")],
      server: server
    )
  }

  /// The reply to one prompt from a newest-first `/message` page. By default
  /// a voice delegation steered in before any text ends it (that delegation
  /// waits for the run's reply itself); `acrossSteers` reads on past such
  /// delegations to the run's own text.
  nonisolated static func assistantReply(
    messagesJSON data: Data,
    afterMessageID: String,
    acrossSteers: Bool = false
  ) throws(OpenCodeClientError) -> String? {
    struct ReplyPayload: Decodable {
      struct Message: Decodable {
        struct Part: Decodable {
          var type: String
          var text: String?
          private enum CodingKeys: String, CodingKey { case type, text }
          init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            text = type == "text" ? try c.decodeIfPresent(String.self, forKey: .text) : nil
          }
        }
        var id: String
        var type: String
        var text: String?
        var content: [Part]?
        var error: ErrorPayload?
        private enum CodingKeys: String, CodingKey { case id, type, text, content, error }
        init(from decoder: any Decoder) throws {
          let c = try decoder.container(keyedBy: CodingKeys.self)
          id = try c.decode(String.self, forKey: .id)
          type = try c.decode(String.self, forKey: .type)
          if type == "user" || type == "assistant" {
            text = try c.decodeIfPresent(String.self, forKey: .text)
            content = try c.decodeIfPresent([Part].self, forKey: .content)
            error = type == "assistant" ? try c.decodeIfPresent(ErrorPayload.self, forKey: .error) : nil
          }
        }
      }
      var data: [Message]
    }
    let messages: [ReplyPayload.Message] = try decoded(ReplyPayload.self, from: data, describing: "transcript").data.reversed()
    guard let anchor = messages.firstIndex(where: { $0.id == afterMessageID }) else {
      throw OpenCodeClientError(message: "The voice request is no longer in the recent transcript.")
    }
    var reply: String?
    for message in messages[(anchor + 1)...] {
      let parts = (message.content ?? []).filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
      // A user message's words are its `text` when it has one, else its text parts.
      let text = (message.type == "user" ? (message.text.flatMap { $0.isEmpty ? nil : $0 } ?? parts) : parts)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      // Once an assistant reply exists, any later user message ends the span.
      // When no reply exists yet, stop at a later voice delegation (which has
      // its own wait) but allow a typed composer steer to share the span.
      if message.type == "user" {
        if reply != nil || (!acrossSteers && VoiceHandoff.parse(text) != nil) { break }
        continue
      }
      guard message.type == "assistant" else { continue }
      if let error = message.error {
        throw OpenCodeClientError(message: runErrorText(error))
      }
      if !text.isEmpty { reply = text }
    }
    return reply
  }

  @concurrent
  static func requestContextUsage(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> OpenCodeContextReading {
    let data = try await perform(
      path: "/api/session/\(sessionID)/message",
      query: [
        URLQueryItem(name: "order", value: "desc"),
        URLQueryItem(name: "limit", value: "\(contextUsageMessageLimit)"),
      ],
      server: server
    )
    return try decodeContextUsage(data)
  }

  /// Newest first, as `order=desc` returns it. Mirrors the TUI's
  /// `lastAssistantWithUsage`: the first assistant with usage, unless a
  /// completed compaction comes first. A full window without either says
  /// nothing; a window that ends the history means nothing fills the context.
  nonisolated static func decodeContextUsage(_ data: Data) throws(OpenCodeClientError) -> OpenCodeContextReading {
    struct Payload: Decodable {
      struct Message: Decodable {
        var type: String
        var status: String?
        var model: OpenCodeModelRef?
        var tokens: TokensPayload?
        private enum CodingKeys: String, CodingKey { case type, status, model, tokens }
        init(from decoder: any Decoder) throws {
          let c = try decoder.container(keyedBy: CodingKeys.self)
          type = try c.decode(String.self, forKey: .type)
          switch type {
          case "compaction":
            status = try c.decodeIfPresent(String.self, forKey: .status)
          case "assistant":
            tokens = try c.decodeIfPresent(TokensPayload.self, forKey: .tokens)
            model = try c.decodeIfPresent(OpenCodeModelRef.self, forKey: .model)
          default:
            break
          }
        }
      }
      var data: [Message]
      var cursor: MessagesPayload.Cursor?
    }
    let payload = try decoded(Payload.self, from: data, describing: "transcript")
    for message in payload.data {
      if message.type == "compaction", message.status == "completed" { return .empty }
      guard message.type == "assistant", let tokens = message.tokens, let model = message.model else { continue }
      let total = totalTokens(tokens)
      guard total > 0 else { return .empty }
      return .measured(OpenCodeContextUsage(tokens: total, model: model))
    }
    return payload.cursor?.next == nil ? .empty : .inconclusive
  }

  private static let contextUsageMessageLimit = 8

  private static func totalTokens(_ tokens: TokensPayload) -> Int {
    Int(tokens.input + tokens.output + tokens.reasoning + tokens.cache.read + tokens.cache.write)
  }

  private static func contextUsage(from payload: MessagesPayload) -> OpenCodeContextReading {
    for message in payload.data.prefix(contextUsageMessageLimit) {
      if message.type == "compaction", message.status == "completed" { return .empty }
      guard message.type == "assistant", let tokens = message.tokens, let model = message.model?.ref else { continue }
      let total = totalTokens(tokens)
      guard total > 0 else { return .empty }
      return .measured(OpenCodeContextUsage(tokens: total, model: model))
    }
    let reachedHistoryStart = payload.data.count <= contextUsageMessageLimit && payload.cursor?.next == nil
    return reachedHistoryStart ? .empty : .inconclusive
  }

  private static func compaction(_ message: MessagePayload) -> OpenCodeCompaction {
    let status: OpenCodeCompaction.Status = switch message.status {
    case "running": .running
    case "failed" where message.error?.type == "aborted": .cancelled
    case "failed": .failed
    default: .completed
    }
    let tokens = message.tokens.map { tokens in
      (input: Int(tokens.input + tokens.cache.read + tokens.cache.write), output: Int(tokens.output + tokens.reasoning))
    }
    let hasUsage = status != .running && (tokens.map { $0.input + $0.output > 0 } ?? false)
    return OpenCodeCompaction(
      status: status,
      isProvider: status == .completed && message.hasProviderContext,
      summary: OpenCodeMarkdownBlock.blocks(
        from: (message.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).bounded(to: 20_000)
      ),
      errorMessage: status == .failed ? message.error?.message?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty : nil,
      inputTokens: hasUsage ? tokens?.input : nil,
      outputTokens: hasUsage ? tokens?.output : nil
    )
  }

  /// The human-facing notice for a synthetic message, delivered or still in
  /// the inbox. Both carry the same ID, so the row keeps its identity when
  /// delivery promotes it. Its model-facing `text` is never shown.
  static func syntheticNotice(
    id: String,
    description: String?,
    metadata: [String: OpenCodeJSONValue]?
  ) -> OpenCodeTranscriptItem? {
    guard let description = description?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty else { return nil }
    let source = metadata?["source"]?.string
    let state = metadata?["state"]?.string
    // Like desktop, a shell that completed but exited non-zero or timed out failed.
    let exitedNonZero = if case let .number(exit)? = metadata?["exit"] { exit != 0 } else { false }
    let failed = state == "error"
      || (source == "shell" && state == "completed" && (metadata?["timeout"] == .bool(true) || exitedNonZero))
    let actor: TranscriptNoticeKind.Source? = switch source {
    case "shell": .shell
    case "subagent": .subagent
    default: nil
    }
    let kind = actor.map { actor in
      TranscriptNoticeKind(source: actor, outcome: failed ? .failed : state == "cancelled" ? .cancelled : .finished)
    }
    let label = kind?.heading(agent: metadata?["agent"]?.string) ?? "Session update"
    return .notice(id: id, text: "\(label) · \(description)", isError: failed, kind: kind)
  }
}

/// The rows each message read so far parsed into, for messages whose content
/// hasn't changed since. One entry per message (a message still streaming
/// replaces its own), bounded, emptied by a memory warning, and never one
/// holding inline image bytes or a large pasted file.
nonisolated final class ParsedMessageCache: Sendable {
  static let limit = 256
  private struct Entry {
    var key: Int
    var items: [OpenCodeTranscriptItem]
    var tick: UInt64
  }
  private struct Storage {
    var entries: [String: Entry] = [:]
    var tick: UInt64 = 0
  }
  private let storage = Mutex(Storage())
  private let memoryWarning = MemoryWarningObserver()

  init(notificationCenter: NotificationCenter = .default) {
    // Rows already on screen keep their own copies; a purge costs a re-parse.
    memoryWarning.start(center: notificationCenter) { [weak self] in self?.clear() }
  }

#if DEBUG
  var count: Int { storage.withLock { $0.entries.count } }
#endif

  func items(id: String, key: Int, parse: () -> [OpenCodeTranscriptItem]) -> [OpenCodeTranscriptItem] {
    let hit = storage.withLock { storage -> [OpenCodeTranscriptItem]? in
      guard let entry = storage.entries[id], entry.key == key else { return nil }
      storage.tick &+= 1
      storage.entries[id]?.tick = storage.tick
      return entry.items
    }
    if let hit { return hit }
    let items = parse()
    guard !Self.holdsInlineBytes(items) else { return items }
    storage.withLock { storage in
      storage.tick &+= 1
      storage.entries[id] = Entry(key: key, items: items, tick: storage.tick)
      // Past the limit, the least recently read half goes.
      guard storage.entries.count > Self.limit else { return }
      let keep = Set(storage.entries.sorted { $0.value.tick > $1.value.tick }.prefix(Self.limit / 2).map(\.key))
      storage.entries = storage.entries.filter { keep.contains($0.key) }
    }
    return items
  }

  func clear() { storage.withLock { $0 = Storage() } }

  /// A pasted file bigger than this is parsed again rather than kept.
  static let largeTextBytes = 64 * 1024

  private static func holdsInlineBytes(_ items: [OpenCodeTranscriptItem]) -> Bool {
    items.contains { item in
      switch item {
      case let .userImages(_, images): images.contains { !$0.data.isEmpty }
      case let .tool(_, call): call.imageAttachments.contains { !$0.data.isEmpty }
      case let .userFiles(_, files): files.contains { ($0.text?.utf8.count ?? 0) > largeTextBytes }
      default: false
      }
    }
  }

#if DEBUG
  /// Counts messages parsed (not reused) while a test holds it.
  @TaskLocal static var parsed: NewMessagesMark.Tally?
  static func noteParsed() { parsed?.add(1) }
#else
  static func noteParsed() {}
#endif
}
