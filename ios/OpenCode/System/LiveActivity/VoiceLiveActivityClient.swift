import ActivityKit
import ComposableArchitecture
import Foundation
import Synchronization
import UIKit

/// How a voice call reads on the Lock Screen and in the Dynamic Island.
enum VoiceLiveActivity {
  typealias Content = VoiceCallActivityAttributes.ContentState

  /// The part of a call the activity shows; observing only this keeps the
  /// call's captions and audio traffic from re-running the mapping.
  struct Call: Equatable {
    var phase: VoiceFeature.State.Phase
    var isMuted: Bool
    var isReconnecting: Bool
    var serverID: String
    var sessionID: String

    init(_ voice: VoiceFeature.State) {
      phase = voice.phase
      isMuted = voice.isMuted
      // Already delayed: a reconnect shorter than a second never sets it.
      isReconnecting = voice.isReconnecting
      serverID = voice.target.server.id
      sessionID = voice.target.sessionID ?? ""
    }
  }

  static func content(for voice: VoiceFeature.State?, previous: Content?, now: Date) -> Content? {
    content(for: voice.map(Call.init), previous: previous, now: now)
  }

  /// Nil when there is no call, including one the user or model hung up
  /// (which stays in state, ended, while its bar sweeps out).
  /// Calls that stop any other way read “Call ended” before dismissing.
  static func content(for call: Call?, previous: Content?, now: Date) -> Content? {
    guard let call else { return nil }
    let phase: Content.Phase
    switch call.phase {
    case .connecting: phase = .connecting
    case .live, .endingAfterGoodbye: phase = call.isReconnecting ? .reconnecting : .live
    case .ended: return nil
    case .failed, .dropped: phase = .ended
    }
    let carriedStart = previous?.phase == .ended ? nil : previous?.startedAt
    let startedAt = carriedStart ?? (phase == .live || phase == .reconnecting ? now : nil)
    return Content(
      phase: phase,
      isMuted: call.isMuted,
      startedAt: phase == .ended ? previous?.startedAt : startedAt
    )
  }

  static func attributes(for call: Call) -> VoiceCallActivityAttributes {
    VoiceCallActivityAttributes(serverID: call.serverID, sessionID: call.sessionID)
  }
}

nonisolated struct VoiceLiveActivityClient: Sendable {
  /// Shows `content` in the call's one activity, starting it if needed; nil
  /// dismisses it at once and an ended state dismisses it after a moment.
  /// `attributes` are only read when an activity starts.
  var update: @Sendable (VoiceCallActivityAttributes.ContentState?, VoiceCallActivityAttributes?) async -> Void
  /// Activities a previous launch left behind; no call survives a relaunch.
  var endAll: @Sendable () async -> Void
  /// Button taps from the activity.
  var commands: @Sendable () -> AsyncStream<VoiceCallCommand>
  /// A background Start Voice Call intent's activity, shown as Connecting
  /// before the app starts the call: an `AudioRecordingIntent` must have one
  /// before the mic opens. False when it couldn't start.
  var prestart: @Sendable (VoiceCallActivityAttributes) async -> Bool = { _ in false }
  /// Waits up to `timeout` for the call to take over the prestarted
  /// activity, ending it and returning false if the call never starts.
  var awaitCall: @Sendable (Duration) async -> Bool = { _ in false }
}

nonisolated extension VoiceLiveActivityClient: DependencyKey {
  static let liveValue = Self(
    update: { content, attributes in await LiveVoiceActivity.shared.enqueue(.update(content, attributes)) },
    endAll: { await LiveVoiceActivity.shared.enqueue(.endAll) },
    commands: { VoiceCallCommands.shared.stream() },
    prestart: { attributes in await LiveVoiceActivity.shared.prestart(attributes) },
    awaitCall: { timeout in await LiveVoiceActivity.shared.awaitCall(timeout: timeout) }
  )

  static let testValue = Self(
    update: { _, _ in },
    endAll: {},
    commands: { AsyncStream { $0.finish() } }
  )
}

nonisolated extension DependencyValues {
  var voiceLiveActivity: VoiceLiveActivityClient {
    get { self[VoiceLiveActivityClient.self] }
    set { self[VoiceLiveActivityClient.self] = newValue }
  }
}

/// What a problem report says about Live Activities: whether Settings allows
/// them and what the last attempt did. Readable off the main actor.
nonisolated struct LiveActivityStatus: Equatable, Sendable {
  var isEnabled: Bool?
  var last: String?

  static let current = Mutex(LiveActivityStatus())

  var summary: String? {
    guard isEnabled != nil || last != nil else { return nil }
    let enabled = switch isEnabled {
    case true?: "On"
    case false?: "Off in Settings"
    case nil: "Unknown"
    }
    return [enabled, last].compactMap(\.self).joined(separator: " · ")
  }
}

