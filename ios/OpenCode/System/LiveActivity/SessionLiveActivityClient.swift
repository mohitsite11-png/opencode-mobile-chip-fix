import ActivityKit
import ComposableArchitecture
import Foundation
import UIKit

/// How a run started from this phone reads on the Lock Screen and in the
/// Dynamic Island (Session Live Activity, Experimental).
enum SessionLiveActivity {
  typealias Content = SessionActivityAttributes.ContentState

  /// What Home tracks for the one run the activity follows: from an
  /// accepted send until it settles or another send takes over.
  struct Tracked: Equatable {
    var attributes: SessionActivityAttributes
    var content: Content
    /// The agent's latest step, from the session's live events.
    var step: String?
    /// The server reported the run running at least once.
    var sawServerRun = false
    /// The background wait found the session idle: these are its last
    /// items, read then. The stream may have stopped before its end arrived.
    var settledItems: [OpenCodeTranscriptItem]?
  }

  /// The part of Home's state the activity shows; observing only this keeps
  /// transcript traffic from re-running the mapping.
  struct Run: Equatable {
    var title: String
    /// The server lists the session running.
    var isServerActive: Bool
    var isWorking: Bool
    var needsInput: Bool
    var step: String?
    /// How the run's turn ended, once it stopped working, when its items are here.
    var outcome: WorkingRun.Outcome?
    var preview: String?
  }

  /// Items read after the background wait: enough for the last turn.
  static let settledReadLimit = 20
  /// How long the background wait may hold the app, inside the system's
  /// background time.
  static let backgroundWait: Duration = .seconds(25)
  /// The Done preview's longest, in characters, ellipsis included.
  static let previewLength = 80

  static func content(for run: Run?, previous: Content?) -> Content? {
    guard let run, var next = previous else { return nil }
    next.title = run.title
    // Over: only its preview (and title) can still catch up.
    if next.phase.isSettled {
      if next.phase == .done, let preview = run.preview { next.preview = preview }
      return next
    }
    if run.needsInput {
      next.phase = .needsInput
      next.step = nil
    } else if run.isWorking {
      next.phase = .working
      next.step = run.step
    } else {
      switch run.outcome {
      case .failed?:
        next.phase = .failed
        next.step = nil
      case .interrupted?:
        // Stopped from the app: nothing left to follow.
        return nil
      case .done?, nil:
        next.phase = .done
        next.step = nil
        next.preview = run.preview
      }
    }
    return next
  }

  /// The step a live event names: the tool by its row title, else what the
  /// agent is doing. Never the text itself. Nil leaves the step as it was.
  static func step(after events: [OpenCodeLiveContentEvent]) -> String? {
    for event in events.reversed() {
      switch event {
      case let .toolInputStarted(_, _, name): return OpenCodeToolCall.displayName(for: name)
      case .reasoningStarted: return "Thinking"
      case .textStarted: return "Replying"
      default: continue
      }
    }
    return nil
  }

