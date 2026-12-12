import ComposableArchitecture
import Foundation
import Synchronization

/// Reducers' window onto `DiagnosticsRecorder.shared`. Tests get a no-op.
nonisolated struct DiagnosticsClient: Sendable {
  var voice: @Sendable (_ name: String, _ sessionID: String?, _ detail: String?, _ excerpt: String?) -> Void
  /// The current run's retained window, oldest first.
  var timeline: @Sendable () -> [DiagnosticsEvent]
  /// Recent `AppLog` lines from the unified log, oldest first.
  var appLog: @Sendable () -> [String] = { [] }
  /// True once per launch when the previous run ended unexpectedly in the foreground.
  var takeUnexpectedEnd: @Sendable () -> Bool
  var previousRunEvents: @Sendable () -> [DiagnosticsEvent]
  /// Whether Settings allows Live Activities and what the call's last did.
  var liveActivities: @Sendable () -> String?
  /// Jumps caught live by `MotionWatch`, with 2 s of surrounding frames.
  var motionJumps: @Sendable () -> [MotionWatchEvent] = { [] }
  /// On-device MetricKit diagnostic and daily metric payloads.
  var metricKitPayloads: @Sendable () -> [MetricKitPayload] = { [] }
  var isEnabled: @Sendable () -> Bool = { false }
  var setEnabled: @Sendable (Bool) -> Void = { _ in }
  var includesTranscripts: @Sendable () -> Bool = { false }
  var setIncludesTranscripts: @Sendable (Bool) -> Void = { _ in }
  var clear: @Sendable () -> Void = {}
  var isMotionWatchActive: @Sendable () -> Bool = { false }
  var setMotionWatchEnabled: @Sendable (Bool) -> Void = { _ in }
  var developerModeChanged: @MainActor @Sendable (Bool) -> Void = { _ in }
  var isTouchProbeActive: @MainActor @Sendable () -> Bool = { false }
  var setTouchProbeEnabled: @MainActor @Sendable (Bool) -> Void = { _ in }
  var recordHeader: @Sendable (SessionHeaderStyle.Environment, SessionHeaderStyle.Resolved) -> Void = { _, _ in }
  var lastHeaderResolution: @Sendable () -> (environment: SessionHeaderStyle.Environment, resolved: SessionHeaderStyle.Resolved)? = { nil }
}

private nonisolated let unexpectedEndTaken = Mutex(false)

nonisolated extension DiagnosticsClient: DependencyKey {
  static let liveValue = Self(
    voice: { name, sessionID, detail, excerpt in
      DiagnosticsRecorder.shared.recordVoice(name, sessionID: sessionID, detail: detail, excerpt: excerpt)
    },
    timeline: { DiagnosticsRecorder.shared.snapshot() },
    appLog: { AppLog.recentLines(since: Date.now.addingTimeInterval(-DiagnosticsRecorder.defaultRetentionSeconds)) },
    takeUnexpectedEnd: {
      let ended = DiagnosticsRecorder.shared.previousRun?.endedUnexpectedly ?? false
      return ended && unexpectedEndTaken.withLock { taken in
        defer { taken = true }
        return !taken
      }
    },
    previousRunEvents: { DiagnosticsRecorder.shared.previousRunEvents() },
    liveActivities: { LiveActivityStatus.current.withLock(\.summary) },
    motionJumps: { MotionWatch.shared.snapshot() },
    metricKitPayloads: { MetricKitClient.liveValue.payloads() },
    isEnabled: { DiagnosticsRecorder.shared.isEnabled },
    setEnabled: { enabled in
      DiagnosticsRecorder.shared.setEnabled(enabled)
      if !enabled { MetricKitClient.liveValue.clear() }
    },
    includesTranscripts: { DiagnosticsRecorder.shared.includesTranscripts },
    setIncludesTranscripts: { DiagnosticsRecorder.shared.setIncludesTranscripts($0) },
    clear: {
      DiagnosticsRecorder.shared.clear()
      MotionWatch.shared.clear()
      MetricKitClient.liveValue.clear()
    },
    isMotionWatchActive: { MotionWatch.shared.isActive },
    setMotionWatchEnabled: { MotionWatch.shared.setEnabled($0) },
    developerModeChanged: { on in
      TuningOverlay.shared.accessChanged()
      MotionWatch.shared.accessChanged()
      if on {
        @Dependency(\.voiceCallLog) var voiceCallLog
        let saved = voiceCallLog.list()
        Task.detached(priority: .utility) {
          for log in saved { await DeveloperMode.upload(log) }
        }
      }
    },
    isTouchProbeActive: { TouchProbe.isActive },
    setTouchProbeEnabled: { TouchProbe.setEnabled($0) },
    recordHeader: { environment, resolved in
      DiagnosticsRecorder.shared.recordHeader(environment, resolved)
    },
    lastHeaderResolution: {
      DiagnosticsRecorder.shared.lastHeaderResolution
    }
  )

  static let testValue = Self(
    voice: { _, _, _, _ in },
    timeline: { [] },
    takeUnexpectedEnd: { false },
    previousRunEvents: { [] },
    liveActivities: { nil },
    motionJumps: { [] }
  )
}

nonisolated extension DependencyValues {
  var diagnostics: DiagnosticsClient {
    get { self[DiagnosticsClient.self] }
    set { self[DiagnosticsClient.self] = newValue }
  }
}
