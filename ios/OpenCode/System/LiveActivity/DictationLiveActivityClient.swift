import ActivityKit
import ComposableArchitecture
import Foundation
import UIKit

/// How a recording reads on the Lock Screen and in the Dynamic Island.
enum DictationLiveActivity {
  typealias Content = DictationActivityAttributes.ContentState

  /// The part of the screen's recording the activity shows; observing only
  /// this keeps every transcript update from re-running the mapping.
  struct Recording: Equatable {
    var title: String
    var serverID: String
  }

  /// Only a hands-free recording (locked, or VoiceOver's tap to dictate)
  /// once the mic is live: a held mic goes out with its press and never
  /// needs reminding of. Not while finishing: Stop and Send end the
  /// activity at once. Not during a call, which has its own; a call card
  /// left after one ended doesn't count.
  static func recording(in detail: SessionFeature.State?) -> Recording? {
    guard let detail, detail.voice.map(\.phase.isTerminal) ?? true, detail.dictationPhase == .recording,
          detail.dictationHold?.isLocked ?? true else { return nil }
    let title = detail.session?.title.nonEmpty ?? "New session"
    return Recording(title: title, serverID: detail.server.id)
  }

  /// The timer counts from when the activity first had a recording to show,
  /// and carries across a session switch.
  static func content(for recording: Recording?, previous: Content?, now: Date) -> Content? {
    guard let recording else { return nil }
    return Content(title: recording.title, startedAt: previous?.startedAt ?? now)
  }
}

nonisolated struct DictationLiveActivityClient: Sendable {
  /// Shows `content` in the recording's one activity, starting it if
  /// needed; nil ends it at once. `attributes` are only read on a start.
  var update: @Sendable (DictationActivityAttributes.ContentState?, DictationActivityAttributes?) async -> Void
  /// Activities a previous launch left behind; no recording survives a relaunch.
  var endAll: @Sendable () async -> Void
  /// Button taps from the activity.
  var commands: @Sendable () -> AsyncStream<DictationCommand>
  /// Settings' sample in the same activity; false when it couldn't start.
  /// It never replaces a recording's, and a recording replaces it.
  var showSample: @Sendable (DictationActivityAttributes.ContentState) async -> Bool = { _ in false }
  /// Ends the sample, if it's still the one showing.
  var endSample: @Sendable () async -> Void = {}
  /// Whether Live Activities are on for the app: now, then again each time
  /// the app comes back (they're turned off in iOS Settings).
  var enablement: @Sendable () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } }
}

nonisolated extension DictationLiveActivityClient: DependencyKey {
  static let liveValue = Self(
    update: { content, attributes in await LiveDictationActivity.shared.enqueue(.update(content, attributes)) },
    endAll: { await LiveDictationActivity.shared.enqueue(.endAll) },
    commands: { DictationCommands.shared.stream() },
    showSample: { content in await LiveDictationActivity.shared.showSample(content) },
    endSample: { await LiveDictationActivity.shared.enqueue(.endSample) },
    enablement: {
      AsyncStream { continuation in
        continuation.yield(ActivityAuthorizationInfo().areActivitiesEnabled)
        nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
          forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in continuation.yield(ActivityAuthorizationInfo().areActivitiesEnabled) }
        continuation.onTermination = { _ in NotificationCenter.default.removeObserver(observer) }
      }
    }
  )

  static let testValue = Self(
    update: { _, _ in },
    endAll: {},
    commands: { AsyncStream { $0.finish() } }
  )
}

nonisolated extension DependencyValues {
  var dictationLiveActivity: DictationLiveActivityClient {
    get { self[DictationLiveActivityClient.self] }
    set { self[DictationLiveActivityClient.self] = newValue }
  }
}

/// Owns the one recording activity. Requests run in order, so an end never
/// overtakes the update before it. Like the call's, it pushes only when
/// what it shows changes; a heartbeat moves the stale date so a recording
/// still running never reads as stopped.
@MainActor
final class LiveDictationActivity {
  typealias Content = DictationActivityAttributes.ContentState

  fileprivate static let shared = LiveDictationActivity()

  enum Request {
    case update(Content?, DictationActivityAttributes?)
    case endAll
    case refresh
    case sample(Content)
    case endSample
  }

  private typealias System = Activity<DictationActivityAttributes>

  private let runner = LiveActivityRunner()
  private var activityID: String?
  private var content: Content?
  /// Swiped away, or it couldn't start: not asked again for this recording.
  private var isDeclined = false
  /// The activity is Settings' sample, not a recording's.
  private var isSample = false
  private var sampleShown = false

  func enqueue(_ request: Request) async {
    await runner.enqueue { await self.apply(request) }
  }

  func showSample(_ content: Content) async -> Bool {
    await enqueue(.sample(content))
    return sampleShown
  }

  private func apply(_ request: Request) async {
    switch request {
    case .endAll, .update(nil, _):
      await endActivity()
    case let .sample(content):
      sampleShown = false
      // A recording keeps its activity.
      guard activityID == nil || isSample else { return }
      await endActivity()
      do {
        let id = try System.request(DictationActivityAttributes(serverID: "", isSample: true), content)
        activityID = id
        isSample = true
        sampleShown = true
        record("dictation_activity_sample_started", "id=\(id)")
      } catch {
        record("dictation_activity_sample_failed", LiveVoiceActivity.describe(error))
      }
    case .endSample:
      guard isSample else { return }
      await endActivity()
    case let .update(content?, attributes):
      // A recording starting takes over from the sample.
      if isSample { await endActivity() }
      self.content = content
      if let id = activityID {
        if await System.updateIfShowing(id: id, content) { return }
        // Gone while it showed this recording: the user swiped it away.
        activityID = nil
        isDeclined = true
        runner.stopHeartbeat()
      }
      guard !isDeclined, let attributes else { return }
      do {
        let id = try System.request(attributes, content)
        activityID = id
        record("dictation_activity_started", "id=\(id)")
        runner.startHeartbeat { await self.apply(.refresh) }
      } catch {
        // An activity starts only in the foreground: a recording that went
        // hands-free as the app left goes without one.
        isDeclined = true
        record("dictation_activity_failed", LiveVoiceActivity.describe(error))
      }
    case .refresh:
      guard let content, let id = activityID, await System.updateIfShowing(id: id, content) else {
        runner.stopHeartbeat()
        return
      }
    }
  }

  private func endActivity() async {
    runner.stopHeartbeat()
    if let id = activityID { record("dictation_activity_ended", "id=\(id)") }
    activityID = nil
    content = nil
    isDeclined = false
    isSample = false
    await System.endAll()
  }

  private func record(_ name: String, _ detail: String) {
    DiagnosticsRecorder.shared.recordVoice(name, sessionID: nil, detail: detail)
  }
}
