import CryptoKit
import Foundation

/// The delegator's tools for one request, acting on OpenCode. Holds where the
/// request thinks the user is (it moves with `open_session`) and the prompts
/// it sent, so their replies can be spoken later.
actor VoiceDelegatorWorkspace {
  /// What a request starts with, copied from the call.
  struct Start: Sendable {
    var server: OpenCodeServer
    var viewing: OpenCodeSession?
    /// The draft's folder and model while no session is open.
    var draftDirectory: String
    var draftModel: OpenCodeModelRef?
    /// The session the screen is already creating in the draft's folder
    /// (a client-minted ID): the first session created there is that one.
    var draftSessionID: String? = nil
    /// A model picked on the viewed session's screen that waits for the next
    /// send there, as a typed send would apply it.
    var viewingModel: OpenCodeModelRef? = nil
    var transcriptDelta: [String]
    /// Sessions that already have the long handoff header this call.
    var explained: Set<String>
    /// Sessions pinned in the drawer, by ID.
    var pinned: Set<String> = []
    /// The same pins in drawer order.
    var pinnedOrder: [String] = []
    /// The user's saved servers. Read tools can look at sessions on any of
    /// them, each with its own credentials; everything else stays on `server`.
    var servers: [OpenCodeServer] = []
    /// Drawer pins on every server (`persistenceID|sessionID`), in drawer order.
    var pinnedSessionKeys: [String] = []
    /// What the drawer knows now (unread, waiting, running), read at each
    /// tool call; nil when Home hasn't published one.
    var board: @Sendable () -> VoiceSessionBoard? = { nil }
    /// The session on screen shows a pending request.
    var viewingNeedsInput = false
    /// This call's prompts by session, oldest first: the ones still watched
    /// and the ones resolved whose results may still be waiting to be spoken.
    /// `read_session` and `wait_for_session` read after the newest, and a read
    /// covers them all.
    var watchedPromptIDs: [String: [String]] = [:]
    /// Snapshot of the current call's debug log, when requested for a bug report.
    var callLogSnapshot: @Sendable () -> VoiceCallLog? = { nil }
    /// Developer Mode was on when the request started: `capture_app_screenshot`
    /// works only then.
    var developerMode = false
    /// Call Memory's earlier calls for `recall_calls`; nil with it off.
    var callMemory: VoiceCallMemory.Snapshot? = nil
    /// What the call knows of the app, for a screenshot's message.
    var appState: VoiceAppState? = nil
    /// The app's own window as a JPEG (`VoiceScreenshotClient`).
    var captureScreenshot: @Sendable () async -> Result<VoiceScreenshotClient.Capture, VoiceScreenshotClient.Failure> = { .failure(.noWindow) }
    /// Recent `AppLog` lines, oldest first.
    var appLog: @Sendable () -> [String] = { [] }
    /// The model picker's favorites (`OpenCodeModel.id`), listed first.
    var favoriteModelIDs: Set<String> = []
    /// The picker's remembered level per model (`modelVariants`), applied to
    /// the model a new session starts on.
    var modelVariants: [String: String] = [:]
    /// The picker's recent picks (`recentModelIDs`), most recent first: a new
    /// session starts on the first when no model is configured.
    var recentModelIDs: [String] = []
    /// How long a tool may take; tests shorten it.
    var latency: Latency = .standard
  }

  /// What one tool call may spend on the network while the caller waits for
  /// the delegator's answer. Required steps share `total`; optional ones get
  /// a slice of it and are skipped once it passes.
  struct Latency: Sendable {
    /// Every required step of one tool call (create, a chosen model, send),
    /// together: the request policy's window, once.
    var total: Duration = .seconds(30)
    /// Enrichment a tool can do without: remote search when the drawer
    /// already matched, the server's default model, a fresh read of a
    /// session just created.
    var optional: Duration = .milliseconds(1500)
    /// Uploading the call's log before the prompt that carries it; past it
    /// the log goes inline instead.
    var upload: Duration = .seconds(4)

    static let standard = Latency()
  }

  /// What the workspace asks of the app.
  struct Effects: Sendable {
    var open: @Sendable (OpenCodeSession) async -> Void
    var setPinned: @Sendable (OpenCodeSession, Bool) async -> Void = { _, _ in }
    var openDraft: @Sendable (_ directory: String?) async -> Void = { _ in }
    /// A session's model changed, or the draft's when `sessionID` is nil, so
    /// a screen showing it can update its model button.
    var switchedModel: @Sendable (_ sessionID: String?, _ model: OpenCodeModelRef) async -> Void = { _, _ in }
    /// A session's waiting pick went to the server ahead of a prompt.
    var appliedPick: @Sendable (_ sessionID: String, _ model: OpenCodeModelRef) async -> Void = { _, _ in }
    /// A session this request created couldn't take the draft's model: it
    /// waits on the session's screen for the next send.
    var keptPick: @Sendable (_ sessionID: String, _ model: OpenCodeModelRef) async -> Void = { _, _ in }
    /// A permission or question was answered or dismissed: the screens
    /// read their requests again rather than wait for the server's event.
    var settledRequest: @Sendable (_ sessionID: String) async -> Void = { _ in }
    /// Hang up once the delegator's answer (the goodbye) has been spoken.
    var endCall: @Sendable () async -> Void = {}
    /// The user said they're looking at the screen (true) or aren't.
    var setUserLooking: @Sendable (_ looking: Bool) async -> Void = { _ in }
    /// A Voice message carried the long header into this session.
    var explained: @Sendable (_ sessionID: String) async -> Void
    /// The server admitted a Voice message into a session.
    var sent: @Sendable (_ sessionID: String, _ prompt: SessionFeature.PendingPrompt) async -> Void = { _, _ in }
    /// A tool read or waited on a finished session and handed the delegator
    /// its reply to these prompts. It counts once the delegator answers.
    var answered: @Sendable (_ sessionID: String, _ reply: String?, _ promptIDs: [String]) async -> Void = { _, _, _ in }
    /// A prompt this request sent, tracked from the moment it's sent so a
    /// failed later round or an overlapping request still sees it.
    var tracked: @Sendable (VoiceDelegator.SentPrompt) async -> Void = { _ in }
    /// A wait on a session began or ended: its result waits for this
    /// request's answer rather than speaking over it.
    var waiting: @Sendable (_ sessionID: String, _ isWaiting: Bool) async -> Void = { _, _ in }
    /// Returns when the user next says words: a wait gives way to them.
    var userSpoke: @Sendable () async -> Void = { await VoiceCallClient.untilCancelled() }
    /// `wait_for_session`'s wait, shared with the session's reply watches so
    /// a session has one `/wait`. Without it, the client's own.
    var awaitIdle: (@Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void)?
    var note: @Sendable (String) async -> Void
    var trace: @Sendable (VoiceDelegator.Trace) async -> Void = { _ in }
  }

  private let client: OpenCodeClient
  private let start: Start
  private let effects: Effects
  private var viewing: OpenCodeSession?
  /// The model the draft's session starts with; `switch_model` changes it.
  private var draftModel: OpenCodeModelRef?
  /// The viewed session's waiting pick, until a prompt there applies it or
  /// `switch_model` replaces it.
  /// Picks waiting for the next send into their session, by session ID:
  /// the viewed screen's, and a new session's model that couldn't be set.
  /// A prompt applies its session's first; `switch_model` replaces it.
  private var pendingPicks: [String: OpenCodeModelRef] = [:]
  private var usedDraftSessionID = false
  private var explained: Set<String>
  /// Pins and unpins made during this request, which the board may not show yet.
  private var pinChanges: [String: Bool] = [:]
  private var prompts: [VoiceDelegator.SentPrompt] = []
  private var answered: Set<String> = []

  init(client: OpenCodeClient, start: Start, effects: Effects) {
    self.client = client
    self.start = start
    self.effects = effects
    viewing = start.viewing
    draftModel = start.draftModel
    if let id = start.viewing?.id, let model = start.viewingModel { pendingPicks[id] = model }
    explained = start.explained
  }

  var tools: VoiceDelegatorTools {
    VoiceDelegatorTools(
      run: { call in await self.run(call) },
      sent: { await self.unanswered() },
      delivered: { await self.prompts },
      note: { text in await self.effects.note(text) },
      trace: { trace in await self.effects.trace(trace) }
    )
  }

  private func unanswered() -> [VoiceDelegator.SentPrompt] {
    prompts.filter { !answered.contains($0.promptID) }
  }

  func run(_ call: VoiceDelegator.ToolCall) async -> String {
    let arguments = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
    do throws(OpenCodeClientError) {
      // One budget for the whole tool call: every request in it, a step
      // marked required or not, retries within what's left of it.
      return try await RetryBudget(start.latency.total).scope { () throws(OpenCodeClientError) in
        try await perform(call.name, arguments)
      }
    } catch {
      // Requests already rode out brief drops (`NetworkRetry`); this is final.
      var result: [String: Any] = ["error": error.message]
      if error.attempts > 1 { result["attempts"] = error.attempts }
      Self.addUnconfirmed(error, to: &result)
      return Self.json(result)
    }
  }

  private func perform(_ name: String, _ arguments: [String: Any]) async throws(OpenCodeClientError) -> String {
    let server = try self.server(arguments)
    let elsewhere = server.persistenceID != start.server.persistenceID
    if elsewhere, !Self.crossServerTools.contains(name) {
      throw OpenCodeClientError(message: "That needs \(server.friendlyName) open in the app. On another server, sessions can only be listed, searched, read, waited on, and checked for requests.")
    }
    switch name {
    case "list_servers":
      return Self.json(savedServers.map { saved in
        ["server_id": Self.serverID(saved), "name": saved.friendlyName, "current": saved.persistenceID == start.server.persistenceID] as [String: Any]
      })

    case "list_sessions":
      let board = elsewhere ? nil : start.board()
      let (sessions, running) = try await listed(board, on: server)
      let limit = min(arguments["limit"] as? Int ?? 15, 40)
      let filter = (arguments["pinned_only"] as? Bool ?? false) ? "pinned" : arguments["filter"] as? String
      let pins = pinOrder(board, on: server)
      var rows = sessions.filter { $0.parentID == nil }.map { status($0, running: running.contains($0.id), board: board, pins: pins, on: server) }
      switch filter {
      case "pinned":
        rows = rows.filter { $0.pinOrder != nil }.sorted { $0.pinOrder! < $1.pinOrder! }
      case "unread":
        rows = rows.filter { $0.unread == .yes }
      case "needs_input":
        rows = rows.filter { $0.needsInput != .no }.sorted { ($0.needsInput == .yes ? 0 : 1) < ($1.needsInput == .yes ? 0 : 1) }
      case "running", "working":
        rows = rows.filter(\.working)
      case nil, "", "all":
        break
      case let other?:
        throw OpenCodeClientError(message: "Unknown filter \(other); use pinned, unread, needs_input, or running.")
      }
      return Self.json(rows.prefix(limit).map(\.json))

    case "search_sessions":
      let query = try Self.string(arguments, "query")
      let limit = min(arguments["limit"] as? Int ?? 8, 20)
      let board = elsewhere ? nil : start.board()
      let budget = RetryBudget(start.latency.total)
      let (recent, running) = try await budget.required { () throws(OpenCodeClientError) in try await listed(board, on: server, preferBoard: true) }
      let search = VoiceSessionSearch(query)
      let local = recent.filter { $0.parentID == nil && search.score($0) != nil }
      // Both queries share one budget. With drawer matches in hand, the
      // server's search is extra: one quick try, never its retries.
      let remote: @Sendable () async throws(OpenCodeClientError) -> [OpenCodeSession] = { [client] () throws(OpenCodeClientError) in
        let found = try await client.searchSessions(server, query, 20)
        guard found.isEmpty, let term = search.longestTerm, term != search.phrase else { return found }
        return try await client.searchSessions(server, term, 20)
      }
      var found: [OpenCodeSession] = []
      var searchFailed = false
      if local.isEmpty {
        // Each query retries within what's left, not a window apiece.
        do throws(OpenCodeClientError) {
          found = try await budget.required { () throws(OpenCodeClientError) in try await client.searchSessions(server, query, 20) }
          if found.isEmpty, let term = search.longestTerm, term != search.phrase {
            found = try await budget.required { () throws(OpenCodeClientError) in try await client.searchSessions(server, term, 20) }
          }
        } catch {
          searchFailed = true
        }
      } else {
        found = await budget.optional(start.latency.optional, remote) ?? []
      }
      var seen: Set<String> = []
      let matches = (local + found)
        .filter { seen.insert($0.id).inserted }
        .sorted { a, b in
          let sa = search.score(a) ?? 0, sb = search.score(b) ?? 0
          return sa != sb ? sa > sb : a.updatedAt > b.updatedAt
        }
      if matches.isEmpty, searchFailed {
        throw OpenCodeClientError(message: "Couldn’t search sessions, and no recent session matched.")
      }
      let pins = pinOrder(board, on: server)
      return Self.json(matches.prefix(limit).map { status($0, running: running.contains($0.id), board: board, pins: pins, on: server).json })

    case "pin_session", "unpin_session":
      let session = try await target(arguments)
      let pin = name == "pin_session"
      pinChanges[session.id] = pin
      await effects.setPinned(session, pin)
      await effects.note("\(pin ? "Pinned" : "Unpinned") “\(session.title)”.")
      return Self.json([pin ? "pinned" : "unpinned": session.title])

    case "new_session_draft":
      let directory = arguments["directory"] as? String
      viewing = nil
      await effects.openDraft(directory)
      await effects.note("Opened a new session draft\(directory.map { " in \(Self.folder($0))" } ?? "") on the user’s screen.")
      return Self.json(["opened": "new session draft", "project": directory.map(Self.folder) ?? "most recent"])

    case "list_projects":
      let snapshot = try await client.homeSnapshot(server)
      return Self.json(snapshot.projects.prefix(20).map { ["name": $0.name, "directory": $0.directory] }.map { elsewhere ? Self.tagged($0, server) : $0 })

    case "open_session":
      let session = try await client.getSession(server, try Self.string(arguments, "session_id"))
      await open(session)
      return Self.json(["opened": session.title])

    case "read_session":
      let session = try await target(arguments, on: server)
      if let messageID = arguments["message_id"] as? String, !messageID.isEmpty {
        // One message whole, by the ID a cut one named, paged past `messageReadLimit`.
        let serverMessageID = messageID.components(separatedBy: "-text-").first ?? messageID
        let items = try await client.message(server, session.id, serverMessageID)
        guard let text = VoiceWorkClient.messageText(in: items, id: messageID) else {
          throw OpenCodeClientError(message: "No text in message \(messageID) of “\(session.title)”; pass a message_id from a read.")
        }
        let offset = max(0, arguments["offset"] as? Int ?? 0)
        let isUser = items.contains { if case let .userText(id, _, _) = $0 { id == messageID } else { false } }
        let page: [String: Any] = [
          "title": session.title,
          "message_id": messageID,
          "role": isUser ? "user" : "assistant",
          "total_characters": text.count,
          "offset": offset,
          "text": VoiceWorkClient.messagePage(text, id: messageID, offset: offset),
        ]
        return Self.json(elsewhere ? Self.tagged(page, server) : page)
      }
      let limit = arguments["limit"] as? Int ?? 8
      // Idle first, then the transcript: a run ending in between still has its reply in it.
      let isSessionRunning = try await client.isSessionActive(server, session.id)
      let items = try await client.transcript(server, session.id, 40)
      let messages = Array(VoiceWorkClient.formatRecentMessages(items, fullLatestReply: true).suffix(limit))
      // This call's prompts only ever go to its own server.
      if !isSessionRunning, !elsewhere {
        await reportAnswered(session.id, items: items, showedRecentMessages: true)
      }
      let read: [String: Any] = ["title": session.title, "working": isSessionRunning, "messages": messages]
      return Self.json(elsewhere ? Self.tagged(read, server) : read)

    case "send_message":
      // One budget for the tool: finding the session, the pick, the prompt.
      let budget = RetryBudget(start.latency.total)
      let session = try await budget.required { () throws(OpenCodeClientError) in try await target(arguments) }
      let delivery: OpenCodeDelivery = (arguments["delivery"] as? String) == "queue" ? .queue : .steer
      let attachCallLog = arguments["attach_call_log"] as? Bool ?? false
      if delivery == .steer, let held = await heldByRequest(session, budget: budget) { return held }
      let outcome = try await send(
        try Self.string(arguments, "text"),
        to: session,
        delivery: delivery,
        attachCallLog: attachCallLog,
        budget: budget
      )
      var result: [String: Any] = ["sent_to": session.title, "delivery": delivery.rawValue, "message_id": outcome.promptID]
      if outcome.callLogAttached { result["call_log_attached"] = true }
      return Self.json(result)

    case "send_call_log":
      let budget = RetryBudget(start.latency.total)
      let session = try await budget.required { () throws(OpenCodeClientError) in try await target(arguments) }
      let instruction = Self.note(arguments) ?? "Inspect the attached voice call log from this call."
      if let held = await heldByRequest(session, budget: budget) { return held }
      let outcome = try await send(instruction, to: session, delivery: .steer, attachCallLog: true, budget: budget)
      return Self.json([
        "sent_to": session.title,
        "message_id": outcome.promptID,
        "call_log_attached": outcome.callLogAttached,
      ] as [String: Any])

#if !APP_STORE
    case "capture_app_screenshot":
      guard start.developerMode else {
        throw OpenCodeClientError(message: "Screenshots need Developer Mode, in Settings › Developer.")
      }
      // The screen as the user sees it now, before any read moves on.
      let capture: VoiceScreenshotClient.Capture
      switch await start.captureScreenshot() {
      case let .success(taken): capture = taken
      case let .failure(failure):
        voiceLog.notice("Delegator screenshot refused: \(String(describing: failure))")
        return Self.json(["error": failure.message, "screenshot_attached": false] as [String: Any])
      }
      let budget = RetryBudget(start.latency.total)
      let session = try await budget.required { () throws(OpenCodeClientError) in try await target(arguments) }
      if let held = await heldByRequest(session, budget: budget) { return held }
      var appState = start.appState
      appState?.screen = capture.screen
      appState?.appearance = capture.appearance
      appState?.home = start.board()?.home
      let screenshot = OpenCodeOutgoingAttachment(data: capture.jpeg, mime: "image/jpeg", name: "screenshot.jpg")
      let appLog = arguments["attach_app_log"] as? Bool == true ? VoiceAppLog.attachment(start.appLog()) : nil
      let feedback = (arguments["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let outcome = try await send(
        feedback.isEmpty ? "Look at the attached screenshot of the app." : feedback,
        to: session,
        delivery: .steer,
        attachCallLog: arguments["attach_call_log"] as? Bool ?? false,
        attachments: [screenshot] + (appLog.map { [$0] } ?? []),
        appState: appState,
        budget: budget
      )
      var result: [String: Any] = ["sent_to": session.title, "message_id": outcome.promptID, "screenshot_attached": true]
      if let screen = capture.screen { result["screen"] = screen }
      if outcome.callLogAttached { result["call_log_attached"] = true }
      if appLog != nil { result["app_log_attached"] = true }
      return Self.json(result)
#endif

    case "list_requests":
      let session = try await target(arguments, on: server)
      let pending = try await client.familyPendingRequests(server, [session.id], session.directory)
      let requests = Self.requests(pending, in: session)
      return Self.json(elsewhere ? Self.tagged(requests, server) : requests)

    case "reply_permission":
      let session = try await target(arguments)
      let requestID = try Self.string(arguments, "request_id")
      guard let reply = OpenCodePermissionReply(rawValue: try Self.string(arguments, "decision")) else {
        throw OpenCodeClientError(message: "decision must be once, always, or reject.")
      }
      try await client.replyPermission(server, session.id, requestID, reply, reply == .reject ? Self.note(arguments) : nil)
      await effects.settledRequest(session.id)
      await effects.note(reply == .reject ? "Denied a permission in “\(session.title)”." : "Approved a permission in “\(session.title)” (\(reply.rawValue)).")
      return Self.json(["replied": reply.rawValue, "session": session.title])

    case "answer_question":
      let session = try await target(arguments)
      let formID = try Self.string(arguments, "form_id")
      guard let raw = arguments["answers"] as? [String: Any], !raw.isEmpty else {
        throw OpenCodeClientError(message: "answers must map each field key to its value.")
      }
      var answers: [String: OpenCodeFormValue] = [:]
      for (key, value) in raw {
        switch value {
        case let value as Bool: answers[key] = .boolean(value)
        case let value as NSNumber: answers[key] = .number(value.doubleValue)
        case let value as String: answers[key] = .string(value)
        case let value as [String]: answers[key] = .strings(value)
        case let value as [Any]: answers[key] = .strings(value.map { "\($0)" })
        default: answers[key] = .string("\(value)")
        }
      }
      try await client.replyForm(server, session.id, formID, answers)
      await effects.settledRequest(session.id)
      await effects.note("Answered a question in “\(session.title)”.")
      return Self.json(["answered": formID, "session": session.title])

    case "dismiss_question":
      let session = try await target(arguments)
      try await client.cancelForm(server, session.id, try Self.string(arguments, "form_id"), Self.note(arguments))
      await effects.settledRequest(session.id)
      await effects.note("Dismissed a question in “\(session.title)”.")
      return Self.json(["dismissed": true])

    case "list_queued":
      let session = try await target(arguments)
      let inputs = try await client.pendingInputs(server, session.id)
      return Self.json(inputs.filter { !$0.isCompaction && $0.notice == nil }.map {
        ["message_id": $0.id, "delivery": $0.delivery.rawValue, "text": VoiceWorkClient.excerpt(VoiceHandoff.parse($0.text)?.instruction ?? $0.text, limit: 300)] as [String: Any]
      })

    case "steer_queued":
      let session = try await target(arguments)
      let messageID = try Self.string(arguments, "message_id")
      // A steer applies a waiting pick first, as a typed Send Now does.
      if let pick = pendingPicks[session.id] {
        try await switchPendingPick(pick, in: session.id)
        pendingPicks[session.id] = nil
        await effects.appliedPick(session.id, pick)
      }
      await client.moveToBackgroundBeforeSteer(server, session.id)
      try await client.setPendingInputDelivery(server, session.id, messageID, .steer)
      await effects.note("Switched a queued message in “\(session.title)” to steering.")
      return Self.json(["delivery": "steer"])

    case "cancel_queued":
      let session = try await target(arguments)
      try await client.cancelPendingInput(server, session.id, try Self.string(arguments, "message_id"))
      await effects.note("Cancelled a queued message in “\(session.title)”.")
      return Self.json(["cancelled": true])

    case "end_call":
      await effects.endCall()
      return Self.json(["ending": "after your reply is spoken; make it a short goodbye"])

#if !APP_STORE
    case "recall_calls":
      guard let memory = start.callMemory else {
        throw OpenCodeClientError(message: "Call Memory is off.")
      }
      let query = try Self.string(arguments, "query")
      let limit = max(1, min(arguments["limit"] as? Int ?? 8, 20))
      let hits = VoiceCallMemory.search(memory.entries, query: query, limit: limit)
      guard !hits.isEmpty else {
        return Self.json(["matches": [Any](), "note": "No earlier call on this phone mentions that."] as [String: Any])
      }
      return Self.json(["matches": hits.map { VoiceCallMemory.json($0, now: memory.at) }])
#endif

    case "set_user_looking":
      guard let looking = arguments["looking"] as? Bool else {
        throw OpenCodeClientError(message: "Pass looking: true or false.")
      }
      await effects.setUserLooking(looking)
      await effects.note(looking ? "The user is looking at the screen." : "The user isn’t looking at the screen.")
      return Self.json(looking
        ? ["looking": true, "note": "While the app is in front, requests say they're viewing the session; still say results in words."]
        : ["looking": false, "note": "Describe results in words from now on, without pointing at the screen."])

    case "create_session":
      // One budget for the whole call. Creating and sending are required, and
      // so is a model the user chose; the server's default model and a
      // fresh read are extras.
      let budget = RetryBudget(start.latency.total)
      let directory = try Self.string(arguments, "directory")
      let model = await newSessionModel(in: directory, budget)
      var sessionID = ServerID.newSessionID()
      if !usedDraftSessionID, let draftSessionID = start.draftSessionID, directory == start.draftDirectory {
        usedDraftSessionID = true
        sessionID = draftSessionID
      }
      let created = try await budget.required { [sessionID] () throws(OpenCodeClientError) in
        try await client.createSession(server, directory, sessionID)
      }
      var session = created
      var result: [String: Any] = ["created": created.id, "project": Self.folder(created.directory)]
      var appliedModel: OpenCodeModelRef?
      var refusedModel: OpenCodeModelRef?
      if let model {
        if model.chosen {
          do throws(OpenCodeClientError) {
            try await budget.required { () throws(OpenCodeClientError) in try await client.switchModel(server, created.id, model.ref) }
            appliedModel = model.ref
          } catch {
            // Never on another model: the delegator says so, nothing is
            // sent, and the pick waits on the session for the next send.
            refusedModel = model.ref
            pendingPicks[created.id] = model.ref
            result["model_error"] = "The session was created, but its model couldn’t be set, so nothing was sent to it: \(error.message)"
          }
        } else if await budget.optional(start.latency.optional, { [client] () throws(OpenCodeClientError) in
          try await client.switchModel(server, created.id, model.ref)
        }) != nil {
          appliedModel = model.ref
        }
      }
      if let refreshed = await budget.optional(start.latency.optional, { [client] () throws(OpenCodeClientError) in
        try await client.getSession(server, created.id)
      }) { session = refreshed }
      // What was set, even when the fresh read was skipped or lagged it.
      if let appliedModel { session.model = appliedModel }
      await open(session)
      if let refusedModel {
        await effects.keptPick(created.id, refusedModel)
        return Self.json(result)
      }
      if let text = arguments["text"] as? String, !text.isEmpty {
        // The session exists and is on screen whatever happens to its first
        // message, so the delegator never creates it again.
        do throws(OpenCodeClientError) {
          _ = try await send(text, to: session, delivery: .steer, isNewSession: true, budget: budget)
        } catch {
          result["send_error"] = error.message
          Self.addUnconfirmed(error, to: &result, key: "send_error")
        }
      }
      return Self.json(result)

    case "wait_for_session":
      let session = try await target(arguments, on: server)
      // While it waits, the session's result waits for this request's answer
      // (bounded), so the two never say the same thing twice.
      if !elsewhere { await effects.waiting(session.id, true) }
      do throws(OpenCodeClientError) {
        // GPT-Live takes no new turn while this request is open, so the user
        // speaking ends the wait: the answer frees the voice agent for them.
        let end = await Self.waitEnd(within: .seconds(90), userSpoke: effects.userSpoke) { [client, awaitIdle = effects.awaitIdle] () throws(OpenCodeClientError) in
          if let awaitIdle {
            try await awaitIdle(server, session.id)
          } else {
            try await client.waitForIdle(server, session.id)
          }
        }
        let finished = end == .idle
        if end == .userSpoke {
          voiceLog.notice("Delegator wait ended early: the user spoke")
          await effects.note("Stopped waiting on “\(session.title)”: the user spoke.")
          // The user is waiting for the answer: no read that could hold it
          // up or lose it. The reply is spoken when it lands.
          if !elsewhere { await effects.waiting(session.id, false) }
          let yielded: [String: Any] = ["finished": false, "user_spoke": Self.userSpokeNote]
          return Self.json(elsewhere ? Self.tagged(yielded, server) : yielded)
        }
        // The wait may have used up the tool's budget: the read after it
        // gets one of its own.
        let items = try await RetryBudget(start.latency.total).scope { () throws(OpenCodeClientError) in
          try await client.transcript(server, session.id, 40)
        }
        if finished, !elsewhere {
          await reportAnswered(session.id, items: items, showedRecentMessages: false)
        }
        if !elsewhere { await effects.waiting(session.id, false) }
        // Every text part of the reply, not just the line after its last tool.
        let latestReply = VoiceWorkClient.fullReply(in: items, afterPromptID: elsewhere ? nil : latestPromptID(for: session.id))
        let waited: [String: Any] = ["finished": finished, "latest_reply": latestReply ?? ""]
        return Self.json(elsewhere ? Self.tagged(waited, server) : waited)
      } catch {
        if !elsewhere { await effects.waiting(session.id, false) }
        throw error
      }

    case "interrupt_session":
      let session = try await target(arguments)
      _ = try await client.interrupt(server, session.id)
      await effects.note("Interrupted “\(session.title)”.")
      return Self.json(["interrupted": session.title])

    case "list_models":
      let session = try await modelTarget(arguments)
      let catalog = try await client.modelCatalog(server, session?.directory ?? start.draftDirectory)
      let current = (session == nil ? draftModel : pickedModel(for: session) ?? session?.model) ?? catalog.defaultModel?.ref
      let favorites = start.favoriteModelIDs
      var models = catalog.models
      if let query = arguments["query"] as? String {
        models = Self.matching(models, query)
      }
      // Favorites first, as the picker shows them; otherwise the order stays.
      models = models.filter { favorites.contains($0.id) } + models.filter { !favorites.contains($0.id) }
      let limit = min(arguments["limit"] as? Int ?? 20, 50)
      return Self.json([
        "session": session?.title ?? "new session draft",
        "matches": models.count,
        "models": models.prefix(limit).map { model in
          var row: [String: Any] = [
            "id": model.id, "name": model.name, "provider": model.providerID,
            "variants": ModelVariant.sorted(model.variants),
            "favorite": favorites.contains(model.id),
            "current": current.map(model.matches) ?? false,
          ]
          if let current, model.matches(current), let variant = current.variant { row["current_variant"] = variant }
          return row
        },
      ] as [String: Any])

    case "switch_model":
      let session = try await modelTarget(arguments)
      let catalog = try await client.modelCatalog(server, session?.directory ?? start.draftDirectory)
      let wanted = try Self.string(arguments, "model")
      guard let model = catalog.models.first(where: { $0.id == wanted })
        ?? catalog.models.first(where: { $0.id.caseInsensitiveCompare(wanted) == .orderedSame })
      else {
        throw OpenCodeClientError(message: "No model \(wanted); pass an id from list_models.")
      }
      let previous = session == nil ? draftModel : pickedModel(for: session) ?? session?.model
      let variant: String?
      if let requested = arguments["variant"] as? String, !requested.isEmpty {
        guard model.variants.contains(requested) else {
          let offered = ModelVariant.sorted(model.variants)
          throw OpenCodeClientError(message: offered.isEmpty
            ? "\(model.name) has no variants; omit variant."
            : "\(model.name) has no \(requested) variant; it offers \(offered.joined(separator: ", ")).")
        }
        variant = requested
      } else {
        // Keep the reasoning variant when the new model offers it too, as the picker does.
        variant = previous?.variant.flatMap { model.variants.contains($0) ? $0 : nil }
      }
      let ref = model.ref(variant: variant)
      if let session {
        try await client.switchModel(server, session.id, ref)
        pendingPicks[session.id] = nil
      } else {
        draftModel = ref
      }
      await effects.switchedModel(session?.id, ref)
      let label = model.name + (variant.map { " (\(ModelVariant.label($0)))" } ?? "")
      await effects.note(session.map { "Switched “\($0.title)” to \(label)." } ?? "Set the new session draft’s model to \(label).")
      return Self.json([
        "switched_to": model.name,
        "variant": variant ?? "default",
        "session": session?.title ?? "new session draft",
      ])

    default:
      throw OpenCodeClientError(message: "Unknown tool \(name)")
    }
  }

  /// The sessions to list and which of them run: a fresh snapshot (REST is
  /// authoritative), or the drawer's own list when the snapshot fails or, for
  /// search, when the drawer's is live. Never a location-scoped read.
  private func listed(
    _ board: VoiceSessionBoard?,
    on server: OpenCodeServer,
    preferBoard: Bool = false
  ) async throws(OpenCodeClientError) -> (sessions: [OpenCodeSession], running: Set<String>) {
    if preferBoard, let board, board.isLive { return (board.sessions, board.busyIDs) }
    do throws(OpenCodeClientError) {
      let snapshot = try await client.completeHomeSnapshot(server)
      let running = SessionActivity.ancestors(of: snapshot.activeSessionIDs, parents: snapshot.activeSessionParents ?? [:])
      return (snapshot.sessions, running)
    } catch {
      guard let board, board.isLive else { throw error }
      return (board.sessions, board.busyIDs)
    }
  }

  /// One server's drawer pins, in order, from every server's `persistenceID|sessionID` keys.
  static func pins(_ keys: [String], on server: OpenCodeServer) -> [String] {
    keys.compactMap { key in
      key.hasPrefix(server.persistenceID + "|") ? String(key.dropFirst(server.persistenceID.count + 1)) : nil
    }
  }

  /// Drawer order on `server`, with this request's own pins and unpins applied.
  private func pinOrder(_ board: VoiceSessionBoard?, on server: OpenCodeServer) -> [String] {
    guard server.persistenceID == start.server.persistenceID else {
      return Self.pins(start.pinnedSessionKeys, on: server)
    }
    var order = board?.pinnedIDs ?? (start.pinnedOrder.isEmpty ? start.pinned.sorted() : start.pinnedOrder)
    order.removeAll { pinChanges[$0] == false }
    for (id, pin) in pinChanges.sorted(by: { $0.key < $1.key }) where pin && !order.contains(id) { order.append(id) }
    return order
  }

  struct SessionStatus {
    var session: OpenCodeSession
    var working: Bool
    var unread: VoiceSessionBoard.Flag
    var needsInput: VoiceSessionBoard.Flag
    var pinOrder: Int?
    var onScreen: Bool
    /// Another server's, named so sessions on different servers can't be confused.
    var server: OpenCodeServer? = nil

    var json: [String: Any] {
      var row: [String: Any] = [
        "id": session.id, "title": session.title, "project": VoiceDelegatorWorkspace.folder(session.directory),
        "working": working,
        "unread": unread.json,
        "needs_input": needsInput.json,
        "pinned": pinOrder != nil,
        "on_screen": onScreen,
      ]
      if let pinOrder { row["pinned_order"] = pinOrder }
      return server.map { VoiceDelegatorWorkspace.tagged(row, $0) } ?? row
    }
  }

  private func status(
    _ session: OpenCodeSession, running: Bool, board: VoiceSessionBoard?, pins: [String], on server: OpenCodeServer
  ) -> SessionStatus {
    let elsewhere = server.persistenceID != start.server.persistenceID
    var needsInput: VoiceSessionBoard.Flag = board?.needsInput(session, running: running) ?? (running ? .unknown : .no)
    if start.viewingNeedsInput, !elsewhere, session.id == start.viewing?.id { needsInput = .yes }
    let unread: VoiceSessionBoard.Flag = board?.unread(session)
      ?? session.idleMilliseconds.map { VoiceSessionBoard.Flag($0 > (session.viewedMilliseconds ?? -1)) }
      ?? .unknown
    return SessionStatus(
      session: session,
      working: running,
      unread: unread,
      needsInput: needsInput,
      pinOrder: pins.firstIndex(of: session.id).map { $0 + 1 },
      onScreen: !elsewhere && session.id == viewing?.id,
      server: elsewhere ? server : nil
    )
  }

  private func open(_ session: OpenCodeSession) async {
    viewing = session
    await effects.open(session)
    await effects.note("Opened “\(session.title)” on the user’s screen.")
  }

  private struct SendOutcome: Sendable {
    var promptID: String
    var callLogAttached: Bool
  }

  /// A read or wait of an idle session: reports the reply it read and the
  /// prompts that reply answers, and returns the reply. With prompts this
  /// request sent there, those and the reply after the last of them (other
  /// tracked prompts in that session still speak). Otherwise the session's
  /// newest reply, covering every prompt the call tracks there when the
  /// delegator was also shown the recent messages (`read_session`), else
  /// only the prompts that reply answers (`wait_for_session`), so earlier
  /// ones with replies of their own still speak.
  @discardableResult
  private func reportAnswered(_ sessionID: String, items: [OpenCodeTranscriptItem], showedRecentMessages: Bool) async -> String? {
    let sent = prompts.filter { $0.sessionID == sessionID }.map(\.promptID)
    let reply: String?
    let promptIDs: [String]
    if sent.isEmpty {
      let tracked = start.watchedPromptIDs[sessionID] ?? []
      let newest = VoiceWorkClient.newestReply(in: items, tracked: tracked)
      reply = newest.reply
      promptIDs = showedRecentMessages ? tracked : tracked.filter(newest.promptIDs.contains)
    } else {
      answered.formUnion(sent)
      reply = VoiceWorkClient.replyAfterPrompt(in: items, afterPromptID: sent.last)
      promptIDs = sent
    }
    await effects.answered(sessionID, reply, promptIDs)
    return reply
  }

  /// The prompt a read or wait reports the reply to: the last one this
  /// request sent there, else nil, the session's newest prompt (typed ones
  /// and others this call didn't track included).
  private func latestPromptID(for sessionID: String) -> String? {
    prompts.last(where: { $0.sessionID == sessionID })?.promptID
  }

  /// A steer into a session blocked on a permission or question would wait
  /// behind it, and a steered "yes" never answers the request, so it isn't
  /// sent: the delegator gets the requests to answer or dismiss first. Every
  /// steer reads its one target's requests (Home's flags lag a request that
  /// just arrived); an unreadable session Home or the screen flags still
  /// holds the message. A global (MCP) form belongs to no session, so it
  /// never holds one.
  private func heldByRequest(_ session: OpenCodeSession, budget: RetryBudget) async -> String? {
    let board = start.board()
    var flag: VoiceSessionBoard.Flag = board.map { $0.needsInput(session, running: $0.isRunning(session.id)) } ?? .no
    if start.viewingNeedsInput, session.id == start.viewing?.id { flag = .yes }
    let pending = await budget.optional(start.latency.optional) { [client, server = start.server] () throws(OpenCodeClientError) in
      try await client.familyPendingRequests(server, [session.id], session.directory)
    }.map { OpenCodePendingRequests(permissions: $0.permissions, forms: $0.forms.filter { !$0.isGlobal }) }
    let waiting = pending.map { !$0.permissions.isEmpty || !$0.forms.isEmpty } ?? (flag == .yes)
    guard waiting else { return nil }
    voiceLog.notice("Delegator held a steer: \(pending.map { "\($0.permissions.count) permissions, \($0.forms.count) questions" } ?? "requests unread") pending")
    var result = pending.map { Self.requests($0, in: session) } ?? ["session": session.title]
    result["not_sent"] = true
    result["note"] = Self.heldNote(listed: pending != nil)
    return Self.json(result)
  }

  static func heldNote(listed: Bool) -> String {
    "This session is waiting on the request\(listed ? "" : " (list_requests shows it)") and would hold anything sent until it's resolved. A message never answers it. When the user approved, picked, or answered, that is the answer: answer_question with their option values, or reply_permission. If they answered only some of a question's fields, ask about the rest before answering. A request for more or other work isn't an answer: dismiss_question with a note in their words. A permission they want something else instead of: reply_permission reject with a note in their words. Otherwise ask them. Then send again."
  }

  /// A Voice message: the delegator's instruction, rendered in the session
  /// like any voice delegation. The instruction is already the voice side's
  /// written request, so it is what the message shows; the spoken
  /// acknowledgement stays in the transcript delta.
  @discardableResult
  private func send(
    _ instruction: String,
    to session: OpenCodeSession,
    delivery: OpenCodeDelivery,
    attachCallLog: Bool = false,
    attachments: [OpenCodeOutgoingAttachment] = [],
    appState: VoiceAppState? = nil,
    isNewSession: Bool = false,
    budget: RetryBudget
  ) async throws(OpenCodeClientError) -> SendOutcome {
    let fresh = !explained.contains(session.id)
    var files: [OpenCodeFileReference] = []
    var inlineCallLog: String?
    var callLogURL: String?
    var callLogAttached = false

    if attachCallLog, let log = start.callLogSnapshot() {
      let data = log.boundedJSON()
      let fileName = "voice-call-\(log.id.uuidString.lowercased()).json"
      let tempURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(fileName)")
      defer { try? FileManager.default.removeItem(at: tempURL) }
      var uploadedPath: String?
      if (try? data.write(to: tempURL, options: .atomic)) != nil {
        // Optional: past its deadline (or on any failure) the log goes
        // inline in the one prompt instead.
        let server = start.server
        let directory = session.directory
        uploadedPath = await budget.optional(start.latency.upload) { [client] () throws(OpenCodeClientError) in
          do {
            for try await event in client.uploadFile(server, directory, tempURL, fileName) {
              if case let .finished(path) = event { return path }
            }
          } catch {
            throw (error as? OpenCodeClientError) ?? OpenCodeClientError(message: error.localizedDescription)
          }
          throw OpenCodeClientError(message: "The upload ended without a file.")
        }
      }
      if let uploadedPath, !uploadedPath.isEmpty {
        files.append(OpenCodeFileReference(name: fileName, mime: "application/json", path: uploadedPath))
      } else {
        let inlineData = log.boundedJSON(maxBytes: 16_000)
        if let inlineText = String(data: inlineData, encoding: .utf8), !inlineText.isEmpty {
          inlineCallLog = inlineText
        }
      }
      callLogAttached = !files.isEmpty || inlineCallLog != nil
#if !APP_STORE
      if callLogAttached, DeveloperMode.isEnabled,
         await RetryBudget.bounded(min(start.latency.upload, budget.remaining), { await DeveloperMode.upload(log) }) == true {
        let owner = await MainActor.run { DeveloperMode.owner() }
        callLogURL = DeveloperMode.base.appending(path: "c/\(owner)/\(log.id.uuidString)").absoluteString
      }
#endif
    }

    let text = VoiceHandoff.format(
      instruction: instruction,
      transcriptDelta: start.transcriptDelta,
      context: "Session \"\(session.title)\" in project \"\(Self.folder(session.directory))\".",
      framing: nil,
      header: fresh ? .full : .continued,
      callLogAttached: callLogAttached,
      callLogURL: callLogURL,
      inlineCallLog: inlineCallLog,
      appState: appState,
      screenshotAttached: attachments.contains { $0.mime.hasPrefix("image/") },
      appLogAttached: attachments.contains { $0.name == VoiceAppLog.fileName }
    )
    // Like a typed send: the session's waiting pick goes just before the
    // prompt, within the tool's budget, and a refused one sends nothing. A
    // queued message leaves it waiting, as a typed queued send does: it
    // mustn't switch the run it waits behind.
    let server = start.server
    let pick = delivery == .queue && !isNewSession ? nil : pendingPicks[session.id]
    if let pick {
      try await budget.required { () throws(OpenCodeClientError) in try await switchPendingPick(pick, in: session.id) }
    }
    if delivery == .steer, !isNewSession { await client.moveToBackgroundBeforeSteer(server, session.id) }
    // One ID for every attempt, read back if its sending ends in doubt.
    let promptID = try await budget.required { () throws(OpenCodeClientError) in
      try await client.sendPromptConfirming(server, session.id, text, delivery, files: files, attachments: attachments, readBack: start.latency.optional)
    }
    // The pick waits until a prompt that carried it was taken.
    if let pick {
      pendingPicks[session.id] = nil
      await effects.appliedPick(session.id, pick)
    }
    await effects.sent(session.id, SessionFeature.PendingPrompt(
      messageID: promptID,
      text: text,
      attachments: attachments,
      files: files.map(ComposerFileAttachment.init(uploaded:)),
      delivery: delivery,
      requestEpoch: 0
    ))
    if fresh {
      explained.insert(session.id)
      await effects.explained(session.id)
    }
    let sent = VoiceDelegator.SentPrompt(
      sessionID: session.id,
      title: session.title,
      promptID: promptID,
      topic: VoiceWorkClient.excerpt(instruction, limit: 90)
    )
    prompts.append(sent)
    await effects.tracked(sent)
    await effects.note("\(delivery == .queue ? "Queued for" : "Sent to") “\(session.title)”: \(instruction)")
    return SendOutcome(promptID: promptID, callLogAttached: callLogAttached)
  }

  private func target(
    _ arguments: [String: Any], on server: OpenCodeServer? = nil
  ) async throws(OpenCodeClientError) -> OpenCodeSession {
    let server = server ?? start.server
    if let id = arguments["session_id"] as? String, !id.isEmpty {
      return try await client.getSession(server, id)
    }
    guard server.persistenceID == start.server.persistenceID else {
      throw OpenCodeClientError(message: "Pass session_id for a session on \(server.friendlyName).")
    }
    guard let viewing else {
      throw OpenCodeClientError(message: "The user is on a new session draft in \(Self.folder(start.draftDirectory)); use create_session or pass session_id.")
    }
    return viewing
  }

  /// Tools that may look at another saved server: they only read.
  static let crossServerTools: Set<String> = [
    "list_servers", "list_sessions", "search_sessions", "read_session", "wait_for_session", "list_requests", "list_projects",
  ]

  /// This call's server and the user's other saved ones, each once.
  private var savedServers: [OpenCodeServer] {
    var seen: Set<String> = []
    return ([start.server] + start.servers).filter { seen.insert($0.persistenceID).inserted }
  }

  /// The server a tool acts on: `server_id` from list_servers, or a saved
  /// server's name; this call's by default. Never an address the model makes up.
  private func server(_ arguments: [String: Any]) throws(OpenCodeClientError) -> OpenCodeServer {
    guard let requested = (arguments["server_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !requested.isEmpty
    else { return start.server }
    if let saved = savedServers.first(where: { Self.serverID($0) == requested }) { return saved }
    let named = savedServers.filter { $0.friendlyName.localizedCaseInsensitiveCompare(requested) == .orderedSame }
    if named.count == 1 { return named[0] }
    throw OpenCodeClientError(message: "No saved server “\(requested)”; pass a server_id from list_servers.")
  }

  /// A short, stable name for a saved server that carries none of its addresses or credentials.
  static func serverID(_ server: OpenCodeServer) -> String {
    "srv_" + SHA256.hash(data: Data(server.persistenceID.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
  }

  /// A result from another server, named so it's never taken for this call's.
  static func tagged(_ row: [String: Any], _ server: OpenCodeServer) -> [String: Any] {
    row.merging(["server_id": serverID(server), "server": server.friendlyName]) { current, _ in current }
  }

  /// The model a session this request creates starts with, as a typed new
  /// session's: the draft's on a draft, otherwise the configured, last picked
  /// or last session's model (`OpenCodeModelCatalog.newSessionModel`), or nil
  /// to leave it to the server.
  /// `chosen` for the draft's, which the user sees on its model button, so
  /// it must be applied; the default only adds a remembered level, read briefly.
  private func newSessionModel(in directory: String, _ budget: RetryBudget) async -> (ref: OpenCodeModelRef, chosen: Bool)? {
    if viewing == nil, let draftModel { return (draftModel, true) }
    let server = start.server
    let catalog = await budget.optional(start.latency.optional) { [client] () throws(OpenCodeClientError) in
      try await client.modelCatalog(server, directory)
    }
    return catalog?.newSessionModel(
      levels: start.modelVariants, recents: start.recentModelIDs, lastSession: start.board()?.sessions.lastUsedModel
    ).map { (ref: $0, chosen: false) }
  }

  /// The model the viewed session's screen picked and hasn't sent yet.
  private func pickedModel(for session: OpenCodeSession?) -> OpenCodeModelRef? {
    session.flatMap { pendingPicks[$0.id] }
  }

  private func switchPendingPick(_ pick: OpenCodeModelRef, in sessionID: String) async throws(OpenCodeClientError) {
    do throws(OpenCodeClientError) {
      try await client.switchModel(start.server, sessionID, pick)
    } catch {
      var error = error
      error.message = "Couldn’t switch model: \(error.message)"
      throw error
    }
  }

  /// The session whose model the request means, read fresh for its current
  /// model, or nil for the draft on screen.
  private func modelTarget(_ arguments: [String: Any]) async throws(OpenCodeClientError) -> OpenCodeSession? {
    let id = (arguments["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? viewing?.id
    guard let id else { return nil }
    return try await client.getSession(start.server, id)
  }

  /// Models matching a spoken query, most words matched first: each word
  /// matches the start of a word in the name, provider, or catalog key, so
  /// "opus", "gpt 5.5", and "anthropic sonnet" all find theirs.
  static func matching(_ models: [OpenCodeModel], _ query: String) -> [OpenCodeModel] {
    let terms = words(query)
    guard !terms.isEmpty else { return models }
    return models.enumerated()
      .compactMap { index, model -> (index: Int, hits: Int, model: OpenCodeModel)? in
        let haystack = words("\(model.name) \(model.id)")
        let hits = terms.filter { term in haystack.contains { $0.hasPrefix(term) } }.count
        return hits > 0 ? (index, hits, model) : nil
      }
      .sorted { $0.hits != $1.hits ? $0.hits > $1.hits : $0.index < $1.index }
      .map(\.model)
  }

  /// Lowercased words, keeping a version's dots ("5.5"), so "gpt 5.5"
  /// doesn't also match GPT-5.4 through a lone "5".
  private static func words(_ text: String) -> [String] {
    text.lowercased()
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." })
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
      .filter { !$0.isEmpty }
  }

  /// How the request describes where the user is.
  static func viewingText(
    session: OpenCodeSession?,
    isSessionRunning: Bool,
    needsInput: Bool,
    draftDirectory: String
  ) -> String {
    let activeIDs: Set<String> = if let session, isSessionRunning { [session.id] } else { [] }
    return ReplyWatch(activeSessionIDs: activeIDs).statusSummary(
      viewing: session,
      needsInput: needsInput,
      draftDirectory: draftDirectory
    )
  }

  enum WaitEnd: Equatable, Sendable { case idle, notIdle, userSpoke }

  /// Told to the delegator when the user's words ended its wait.
  static let userSpokeNote = "The user started talking while you waited, so the wait ended. Answer now in a few words: the work is still going and its reply is spoken when it lands. Don't wait again in this request."

  private static func waitEnd(
    within limit: Duration,
    userSpoke: @escaping @Sendable () async -> Void,
    _ wait: @escaping @Sendable () async throws(OpenCodeClientError) -> Void
  ) async -> WaitEnd {
    await withTaskGroup(of: WaitEnd?.self) { group in
      group.addTask { (try? await wait()) != nil ? .idle : .notIdle }
      group.addTask { try? await Task.sleep(for: limit); return .notIdle }
      group.addTask { await userSpoke(); return Task.isCancelled ? nil : .userSpoke }
      var end = WaitEnd.notIdle
      while let next = await group.next() {
        guard let next else { continue }
        end = next
        break
      }
      group.cancelAll()
      return end
    }
  }

  private static func string(_ arguments: [String: Any], _ key: String) throws(OpenCodeClientError) -> String {
    guard let value = arguments[key] as? String, !value.isEmpty else {
      throw OpenCodeClientError(message: "Missing \(key).")
    }
    return value
  }

  /// An optional `note` argument, trimmed; nil when empty.
  private static func note(_ arguments: [String: Any]) -> String? {
    guard let note = (arguments["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { return nil }
    return note
  }

  static func requests(_ pending: OpenCodePendingRequests, in session: OpenCodeSession) -> [String: Any] {
    [
      "session": session.title,
      "permissions": pending.permissions.map { ["request_id": $0.id, "action": $0.action, "resources": $0.resources] as [String: Any] },
      "questions": pending.forms.map { form in
        [
          "form_id": form.id,
          "title": form.title,
          "fields": form.fields.map { field in
            var item: [String: Any] = ["key": field.key, "type": field.type.rawValue]
            if let title = field.title { item["title"] = title }
            if let description = field.description { item["description"] = description }
            if let options = field.options { item["options"] = options.map { ["value": $0.value, "label": $0.label] } }
            if field.required == true { item["required"] = true }
            return item
          },
        ] as [String: Any]
      },
    ]
  }

  static func folder(_ directory: String) -> String {
    URL(fileURLWithPath: directory).lastPathComponent
  }

  /// A prompt whose sending ended in doubt may still arrive: the delegator
  /// hears that, with its ID, so it checks before sending it again.
  static func addUnconfirmed(_ error: OpenCodeClientError, to result: inout [String: Any], key: String = "error") {
    guard let id = error.unconfirmedPromptID else { return }
    result[key] = error.message + " Check with read_session before sending it again."
    result["may_have_arrived"] = true
    result["message_id"] = id
  }

  static func json(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }
}
