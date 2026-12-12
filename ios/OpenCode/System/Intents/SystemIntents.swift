import AppIntents
import Foundation

// App only. Each opens the app, where `perform` runs and hands its action to
// `SystemActionInbox`. Control Center's buttons use ControlIntents.swift.

struct OpenSessionIntent: OpenIntent {
  static let title: LocalizedStringResource = "Open Session"
  static let description = IntentDescription("Opens a session in OpenCode.")
  static let supportedModes: IntentModes = .foreground

  @Parameter(title: "Session")
  var target: SessionEntity

  init() {}

  init(target: SessionEntity) {
    self.target = target
  }

  func perform() async throws -> some IntentResult {
    if let action = target.action() { SystemActionInbox.shared.post(action) }
    return .result()
  }
}

struct NewSessionIntent: AppIntent {
  static let title: LocalizedStringResource = "New Session"
  static let description = IntentDescription("Starts a new session in OpenCode.")
  static let supportedModes: IntentModes = .foreground

  @Parameter(title: "Project")
  var project: ProjectEntity?

  static var parameterSummary: some ParameterSummary {
    Summary("New Session in \(\.$project)")
  }

  init() {}

  func perform() async throws -> some IntentResult {
    let scoped = project.flatMap { ScopedID($0.id) }
    SystemActionInbox.shared.post(SystemAction(serverKey: scoped?.serverKey, destination: .draft(projectID: scoped?.id)))
    return .result()
  }
}

/// The Action button's default: a call in the session you were last looking
/// at. Its Session can instead be New Session or any session.
struct StartVoiceCallIntent: AppIntent {
  static let title: LocalizedStringResource = "Start Voice Call"
  static let description = IntentDescription("Starts a voice call with OpenCode in a session. Without a session, the call starts in the one you viewed last.")
  static let supportedModes: IntentModes = .foreground

  @Parameter(title: "Session")
  var session: SessionEntity?

  static var parameterSummary: some ParameterSummary {
    Summary("Start Voice Call in \(\.$session)")
  }

  init() {}

  init(session: SessionEntity?) {
    self.session = session
  }

  func perform() async throws -> some IntentResult {
    let action = (session ?? .lastViewed(in: nil)).action(startsCall: true, origin: .shortcut)
    if let action { SystemActionInbox.shared.post(action) }
    return .result()
  }
}

#if !APP_STORE
/// Start Voice Call without opening the app (experimental,
/// `backgroundCallIntent`): for the Action button. It shows the call's Live
/// Activity first, which an `AudioRecordingIntent` must have before the mic
/// opens (and which ActivityKit only starts from the background for a
/// `LiveActivityIntent`), then routes the call like Start Voice Call while the app stays in
/// the background. Whatever can't run there (the experiment off, a cold
/// launch, the activity refused, a call that doesn't start in time) opens
/// the app as Start Voice Call does.
struct StartBackgroundVoiceCallIntent: AudioRecordingIntent, LiveActivityIntent {
  static let title: LocalizedStringResource = "Start Voice Call in Background"
  static let description = IntentDescription("Starts a voice call with OpenCode without opening the app. The call shows in the Dynamic Island and on the Lock Screen.")
  static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

  /// How long the call has to reach Connecting before the app opens instead.
  static let callTimeout: Duration = .seconds(8)

  @Parameter(title: "Session")
  var session: SessionEntity?

  static var parameterSummary: some ParameterSummary {
    Summary("Start Voice Call in Background in \(\.$session)")
  }

  init() {}

  init(session: SessionEntity?) {
    self.session = session
  }

  func perform() async throws -> some IntentResult {
    guard let action = (session ?? .lastViewed(in: nil)).action(startsCall: true, origin: .backgroundShortcut) else { return .result() }
    let activity = VoiceLiveActivityClient.liveValue
    guard ExperimentalFeatures.liveValue(.backgroundCallIntent),
          SystemActionInbox.shared.isListening,
          await activity.prestart(VoiceCallActivityAttributes(serverID: action.serverKey ?? "", sessionID: ""))
    else {
      AppLog.voice.notice("Background call intent opening the app")
      try await continueInForeground(alwaysConfirm: false)
      SystemActionInbox.shared.post(action)
      return .result()
    }
    var background = action
    background.startsInBackground = true
    SystemActionInbox.shared.post(background)
    guard await activity.awaitCall(Self.callTimeout) else {
      // Still routed when the app is ready; it starts the call at most once.
      AppLog.voice.notice("Background call didn't start; opening the app")
      try await continueInForeground(alwaysConfirm: false)
      return .result()
    }
    AppLog.voice.notice("Background call started")
    return .result()
  }
}
#endif
