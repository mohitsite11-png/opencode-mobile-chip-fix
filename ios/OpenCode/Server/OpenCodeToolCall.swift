import Foundation

nonisolated enum OpenCodeJSONValue: Hashable, Codable, Sendable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([Self])
  case object([String: Self])

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let value = try? container.decode(String.self) { self = .string(value) }
    else if let value = try? container.decode(Bool.self) { self = .bool(value) }
    else if let value = try? container.decode(Double.self) { self = .number(value) }
    else if let value = try? container.decode([String: Self].self) { self = .object(value) }
    else if let value = try? container.decode([Self].self) { self = .array(value) }
    else if container.decodeNil() { self = .null }
    else { self = .object(try container.decode([String: Self].self)) }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case let .bool(value): try container.encode(value)
    case let .number(value): try container.encode(value)
    case let .string(value): try container.encode(value)
    case let .array(value): try container.encode(value)
    case let .object(value): try container.encode(value)
    }
  }

  var object: [String: Self]? {
    guard case let .object(value) = self else { return nil }
    return value
  }

  var string: String? {
    guard case let .string(value) = self else { return nil }
    return value
  }

  var displayText: String {
    switch self {
    case .null: "null"
    case let .bool(value): value.description
    case let .number(value): value.formatted()
    case let .string(value): value
    case .array, .object:
      (try? String(data: JSONEncoder.pretty.encode(self), encoding: .utf8)) ?? ""
    }
  }

  /// One-line JSON for structured tool arguments.
  var compactText: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? String(data: encoder.encode(self), encoding: .utf8)) ?? displayText
  }

  func needsBounding(stringLimit: Int, collectionLimit: Int) -> Bool {
    switch self {
    case .null, .bool, .number: return false
    case let .string(value):
      guard value.utf8.count > stringLimit,
            let end = value.index(value.startIndex, offsetBy: stringLimit, limitedBy: value.endIndex)
      else { return false }
      return end < value.endIndex
    case let .array(values):
      return values.count > collectionLimit || values.contains { $0.needsBounding(stringLimit: stringLimit, collectionLimit: collectionLimit) }
    case let .object(values):
      return values.count > collectionLimit || values.values.contains { $0.needsBounding(stringLimit: stringLimit, collectionLimit: collectionLimit) }
    }
  }

  func bounded(stringLimit: Int = 20_000, collectionLimit: Int = 100) -> Self {
    guard needsBounding(stringLimit: stringLimit, collectionLimit: collectionLimit) else { return self }
    func bound(_ value: Self) -> Self { value.bounded(stringLimit: stringLimit, collectionLimit: collectionLimit) }
    switch self {
    case let .string(value): return .string(value.bounded(to: stringLimit))
    case let .array(values) where values.count <= collectionLimit: return .array(values.map(bound))
    case let .array(values): return .array(values.prefix(collectionLimit).map(bound))
    case let .object(values) where values.count <= collectionLimit: return .object(values.mapValues(bound))
    case let .object(values):
      // Keep a deterministic subset: the first keys in sorted order.
      return .object(Dictionary(uniqueKeysWithValues: values.sorted(by: { $0.key < $1.key }).prefix(collectionLimit).map {
        ($0.key, bound($0.value))
      }))
    default: return self
    }
  }
}

/// How much of a tool call the transcript keeps, whether it came from a REST
/// window or the live stream, so a live call and its settled read match.
nonisolated enum OpenCodeToolBounds {
  static let textLimit = 20_000

  static func output(_ texts: [String]) -> [String] { texts.map { $0.bounded(to: textLimit) } }

  static func metadata(_ metadata: [String: OpenCodeJSONValue]) -> [String: OpenCodeJSONValue] {
    metadata.values.contains { $0.needsBounding(stringLimit: textLimit, collectionLimit: 100) }
      ? metadata.mapValues { $0.bounded() }
      : metadata
  }
}

