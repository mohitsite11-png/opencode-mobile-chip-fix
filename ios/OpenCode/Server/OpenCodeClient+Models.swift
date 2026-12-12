import Foundation

nonisolated struct OpenCodeProject: Equatable, Codable, Identifiable, Sendable {
  var id: String
  var name: String
  var directory: String
  /// Repository name from the git origin remote, when reported by the server.
  var repository: String? = nil
  /// Project icon metadata (`url`, `override`, `color`, `discovered`).
  var icon: OpenCodeProjectIcon? = nil

  /// A folder chosen on the server: the known project at that directory, or
  /// one named by the folder. Sessions start there like in any project.
  static func folder(_ directory: String, among projects: [OpenCodeProject]) -> Self {
    if let known = projects.first(where: { $0.directory == directory }) { return known }
    let name = ProjectMark.folderName(fromPath: directory)
    return Self(id: "folder:" + directory, name: name.isEmpty ? directory : name, directory: directory)
  }

  /// The computer's root or a person's home folder (`/Users/kit`,
  /// `/home/kit`, `/root`, `C:\Users\kit`): where sessions land when no
  /// project was chosen, not a project someone works in.
  var isHomeFolder: Bool {
    var parts = directory.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map { $0.lowercased() }
    if let drive = parts.first, drive.count == 2, drive.hasSuffix(":") { parts.removeFirst() }
    switch parts.count {
    case 0: return true
    case 1: return parts[0] == "root" || parts[0] == "~"
    case 2: return parts[0] == "users" || parts[0] == "home" || parts == ["var", "root"]
    default: return false
    }
  }
}

/// One folder on the server and the folders directly inside it, as
/// absolute paths (`GET /api/fs/list`).
nonisolated struct OpenCodeDirectoryListing: Equatable, Sendable {
  var directory: String
  var folders: [String]
}

nonisolated struct OpenCodeModelRef: Hashable, Codable, Sendable {
  var id: String
  var providerID: String
  /// The reasoning variant (`high`, `max`, …); nil is the model's default.
  var variant: String? = nil

  /// The same model, ignoring the variant.
  func sameModel(as other: OpenCodeModelRef) -> Bool { id == other.id && providerID == other.providerID }
}