/// Owns the one voice-call activity. Requests run in order, so an end never
/// overtakes the update before it. Every step it takes is recorded on the
/// diagnostics timeline, so a phone report shows why an activity didn't show.
@MainActor
final class LiveVoiceActivity {
  typealias Content = VoiceCallActivityAttributes.ContentState

  fileprivate static let shared = LiveVoiceActivity(system: .live)

  /// An activity's `ActivityState`.
  nonisolated enum State: String, Sendable {
    case pending, active, stale, ended, dismissed

    /// False once it ended or the user dismissed it.
    var isShowing: Bool { self == .pending || self == .active || self == .stale }
  }

  /// ActivityKit, by activity ID: `Activity` isn't `Sendable`, so a stored
  /// instance can't be handed to its own async methods.
  struct System {
    var areActivitiesEnabled: () -> Bool
    /// Nil once the system no longer knows the activity.
    var state: (String) -> State?
    var request: (VoiceCallActivityAttributes, Content, Date) throws -> String
    var update: (String, Content, Date) async -> Void
    var end: (String, Content) async -> Void
    var endAll: () async -> Void
    var clock: any Clock<Duration>
    /// The app's Live Activities switch in Settings, as it changes.
    var enablementUpdates: () -> AsyncStream<Bool> = { AsyncStream { $0.finish() } }
    /// The app becoming active: an activity can only start in the foreground.
    var foregroundEntries: () -> AsyncStream<Void> = { AsyncStream { $0.finish() } }
    var stateUpdates: (String) -> AsyncStream<State> = { _ in AsyncStream { $0.finish() } }
    /// One step on the diagnostics timeline.
    var record: (_ name: String, _ detail: String) -> Void = { _, _ in }
    var report: (LiveActivityStatus) -> Void = { _ in }
  }

  enum Request {
    case update(Content?, VoiceCallActivityAttributes?)
    case endAll
    /// The heartbeat: what shows now, with a later stale date.
    case refresh
    case finishEnded(activityID: String, Content)
    /// Try again to start a call's activity that couldn't start.
    case retry
    case enablementChanged(Bool)
    case stateChanged(activityID: String, State)
    /// A background intent's Connecting activity, before the call exists.
    case prestart(VoiceCallActivityAttributes)
    /// The call never took the prestarted activity over.
    case prestartExpired
  }

  /// The activity reads as ended if the app stops refreshing it this long.
  nonisolated static let staleInterval: TimeInterval = 15 * 60
  nonisolated static let heartbeatInterval: Duration = .seconds(5 * 60)
  nonisolated static let endedLinger: TimeInterval = 3

  private let system: System
  private let runner: LiveActivityRunner
  private var activityID: String?
  /// The live call the activity shows; nil once it ended.
  private var content: Content?
  /// The call's attributes, kept to retry a start that failed.
  private var attributes: VoiceCallActivityAttributes?
  /// The user swiped the activity away; don't bring it back during this call.
  private var dismissedByUser = false
  /// Why this call's activity couldn't start, and whether Settings allowed
  /// activities then. Updates don't ask again until that changes or the app
  /// comes back to the foreground.
  private var failure: (isEnabled: Bool, error: String)?
  /// The phase last recorded, so the timeline gets phases, not every update.
  private var recordedPhase: Content.Phase?
  private var status = LiveActivityStatus()
  private var pendingEnd: Task<Void, Never>?
  private var stateObservation: Task<Void, Never>?
  private var backgroundTask = UIBackgroundTaskIdentifier.invalid
  /// A prestarted activity is waiting for its call's first update.
  private var awaitsCall = false
  private var prestartStarted = false
  private var callWaiters: [CheckedContinuation<Bool, Never>] = []

  var isHeartbeating: Bool { runner.isHeartbeating }

  init(system: System) {
    self.system = system
    runner = LiveActivityRunner(clock: system.clock)
    let isEnabled = system.areActivitiesEnabled()
    noteEnabled(isEnabled)
    record("live_activity_enablement", isEnabled ? "on" : "off")
    let enablement = system.enablementUpdates()
    let foreground = system.foregroundEntries()
    Task { [weak self] in
      for await isEnabled in enablement {
        await self?.enqueue(.enablementChanged(isEnabled))
      }
    }
    Task { [weak self] in
      for await _ in foreground {
        await self?.enqueue(.retry)
      }
    }
  }