nonisolated struct OpenCodeToolCall: Equatable, Codable, Sendable {
  enum Status: String, Equatable, Codable, Sendable { case streaming, running, completed, error }

  var callID: String
  var messageID: String? = nil
  var name: String
  var status: Status
  var input: OpenCodeJSONValue
  var output: [String]
  var error: String?
  /// The error's `type`, such as `permission.rejected`.
  var errorType: String? = nil
  var metadata: [String: OpenCodeJSONValue]
  /// Optional for snapshots saved before tool images were supported.
  var images: [OpenCodeImageAttachment]? = nil
  var movies: [OpenCodeTranscriptFile]? = nil
  /// When the tool began running (`time.ran`, else `time.created`). Live
  /// events don't carry it; REST windows do.
  var startedAt: Date? = nil
  /// When it settled (`time.completed`), from REST windows only.
  var completedAt: Date? = nil

  var imageAttachments: [OpenCodeImageAttachment] { images ?? [] }

  var isShell: Bool { name == "shell" || name == "bash" }

  /// The row title shared with the Used N summary, as the desktop app names
  /// tools: "Shell", "Read", "Web fetch". OpenCode's own plugin tools drop
  /// their product prefix: `opencode_image_edit` is "Image edit".
  var displayName: String { Self.displayName(for: name) }

  static func displayName(for name: String) -> String {
    if name == "bash" { return "Shell" }
    let bare = name.hasPrefix("opencode_") && name.count > 9 ? String(name.dropFirst(9)) : name
    let words = bare.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
    return words.prefix(1).uppercased() + words.dropFirst()
  }

  private func inputString(_ key: String) -> String? {
    input.object?[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
  }

  private var inputPath: String? {
    ["path", "filePath", "file_path"].lazy.compactMap(inputString).first
  }

  /// The file a read, write, or edit touched, when its name is one the
  /// viewer can open (folders and globs are not).
  var fileReference: AgentFileReference? {
    guard !isShell, let path = inputPath, !path.contains("*"),
          let file = AgentFileReference.withLocation(path), file.hasViewableName
    else { return nil }
    return file
  }

  /// The row's one-line detail: the command, file name, pattern, URL, or query.
  var subtitle: String? {
    if isShell { return inputString("command")?.firstLine }
    if name == "execute", let code = inputString("code") {
      let tools = Self.calledTools(in: code)
      return tools.isEmpty ? code.firstLine : tools.joined(separator: ", ")
    }
    if let path = inputPath {
      return (path as NSString).lastPathComponent
    }
    return ["pattern", "url", "query", "description", "name"].lazy.compactMap(inputString).first?.firstLine
  }

  /// The tools a Code Mode script calls, in order: `slack.search` for
  /// `tools.slack.search(` or `tools["slack"].search(`.
  static func calledTools(in code: String) -> [String] {
    let pattern = /\btools(?:\.([A-Za-z_][\w]*)|\[\s*["']([^"']+)["']\s*\])(?:\.([A-Za-z_][\w]*)|\[\s*["']([^"']+)["']\s*\])?\s*\(/
    var seen: [String] = []
    for match in code.matches(of: pattern) {
      guard let namespace = match.output.1 ?? match.output.2 else { continue }
      let name = [String(namespace), (match.output.3 ?? match.output.4).map(String.init)].compactMap { $0 }.joined(separator: ".")
      if !seen.contains(name) { seen.append(name) }
    }
    return seen
  }

  /// Readable arguments for the expanded row: scalars as text, anything
  /// structured as compact JSON. The shell command has its own block.
  var arguments: [(key: String, value: String)] {
    guard let values = input.object else {
      if case let .string(raw) = input, !raw.isEmpty { return [("input", raw)] }
      return []
    }
    return values.keys.sorted().compactMap { key in
      if isShell && (key == "command" || key == "description") { return nil }
      guard let value = values[key] else { return nil }
      switch value {
      case .null: return nil
      case let .string(text): return (key, text)
      case let .bool(flag): return (key, flag ? "true" : "false")
      case let .number(number): return (key, number.formatted(.number.grouping(.never)))
      case .array, .object: return (key, value.compactText)
      }
    }
  }
}

nonisolated extension OpenCodeToolCall.Status {
  static func tool(_ value: String?) -> Self { value.flatMap(Self.init(rawValue:)) ?? .completed }

  static func shell(_ value: String?, exit: Int?) -> Self {
    switch value {
    case "running": .running
    case "exited" where exit == nil || exit == 0: .completed
    default: .error
    }
  }
}

nonisolated struct OpenCodeQuestion: Equatable, Sendable {
  var question: String
  var header: String
}

nonisolated extension OpenCodeToolCall {
  /// The question tool remains in transcript history after it is answered.
  var questions: [OpenCodeQuestion]? {
    guard name == "question",
          case let .array(values)? = input.object?["questions"] else { return nil }
    let questions = values.compactMap(OpenCodeQuestion.init(toolInput:))
    return questions.isEmpty ? nil : questions
  }

  /// The question tool's answers, one list per question (`metadata.answers`).
  var questionAnswers: [[String]] {
    guard case let .array(values)? = metadata["answers"] else { return [] }
    return values.map { value in
      guard case let .array(items) = value else { return [] }
      return items.compactMap(\.string)
    }
  }

  /// The person said no: a denied permission or a dismissed question. These
  /// read as answers, not failures.
  enum Decline: Equatable, Sendable { case denied, dismissed }

  static let declinedMessage = "The user declined this tool call"

  var decline: Decline? {
    guard status == .error else { return nil }
    if name == "question" { return .dismissed }
    if errorType == "permission.rejected" || error == Self.declinedMessage { return .denied }
    return nil
  }

  /// What the person said when they denied or dismissed with a reason.
  var declineReason: String? {
    guard decline != nil, let error = error?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty,
          error != Self.declinedMessage, error != "The user dismissed this question" else { return nil }
    return error
  }
}

nonisolated private extension OpenCodeQuestion {
  init?(toolInput: OpenCodeJSONValue) {
    guard let value = toolInput.object,
          let question = value["question"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
          !question.isEmpty else { return nil }
    self.question = question
    header = value["header"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }
}

nonisolated private extension JSONEncoder {
  static var pretty: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
  }
}

nonisolated extension String {
  var nonEmpty: String? { isEmpty ? nil : self }
  var firstLine: String { split(whereSeparator: \.isNewline).first.map(String.init) ?? self }

  func bounded(to limit: Int) -> String {
    // UTF-8 length is O(1) for native strings and never below the character count.
    guard utf8.count > limit,
          let end = index(startIndex, offsetBy: limit, limitedBy: endIndex),
          end < endIndex
    else { return self }
    return String(self[..<end]) + "\n… output truncated"
  }
}