nonisolated struct OpenCodeModel: Equatable, Identifiable, Sendable {
  var modelID: String
  var providerID: String
  var name: String
  /// `capabilities.input`: the media the model reads natively ("image", "pdf", …).
  var inputs: Set<String> = []
  /// `limit.context`: the model's context window in tokens.
  var contextLimit: Int? = nil
  /// The catalog key (`Model.Info.id`) when it differs from the API model ID.
  /// Message and session model refs name this key.
  var catalogID: String? = nil
  /// Reasoning variants (`low`, `high`, `max`, …), in the server's order.
  var variants: [String] = []
  /// `canonical`: the provider this one stands for (a Console connection's
  /// `console-…` names its upstream), for its icon.
  var canonicalProviderID: String? = nil

  /// The catalog key: unique per provider, unlike `modelID`, which entries
  /// such as a model and its Fast mode share.
  var key: String { catalogID ?? modelID }
  var id: String { "\(providerID)/\(key)" }
  var ref: OpenCodeModelRef { ref(variant: nil) }

  /// Compact display name that drops a leading vendor or umbrella word when the
  /// provider mark and remaining model name already identify it
  /// (`"Claude Opus 5.5"` → `"Opus 5.5"`, `"Anthropic: Claude Sonnet 5.5"` → `"Sonnet 5.5"`).
  var shortName: String {
    Self.computeShortName(name, providerID: providerID, canonicalProviderID: canonicalProviderID)
  }

  func matches(_ ref: OpenCodeModelRef) -> Bool {
    providerID == ref.providerID && key == ref.id
  }

  func ref(variant: String?) -> OpenCodeModelRef {
    OpenCodeModelRef(id: key, providerID: providerID, variant: variant)
  }

  private static let vendorPrefixes: [String] = [
    "OpenCode Zen", "OpenCode", "GitHub Copilot", "OpenRouter",
    "Amazon Bedrock", "Amazon", "Google Vertex", "Google",
    "Anthropic", "OpenAI", "Meta AI", "Meta", "Microsoft", "Azure",
    "xAI", "Cohere", "Alibaba", "Moonshot AI", "Moonshot",
    "Zhipu AI", "Zhipu", "Fireworks AI", "Fireworks", "Novita", "NVIDIA",
    "DeepSeek", "Mistral AI", "Mistral",
  ]

  private static let familyPrefixes: [String] = [
    "Claude", "Gemini", "Mistral", "DeepSeek", "Grok", "Llama", "Qwen",
  ]

  private static let genericTierWords: Set<String> = [
    "pro", "flash", "mini", "nano", "lite", "fast", "ultrafast", "ultra",
    "max", "plus", "turbo", "large", "medium", "small", "coder", "code",
    "instruct", "chat", "thinking", "reasoning", "preview", "experimental",
    "free", "open", "super", "lightning", "spark", "latest",
  ]

  private static func computeShortName(_ raw: String, providerID: String, canonicalProviderID: String?) -> String {
    var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !result.isEmpty else { return raw }

    // 1. Strip explicit "<Vendor>: " or "<Vendor> / " prefix, or a leading
    //    company prefix when followed by the model's own name.
    let dynamicVendors = [
      ModelProviderGroup.canonicalVendorTitle(for: providerID),
      canonicalProviderID.map(ModelProviderGroup.canonicalVendorTitle(for:)),
    ].compactMap(\.self)
    for prefix in dynamicVendors + vendorPrefixes {
      if let stripped = stripPrefix(prefix, from: result, requireAlphabeticSubmodel: false) {
        result = stripped
        break
      }
    }

    // 2. Strip a redundant umbrella family word ("Claude Opus 5.5" → "Opus 5.5")
    //    when the next word is a distinct alphabetic sub-model name rather than
    //    a version ("Gemini 4 Argon") or size tier ("Mistral Large 4").
    for family in familyPrefixes {
      if let stripped = stripPrefix(family, from: result, requireAlphabeticSubmodel: true) {
        result = stripped
        break
      }
    }

    return result
  }

  private static func stripPrefix(_ prefix: String, from text: String, requireAlphabeticSubmodel: Bool) -> String? {
    guard text.count > prefix.count,
          let range = text.range(of: prefix, options: [.anchored, .caseInsensitive])
    else { return nil }
    let tail = text[range.upperBound...]
    guard let firstSep = tail.first, firstSep == " " || firstSep == ":" || firstSep == "/" else {
      return nil
    }
    let hasExplicitDelimiter = tail.hasPrefix(":") || tail.hasPrefix(" /") || tail.hasPrefix("/")
    let remainder = tail.drop { $0 == " " || $0 == ":" || $0 == "/" || $0 == "-" }
    guard !remainder.isEmpty else { return nil }
    let firstToken = remainder.prefix { !$0.isWhitespace && $0 != "(" }
    guard let firstChar = firstToken.first, firstChar.isLetter else { return nil }
    let lowerToken = firstToken.lowercased()
    if genericTierWords.contains(lowerToken) { return nil }
    if requireAlphabeticSubmodel {
      guard firstToken.allSatisfy(\.isLetter) else { return nil }
    } else if !hasExplicitDelimiter {
      // Without ":" or "/", keep family names whose next token is just a version
      // ("DeepSeek V4.1", "Mistral 7B").
      if (prefix.caseInsensitiveCompare("DeepSeek") == .orderedSame
          || prefix.caseInsensitiveCompare("Mistral") == .orderedSame)
        && !firstToken.allSatisfy(\.isLetter) {
        return nil
      }
    }
    return String(remainder)
  }
}

extension [OpenCodeModel] {
  /// Refs name catalogue keys. An API ID shared by Fast/Ultrafast siblings
  /// must never select one of those modes in place of the base model.
  nonisolated func model(for ref: OpenCodeModelRef) -> OpenCodeModel? {
    first { $0.matches(ref) }
  }

  /// Short names shared by more than one model in this collection, so rows with
  /// those names show their provider to disambiguate them.
  nonisolated var ambiguousShortNames: Set<String> {
    var counts: [String: Int] = [:]
    var seenIDs: Set<String> = []
    for model in self where seenIDs.insert(model.id).inserted {
      counts[model.shortName, default: 0] += 1
    }
    return Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
  }
}

/// How the app names a reasoning variant, and orders a model's variants.
nonisolated enum ModelVariant {
  private static let order = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

  static func label(_ id: String) -> String {
    switch id {
    case "none": "Off"
    case "xhigh": "Extra High"
    case "max": "Max"
    default: id.prefix(1).uppercased() + id.dropFirst()
    }
  }

  /// Known efforts from lowest to highest; anything else keeps the server's order, after them.
  static func sorted(_ ids: [String]) -> [String] {
    ids.enumerated().sorted { a, b in
      let x = order.firstIndex(of: a.element) ?? order.count + a.offset
      let y = order.firstIndex(of: b.element) ?? order.count + b.offset
      return x < y
    }.map(\.element)
  }
}

