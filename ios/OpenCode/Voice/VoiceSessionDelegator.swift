import ComposableArchitecture
import Foundation
import Synchronization

/// Steers GPT-Live client delegations directly into a real OpenCode session on
/// the connected server (`voiceSessionDelegator` experiment), tracking
/// watermarked `[Voice delta]` turns, live tool captions, and `ios_voice_*`
/// phone-side tool effects.
nonisolated enum VoiceSessionDelegator {
  static let voiceSessionTitle = "Voice"

  static let activeCallBlock = """
    [Voice call active]
    The user is on a live voice call on their iPhone, and your reply is read aloud. Keep it short by default, a few spoken sentences. When they ask for detail, an explanation, a walkthrough, or to be taught something, answer at whatever length it needs; it is read in full.
    Either way, write plain spoken prose with no Markdown, lists, code blocks, or raw IDs. Put very long material (full code, logs, long reports) in a file and speak a summary of it.
    When walking through a list one item at a time, end with a single line naming the next item ("Next is X; keep, drop, or note?").
    Assume the user isn't looking at the screen (they may be walking, driving, or juggling several things) unless the [iPhone context] line says "Viewing" or they say this call that they're looking: name sessions and describe results in words (what changed, the key lines, counts), never "as you can see". They may have several things running at once: say which session each result belongs to.
    """

  struct State: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
      var callID: String
      var capture: VoiceTranscriptTail.Capture
      var promisedClaim: String? = nil
      var sessionID: String?
      var provisionalSessionID: String? = nil
      var createsViewedDraft = false
      var reportedCreatedAutomatic = false
      var title: String = VoiceSessionDelegator.voiceSessionTitle
      var promptID: String? = nil
      var admitting = false
      var saidTurn: Int
      var superseded = false
      var didSayInterim = false
      var reconnectedMidTurn = false
    }

    struct RunningTool: Equatable, Identifiable, Sendable {
      var id: String
      var name: String
      var label: String?
      /// The delegator session it runs in.
      var sessionID: String = ""
    }

    var turns: [Turn] = []
    var activeSessionID: String?
    var provisionalSessionIDs: Set<String> = []
    var lastContextBySession: [String: String] = [:]
    var deletedSessionIDs: Set<String> = []
    var creatingViewedDraft = false
    var toolNames: [String: String] = [:]
    var runningTools: [RunningTool] = []
    var appliedToolCallIDs: Set<String> = []

    var hasActiveTurns: Bool { !turns.isEmpty }
    var inFlightCallIDs: [String] { turns.map(\.callID) }

    var progressCaption: String? {
      runningTools.lazy.reversed().compactMap(\.label).first
    }

    /// The newest running tool's caption in one session.
    func progressCaption(in sessionID: String) -> String? {
      runningTools.lazy.reversed().filter { $0.sessionID == sessionID }.compactMap(\.label).first
    }

    func tracksTools(in sessionID: String) -> Bool {
      activeSessionID == sessionID
        || provisionalSessionIDs.contains(sessionID)
        || turns.contains { $0.sessionID == sessionID }
    }

    mutating func clearRunningTools() {
      runningTools = []
      toolNames = [:]
    }

    /// The delegation a session's tools work for: its admitted turn that
    /// will speak (a superseded one never does).
    func progressCallID(in sessionID: String) -> String? {
      turns.last { $0.sessionID == sessionID && $0.promptID != nil && !$0.superseded }?.callID
    }

    /// One session's turns settled or it went away: only its tools stop.
    mutating func clearRunningTools(in sessionID: String) {
      let ids = runningTools.filter { $0.sessionID == sessionID }.map(\.id)
      runningTools.removeAll { $0.sessionID == sessionID }
      for id in ids { toolNames.removeValue(forKey: id) }
    }

    mutating func resetForCallStart() {
      turns = []
      activeSessionID = nil
      provisionalSessionIDs = []
      lastContextBySession = [:]
      deletedSessionIDs = []
      creatingViewedDraft = false
      toolNames = [:]
      runningTools = []
      appliedToolCallIDs = []
    }

    mutating func resetForCallEnd() -> [VoiceTranscriptTail.Capture] {
      let unreleased = turns.filter { $0.promptID == nil }.reversed().map(\.capture)
      turns = []
      activeSessionID = nil
      provisionalSessionIDs = []
      creatingViewedDraft = false
      toolNames = [:]
      runningTools = []
      return unreleased
    }
  }

  /// Phone-side effects triggered immediately from `ios_voice_*` tool inputs.
  enum PhoneToolEffect: Equatable, Sendable {
    case openSession(sessionID: String, toolID: String)
    case pinSession(sessionID: String, pinned: Bool)
    case watchSession(toolID: String, sessionID: String, note: String?)
    case say(text: String)
    case endCall
  }

  /// Matches top-level `ios_voice_*` tools from `state.input` so effects apply
  /// as soon as the tool is called and degrade cleanly without the plugin.
  static func parsePhoneToolEffect(
    toolID: String,
    name: String,
    input: OpenCodeJSONValue
  ) -> PhoneToolEffect? {
    let shortName = name.split(whereSeparator: { $0 == "." || $0 == "/" }).last.map(String.init) ?? name
    guard let object = input.object else { return nil }
    func trimmedString(_ key: String) -> String? {
      let value = object[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return value.isEmpty ? nil : value
    }
    switch shortName {
    case "ios_voice_open_session":
      guard let sessionID = trimmedString("session_id") else { return nil }
      return .openSession(sessionID: sessionID, toolID: toolID)
    case "ios_voice_pin_session":
      guard let sessionID = trimmedString("session_id"),
            case let .bool(pinned)? = object["pinned"]
      else { return nil }
      return .pinSession(sessionID: sessionID, pinned: pinned)
    case "ios_voice_watch_session":
      guard let sessionID = trimmedString("session_id") else { return nil }
      return .watchSession(toolID: toolID, sessionID: sessionID, note: trimmedString("note"))
    case "ios_voice_say":
      guard let text = trimmedString("text") else { return nil }
      return .say(text: text)
    case "ios_voice_end_call":
      return .endCall
    default:
      return nil
    }
  }

  /// One-line `[iPhone context]` header describing what's on the phone screen.
  static func formatContextLine(
    viewing: OpenCodeSession?,
    needsInput: Bool,
    draftDirectory: String,
    screen: VoiceScreenVisibility = .notLooking
  ) -> String {
    let lead = screen == .visible ? "Viewing" : "Call on"
    let line: String
    if let viewing {
      let title = VoiceFeature.State.usableTitle(viewing.title) ?? "New session"
      let suffix = needsInput ? " · needs input" : ""
      line = "[iPhone context] \(lead) session \"\(title)\" (\(viewing.id))\(suffix)"
    } else {
      line = "[iPhone context] \(lead) new session draft in \(VoiceDelegatorWorkspace.folder(draftDirectory))"
    }
    guard let unseen = screen.unseenNote else { return line }
    return line + " · " + unseen
  }

  /// Maps `VoiceTranscriptTail` capture lines into `[Voice delta]` speaker lines.
  static func formatDeltaLines(_ tailLines: [String]) -> [String] {
    tailLines.compactMap { raw in
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { return nil }
      if line == VoiceTranscriptTail.omittedNote {
        return line
      }
      if line.hasPrefix("user (updated utterance): ") {
        return "User (updated utterance): " + line.dropFirst("user (updated utterance): ".count)
      }
      if line.hasPrefix("user: ") {
        return "User: " + line.dropFirst("user: ".count)
      }
      if line.hasPrefix("assistant (updated utterance): ") {
        return "Voice (updated utterance): " + line.dropFirst("assistant (updated utterance): ".count)
      }
      if line.hasPrefix("assistant: ") {
        return "Voice: " + line.dropFirst("assistant: ".count)
      }
      return "User: " + line
    }
  }

  /// Builds the steer prompt sent to the delegator OpenCode session.
  static func formatPrompt(
    deltaLines: [String],
    promisedClaim: String? = nil,
    contextLine: String?,
    includeActiveCallHeader: Bool
  ) -> String {
    var sections: [String] = []
    if includeActiveCallHeader {
      sections.append(activeCallBlock)
    }
    if let contextLine, !contextLine.isEmpty {
      sections.append(contextLine)
    }
    if let claim = promisedClaim?.trimmingCharacters(in: .whitespacesAndNewlines), claim.hasPrefix("[Outcome check]") {
      sections.append(claim)
      return sections.joined(separator: "\n\n")
    }
    var delta = ["[Voice delta]"]
    for line in deltaLines {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { delta.append(trimmed) }
    }
    if let claim = promisedClaim?.trimmingCharacters(in: .whitespacesAndNewlines), !claim.isEmpty {
      delta.append("Voice promised: \"\(claim)\"")
    }
    sections.append(delta.joined(separator: "\n"))
    return sections.joined(separator: "\n\n")
  }

  /// Framing for an unbound `ios_voice_say` interim spoken update.
  static func interimSpeechInstruction(_ raw: String) -> String {
    let cleaned = spokenReply(from: raw)
    return "Say this brief status update aloud to the user now while the session keeps working: \(cleaned)"
  }

  /// Cleans an assistant reply for spoken commentary: collapses fenced code
  /// blocks and strips Markdown syntax.
  static func spokenReply(from raw: String) -> String {
    let withoutCode = LiveContentChunker.collapseCodeBlocks(in: raw)
    return stripMarkdown(withoutCode)
  }

  /// Strips Markdown formatting from spoken prose while preserving plain words,
  /// numbers, and identifiers such as `foo_bar`.
  static func stripMarkdown(_ text: String) -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { rawLine -> String in
      var line = String(rawLine)
      line = stripLinePrefix(line)
      line = unwrapLinksAndImages(line)
      line = unwrapInlineCode(line)
      line = unwrapPairedMarker(line, marker: "**")
      line = unwrapPairedMarker(line, marker: "__")
      line = unwrapPairedMarker(line, marker: "~~")
      line = unwrapSingleMarker(line, marker: "*")
      line = unwrapBoundaryUnderscores(line)
      return line.trimmingCharacters(in: .whitespaces)
    }
    var collapsed: [String] = []
    var previousBlank = false
    for line in lines {
      if line.isEmpty {
        if !previousBlank, !collapsed.isEmpty {
          collapsed.append("")
        }
        previousBlank = true
      } else {
        collapsed.append(line)
        previousBlank = false
      }
    }
    while collapsed.last?.isEmpty == true {
      collapsed.removeLast()
    }
    return collapsed.joined(separator: "\n")
  }

  /// Human-readable progress caption for a running delegator session tool.
  static func toolCaption(name: String, input: OpenCodeJSONValue?) -> String? {
    let short = name.split(whereSeparator: { $0 == "." || $0 == "/" }).last.map(String.init) ?? name
    let args = input?.object
    func fileName(_ key: String) -> String? {
      guard let raw = args?[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return nil
      }
      let last = URL(fileURLWithPath: raw).lastPathComponent
      return last.isEmpty || last == "/" ? nil : last
    }
    switch short {
    case "ios_voice_say":
      return nil
    case "ios_voice_open_session":
      return "Opening session"
    case "ios_voice_pin_session":
      return args?["pinned"] == .bool(false) ? "Unpinning session" : "Pinning session"
    case "ios_voice_watch_session":
      return "Watching session"
    case "ios_voice_end_call":
      return "Ending call"
    case "read":
      return fileName("path").map { "Reading \($0)" } ?? "Reading file"
    case "edit":
      return fileName("path").map { "Editing \($0)" } ?? "Editing file"
    case "write":
      return fileName("path").map { "Writing \($0)" } ?? "Writing file"
    case "grep":
      return "Searching files"
    case "glob":
      return "Finding files"
    case "shell", "bash":
      return "Running shell"
    case "subagent", "task":
      if let raw = args?["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
        let clipped = raw.count > 36 ? String(raw.prefix(36)).trimmingCharacters(in: .whitespaces) + "…" : raw
        return "Starting subagent · \(clipped)"
      }
      return "Starting subagent"
    case "websearch":
      return "Searching the web"
    case "webfetch":
      return "Reading web page"
    case "skill":
      return "Loading skill"
    case "execute":
      let code = args?["code"]?.string ?? ""
      if code.contains("tools.seer") { return "Checking Seer" }
      if code.contains("tools.wisp") { return "Using Wisp" }
      if code.contains("tools.slack") { return "Checking Slack" }
      if code.contains("tools.browser") { return "Using browser" }
      if code.contains("tools.rooms") { return "Checking Rooms" }
      if code.contains("tools.opencode") { return "Managing OpenCode" }
      return "Running script"
    default:
      let words = short.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !words.isEmpty else { return "Working" }
      return "Running \(words)"
    }
  }

  private static func stripLinePrefix(_ line: String) -> String {
    var rest = line[...]
    while rest.first == " " || rest.first == "\t" { rest.removeFirst() }
    if rest.first == ">" {
      rest.removeFirst()
      if rest.first == " " { rest.removeFirst() }
    }
    var hashes = 0
    var probe = rest
    while probe.first == "#", hashes < 6 {
      hashes += 1
      probe.removeFirst()
    }
    if hashes > 0, probe.first == " " {
      rest = probe.dropFirst()
    } else if let first = rest.first, (first == "-" || first == "*" || first == "•"),
              rest.dropFirst().first == " " {
      rest = rest.dropFirst(2)
      if rest.hasPrefix("[ ] ") || rest.hasPrefix("[~] ") || rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
        rest = rest.dropFirst(4)
      }
    }
    return String(rest)
  }

  private static func unwrapLinksAndImages(_ text: String) -> String {
    var out = ""
    var index = text.startIndex
    while index < text.endIndex {
      let isImage = text[index] == "!" && text.index(after: index) < text.endIndex && text[text.index(after: index)] == "["
      if isImage || text[index] == "[" {
        let openBracket = isImage ? text.index(after: index) : index
        let labelStart = text.index(after: openBracket)
        if let closeBracket = text[labelStart...].firstIndex(of: "]") {
          let afterBracket = text.index(after: closeBracket)
          if afterBracket < text.endIndex, text[afterBracket] == "(",
             let closeParen = text[text.index(after: afterBracket)...].firstIndex(of: ")") {
            out += text[labelStart..<closeBracket]
            index = text.index(after: closeParen)
            continue
          }
        }
      }
      out.append(text[index])
      index = text.index(after: index)
    }
    return out
  }

  private static func unwrapInlineCode(_ text: String) -> String {
    guard text.contains("`") else { return text }
    var out = ""
    var remainder = text[...]
    while let open = remainder.firstIndex(of: "`") {
      out += remainder[..<open]
      let afterOpen = remainder[remainder.index(after: open)...]
      if let close = afterOpen.firstIndex(of: "`") {
        out += afterOpen[..<close]
        remainder = afterOpen[afterOpen.index(after: close)...]
      } else {
        out.append("`")
        remainder = afterOpen
      }
    }
    out += remainder
    return out
  }

  private static func unwrapPairedMarker(_ text: String, marker: String) -> String {
    guard text.contains(marker) else { return text }
    var out = ""
    var remainder = text[...]
    while let open = remainder.range(of: marker) {
      out += remainder[..<open.lowerBound]
      let afterOpen = remainder[open.upperBound...]
      if let close = afterOpen.range(of: marker), close.lowerBound > afterOpen.startIndex {
        out += afterOpen[..<close.lowerBound]
        remainder = afterOpen[close.upperBound...]
      } else {
        out += marker
        remainder = afterOpen
      }
    }
    out += remainder
    return out
  }

  private static func unwrapSingleMarker(_ text: String, marker: Character) -> String {
    guard text.contains(marker) else { return text }
    var out = ""
    var remainder = text[...]
    while let open = remainder.firstIndex(of: marker) {
      out += remainder[..<open]
      let afterOpen = remainder[remainder.index(after: open)...]
      if afterOpen.first != " ", let close = afterOpen.firstIndex(of: marker), close > afterOpen.startIndex {
        let inner = afterOpen[..<close]
        if inner.last != " " {
          out += inner
          remainder = afterOpen[afterOpen.index(after: close)...]
          continue
        }
      }
      out.append(marker)
      remainder = afterOpen
    }
    out += remainder
    return out
  }

  private static func unwrapBoundaryUnderscores(_ text: String) -> String {
    guard text.contains("_") else { return text }
    let chars = Array(text)
    var out = ""
    var i = 0
    func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }
    while i < chars.count {
      if chars[i] == "_", (i == 0 || !isWord(chars[i - 1])), i + 1 < chars.count, chars[i + 1] != " " {
        var close = i + 2
        while close < chars.count {
          if chars[close] == "_", chars[close - 1] != " ",
             (close + 1 == chars.count || !isWord(chars[close + 1])) {
            break
          }
          close += 1
        }
        if close < chars.count {
          out.append(contentsOf: chars[(i + 1)..<close])
          i = close + 1
          continue
        }
      }
      out.append(chars[i])
      i += 1
    }
    return out
  }
}

