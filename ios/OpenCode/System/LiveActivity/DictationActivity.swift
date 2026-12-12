import ActivityKit
import AppIntents
import Foundation

/// Compiled into the app and the widget extension, like the call's: a
/// hands-free recording reads on the Lock Screen and in the Dynamic Island
/// while the app is away, so it isn't forgotten. Tapping it opens the app,
/// where the recording's bar is on screen.
nonisolated struct DictationActivityAttributes: ActivityAttributes {
  nonisolated struct ContentState: Codable, Hashable, Sendable {
    /// The session the words will be sent in; “New session” on a draft.
    var title: String
    /// When the recording went hands-free; the system counts the timer from here.
    var startedAt: Date
  }

  var serverID: String
  /// Settings › Controls & Shortcuts' Show a Sample: nothing records, and
  /// Stop only ends it. Optional so an activity started before it existed
  /// still decodes.
  var isSample: Bool? = nil
}

nonisolated enum DictationCommand: Equatable, Sendable {
  case stop
}

private nonisolated let sharedDictationCommands = LiveActivityCommands<DictationCommand>(
  endActivities: Activity<DictationActivityAttributes>.endAll
)

typealias DictationCommands = LiveActivityCommands<DictationCommand>

nonisolated extension LiveActivityCommands where Command == DictationCommand {
  static var shared: LiveActivityCommands<DictationCommand> { sharedDictationCommands }
}

nonisolated struct StopDictationIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Stop Recording"
  static let isDiscoverable = false

  func perform() async throws -> some IntentResult {
    await DictationCommands.shared.perform(.stop)
    return .result()
  }
}
