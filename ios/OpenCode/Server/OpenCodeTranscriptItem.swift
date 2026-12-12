import Dependencies
import Foundation

nonisolated enum OpenCodeMediaReference {
  static let prefix = "media:"
  static let capability = "experimental-media-uri"

  struct UnavailablePlaceholder: Equatable, Sendable {
    var name: String?
    var mime: String
  }

  /// Extracts a valid 64-character lowercase hex SHA-256 from `"media:<hash>"`.
  static func hash(from uri: String?) -> String? {
    guard let uri else { return nil }
    let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix(prefix) else { return nil }
    let hash = String(trimmed.dropFirst(prefix.count))
    guard isValidHash(hash) else { return nil }
    return hash
  }

  static func isValidHash(_ hash: String) -> Bool {
    hash.count == 64 && hash.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
  }

  static func uri(forHash hash: String) -> String {
    prefix + hash
  }

  /// Parses the server's `[media unavailable: <name> (<mime>)]` or
  /// `[media unavailable: <mime>]` placeholder text.
  static func unavailablePlaceholder(from text: String, fallbackName: String? = nil) -> UnavailablePlaceholder? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let open = "[media unavailable: "
    guard trimmed.hasPrefix(open), trimmed.hasSuffix("]") else { return nil }
    let body = String(trimmed.dropFirst(open.count).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty else { return nil }
    if body.hasSuffix(")"), let openParen = body.range(of: " (", options: .backwards) {
      let rawName = String(body[..<openParen.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
      let mime = String(body[openParen.upperBound..<body.index(before: body.endIndex)]).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !mime.isEmpty else { return nil }
      let resolvedName = rawName.isEmpty ? fallbackName : rawName
      return UnavailablePlaceholder(name: resolvedName, mime: mime)
    }
    return UnavailablePlaceholder(name: fallbackName, mime: body)
  }
}

nonisolated struct OpenCodeImageAttachment: Equatable, Codable, Identifiable, Sendable {
  var id: String
  var data: Data
  var mediaHash: String? = nil
  var name: String? = nil
  var mime: String? = nil
  var byteCount: Int64? = nil
  var pixelWidth: Int? = nil
  var pixelHeight: Int? = nil
  var isUnavailable: Bool = false

  init(
    id: String,
    data: Data = Data(),
    mediaHash: String? = nil,
    name: String? = nil,
    mime: String? = nil,
    byteCount: Int64? = nil,
    pixelWidth: Int? = nil,
    pixelHeight: Int? = nil,
    isUnavailable: Bool = false
  ) {
    self.id = id
    self.data = data
    self.mediaHash = mediaHash
    self.name = name
    self.mime = mime
    self.byteCount = byteCount
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.isUnavailable = isUnavailable
  }

  private enum CodingKeys: String, CodingKey {
    case id, data, mediaHash, name, mime, byteCount, pixelWidth, pixelHeight, isUnavailable
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      data: try container.decodeIfPresent(Data.self, forKey: .data) ?? Data(),
      mediaHash: try container.decodeIfPresent(String.self, forKey: .mediaHash),
      name: try container.decodeIfPresent(String.self, forKey: .name),
      mime: try container.decodeIfPresent(String.self, forKey: .mime),
      byteCount: try container.decodeIfPresent(Int64.self, forKey: .byteCount),
      pixelWidth: try container.decodeIfPresent(Int.self, forKey: .pixelWidth),
      pixelHeight: try container.decodeIfPresent(Int.self, forKey: .pixelHeight),
      isUnavailable: try container.decodeIfPresent(Bool.self, forKey: .isUnavailable) ?? false
    )
  }

  var aspectRatio: CGFloat? {
    guard let width = pixelWidth, let height = pixelHeight, width > 0, height > 0 else { return nil }
    return CGFloat(width) / CGFloat(height)
  }
}

/// Inline prompt media: re-encoded images, or a PDF the selected model reads natively.
nonisolated struct OpenCodeOutgoingAttachment: Equatable, Identifiable, Sendable {
  var id = UUID()
  var data: Data
  var mime: String
  /// Sent for inline non-image files so the transcript can label their chip.
  var name: String? = nil
  /// Content-addressed blob hash when re-sending a `media:<hash>` reference.
  var mediaHash: String? = nil
  var byteCount: Int64? = nil

  /// A long paste's text and its card's summary (`PastedText.attachment`),
  /// kept so nothing decodes or rescans the bytes again.
  var pastedText: String? = nil
  var pasted: PastedTextSummary? = nil
  /// A frame of a library video, sent as an image: its duration, for the
  /// composer thumbnail's “▶ 0:50” badge.
  var videoDuration: TimeInterval? = nil
  /// Local playback source for a library video's poster. Never part of its prompt URI.
  var localVideoAssetIdentifier: String? = nil

  var isImage: Bool { mime.hasPrefix("image/") }

  var dataURL: String {
    "data:\(mime);base64,\(data.base64EncodedString())"
  }

  var promptURI: String {
    if let mediaHash {
      return OpenCodeMediaReference.uri(forHash: mediaHash)
    }
    return dataURL
  }
}

/// Reports bytes sent for one upload task. URLSession calls it on its own queue.
nonisolated enum OpenCodePromptSource: Equatable, Codable, Sendable {
  case session(id: String)
  case parentAgent

  /// How the server opens a new subagent's first prompt.
  static let subagentPreamble = "You are a subagent spawned by another session."

  init?(text: String?, metadata: [String: OpenCodeJSONValue]?) {
    if let origin = metadata?["anomaly.session"]?.object?["originSessionID"]?.string {
      self = .session(id: origin)
    } else if text?.hasPrefix(Self.subagentPreamble) == true {
      self = .parentAgent
    } else {
      return nil
    }
  }
}

nonisolated enum OpenCodeTranscriptItem: Equatable, Codable, Identifiable, Sendable {
  /// `source` is set when an agent sent it; optional so older snapshots still load.
  case userText(id: String, text: String, source: OpenCodePromptSource? = nil)
  case userImages(id: String, images: [OpenCodeImageAttachment])
  /// Path references and inline non-image files; IDs end in `-files`.
  case userFiles(id: String, files: [OpenCodeTranscriptFile])
  /// `inProgress` travels with the row through the transcript caches. Older
  /// snapshots and rows from history have no marker.
  case assistantMarkdown(id: String, blocks: [OpenCodeMarkdownBlock], inProgress: Bool? = nil)
  case tool(id: String, call: OpenCodeToolCall)
  /// `info` is optional so transcript snapshots saved before compaction
  /// states were decoded still load.
  case compaction(id: String, info: OpenCodeCompaction? = nil)
  case info(id: String, text: String)
  /// The session switched model or thinking level (V2's `model-switched`
  /// message): a quiet rule before the send that applied it. `name` is the
  /// model's catalog name, set as the list is built (`TranscriptEntry.build`),
  /// so the catalog arriving changes the row like any other content.
  case modelSwitch(id: String, model: OpenCodeModelRef, previous: OpenCodeModelRef? = nil, name: String? = nil)
  /// `kind` is set for a shell's or subagent's notice; optional so
  /// transcript snapshots saved before it was decoded still load.
  case notice(id: String, text: String, isError: Bool = false, kind: TranscriptNoticeKind? = nil)
  /// Legacy: older builds showed a failed send as this row. Kept so their
  /// cached transcripts still decode; nothing makes or shows it now (a failed
  /// send keeps its own bubble, `SessionFeature.FailedSend`).
  case sendFailure(id: String, message: String)
  /// A run that ended early, in the Working line's place (`RunErrorRow`).
  case runError(id: String, error: OpenCodeRunError)
  /// The server will retry the run's failed step (`Assistant.retry`): no row
  /// of its own, the Working line counts down to it.
  case runRetry(id: String, retry: OpenCodeRunRetry)
  /// Where a staged undo hid the last `messages` prompts, offering Redo.
  /// Only the screen makes it (`hidingUndone`), never history.
  case undone(id: String, messages: Int)

  var id: String {
    switch self {
    case let .userText(id, _, _): id
    case let .userImages(id, _): id
    case let .userFiles(id, _): id
    case let .assistantMarkdown(id, _, _): id
    case let .tool(id, _): id
    case let .compaction(id, _): id
    case let .info(id, _): id
    case let .modelSwitch(id, _, _, _): id
    case let .notice(id, _, _, _): id
    case let .sendFailure(id, _): id
    case let .runError(id, _): id
    case let .runRetry(id, _): id
    case let .undone(id, _): id
    }
  }

  var isInProgressText: Bool {
    if case .assistantMarkdown(_, _, true) = self { return true }
    return false
  }
}

/// A durable context compaction boundary, mirroring the TUI's states.
nonisolated struct OpenCodeCompaction: Equatable, Codable, Sendable {
  enum Status: String, Equatable, Codable, Sendable { case running, completed, failed, cancelled }

  var status: Status
  /// The provider compacted its own context; there is no local summary.
  var isProvider = false
  /// The local summary, parsed once at decode rather than in the view body.
  var summary: [OpenCodeMarkdownBlock] = []
  var errorMessage: String?
  /// Usage of the compaction request itself, not the resulting context size.
  var inputTokens: Int?
  var outputTokens: Int?
}

/// Work admitted but not yet promoted into history. `/inbox` includes both
/// next-step steering and after-response queues; history omits both until delivery.
nonisolated struct OpenCodeTranscriptPage: Equatable, Sendable {
  var items: [OpenCodeTranscriptItem]
  var next: String?
}

// Note: @DependencyClient is deliberately not used — the macro's generated
// unimplemented endpoints throw `any Error`, which is incompatible with our
// typed `throws(OpenCodeClientError)` signatures.
/// The server half of notifications (`packages/notify-plugin`).
nonisolated enum OpenCodeNotifyPluginStatus: Equatable, Sendable {
  case active
  /// Listed but not running, e.g. still installing or failed to load.
  case inactive
  case missing

  static let pluginID = "opencode-notify-callback"
  /// What `opencode.json` lists to install it: the npm package.
  static let packageEntry = "opencode-mobile-notifications"
  /// The private-repo entry earlier builds asked for; setup replaces it.
  static let legacyPackageEntry = "github:anomalyco/opencode-ios#main::path:packages/notify-plugin"
}
