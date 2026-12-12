import Foundation

/// A skill returned by `GET /api/skill`.
nonisolated struct OpenCodeAutocompleteSkill: Equatable, Hashable, Codable, Sendable, Identifiable {
  var id: String
  var name: String
  var description: String?
}

/// A subagent returned by `GET /api/agent` (`!hidden && mode != "primary"`).
nonisolated struct OpenCodeAutocompleteAgent: Equatable, Hashable, Codable, Sendable, Identifiable {
  var id: String
  var name: String
  var description: String?
  var mode: String = "subagent"
  var hidden: Bool = false

  init(
    id: String? = nil,
    name: String,
    description: String? = nil,
    mode: String = "subagent",
    hidden: Bool = false
  ) {
    self.id = id ?? name
    self.name = name
    self.description = description
    self.mode = mode
    self.hidden = hidden
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, description, mode, hidden
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedName = try container.decodeIfPresent(String.self, forKey: .name)
    let decodedID = try container.decodeIfPresent(String.self, forKey: .id)
    let resolvedName = decodedName ?? decodedID ?? ""
    self.id = decodedID ?? resolvedName
    self.name = resolvedName
    self.description = try container.decodeIfPresent(String.self, forKey: .description)
    self.mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "subagent"
    self.hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
  }
}

/// A slash command returned by `GET /api/command`.
nonisolated struct OpenCodeAutocompleteCommand: Equatable, Hashable, Codable, Sendable, Identifiable {
  var id: String { name }
  var name: String
  var description: String?
}

/// A file returned by `GET /api/fs/find`.
nonisolated struct OpenCodeAutocompleteFile: Equatable, Hashable, Codable, Sendable, Identifiable {
  var id: String { relativePath }
  var relativePath: String
  var absolutePath: String
  var directory: String

  var name: String {
    (relativePath as NSString).lastPathComponent
  }

  var folder: String {
    let parent = (relativePath as NSString).deletingLastPathComponent
    if parent.isEmpty || parent == "." {
      let dirName = (directory as NSString).lastPathComponent
      return dirName.isEmpty ? "Project" : dirName
    }
    return parent
  }
}

/// A root session offered as an `@` mention (`GET /api/session?parentID=null&archived=false`).
/// Like desktop (`composer/model.ts`), the chip shows `@<title>` and the sent
/// text carries `@session:<id>` (`@opencode/util/session-mention`).
nonisolated struct OpenCodeAutocompleteSession: Equatable, Hashable, Codable, Sendable, Identifiable {
  var id: String
  var title: String
  /// The project's name, or the session's folder name.
  var project: String
  var updatedAt: Date

  init(id: String, title: String, project: String, updatedAt: Date) {
    self.id = id
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    self.title = trimmed.isEmpty ? "New Session" : trimmed
    self.project = project
    self.updatedAt = updatedAt
  }

  init(_ session: OpenCodeSession, projects: [OpenCodeProject]) {
    let project = projects.first(where: { $0.id == session.projectID })?.name
      ?? ProjectMark.folderName(fromPath: session.directory)
    self.init(id: session.id, title: session.title, project: project, updatedAt: session.updatedAt)
  }

  /// The token the prompt's text carries in place of the chip.
  var sentToken: String { "@session:\(id)" }

  /// Whether `id` is a complete generated session ID, the only kind desktop offers.
  static func isMentionable(_ id: String) -> Bool {
    SessionLink.exactID(id) == id
  }

  /// Desktop's `matchesSessionTitle` (`composer/session-match.ts`): each query
  /// word starts consecutive title words, case-insensitively. A trailing space
  /// asks for one more title word.
  static func matches(title: String, query: String) -> Bool {
    let words = query.lowercased().components(separatedBy: " ")
    let titleWords = title.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    return titleWords.indices.contains { start in
      words.enumerated().allSatisfy { index, word in
        let position = start + index
        return position < titleWords.count && titleWords[position].hasPrefix(word)
      }
    }
  }

  /// The word the server narrows its search by (desktop's `firstWord`).
  static func serverSearch(for query: String) -> String {
    query.lowercased().components(separatedBy: " ").first ?? ""
  }
}