  func enqueue(_ request: Request) async {
    await runner.enqueue { await self.apply(request) }
  }

  /// Shows Connecting for a call a background intent is about to start.
  /// A call already showing counts as started.
  func prestart(_ attributes: VoiceCallActivityAttributes) async -> Bool {
    await enqueue(.prestart(attributes))
    return prestartStarted
  }

  /// True once the call's first update reaches the prestarted activity (or
  /// nothing was waiting for one); false, with the activity ended, after
  /// `timeout`.
  func awaitCall(timeout: Duration) async -> Bool {
    guard awaitsCall else { return content != nil }
    let clock = system.clock
    let expiry = Task { [weak self] in
      try? await clock.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      await self?.enqueue(.prestartExpired)
    }
    defer { expiry.cancel() }
    return await withCheckedContinuation { callWaiters.append($0) }
  }

  private func apply(_ request: Request) async {
    switch request {
    case .endAll:
      await endEverything()
      finishWaiting(callStarted: false)
    case .update(nil, _):
      await endEverything()
      resetCall()
      finishWaiting(callStarted: false)
    case let .update(content?, attributes):
      finishWaiting(callStarted: content.phase != .ended)
      if content.phase == .ended {
        await end(showing: content)
      } else {
        await show(content, attributes: attributes)
      }
    case .refresh:
      guard let content, let id = activityID, system.state(id)?.isShowing == true else {
        runner.stopHeartbeat()
        return
      }
      await system.update(id, content, Self.staleDate())
    case let .finishEnded(id, content):
      // A rejoin took the activity back before this ran.
      if activityID == id, self.content != nil { return }
      if activityID == id { activityID = nil }
      await system.end(id, content)
      record("live_activity_ended", "id=\(id)")
      endBackgroundTask()
    case .retry:
      guard failure != nil else { return }
      await retry(reason: "foreground")
    case let .enablementChanged(isEnabled):
      noteEnabled(isEnabled)
      record("live_activity_enablement", isEnabled ? "on" : "off")
      if isEnabled, failure != nil { await retry(reason: "enabled") }
    case let .prestart(attributes):
      prestartStarted = false
      if let id = activityID, content != nil, system.state(id)?.isShowing == true {
        prestartStarted = true
        return
      }
      cancelPendingEnd()
      resetCall()
      self.attributes = attributes
      let connecting = Content(phase: .connecting, isMuted: false, startedAt: nil)
      content = connecting
      record("live_activity_prestart", "")
      await start(connecting)
      guard activityID != nil else {
        content = nil
        resetCall()
        return
      }
      prestartStarted = true
      awaitsCall = true
    case .prestartExpired:
      guard awaitsCall else { return }
      record("live_activity_prestart_expired", "")
      await endEverything()
      resetCall()
      finishWaiting(callStarted: false)
    case let .stateChanged(id, state):
      record("live_activity_state", "\(state.rawValue) id=\(id)")
      // Gone while it showed this call: the user swiped it away, or the system took it.
      guard id == activityID, content != nil, !state.isShowing else { return }
      dismissedByUser = true
      activityID = nil
      runner.stopHeartbeat()
      noteLast("\(state.rawValue) during the call")
    }
  }

  private func show(_ content: Content, attributes: VoiceCallActivityAttributes?) async {
    // A rejoin while “Call ended” still shows takes the activity back.
    cancelPendingEnd()
    let wasShowingCall = self.content != nil
    self.content = content
    if let attributes { self.attributes = attributes }
    if let id = activityID, let state = system.state(id), state.isShowing {
      if recordedPhase != content.phase {
        recordedPhase = content.phase
        record("live_activity_update", "phase=\(content.phase.rawValue) id=\(id)")
      }
      await system.update(id, content, Self.staleDate())
      startHeartbeat()
      return
    }
    // Gone while it showed this call: the user swiped it away. Gone after
    // the call ended, it was just over, and a rejoin starts afresh.
    if let id = activityID, wasShowingCall {
      dismissedByUser = true
      let state = system.state(id)?.rawValue ?? "gone"
      record("live_activity_dismissed", "state=\(state) id=\(id)")
      noteLast("\(state) during the call")
    }
    activityID = nil
    runner.stopHeartbeat()
    guard !dismissedByUser else { return }
    // Already refused for this call: ask again only once Settings changed.
    if let failure, failure.isEnabled == system.areActivitiesEnabled() { return }
    await start(content)
  }