nonisolated struct OpenCodeModelCatalog: Equatable, Sendable {
  var models: [OpenCodeModel]
  /// `GET /api/model/default`: the configured `model`, else the server's
  /// newest available model.
  var defaultModel: OpenCodeModel?
  /// The `model` the person's OpenCode config sets (`GET /api/config`), if any.
  var configuredModel: OpenCodeModelRef? = nil
}

nonisolated struct OpenCodeSession: Equatable, Codable, Identifiable, Sendable {
  var id: String
  var title: String
  var projectID: String
  var directory: String
  var updatedAt: Date
  var idleMilliseconds: Int64? = nil
  var viewedMilliseconds: Int64? = nil
  var model: OpenCodeModelRef? = nil
  var parentID: String? = nil
  var agent: String? = nil
  /// Spend in USD for this session alone (`Session.Info.cost`).
  var cost: Double? = nil
  /// Always Notify: the notify plugin notifies when any of its runs ends, not
  /// only ones prompted from this phone (`metadata.notification.always`).
  var alwaysNotify = false
  /// A staged undo (V2's `Session.Revert`): this message and everything after
  /// it are hidden until a new prompt drops them or Redo brings them back.
  var revertMessageID: String? = nil
  /// When the session was archived (`time.archived`); nil while it isn't.
  var archivedMilliseconds: Int64? = nil
}

nonisolated extension OpenCodeSession {
  /// Archived sessions stay out of Recents, search, Catch Up and the
  /// system's lists, as on desktop.
  var isArchived: Bool { archivedMilliseconds != nil }
}

// In an extension, so the memberwise initializer stays synthesized.
nonisolated extension OpenCodeSession {
  /// Home snapshots cached by earlier builds have no `alwaysNotify`.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    title = try container.decode(String.self, forKey: .title)
    projectID = try container.decode(String.self, forKey: .projectID)
    directory = try container.decode(String.self, forKey: .directory)
    updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    idleMilliseconds = try container.decodeIfPresent(Int64.self, forKey: .idleMilliseconds)
    viewedMilliseconds = try container.decodeIfPresent(Int64.self, forKey: .viewedMilliseconds)
    model = try container.decodeIfPresent(OpenCodeModelRef.self, forKey: .model)
    parentID = try container.decodeIfPresent(String.self, forKey: .parentID)
    agent = try container.decodeIfPresent(String.self, forKey: .agent)
    cost = try container.decodeIfPresent(Double.self, forKey: .cost)
    alwaysNotify = try container.decodeIfPresent(Bool.self, forKey: .alwaysNotify) ?? false
    revertMessageID = try container.decodeIfPresent(String.self, forKey: .revertMessageID)
    archivedMilliseconds = try container.decodeIfPresent(Int64.self, forKey: .archivedMilliseconds)
  }
}

/// The context window the session's latest reply filled, as the TUI measures
/// it: the last assistant message with usage after the last completed
/// compaction, all of its tokens, against the model that produced it.
nonisolated struct OpenCodeContextUsage: Equatable, Sendable {
  var tokens: Int
  var model: OpenCodeModelRef
}

/// One read of the session's tail for context usage.
nonisolated enum OpenCodeContextReading: Equatable, Sendable {
  case measured(OpenCodeContextUsage)
  /// Nothing fills the context: a fresh session or one just compacted.
  case empty
  /// The read window held no answer either way; keep what is shown.
  case inconclusive
}

/// A session export's file-ready content.
nonisolated enum OpenCodeExportFormat: String, Equatable, Sendable, CaseIterable {
  case markdown, json

  var fileExtension: String {
    switch self {
    case .markdown: "md"
    case .json: "json"
    }
  }
}

nonisolated struct OpenCodeSessionFamily: Equatable, Sendable {
  var sessions: [OpenCodeSession]
  var activeSessionIDs: Set<String>
}

/// A running server shell (`Shell.Info`). Agent shell tools and user `!`
/// commands both create one; `metadata.sessionID` names the owner.
nonisolated struct OpenCodeShell: Equatable, Identifiable, Sendable {
  var id: String
  var command: String
  var sessionID: String?
  /// User `!` commands are created with `metadata.background`.
  var isUserCommand = false
  /// Read from `GET /api/shell` rather than observed starting live. A listed
  /// shell no loaded tool call owns predates this view, so it is background.
  var isListed = false
  var status: Status = .running
  /// Set once the command exits on its own.
  var exitCode: Int? = nil
  var startedAt: Date? = nil
  var completedAt: Date? = nil

  enum Status: String, Equatable, Sendable {
    case running, exited, timeout, killed
  }

  var title: String { command.firstLine }
}

