import AppIntents
import Foundation

// Compiled into the app and the widgets extension, for Control Center and
// Lock Screen controls. Each button opens the app, where `perform` runs and
// posts a `SystemAction`. Start Call and Open Session are set up for a
// session (`SessionControlConfiguration`): the system lists the choices by
// running `SessionQuery` in the extension, which reads the controls' copy of
// the directory (`SessionDirectory.forQueries()`). Their buttons carry only
// the choice's ID, so a tap never runs a query: the app's router resolves it.

/// The controls' kinds, which the app reloads when the sessions change.
nonisolated enum OpenCodeControlKind {
  static let startCall = "ai.opencode.mobilecode.control.start-call"
  static let openSession = "ai.opencode.mobilecode.control.open-session"
  static let newSession = "ai.opencode.mobilecode.control.new-session"
  /// The ones that name a session.
  static let sessionControls = [startCall, openSession]
}

/// What each control is called, its symbol and what it does: the control
/// gallery's entry and Settings › Controls & Shortcuts read the same copy.
nonisolated struct OpenCodeControlInfo: Identifiable, Sendable {
  /// The control's kind.
  let id: String
  let title: LocalizedStringResource
  let symbol: String
  let summary: LocalizedStringResource

  static let newSession = Self(
    id: OpenCodeControlKind.newSession, title: "New Session", symbol: "square.and.pencil",
    summary: "Opens a new OpenCode session."
  )
  static let openSession = Self(
    id: OpenCodeControlKind.openSession, title: "Open Session", symbol: "bubble.left",
    summary: "Opens a session you choose."
  )
  static let startCall = Self(
    id: OpenCodeControlKind.startCall, title: "Start Call", symbol: "waveform",
    summary: "Starts a voice call in a session you choose, or the one you viewed last."
  )
  static let all = [newSession, openSession, startCall]
}

/// Which session a Start Call or Open Session control is for. Unset means
/// Last Viewed Session, the query's default.
struct SessionControlConfiguration: ControlConfigurationIntent {
  static let title: LocalizedStringResource = "Choose Session"
  static let isDiscoverable = false

  @Parameter(title: "Session")
  var session: SessionEntity?

  init() {}

  init(session: SessionEntity?) {
    self.session = session
  }

  func perform() async throws -> some IntentResult {
    .result()
  }
}

struct StartCallControlIntent: AppIntent {
  static let title: LocalizedStringResource = "Start Call"
  static let description = IntentDescription("Starts a voice call in the session the control is set up for.")
  static let supportedModes: IntentModes = .foreground
  static let isDiscoverable = false

  /// A `SessionEntity` ID; nil is Last Viewed Session.
  @Parameter(title: "Session")
  var target: String?

  init() {}

  init(target: String?) {
    self.target = target
  }

  func perform() async throws -> some IntentResult {
    var action = SystemAction(controlTarget: target, startsCall: true)
    action.origin = .control
    SystemActionInbox.shared.post(action)
    return .result()
  }
}

struct OpenSessionControlIntent: AppIntent {
  static let title: LocalizedStringResource = "Open Session"
  static let description = IntentDescription("Opens the session the control is set up for.")
  static let supportedModes: IntentModes = .foreground
  static let isDiscoverable = false

  /// A `SessionEntity` ID; nil is Last Viewed Session.
  @Parameter(title: "Session")
  var target: String?

  init() {}

  init(target: String?) {
    self.target = target
  }

  func perform() async throws -> some IntentResult {
    SystemActionInbox.shared.post(SystemAction(controlTarget: target, startsCall: false))
    return .result()
  }
}

struct NewSessionControlIntent: AppIntent {
  static let title: LocalizedStringResource = "New Session"
  static let description = IntentDescription("Opens a new OpenCode session.")
  static let supportedModes: IntentModes = .foreground
  static let isDiscoverable = false

  init() {}

  func perform() async throws -> some IntentResult {
    SystemActionInbox.shared.post(SystemAction(destination: .draft(projectID: nil)))
    return .result()
  }
}

nonisolated extension SystemAction {
  /// A control's choice, a `SessionEntity` ID. Nothing chosen, or an ID that
  /// isn't one, means Last Viewed Session. A session that has since gone is
  /// still asked for: the router says so, as it does for a shortcut's.
  init(controlTarget id: String?, startsCall: Bool) {
    let chosen = id.flatMap { SessionEntity(id: $0, title: "", detail: nil).action(startsCall: startsCall) }
    self = chosen ?? SystemAction(destination: .lastViewed, startsCall: startsCall)
  }
}

/// What a session control shows: its choice's name as it reads today.
nonisolated struct SessionControlValue: Equatable, Sendable {
  /// The choice's `SessionEntity` ID; nil is Last Viewed Session.
  var targetID: String?
  var title: String
  /// The session's project, when it has one.
  var detail: String?
  var isNewSession: Bool { targetID == SessionEntity.newSessionID }

  /// Names the choice from the directory, so a renamed session reads as it
  /// does now; a session the directory no longer lists keeps the name it
  /// was chosen with.
  init(_ entity: SessionEntity?, in directory: SessionDirectory) {
    targetID = entity?.id
    let current = entity.flatMap { directory.sessionEntities(for: [$0.id]).first }
    switch entity?.id {
    case nil, SessionEntity.lastViewedID:
      title = "Last Viewed Session"
      detail = nil
    case SessionEntity.newSessionID:
      title = "New Session"
      detail = nil
    default:
      let title = current?.title ?? entity?.title ?? ""
      self.title = title.isEmpty ? "Session" : title
      detail = current?.detail ?? entity?.detail
    }
  }
}