/// Character span of a mention in the prompt's `text` (`Prompt.Mention` in V2 `/openapi.json`).
nonisolated struct OpenCodeMention: Equatable, Hashable, Codable, Sendable {
  var text: String
  var start: Int
  var end: Int
}

/// An `@agent` mention in `POST /api/session/{id}/prompt` or `/command`.
nonisolated struct OpenCodeAgentMention: Equatable, Hashable, Codable, Sendable {
  var name: String
  var mention: OpenCodeMention?
}

/// A `@skill` mention in `POST /api/session/{id}/prompt` or `/command`.
nonisolated struct OpenCodeSkillMention: Equatable, Hashable, Codable, Sendable {
  var id: String
  var mention: OpenCodeMention?
}

/// A `@file` mention in `POST /api/session/{id}/prompt` or `/command`.
nonisolated struct OpenCodeFileMention: Equatable, Hashable, Codable, Sendable {
  var uri: String
  var name: String?
  var description: String?
  var mention: OpenCodeMention?
}

/// Structured autocomplete mentions carried by a prompt admission request.
nonisolated struct OpenCodeAutocompleteMentions: Equatable, Hashable, Codable, Sendable {
  var files: [OpenCodeFileMention] = []
  var agents: [OpenCodeAgentMention] = []
  var skills: [OpenCodeSkillMention] = []

  var isEmpty: Bool {
    files.isEmpty && agents.isEmpty && skills.isEmpty
  }
}

/// Task-local mentions folded into `OpenCodeClient.promptBody` alongside `PromptPageContext`.
nonisolated enum PromptAutocompleteMentions {
  @TaskLocal static var current: OpenCodeAutocompleteMentions?
}

/// One row or chip item in Composer Autocomplete.
nonisolated struct AutocompleteItem: Equatable, Hashable, Codable, Sendable, Identifiable {
  enum Kind: String, Equatable, Hashable, Codable, Sendable {
    case skill
    case agent
    case file
    case session
    case command
    case empty

    var priority: Double {
      switch self {
      case .skill: 2
      case .agent: 1
      case .session: 0
      case .file: 0
      case .command: 2
      case .empty: -1
      }
    }
  }

  enum Payload: Equatable, Hashable, Codable, Sendable {
    case skill(OpenCodeAutocompleteSkill)
    case agent(OpenCodeAutocompleteAgent)
    case file(OpenCodeAutocompleteFile)
    case session(OpenCodeAutocompleteSession)
    case command(OpenCodeAutocompleteCommand)
    case empty(query: String)
  }

  var id: String
  var kind: Kind
  var title: String
  var label: String
  var searchText: String
  var payload: Payload

  var isSelectable: Bool {
    kind != .empty
  }

  /// The text token placed in `draft` when this item is chosen as an inline chip.
  var draftToken: String {
    switch kind {
    case .command:
      title.hasPrefix("/") ? title : "/\(title)"
    case .skill, .agent, .file:
      title.hasPrefix("@") ? title : "@\(title)"
    case .session:
      "@\(title)"
    case .empty:
      ""
    }
  }

  var accessibilityLabel: String {
    switch kind {
    case .skill: "Skill, \(title)"
    case .agent: "Subagent, \(title)"
    case .file: "File, \(title), \(label)"
    case .session: "Session, \(title), \(label)"
    case .command:
      if label.isEmpty || label == "Command" {
        "Command, \(title)"
      } else {
        "Command, \(title), \(label)"
      }
    case .empty: title
    }
  }

  static func skill(_ skill: OpenCodeAutocompleteSkill) -> Self {
    Self(
      id: "skill:\(skill.id)",
      kind: .skill,
      title: skill.name,
      label: "Skill",
      searchText: "",
      payload: .skill(skill)
    )
  }

  static func agent(_ agent: OpenCodeAutocompleteAgent) -> Self {
    let display = agent.id.isEmpty ? agent.name : agent.id
    return Self(
      id: "agent:\(display)",
      kind: .agent,
      title: display,
      label: "Subagent",
      searchText: agent.name,
      payload: .agent(agent)
    )
  }

  static func file(_ file: OpenCodeAutocompleteFile) -> Self {
    Self(
      id: "file:\(file.relativePath)",
      kind: .file,
      title: file.name,
      label: file.folder,
      searchText: file.relativePath,
      payload: .file(file)
    )
  }

  static func session(_ session: OpenCodeAutocompleteSession) -> Self {
    Self(
      id: "session:\(session.id)",
      kind: .session,
      title: session.title,
      label: session.project,
      searchText: "",
      payload: .session(session)
    )
  }

  static func command(_ command: OpenCodeAutocompleteCommand) -> Self {
    let title = command.name.hasPrefix("/") ? command.name : "/\(command.name)"
    return Self(
      id: "command:\(command.name)",
      kind: .command,
      title: title,
      label: command.description?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "Command",
      searchText: "",
      payload: .command(command)
    )
  }

  static func empty(query: String) -> Self {
    Self(
      id: "empty",
      kind: .empty,
      title: "No matches for “\(query)”",
      label: "",
      searchText: "",
      payload: .empty(query: query)
    )
  }
}

