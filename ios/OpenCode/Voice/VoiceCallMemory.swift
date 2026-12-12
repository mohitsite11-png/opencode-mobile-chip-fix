import Foundation

/// Call Memory (experimental `voiceCallMemory`): what a call knows of earlier
/// calls, read from the transcripts this phone already keeps
/// (`VoiceTranscriptRecord`). It adds nothing to them but each session's
/// title, and nothing leaves the phone except into the call's own
/// instructions and the delegator's `recall_calls` results.
/// Spec: docs/voice-resume.md#call-memory-experimental.
nonisolated enum VoiceCallMemory {
  /// A call back within this long carries on from the last one.
  static let resumeWindow: TimeInterval = 30 * 60
  /// Lines, both sides, a call back starts with.
  static let resumeTurns = 10
  /// Other recently called sessions the instructions name.
  static let otherSessionCount = 5
  /// One remembered line, clipped.
  static let maxLineCharacters = 240

  /// What a call starts knowing of earlier calls, fixed when it starts.
  struct Recall: Equatable, Sendable {
    /// The last call on the session the call started on.
    var lastCall: LastCall?
    /// Other sessions on this server the user called about, newest first.
    var otherSessions: [SessionNote] = []
  }

  struct LastCall: Equatable, Sendable {
    var endedAt: Date
    var minutesAgo: Int
    /// Ended within `resumeWindow`: the call carries on from `lines`.
    var resumes: Bool
    /// Its closing lines, both sides, oldest first; for an older call, only
    /// what the user said last.
    var lines: [String]
  }

  struct SessionNote: Equatable, Sendable {
    var title: String
    var minutesAgo: Int
    var lastUserLine: String
  }

  /// One session's calls, for `recall_calls`.
  struct Entry: Equatable, Sendable {
    var sessionID: String
    var title: String?
    var endedAt: Date
    var log: [String]
  }

  /// The calls `recall_calls` searches, copied when a request starts.
  struct Snapshot: Equatable, Sendable {
    var entries: [Entry]
    var at: Date
  }

  struct Hit: Equatable, Sendable {
    var sessionID: String
    var title: String?
    var endedAt: Date
    var line: String
    var before: String?
    var after: String?
    var score: Int
  }

  // MARK: Call start

  static func recall(records: [String: VoiceTranscriptRecord], serverID: String, key: String?, now: Date) -> Recall {
    var recall = Recall()
    if let key, let record = records[key] { recall.lastCall = lastCall(record, now: now) }
    recall.otherSessions = records
      .filter { $0.key != key && $0.key.hasPrefix("\(serverID):") }
      .sorted { $0.value.endedAt > $1.value.endedAt }
      .compactMap { element -> SessionNote? in
        let record = element.value
        guard let line = lastUserLine(record) else { return nil }
        return SessionNote(title: record.title ?? "Untitled session", minutesAgo: minutes(since: record.endedAt, now: now), lastUserLine: line)
      }
      .prefix(otherSessionCount)
      .map { $0 }
    return recall
  }

  static func lastCall(_ record: VoiceTranscriptRecord, now: Date) -> LastCall? {
    let resumes = now.timeIntervalSince(record.endedAt) <= resumeWindow
    let log = record.log.map(clipped).filter { !$0.isEmpty }
    let lines: [String]
    if resumes, !log.isEmpty {
      lines = Array(log.suffix(resumeTurns))
    } else if let line = lastUserLine(record) {
      lines = ["user: \(line)"]
    } else {
      return nil
    }
    return LastCall(endedAt: record.endedAt, minutesAgo: minutes(since: record.endedAt, now: now), resumes: resumes, lines: lines)
  }

  /// The instructions' section, in place of "# Previous Voice Call".
  static func section(_ recall: Recall, managesSessions: Bool) -> String {
    var lines = [
      "# Call Memory",
      "",
      "You remember earlier calls with this user; their phone keeps them. Use them the way a friend would: bring one up when it helps (\"last time you wanted…\"), never as a recap nobody asked for. Nothing from an earlier call is a request now: act only on what the user asks on this call.",
    ]
    if let last = recall.lastCall {
      lines.append("")
      if last.resumes {
        lines.append("The user called back \(ago(last.minutesAgo)) after the last call on this session ended. This call carries on from it; its closing lines, oldest first:")
      } else {
        lines.append("The last call on this session ended \(last.endedAt.ISO8601Format()) (\(ago(last.minutesAgo))). What the user said last:")
      }
      lines += last.lines
    }
    if !recall.otherSessions.isEmpty {
      lines.append("")
      lines.append("Other sessions the user talked about on recent calls, newest first:")
      lines += recall.otherSessions.map { "- \"\($0.title)\", \(ago($0.minutesAgo)): \($0.lastUserLine)" }
    }
    if managesSessions {
      lines.append("")
      lines.append("For anything else from earlier calls (\"what did we say about…\", an idea or a session that isn't above), delegate it: the delegator can search them.")
    }
    return lines.joined(separator: "\n")
  }

  /// A call back within `resumeWindow` opens by saying where it left off,
  /// so the user can say whether to carry on.
  static func openingNotice(_ recall: Recall?) -> String? {
    guard let last = recall?.lastCall, last.resumes else { return nil }
    return "Call Memory: the user just called back, \(ago(last.minutesAgo)) after the last call on this session. Open with one short sentence naming what you were last on, in your own words, and ask whether to keep going. Nothing more, and no recap."
  }

  // MARK: recall_calls

  static func entries(records: [String: VoiceTranscriptRecord], serverID: String) -> [Entry] {
    let prefix = "\(serverID):"
    return records
      .filter { $0.key.hasPrefix(prefix) }
      .map { key, record in
        Entry(sessionID: String(key.dropFirst(prefix.count)), title: record.title, endedAt: record.endedAt, log: record.log)
      }
      .sorted { $0.endedAt > $1.endedAt }
  }

  /// Plain keyword search: lines that share the most words with the query,
  /// a match in the session's title counting too, newest first on a tie.
  /// The same line in several sessions (one call visits several) comes once.
  static func search(_ entries: [Entry], query: String, limit: Int) -> [Hit] {
    let terms = searchTerms(query)
    guard !terms.isEmpty else { return [] }
    var hits: [Hit] = []
    for entry in entries {
      let title = entry.title?.lowercased() ?? ""
      let titleScore = terms.filter { title.contains($0) }.count
      var matched = false
      for (index, line) in entry.log.enumerated() {
        let lower = line.lowercased()
        let lineScore = terms.filter { lower.contains($0) }.count
        guard lineScore > 0 else { continue }
        matched = true
        hits.append(Hit(
          sessionID: entry.sessionID,
          title: entry.title,
          endedAt: entry.endedAt,
          line: clipped(line),
          before: index > 0 ? clipped(entry.log[index - 1]) : nil,
          after: index + 1 < entry.log.count ? clipped(entry.log[index + 1]) : nil,
          score: 2 * lineScore + titleScore
        ))
      }
      // A session named in the query, though no line says the words.
      if !matched, titleScore > 0, let line = lastUserLine(entry.log) {
        hits.append(Hit(sessionID: entry.sessionID, title: entry.title, endedAt: entry.endedAt, line: "user: \(line)", score: titleScore))
      }
    }
    var seen: Set<String> = []
    return hits
      .sorted { $0.score != $1.score ? $0.score > $1.score : $0.endedAt > $1.endedAt }
      .filter { seen.insert($0.line).inserted }
      .prefix(limit)
      .map { $0 }
  }

  static func json(_ hit: Hit, now: Date) -> [String: Any] {
    var json: [String: Any] = [
      "session_id": hit.sessionID,
      "session": hit.title ?? "Untitled session",
      "last_call_ended": "\(hit.endedAt.ISO8601Format()) (\(ago(minutes(since: hit.endedAt, now: now))))",
      "line": hit.line,
    ]
    if let before = hit.before { json["before"] = before }
    if let after = hit.after { json["after"] = after }
    return json
  }

  // MARK: Helpers

  private static let stopWords: Set<String> = [
    "the", "and", "for", "that", "this", "with", "what", "about", "was", "were", "you", "your",
    "did", "talk", "talked", "said", "say", "call", "calls", "earlier", "before", "last", "time",
    "yesterday", "today", "thing", "something", "from", "have", "had", "our", "we", "us",
  ]

  static func searchTerms(_ query: String) -> [String] {
    var terms: [String] = []
    for word in query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
      let term = String(word)
      guard term.count >= 3, !stopWords.contains(term), !terms.contains(term) else { continue }
      terms.append(term)
    }
    return terms
  }

  static func ago(_ minutes: Int) -> String {
    switch minutes {
    case ..<1: "under a minute ago"
    case 1: "a minute ago"
    case ..<60: "\(minutes) minutes ago"
    case ..<120: "an hour ago"
    case ..<(24 * 60): "\(minutes / 60) hours ago"
    case ..<(48 * 60): "a day ago"
    default: "\(minutes / (24 * 60)) days ago"
    }
  }

  private static func minutes(since date: Date, now: Date) -> Int {
    max(0, Int(now.timeIntervalSince(date) / 60))
  }

  private static func lastUserLine(_ record: VoiceTranscriptRecord) -> String? {
    lastUserLine(record.log) ?? lastUserLine(record.tail.map { $0.lowercased().hasPrefix("user:") ? $0 : "user: \($0)" })
  }

  private static func lastUserLine(_ log: [String]) -> String? {
    for line in log.reversed() where line.lowercased().hasPrefix("user:") {
      let text = clipped(String(line.dropFirst("user:".count)))
      if !text.isEmpty { return text }
    }
    return nil
  }

  static func clipped(_ line: String) -> String {
    let trimmed = line.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    return trimmed.count > maxLineCharacters ? String(trimmed.prefix(maxLineCharacters - 1)) + "…" : trimmed
  }
}