nonisolated extension VoiceSessionDelegator {
  struct Submission: Sendable {
    var server: OpenCodeServer
    var choice: VoiceDelegatorChoice
    var viewing: OpenCodeSession?
    var draftDirectory: String
    var draftModel: OpenCodeModelRef?
    var draftSessionID: String?
    var preferredVoiceModel: OpenCodeModelRef?
    var cachedAutomaticSessionID: String?
    var provisionalAutomaticSessionID: String?
    var messageID: String
    var deltaLines: [String]
    var promisedClaim: String?
    var contextLine: String
    var lastContextBySession: [String: String]
    var explainedSessionIDs: Set<String>
    var deletedSessionIDs: Set<String>
    var onAutomaticSessionResolved: (@Sendable (_ serverScopeKey: String, _ sessionID: String, _ created: OpenCodeSession?) async -> Void)? = nil
  }

  struct Admission: Equatable, Sendable {
    var sessionID: String
    var title: String
    var promptID: String
    var promptText: String
    var explained: Bool
    var contextLine: String
    var createdViewedDraft: OpenCodeSession? = nil
    var createdAutomaticVoice: OpenCodeSession? = nil
    var cachedAutomaticSessionID: String? = nil
    var clearedStaleAutomaticCache = false
    var appliedDraftModel: OpenCodeModelRef? = nil
  }
}

