import Dependencies
import Foundation

nonisolated extension OpenCodeClient {
  struct PendingInputsPayload: Decodable {
    var data: [Item]

    struct Item: Decodable {
      var id: String
      /// "user", "synthetic", or "compaction" — only the first two carry text.
      var type: String
      var payload: Payload?
      var delivery: String?

      struct Payload: Decodable {
        var text: String?
        var description: String?
        var metadata: [String: OpenCodeJSONValue]?
        var files: [FilePayload]?
      }
    }
  }

  struct DataPayload<Value: Decodable & Sendable>: Decodable, Sendable {
    var data: Value
  }

  struct ShellInfo: Decodable, Sendable {
    var id: String
    var status: String
    var command: String
    var metadata: [String: OpenCodeJSONValue]?
    var exit: Double?
    var time: Time?

    struct Time: Decodable, Sendable {
      var started: Double?
      var completed: Double?
    }

    func shell(isListed: Bool) -> OpenCodeShell {
      OpenCodeShell(
        id: id,
        command: command,
        sessionID: metadata?["sessionID"]?.string,
        isUserCommand: metadata?["background"] == .bool(true),
        isListed: isListed,
        // An unknown future status still reads as finished, never as running.
        status: OpenCodeShell.Status(rawValue: status) ?? .exited,
        exitCode: exit.map { Int($0) },
        startedAt: time?.started.map { Date(timeIntervalSince1970: $0 / 1_000) },
        completedAt: time?.completed.map { Date(timeIntervalSince1970: $0 / 1_000) }
      )
    }
  }

  struct JobInfo: Decodable, Sendable {
    var id: String
    var kind: String
    var sessionID: String
    var status: String
    var childSessionID: String?
    var time: Time?

    struct Time: Decodable, Sendable {
      var started: Double?
    }

    var job: OpenCodeJob {
      OpenCodeJob(
        id: id,
        kind: OpenCodeJob.Kind(rawValue: kind),
        sessionID: sessionID,
        childSessionID: childSessionID,
        isRunning: status == "running",
        startedAt: time?.started.map { Date(timeIntervalSince1970: $0 / 1_000) }
      )
    }
  }

  // Required fields that only OpenCode reports make decoding reject other
  // servers, even though the values themselves are never read.
  /// V2 `GET /api/info`: the fields every V2 server sends, and the
  /// addresses it listens on.
  struct ServerInfoPayload: Decodable, Sendable {
    var version: String
    var pid: Int
    var urls: [String]?

    /// See `requestHealth`; `server.url` is the address that answered. A
    /// password, or a server with one address, needs nothing more. Without a
    /// password, an answer on a local network could come from any OpenCode
    /// server that happens to use the same address on whatever network the
    /// phone is on, so it must list one of our other addresses: one off the
    /// local network when we have one (another LAN address could collide
    /// too), and it can't stay quiet about its addresses.
    func identifies(_ server: OpenCodeServer) -> Bool {
      guard server.password.isEmpty, server.candidateURLs.count > 1 else { return true }
      let others = server.candidateURLs.filter { $0 != server.url }
      guard Self.isLocal(server.url) else {
        guard let urls else { return true }
        return Self.overlap(urls, server.candidateURLs)
      }
      let remote = others.filter { !Self.isLocal($0) }
      guard let urls else { return remote.isEmpty }
      return Self.overlap(urls, remote.isEmpty ? others : remote)
    }

    private static func isLocal(_ url: String) -> Bool {
      [.localNetwork, .loopback].contains(ConnectionRoute(url: url))
    }

    private static func overlap(_ urls: [String], _ candidates: [String]) -> Bool {
      let ours = Set(candidates.compactMap(OpenCodeServer.origin))
      return urls.contains { OpenCodeServer.origin($0).map(ours.contains) ?? false }
    }
  }

  struct PairingSessionPayload: Decodable {
    var token: String
    /// The computer's name, when the server reports `device: { name }`; older servers don't.
    var deviceName: String?

    private enum CodingKeys: String, CodingKey { case token, device }
    private struct Device: Decodable { var name: String? }

    init(token: String, deviceName: String? = nil) {
      self.token = token
      self.deviceName = deviceName
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      token = try container.decode(String.self, forKey: .token)
      // Optional and lenient: a missing or malformed name never fails pairing.
      let name = (try? container.decodeIfPresent(Device.self, forKey: .device))??.name?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      deviceName = name?.isEmpty == false ? name : nil
    }
  }

  struct InfoPayload: Decodable {
    struct Paths: Decodable { var tmp: String }
    var urls: [String]?
    var paths: Paths?
  }

  struct ProjectPayload: Decodable, Sendable {
    var id: String
    var canonical: String
    var name: String?
    var repository: String?
    var icon: OpenCodeProjectIcon?
  }

  static func project(from payload: ProjectPayload) -> OpenCodeProject {
    let icon = payload.icon.flatMap { $0.isEmpty ? nil : $0 }
    return OpenCodeProject(
      id: payload.id,
      name: ProjectMark.displayName(name: payload.name, repository: payload.repository, canonical: payload.canonical),
      directory: payload.canonical,
      repository: ProjectMark.repositorySlug(from: payload.repository),
      icon: icon
    )
  }

  struct SessionPayload: Decodable, Sendable {
    var id: String
    var projectID: String
    var title: String?
    var time: TimePayload
    var location: LocationPayload
    var model: OpenCodeModelRef?
    var parentID: String?
    var agent: String?
    var cost: Double?
    var metadata: SessionMetadataPayload?
    var revert: RevertPayload?
  }

  struct RevertPayload: Decodable, Sendable { var messageID: String }

  /// Only what the app reads from free-form session metadata; anything else,
  /// or another shape, decodes as off rather than failing the session.
  struct SessionMetadataPayload: Decodable, Sendable {
    private enum Keys: String, CodingKey { case notification }
    private enum NotificationKeys: String, CodingKey { case always }
    var alwaysNotify: Bool

    init(from decoder: any Decoder) throws {
      let notification = try? decoder.container(keyedBy: Keys.self)
        .nestedContainer(keyedBy: NotificationKeys.self, forKey: .notification)
      alwaysNotify = (try? notification?.decodeIfPresent(Bool.self, forKey: .always)) == true
    }
  }

  struct ModelInfoPayload: Decodable, Sendable {
    struct Capabilities: Decodable, Sendable { var input: [String]? }
    struct Limit: Decodable, Sendable { var context: Int? }
    struct Variant: Decodable, Sendable { var id: String }
    var id: String?
    var modelID: String
    var providerID: String
    var canonical: String?
    var name: String
    var enabled: Bool
    var status: String
    var capabilities: Capabilities?
    var limit: Limit?
    var variants: [Variant]?

    var model: OpenCodeModel {
      OpenCodeModel(
        modelID: modelID, providerID: providerID, name: name, inputs: Set(capabilities?.input ?? []),
        contextLimit: limit?.context.flatMap { $0 > 0 ? $0 : nil },
        catalogID: id.flatMap { $0 == modelID ? nil : $0 },
        variants: (variants ?? []).map(\.id).filter { $0 != "default" },
        canonicalProviderID: canonical
      )
    }
  }

  /// One `GET /api/config` entry (`Config.Entry`), lowest priority first.
  /// Only a document's `model` is read; anything it can't read is no model.
  struct ConfigEntryPayload: Decodable, Sendable {
    private enum Keys: String, CodingKey { case type, info }
    private enum InfoKeys: String, CodingKey { case model }
    private struct Explicit: Decodable { var providerID: String; var model: String; var variant: String? }
    var model: OpenCodeModelRef?

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: Keys.self)
      guard (try? container.decode(String.self, forKey: .type)) == "document",
            let info = try? container.nestedContainer(keyedBy: InfoKeys.self, forKey: .info) else {
        model = nil
        return
      }
      if let explicit = try? info.decode(Explicit.self, forKey: .model) {
        model = OpenCodeModelRef(id: explicit.model, providerID: explicit.providerID, variant: explicit.variant)
      } else if let short = try? info.decode(String.self, forKey: .model) {
        model = Self.parse(short)
      } else {
        model = nil
      }
    }

    /// `provider/model#variant`, as `Config.ModelSelection` spells it.
    static func parse(_ text: String) -> OpenCodeModelRef? {
      let parts = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
      guard let path = parts.first, let slash = path.firstIndex(of: "/") else { return nil }
      let providerID = String(path[..<slash])
      let id = String(path[path.index(after: slash)...])
      guard !providerID.isEmpty, !id.isEmpty else { return nil }
      let variant = parts.count > 1 ? String(parts[1]) : nil
      return OpenCodeModelRef(id: id, providerID: providerID, variant: variant?.isEmpty == true ? nil : variant)
    }
  }

  struct TimePayload: Decodable, Sendable {
    var updated: Double
    var idle: Int64?
    var viewed: Int64?
    /// Set (epoch milliseconds) while the session is archived.
    var archived: Double?
  }

  struct LocationPayload: Decodable, Sendable {
    var directory: String
  }

  struct ActiveSessionPayload: Decodable, Sendable {
    var type: String
  }

  struct SessionsPayload: Decodable, Sendable {
    var data: [SessionPayload]
    var cursor: Cursor?
    struct Cursor: Decodable, Sendable { var next: String? }
  }

  struct MessagesPayload: Decodable, Sendable {
    var data: [MessagePayload]
    var cursor: Cursor?
    struct Cursor: Decodable, Sendable { var next: String? }
  }

  struct MessagePayload: Decodable, Hashable, Sendable {
    var id: String
    var type: String
    var text: String?
    var description: String?
    var metadata: [String: OpenCodeJSONValue]?
    var command: String?
    var shellID: String?
    var status: String?
    var exit: Int?
    var output: ShellOutputPayload?
    var name: String?
    var content: [ContentPartPayload]?
    var error: ErrorPayload?
    var files: [FilePayload]?
    var summary: String?
    var hasProviderContext = false
    var tokens: TokensPayload?
    /// `model-switched`: the model it switched to, and from.
    var model: ModelRefPayload?
    var previous: ModelRefPayload?
    /// `assistant`: the server's pending retry of a failed step.
    var retry: RetryPayload?
    /// `idle`: how the run ended (`succeeded`, `failed`, `interrupted`).
    var outcome: String?

    private enum CodingKeys: String, CodingKey {
      case id, type, text, description, metadata, command, shellID, status, exit, output, name
      case content, error, files, summary, providerContext, tokens, model, previous, retry, outcome
    }

    init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      id = try c.decode(String.self, forKey: .id)
      type = try c.decode(String.self, forKey: .type)
      switch type {
      case "user":
        text = try c.decodeIfPresent(String.self, forKey: .text)
        metadata = try c.decodeIfPresent([String: OpenCodeJSONValue].self, forKey: .metadata)
        files = try c.decodeIfPresent([FilePayload].self, forKey: .files)
      case "assistant":
        content = try c.decodeIfPresent([ContentPartPayload].self, forKey: .content)
        error = try c.decodeIfPresent(ErrorPayload.self, forKey: .error)
        retry = try c.decodeIfPresent(RetryPayload.self, forKey: .retry)
        tokens = try c.decodeIfPresent(TokensPayload.self, forKey: .tokens)
        model = try c.decodeIfPresent(ModelRefPayload.self, forKey: .model)
      case "shell":
        shellID = try c.decodeIfPresent(String.self, forKey: .shellID)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        exit = try c.decodeIfPresent(Int.self, forKey: .exit)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        output = try c.decodeIfPresent(ShellOutputPayload.self, forKey: .output)
      case "skill":
        name = try c.decodeIfPresent(String.self, forKey: .name)
      case "compaction":
        status = try c.decodeIfPresent(String.self, forKey: .status)
        error = try c.decodeIfPresent(ErrorPayload.self, forKey: .error)
        tokens = try c.decodeIfPresent(TokensPayload.self, forKey: .tokens)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        hasProviderContext = c.contains(.providerContext) && (try? c.decodeNil(forKey: .providerContext)) == false
      case "model-switched":
        model = try c.decodeIfPresent(ModelRefPayload.self, forKey: .model)
        previous = try c.decodeIfPresent(ModelRefPayload.self, forKey: .previous)
      case "synthetic":
        // Model-facing `text` is never shown; skip decoding it.
        description = try c.decodeIfPresent(String.self, forKey: .description)
        metadata = try c.decodeIfPresent([String: OpenCodeJSONValue].self, forKey: .metadata)
      case "idle":
        outcome = try c.decodeIfPresent(String.self, forKey: .outcome)
        if outcome == "failed" {
          error = try c.decodeIfPresent(ErrorPayload.self, forKey: .error)
        }
      default:
        break
      }
    }
  }

  /// A model ref where one may appear; anything else (an agent switch's
  /// `previous` is a string) reads as nil rather than failing the message.
  struct ModelRefPayload: Decodable, Hashable, Sendable {
    var ref: OpenCodeModelRef?
    init(from decoder: any Decoder) throws { ref = try? OpenCodeModelRef(from: decoder) }
  }

  struct TokensPayload: Decodable, Hashable, Sendable {
    struct Cache: Decodable, Hashable, Sendable { var read: Double; var write: Double }
    var input: Double
    var output: Double
    var reasoning: Double
    var cache: Cache
  }

  struct ShellOutputPayload: Decodable, Hashable, Sendable { var output: String }

  struct FilePayload: Decodable, Hashable, Sendable {
    var data: String?
    var uri: String?
    var mime: String?
    var name: String?
    var bytes: Int64?
    var width: Int?
    var height: Int?
    var mention: OpenCodeJSONValue?
    var source: Source?

    struct Source: Decodable, Hashable, Sendable {
      var type: String
      var uri: String?
    }

    var mediaHash: String? {
      OpenCodeMediaReference.hash(from: uri) ?? OpenCodeMediaReference.hash(from: source?.uri)
    }

    /// The server's placeholder is a short `text/plain` file, so an inline
    /// image or a big paste is never decoded just to rule it out.
    static let maxPlaceholderDataLength = 4096

    /// Server placeholder emitted when a referenced media blob was missing or released.
    var unavailablePlaceholder: OpenCodeMediaReference.UnavailablePlaceholder? {
      guard mediaHash == nil, mime?.lowercased().hasPrefix("image/") != true,
            let encoded = data, encoded.utf8.count <= Self.maxPlaceholderDataLength else { return nil }
      let decoded = Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) } ?? encoded
      return OpenCodeMediaReference.unavailablePlaceholder(from: decoded, fallbackName: name)
    }

    /// Desktop's `attached()`: inline bytes or media reference the user attached,
    /// not a mentioned or context file the server reads from disk.
    var isAttached: Bool {
      guard mention == nil else { return false }
      if mediaHash != nil { return true }
      guard let source else { return data != nil }
      return source.type == "inline"
        || source.uri?.hasPrefix("data:") == true
        || source.uri?.hasPrefix(OpenCodeMediaReference.prefix) == true
    }

    static func attachedImages(_ files: [FilePayload], messageID: String) -> [OpenCodeImageAttachment] {
      files.enumerated().compactMap { index, file in
        let cleanName = (file.name ?? "").split(separator: "/").last.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
        if let placeholder = file.unavailablePlaceholder, placeholder.mime.lowercased().hasPrefix("image/") {
          let placeholderName = (placeholder.name ?? "").split(separator: "/").last.map(String.init).flatMap { $0.isEmpty ? nil : $0 } ?? cleanName
          return OpenCodeImageAttachment(
            id: "\(messageID)-img-\(index)",
            data: Data(),
            name: placeholderName,
            mime: placeholder.mime,
            isUnavailable: true
          )
        }
        guard let mime = file.mime, mime.lowercased().hasPrefix("image/") else { return nil }
        if let hash = file.mediaHash {
          return OpenCodeImageAttachment(
            id: "\(messageID)-img-\(index)",
            data: Data(),
            mediaHash: hash,
            name: cleanName,
            mime: mime,
            byteCount: file.bytes,
            pixelWidth: file.width,
            pixelHeight: file.height
          )
        }
        guard let encoded = file.data, let data = Data(base64Encoded: encoded) else { return nil }
        return OpenCodeImageAttachment(
          id: "\(messageID)-img-\(index)",
          data: data,
          name: cleanName,
          byteCount: file.bytes,
          pixelWidth: file.width,
          pixelHeight: file.height
        )
      }
    }

    /// Desktop's `attached()`: inline files that aren't images or
    /// @-mentions get a chip, and plain text (a long paste) a Pasted Text
    /// card with its contents. Indices count every file, images included,
    /// as the composer's own rows do, so a sent card keeps its identity.
    static func attachedFiles(_ files: [FilePayload], messageID: String) -> [OpenCodeTranscriptFile] {
      files.enumerated().compactMap { index, file in
        if let placeholder = file.unavailablePlaceholder {
          guard !placeholder.mime.lowercased().hasPrefix("image/") else { return nil }
          let cleanName = (placeholder.name ?? "").split(separator: "/").last.map(String.init) ?? ""
          return OpenCodeTranscriptFile(
            id: "\(messageID)-file-inline-\(index)",
            name: cleanName.isEmpty ? "File" : cleanName,
            mime: placeholder.mime,
            isUnavailable: true
          )
        }
        guard let mime = file.mime, !mime.lowercased().hasPrefix("image/"), file.isAttached else { return nil }
        let name = (file.name ?? "").split(separator: "/").last.map(String.init) ?? ""
        let text = file.data.flatMap { Data(base64Encoded: $0) }.flatMap { PastedText.text(mime: mime, data: $0) }
        return OpenCodeTranscriptFile(
          id: "\(messageID)-file-inline-\(index)",
          name: name.isEmpty ? (text == nil ? "File" : PastedText.name) : name,
          mime: mime,
          text: text,
          pasted: text.map(PastedTextSummary.init),
          mediaHash: file.mediaHash,
          byteCount: file.bytes
        )
      }
    }
  }

  struct ErrorPayload: Decodable, Hashable, Sendable {
    var type: String?
    var message: String?
    var status: Int?
  }

  /// `Assistant.retry`: the server retries the failed step at `at` (ms).
  struct RetryPayload: Decodable, Hashable, Sendable {
    var attempt: Int?
    var at: Double
    var error: ErrorPayload?
  }

  struct ContentPartPayload: Decodable, Hashable, Sendable {
    var type: String
    var id: String?
    var text: String?
    var name: String?
    var state: ToolStatePayload?
    var time: PartTime?

    struct PartTime: Decodable, Hashable, Sendable {
      var created: Double?
      var ran: Double?
      var completed: Double?
    }

    private enum CodingKeys: String, CodingKey {
      case type, id, text, name, state, time
    }

    init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      type = try c.decode(String.self, forKey: .type)
      switch type {
      case "text":
        text = try c.decodeIfPresent(String.self, forKey: .text)
      case "tool":
        id = try c.decodeIfPresent(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        state = try c.decodeIfPresent(ToolStatePayload.self, forKey: .state)
        time = try c.decodeIfPresent(PartTime.self, forKey: .time)
      default:
        // Skip `"reasoning"` text and encrypted state payloads.
        break
      }
    }
  }

  struct ToolStatePayload: Decodable, Hashable, Sendable {
    var status: String?
    var input: OpenCodeJSONValue?
    var content: [ToolContentPayload]?
    var error: ErrorPayload?
    var metadata: [String: OpenCodeJSONValue]?
  }

  struct ToolContentPayload: Decodable, Hashable, Sendable {
    var type: String
    var text: String?
    var mime: String?
    var uri: String?
    var name: String?
    var bytes: Int64?
    var width: Int?
    var height: Int?

    private enum CodingKeys: String, CodingKey {
      case type, text, mime, uri, name, bytes, width, height
    }

    init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      type = try c.decode(String.self, forKey: .type)
      switch type {
      case "text":
        text = try c.decodeIfPresent(String.self, forKey: .text)
      case "file":
        mime = try c.decodeIfPresent(String.self, forKey: .mime)
        if mime?.lowercased().hasPrefix("image/") == true {
          uri = try c.decodeIfPresent(String.self, forKey: .uri)
          name = try c.decodeIfPresent(String.self, forKey: .name)
          bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes)
          width = try c.decodeIfPresent(Int.self, forKey: .width)
          height = try c.decodeIfPresent(Int.self, forKey: .height)
        } else if mime?.lowercased().hasPrefix("video/") == true,
                  let value = try c.decodeIfPresent(String.self, forKey: .uri), OpenCodeMediaReference.hash(from: value) != nil {
          // Keep an immutable address, never an inline movie's base64 payload.
          uri = value
          name = try c.decodeIfPresent(String.self, forKey: .name)
          bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes)
        }
      default:
        break
      }
    }
  }
}
