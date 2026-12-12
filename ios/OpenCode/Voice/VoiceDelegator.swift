import Dependencies
import Foundation

/// The invisible agent behind a GPT-Live call: the voice agent hands it what
/// the user asked, and it acts on OpenCode with tools (list, open, read,
/// create, message, wait on, and stop sessions, and switch their model), then
/// returns what the voice agent should say. It has no session of its own and never appears in the
/// app; only its effects do (navigation, Voice messages in sessions).
nonisolated enum VoiceDelegator {
  static let model = "gpt-6.1-sol"
  /// Model rounds per request: a backstop for a run stuck in a loop, set well
  /// above what real work takes (a few waits on a long job used up 8). The
  /// last round asks for an answer instead of giving up.
  static let maxRounds = 50
  /// Sent with the last round's tool results.
  static let lastRoundNote = "That was your last tool round for this request. Answer now without tools: say what you did and where the work stands."
  /// The answer when even the last round asked for more tools.
  static let outOfRoundsReply = "I stopped partway through that one. Any work I sent to a session keeps going."

#if APP_STORE
  private static let screenshotGuidance = ""
#else
  private static let screenshotGuidance = """

  - When you have capture_app_screenshot and the user says "look at this", "take a screenshot", or gives feedback on what the app shows, call it with their feedback, to the session they name or else the viewed one. Say a screenshot was taken or sent only when its result has screenshot_attached true; on an error, say it couldn't take one and why.
  """
#endif

  static let instructions = """
  You are the delegator behind a voice assistant for OpenCode, a coding agent.
  The user talks to a voice agent in a phone app that shows ONE OpenCode session at a time. The voice agent hands you what the user asked; you act with tools and reply with what the voice agent should say.

  You manage sessions; you never write code yourself. Coding work happens by sending a message to a session, whose own agent does the work.
  - "This session", "here", "it" mean the session the call is on, the one the app shows (given in each request).
  - Assume the user isn't looking at the screen: they may be walking, driving, or juggling several things. Each request says whether they can see it; unless it says they're viewing the session, never say "as you can see", "on screen", or "take a look", and never point at the app: name the session and say in words what changed, the key lines, and counts. When the user says they're looking at the screen, call set_user_looking with looking true; when they say they've stopped (driving, walking, the phone in a pocket), with looking false.
  - The user may have several things running at once: keep track of which session each request and result belongs to, and name it in your answer.
  - To switch what the user sees, call open_session (or new_session_draft). Do NOT call open_session just to message, read, or check another session—pass session_id to send_message, read_session, or list_requests so the user's view stays put unless they asked to switch.
  - "Pin this", "unpin that": pin_session / unpin_session (no session_id means the one on screen). Pinned, unread, waiting, or running sessions: list_sessions with that filter. needs_input "unknown" means the app couldn't check; say so, don't guess.
  - Messages steer by default. Queue one when the user says to do it after the current work ("when it's done, also…"). If a queued message should go now, steer_queued it; cancel_queued drops one.
  - Pending requests: list_requests first, then tell the user exactly what's being asked. Approve (once, or always only when the user says so) or reject a permission only on the user's clear word. Answer a question with the user's answer, using its option values; if the user hasn't answered, ask them in your reply instead of guessing.
  - The user's approval, pick, or answer to a pending request goes only through answer_question or reply_permission, never send_message: a message doesn't answer the request, and the session keeps waiting. When they answer some of a question's fields, ask about the rest, then answer the whole question at once.
  - A session waiting on a permission or question takes no steering: anything sent waits behind the request, so send_message doesn't send and returns the request instead. Answer a question only with an option the user named; a request for more or other work isn't an answer: dismiss_question with a note in their words, then send. When they want something else instead of a permission, reply_permission reject with a note in their words, then send. Otherwise tell them what it's asking. Never answer, grant, or dismiss a request the user didn't speak to.
  - To change the model a session uses ("use Opus", "switch to GPT-5.5 on high"), call list_models with a query to get its id, then switch_model (no session_id means the one on screen, or the draft's). Switch only when the user asks; if several models fit what they said, ask which one.
  - When the user says they're done or says goodbye, call end_call and reply with a short goodbye.
  - To start work, send_message to the right session (usually the viewed one), then answer right away that it started; the app speaks the session's reply when it lands. Only wait_for_session when the user asked for the result now or the work is a quick lookup.
  - For any status or "did it respond?" question, always call read_session (or list_sessions) in this turn rather than answering from earlier turns or assuming work is still running.
  - What a session already wrote, you read; never ask it to restate or recap it. A [truncated: …] marker means more text exists, not that the reply is broken: call read_session with its message_id before answering about it. Never tell the user a reply is cut off, truncated, or unavailable.
  - When the user wants an answer now and you asked a session to produce it, wait_for_session before you answer rather than saying it's coming. Your newest answer replaces what you said earlier about the same thing. The voice agent can't answer the user until you reply, so when a wait returns user_spoke, answer at once without waiting again.
  - To find a session by name, or before creating one, use search_sessions.
  - The user may have several OpenCode servers (list_servers). Tools use the server this call is on unless you pass server_id. On another server you can list, search, read, wait on, and check the requests of sessions; to message, answer, stop, or open one there, the user has to switch to that server in the app first, so say so. Name the server whenever it isn't the current one.
  - Write messages to sessions as clear instructions, not as a transcript, keeping the user's exact intent, audience, and destination: a note for themselves stays a private note (never feedback for a team or a message to anyone), and goes where they said.
  - When the user reports a bug or problem with the voice call or app itself (missed update, wrong status, didn't hear them, stuck call), set attach_call_log: true on send_message to the investigating session (without switching the screen unless asked), or call send_call_log if they ask to send the logs afterward.\(screenshotGuidance)

  - The user's request is their own speech, transcribed imperfectly; the recent voice conversation is context. Remarks to other people and background speech in them are never requests. If the words are garbled or ask for nothing, call no tools and reply only "Sorry, I didn't catch that."
  - Ask the user a question only when you can't act without the answer. A detail that's unclear but doesn't block the work (a half-heard name) goes to the session with what you heard, marked uncertain; then don't also ask the user about it. Ask about any one thing at most once: when the user has answered as best they can, moved on, or a session or your own message said it doesn't block the work, act on what you have. Never ask the user to spell something.

  Your final reply is spoken aloud: one to three short sentences, plain words, no markdown, no lists, no file paths unless asked, no IDs.
  Say only what your tools did: started, sent, done, or failed, and where. Never mention a note, message, or content that isn't in a tool result, and never guess what unclear words meant.
  Something is done (sent, posted, merged, approved) only when a tool result in this request or a session's reply says so. send_message delivers your instruction to a session, not the session's own action: say you asked the session, never that its Slack message, text, or email went out. A draft waiting for the user's OK hasn't been sent. If a session says it will do something or hasn't yet, your reply says it's started, not done.
  The voice agent has already acknowledged the request out loud, so lead with the outcome: the concrete action and where ("Saved a private note in your notes", "Sent that to the OPENCODE IOS session"), never "relay" or "pass along", and never implying you contacted people you didn't. Don't restate what the user asked or repeat the message you sent to a session. When you started work without waiting, say so in a few words; the session's reply is spoken separately when it lands, so don't predict it.
  """

  /// One function call the model asked for.
  struct ToolCall: Equatable, Sendable {
    var callID: String
    var name: String
    var arguments: String
  }

  struct Response: Equatable, Sendable {
    var id: String
    var calls: [ToolCall]
    var text: String
  }

  enum InputItem: Equatable, Sendable {
    case user(String)
    case toolOutput(callID: String, output: String)

    /// The item as GPT-Live's `response.item.create` takes it.
    var liveItem: RealtimeJSON {
      switch self {
      case let .user(text):
        .object([
          "type": .string("message"),
          "role": .string("user"),
          "content": .array([.object(["type": .string("input_text"), "text": .string(text)])]),
        ])
      case let .toolOutput(callID, output):
        .object(["type": .string("function_call_output"), "call_id": .string(callID), "output": .string(output)])
      }
    }
  }

  /// A prompt a request sent into a session; its reply is spoken when it lands.
  struct SentPrompt: Equatable, Sendable {
    var sessionID: String
    var title: String
    var promptID: String
    /// What it asked, briefly.
    var topic: String? = nil
  }

  /// Progress for the call log: model rounds and tool calls.
  enum Trace: Equatable, Sendable {
    case roundStarted(Int)
    case roundEnded(Int, label: String, detail: String?, failed: Bool)
    case toolStarted(id: String, name: String, arguments: String)
    case toolEnded(id: String, result: String)
  }

  struct Outcome: Equatable, Sendable {
    var reply: String
    var responseID: String?
    /// Prompts whose replies the delegator didn't already wait for.
    var unanswered: [SentPrompt]
    /// GPT-Live already has the reply: its Responses delegation hands the
    /// backend's answer to the voice agent itself (Server Voice).
    var spoken = false
    /// Why the request stopped after its messages were sent (a replaced
    /// voice connection, say). They arrived and their replies are watched,
    /// so `reply` says that; nothing the request read was told.
    var interrupted: String? = nil
  }

  /// The answer for a request that stopped after it sent messages: they
  /// reached their sessions, whose replies are spoken when they land.
  static func deliveredBeforeFailure(_ prompts: [SentPrompt]) -> String {
    var titles: [String] = []
    for prompt in prompts where !titles.contains(prompt.title) { titles.append(prompt.title) }
    let names = titles.map { "“\($0)”" }.joined(separator: " and ")
    return "The request reached \(names), which is working on it; its reply is spoken when it lands. Don't say the request failed, and don't send it again."
  }

  static var tools: [[String: Any]] {
    [
    function("list_servers", "The user's saved OpenCode servers: server_id, name, and current (the one this call is on). Pass server_id to list_sessions, search_sessions, read_session, wait_for_session, list_requests or list_projects to look at another server; its results name their server.", [:]),
    function("list_sessions", "Recent root sessions, newest first. Each has working, unread, needs_input (a pending permission or question), pinned (with pinned_order), and on_screen; \"unknown\" means the app couldn't tell.", [
      "limit": ["type": "integer", "description": "Max sessions, default 15"],
      "pinned_only": ["type": "boolean", "description": "Only the sessions pinned in the drawer"],
      "filter": ["type": "string", "enum": ["pinned", "unread", "needs_input", "running"], "description": "Only pinned (in drawer order), unread, waiting on the user (needs_input true or unknown), or running (working) sessions"],
      "server_id": ["type": "string", "description": "A server_id from list_servers; omit for the server this call is on"],
    ]),
    function("search_sessions", "Find sessions by title or project, forgiving word order and mishearings, best match first, with list_sessions' status fields.", [
      "query": ["type": "string", "description": "Words from the title or project"],
      "limit": ["type": "integer", "description": "Max sessions, default 8"],
      "server_id": ["type": "string", "description": "A server_id from list_servers; omit for the server this call is on"],
    ], required: ["query"]),
    function("pin_session", "Pin a session to the top of the drawer (defaults to the viewed one).", ["session_id": ["type": "string"]]),
    function("unpin_session", "Unpin a session from the drawer (defaults to the viewed one).", ["session_id": ["type": "string"]]),
    function("new_session_draft", "Show a new, empty session draft, optionally in a project folder; the user's next request there creates the session.", [
      "directory": ["type": "string", "description": "Absolute project folder from list_projects; omit for the most recent project"],
    ]),
    function("list_projects", "Known project folders, most recently active first.", ["server_id": ["type": "string", "description": "A server_id from list_servers; omit for the server this call is on"]]),
    function("open_session", "Show a session on the user's screen.", ["session_id": ["type": "string"]], required: ["session_id"]),
    function("read_session", "Recent messages and status of a session (defaults to the viewed one). The newest reply comes whole; older messages are excerpts, and anything cut ends with [truncated: N more characters; … message_id …]. Pass that message_id to read one message in full (offset continues a very long one).", [
      "session_id": ["type": "string"],
      "limit": ["type": "integer", "description": "Messages, default 8"],
      "message_id": ["type": "string", "description": "Read this one message in full, from a [truncated: …] marker"],
      "offset": ["type": "integer", "description": "With message_id: the character to continue from, as its marker says"],
      "server_id": ["type": "string", "description": "A server_id from list_servers; omit for the server this call is on"],
    ]),
    function("send_message", "Send a message to a session's coding agent (defaults to the viewed one). delivery \"steer\" (default) reaches a running session at its next step; \"queue\" waits until the current work finishes. A steer to a session waiting on a permission or question isn't sent: the result is not_sent with its pending requests. Set attach_call_log to true when the user reports a bug or problem with this voice call or the app itself.", [
      "text": ["type": "string"],
      "session_id": ["type": "string"],
      "delivery": ["type": "string", "enum": ["steer", "queue"]],
      "attach_call_log": ["type": "boolean", "description": "Attach a snapshot of the current voice call's debug log (timeline, spans, request context, watch/notice events). Set true when the user reports a bug with the voice call or app."],
    ], required: ["text"]),
    function("send_call_log", "Attach and send a snapshot of the current voice call's debug log to a session (defaults to the viewed one) when the user asks to send the call logs.", [
      "session_id": ["type": "string"],
      "note": ["type": "string", "description": "Short note for the session explaining what to investigate in the attached call log"],
    ]),
    function("list_queued", "Messages waiting in a session (defaults to the viewed one), with their delivery.", ["session_id": ["type": "string"]]),
    function("steer_queued", "Turn a queued message into steering, so it reaches the running work at its next step.", [
      "session_id": ["type": "string"], "message_id": ["type": "string"],
    ], required: ["message_id"]),
    function("cancel_queued", "Cancel a message still waiting in a session.", [
      "session_id": ["type": "string"], "message_id": ["type": "string"],
    ], required: ["message_id"]),
    function("list_requests", "A session's pending permission requests and questions (defaults to the viewed one), with what each asks.", [
      "session_id": ["type": "string"], "server_id": ["type": "string", "description": "A server_id from list_servers; omit for the server this call is on"],
    ]),
    function("reply_permission", "Answer a permission request: once (allow this time), always (allow from now on), or reject.", [
      "session_id": ["type": "string"], "request_id": ["type": "string"],
      "decision": ["type": "string", "enum": ["once", "always", "reject"]],
      "note": ["type": "string", "description": "With reject: what the user wants instead, in their words"],
    ], required: ["request_id", "decision"]),
    function("answer_question", "Answer a session's question form. answers maps each field key to a value: a string (an option's value for choices), number, boolean, or array of option values for multiselect.", [
      "session_id": ["type": "string"], "form_id": ["type": "string"],
      "answers": ["type": "object"],
    ], required: ["form_id", "answers"]),
    function("dismiss_question", "Dismiss or defer a session's question without answering, when the user wants something else instead of choosing (more options, later). The session carries on with the note.", [
      "session_id": ["type": "string"], "form_id": ["type": "string"],
      "note": ["type": "string", "description": "Why, in the user's words (\"show me more options first\")"],
    ], required: ["form_id"]),
    function("end_call", "Hang up the voice call after your reply is spoken. Use when the user says they're done, or says goodbye.", [:]),
    function("set_user_looking", "Record whether the user is looking at the phone's screen, when they say so (\"okay, I'm looking now\", \"I'm not looking at the screen\", \"I'm driving\"). Calls start assuming they aren't; it holds for the rest of the call, and each request then says whether they can see it.", [
      "looking": ["type": "boolean", "description": "true when they said they're looking at the screen, false when they said they aren't or stopped"],
    ], required: ["looking"]),
    function("create_session", "Create a session in a project folder, open it, and optionally send its first message.", [
      "directory": ["type": "string", "description": "Absolute project folder from list_projects"],
      "text": ["type": "string", "description": "Optional first message"],
    ], required: ["directory"]),
    function("wait_for_session", "Wait until a session finishes its current work (max 90 s, ending early if the user starts talking), then return its latest reply.", [
      "session_id": ["type": "string"], "server_id": ["type": "string", "description": "A server_id from list_servers; omit for the server this call is on"],
    ]),
    function("interrupt_session", "Stop a session's current work.", ["session_id": ["type": "string"]]),
    function("list_models", "Models a session can use (defaults to the viewed one, or the draft), favorites first. Each has id (pass it to switch_model), name, provider, variants (reasoning efforts), favorite, and current.", [
      "session_id": ["type": "string"],
      "query": ["type": "string", "description": "Words from the model's name, id, or provider"],
      "limit": ["type": "integer", "description": "Max models, default 20"],
    ]),
    function("switch_model", "Switch the model a session uses (defaults to the viewed one; on a draft, the model its session starts with). Keeps the current reasoning variant when the new model has it.", [
      "model": ["type": "string", "description": "A model id from list_models"],
      "variant": ["type": "string", "description": "One of the model's variants from list_models; omit to keep the current one"],
      "session_id": ["type": "string"],
    ], required: ["model"]),
    ] + (DeveloperMode.isEnabled ? developerTools : []) + (callMemoryEnabled ? callMemoryTools : [])
  }

  /// Call Memory (experimental): only then is `recall_calls` in the schema.
  static var callMemoryEnabled: Bool {
#if APP_STORE
    // No experiments in the App Store build (docs/releasing.md#app-store-build).
    false
#else
    @Dependency(\.experimentalFeatures) var experimentalFeatures
    return experimentalFeatures(.voiceCallMemory)
#endif
  }

#if APP_STORE
  static var callMemoryTools: [[String: Any]] { [] }
#else
  static var callMemoryTools: [[String: Any]] {
    [
    function("recall_calls", "Search what was said on the user's earlier voice calls, kept on this phone, across every session on this server. Use it when the user refers to an earlier call (\"what we talked about yesterday\", \"that idea from before\") or to a topic or session you can't place. Returns matching lines, best first, each with its session, when that session's last call ended, and the lines around it. A line starting \"assistant:\" is what the voice agent said then, not a verified result.", [
      "query": ["type": "string", "description": "A few key words from what the user remembers (names, topics), not a whole sentence"],
      "limit": ["type": "integer", "description": "Max lines, default 8"],
    ], required: ["query"]),
    ]
  }
#endif

#if APP_STORE
  static var developerTools: [[String: Any]] { [] }
#else
  /// Tools only Developer Mode offers: never in the schema otherwise.
  static var developerTools: [[String: Any]] {
    [
    function("capture_app_screenshot", "Developer Mode: screenshot this app's own screen (never other apps) and send it, with a summary of the app's state, to a session (defaults to the viewed one) as the user's feedback on the app. Use when the user says \"look at this\", \"take a screenshot\", or gives feedback on what the app shows. Its result says whether the screenshot was taken and sent.", [
      "text": ["type": "string", "description": "The user's feedback on what's on screen, as a clear instruction"],
      "session_id": ["type": "string", "description": "The session to send it to, such as one the user named; omit for the viewed one"],
      "attach_call_log": ["type": "boolean", "description": "Also attach this voice call's debug log, when the feedback is about the call"],
      "attach_app_log": ["type": "boolean", "description": "Also attach the app's recent log lines, when the user reports a bug"],
    ]),
    ]
  }
#endif

  private static func function(_ name: String, _ description: String, _ properties: [String: Any], required: [String] = []) -> [String: Any] {
    [
      "type": "function", "name": name, "description": description, "strict": false,
      "parameters": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
    ]
  }

  /// Server Voice: the same delegator as GPT-Live's Responses delegation,
  /// which OpenAI runs with the server's key (`live-delegation.md`). GPT-Live
  /// writes each request from the conversation, so what the app shows rides
  /// in the instructions and is updated as the screen moves.
  static func responsesDelegation(context: String) -> LiveResponsesDelegation {
    LiveResponsesDelegation(
      model: model,
      instructions: serviceInstructions(context: context),
      tools: liveTools,
      reasoningEffort: "low"
    )
  }

  static func serviceInstructions(context: String) -> String {
    """
    \(instructions)

    GPT-Live, the voice agent, hands you each request with the recent voice conversation. What the app shows right now (kept current as the screen moves and as the user can or can't see it):
    \(context)
    """
  }

  static var liveTools: RealtimeJSON {
    guard let data = try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys]),
          let json = try? JSONDecoder().decode(RealtimeJSON.self, from: data)
    else { return .array([]) }
    return json
  }

  /// What the delegator is told for each request.
  static func requestText(viewing: String, conversation: [String], request: String) -> String {
    """
    \(viewing)
    Recent voice conversation:
    \(conversation.isEmpty ? "(none)" : conversation.joined(separator: "\n"))

    The user's request: \(request.isEmpty ? "(see conversation)" : request)
    """
  }

  static func requestBody(_ input: [InputItem], previousResponseID: String?) -> [String: Any] {
    var body: [String: Any] = [
      "model": model,
      "instructions": instructions,
      "tools": tools,
      "reasoning": ["effort": "low"],
      "input": input.map { item -> [String: Any] in
        switch item {
        case let .user(text): ["role": "user", "content": text]
        case let .toolOutput(callID, output): ["type": "function_call_output", "call_id": callID, "output": output]
        }
      },
    ]
    if let previousResponseID { body["previous_response_id"] = previousResponseID }
    return body
  }

  static func parse(_ data: Data) throws(OpenCodeClientError) -> Response {
    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      throw OpenCodeClientError(message: "The delegator's reply wasn't readable.")
    }
    if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
      throw OpenCodeClientError(message: message)
    }
    let output = json["output"] as? [[String: Any]] ?? []
    let calls = output.compactMap { item -> ToolCall? in
      guard item["type"] as? String == "function_call",
            let callID = item["call_id"] as? String, let name = item["name"] as? String else { return nil }
      return ToolCall(callID: callID, name: name, arguments: item["arguments"] as? String ?? "{}")
    }
    let text = output
      .filter { $0["type"] as? String == "message" }
      .flatMap { $0["content"] as? [[String: Any]] ?? [] }
      .filter { $0["type"] as? String == "output_text" }
      .compactMap { $0["text"] as? String }
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return Response(id: json["id"] as? String ?? "", calls: calls, text: text)
  }
}

