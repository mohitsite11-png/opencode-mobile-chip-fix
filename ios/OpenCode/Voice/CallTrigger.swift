import Foundation

/// What asked for a call. Each start logs one `Call trigger: …` line in the
/// voice category, so a call nobody meant to start names its source.
nonisolated enum CallTrigger: Equatable, Sendable {
  /// Raise to Talk's proximity sensor.
  case raiseToTalk
  /// The drawer's Call button.
  case drawer
  /// What’s New's Try It on the call.
  case whatsNew
  /// A dropped call's Rejoin.
  case rejoin
  /// A failed call's Try Again.
  case tryAgain
  /// Siri, Shortcuts, the Action button, Back Tap, controls or quick actions.
  case system(SystemAction.Origin)

  var logName: String {
    switch self {
    case .raiseToTalk: "Raise to Talk"
    case .drawer: "drawer call button"
    case .whatsNew: "What’s New Try It"
    case .rejoin: "rejoin"
    case .tryAgain: "try again"
    case let .system(origin): origin.logName
    }
  }

  var logLine: String { "Call trigger: \(logName)" }

  func log() {
    Self.observer?(self)
    AppLog.voice.notice(logLine)
  }

  /// Sees each trigger as it logs, for tests to check which calls logged.
  @TaskLocal static var observer: (@Sendable (CallTrigger) -> Void)?
}

nonisolated extension SystemAction.Origin {
  var logName: String {
    switch self {
    case .shortcut: "Start Voice Call intent (Siri, Shortcuts, Action button or Back Tap)"
    case .backgroundShortcut: "Start Voice Call in Background intent (Action button or Shortcuts)"
    case .control: "Control Center or Lock Screen control"
    case .quickAction: "Home Screen quick action"
    case .other: "system action"
    }
  }
}