/// An inline chip chosen from Composer Autocomplete.
nonisolated struct ComposerAutocompleteChip: Equatable, Hashable, Codable, Sendable, Identifiable {
  var id: UUID
  var item: AutocompleteItem
  var token: String

  init(id: UUID = UUID(), item: AutocompleteItem) {
    self.id = id
    self.item = item
    self.token = item.draftToken
  }

  /// What the prompt's text carries in place of `token`: a session's stable
  /// `@session:<id>`, as desktop's `serializePrompt` writes it; else the token.
  var sentToken: String {
    if case let .session(session) = item.payload { return session.sentToken }
    return token
  }
}

/// An active `@` or `/` trigger in the composer draft.
nonisolated struct AutocompleteTrigger: Equatable, Hashable, Sendable {
  enum Mode: String, Equatable, Hashable, Sendable {
    case mention = "@"
    case command = "/"
  }

  var mode: Mode
  var query: String
  /// Stable identity for this trigger position so Escape / outside tap dismisses
  /// only this trigger instance until the user backspaces past it or starts another.
  var key: String
  /// UTF-16 offset of the `@` or `/` character in `draft`.
  var utf16Start: Int
  /// UTF-16 end offset of the trigger + query in `draft`.
  var utf16End: Int

  var nsRange: NSRange {
    NSRange(location: utf16Start, length: max(0, utf16End - utf16Start))
  }

  fileprivate static func isWhitespaceUTF16(_ unit: unichar) -> Bool {
    UnicodeScalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
  }

  private static let openMentionPattern = try! NSRegularExpression(
    pattern: #"(?:^|\s)@((?:[^\s@]+(?: [^\s@]+)* ?)?)\z"#
  )

  /// Detects an active `@` (at word start) or `/` (at message start) trigger at
  /// the end of `draft` (or at `caretUTF16Offset` when provided), ignoring
  /// tokens that already belong to chosen `chips`. The mention open at
  /// `openMentionKey` keeps single spaces in its query.
  static func detect(
    in draft: String,
    chips: [ComposerAutocompleteChip] = [],
    caretUTF16Offset: Int? = nil,
    openMentionKey: String? = nil
  ) -> AutocompleteTrigger? {
    let ns = draft as NSString
    let totalLength = ns.length
    guard totalLength > 0 else { return nil }
    let limit = min(max(0, caretUTF16Offset ?? totalLength), totalLength)
    guard limit > 0 else { return nil }

    let chipRanges = Self.resolvedChipRanges(in: draft, chips: chips)
    // If the caret is inside or at the end of an already-committed chip token,
    // it is a chip, not an unchosen trigger.
    if chipRanges.contains(where: { NSMaxRange($0.range) == limit || ($0.range.location < limit && limit <= NSMaxRange($0.range)) }) {
      return nil
    }

    let prefix = ns.substring(to: limit)

    // 1. `/` at the very start of the message (no chips before it, no whitespace, no second `/`).
    if chipRanges.isEmpty, prefix.hasPrefix("/") {
      let body = String(prefix.dropFirst())
      if !body.contains(where: { $0.isWhitespace || $0 == "/" }) {
        return AutocompleteTrigger(
          mode: .command,
          query: body,
          key: "slash:0",
          utf16Start: 0,
          utf16End: limit
        )
      }
      return nil
    }

    // 2. `@` at a word start (start of message or preceded by whitespace) with no
    // whitespace or second `@` after it. An open mention keeps single spaces so
    // multi-word session titles stay searchable (desktop's `inputChanged`).
    if let openMentionKey,
       let match = openMentionPattern.firstMatch(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)) {
      let queryRange = match.range(at: 1)
      let atIndex = queryRange.location - 1
      let candidateRange = NSRange(location: atIndex, length: max(0, limit - atIndex))
      if "at:\(atIndex)" == openMentionKey,
         !chipRanges.contains(where: { NSIntersectionRange(candidateRange, $0.range).length > 0 }) {
        return AutocompleteTrigger(
          mode: .mention,
          query: (prefix as NSString).substring(with: queryRange),
          key: "at:\(atIndex)",
          utf16Start: atIndex,
          utf16End: limit
        )
      }
    }
    let prefixNS = prefix as NSString
    var scan = prefixNS.length
    while scan > 0 {
      let ch = prefixNS.character(at: scan - 1)
      if isWhitespaceUTF16(ch) {
        return nil
      }
      if ch == 0x40 {
        let atIndex = scan - 1
        let candidateRange = NSRange(location: atIndex, length: max(0, limit - atIndex))
        guard !chipRanges.contains(where: { NSIntersectionRange(candidateRange, $0.range).length > 0 }) else {
          return nil
        }
        let isWordStart = atIndex == 0 || isWhitespaceUTF16(prefixNS.character(at: atIndex - 1))
        guard isWordStart else { return nil }
        let query = prefixNS.substring(from: scan)
        guard !query.contains("@") else { return nil }
        return AutocompleteTrigger(
          mode: .mention,
          query: query,
          key: "at:\(atIndex)",
          utf16Start: atIndex,
          utf16End: limit
        )
      }
      scan -= 1
    }
    return nil
  }

  /// Locates each chip's token in `draft` in order, skipping overlapping matches.
  static func resolvedChipRanges(
    in draft: String,
    chips: [ComposerAutocompleteChip]
  ) -> [(chip: ComposerAutocompleteChip, range: NSRange)] {
    guard !chips.isEmpty, !draft.isEmpty else { return [] }
    let ns = draft as NSString
    var result: [(chip: ComposerAutocompleteChip, range: NSRange)] = []
    var searchStart = 0
    for chip in chips {
      let token = chip.token
      guard !token.isEmpty, searchStart < ns.length else { continue }
      var scan = searchStart
      while scan <= ns.length - (token as NSString).length {
        let found = ns.range(of: token, options: [], range: NSRange(location: scan, length: ns.length - scan))
        guard found.location != NSNotFound else { break }
        let validStart = found.location == 0 || isWhitespaceUTF16(ns.character(at: found.location - 1))
        let end = NSMaxRange(found)
        let validEnd: Bool = if end >= ns.length {
          true
        } else {
          isWhitespaceUTF16(ns.character(at: end))
            || (UnicodeScalar(ns.character(at: end)).map { ".,;:!?)]}".unicodeScalars.contains($0) } ?? false)
        }
        if validStart && validEnd {
          result.append((chip, found))
          searchStart = end
          break
        }
        scan = found.location + 1
      }
    }
    return result
  }
}

