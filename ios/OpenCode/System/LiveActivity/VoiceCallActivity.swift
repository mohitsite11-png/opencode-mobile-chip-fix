import ActivityKit
import AppIntents
import Foundation
import Synchronization

/// Compiled into the app and the widget extension: ActivityKit matches the
/// activity by this type, and the widget's buttons name the intents.
nonisolated struct VoiceCallActivityAttributes: ActivityAttributes {
  nonisolated struct ContentState: Codable, Hashable, Sendable {
    enum Phase: String, Codable, Hashable, Sendable {
      case connecting, live, reconnecting, ended
    }

    var phase: Phase
    var isMuted: Bool
    /// When the call first connected; the system counts the timer from here.
    var startedAt: Date?
  }

  var serverID: String
  var sessionID: String
}

nonisolated enum VoiceCallCommand: Equatable, Sendable {
  case end
  case toggleMute
}

extension Activity {
  nonisolated static func endAll() async {
    for activity in activities {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }
}

/// Carries Live Activity button taps from the intents (which run in the app's
/// process) to whichever part of the app is listening.
nonisolated final class LiveActivityCommands<Command: Sendable>: Sendable {
  private let continuations = Mutex<[UUID: AsyncStream<Command>.Continuation]>([:])
  private let endActivities: @Sendable () async -> Void

  init(endActivities: @escaping @Sendable () async -> Void = {}) {
    self.endActivities = endActivities
  }

  /// False when nothing is listening.
  @discardableResult
  func send(_ command: Command) -> Bool {
    let listeners = continuations.withLock { Array($0.values) }
    for continuation in listeners {
      continuation.yield(command)
    }
    return !listeners.isEmpty
  }

  /// A button tap: it reaches the listener, or, with nothing to reach (the app
  /// was relaunched or left Home), the activity it came from is ended.
  func perform(_ command: Command) async {
    guard !send(command) else { return }
    await endActivities()
  }

  /// Each caller gets its own stream; every live stream receives every command.
  func stream() -> AsyncStream<Command> {
    let (stream, continuation) = AsyncStream<Command>.makeStream(bufferingPolicy: .bufferingNewest(8))
    let id = UUID()
    continuations.withLock { $0[id] = continuation }
    continuation.onTermination = { [weak self] _ in
      _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
    }
    return stream
  }
}

private nonisolated let sharedVoiceCallCommands = LiveActivityCommands<VoiceCallCommand>(
  endActivities: Activity<VoiceCallActivityAttributes>.endAll
)

typealias VoiceCallCommands = LiveActivityCommands<VoiceCallCommand>

nonisolated extension LiveActivityCommands where Command == VoiceCallCommand {
  static var shared: LiveActivityCommands<VoiceCallCommand> { sharedVoiceCallCommands }
}

nonisolated struct EndVoiceCallIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "End Call"
  static let isDiscoverable = false

  func perform() async throws -> some IntentResult {
    await VoiceCallCommands.shared.perform(.end)
    return .result()
  }
}

nonisolated struct ToggleVoiceMuteIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Mute or Unmute Call"
  static let isDiscoverable = false

  func perform() async throws -> some IntentResult {
    await VoiceCallCommands.shared.perform(.toggleMute)
    return .result()
  }
}
