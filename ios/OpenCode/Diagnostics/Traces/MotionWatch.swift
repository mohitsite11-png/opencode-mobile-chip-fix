import Foundation
import OSLog
import Sharing
import Synchronization

/// Starting state and action to restore & re-run when "Replay that" is tapped
/// on a jump detected in a Tuning Playground.
nonisolated struct PlaygroundReplayContext: Codable, Equatable, Sendable {
  var playground: String
  var preset: String
  var action: String
  var timeScale: Double
}

/// One jump, pop-in, pop-out, or snap caught live by `MotionWatch`, with
/// metadata only (never message text) and the 2 s of `MotionFrame`s around it.
nonisolated struct MotionWatchEvent: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var wallDate: Date
  var monotonicSeconds: TimeInterval
  var sessionID: String?
  var kind: MotionFinding.Kind
  var rowKinds: [String]
  /// Stable row IDs only (never message text).
  var rows: [String]
  var detail: String
  var frame: Int
  var magnitudePt: Double? = nil
  var runningMotions: [String] = []
  var replayContext: PlaygroundReplayContext? = nil
  /// The 2 s window (`[-1 s, +1 s]`) of display-link frames around `frame`.
  var frames: [MotionFrame]

  var summaryLine: String {
    let kinds = rowKinds.isEmpty ? "transcript" : rowKinds.joined(separator: ",")
    let ids = rows.isEmpty ? "—" : rows.joined(separator: ",")
    let session = sessionID.map { " [\($0)]" } ?? ""
    let mag = magnitudePt.map { String(format: " · %.1f pt", $0) } ?? ""
    return "\(kind.rawValue)\(session) (\(kinds): \(ids))\(mag) — \(detail) (\(frames.count)f)"
  }
}