  private func retry(reason: String) async {
    guard let content, content.phase != .ended, !dismissedByUser,
          activityID.map({ system.state($0)?.isShowing != true }) ?? true else { return }
    record("live_activity_retry", reason)
    failure = nil
    await start(content)
  }

  /// Requests even when Settings reads as off: the request's error is the
  /// authority, and recording it shows exactly why nothing appeared.
  private func start(_ content: Content) async {
    let isEnabled = system.areActivitiesEnabled()
    noteEnabled(isEnabled)
    guard let attributes else {
      record("live_activity_skipped", "no attributes")
      return
    }
    do {
      let id = try system.request(attributes, content, Self.staleDate())
      activityID = id
      failure = nil
      recordedPhase = content.phase
      record("live_activity_started", "id=\(id) enabled=\(isEnabled) phase=\(content.phase.rawValue)")
      noteLast("Started")
      observeState(of: id)
      startHeartbeat()
    } catch {
      let description = Self.describe(error)
      failure = (isEnabled, description)
      record("live_activity_failed", "enabled=\(isEnabled) error=\(description)")
      noteLast("Couldn’t start: \(description)")
      AppLog.voice.error("Couldn’t start the voice call activity: \(description)")
    }
  }

  /// The Dynamic Island drops an ended activity at once, so “Call ended” is
  /// shown on the running activity, which ends a moment later. It goes stale
  /// then too, in case the app is suspended before it can end it.
  private func end(showing content: Content) async {
    runner.stopHeartbeat()
    self.content = nil
    resetCall()
    guard let id = activityID, system.state(id)?.isShowing == true else {
      activityID = nil
      return
    }
    record("live_activity_update", "phase=\(content.phase.rawValue) id=\(id)")
    let dismissal = Date().addingTimeInterval(Self.endedLinger)
    await system.update(id, content, dismissal)
    cancelPendingEnd()
    if backgroundTask == .invalid {
      backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Voice call activity") { [weak self] in
        self?.endBackgroundTask()
      }
    }
    let clock = system.clock
    pendingEnd = Task { [weak self] in
      try? await clock.sleep(for: .seconds(Self.endedLinger))
      guard !Task.isCancelled else { return }
      await self?.enqueue(.finishEnded(activityID: id, content))
    }
  }

  private func finishWaiting(callStarted: Bool) {
    guard awaitsCall else { return }
    awaitsCall = false
    let waiters = callWaiters
    callWaiters = []
    for waiter in waiters { waiter.resume(returning: callStarted) }
  }

  /// What one call decided; the next call starts afresh.
  private func resetCall() {
    dismissedByUser = false
    failure = nil
    attributes = nil
    recordedPhase = nil
  }

  private func observeState(of id: String) {
    stateObservation?.cancel()
    let updates = system.stateUpdates(id)
    stateObservation = Task { [weak self] in
      for await state in updates {
        guard !Task.isCancelled else { return }
        await self?.enqueue(.stateChanged(activityID: id, state))
      }
    }
  }

  private func cancelPendingEnd() {
    pendingEnd?.cancel()
    pendingEnd = nil
    endBackgroundTask()
  }

  private func endBackgroundTask() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  private func endEverything() async {
    runner.stopHeartbeat()
    cancelPendingEnd()
    if let id = activityID { record("live_activity_ended", "id=\(id)") }
    activityID = nil
    content = nil
    await system.endAll()
  }

  /// Pushes the same state with a later stale date, so a call the app is
  /// still running never reads as ended.
  private func startHeartbeat() {
    runner.startHeartbeat { await self.apply(.refresh) }
  }

  private func record(_ name: String, _ detail: String) {
    system.record(name, detail)
  }

  private func noteEnabled(_ isEnabled: Bool) {
    guard status.isEnabled != isEnabled else { return }
    status.isEnabled = isEnabled
    system.report(status)
  }

  private func noteLast(_ last: String) {
    status.last = last
    system.report(status)
  }

  nonisolated static func describe(_ error: any Error) -> String {
    if let error = error as? ActivityAuthorizationError { return "ActivityAuthorizationError.\(error)" }
    let error = error as NSError
    return "\(error.domain) \(error.code)"
  }

  nonisolated static func staleDate() -> Date {
    Date().addingTimeInterval(staleInterval)
  }
}

/// Serializes Live Activity requests and runs the 5-minute stale-date
/// heartbeat while an activity is showing.
@MainActor
final class LiveActivityRunner {
  private let clock: any Clock<Duration>
  private var heartbeat: Task<Void, Never>?
  private var tail: Task<Void, Never>?

  var isHeartbeating: Bool { heartbeat != nil }