private nonisolated final class VoiceSessionCreationGate: Sendable {
  struct PendingSetup: Sendable {
    var session: OpenCodeSession
    var renamed: Bool
    var modelConfigured: Bool
  }

  private typealias WaiterOutcome = Result<VoiceSessionDelegator.ResolvedVoiceSession, OpenCodeClientError>
  private typealias WaiterContinuation = CheckedContinuation<WaiterOutcome, Never>

  private struct InFlight {
    let id = UUID()
    var task: Task<Void, Never>?
    var waiters: [UUID: WaiterContinuation] = [:]
  }

  private struct CachedEntry: Sendable {
    var session: OpenCodeSession
    var isNewlyCreated: Bool
  }

  private struct State {
    var inFlight: [String: InFlight] = [:]
    var cancelledWaiters: Set<UUID> = []
    var cachedByServer: [String: CachedEntry] = [:]
    var pendingSetupByServer: [String: PendingSetup] = [:]
  }

  private enum StartAction {
    case cancelledBeforeStart
    case joined
    case start(UUID)
  }

  private let state = Mutex(State())

  func cachedSession(
    serverKey: String,
    excluding excludedIDs: Set<String>
  ) -> (session: OpenCodeSession, isNewlyCreated: Bool)? {
    state.withLock { state in
      guard let entry = state.cachedByServer[serverKey], !excludedIDs.contains(entry.session.id) else {
        return nil
      }
      return (entry.session, entry.isNewlyCreated)
    }
  }

  func recordExisting(serverKey: String, session: OpenCodeSession) {
    state.withLock { state in
      state.cachedByServer[serverKey] = CachedEntry(session: session, isNewlyCreated: false)
      if state.pendingSetupByServer[serverKey]?.session.id == session.id {
        state.pendingSetupByServer.removeValue(forKey: serverKey)
      }
    }
  }

  func recordCreated(serverKey: String, session: OpenCodeSession) {
    state.withLock { state in
      state.cachedByServer[serverKey] = CachedEntry(session: session, isNewlyCreated: true)
      state.pendingSetupByServer[serverKey] = PendingSetup(
        session: session,
        renamed: false,
        modelConfigured: false
      )
    }
  }

  func markCreationDelivered(serverKey: String, sessionID: String) {
    state.withLock { state in
      guard var entry = state.cachedByServer[serverKey], entry.session.id == sessionID else { return }
      entry.isNewlyCreated = false
      state.cachedByServer[serverKey] = entry
    }
  }

  func pendingSetup(serverKey: String, sessionID: String) -> PendingSetup? {
    state.withLock { state in
      guard let pending = state.pendingSetupByServer[serverKey],
            pending.session.id == sessionID
      else { return nil }
      return pending
    }
  }

  func markRenamed(serverKey: String, sessionID: String) {
    state.withLock { state in
      guard var pending = state.pendingSetupByServer[serverKey],
            pending.session.id == sessionID
      else { return }
      pending.renamed = true
      pending.session.title = VoiceSessionDelegator.voiceSessionTitle
      let isNew = state.cachedByServer[serverKey]?.isNewlyCreated ?? true
      state.cachedByServer[serverKey] = CachedEntry(session: pending.session, isNewlyCreated: isNew)
      if pending.renamed, pending.modelConfigured {
        state.pendingSetupByServer.removeValue(forKey: serverKey)
      } else {
        state.pendingSetupByServer[serverKey] = pending
      }
    }
  }

  func markModelConfigured(serverKey: String, sessionID: String, model: OpenCodeModelRef?) {
    state.withLock { state in
      guard var pending = state.pendingSetupByServer[serverKey],
            pending.session.id == sessionID
      else { return }
      pending.modelConfigured = true
      if let model {
        pending.session.model = model
      }
      let isNew = state.cachedByServer[serverKey]?.isNewlyCreated ?? true
      state.cachedByServer[serverKey] = CachedEntry(session: pending.session, isNewlyCreated: isNew)
      if pending.renamed, pending.modelConfigured {
        state.pendingSetupByServer.removeValue(forKey: serverKey)
      } else {
        state.pendingSetupByServer[serverKey] = pending
      }
    }
  }

  func updatedSession(serverKey: String, fallback: OpenCodeSession) -> OpenCodeSession {
    state.withLock { state in
      guard let entry = state.cachedByServer[serverKey], entry.session.id == fallback.id else {
        return fallback
      }
      return entry.session
    }
  }

  func invalidate(serverKey: String, sessionID: String) {
    state.withLock { state in
      if state.cachedByServer[serverKey]?.session.id == sessionID {
        state.cachedByServer.removeValue(forKey: serverKey)
      }
      if state.pendingSetupByServer[serverKey]?.session.id == sessionID {
        state.pendingSetupByServer.removeValue(forKey: serverKey)
      }
    }
  }

  func resolve(
    serverKey: String,
    operation: @escaping @Sendable () async throws(OpenCodeClientError) -> VoiceSessionDelegator.ResolvedVoiceSession
  ) async throws(OpenCodeClientError) -> VoiceSessionDelegator.ResolvedVoiceSession {
    if Task.isCancelled {
      throw OpenCodeClientError(message: "Cancelled")
    }
    let waiterID = UUID()
    defer {
      state.withLock { _ = $0.cancelledWaiters.remove(waiterID) }
    }
    let outcome = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: WaiterContinuation) in
        startOrJoin(
          serverKey: serverKey,
          waiterID: waiterID,
          continuation: continuation,
          operation: operation
        )
      }
    } onCancel: {
      cancelWaiter(serverKey: serverKey, waiterID: waiterID)
    }
    return try outcome.get()
  }

  private func startOrJoin(
    serverKey: String,
    waiterID: UUID,
    continuation: WaiterContinuation,
    operation: @escaping @Sendable () async throws(OpenCodeClientError) -> VoiceSessionDelegator.ResolvedVoiceSession
  ) {
    let action = state.withLock { state -> StartAction in
      if state.cancelledWaiters.remove(waiterID) != nil {
        return .cancelledBeforeStart
      }
      if state.inFlight[serverKey] != nil {
        state.inFlight[serverKey]?.waiters[waiterID] = continuation
        return .joined
      }
      var entry = InFlight()
      entry.waiters[waiterID] = continuation
      state.inFlight[serverKey] = entry
      return .start(entry.id)
    }

    switch action {
    case .cancelledBeforeStart:
      continuation.resume(returning: .failure(OpenCodeClientError(message: "Cancelled")))
    case .joined:
      return
    case let .start(entryID):
      let task = Task<Void, Never> {
        let outcome: WaiterOutcome
        do throws(OpenCodeClientError) {
          outcome = .success(try await operation())
        } catch {
          outcome = .failure(error)
        }
        self.complete(serverKey: serverKey, entryID: entryID, outcome: outcome)
      }
      let shouldCancelImmediately = state.withLock { state -> Bool in
        guard state.inFlight[serverKey]?.id == entryID else { return true }
        state.inFlight[serverKey]?.task = task
        return false
      }
      if shouldCancelImmediately {
        task.cancel()
      }
    }
  }

  private func cancelWaiter(serverKey: String, waiterID: UUID) {
    let (continuation, taskToCancel) = state.withLock { state -> (WaiterContinuation?, Task<Void, Never>?) in
      guard var entry = state.inFlight[serverKey],
            let continuation = entry.waiters.removeValue(forKey: waiterID)
      else {
        state.cancelledWaiters.insert(waiterID)
        return (nil, nil)
      }
      if entry.waiters.isEmpty {
        state.inFlight.removeValue(forKey: serverKey)
        return (continuation, entry.task)
      }
      state.inFlight[serverKey] = entry
      return (continuation, nil)
    }
    taskToCancel?.cancel()
    continuation?.resume(returning: .failure(OpenCodeClientError(message: "Cancelled")))
  }

  private func complete(serverKey: String, entryID: UUID, outcome: WaiterOutcome) {
    let continuations = state.withLock { state -> [WaiterContinuation] in
      guard let entry = state.inFlight[serverKey], entry.id == entryID else { return [] }
      state.inFlight.removeValue(forKey: serverKey)
      return Array(entry.waiters.values)
    }
    for continuation in continuations {
      continuation.resume(returning: outcome)
    }
  }
}