/// Live in-app motion detector (Developer Mode → Motion Watch, off by default;
/// Debug and TestFlight with Developer Mode on). Runs `MotionAuditDetector`
/// continuously while the transcript or drawer moves, records jump/pop-in/snap
/// events with 2 s of surrounding frames (no message content), surfaces them in
/// Diagnostics, and attaches them to trace uploads. Zero cost when off.
nonisolated final class MotionWatch: @unchecked Sendable {
  static let shared = MotionWatch()
  static let didChange = Notification.Name("OpenCodeMotionWatchDidChange")
  static let defaultsKey = "developer-motion-watch"
  /// 1 s before + 1 s after = 2 s around each jump.
  static let preWindowMilliseconds = 1_000
  static let postWindowMilliseconds = 1_000
  static let rollingBufferMilliseconds = 2_500
  static let maximumEvents = 25
  static let maximumFramesPerEvent = 260

  private struct PendingCapture {
    var event: MotionWatchEvent
    var eventWall: Int
    var endWall: Int
  }

  private struct State {
    var enabled: Bool
    var isAvailableOverride: Bool?
    var scanner = MotionAuditDetector.Scanner()
    var rollingFrames: [MotionFrame] = []
    var pending: [PendingCapture] = []
    var events: [MotionWatchEvent] = []
    var replayContext: PlaygroundReplayContext?
  }

  private let active = Atomic<Bool>(false)
  private let lock: OSAllocatedUnfairLock<State>
  private let notifier = CoalescedNotifier(MotionWatch.didChange)
  private let defaults: UserDefaults?
  private let recorder: DiagnosticsRecorder
  private let monotonicNow: @Sendable () -> TimeInterval
  private let wallNow: @Sendable () -> Date

  /// On for lab runs: DEBUG suites and PERF's smoothness suite
  /// (docs/performance.md), which counts each finding as a lab mark.
  static var labEnabled: Bool {
#if DEBUG || PERF
    ProcessInfo.processInfo.arguments.contains("-lab-motion-watch")
      || ProcessInfo.processInfo.environment["OPENCODE_MOTION_WATCH"] == "1"
#else
    false
#endif
  }

  static var isAvailable: Bool {
    labEnabled || (InternalBuild.isEnabled && DeveloperMode.isEnabled)
  }

  init(
    enabled: Bool? = nil,
    defaults: UserDefaults? = .standard,
    recorder: DiagnosticsRecorder = .shared,
    monotonicNow: @escaping @Sendable () -> TimeInterval = { DiagnosticsRecorder.processElapsedSeconds() },
    wallNow: @escaping @Sendable () -> Date = Date.init
  ) {
    self.defaults = defaults
    self.recorder = recorder
    self.monotonicNow = monotonicNow
    self.wallNow = wallNow
    let stored = defaults?.object(forKey: Self.defaultsKey) as? Bool
    let initial = enabled ?? (Self.labEnabled || (stored ?? false))
    let overrideAvailable = enabled != nil ? true : nil
    lock = OSAllocatedUnfairLock(initialState: State(enabled: initial, isAvailableOverride: overrideAvailable))
    let isCurrentlyActive = initial && (overrideAvailable ?? Self.isAvailable)
    active.store(isCurrentlyActive, ordering: .relaxed)
  }

  /// Fast relaxed atomic load: zero lock or allocation when off.
  var isActive: Bool { active.load(ordering: .relaxed) }

  var isEnabled: Bool { lock.withLock { $0.enabled } }

  var replayContext: PlaygroundReplayContext? {
    get { lock.withLock { $0.replayContext } }
    set { lock.withLock { $0.replayContext = newValue } }
  }

  func setEnabled(_ enabled: Bool) {
    defaults?.set(enabled, forKey: Self.defaultsKey)
    @Shared(.motionWatch) var sharedEnabled
    if sharedEnabled != enabled { $sharedEnabled.withLock { $0 = enabled } }
    lock.withLock { state in
      state.enabled = enabled
      refreshActiveState(&state, resetBuffer: true, clearEvents: !enabled)
    }
    TranscriptMotionTrace.refreshActiveFlag()
    notifyChange()
  }

  /// Re-evaluates availability when Developer Mode toggles on or off.
  func accessChanged() {
    lock.withLock { state in
      refreshActiveState(&state, resetBuffer: false, clearEvents: false)
    }
    TranscriptMotionTrace.refreshActiveFlag()
    notifyChange()
  }

  private func refreshActiveState(_ state: inout State, resetBuffer: Bool, clearEvents: Bool) {
    let nowActive = state.enabled && (state.isAvailableOverride ?? Self.isAvailable)
    active.store(nowActive, ordering: .relaxed)
    if resetBuffer || !nowActive {
      state.scanner.reset()
      state.rollingFrames.removeAll(keepingCapacity: false)
    }
    if !nowActive { state.pending.removeAll(keepingCapacity: false) }
    if clearEvents { state.events.removeAll(keepingCapacity: false) }
  }

  /// Feeds one display-link frame into the live detector.
  func ingest(_ frame: MotionFrame, forcedActive: Bool = false) {
    guard isActive || forcedActive else { return }
#if PERF
    if !forcedActive {
      scanForPerf(frame)
      return
    }
#endif
    record(frame, forcedActive: forcedActive)
  }

  private static func rowKinds(for rows: [String], in frame: MotionFrame, previous: MotionFrame?) -> [String] {
    var kinds: [String] = []
    for id in rows {
      if let kind = frame.row(id)?.kind ?? previous?.row(id)?.kind, !kind.isEmpty, !kinds.contains(kind) {
        kinds.append(kind)
      }
    }
    return kinds
  }

#if PERF
  /// PERF's smoothness suite counts findings and nothing else: no rolling
  /// buffer, no captured windows, no Diagnostics events.
  private func scanForPerf(_ frame: MotionFrame) {
    let found = lock.withLock { state -> [(finding: MotionFinding, rowKinds: [String])] in
      let previousFrame = state.scanner.previous
      return state.scanner.step(frame).filter { $0.kind.isError && $0.kind != .incomplete }.map { finding in
        (finding, Self.rowKinds(for: finding.rows, in: frame, previous: previousFrame))
      }
    }
    for (finding, rowKinds) in found {
      // Kinds and geometry only, never row content.
      LabMarks.post(event: "motion_finding", [
        "kind": finding.kind.rawValue, "rowKinds": rowKinds.joined(separator: ","),
        "motions": finding.runningMotions.joined(separator: ","), "rows": finding.rows.count,
        "magnitude10": Int(((finding.magnitudePt ?? 0) * 10).rounded()), "sessionID": frame.session,
      ])
    }
  }
#endif

  private func record(_ frame: MotionFrame, forcedActive: Bool) {
    let now = monotonicNow()
    let wall = wallNow()
    let detected = lock.withLock { state -> (newEvents: [MotionWatchEvent], completed: Bool) in
      guard active.load(ordering: .relaxed) || forcedActive else { return ([], false) }
      let previousFrame = state.scanner.previous
      if let last = state.rollingFrames.last,
         last.launch != frame.launch || (!last.session.isEmpty && !frame.session.isEmpty && last.session != frame.session) {
        // Finalize any pending captures from the previous session before switching.
        for capture in state.pending {
          appendEvent(&state, capture.event)
        }
        state.pending.removeAll(keepingCapacity: true)
        state.rollingFrames.removeAll(keepingCapacity: true)
      }
      state.rollingFrames.append(frame)
      let cutoff = frame.wall - Self.rollingBufferMilliseconds
      if let firstKept = state.rollingFrames.firstIndex(where: { $0.wall >= cutoff }) {
        if firstKept > 0 { state.rollingFrames.removeFirst(firstKept) }
      }
      if state.rollingFrames.count > Self.maximumFramesPerEvent {
        state.rollingFrames.removeFirst(state.rollingFrames.count - Self.maximumFramesPerEvent)
      }

      // Append this frame to any capture still within its +1 s post-window,
      // and finalize any capture whose +1 s post-window has elapsed.
      var completed = false
      var remaining: [PendingCapture] = []
      for var capture in state.pending {
        let sameSession = frame.session == (capture.event.sessionID ?? "") || capture.event.sessionID == nil
        if sameSession, frame.wall <= capture.endWall, capture.event.frames.count < Self.maximumFramesPerEvent {
          capture.event.frames.append(frame)
        }
        if frame.wall >= capture.endWall {
          appendEvent(&state, capture.event)
          completed = true
        } else {
          remaining.append(capture)
        }
      }
      state.pending = remaining

      let findings = state.scanner.step(frame).filter { $0.kind.isError && $0.kind != .incomplete }
      guard !findings.isEmpty else { return ([], completed) }

      let preCutoff = frame.wall - Self.preWindowMilliseconds
      let preFrames = Array(
        state.rollingFrames
          .filter { $0.wall >= preCutoff && $0.wall <= frame.wall && ($0.session == frame.session || frame.session.isEmpty) }
          .suffix(Self.maximumFramesPerEvent)
      )
      var created: [MotionWatchEvent] = []
      for finding in findings {
        let kinds = Self.rowKinds(for: finding.rows, in: frame, previous: previousFrame)
        let sessionID = frame.session.isEmpty ? nil : frame.session
        let event = MotionWatchEvent(
          id: UUID(),
          wallDate: wall,
          monotonicSeconds: now,
          sessionID: sessionID,
          kind: finding.kind,
          rowKinds: kinds,
          rows: finding.rows,
          detail: finding.detail,
          frame: finding.frame,
          magnitudePt: finding.magnitudePt,
          runningMotions: finding.runningMotions,
          replayContext: state.replayContext,
          frames: preFrames
        )
        if state.pending.count >= Self.maximumEvents {
          let oldest = state.pending.removeFirst()
          appendEvent(&state, oldest.event)
          completed = true
        }
        state.pending.append(
          PendingCapture(
            event: event,
            eventWall: frame.wall,
            endWall: frame.wall + Self.postWindowMilliseconds
          )
        )
        created.append(event)
      }
      return (created, completed)
    }

    for event in detected.newEvents {
      recorder.recordMotionJump(
        kind: event.kind.rawValue,
        sessionID: event.sessionID,
        rowKinds: event.rowKinds,
        rows: event.rows,
        detail: event.detail
      )
      AppLog.app.info(
        "motion watch jump kind=\(event.kind.rawValue) session=\(event.sessionID ?? "-") rows=\(event.rows.count)"
      )
    }
    if !detected.newEvents.isEmpty || detected.completed {
      notifyChange()
    }
  }

  /// Findings from a motion with its own trace and audit (a photo flight,
  /// `PhotoFlightAudit`): recorded like the transcript's jumps, with no
  /// transcript frames. `kind` names the motion; rows are its own IDs.
  func record(_ findings: [MotionFinding], kind: String) {
    guard isActive else { return }
    let errors = findings.filter { $0.kind.isError && $0.kind != .incomplete }
    guard !errors.isEmpty else { return }
    let now = monotonicNow()
    let wall = wallNow()
    let events = errors.map { finding in
      MotionWatchEvent(
        id: UUID(), wallDate: wall, monotonicSeconds: now, sessionID: nil, kind: finding.kind, rowKinds: [kind],
        rows: finding.rows, detail: finding.detail, frame: finding.frame, magnitudePt: finding.magnitudePt,
        runningMotions: [kind], frames: []
      )
    }
    lock.withLock { state in
      for event in events { appendEvent(&state, event) }
    }
    for event in events {
      recorder.recordMotionJump(kind: event.kind.rawValue, sessionID: nil, rowKinds: event.rowKinds, rows: event.rows, detail: event.detail)
      AppLog.app.info("motion watch jump kind=\(event.kind.rawValue) motion=\(kind) rows=\(event.rows.count)")
    }
    notifyChange()
  }

  /// Finalizes any pending captures once motion has settled for 1 s+.
  /// If no frame changed after the jump itself, appends a resting anchor frame
  /// at the end of the post-window so the 2 s trace records the settled pose.
  func settle(atWallMs wall: Int) {
    let completed = lock.withLock { state -> Bool in
      guard !state.pending.isEmpty else { return false }
      var remaining: [PendingCapture] = []
      var any = false
      for var capture in state.pending {
        if wall >= capture.endWall {
          if let last = capture.event.frames.last, last.wall == capture.eventWall,
             capture.event.frames.count < Self.maximumFramesPerEvent {
            var settled = last
            settled.index += 1
            settled.sequence += 1
            settled.elapsed = max(1, Int((Double(capture.endWall - last.wall) / max(4.0, last.periodMs)).rounded()))
            settled.wall = capture.endWall
            settled.events = []
            capture.event.frames.append(settled)
          }
          appendEvent(&state, capture.event)
          any = true
        } else {
          remaining.append(capture)
        }
      }
      state.pending = remaining
      return any
    }
    if completed { notifyChange() }
  }

  /// All recorded jumps (including any still gathering their +1 s post-frames),
  /// oldest first.
  func snapshot() -> [MotionWatchEvent] {
    lock.withLock { state in
      var all = state.events + state.pending.map(\.event)
      if all.count > Self.maximumEvents {
        all.removeFirst(all.count - Self.maximumEvents)
      }
      return all
    }
  }

  func clear() {
    lock.withLock { state in
      state.scanner.reset()
      state.rollingFrames.removeAll(keepingCapacity: true)
      state.pending.removeAll(keepingCapacity: true)
      state.events.removeAll(keepingCapacity: true)
    }
    notifyChange()
  }

  static func exportJSON(_ events: [MotionWatchEvent]) -> Data {
    (try? DiagnosticsRecorder.prettyJSONEncoder.encode(events)) ?? Data("[]".utf8)
  }

  static func exportText(_ events: [MotionWatchEvent]) -> String {
    guard !events.isEmpty else { return "OpenCode Motion Watch\n(no jumps recorded)\n" }
    var lines = ["OpenCode Motion Watch", "Jumps: \(events.count)", ""]
    let clock = Date.ISO8601FormatStyle(timeZone: .gmt).time(includingFractionalSeconds: true)
    for event in events {
      lines.append("[\(event.wallDate.formatted(clock))] f\(event.frame) \(event.summaryLine)")
      if let first = event.frames.first, let last = event.frames.last {
        lines.append("  window: \(event.frames.count) frames (\(last.wall - first.wall) ms, f\(first.index)..f\(last.index))")
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func appendEvent(_ state: inout State, _ event: MotionWatchEvent) {
    state.events.append(event)
    if state.events.count > Self.maximumEvents {
      state.events.removeFirst(state.events.count - Self.maximumEvents)
    }
  }

  private func notifyChange() {
    notifier.schedule(object: self)
  }
}