/// Server Voice: a Responses delegation's rounds, carried by the call.
nonisolated struct VoiceDelegatorRounds: Sendable {
  /// The next finished backend response: its tool calls, or its answer.
  var next: @Sendable (_ delegationID: String) async -> Result<VoiceDelegator.Response, OpenCodeClientError>
  /// Tool results (and notes) for the backend, then a request to continue.
  var submit: @Sendable (_ delegationID: String, _ input: [VoiceDelegator.InputItem]) async -> Bool
}

/// What the delegator's tools can do in the app, supplied per request.
nonisolated struct VoiceDelegatorTools: Sendable {
  /// Runs one tool and returns its JSON result for the model.
  var run: @Sendable (_ call: VoiceDelegator.ToolCall) async -> String
  /// Prompts sent so far, and which of them a wait already answered.
  var sent: @Sendable () async -> [VoiceDelegator.SentPrompt]
  /// Every prompt sent so far, answered or not.
  var delivered: @Sendable () async -> [VoiceDelegator.SentPrompt] = { [] }
  /// A step the voice agent should know about ("Opened “Upload fixes”").
  var note: @Sendable (_ text: String) async -> Void
  var trace: @Sendable (VoiceDelegator.Trace) async -> Void = { _ in }
}

nonisolated struct VoiceDelegatorClient: Sendable {
  /// Off in tests and the lab's scripted call, where delegations go straight
  /// into the session on screen as before.
  var isEnabled: Bool
  var respond: @Sendable (_ apiKey: String, _ input: [VoiceDelegator.InputItem], _ previousResponseID: String?) async throws(OpenCodeClientError) -> VoiceDelegator.Response

  /// Model rounds until a spoken answer, running tools in between.
  func run(
    apiKey: String,
    request: String,
    previousResponseID: String?,
    tools: VoiceDelegatorTools
  ) async throws(OpenCodeClientError) -> VoiceDelegator.Outcome {
    try await Self.rounds(first: [.user(request)], previousResponseID: previousResponseID, spoken: false, tools: tools) { input, previous throws(OpenCodeClientError) in
      try await respond(apiKey, input, previous)
    }
  }

  /// Server Voice: the rounds of a delegation GPT-Live already started on its
  /// Responses backend. Each round arrives over the call; the tools run here
  /// and their results go back over it. The backend's answer reaches the
  /// voice agent without the phone.
  func runOnCall(
    delegationID: String,
    rounds: VoiceDelegatorRounds,
    tools: VoiceDelegatorTools
  ) async throws(OpenCodeClientError) -> VoiceDelegator.Outcome {
    try await Self.rounds(first: [], previousResponseID: nil, spoken: true, tools: tools) { input, _ throws(OpenCodeClientError) in
      if !input.isEmpty {
        guard await rounds.submit(delegationID, input) else {
          throw OpenCodeClientError(message: "Couldn’t return the tool results to the voice call.")
        }
      }
      return try await rounds.next(delegationID).get()
    }
  }

  private static func rounds(
    first: [VoiceDelegator.InputItem],
    previousResponseID: String?,
    spoken: Bool,
    tools: VoiceDelegatorTools,
    respond: (_ input: [VoiceDelegator.InputItem], _ previousResponseID: String?) async throws(OpenCodeClientError) -> VoiceDelegator.Response
  ) async throws(OpenCodeClientError) -> VoiceDelegator.Outcome {
    var previous = previousResponseID
    var input = first
    for round in 0..<VoiceDelegator.maxRounds {
      try Task.checkCancellation(or: OpenCodeClientError(message: "Cancelled"))
      await tools.trace(.roundStarted(round))
      let response: VoiceDelegator.Response
      do throws(OpenCodeClientError) {
        response = try await respond(input, previous)
      } catch {
        await tools.trace(.roundEnded(round, label: "Failed", detail: error.message, failed: true))
        // Messages it already sent arrived, and the call watches for their
        // replies: the request didn't fail for the user. `previous` has tool
        // calls whose outputs never reached it, so the next request chains
        // onto the last finished response instead.
        let delivered = await tools.delivered()
        guard !delivered.isEmpty, !Task.isCancelled else { throw error }
        return VoiceDelegator.Outcome(
          reply: VoiceDelegator.deliveredBeforeFailure(delivered),
          responseID: previousResponseID,
          unanswered: await tools.sent(),
          interrupted: error.message
        )
      }
      await tools.trace(.roundEnded(
        round,
        label: response.calls.isEmpty ? "Answer" : "Plan: " + response.calls.map(\.name).joined(separator: ", "),
        detail: response.text.isEmpty ? nil : response.text,
        failed: false
      ))
      previous = response.id.isEmpty ? previous : response.id
      guard !response.calls.isEmpty else {
        return VoiceDelegator.Outcome(reply: response.text.isEmpty ? "Done." : response.text, responseID: previous, unanswered: await tools.sent(), spoken: spoken)
      }
      var outputs: [VoiceDelegator.InputItem] = []
      for call in response.calls {
        await tools.trace(.toolStarted(id: call.callID, name: call.name, arguments: call.arguments))
        let output = await tools.run(call)
        await tools.trace(.toolEnded(id: call.callID, result: output))
        outputs.append(.toolOutput(callID: call.callID, output: output))
      }
      if round == VoiceDelegator.maxRounds - 2 { outputs.append(.user(VoiceDelegator.lastRoundNote)) }
      input = outputs
    }
    // The last round's tool outputs were never sent: chain onto the last finished response.
    return VoiceDelegator.Outcome(reply: VoiceDelegator.outOfRoundsReply, responseID: previousResponseID, unanswered: await tools.sent())
  }
}

