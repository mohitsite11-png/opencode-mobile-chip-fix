import Foundation

/// The spoken "still working" line, read when a call starts.
nonisolated enum VoiceProgressTunables {
  static let firstAfter = Tunable<Double>("call.progress.firstAfter", "Progress Line After (s)", default: 5.0, in: 2...20, step: 0.5)
  static let quiet = Tunable<Double>("call.progress.quiet", "Quiet Before Progress (s)", default: 3.0, in: 1...10, step: 0.5)
  static let again = Tunable<Double>("call.progress.again", "Second Line After (s)", default: 20.0, in: 5...90, step: 1)
}

/// One short spoken line while a delegation's result is still out, so the
/// call never sits silent (Kit's Nov 1 call: "Listening. I've got that.",
/// then about 8 s of tool work with nothing said). It says what's running,
/// never what's done; the result decides that.
nonisolated enum VoiceProgressLine {
  /// One line, then one more only after a much longer wait.
  static let maxLines = 2

  struct Timing: Equatable, Sendable {
    /// How long a delegation is out before its first line. Zero: off.
    var firstAfter: Duration = .zero
    /// How long nobody has spoken (the voice agent or the user) before a line.
    var quiet: Duration = .zero
    /// How long after the first line the second may come.
    var again: Duration = .zero
  }

  struct Tracker: Equatable, Sendable {
    var delegatedAt: ContinuousClock.Instant
    var spoken = 0
    var lastLineAt: ContinuousClock.Instant?
    /// What the work is doing right now, from its running tools.
    var activity: String?
  }

  /// When the next line is due, or nil when none is: `firstAfter` into the
  /// delegation (`again` after the first line), and never before `quiet` has
  /// passed since anyone last spoke.
  static func due(_ tracker: Tracker, lastSpeechAt: ContinuousClock.Instant?, timing: Timing) -> ContinuousClock.Instant? {
    guard timing.firstAfter > .zero, tracker.spoken < maxLines else { return nil }
    var due = tracker.lastLineAt.map { $0 + timing.again } ?? tracker.delegatedAt + timing.firstAfter
    if let lastSpeechAt { due = max(due, lastSpeechAt + timing.quiet) }
    return due
  }

  /// What the voice agent is asked to say, in its own words. A status, not
  /// the result: GPT-Live paraphrases commentary aloud.
  static func instruction(activity: String?) -> String {
    let now = activity.map { " Right now it's \($0)." } ?? ""
    return "Status update, not the result: the work the user asked for is still running.\(now) Say that in one short line in your own words, naming what they asked for. Never say it's done or guess the result."
  }

  /// A running tool's caption (`VoiceSessionDelegator.toolCaption`) as words
  /// to say: "Starting subagent · Buy domains" is "a subagent on “Buy domains”".
  /// Only captions listed here are spoken; anything else (an MCP or internal
  /// tool's "Running …" fallback, "Ending call") is nil, so no tool name is
  /// ever read aloud.
  static func activity(caption: String) -> String? {
    let caption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
    let subagent = "Starting subagent · "
    if caption.hasPrefix(subagent) {
      return "a subagent on “\(caption.dropFirst(subagent.count))”"
    }
    if let spoken = spokenCaptions[caption] { return spoken }
    // File tools name the file in the caption; the line doesn't.
    for (prefix, spoken) in [("Reading ", "reading files"), ("Editing ", "editing files"), ("Writing ", "writing a file")] where caption.hasPrefix(prefix) {
      return spoken
    }
    return nil
  }

  private static let spokenCaptions: [String: String] = [
    "Starting subagent": "starting a subagent",
    "Running shell": "running a command",
    "Searching files": "searching the code",
    "Finding files": "searching the code",
    "Searching the web": "searching the web",
    "Reading web page": "reading a web page",
    "Opening session": "opening a session",
    "Watching session": "setting up a watch on a session",
    "Checking Seer": "checking Seer",
    "Checking Slack": "checking Slack",
    "Using browser": "using the browser",
    "Using Wisp": "working on your Mac",
  ]

  /// The built-in delegator's tool as words to say, or nil for one that
  /// says nothing useful.
  static func activity(delegatorTool name: String) -> String? {
    switch name {
    case "send_message": "messaging a session"
    case "read_session": "reading a session"
    case "wait_for_session": "waiting on a session"
    case "create_session": "starting a new session"
    case "list_sessions", "search_sessions", "list_projects", "list_servers": "looking through your sessions"
    case "list_requests": "checking pending requests"
#if !APP_STORE
    case "capture_app_screenshot": "taking a screenshot"
#endif
    case "switch_model", "list_models": "checking models"
    default: nil
    }
  }
}