/// A background job (`GET /api/experimental/job`). Only running jobs are
/// kept: they keep their subagent listed, and a Code Mode script moved to
/// the background shows on its own.
nonisolated struct OpenCodeJob: Equatable, Identifiable, Sendable {
  enum Kind: String, Equatable, Sendable { case shell, subagent, image, video, codemode }

  var id: String
  /// Nil for a kind this app doesn't know.
  var kind: Kind?
  var sessionID: String
  var childSessionID: String? = nil
  var isRunning = true
  var startedAt: Date? = nil

  /// A subagent job belongs to the child it runs.
  var ownerSessionID: String { kind == .subagent ? childSessionID ?? sessionID : sessionID }
}

/// A backgrounded Code Mode script's row: its first line, or its job's ID.
nonisolated struct BackgroundScript: Equatable, Identifiable, Sendable {
  var id: String
  var title: String
  var startedAt: Date?
}

/// One page of a shell's captured combined output (`GET /api/shell/{id}/output`).
/// Cursors are absolute byte offsets into the capture file.
nonisolated struct OpenCodeShellOutputPage: Equatable, Decodable, Sendable {
  var output: String
  /// The byte after this page: where the next read starts.
  var cursor: Int
  /// Bytes captured so far.
  var size: Int
}

nonisolated struct OpenCodeHomeSnapshot: Equatable, Codable, Sendable {
  var projects: [OpenCodeProject]
  var sessions: [OpenCodeSession]
  var activeSessionIDs: Set<String>
  /// Only ancestry for active sessions; optional for older on-disk snapshots.
  var activeSessionParents: [String: String]? = nil
  /// The cursor of the page after `sessions`; nil at the end of the list.
  var nextCursor: String? = nil
  /// The folder the server was started in (`GET /api/location`), kept with
  /// the saved snapshot; nil until the server has said.
  var defaultDirectory: String? = nil
}

/// One page of root, unarchived sessions, newest first (`GET /api/session`).
nonisolated struct OpenCodeSessionPage: Equatable, Sendable {
  var sessions: [OpenCodeSession]
  /// The cursor of the older page; nil at the end of the list.
  var next: String?
}

nonisolated enum OpenCodeSessionPageRequest: Equatable, Sendable {
  /// The newest page whose titles match `search`.
  case search(String)
  /// The page after one already read; the cursor carries its filters.
  case after(cursor: String)
}

nonisolated enum SessionActivity {
  static func root(of sessionID: String, parents: [String: String]) -> String {
    var id = sessionID
    var seen: Set<String> = [id]
    while let parent = parents[id], seen.insert(parent).inserted { id = parent }
    return id
  }

  static func ancestors(of active: Set<String>, parents: [String: String]) -> Set<String> {
    var busy = active
    for id in active {
      var current = id
      var visited: Set<String> = [id]
      while let parent = parents[current], visited.insert(parent).inserted {
        busy.insert(parent)
        current = parent
      }
    }
    return busy
  }

  /// The parent links on the chains above `active`: all a cache needs.
  static func ancestry(of active: Set<String>, parents: [String: String]) -> [String: String] {
    var links: [String: String] = [:]
    for id in active {
      var current = id
      while let parent = parents[current], links[current] == nil {
        links[current] = parent
        current = parent
      }
    }
    return links
  }

  /// The members of `family` below `id`, at any depth, in family order.
  static func descendants(of id: String, in family: [OpenCodeSession]) -> [OpenCodeSession] {
    var below: Set<String> = [id]
    var grew = true
    while grew {
      grew = false
      for member in family where !below.contains(member.id) {
        if let parent = member.parentID, below.contains(parent) {
          below.insert(member.id)
          grew = true
        }
      }
    }
    return family.filter { $0.id != id && below.contains($0.id) }
  }
}

/// Inbox delivery for a prompt sent while the session is running.
nonisolated enum OpenCodeDelivery: String, Equatable, Sendable {
  case steer, queue

  var pendingLabel: String {
    switch self {
    case .steer: "Steering"
    case .queue: "Queued"
    }
  }

  /// The same glyphs as Send's menu: Steer and Queue.
  var symbolName: String {
    switch self {
    case .steer: "arrow.turn.up.right"
    case .queue: "text.badge.plus"
    }
  }
}
