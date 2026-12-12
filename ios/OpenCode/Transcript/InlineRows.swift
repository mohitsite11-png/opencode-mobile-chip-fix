import Foundation

/// What a Used N group shows: one row per tool in a band, with consecutive
/// reads merged into one row and notices kept where they arrived. Pure, so
/// the merging and labels are unit-tested apart from the views.
nonisolated struct InlineToolRow: Equatable, Identifiable, Sendable {
  enum Kind: Equatable, Sendable {
    case tool(OpenCodeToolCall)
    /// Consecutive settled reads: “Read .config, README.md, …”.
    case reads([OpenCodeToolCall])
    case notice(text: String, isError: Bool)
  }

  /// The first member's transcript item ID: it keys the row's disclosure.
  var id: String
  var memberIDs: [String]
  var kind: Kind

  var name: String {
    switch kind {
    case let .tool(call): call.displayName
    case .reads: "Read"
    case let .notice(text, _): TranscriptNoticeKind.heading(ofNotice: text)
    }
  }

  var detail: String? {
    switch kind {
    case let .tool(call): Self.detail(for: call)
    case let .reads(calls): calls.compactMap(Self.detail(for:)).joined(separator: ", ").nonEmpty
    case let .notice(text, _):
      text.components(separatedBy: " · ").dropFirst().joined(separator: " · ").nonEmpty
    }
  }

  /// Only commands are mono.
  var detailIsCommand: Bool {
    if case let .tool(call) = kind { call.isShell } else { false }
  }

  var isFailed: Bool {
    switch kind {
    case let .tool(call): call.status == .error && call.decline == nil
    case .reads: false
    case let .notice(_, isError): isError
    }
  }

  var isRunning: Bool {
    if case let .tool(call) = kind { call.status == .running || call.status == .streaming } else { false }
  }

  var isDenied: Bool {
    if case let .tool(call) = kind { call.decline != nil } else { false }
  }

  /// The group's rows in order. Reads merge only while they run back to
  /// back and settled cleanly, so a failed or running read keeps its own row.
  static func rows(_ items: [OpenCodeTranscriptItem]) -> [InlineToolRow] {
    var rows: [InlineToolRow] = []
    for item in items {
      switch item {
      case let .tool(id, call):
        if isMergeableRead(call), let last = rows.last {
          switch last.kind {
          case let .reads(calls):
            rows[rows.count - 1].kind = .reads(calls + [call])
            rows[rows.count - 1].memberIDs.append(id)
            continue
          case let .tool(previous) where isMergeableRead(previous):
            rows[rows.count - 1].kind = .reads([previous, call])
            rows[rows.count - 1].memberIDs.append(id)
            continue
          default:
            break
          }
        }
        rows.append(.init(id: id, memberIDs: [id], kind: .tool(call)))
      case let .notice(id, text, isError, _):
        rows.append(.init(id: id, memberIDs: [id], kind: .notice(text: text, isError: isError)))
      default:
        continue
      }
    }
    return rows
  }

  private static func isMergeableRead(_ call: OpenCodeToolCall) -> Bool {
    call.name == "read" && call.status == .completed && call.decline == nil
  }

  /// A row's one-line detail. Code Mode's `execute` names the tools its
  /// script called (or the catalog search it ran), never its code; a skill
  /// names the skill.
  static func detail(for call: OpenCodeToolCall) -> String? {
    let input = call.input.object
    func string(_ key: String) -> String? {
      input?[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }
    switch call.name {
    case "execute":
      guard let code = string("code") else { return nil }
      let tools = OpenCodeToolCall.calledTools(in: code)
      if !tools.isEmpty { return tools.joined(separator: ", ") }
      if let lookup = catalogSearch(in: code) {
        return "search " + (lookup.contains(" ") ? "“\(lookup)”" : lookup)
      }
      return nil
    case "skill":
      return string("id") ?? string("name") ?? call.metadata["name"]?.string?.nonEmpty
    default:
      return call.subtitle
    }
  }

  /// What a Code Mode `search({ namespace, query })` looked up: the
  /// namespace when it names one, else the query.
  static func catalogSearch(in code: String) -> String? {
    guard let match = code.firstMatch(of: /\bsearch\s*\(\s*\{([^}]*)\}/) else { return nil }
    let arguments = String(match.output.1)
    func value(_ key: String) -> String? {
      let pattern = try? Regex("\\b\(key)\\s*:\\s*[\"'`]([^\"'`]+)[\"'`]")
      guard let pattern, let found = arguments.firstMatch(of: pattern),
            let captured = found.output[1].substring else { return nil }
      return String(captured).trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }
    return value("namespace") ?? value("query")
  }
}

/// The collapsed Used N header: “Used 12 tools”, or “Used 12 tools · 1 failed”
/// in red when a call failed.
nonisolated struct InlineToolGroupHeader: Equatable, Sendable {
  var title: String
  var failed: Int
  /// The existing quiet cue: failed notices, or Denied.
  var cue: String?

  init(_ items: [OpenCodeTranscriptItem]) {
    let (label, cue) = TranscriptEntryView.toolGroupLabel(items)
    title = label
    self.cue = cue
    failed = items.count { item in
      guard case let .tool(_, call) = item else { return false }
      return call.status == .error && call.decline == nil
    }
  }

  var spoken: String {
    [title, failed > 0 ? "\(failed) failed" : nil, cue].compactMap { $0 }.joined(separator: ", ")
  }
}

/// An answered question in the band: the draft or question as a muted
/// quote, then every option in the order offered (yours primary with a ✓,
/// the rest tertiary) and anything typed. A quoted draft at the end of a
/// question becomes the quote, and a stray “?” after its closing quote is
/// dropped.
nonisolated enum InlineQuestion {
  struct Line: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
      /// A form's question title, when there are several.
      case header
      /// The draft or question, muted.
      case prompt
      /// What you chose or typed: primary, with a ✓.
      case chosen
      /// An option you didn't pick: tertiary.
      case unchosen
      /// What you decided without choosing (Dismissed): primary.
      case decision
      /// What the agent reports, or your reason: secondary.
      case note
    }

    var text: String
    var kind: Kind
  }

  static func quote(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // Long enough to be a draft, so “Keep "A" or "B"?” stays a question.
    if let match = trimmed.wholeMatch(of: /(?s)(.*?)[:\s]*["“]([^"”]{20,})["”]\s*\??/) {
      return String(match.output.2).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return trimmed
  }

  /// Each question's option labels, aligned with `OpenCodeToolCall.questions`.
  static func options(in call: OpenCodeToolCall) -> [[String]] {
    guard case let .array(values)? = call.input.object?["questions"] else { return [] }
    return values.compactMap { value -> [String]? in
      guard let object = value.object,
            object["question"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty != nil
      else { return nil }
      guard case let .array(options)? = object["options"] else { return [] }
      return options.compactMap { ($0.object?["label"]?.string ?? $0.string)?.nonEmpty }
    }
  }

  static func lines(
    questions: [OpenCodeQuestion],
    options: [[String]],
    answers: [[String]],
    dismissed: Bool,
    reason: String?
  ) -> [Line] {
    var lines: [Line] = []
    for (index, question) in questions.enumerated() {
      if questions.count > 1, !question.header.isEmpty { lines.append(.init(text: question.header, kind: .header)) }
      lines.append(.init(text: quote(question.question), kind: .prompt))
      let offered = index < options.count ? options[index] : []
      let picked = dismissed || index >= answers.count ? [] : answers[index]
      for option in offered {
        lines.append(.init(text: option, kind: picked.contains(option) ? .chosen : .unchosen))
      }
      for typed in picked where !offered.contains(typed) {
        lines.append(.init(text: offered.isEmpty ? typed : "“\(typed)”", kind: .chosen))
      }
      if !dismissed, picked.isEmpty { lines.append(.init(text: "No answer", kind: .note)) }
    }
    if dismissed {
      lines.append(.init(text: "Dismissed", kind: .decision))
      if let reason { lines.append(.init(text: "“\(reason)”", kind: .note)) }
    }
    return lines
  }
}