  init(clock: any Clock<Duration> = ContinuousClock()) {
    self.clock = clock
  }

  func enqueue(_ step: @escaping @MainActor () async -> Void) async {
    let previous = tail
    let task = Task {
      await previous?.value
      await step()
    }
    tail = task
    await task.value
  }

  func startHeartbeat(refresh: @escaping @MainActor () async -> Void) {
    guard heartbeat == nil else { return }
    let clock = clock
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        try? await clock.sleep(for: LiveVoiceActivity.heartbeatInterval)
        guard !Task.isCancelled, let self else { return }
        await self.enqueue(refresh)
      }
    }
  }

  func stopHeartbeat() {
    heartbeat?.cancel()
    heartbeat = nil
  }
}

nonisolated extension LiveVoiceActivity.State {
  init(_ state: ActivityState) {
    switch state {
    case .active: self = .active
    case .stale: self = .stale
    case .ended: self = .ended
    case .dismissed: self = .dismissed
    default: self = .pending
    }
  }
}

extension Activity where Attributes.ContentState: Sendable {
  nonisolated static func find(id: String) -> Activity<Attributes>? {
    activities.first { $0.id == id }
  }

  nonisolated static func state(id: String) -> LiveVoiceActivity.State? {
    find(id: id).map { LiveVoiceActivity.State($0.activityState) }
  }

  nonisolated static func isShowing(id: String) -> Bool {
    state(id: id)?.isShowing == true
  }

  nonisolated static func request(
    _ attributes: Attributes,
    _ content: Attributes.ContentState,
    staleDate: Date = LiveVoiceActivity.staleDate()
  ) throws -> String {
    try request(attributes: attributes, content: ActivityContent(state: content, staleDate: staleDate), pushType: nil).id
  }

  nonisolated static func update(
    id: String,
    _ content: Attributes.ContentState,
    staleDate: Date = LiveVoiceActivity.staleDate()
  ) async {
    await find(id: id)?.update(ActivityContent(state: content, staleDate: staleDate))
  }

  /// Updates the activity if it still shows, with one look-up; false when
  /// it's gone or ending.
  nonisolated static func updateIfShowing(
    id: String,
    _ content: Attributes.ContentState,
    staleDate: Date = LiveVoiceActivity.staleDate()
  ) async -> Bool {
    guard let activity = find(id: id), LiveVoiceActivity.State(activity.activityState).isShowing else { return false }
    await activity.update(ActivityContent(state: content, staleDate: staleDate))
    return true
  }

    nonisolated static func end(id: String, _ content: Attributes.ContentState) async {
    await find(id: id)?.end(ActivityContent(state: content, staleDate: nil), dismissalPolicy: .immediate)
  }
}

extension LiveVoiceActivity.System {
  static var live: Self {
    // One instance: only one ActivityAuthorizationInfo reports enablement changes.
    let authorization = ActivityAuthorizationInfo()
    return Self(
      areActivitiesEnabled: { authorization.areActivitiesEnabled },
      state: Activity<VoiceCallActivityAttributes>.state(id:),
      request: Activity<VoiceCallActivityAttributes>.request(_:_:staleDate:),
      update: Activity<VoiceCallActivityAttributes>.update(id:_:staleDate:),
      end: Activity<VoiceCallActivityAttributes>.end(id:_:),
      endAll: Activity<VoiceCallActivityAttributes>.endAll,
      clock: ContinuousClock(),
      enablementUpdates: {
        AsyncStream { continuation in
          let task = Task { @MainActor in
            for await isEnabled in authorization.activityEnablementUpdates {
              continuation.yield(isEnabled)
            }
            continuation.finish()
          }
          continuation.onTermination = { _ in task.cancel() }
        }
      },
      foregroundEntries: {
        AsyncStream { continuation in
          nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
          ) { _ in continuation.yield() }
          continuation.onTermination = { _ in NotificationCenter.default.removeObserver(observer) }
        }
      },
      stateUpdates: { id in
        AsyncStream { continuation in
          let task = Task { @MainActor in
            guard let activity = Activity<VoiceCallActivityAttributes>.find(id: id) else { return continuation.finish() }
            for await state in activity.activityStateUpdates {
              continuation.yield(LiveVoiceActivity.State(state))
            }
            continuation.finish()
          }
          continuation.onTermination = { _ in task.cancel() }
        }
      },
      record: { name, detail in
        DiagnosticsRecorder.shared.recordVoice(name, sessionID: nil, detail: detail)
      },
      report: { status in
        LiveActivityStatus.current.withLock { $0 = status }
      }
    )
  }
}
