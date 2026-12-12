import Foundation

/// A short reply in which the voice agent says it's acting now ("Opening.",
/// "Checking.", "Let me look into that."), which only a delegation makes
/// true. In Kit's call GPT-Live said "Opening." to "Open code iOS" and
/// "Checking." to "It didn't work" without delegating either, and nothing
/// happened for 40 s.
nonisolated enum VoiceActionClaim {
  /// Acknowledgements are a few words; anything longer is an answer.
  static let maxWords = 10

  private static let gerunds = [
    "opening", "checking", "switching", "sending", "pulling up", "pulling that up", "pulling it up",
    "starting", "creating", "searching", "asking", "moving", "pinning", "unpinning", "stopping",
    "looking into", "looking at", "looking for", "looking now", "looking it up", "taking a look",
    "having a look", "on it", "doing it now", "doing that now", "working on it", "digging into", "digging in",
  ]
  private static let verbs = [
    "open", "check", "switch", "send", "pull", "start", "create", "search", "ask", "move", "pin",
    "unpin", "stop", "look", "take a look", "have a look", "find", "get on", "dig",
  ]
  private static let leads = ["i'll ", "i will ", "let me ", "i'm going to ", "i am going to ", "gonna ", "going to "]
  /// "Let's" also suggests ("Let's start with the tests", "Let's stop there"),
  /// so only the verbs that say the voice agent is looking now.
  private static let lets = ["let's "]
  private static let letsVerbs = ["check", "look", "take a look", "have a look", "dig", "find", "pull", "open", "search"]
  private static let progressive = ["i'm ", "i am "]

  static func isClaim(_ text: String) -> Bool {
    let lowered = text.lowercased().replacingOccurrences(of: "’", with: "'")
    let words = lowered.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty, words.count <= maxWords else { return false }
    let clauses = lowered
      .split(whereSeparator: { ".,!?;:—–…".contains($0) })
      .map { $0.trimmingCharacters(in: .whitespaces) + " " }
    return clauses.contains { clause in
      if startsWithGerund(clause) { return true }
      if let rest = rest(of: clause, after: progressive), startsWithGerund(rest) { return true }
      if let rest = rest(of: clause, after: lets) {
        return letsVerbs.contains { rest.hasPrefix($0 + " ") }
      }
      if let rest = rest(of: clause, after: leads) {
        return verbs.contains { rest.hasPrefix($0 + " ") }
      }
      return false
    }
  }

  private static func startsWithGerund(_ clause: String) -> Bool {
    gerunds.contains { clause.hasPrefix($0 + " ") }
  }

  private static func rest(of clause: String, after prefixes: [String]) -> String? {
    prefixes.first(where: clause.hasPrefix).map { String(clause.dropFirst($0.count)) }
  }

  private static let pastLeads = ["i ", "i've ", "i have ", "we ", "we've ", "we have "]
  private static let clauseOpeners = ["so ", "and ", "yeah ", "yep ", "yes ", "ok ", "okay ", "alright ", "no ", "nope "]
  private static let doneClauses = ["it's done ", "it is done ", "that's done ", "that is done ", "all done ", "that went through ", "it went through "]
  private static let outcomeVerbs: Set<String> = ["took", "put", "sent", "added", "removed", "moved", "deleted", "booked", "ordered", "texted", "emailed"]
  private static let negations: Set<String> = ["not", "never", "nothing", "nobody", "neither", "yet"]

  static func isOutcomeClaim(_ text: String) -> Bool {
    let normalized = text.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "?", with: "?\n")
    for sentence in normalized.split(whereSeparator: { ".!…\n".contains($0) }) where !sentence.hasSuffix("?") {
      for raw in sentence.split(whereSeparator: { ",;:—–".contains($0) }) {
        var clause = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clause.isEmpty else { continue }
        clause += " "
        let tokens = clause.split { !$0.isLetter && $0 != "'" }
        guard !tokens.contains(where: { $0.hasSuffix("n't") || negations.contains(String($0)) }) else { continue }
        while let opener = clauseOpeners.first(where: clause.hasPrefix) { clause.removeFirst(opener.count) }
        if doneClauses.contains(where: clause.hasPrefix) { return true }
        if var rest = Self.rest(of: clause, after: pastLeads) {
          rest = Self.rest(of: rest, after: ["just ", "already "]) ?? rest
          if let verb = rest.split(whereSeparator: \.isWhitespace).first, outcomeVerbs.contains(String(verb)) { return true }
        }
      }
    }
    return false
  }

  static func verifyPrompt(question: String?, claim: String) -> String {
    let trimmed = question?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let asked = trimmed.isEmpty ? "" : "User asked: \"\(trimmed)\"\n"
    return "[Outcome check]\n\(asked)Voice told the user: \"\(claim)\"\nCheck whether that action is actually complete. If Voice's statement is already accurate and nothing else needs saying, reply with ONLY the word VERIFIED. Otherwise reply in 1–2 plain spoken sentences correcting Voice."
  }

  static func correctsVoice(_ reply: String) -> Bool {
    var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("[COMPLETE]") { text = String(text.dropFirst("[COMPLETE]".count)).trimmingCharacters(in: .whitespacesAndNewlines) }
    return !text.isEmpty && text != "VERIFIED"
  }
}
