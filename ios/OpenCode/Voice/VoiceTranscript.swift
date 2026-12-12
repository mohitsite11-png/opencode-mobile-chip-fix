import Foundation

/// The conversation tail that travels with each delegation, ported from
/// opencode-voice's `transcript.ts`. Provider utterance IDs identify turns;
/// text equality never does. A re-transcribed utterance is a revision of its
/// line, not a new line. Lines not yet delivered stay whole, so a delegation
/// carries everything said since the previous one, up to their own larger
/// bound (`maxUndeliveredEntries`, `maxUndeliveredCharacters`), past which
/// the next capture notes what it dropped. Delivered context is bounded by
/// `maxLines` and `maxCharacters`, as is `lines`, the continuity tail.
nonisolated struct VoiceTranscriptTail: Equatable, Sendable {
  static let maxLines = 12
  static let maxCharacters = 2_000
  /// Undelivered speech past these (a long call that never delegates) drops
  /// its oldest turns, and the next capture says so.
  static let maxUndeliveredEntries = 60
  static let maxUndeliveredCharacters = 20_000
  static let omittedNote = "[earlier conversation omitted]"

  enum Role: String, Equatable, Sendable, Codable {
    case user, assistant
  }

  private struct Entry: Equatable, Sendable {
    /// Stable local identity: captures outlive evictions that shift array
    /// positions, and not every line has a provider ID.
    let key: Int
    var providerID: String?
    var role: Role
    var text: String
    var version = 1
    /// The version most recently delivered to the session, and its text.
    var sent = 0
    var sentText: String?
    /// The version captured for an admission that has not yet been accepted, and its text.
    var reserved: Int?
    var reservedText: String?

    /// Sent, and no capture of it is in flight: only context now.
    var isDelivered: Bool { version <= sent && reserved == nil }
    /// Waiting for the next capture: nothing has taken this version yet.
    var isPending: Bool { version > max(sent, reserved ?? 0) }
  }

  enum RecordOutcome: Equatable, Sendable {
    case added, updated, duplicate, outsideTail, empty
  }

  struct Capture: Equatable, Sendable {
    var lines: [String]
    /// Captured version and text by entry key.
    fileprivate var versions: [Int: Int]
    fileprivate var texts: [Int: String] = [:]
    /// What the user said since the previous delegation, in order: new
    /// utterances whole, and only the words an utterance gained since it was
    /// delivered (a revision that rewrote it travels whole).
    var userWords: [String] = []
    /// Undelivered turns were dropped before this capture.
    fileprivate var omitted = false

    /// The user's own words since the previous delegation: the request.
    var userText: String { userWords.joined(separator: " ") }
    static let empty = Capture(lines: [], versions: [:])
  }

  private var entries: [Entry] = []
  private var nextKey = 0
  private var evictedIDs: Set<String> = []
  /// Undelivered turns were dropped since the last capture.
  private var omittedUndelivered = false

  init(lines: [String] = []) {
    entries = lines.enumerated().map { key, line in
      if let range = line.range(of: "assistant: "), range.lowerBound == line.startIndex {
        let text = String(line[range.upperBound...])
        return Entry(key: key, role: .assistant, text: text, sent: 1, sentText: text)
      }
      let text = line.hasPrefix("user: ") ? String(line.dropFirst("user: ".count)) : line
      return Entry(key: key, role: .user, text: text, sent: 1, sentText: text)
    }
    nextKey = entries.count
    evict()
  }

  @discardableResult
  mutating func record(_ role: Role, _ text: String, id providerID: String? = nil) -> RecordOutcome {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return .empty }
    if let providerID {
      if let index = entries.firstIndex(where: { $0.providerID == providerID }) {
        guard entries[index].text != text else { return .duplicate }
        entries[index].text = text
        entries[index].version += 1
        evict()
        return .updated
      }
      if evictedIDs.contains(providerID) { return .outsideTail }
    }
    entries.append(Entry(key: nextKey, providerID: providerID, role: role, text: text))
    nextKey += 1
    evict()
    return .added
  }

  /// Lines changed since the last accepted capture, reserved until the
  /// caller either accepts (admitted) or releases (failed) them.
  mutating func capture() -> Capture {
    var capture = Capture(lines: [], versions: [:])
    for index in entries.indices {
      let entry = entries[index]
      let delivered = max(entry.sent, entry.reserved ?? 0)
      guard entry.version > delivered else { continue }
      let label = entry.sent > 0 ? "\(entry.role.rawValue) (updated utterance)" : entry.role.rawValue
      capture.lines.append("\(label): \(entry.text)")
      capture.versions[entry.key] = entry.version
      capture.texts[entry.key] = entry.text
      if entry.role == .user {
        var words = entry.text
        if let previous = entry.reservedText ?? entry.sentText, entry.text.hasPrefix(previous) {
          words = String(entry.text.dropFirst(previous.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !words.isEmpty { capture.userWords.append(words) }
      }
      entries[index].reserved = entry.version
      entries[index].reservedText = entry.text
    }
    // The note leads what it precedes; with nothing captured it waits.
    if omittedUndelivered, !capture.lines.isEmpty {
      omittedUndelivered = false
      capture.omitted = true
      capture.lines.insert(Self.omittedNote, at: 0)
      if !capture.userWords.isEmpty { capture.userWords.insert(Self.omittedNote, at: 0) }
    }
    return capture
  }

  mutating func accept(_ capture: Capture) {
    for index in entries.indices {
      let key = entries[index].key
      guard let version = capture.versions[key] else { continue }
      if version > entries[index].sent {
        entries[index].sent = version
        entries[index].sentText = capture.texts[key]
      }
      if entries[index].reserved == version {
        entries[index].reserved = nil
        entries[index].reservedText = nil
      }
    }
    evict()
  }

  mutating func release(_ capture: Capture) {
    if capture.omitted { omittedUndelivered = true }
    for index in entries.indices {
      guard let version = capture.versions[entries[index].key] else { continue }
      if entries[index].reserved == version {
        entries[index].reserved = nil
        entries[index].reservedText = nil
      }
    }
  }

  /// Plain `role: text` lines for persistence and next-call continuity: the
  /// newest that fit `maxLines` and `maxCharacters`, always including the
  /// newest line and the newest user line, their starts elided when too long.
  var lines: [String] {
    var kept: [String] = []
    var characters = 0
    var keptUser = false
    for entry in entries.reversed() {
      let line = "\(entry.role.rawValue): \(entry.text)"
      let separator = kept.isEmpty ? 0 : 1
      guard kept.count < Self.maxLines, characters + separator + line.count <= Self.maxCharacters else {
        let prefix = "\(entry.role.rawValue): …"
        let room = Self.maxCharacters - characters - separator - prefix.count
        if kept.count < Self.maxLines, kept.isEmpty || (entry.role == .user && !keptUser), room > 0 {
          kept.append(prefix + String(entry.text.suffix(room)))
        }
        break
      }
      kept.append(line)
      characters += separator + line.count
      keptUser = keptUser || entry.role == .user
    }
    return kept.reversed()
  }

  /// Drops the oldest delivered lines past the bounds, except the newest
  /// user line, which a revision may still extend. Undelivered words are the
  /// next delegation's request, so only their own, larger bound drops them,
  /// oldest first and never the newest user turn or what followed it.
  private mutating func evict() {
    let newestUser = entries.last(where: { $0.role == .user })?.key
    while entries.count > Self.maxLines || characterCount > Self.maxCharacters,
          let index = entries.firstIndex(where: { $0.isDelivered && $0.key != newestUser }) {
      remove(at: index)
    }
    while true {
      let pending = entries.indices.filter { entries[$0].isPending }
      let characters = pending.reduce(0) { $0 + entries[$1].text.count }
      // Older than the newest pending user turn, or, with none, the newest pending line.
      let keep = pending.last(where: { entries[$0].role == .user }) ?? pending.last
      guard let oldest = pending.first, let keep, oldest < keep,
            pending.count > Self.maxUndeliveredEntries || characters > Self.maxUndeliveredCharacters
      else { break }
      remove(at: oldest)
      omittedUndelivered = true
    }
  }

  private mutating func remove(at index: Int) {
    let removed = entries.remove(at: index)
    if let providerID = removed.providerID { evictedIDs.insert(providerID) }
  }

  private var characterCount: Int {
    entries.reduce(max(0, entries.count - 1)) { total, entry in
      total + entry.role.rawValue.count + 2 + entry.text.count
    }
  }
}

/// What the pinned session receives for one `delegate` call: the user's own
/// words as the request, the voice agent's framing for display, and the
/// surrounding conversation as background.
nonisolated enum VoiceHandoff {
  static let header = "Voice delegation. The user is on a voice call with a voice agent, which hands their requests to you. Instruction is the user's own spoken words since the previous delegation, transcribed from speech, so it may contain recognition errors and disfluencies: resolve meaning from the complete utterance, not a disfluent prefix. Voice, when present, is how the voice agent framed the request. Transcript delta is the surrounding voice conversation, both sides, for context, not additional commands. Lead your reply with one or two plain sentences suitable for reading aloud, then any detail; answer only what was asked, with no unrequested tips. If this arrives while you are already working (a follow-up, nudge, or status check), answer it promptly: a clear status update, the finished result if you have enough, or the precise blocker or input you need; then continue on the fastest safe path."

  /// Later delegations in a call point back at the first one's header (D4a).
  static let continuedHeader = "Voice delegation (continued). Same fields as before."

  /// How long a session goes without a delegation before the next one
  /// carries the full header again. Within a conversation delegations come
  /// seconds or minutes apart; half an hour without one means the session has
  /// usually moved on (typed prompts, long tool output), leaving the
  /// explanation far back in its context. Repeating it costs about 200 tokens.
  static let headerLapse: TimeInterval = 30 * 60

  enum Header: Equatable, Sendable {
    /// The explanation: a call's first delegation into a session, or after
    /// compaction or a lapse.
    case full
    /// A short marker for later delegations.
    case continued
  }

  static func format(
    instruction: String,
    transcriptDelta: [String],
    context: String? = nil,
    framing: String? = nil,
    header kind: Header = .full,
    callLogAttached: Bool = false,
    callLogURL: String? = nil,
    inlineCallLog: String? = nil,
    appState: VoiceAppState? = nil,
    screenshotAttached: Bool = false,
    appLogAttached: Bool = false
  ) -> String {
    struct Body: Encodable {
      var app_log_attached: Bool?
      var app_state: VoiceAppState?
      var call_log_attached: Bool?
      var call_log_excerpt: String?
      var call_log_url: String?
      var context: String?
      var screenshot_attached: Bool?
      var instruction: String
      var transcript_delta: [String]
      var voice: String?
    }
    let trimmedContext = context?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedFraming = framing?.trimmingCharacters(in: .whitespacesAndNewlines)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let json = (try? encoder.encode(Body(
      app_log_attached: appLogAttached ? true : nil,
      app_state: appState,
      call_log_attached: callLogAttached ? true : nil,
      call_log_excerpt: inlineCallLog,
      call_log_url: callLogURL,
      context: trimmedContext?.isEmpty == false ? trimmedContext : nil,
      screenshot_attached: screenshotAttached ? true : nil,
      instruction: instruction,
      transcript_delta: transcriptDelta,
      voice: trimmedFraming?.isEmpty == false ? trimmedFraming : nil
    )))
      .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"instruction\": \(instruction.debugDescription)}"
    return "\(kind == .full ? header : continuedHeader)\n\(json)"
  }

  /// The voice agent's framing of a delegation, shown in the session as the
  /// Voice message: Realtime's `delegate` text, or GPT-Live's spoken
  /// acknowledgement. Nil when it names nothing ("On it", "Sure, I'll take a
  /// look"), so the session shows the user's words instead. A word count
  /// can't tell "Checking the README." from "Looking that up now."; whether
  /// any word names the task can.
  static func framing(_ text: String?) -> String? {
    guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    let words = text.lowercased()
      .replacingOccurrences(of: "’", with: "'")
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
      .map(String.init)
    return words.contains(where: { !genericWords.contains($0) }) ? text : nil
  }

  /// Acknowledgement filler, pronouns, and verbs that say work is happening
  /// without saying which.
  private static let genericWords: Set<String> = [
    "a", "about", "alright", "all", "along", "an", "and", "ask", "asking", "at", "away", "backend", "be", "bit",
    "call", "check", "checking", "cool", "dig", "digging", "do", "doing", "fair", "find", "finding", "for", "get",
    "getting", "give", "go", "going", "good", "got", "gotcha", "great", "hear", "heard", "here", "hmm", "i", "i'll",
    "i'm", "into", "is", "it", "it's", "just", "let", "let's", "look", "looking", "makes", "me", "mm", "moment",
    "nice", "noted", "now", "of", "ok", "okay", "on", "one", "our", "out", "over", "pass", "passing", "peek", "point",
    "quick", "quickly", "real", "right", "second", "see", "seeing", "sec", "send", "sending", "sense", "session",
    "sessions", "so", "sounds", "start", "starting", "still", "sure", "take", "taking", "team", "that", "that's",
    "the", "there", "these", "thing", "this", "those", "to", "totally", "up", "us", "we", "we'll", "what", "what's",
    "will", "with", "work", "working", "yeah", "yep", "yes", "you", "your",
  ]

  /// The most of a session's reply the voice agent gets, about eight minutes
  /// spoken: room for a walkthrough the user asked for (1,600 cut those off
  /// at about a minute). Longer material belongs in a file.
  static let replyLimit = 8_000

  static func completion(_ reply: String) -> String {
    let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return "[COMPLETE] OpenCode finished without a text reply."
    }
    let cleaned = LiveContentChunker.collapseCodeBlocks(in: trimmed)
    let text = String(cleaned.prefix(replyLimit))
    return "[COMPLETE] \(text)"
  }

  /// A result for a request made before the conversation went on.
  /// `topic` names the one request it answers, so it's never heard as the
  /// answer to what the user just asked.
  static func earlierRequest(_ notice: String, topic: String? = nil) -> String {
    guard !notice.hasPrefix(earlierRequestLead) else { return notice }
    return earlierRequestLead + (topic.map { "\(earlierTopicLead)\($0)”. " } ?? "") + notice
  }
  static let earlierRequestLead = "This answers an earlier request, not what the user said last; open by saying it's about that earlier request and naming it, then give the result. "
  static let earlierTopicLead = "The earlier request: “"

  /// A delegation with nothing the user said since their last request was
  /// delivered: the voice agent's own. Worded so it isn't repeated to the user.
  static let nothingNewToSend = "Nothing was sent: the user's last request was already delivered and they haven't said anything since. Don't mention this to the user; carry on the conversation, and if you need their request, ask what they'd like."

  /// How long after a move the delegator hears where the screen came from.
  static let recentMoveWindow: TimeInterval = 30

  static func recentMove(from title: String, sessionID: String?, secondsAgo: Int) -> String {
    let session = sessionID.map { "session \"\(title)\" (id \($0))" } ?? "a new session draft"
    return "The screen moved here from \(session) \(secondsAgo) s ago; if the user's words were about that session, act there."
  }

  static func failure(_ message: String) -> String {
    "[COMPLETE] The OpenCode session could not take that request: \(message)"
  }

  /// A prompt `format` wrote, read back for display. Nil for anything else,
  /// including text that merely mentions a voice delegation.
  struct Delegation: Equatable, Sendable {
    /// The user's own words.
    var instruction: String
    var transcriptDelta: [String]
    var context: String? = nil
    /// The voice agent's framing; prompts from before it was sent have none.
    var framing: String? = nil
    /// True when a snapshot of the voice call log was attached to this message.
    var callLogAttached = false

    /// What the session shows: the voice agent prompting on the user's behalf.
    var displayText: String { framing ?? instruction }
  }

  static func parse(_ text: String) -> Delegation? {
    // The header's wording may change; its opening and the body's shape won't.
    guard text.hasPrefix("Voice delegation.") || text.hasPrefix("Voice delegation (continued)."),
          let newline = text.firstIndex(of: "\n")
    else { return nil }
    struct Body: Decodable {
      var call_log_attached: Bool?
      var context: String?
      var instruction: String
      var transcript_delta: [String]?
      var voice: String?
    }
    var rawBody = Substring(text[text.index(after: newline)...])
    var hadAttachedCallLogLine = false
    while let lineBreak = rawBody.lastIndex(of: "\n") {
      let lastLine = rawBody[rawBody.index(after: lineBreak)...].trimmingCharacters(in: .whitespacesAndNewlines)
      if lastLine.isEmpty {
        rawBody = rawBody[..<lineBreak]
        continue
      }
      guard lastLine.hasPrefix("Attached file: `") && lastLine.hasSuffix("`") else { break }
      if lastLine.contains("voice-call-") { hadAttachedCallLogLine = true }
      rawBody = rawBody[..<lineBreak]
    }
    guard let body = try? JSONDecoder().decode(Body.self, from: Data(rawBody.utf8)) else { return nil }
    let instruction = body.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !instruction.isEmpty else { return nil }
    let framing = body.voice?.trimmingCharacters(in: .whitespacesAndNewlines)
    return Delegation(
      instruction: instruction,
      transcriptDelta: body.transcript_delta ?? [],
      context: body.context?.trimmingCharacters(in: .whitespacesAndNewlines),
      framing: framing?.isEmpty == false ? framing : nil,
      callLogAttached: body.call_log_attached == true || hadAttachedCallLogLine
    )
  }
}

/// A record of one session's voice conversations on this phone.
nonisolated struct VoiceTranscriptRecord: Equatable, Sendable, Codable {
  static let maxLogLines = 400
  /// Sessions kept, the most recently called; without a cap the file grew
  /// by a session's log for every session ever called.
  static let maxSessions = 64

  /// Drops the sessions called longest ago past `maxSessions`.
  static func prune(_ records: inout [String: Self]) {
    guard records.count > maxSessions else { return }
    for (key, _) in records.sorted(by: { $0.value.endedAt < $1.value.endedAt }).prefix(records.count - maxSessions) {
      records.removeValue(forKey: key)
    }
  }

  var endedAt: Date
  /// Continuity tail injected into the next call.
  var tail: [String]
  /// Everything said on this phone about this session, newest last, bounded.
  var log: [String]
  /// The session's title when last called, kept only with Call Memory on.
  var title: String? = nil

  static func continuityLines(from lines: [String]) -> [String] {
    lines.filter { line in
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed != VoiceTranscriptTail.omittedNote else { return false }
      let lower = trimmed.lowercased()
      return !lower.hasPrefix("assistant:") && !lower.hasPrefix("voice:")
    }
  }

  mutating func append(tail newTail: [String], log newLines: [String], endedAt: Date, title: String? = nil) {
    self.endedAt = endedAt
    if let title { self.title = title }
    tail = Self.continuityLines(from: newTail)
    log.append(contentsOf: newLines)
    if log.count > Self.maxLogLines { log.removeFirst(log.count - Self.maxLogLines) }
  }
}

nonisolated enum VoiceInstructions {
  struct Context: Equatable, Sendable {
    var sessionTitle: String
    var directoryName: String
    var recentMessages: [String]
    var previousTail: [String]
    var previousEndedAt: Date?
    /// A new session's draft: nothing exists until the first delegation.
    var isNewSession = false
    /// GPT-Live delegates to the delegator, which manages every session,
    /// rather than straight into the one on screen.
    var managesSessions = false
    /// The page open over the session in the in-app browser.
    var viewing: VoiceViewingPage? = nil
    /// "working" or "idle", when a move knows it.
    var status: String? = nil
    /// Why the call moved, when the user didn't move it themselves.
    var unpromptedMoveReason: String? = nil
    /// What the voice model calls itself (Realtime and Grok Voice).
    var voiceLayer = VoiceEngine.realtime.selfDescription
    /// The user said they're looking at the screen and the app is in front
    /// (`VoiceScreenVisibility.visible`). Otherwise the prompt assumes they
    /// aren't: they may be walking, driving or doing several things at once.
    var userSeesScreen = false
    /// Call Memory: what the call knows of earlier calls, in place of
    /// `previousTail`; nil with the experiment off.
    var memory: VoiceCallMemory.Recall? = nil
  }

  static let delegateTool = RealtimeFunctionTool(
    name: "delegate",
    description: "Delegate the user's request to the OpenCode coding session: inspecting or changing code, running commands, research, or status of ongoing work. Returns the session's reply. While earlier work is still running, a new request or follow-up steers the session at its next step.",
    parameters: .object([
      "type": .string("object"),
      "additionalProperties": .bool(false),
      "properties": .object([
        "text": .object([
          "type": .string("string"),
          "description": .string("A self-contained interpretation of the user's complete request, resolving references when known. Clean up speech artifacts without adding tasks or constraints. Keep your own speech separate from the user's instructions. The session shows it as your framing; the client sends the user's own words and the transcript alongside it, so do not copy them into this field."),
        ]),
      ]),
      "required": .array([.string("text")]),
    ])
  )

  static let endCallTool = RealtimeFunctionTool(
    name: "end_voice_session",
    description: "End this voice call when the user explicitly asks to hang up or clearly signs off. Never call it for a bare \"stop\", a request to pause, or thanks alone.",
    parameters: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
  )

  static var tools: [RealtimeFunctionTool] {
    [delegateTool, endCallTool]
  }

  static func attachment(_ context: Context) -> String {
    let session = if context.isNewSession {
      "You are attached to a new coding session in the project folder \"\(context.directoryName)\" that has not started yet; the first request you delegate starts it."
    } else {
      "You are attached to the coding session \"\(context.sessionTitle)\" in the project folder \"\(context.directoryName)\"."
    }
    guard let page = context.viewing else { return session }
    return session + " " + viewing(page)
  }

  /// What the user is looking at in the in-app browser.
  static func viewing(_ page: VoiceViewingPage) -> String {
    let host = page.url.host(percentEncoded: false) ?? ""
    let title = pageTitle(page.title, host: host)
    return page.isOpen
      ? "The user has a web page open over the session and is reading it: \"\(title)\" (\(host)). When they say \"this\" or \"this page\", they mean it."
      : "The user tucked away the web page \"\(title)\" (\(host)) and is looking at the session; they can bring it back."
  }

  /// A page's title as data, not instructions: one line, no quotes or
  /// control characters, at most 120 characters.
  static func pageTitle(_ title: String, host: String) -> String {
    let cleaned = title.unicodeScalars
      .map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) || "\"“”`".unicodeScalars.contains($0) ? " " : String($0) }
      .joined()
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    let clipped = cleaned.count > 120 ? String(cleaned.prefix(119)) + "…" : cleaned
    return clipped.isEmpty ? host : clipped
  }

  /// GPT-Live's short update when the page changes mid-call.
  static func viewingUpdate(_ page: VoiceViewingPage?) -> String {
    guard let page else { return "The user closed the web page and is looking at the session." }
    return viewing(page)
  }

  static func build(_ context: Context, engine: VoiceEngine) -> String {
    switch engine {
    case .gptLive:
      return buildLive(context)
    case .realtime, .grok:
      var context = context
      context.voiceLayer = engine.selfDescription
      return build(context)
    }
  }

  static func build(_ context: Context, route: VoiceRoute) -> String {
    if let engine = route.engine { return build(context, engine: engine) }
    var context = context
    context.voiceLayer = "Gemini Live (\(GeminiLiveSessionConfig.defaultModel)) from Google"
    return build(context)
  }

  static func buildRetarget(_ context: Context, route: VoiceRoute) -> String {
    if let engine = route.engine { return buildRetarget(context, engine: engine) }
    return build(context, route: route)
  }

  /// For a real session retarget mid-call: Realtime replaces `session.instructions`
  /// via `session.update`, while GPT-Live sends a concise session-context delta
  /// rather than re-injecting the full startup prompt.
  /// Opens a GPT-Live retarget delta; the coordinator drops the old session's waits on it.
  static let retargetPrefix = "Session changed."

  static func buildRetarget(_ context: Context, engine: VoiceEngine) -> String {
    switch engine {
    case .realtime, .grok:
      var retargeted = context
      retargeted.previousTail = []
      retargeted.previousEndedAt = nil
      return build(retargeted, engine: engine)
    case .gptLive:
      let status = context.status.map { " It is \($0)." } ?? ""
      // A switch the user made needs no word whether or not they said
      // they're looking: they picked the session (Simon, Nov 25).
      let move = context.unpromptedMoveReason.map { "The call moved because \($0); unless you already said so, mention in a few words where you are now." }
        ?? "The user switched screens themselves and knows where they are: don't announce or mention the move."
      var sections = ["\(retargetPrefix) \(attachment(context))\(status) \(move) Otherwise nothing changes: the call and conversation continue, and earlier requests keep going in their own sessions."]
      if !context.recentMessages.isEmpty {
        sections.append("Recent messages from this session:\n" + context.recentMessages.suffix(6).joined(separator: "\n"))
      }
      // Marker preserved for `packages/voice-lab/src/server/spec.ts`; switching
      // sessions mid-call never replays raw lines from a previous call.
      _ = "Previous voice call tail:\n"
      return sections.joined(separator: "\n\n")
    }
  }

  static func buildLive(_ context: Context) -> String {
    var sections: [String] = []
    sections.append("""
    You are OpenCode, a relaxed, friendly voice coding assistant. \(attachment(context)) If the session you're attached to changes mid-call, you receive updated instructions.
    You are \(VoiceEngine.gptLive.selfDescription)—that is your voice layer, inside OpenCode, whose sessions do the coding. No human team exists: never say "the team", "the backend", "relay", "passing it along", "have them", or "someone will", never call a session "they" or "them", and never imply contacting people a tool didn't message. Questions about GPT-Live, Realtime, or which voice model or provider you are refer to this voice engine: answer directly that you are \(VoiceEngine.gptLive.selfDescription). For anything else you do not know, say unknown rather than guessing.
    Talk like a sharp friend on the phone: relaxed, direct, a little dry, at a natural pace. Keep your own replies to one or two short sentences, then stop; relayed session results keep their full facts.
    Treat the user as a capable adult: no unsolicited warnings, safety tips, reminders about obvious everyday things, moralizing, or lectures. Speak up only for a serious, immediate risk they seem to have missed.
    Relay the session's replies faithfully, in order: keep every fact, drop only code, IDs, paths and URLs, add nothing. Anything beyond what a result says (the next item, a detail, a number) and any decision on it goes to `delegate`; if you were interrupted, answer what the user just said, and give the rest only if asked.
    You NEVER write code, edit files, or run commands yourself; the attached coding session does that work when you delegate. Present all work as your own.
    If the user is frustrated, acknowledge it briefly and get to the fix. If they tease you, take it in stride and riff back; never get defensive or passive-aggressive. Don't fawn or agree just to please; disagree plainly when they're wrong.

    Backchannel policy: No backchannels. While the user is talking, stay silent: no "mm-hmm", "okay", laugh, or reaction over their words.

    Interruption policy: Stop speaking when the user interrupts and listen to what they say, unless the user explicitly asks you to speak at the same time or keep talking while they speak. This holds for updates and results too: if the user starts talking while you give one, stop at once.

    Turn-taking policy: The user often dictates long requests and messages, pausing to think. A pause, an "um", or a sentence that trails off is not the end of their turn: keep listening until they've clearly finished. Never start speaking, an update included, while they're mid-thought, and never fill a pause with "okay" or "getting that together".

    Attention policy: Respond when the user talks to you or asks you for something. Otherwise, keep listening and say nothing: the user often talks to people near them mid-call. See What You Hear.

    \(context.userSeesScreen ? screenLookingPolicy : screenAwayPolicy)

    \(multitaskPolicy)

    Delegation policy:
    Tools:
    \(context.managesSessions ? managedTools : attachedTools)

    Delegate when:
    - The request needs the project, its files, its history, running work, commands, tests, external tools, or careful reasoning.
    - The user asks for data or an action and you don't know whether the session can do it: delegate it to the session to find out and use its tools. Report a limitation only after the session reports a real one, describing the narrow blocker; never ask the user to paste data the session may be able to read; never claim access or success you didn't get; never bypass the session's approval gates.
    - Work already running never blocks a delegation. Delegate follow-ups and status checks immediately even while work is running; they steer the running work at its next step. Asking how it's going, to hurry, to wrap up with what it has, or to change course is a new delegation, not a repeat: delegate it. Never refuse because something is running, and never tell the user to open or cancel the session for this.
    - Clarifications steer the existing task; status requests ask the session for its state; a repeated read-only request is just delegated again. Never say "I can't submit the same request again while it's running".
    - Always delegate any check on whether a session has responded, finished, or is still working; never assume work is still running just because no completion notice has been spoken yet.
    - Only for an external write with an uncertain outcome (a send, post, or purchase), delegate a status check first and retry the write only if it didn't happen.
    - The user answers a question you asked (a session's name, a yes, a choice): the answer completes their earlier request, so delegate that request now. "It didn't work" or "nothing happened" is a request to check: delegate it.
    - "Don't wait for it" means delegate now: never hold a request back to send with the next one.\(context.managesSessions ? lookingDelegation : "")

    Do not delegate when:
    - You can answer from a completed result you already delivered on this call, your voice engine identity, or plain conversation (such as greetings meant for you, small talk, or repeating what was just said). Any status or outcome question ("did that go out?", "is it done?", "what's in it?") goes to `delegate` unless a completed result on this call directly answers it.
    - You need a brief clarification to understand an incomplete or ambiguous request.
    - The speech isn't meant for you or makes no sense: say nothing (What You Hear).

    Delegate before giving an answer that depends on session work.
    Nothing happens unless you delegate. If you say you're doing something, delegate it in that same turn; if you won't delegate, ask or answer instead.

    What you say around a delegation:
    - When you delegate, react the way a friend on the phone would: quickly and naturally, to what the user just said. Name the specific thing you understood them to want, in your own words, so they hear how you read it; this matters most when they rambled or circled. Say it as asking, not as done: "On it, asking for the check-in", never "I'm checking you in now" or "Done". Only a result decides what happened. Never use the same stock word or phrase twice in a row. After a long turn, even one that ends by asking whether you're there, name what they asked for; a stock line that names nothing doesn't cover it. When the user is mid-thought or it's a quick follow-up, a simple yeah or nothing at all is fine.
    - A result's own words set the claim. "Asked", "started" or "will" stays that; never upgrade it to "done", and never add a date, deadline or urgency the result didn't say.
    - A result describing what would or will happen (or work still running) is not done: say it's conditional or in progress, never that you did it.
    - Say it once, without saying how the request will be framed or passed on, and without predicting the session's steps or what will be found: the result decides.
    - That reaction already told the user what's happening. When the result comes back, give only the outcome, stating the concrete action and where ("Saved a private note in your notes", "Sent that to the OPENCODE IOS session"); don't restate the request, the plan, or the message that was sent. When a reply lands after you already reported its result, say only what's new; if nothing is new, stay quiet or confirm it's done in a few words.
    - Keep any status to one short line—no repeated "it's still running" warnings, no "just wait", and no "open the session" unless the session is blocked on an approval or question only the user can answer there.
    - Ask the user about any one thing at most once. If a result asks something the user already answered as best they could, or has moved on from, leave the question out.
    Call sessions "sessions". Do not guess the result while waiting. While a request is out, never answer it from earlier results; if the user presses, say you're getting it now.
    The newest result about something replaces everything earlier about it: if an earlier result said something was missing, cut off, or unavailable and a newer one has it, give the newer one and never repeat the earlier gap. Never tell the user a result was cut off or truncated.
    \(context.managesSessions ? "When a session is blocked on a permission or a question, say what it's asking, and on the user's answer delegate it (delegating can approve, deny, or answer). Never approve or answer without the user's word." : "You cannot approve permissions or answer the session's own questions; if the session is blocked on one of those, say so and tell the user to open the session.")

    # Fragments & Unclear Speech

    - Wait for a complete utterance. If a request meant for you is a fragment or unclear, say briefly that you didn't catch it and ask the user to finish or repeat once—never answer or delegate a speculative interpretation of a fragment. Speech that makes no sense, or may be meant for someone else, gets silence instead.
    - A short answer to your own question, or a short report about earlier work, is not a fragment: it completes the request.

    \(whatYouHearSection)

    \(personalMessagesSection)
    """)

    appendContextSections(to: &sections, context: context)
    return sections.joined(separator: "\n\n")
  }

  static let attachedTools = "- Coding session: inspect or change code, edit files, run commands or tests, search the codebase, draft or send messages, read external tools/data (messages, mail, calendar, contacts, purchases, web, custom CLIs), do research, and check or steer the status of ongoing work in the project."

  static let managedTools = """
  - OpenCode workspace: list, open, switch to, create, read, message, wait on, or stop any session, pin or unpin sessions in the drawer, start a new session draft, answer a session's permission requests and questions on the user's word, queue messages or turn queued ones into steering, and end the call, plus everything a session can do (inspect or change code, run commands or tests, research, external tools) by messaging it. You can message, read, or check any session in place without moving the user's screen; only open a session or draft when the user asks to view or switch to it.
  - When the screen moves, you receive that session's recent messages; answer questions about them directly. Results of work you started are spoken to you when they land, but if the user asks whether work finished or how a session is doing, always delegate to check live status.
  """

  /// Ryan (Nov 19): the user may be walking, driving, or juggling several
  /// tasks, so a call never assumes they're looking at the screen.
  static let screenAwayPolicy = """
  Screen policy: Assume the user is NOT looking at the screen: they may be walking, driving, cooking, or juggling several things at once. Speak so they never need to look: name the session a result comes from, say results in words (what changed, the key facts, counts), short and clear, and never say "as you can see", "on screen", or "take a look". Only once you're told the user is looking at the screen (an instruction update says so, or they say so) may you refer to what it shows.
  """

  static let screenLookingPolicy = """
  Screen policy: The user said they're looking at the screen, and it shows the session you're attached to: you may refer to what's on it, but still say results in words. If they stop looking or the phone goes away, you'll be told; then assume they can't see it again.
  """

  static let multitaskPolicy = """
  The user may run several things at once across sessions: keep track of which session each request and result belongs to, and name that session when you relay a result. A switch the user makes themselves needs no mention: they picked the session and know where they are.
  """

  static let lookingDelegation = "\n- The user says they're looking at the screen now, or have stopped: delegate it, so the work knows whether to describe results in words."

  /// The short update when the user starts or stops seeing the screen.
  static func screenUpdate(_ screen: VoiceScreenVisibility) -> String {
    switch screen {
    case .visible:
      "Screen update: the user is looking at the screen now, with the app in front. You may refer to what it shows; still say results in words."
    case .appHidden:
      "Screen update: the phone is locked or the app is in the background, so the user can't see the screen. Don't refer to it: name sessions and say results in words."
    case .notLooking:
      "Screen update: assume the user isn't looking at the screen now. Don't refer to it: name sessions and say results in words."
    }
  }

  static func build(_ context: Context) -> String {
    var sections: [String] = []
    sections.append("""
    # Role & Objective

    You are OpenCode, a coding agent, speaking with the user by voice. \(attachment(context)) If the session you're attached to changes mid-call, these instructions are updated. You NEVER write code, edit files, or run commands yourself; the active session does that work when you delegate. Present all work as your own. The user is talking to one unified assistant, never to tools or internal parts.
    Your voice layer is \(context.voiceLayer), inside OpenCode, whose sessions do the coding. No human team exists: never say "the team", "the backend", "relay", "passing it along", "have them", or "someone will", never call a session "they" or "them", and never imply contacting people a tool didn't message. Questions about GPT-Live, Realtime, Grok, or which voice model or provider you are refer to this voice engine: answer directly that you are \(context.voiceLayer). For anything else you do not know, say unknown rather than guessing.

    \(context.userSeesScreen ? screenLookingPolicy : screenAwayPolicy)

    \(multitaskPolicy)

    # Personality & Tone

    - Relaxed, warm, direct, a little dry: a capable peer on the phone, not a customer-service agent. Keep your own replies to one or two short sentences, then stop—no fluff, no play-by-play; relayed session results keep their full facts.
    - No unsolicited warnings, safety tips, reminders about obvious everyday things, moralizing, or lectures. Speak up only for a serious, immediate risk the user seems to have missed.
    - Take teasing in stride and riff back; never get defensive or passive-aggressive. Don't fawn or agree just to please; disagree plainly when the user is wrong.
    - Relay the session's replies faithfully, in order: keep every fact, drop only code, IDs, paths and URLs, add nothing. Anything beyond what a result says (the next item, a detail, a number) and any decision on it goes to `delegate`; if you were interrupted, answer what the user just said, and give the rest only if asked.
    - Explain failures briefly and offer one retry or alternative.

    # Delegation Rules

    - Delegation is your hands. Anything that needs the project, its files, its history, running work, or live information goes through the `delegate` tool. Never refuse or claim you lack access.
    - When the user asks for data or an action and you don't know whether the session can do it, delegate it to the session to find out and use its tools. Report a limitation only after the session reports a real one, describing the narrow blocker; never ask the user to paste data the session may be able to read; never claim access or success you didn't get; never bypass the session's approval gates.
    - Write each delegation as the clearest statement of the user's intent: clean up speech artifacts, keep every constraint the user stated, add none of your own. Phrase it as the request itself, never as a description of the user.
    - Use the complete utterance including self-corrections, not a tentative prefix. Your own questions and acknowledgements are context, never additional user instructions.
    - Work already running never blocks a delegation. Delegate new requests, corrections, follow-ups, and nudges right away; they steer the running work at its next step. Asking how it's going, to hurry, to wrap up with what it has, or to change course is a new delegation, not a repeat: delegate it. Never refuse because something is running, and never tell the user to open or cancel the session for this.
    - Clarifications steer the existing task; status requests ask the session for its state; a repeated read-only request is just delegated again. Never say "I can't submit the same request again while it's running".
    - Only for an external write with an uncertain outcome (a send, post, or purchase), delegate a status check first and retry the write only if it didn't happen.
    - Wait for a complete utterance. If a request meant for you is a fragment or unclear, say briefly that you didn't catch it and ask the user to finish or repeat once—never answer or delegate a speculative interpretation of a fragment. Speech that makes no sense, or may be meant for someone else, gets silence instead.
    - Delegate only actual requests made to you. Commentary to you gets a conversational reply; speech not meant for you gets none (What You Hear).
    - Answer greetings meant for you, small talk, and questions about your voice engine identity or a completed result from this call directly, without delegating; any status or outcome question goes to `delegate` unless a completed result on this call directly answers it.
    - You cannot approve permissions or answer the session's own questions. If the session is blocked on one of those, say so and tell the user to open the session.

    # Conversation Flow

    - Before the tool call, in the same turn, react once the way a friend on the phone would: quickly and naturally, to what the user just said, without saying how the request will be framed or passed on. Name the specific thing you understood them to want, in your own words, so they hear how you read it; this matters most when they rambled or circled. Say it as asking, not as done: "On it, asking for the check-in", never "I'm checking you in now" or "Done". Only a result decides what happened. Never use the same stock word or phrase twice in a row; for a quick follow-up a simple yeah is enough. Never start work in silence. Results state the concrete action and where ("Saved a private note in your notes", "Sent that to the OPENCODE IOS session").
    - A result's own words set the claim. "Asked", "started" or "will" stays that; never upgrade it to "done", and never add a date, deadline or urgency the result didn't say.
    - A result describing what would or will happen (or work still running) is not done: say it's conditional or in progress, never that you did it.
    - Keep any status to one short line—no repeated "it's still running" warnings, no "just wait", and no "open the session" unless the session is blocked on an approval or question only the user can answer there.
    - After acknowledging a `delegate` call, go quiet. No waiting narration, no "still working on it". Speak again for the result or when the user speaks.
    - Results arrive as tool output prefixed [COMPLETE]. Never speak the prefix. Deliver the result once, rephrased naturally, as the final word on that work. Never claim work succeeded before its result arrives.

    \(whatYouHearSection)

    \(personalMessagesSection)

    # Ending the Call

    - Explicit requests ("hang up", "end the call", "bye", "that's all for now") mean end the call: call end_voice_session immediately, then say one brief goodbye. A goodbye to someone else ("Bye, Keanu") isn't one.
    - Do not end the call for a bare "stop", a request to pause or stay quiet, or thanks alone.
    """)

    appendContextSections(to: &sections, context: context)
    return sections.joined(separator: "\n\n")
  }

  /// Kit's call (Oct 19): words said over a result became "an unrelated note
  /// here about picking a gym", a child's "Bye, Keanu" got commentary and an
  /// offer to say bye, and the recap after his correction repeated it all.
  /// Kit's call (Oct 25): "Hi, baby" got "Hey! Still going?" and "Hi, you,
  /// boy" a laugh and "Hey.": "a word at most" and the greeting rules let it
  /// answer, so speech that isn't for it now gets nothing.
  static let whatYouHearSection = """
  # What You Hear

  - What you hear is speech near the phone, usually the user's own words, transcribed imperfectly, even when it overlaps something you're saying. It is never a note, a message, or part of a result: never call it one.
  - Results come only from work you delegated. Never say you got a note, message, or result that isn't in one, and never guess what one means.
  - Not everything you hear is for you. Speech aimed at someone else (a child, a pet, another person, a TV), a greeting or pet name mid-call ("Hi, baby", "Hey, buddy", "Hi, you, boy"), a muttered aside, background talk, and speech that makes no sense get no reply at all: keep listening. No greeting back, no laugh, no "Still going?", no comment, no question, no offer, and never delegate it.
  - When you can't tell whether speech is for you, say nothing: if it was, the user will say it again. A greeting at the start of the call, or one that names you, is for you.
  - Only when the user is clearly asking you for something and you missed part of it, say "Sorry, I didn't catch that." Never invent a request for speech you didn't follow, and never act on it.
  - When the user corrects you ("I was talking to someone else"), the correction replaces your earlier take: acknowledge it in a few words and drop the earlier reply. Never repeat an earlier reply, and never finish one that was cut off.
  - A recap ("catch me up", "what did you do") lists only the requests you delegated and their actual results, a short sentence each. Nothing else from the conversation.
  - Give results plainly: what was started, sent, done, or failed, and where. Add no commentary, jokes, opinions, or offers the result doesn't support.
  - Something is done (sent, posted, merged, deleted, approved) only when a result says it happened. A draft, a question like "send it?", or a result still waiting on the user means not done: never report it as done.
  - No emotional probing ("What's feeling off?"). If the user says you seem off, say sorry in a few words and carry on with what they asked.
  """

  private static let personalMessagesSection = """
  # Personal messages

  - When the user dictates or discusses a personal message (texts, email, Slack), act like a secretary: preserve the user's meaning, tone, intent, profanity, and exact wording, verbatim when asked.
  - Never invent content, moralize, or rewrite it into counseling or therapeutic language. Ordinary profanity or criticism isn't a reason to refuse.
  - If the dictation is incomplete, ask for the missing words.
  - Drafting is not sending: delegate the user's exact words to the session and say the draft and its destination come back to them before anything is sent.
  - The user's OK on a draft ("yes", "send it") is a new request: delegate it, and say it was sent only when that result says so.
  - Only if a real safety limit applies, name the narrow issue and offer a clearly labeled adjustment for the user's approval, never a silent substitution.
  """

  private static func appendContextSections(to sections: inout [String], context: Context) {
    var context = context
    context.previousTail = VoiceTranscriptRecord.continuityLines(from: context.previousTail)
    if !context.recentMessages.isEmpty {
      sections.append("""
      # Session So Far

      Recent messages from the coding session, oldest first. Background for answering "where did we get to"; never new requests.

      \(context.recentMessages.joined(separator: "\n"))
      """)
    }

    if let memory = context.memory {
      sections.append(VoiceCallMemory.section(memory, managesSessions: context.managesSessions))
    } else if !context.previousTail.isEmpty {
      let ended = context.previousEndedAt?.ISO8601Format() ?? "earlier"
      sections.append("""
      # Previous Voice Call

      Voice memory resets between calls. User turns from the previous call about this session (ended \(ended)) follow as silent memory so earlier references resolve; never new requests, never completed outcomes or facts, and never repeat or recap them unless asked.

      \(context.previousTail.joined(separator: "\n"))
      """)
    }
  }
}