nonisolated extension VoiceSessionDelegator {
  struct ResolvedVoiceSession: Equatable, Sendable {
    var sessionID: String
    var created: OpenCodeSession?
  }

  struct Client: Sendable {
    var submit: @Sendable (_ submission: Submission) async throws(OpenCodeClientError) -> Admission
  }
}

nonisolated extension VoiceSessionDelegator.Client: DependencyKey {
  static let liveValue: Self = live()

  static func live() -> Self {
    let gate = VoiceSessionCreationGate()
    return Self(
      submit: { submission throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        @Dependency(\.serverID) var serverID
        let budget = RetryBudget(VoiceDelegatorWorkspace.Latency.standard.total)
        let server = submission.server

        func makePrompt(for sessionID: String) -> (text: String, explained: Bool) {
          let includeHeader = !submission.explainedSessionIDs.contains(sessionID)
          let includeContext = submission.lastContextBySession[sessionID] != submission.contextLine
          let text = VoiceSessionDelegator.formatPrompt(
            deltaLines: submission.deltaLines,
            promisedClaim: submission.promisedClaim,
            contextLine: includeContext ? submission.contextLine : nil,
            includeActiveCallHeader: includeHeader
          )
          return (text, includeHeader)
        }

        switch submission.choice {
        case .builtIn:
          throw OpenCodeClientError(message: "Couldn’t send to the delegator session.")

        case let .pickedSession(picked):
          let currentServerID = VoiceDelegatorWorkspace.serverID(server)
          guard picked.serverID == currentServerID else {
            throw OpenCodeClientError(
              message: "The picked delegator session “\(picked.displayTitle)” belongs to another server. Pick a session on this server or switch Delegator to Automatic in Voice settings."
            )
          }
          if submission.deletedSessionIDs.contains(picked.sessionID) {
            throw OpenCodeClientError(
              message: "The picked delegator session “\(picked.displayTitle)” was deleted. Pick another session or switch Delegator to Automatic in Voice settings."
            )
          }
          let built = makePrompt(for: picked.sessionID)
          await client.moveToBackgroundBeforeSteer(server, picked.sessionID)
          do throws(OpenCodeClientError) {
            let promptID = try await budget.required { () throws(OpenCodeClientError) in
              try await client.sendPromptConfirming(
                server, picked.sessionID, built.text, .steer, messageID: submission.messageID
              )
            }
            return .init(
              sessionID: picked.sessionID,
              title: picked.displayTitle,
              promptID: promptID,
              promptText: built.text,
              explained: built.explained,
              contextLine: submission.contextLine
            )
          } catch {
            if error.statusCode == 404 {
              throw OpenCodeClientError(
                message: "The picked delegator session “\(picked.displayTitle)” was deleted. Pick another session or switch Delegator to Automatic in Voice settings.",
                statusCode: 404
              )
            }
            throw error
          }

        case .viewedSession:
          if let viewing = submission.viewing {
            if submission.deletedSessionIDs.contains(viewing.id) {
              throw OpenCodeClientError(message: "That session was deleted.", statusCode: 404)
            }
            let built = makePrompt(for: viewing.id)
            await client.moveToBackgroundBeforeSteer(server, viewing.id)
            do throws(OpenCodeClientError) {
              let promptID = try await budget.required { () throws(OpenCodeClientError) in
                try await client.sendPromptConfirming(
                  server, viewing.id, built.text, .steer, messageID: submission.messageID
                )
              }
              return .init(
                sessionID: viewing.id,
                title: VoiceFeature.State.usableTitle(viewing.title) ?? "New session",
                promptID: promptID,
                promptText: built.text,
                explained: built.explained,
                contextLine: submission.contextLine
              )
            } catch {
              if error.statusCode == 404 {
                throw OpenCodeClientError(message: "That session was deleted.", statusCode: 404)
              }
              throw error
            }
          }
          let newID = submission.draftSessionID ?? serverID.sessionID()
          var created = try await budget.required { () throws(OpenCodeClientError) in
            try await client.createSession(server, submission.draftDirectory, newID)
          }
          var appliedModel: OpenCodeModelRef?
          if let model = submission.draftModel {
            try await budget.required { [createdID = created.id] () throws(OpenCodeClientError) in
              try await client.switchModel(server, createdID, model)
            }
            created.model = model
            appliedModel = model
          }
          let built = makePrompt(for: created.id)
          let promptID = try await budget.required { [createdID = created.id] () throws(OpenCodeClientError) in
            try await client.sendPromptConfirming(
              server, createdID, built.text, .steer, messageID: submission.messageID
            )
          }
          return .init(
            sessionID: created.id,
            title: VoiceFeature.State.usableTitle(created.title) ?? "New session",
            promptID: promptID,
            promptText: built.text,
            explained: built.explained,
            contextLine: submission.contextLine,
            createdViewedDraft: created,
            appliedDraftModel: appliedModel
          )

        case .automaticSession:
          let serverKey = VoiceDelegatorWorkspace.serverID(server)
          let optionalBudget = VoiceDelegatorWorkspace.Latency.standard.optional
          for deletedID in submission.deletedSessionIDs {
            gate.invalidate(serverKey: serverKey, sessionID: deletedID)
          }

          @Sendable func finishPendingSetupIfNeeded(sessionID: String) async throws(OpenCodeClientError) {
            guard let pending = gate.pendingSetup(serverKey: serverKey, sessionID: sessionID) else { return }
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            if !pending.renamed {
              let didRename: Bool? = await budget.optional(optionalBudget) { () throws(OpenCodeClientError) in
                try await client.renameSession(server, sessionID, VoiceSessionDelegator.voiceSessionTitle)
                return true
              }
              guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
              if didRename == true {
                gate.markRenamed(serverKey: serverKey, sessionID: sessionID)
              }
            }
            if !pending.modelConfigured {
              let initialModel: OpenCodeModelRef?
              if let preferred = submission.preferredVoiceModel {
                initialModel = preferred
              } else {
                let catalog = await budget.optional(optionalBudget) { () throws(OpenCodeClientError) in
                  try await client.modelCatalog(server, nil)
                }
                guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
                initialModel = catalog?.defaultModel?.ref
              }
              if let initialModel {
                let switchedModel: OpenCodeModelRef? = await budget.optional(optionalBudget) { () throws(OpenCodeClientError) in
                  try await client.switchModel(server, sessionID, initialModel)
                  return initialModel
                }
                guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
                if let switchedModel {
                  gate.markModelConfigured(serverKey: serverKey, sessionID: sessionID, model: switchedModel)
                }
              } else {
                gate.markModelConfigured(serverKey: serverKey, sessionID: sessionID, model: nil)
              }
            }
          }

          var clearedStale = false
          if let cachedID = submission.cachedAutomaticSessionID,
             !submission.deletedSessionIDs.contains(cachedID) {
            try await finishPendingSetupIfNeeded(sessionID: cachedID)
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            let built = makePrompt(for: cachedID)
            await client.moveToBackgroundBeforeSteer(server, cachedID)
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            do throws(OpenCodeClientError) {
              let promptID = try await budget.required { () throws(OpenCodeClientError) in
                try await client.sendPromptConfirming(
                  server, cachedID, built.text, .steer, messageID: submission.messageID
                )
              }
              return .init(
                sessionID: cachedID,
                title: VoiceSessionDelegator.voiceSessionTitle,
                promptID: promptID,
                promptText: built.text,
                explained: built.explained,
                contextLine: submission.contextLine,
                cachedAutomaticSessionID: cachedID
              )
            } catch {
              if error.statusCode == 404 {
                gate.invalidate(serverKey: serverKey, sessionID: cachedID)
                clearedStale = true
              } else {
                throw error
              }
            }
          }

          let staleCachedID = clearedStale ? submission.cachedAutomaticSessionID : nil
          var excludedIDs = submission.deletedSessionIDs
          if let staleCachedID {
            excludedIDs.insert(staleCachedID)
          }
          let excludedSnapshot = excludedIDs

          let resolved = try await gate.resolve(serverKey: serverKey) { () throws(OpenCodeClientError) in
            if let remembered = gate.cachedSession(serverKey: serverKey, excluding: excludedSnapshot) {
              let createdToReport = remembered.isNewlyCreated ? remembered.session : nil
              await submission.onAutomaticSessionResolved?(serverKey, remembered.session.id, createdToReport)
              try await finishPendingSetupIfNeeded(sessionID: remembered.session.id)
              let updated = gate.updatedSession(serverKey: serverKey, fallback: remembered.session)
              return .init(sessionID: updated.id, created: remembered.isNewlyCreated ? updated : nil)
            }
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            let matches = await budget.optional(optionalBudget) { () throws(OpenCodeClientError) in
              try await client.searchSessions(server, VoiceSessionDelegator.voiceSessionTitle, 20)
            } ?? []
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            if let existing = matches.first(where: { session in
              session.parentID == nil
                && !session.isArchived
                && !excludedSnapshot.contains(session.id)
                && session.title.trimmingCharacters(in: .whitespacesAndNewlines) == VoiceSessionDelegator.voiceSessionTitle
            }) {
              gate.recordExisting(serverKey: serverKey, session: existing)
              await submission.onAutomaticSessionResolved?(serverKey, existing.id, nil)
              return .init(sessionID: existing.id, created: nil)
            }
            let listing = await budget.optional(optionalBudget) { () throws(OpenCodeClientError) in
              try await client.listDirectory(server, nil)
            }
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            let stableDirectory = listing?.directory ?? submission.draftDirectory
            let provisionalID = submission.provisionalAutomaticSessionID ?? serverID.sessionID()
            var created = try await budget.required { () throws(OpenCodeClientError) in
              try await client.createSession(server, stableDirectory, provisionalID)
            }
            created.title = VoiceSessionDelegator.voiceSessionTitle
            gate.recordCreated(serverKey: serverKey, session: created)
            await submission.onAutomaticSessionResolved?(serverKey, created.id, created)
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
            try await finishPendingSetupIfNeeded(sessionID: created.id)
            let updated = gate.updatedSession(serverKey: serverKey, fallback: created)
            gate.markCreationDelivered(serverKey: serverKey, sessionID: updated.id)
            return .init(sessionID: updated.id, created: updated)
          }

          guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
          if resolved.created != nil {
            gate.markCreationDelivered(serverKey: serverKey, sessionID: resolved.sessionID)
          }
          let messageID = clearedStale ? serverID.messageID() : submission.messageID
          let built = makePrompt(for: resolved.sessionID)
          if resolved.created == nil {
            await client.moveToBackgroundBeforeSteer(server, resolved.sessionID)
            guard !Task.isCancelled else { throw OpenCodeClientError(message: "Cancelled") }
          }
          let promptID = try await budget.required { () throws(OpenCodeClientError) in
            try await client.sendPromptConfirming(
              server, resolved.sessionID, built.text, .steer, messageID: messageID
            )
          }
          return .init(
            sessionID: resolved.sessionID,
            title: VoiceSessionDelegator.voiceSessionTitle,
            promptID: promptID,
            promptText: built.text,
            explained: built.explained,
            contextLine: submission.contextLine,
            createdAutomaticVoice: resolved.created,
            cachedAutomaticSessionID: resolved.sessionID,
            clearedStaleAutomaticCache: clearedStale
          )
        }
      }
    )
  }

  static var testValue: Self { live() }
}

nonisolated extension DependencyValues {
  var voiceSessionDelegator: VoiceSessionDelegator.Client {
    get { self[VoiceSessionDelegator.Client.self] }
    set { self[VoiceSessionDelegator.Client.self] = newValue }
  }
}
