import Foundation

/// What a background shell's or subagent's notice reports. The notice says
/// which one (“Shell finished”, “Explore failed”), and several of one kind
/// are counted (“2 subagents finished”).
nonisolated struct TranscriptNoticeKind: Hashable, Codable, Sendable {
  enum Source: String, Codable, Sendable {
    case shell
    case subagent

    /// The one place the transcript names these, singular and plural.
    var noun: (one: String, many: String) {
      switch self {
      case .shell: ("shell", "shells")
      case .subagent: ("subagent", "subagents")
      }
    }

    /// “Shell”, “Subagent”.
    var title: String { AgentDisplayName.titleCased(noun.one) }
  }

  enum Outcome: String, Codable, Sendable {
    case finished
    case failed
    case cancelled

    /// What the notice says: a cancelled one was interrupted.
    var word: String { self == .cancelled ? "interrupted" : rawValue }
  }

  var source: Source
  var outcome: Outcome

  /// The notice's own status line, naming a subagent by its agent like the
  /// TUI and desktop: “Explore finished”, else “Subagent finished”.
  func heading(agent: String? = nil) -> String {
    let actor = source == .subagent ? AgentDisplayName.of(agent) ?? source.title : source.title
    return "\(actor) \(outcome.word)"
  }

  /// “1 shell failed”, “2 subagents finished”.
  func count(_ count: Int) -> String {
    "\(count) \(count == 1 ? source.noun.one : source.noun.many) \(outcome.word)"
  }

  /// A notice reads “<heading> · <description>”.
  static func heading(ofNotice text: String) -> String {
    text.components(separatedBy: " · ")[0]
  }
}

nonisolated enum AgentDisplayName {
  /// An agent's ID as people read it, title-cased like the TUI's
  /// `Locale.titlecase`: “explore” → “Explore”, “code-reviewer” → “Code-Reviewer”.
  static func of(_ id: String?) -> String? {
    guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
    return titleCased(id)
  }

  static func titleCased(_ text: String) -> String {
    var result = ""
    var atWordStart = true
    for character in text {
      let isWord = character.isLetter || character.isNumber || character == "_"
      result += atWordStart && isWord ? character.uppercased() : String(character)
      atWordStart = !isWord
    }
    return result
  }
}