/// Fuzzy matcher ported directly from the Round 2 web study (`model.js`).
nonisolated enum AutocompleteFuzzy {
  /// Fuzzy score: prefix, word-boundary, camelCase, and consecutive-character bonuses.
  /// Returns `nil` when `query` is not a subsequence of `text`.
  static func score(_ text: String, query: String) -> Double? {
    if query.isEmpty { return 1 }
    let tChars = Array(text)
    let tlChars = Array(text.lowercased())
    let qlChars = Array(query.lowercased())
    guard !qlChars.isEmpty, !tlChars.isEmpty else { return nil }

    var qi = 0
    var run = 0
    var total: Double = 0
    var last = -1
    var start = -1

    for i in 0..<tlChars.count {
      guard qi < qlChars.count else { break }
      guard tlChars[i] == qlChars[qi] else {
        run = 0
        continue
      }
      if start < 0 { start = i }
      let prevChar: Character? = i > 0 ? tChars[i - 1] : nil
      let currChar = tChars[i]
      let boundary = i == 0 || (prevChar.map { "/.-_ ".contains($0) } ?? false)
      let camel = i > 0
        && (prevChar.map { $0.isLowercase } ?? false)
        && currChar.isUppercase
      let consecutive = last == i - 1
      run = consecutive ? run + 1 : 0
      let gap = last >= 0 ? i - last - 1 : i
      total += 10
        + (consecutive ? Double(14 + run * 6) : 0)
        + (boundary ? 18 : camel ? 14 : 0)
        - Double(gap) * 1.5
      last = i
      qi += 1
    }

    guard qi == qlChars.count else { return nil }
    let prefixBonus: Double = String(tlChars).hasPrefix(String(qlChars)) ? 24 : 0
    let startBonus = Double(max(0, 12 - max(0, start)))
    return total + prefixBonus + startBonus - Double(tChars.count) * 0.15
  }

  static func results(_ items: [AutocompleteItem], query: String) -> [AutocompleteItem] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return items }
    var scored: [(item: AutocompleteItem, score: Double, index: Int)] = []
    for (index, item) in items.enumerated() {
      let bareTitle = item.title.hasPrefix("/") || item.title.hasPrefix("@")
        ? String(item.title.dropFirst())
        : item.title
      let s1 = score(bareTitle, query: trimmed) ?? -.infinity
      let s2 = item.searchText.isEmpty ? -.infinity : (score(item.searchText, query: trimmed) ?? -.infinity) * 0.85
      let best = max(s1, s2)
      guard best.isFinite else { continue }
      scored.append((item, best + item.kind.priority, index))
    }
    scored.sort { a, b in
      if abs(a.score - b.score) > 1e-6 { return a.score > b.score }
      return a.index < b.index
    }
    return scored.map(\.item)
  }

  /// Builds the ordered row list for `mode` and `query` matching `model.js` `rowsFor`/`displayRows`.
  static func displayRows(
    mode: AutocompleteTrigger.Mode,
    query: String,
    skills: [OpenCodeAutocompleteSkill],
    agents: [OpenCodeAutocompleteAgent],
    files: [OpenCodeAutocompleteFile],
    commands: [OpenCodeAutocompleteCommand],
    sessions: [OpenCodeAutocompleteSession] = [],
    limit: Int = 8
  ) -> [AutocompleteItem] {
    let rows = fixedRows(
      mode: mode, query: query, skills: skills, agents: agents, files: files, commands: commands, limit: limit
    )
    guard mode == .mention else { return rows }
    // Sessions come already title-matched (`OpenCodeAutocompleteSession.matches`).
    // Like desktop (`editor/interaction.ts`), only session titles hold spaces,
    // and sessions sit after skills and subagents, before files.
    let sessionRows = sessions.map(AutocompleteItem.session)
    if query.contains(where: \.isWhitespace) { return sessionRows }
    guard !sessionRows.isEmpty else { return rows }
    if rows.first?.kind == .empty { return sessionRows }
    let insertion = rows.firstIndex(where: { $0.kind == .file }) ?? rows.endIndex
    var combined = rows
    combined.insert(contentsOf: sessionRows, at: insertion)
    return combined
  }

  private static func fixedRows(
    mode: AutocompleteTrigger.Mode,
    query: String,
    skills: [OpenCodeAutocompleteSkill],
    agents: [OpenCodeAutocompleteAgent],
    files: [OpenCodeAutocompleteFile],
    commands: [OpenCodeAutocompleteCommand],
    limit: Int
  ) -> [AutocompleteItem] {
    let pool: [AutocompleteItem]
    switch mode {
    case .command:
      pool = commands.map(AutocompleteItem.command)
    case .mention:
      pool = skills.map(AutocompleteItem.skill)
        + agents.filter { !$0.hidden && $0.mode != "primary" }.map(AutocompleteItem.agent)
        + files.map(AutocompleteItem.file)
    }

    let matched: [AutocompleteItem]
    if query.isEmpty {
      matched = Array(pool.prefix(limit))
    } else {
      let filtered = results(pool, query: query)
      if filtered.isEmpty {
        matched = [.empty(query: query)]
      } else {
        let fileMatches = mode == .mention ? files.map(AutocompleteItem.file) : []
        var combined = Array(filtered.prefix(limit))
        // If `findFiles` returned server-matched files that already match the query
        // by path/name, ensure they are included in the pool; if a file came back from
        // `/api/fs/find` whose path matched on the server, keep it even if fuzzy score is low.
        if mode == .mention, !fileMatches.isEmpty {
          for fileItem in fileMatches where !combined.contains(where: { $0.id == fileItem.id }) && combined.count < limit {
            combined.append(fileItem)
          }
        }
        matched = combined
      }
    }

    // In `bottom` order, index 0 is the best match and sits nearest the composer
    // (at the bottom of the vertical stack).
    return matched
  }
}