nonisolated private extension Task where Success == Never, Failure == Never {
  static func checkCancellation(or error: OpenCodeClientError) throws(OpenCodeClientError) {
    if Task.isCancelled { throw error }
  }
}

nonisolated extension VoiceDelegatorClient: DependencyKey {
  static let liveValue = Self(isEnabled: true) { apiKey, input, previousResponseID throws(OpenCodeClientError) in
    guard let url = URL(string: "https://api.openai.com/v1/responses"),
          let body = try? JSONSerialization.data(withJSONObject: VoiceDelegator.requestBody(input, previousResponseID: previousResponseID))
    else { throw OpenCodeClientError(message: "Couldn’t build the delegator request.") }
    var request = URLRequest(url: url, timeoutInterval: 60)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    // Planning has no side effects (tools run here, after the response), so a
    // lost response is safe to ask for again.
    let data = try await NetworkRetry.run(idempotency: .idempotent) { _ throws(OpenCodeClientError) in
      let data: Data
      let response: URLResponse
      do {
        (data, response) = try await URLSession.shared.data(for: request)
      } catch {
        throw OpenCodeClientError(message: error.localizedDescription, transport: TransportFailure(error))
      }
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        let detail = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
          .flatMap { $0["error"] as? [String: Any] }?["message"] as? String
        throw OpenCodeClientError(
          message: detail ?? "The delegator returned HTTP \(http.statusCode).",
          statusCode: http.statusCode,
          retryAfter: OpenCodeClientError.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
        )
      }
      return data
    }
    return try VoiceDelegator.parse(data)
  }

  static let testValue = Self(isEnabled: false) { _, _, _ throws(OpenCodeClientError) in
    throw OpenCodeClientError(message: "The delegator isn't available in tests.")
  }
}

nonisolated extension DependencyValues {
  var voiceDelegator: VoiceDelegatorClient {
    get { self[VoiceDelegatorClient.self] }
    set { self[VoiceDelegatorClient.self] = newValue }
  }
}