  /// The opening prose line of the last turn's last reply text, on one line
  /// and short, like a notification preview. Nil before that text arrives,
  /// or when it has none (only tools or code). Never logged.
  static func preview(in items: [OpenCodeTranscriptItem], maxLength: Int = previewLength) -> String? {
    var reply: [OpenCodeMarkdownBlock]?
    for item in items.reversed() {
      if case .userText = item { break }
      if case .userImages = item { break }
      if case .userFiles = item { break }
      if case let .assistantMarkdown(_, blocks, _) = item { reply = blocks; break }
    }
    guard let reply else { return nil }
    let line = reply.lazy.compactMap { block -> String? in
      switch block.kind {
      case let .paragraph(text), let .listItem(_, _, text), let .numberedItem(_, text),
           let .blockquote(text), let .heading(_, text):
        return String(text.characters)
      default:
        return nil
      }
    }
    .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    .first { !$0.isEmpty }
    guard let line else { return nil }
    guard line.count > maxLength else { return line }
    return String(line.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
  }
}

nonisolated struct SessionLiveActivityClient: Sendable {
  /// Shows `content` in the run's one activity, starting it if needed;
  /// other attributes end the last run's activity first. A settled phase
  /// ends it, still showing, a few minutes later; nil ends it at once.
  /// `attributes` are only read on a start.
  var update: @Sendable (SessionActivityAttributes.ContentState?, SessionActivityAttributes?) async -> Void
  /// Activities a previous launch left behind: nothing tracks their runs now.
  var endAll: @Sendable () async -> Void
}

nonisolated extension SessionLiveActivityClient: DependencyKey {
  static let liveValue = Self(
    update: { content, attributes in await SessionActivityStepThrottle.shared.update(content, attributes) },
    endAll: { await LiveSessionActivity.shared.enqueue(.endAll) }
  )

  static let testValue = Self(
    update: { _, _ in },
    endAll: {}
  )
}

nonisolated extension DependencyValues {
  var sessionLiveActivity: SessionLiveActivityClient {
    get { self[SessionLiveActivityClient.self] }
    set { self[SessionLiveActivityClient.self] = newValue }
  }
}

/// Holds back a working run's step changes so its activity updates at most
/// once per `interval` while the agent hops between tools: ActivityKit
/// budgets updates, and each one wakes the widget extension. The latest
/// step goes out when the interval ends, or at once when the scene goes
/// inactive (the Lock Screen is next). Anything else (a start, a rename,
/// Needs your input, Done, Failed, an end) goes at once, in place of a
/// held step.
@MainActor
final class SessionActivityStepThrottle {
  typealias Content = SessionActivityAttributes.ContentState
  typealias Send = @MainActor (Content?, SessionActivityAttributes?) async -> Void

  fileprivate static let shared = SessionActivityStepThrottle { content, attributes in
    await LiveSessionActivity.shared.enqueue(.update(content, attributes))
  }

  nonisolated static let interval: Duration = .milliseconds(1500)

  private let clock: any Clock<Duration>
  private let send: Send
  private var sent: (content: Content?, attributes: SessionActivityAttributes?)?
  private var held: (content: Content, attributes: SessionActivityAttributes?)?
  /// Open from a working update going out until `interval` later.
  private var window: Task<Void, Never>?

  init(clock: any Clock<Duration> = ContinuousClock(), send: @escaping Send) {
    self.clock = clock
    self.send = send
    // The app's one instance keeps its observer for good.
    _ = NotificationCenter.default.addObserver(
      forName: UIScene.willDeactivateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in await self?.flush() }
    }
  }

  /// Sends a held step now.
  func flush() async {
    guard let held else { return }
    self.held = nil
    await deliver(held.content, held.attributes)
  }

  func update(_ content: Content?, _ attributes: SessionActivityAttributes?) async {
    if window != nil, let content, isStepOnly(content, attributes) {
      held = (content, attributes)
      return
    }
    held = nil
    await deliver(content, attributes)
  }

  /// The same run still working, with only its step changed.
  private func isStepOnly(_ content: Content, _ attributes: SessionActivityAttributes?) -> Bool {
    guard let sent, sent.attributes == attributes, var shown = sent.content,
          shown.phase == .working, content.phase == .working else { return false }
    shown.step = content.step
    return shown == content
  }

  private func deliver(_ content: Content?, _ attributes: SessionActivityAttributes?) async {
    sent = (content, attributes)
    window?.cancel()
    window = content?.phase == .working ? openWindow() : nil
    await send(content, attributes)
  }

  private func openWindow() -> Task<Void, Never> {
    let clock = clock
    return Task { [weak self] in
      try? await clock.sleep(for: Self.interval)
      guard !Task.isCancelled, let self else { return }
      window = nil
      await flush()
    }
  }
}

/// Owns the one run activity. Requests run in order, so an end never
/// overtakes the update before it. While working, a heartbeat moves the
/// stale date so a run the app still follows never reads as stale; once the
/// app is suspended nothing updates it until the app runs again.
@MainActor
final class LiveSessionActivity {
  typealias Content = SessionActivityAttributes.ContentState

  fileprivate static let shared = LiveSessionActivity()

  enum Request {
    case update(Content?, SessionActivityAttributes?)
    case endAll
    case refresh
    case finishSettled(activityID: String)
  }

  /// A settled run's preview may still arrive (its settlement read) this
  /// long after; then the activity ends, still showing, for `settledLinger`.
  nonisolated static let settleWindow: Duration = .seconds(3)
  nonisolated static let settledLinger: TimeInterval = 4 * 60

