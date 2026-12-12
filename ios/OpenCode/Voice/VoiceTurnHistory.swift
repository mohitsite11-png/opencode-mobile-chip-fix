import Foundation

/// Bounded 40-turn ring buffer and seed-offset bookkeeping shared by both
/// voice coordinators when seeding a replacement session.
nonisolated struct VoiceTurnHistory: Equatable, Sendable {
  struct Turn: Equatable, Sendable {
    var id: String?
    var role: VoiceTranscriptTail.Role
    var text: String
    /// A reply the connection (or an interruption) stopped mid-way. Seeded
    /// as it is, GPT-Live finishes it on the next session: in Kit's call
    /// (Oct 19) "…it'll lock" came back as "that down. Anyway, …".
    var cutOff = false

    var line: String {
      "\(role == .user ? "User" : "You"): \(text.prefix(600))\(cutOff ? " [cut off; don't finish or repeat it]" : "")"
    }
  }

  private(set) var turns: [Turn] = []
  private var seededTurns = 0
  /// Turns trimmed off the front of `turns`, to keep marks taken across an await.
  private var droppedTurns = 0

  var mark: Int { turns.count + droppedTurns }

  mutating func noteSeeded(at mark: Int) {
    seededTurns = max(0, mark - droppedTurns)
  }

  static let catchUpLead = "Transcript of what was said while the call switched connections, for context. User lines are the user's own words spoken to you, not a note or a result:"

  func catchUp(seeded: Bool) -> (mark: Int, lines: Int, text: String)? {
    guard seeded, turns.count > seededTurns else { return nil }
    let lines = turns[seededTurns...].map(\.line)
    return (mark, lines.count, Self.catchUpLead + "\n" + lines.joined(separator: "\n"))
  }

  /// One system message: the call so far and any work still running.
  func seedText(runningRequests: Int = 0) -> String {
    var text = "This voice call continues from an earlier connection; you keep its context. Carry on naturally and don't mention reconnecting. Don't repeat anything you already said."
    let recent = turns.suffix(10).map(\.line)
    if !recent.isEmpty {
      text += "\n\nThe call so far, oldest first:\n" + recent.joined(separator: "\n")
    }
    if runningRequests > 0 {
      let subject = runningRequests == 1 ? "One request you delegated is" : "\(runningRequests) requests you delegated are"
      text += "\n\n\(subject) still running. Results arrive as system messages starting \"Result of an earlier request\"; deliver each once, then."
    }
    return text
  }

  mutating func append(role: VoiceTranscriptTail.Role, text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    turns.append(Turn(role: role, text: text))
    trim()
  }

  mutating func upsert(id: String, role: VoiceTranscriptTail.Role, text: String, cutOff: Bool = false) {
    if let index = turns.firstIndex(where: { $0.id == id }) {
      turns[index].text = text
      turns[index].cutOff = cutOff
      return
    }
    turns.append(Turn(id: id, role: role, text: text, cutOff: cutOff))
    trim()
  }

  private mutating func trim() {
    guard turns.count > 40 else { return }
    let drop = turns.count - 40
    turns.removeFirst(drop)
    droppedTurns += drop
    seededTurns = max(0, seededTurns - drop)
  }
}

/// The results the voice agent was actually given this call, as short lines.
/// A replacement session only knows what it is seeded with; without these a
/// recap is built from the voice agent's own earlier replies, embellishments
/// included (Kit's call, Oct 19: "kids say stuff…" came back word for word).
nonisolated struct VoiceResultRecord: Equatable, Sendable {
  static let maxEntries = 6
  static let entryLimit = 300

  private(set) var entries: [String] = []

  mutating func record(_ content: String) {
    let entry = Self.entry(from: content)
    guard !entry.isEmpty, entries.last != entry else { return }
    entries.append(entry)
    if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
  }

  /// A result without the delivery directions wrapped around it.
  static func entry(from content: String) -> String {
    var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
    for lead in [VoiceHandoff.earlierRequestLead, LiveCallCoordinator.earlierConnectionLead, LiveCallCoordinator.verifyLead] {
      let lead = lead.trimmingCharacters(in: .whitespaces)
      if text.hasPrefix(lead) { text = String(text.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces) }
    }
    if text.hasPrefix(VoiceHandoff.earlierTopicLead), let end = text.range(of: "”. ") {
      text = String(text[end.upperBound...])
    }
    if text.hasPrefix(LiveCallCoordinator.claimLeadPrefix), let end = text.range(of: "”: ") {
      text = String(text[end.upperBound...])
    }
    if let reply = text.range(of: "Its reply: ") {
      let title = text.range(of: "“").flatMap { open in
        text.range(of: "”", range: open.upperBound..<text.endIndex).map { String(text[open.upperBound..<$0.lowerBound]) }
      }
      let body = String(text[reply.upperBound...])
      text = title.map { "“\($0)” replied: \(body)" } ?? body
    } else if let directions = text.range(of: " Tell the user") {
      text = String(text[..<directions.lowerBound])
    }
    let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return collapsed.count > entryLimit ? String(collapsed.prefix(entryLimit - 1)) + "…" : collapsed
  }
}