/// How chosen chips in `draft` map onto server requests at send time.
nonisolated enum ComposerAutocompleteDraftResolution: Equatable, Sendable {
  struct CommandExecution: Equatable, Sendable {
    var name: String
    var argumentsText: String
    var mentions: OpenCodeAutocompleteMentions
  }

  struct PromptAugmentation: Equatable, Sendable {
    var mentions: OpenCodeAutocompleteMentions
    /// The sent text with each session chip as `@session:<id>`; nil when no
    /// session chip changed it.
    var text: String? = nil
  }

  case command(CommandExecution)
  case prompt(PromptAugmentation)

  static func resolve(
    draft: String,
    sentPromptText: String? = nil,
    chips: [ComposerAutocompleteChip]
  ) -> ComposerAutocompleteDraftResolution {
    let resolved = AutocompleteTrigger.resolvedChipRanges(in: draft, chips: chips)
    guard !resolved.isEmpty else {
      return .prompt(.init(mentions: .init()))
    }

    let ns = draft as NSString
    var leadingTrimUTF16 = 0
    while leadingTrimUTF16 < ns.length, AutocompleteTrigger.isWhitespaceUTF16(ns.character(at: leadingTrimUTF16)) {
      leadingTrimUTF16 += 1
    }

    if let first = resolved.first,
       first.range.location == leadingTrimUTF16,
       case let .command(command) = first.chip.item.payload {
      let name = command.name.hasPrefix("/") ? String(command.name.dropFirst()) : command.name
      var argStart = NSMaxRange(first.range)
      while argStart < ns.length, AutocompleteTrigger.isWhitespaceUTF16(ns.character(at: argStart)) {
        argStart += 1
      }
      let argumentsText = ns.substring(from: argStart).trimmingCharacters(in: .whitespacesAndNewlines)
      let built = buildMentions(
        entries: Array(resolved.dropFirst()),
        in: argumentsText,
        prefixDelta: -argStart
      )
      return .command(CommandExecution(
        name: name,
        argumentsText: built.text,
        mentions: built.mentions
      ))
    }

    let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let targetText = sentPromptText ?? trimmedDraft
    let targetNS = targetText as NSString
    let trimmedNS = trimmedDraft as NSString
    let locationPrefixUTF16 = (!trimmedDraft.isEmpty && targetText.hasSuffix(trimmedDraft))
      ? (targetNS.length - trimmedNS.length)
      : 0
    let prefixDelta = locationPrefixUTF16 - leadingTrimUTF16
    let built = buildMentions(
      entries: resolved,
      in: targetText,
      prefixDelta: prefixDelta
    )
    return .prompt(PromptAugmentation(mentions: built.mentions, text: built.text == targetText ? nil : built.text))
  }

  /// The draft text for a sent `text`: each session chip's `@session:<id>`
  /// back to its `@<title>` token, so the chips find their places again.
  static func draftText(fromSent text: String, chips: [ComposerAutocompleteChip]) -> String {
    var result = text as NSString
    var searchStart = 0
    for chip in chips where chip.sentToken != chip.token {
      let found = result.range(
        of: chip.sentToken,
        range: NSRange(location: searchStart, length: max(0, result.length - searchStart))
      )
      guard found.location != NSNotFound else { continue }
      result = result.replacingCharacters(in: found, with: chip.token) as NSString
      searchStart = found.location + (chip.token as NSString).length
    }
    return result as String
  }

  /// A Windows drive path becomes `file:///C:/…`.
  static func fileURL(serverPath path: String) -> URL {
    guard path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil else {
      return URL(fileURLWithPath: path)
    }
    return URL(fileURLWithPath: "/" + path.replacingOccurrences(of: "\\", with: "/"))
  }

  /// Mention spans in the sent text. Session chips become `@session:<id>`
  /// there, and the spans after them shift by the length difference, as
  /// desktop's `serializePrompt` does.
  private static func buildMentions(
    entries: [(chip: ComposerAutocompleteChip, range: NSRange)],
    in targetText: String,
    prefixDelta: Int
  ) -> (mentions: OpenCodeAutocompleteMentions, text: String) {
    let targetNS = targetText as NSString
    let sent = NSMutableString(string: targetText)
    var shift = 0
    var fileMentions: [OpenCodeFileMention] = []
    var agentMentions: [OpenCodeAgentMention] = []
    var skillMentions: [OpenCodeSkillMention] = []

    for entry in entries {
      let start = entry.range.location + prefixDelta
      let end = NSMaxRange(entry.range) + prefixDelta
      guard start >= 0, end > start, end <= targetNS.length else { continue }
      let value = targetNS.substring(with: NSRange(location: start, length: end - start))
      guard value == entry.chip.token else { continue }
      let sentToken = entry.chip.sentToken
      if sentToken != value {
        sent.replaceCharacters(in: NSRange(location: start + shift, length: end - start), with: sentToken)
        shift += (sentToken as NSString).length - (end - start)
        continue
      }
      let mention = OpenCodeMention(text: value, start: start + shift, end: end + shift)
      switch entry.chip.item.payload {
      case let .skill(skill):
        skillMentions.append(OpenCodeSkillMention(id: skill.id, mention: mention))
      case let .agent(agent):
        agentMentions.append(OpenCodeAgentMention(name: agent.id.isEmpty ? agent.name : agent.id, mention: mention))
      case let .file(file):
        let fileURL = Self.fileURL(serverPath: file.absolutePath)
        fileMentions.append(
          OpenCodeFileMention(
            uri: fileURL.absoluteString,
            name: file.name,
            description: file.relativePath,
            mention: mention
          )
        )
      case .session, .command, .empty:
        break
      }
    }

    let mentions = OpenCodeAutocompleteMentions(
      files: fileMentions,
      agents: agentMentions,
      skills: skillMentions
    )
    return (mentions, sent as String)
  }
}