  private typealias System = Activity<SessionActivityAttributes>

  private let runner = LiveActivityRunner()
  private var activityID: String?
  private var attributes: SessionActivityAttributes?
  /// The run on show, kept after it ends so its late updates change nothing.
  private var content: Content?
  /// Swiped away, couldn't start, or already ended: not asked again for this run.
  private var isDeclined = false
  private var pendingEnd: Task<Void, Never>?
  private var backgroundTask = UIBackgroundTaskIdentifier.invalid

  func enqueue(_ request: Request) async {
    await runner.enqueue { await self.apply(request) }
  }

  private func apply(_ request: Request) async {
    switch request {
    case .endAll, .update(nil, _):
      await endEverything()
    case let .update(content?, attributes):
      // Another send took over (a run is its session and its start): the
      // last run's activity goes at once.
      if let attributes, attributes != self.attributes || content.startedAt != self.content?.startedAt {
        await endEverything()
        self.attributes = attributes
      }
      await show(content)
    case .refresh:
      guard let content, !content.phase.isSettled, let id = activityID, await System.updateIfShowing(id: id, content) else {
        runner.stopHeartbeat()
        return
      }
    case let .finishSettled(id):
      defer { endBackgroundTask() }
      guard activityID == id, let content, content.phase.isSettled else { return }
      activityID = nil
      isDeclined = true
      let dismissal = Date().addingTimeInterval(Self.settledLinger)
      await System.find(id: id)?.end(ActivityContent(state: content, staleDate: dismissal), dismissalPolicy: .after(dismissal))
      record("session_activity_ended", "id=\(id) phase=\(content.phase.rawValue)")
    }
  }

  private func show(_ content: Content) async {
    self.content = content
    if !content.phase.isSettled { cancelPendingEnd() }
    if let id = activityID {
      if await System.updateIfShowing(id: id, content, staleDate: staleDate(for: content)) {
        if content.phase.isSettled {
          settle(id)
        } else {
          runner.startHeartbeat { await self.apply(.refresh) }
        }
        return
      }
      // Gone while it showed this run: the user swiped it away.
      activityID = nil
      isDeclined = true
      runner.stopHeartbeat()
      cancelPendingEnd()
    }
    // A run that settled before it showed has nothing to follow.
    guard !isDeclined, !content.phase.isSettled, let attributes else { return }
    do {
      let id = try System.request(attributes, content)
      activityID = id
      record("session_activity_started", "id=\(id)")
      runner.startHeartbeat { await self.apply(.refresh) }
    } catch {
      // An activity starts only in the foreground: a send the app couldn't
      // follow at once goes without one.
      isDeclined = true
      record("session_activity_failed", LiveVoiceActivity.describe(error))
    }
  }

  /// Ends the settled activity once its preview has had time to arrive,
  /// holding background time for it if the app is leaving.
  private func settle(_ id: String) {
    runner.stopHeartbeat()
    guard pendingEnd == nil else { return }
    if backgroundTask == .invalid {
      backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Session activity") { [weak self] in
        self?.endBackgroundTask()
      }
    }
    pendingEnd = Task { [weak self] in
      try? await Task.sleep(for: Self.settleWindow)
      guard !Task.isCancelled else { return }
      await self?.enqueue(.finishSettled(activityID: id))
    }
  }

  /// A settled run shows until it's dismissed, even if the app is suspended
  /// before it ends.
  private func staleDate(for content: Content) -> Date {
    content.phase.isSettled ? Date().addingTimeInterval(Self.settledLinger) : LiveVoiceActivity.staleDate()
  }

  private func endEverything() async {
    runner.stopHeartbeat()
    cancelPendingEnd()
    if let id = activityID { record("session_activity_ended", "id=\(id)") }
    activityID = nil
    attributes = nil
    content = nil
    isDeclined = false
    await System.endAll()
  }

  private func cancelPendingEnd() {
    pendingEnd?.cancel()
    pendingEnd = nil
    endBackgroundTask()
  }

  private func endBackgroundTask() {
    pendingEnd = nil
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  private func record(_ name: String, _ detail: String) {
    DiagnosticsRecorder.shared.recordVoice(name, sessionID: nil, detail: detail)
  }
}
