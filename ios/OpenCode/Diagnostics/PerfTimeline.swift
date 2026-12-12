import Darwin
import Dispatch
import Foundation
import OSLog
import QuartzCore
import Synchronization

/// The performance baseline's end points (docs/performance.md), as signposted
/// intervals in `opencode.perf` for Instruments and, when the lab is on, as
/// `perf_*` marks with their duration for `scripts/perf-run.sh`:
///
/// - **Cold Start**: process start → the first timeline frame.
/// - **First Timeline**: a session opened → the first frame showing rows
///   after a REST snapshot of it was applied (a cached frame doesn't count).
///   Each applied snapshot gets a revision that rides in the transcript's
///   configuration; the transcript reports it once that configuration is
///   applied and laid out (`snapshotRendered`), and the display-link frame
///   after that report is the one that showed it. Without the report it
///   stays pending, however long that takes.
/// - **Session Switch**: a drawer tap → the target's fresh rows on screen with
///   the card at rest.
/// - **Reconnect**: the event stream dropped → it's back and the open
///   session's snapshot is reconciled on screen.
/// - **Older Page** and **Long Session Load**: an older history page read →
///   on screen, and the tap → every older page fetched.
///
/// Callers report coarse moments that already happen once per action or REST
/// read, never per frame. Measuring is on only for a lab run (marks posted to
/// the fixture) or a launch with `OPENCODE_PERF_SIGNPOSTS=1` (set it in
/// Instruments' target environment). Otherwise every call returns after one
/// check: `OSSignposter.isEnabled` is true even with nothing recording, so it
/// can't be the switch.
nonisolated enum PerfTimeline {
  private static let signposter = AppLog.perf.signposter

  static let isEnabled = LabMarks.isEnabled || ProcessInfo.processInfo.environment["OPENCODE_PERF_SIGNPOSTS"] == "1"

  /// Ties the sessions a transcript shows to its lifetime, so a controller
  /// that goes away without a reset stops counting as rows on screen.
  final class RowsToken: Sendable {
    fileprivate let id = PerfTimeline.nextTokenID()
    fileprivate init() {}
    deinit { PerfTimeline.released(self) }
  }

  /// A token for a new transcript while measuring, else nil: nothing is
  /// allocated or locked for transcripts made while it's off.
  static func makeRowsToken() -> RowsToken? { isEnabled ? RowsToken() : nil }

  // MARK: Reports

  static func appLaunched() {
    guard isEnabled else { return }
    let interval = signposter.beginInterval("Cold Start")
    state.withLock { $0.cold = Interval(signpost: interval, start: .now()) }
  }

  /// The reader tapped a session in the drawer.
  static func switchStarted(_ sessionID: String) {
    guard isEnabled else { return }
    let interval = signposter.beginInterval("Session Switch", id: signposter.makeSignpostID(), "\(sessionID, privacy: .public)")
    let previous = state.withLock { state in
      defer {
        state.switching = Switch(sessionID: sessionID, interval: Interval(signpost: interval, start: .now()))
        // A launch interrupted by a tap no longer measures a cold start.
        if state.cold != nil { state.coldAbandoned = true }
      }
      return state.switching
    }
    if let previous, !previous.done { signposter.endInterval("Session Switch", previous.interval.signpost, "abandoned") }
  }

  /// A REST window for the session was applied to its state, reconciled.
  /// Returns the snapshot's revision for the state to carry into the
  /// transcript's configuration; nil when not measuring.
  static func snapshotApplied(_ sessionID: String?) -> Int? {
    guard let sessionID, isEnabled else { return nil }
    let (revision, waiting) = state.withLock { state in
      (state.fresh.applied(sessionID, at: .now()), state.fresh.isWaiting)
    }
    if waiting { wakeFrames() }
    return revision
  }

  /// A transcript applied and laid out a configuration of the session made
  /// from snapshot `revision` (nil: from no REST snapshot yet).
  static func snapshotRendered(_ sessionID: String?, revision: Int?, token: RowsToken?) {
    guard let sessionID, let token else { return }
    let waiting = state.withLock { state in
      state.fresh.rendered(sessionID, revision: revision, token: token.id)
      return state.fresh.isWaiting
    }
    if waiting { wakeFrames() }
  }

  /// A transcript laid out its first frame with rows for the session.
  static func rowsShown(_ sessionID: String?, token: RowsToken?) {
    guard let sessionID, let token else { return }
    let (waiting, rows) = state.withLock { state -> (Bool, Interval?) in
      state.fresh.rowsShown(sessionID, token: token.id)
      guard state.fresh.showsRows(of: sessionID) else { return (false, nil) }
      var rows: Interval?
      if var switching = state.switching, switching.sessionID == sessionID, !switching.rowsShown {
        switching.rowsShown = true
        state.switching = switching
        rows = switching.interval
      }
      return (state.fresh.isWaiting, rows)
    }
    if let rows { mark("perf_switch_rows", sessionID, since: rows.start) }
    if waiting { wakeFrames() }
  }

  static func rowsHidden(_ token: RowsToken?) {
    guard let token else { return }
    state.withLock { $0.fresh.rowsHidden(token: token.id) }
  }

  /// The transcript went on screen (`viewWillAppear`): its rows count from
  /// now, and the latest one to appear shows the active session.
  static func transcriptAppeared(_ token: RowsToken?) {
    guard let token else { return }
    let waiting = state.withLock { state in
      state.fresh.appeared(token: token.id)
      return state.fresh.isWaiting
    }
    if waiting { wakeFrames() }
  }

  /// The transcript left the screen (`viewDidDisappear`), say behind a
  /// subagent pushed over it: it no longer completes anything.
  static func transcriptDisappeared(_ token: RowsToken?) {
    guard let token else { return }
    state.withLock { $0.fresh.disappeared(token: token.id) }
  }

  private static func released(_ token: RowsToken) {
    state.withLock { $0.fresh.released(token: token.id) }
  }

  /// The session card started or stopped moving (the drawer's spring).
  static func cardMoving(_ moving: Bool) {
    guard isEnabled else { return }
    let finished = state.withLock { state -> Switch? in
      state.cardMoving = moving
      guard !moving, var switching = state.switching, switching.waitsForCard, !switching.done else { return nil }
      switching.done = true
      state.switching = switching
      return switching
    }
    if let finished { finishSwitch(finished) }
  }

  /// The event stream that was live ended.
  static func streamLost() {
    guard isEnabled else { return }
    let begins = state.withLock { state -> Bool in
      defer { state.reconnectedAt = nil }
      return state.reconnect == nil
    }
    guard begins else { return }
    let interval = signposter.beginInterval("Reconnect")
    state.withLock { $0.reconnect = Interval(signpost: interval, start: .now()) }
  }

  /// The event stream connected.
  static func streamConnected() {
    guard isEnabled else { return }
    let lost = state.withLock { state -> Interval? in
      guard let reconnect = state.reconnect else { return nil }
      state.reconnectedAt = .now()
      return reconnect
    }
    if let lost { mark("perf_stream_reconnected", nil, since: lost.start) }
  }

  /// An older page of the session's history was requested.
  static func olderPageRequested(_ sessionID: String) {
    guard isEnabled else { return }
    let (beginsPage, beginsHistory) = state.withLock { ($0.olderPage[sessionID] == nil, $0.history[sessionID] == nil) }
    let page = beginsPage ? signposter.beginInterval("Older Page", id: signposter.makeSignpostID(), "\(sessionID, privacy: .public)") : nil
    let history = beginsHistory ? signposter.beginInterval("Long Session Load", id: signposter.makeSignpostID(), "\(sessionID, privacy: .public)") : nil
    state.withLock { state in
      if let page { state.olderPage[sessionID] = Interval(signpost: page, start: .now()) }
      if let history {
        // Measured from the tap that opened it, when it was one.
        let opened = state.switching.flatMap { $0.sessionID == sessionID ? $0.interval.start : nil }
        state.history[sessionID] = Interval(signpost: history, start: opened ?? .now())
      }
    }
  }

  /// The older page's answer was applied; `exhausted` when it was the oldest.
  static func olderPageApplied(_ sessionID: String, exhausted: Bool, failed: Bool) {
    guard isEnabled else { return }
    DispatchQueue.main.async {
      let (page, history) = state.withLock { state in
        (state.olderPage.removeValue(forKey: sessionID), exhausted ? state.history.removeValue(forKey: sessionID) : nil)
      }
      if let page {
        signposter.endInterval("Older Page", page.signpost, "\(failed ? "failed" : "loaded")")
        if !failed { mark("perf_older_page", sessionID, since: page.start, values: ["exhausted": exhausted ? 1 : 0]) }
      }
      if let history {
        signposter.endInterval("Long Session Load", history.signpost)
        mark("perf_history_complete", sessionID, since: history.start)
      }
    }
  }

  // MARK: Fresh frames

  /// Counts display-link frames while a snapshot waits for an on-screen
  /// transcript: a handful per REST read, never otherwise.
  private static func wakeFrames() {
    if Thread.isMainThread {
      MainActor.assumeIsolated { PerfFrames.shared.wake() }
    } else {
      DispatchQueue.main.async { MainActor.assumeIsolated { PerfFrames.shared.wake() } }
    }
  }

  /// One display-link frame; false once nothing waits on screen.
  fileprivate static func frameTick() -> Bool {
    let now = DispatchTime.now()
    let (shown, waiting) = state.withLock { state in
      (state.fresh.nextFrame(), state.fresh.isWaiting)
    }
    for (sessionID, applied) in shown { freshRendered(sessionID, applied: applied, at: now) }
    return waiting
  }

  private static func freshRendered(_ sessionID: String, applied: DispatchTime, at now: DispatchTime) {
    let outcome = state.withLock { state -> FreshOutcome in
      var outcome = FreshOutcome()
      if let cold = state.cold {
        state.cold = nil
        outcome.cold = state.coldAbandoned ? nil : cold
        outcome.coldAbandoned = state.coldAbandoned ? cold : nil
      }
      if var switching = state.switching, switching.sessionID == sessionID, !switching.freshShown {
        switching.freshShown = true
        outcome.firstTimeline = switching.interval
        if state.cardMoving {
          switching.waitsForCard = true
        } else {
          switching.done = true
          outcome.switchDone = switching
        }
        state.switching = switching
      }
      // A reconnect ends on the session in front, not one kept behind it.
      if let reconnect = state.reconnect, let connected = state.reconnectedAt, applied >= connected,
         state.fresh.activeSessionID == sessionID {
        state.reconnect = nil
        state.reconnectedAt = nil
        outcome.reconnect = (reconnect, connected)
      }
      return outcome
    }
    signposter.emitEvent("Timeline Fresh", "\(sessionID, privacy: .public)")
    if let cold = outcome.cold {
      signposter.endInterval("Cold Start", cold.signpost)
      var values = ["sinceInitMs": milliseconds(from: cold.start, to: now)]
      if let started = processStart { values["ms"] = Int((Date().timeIntervalSince(started) * 1_000).rounded()) }
      LabMarks.mark("perf_cold_first_timeline", sessionID: sessionID, values: values)
      LabMarks.mark("perf_first_timeline", sessionID: sessionID, values: ["ms": values["ms"] ?? values["sinceInitMs"]!])
    }
    if let abandoned = outcome.coldAbandoned { signposter.endInterval("Cold Start", abandoned.signpost, "abandoned") }
    if let first = outcome.firstTimeline { mark("perf_first_timeline", sessionID, since: first.start) }
    if let done = outcome.switchDone { finishSwitch(done) }
    if let (reconnect, connected) = outcome.reconnect {
      signposter.endInterval("Reconnect", reconnect.signpost)
      mark("perf_reconnect_fresh", sessionID, since: reconnect.start, values: ["afterConnectMs": milliseconds(from: connected, to: now)])
    }
  }

  private static func finishSwitch(_ switching: Switch) {
    signposter.endInterval("Session Switch", switching.interval.signpost)
    mark("perf_switch_complete", switching.sessionID, since: switching.interval.start)
  }

  // MARK: State

  private struct Interval: Sendable {
    let signpost: OSSignpostIntervalState
    let start: DispatchTime
  }

  private struct Switch: Sendable {
    let sessionID: String
    let interval: Interval
    var rowsShown = false
    var freshShown = false
    var waitsForCard = false
    var done = false
  }

  private struct FreshOutcome {
    var cold: Interval?
    var coldAbandoned: Interval?
    var firstTimeline: Interval?
    var switchDone: Switch?
    var reconnect: (Interval, DispatchTime)?
  }

  private struct State: Sendable {
    var cold: Interval?
    var coldAbandoned = false
    var switching: Switch?
    var fresh = PerfFreshTracker()
    var cardMoving = false
    var reconnect: Interval?
    var reconnectedAt: DispatchTime?
    var olderPage: [String: Interval] = [:]
    var history: [String: Interval] = [:]
    var tokens = 0
  }

  private static let state = Mutex(State())

  fileprivate static func nextTokenID() -> Int {
    state.withLock { state in
      state.tokens += 1
      return state.tokens
    }
  }

  private static func mark(_ name: String, _ sessionID: String?, since start: DispatchTime, values: [String: Int] = [:]) {
    guard LabMarks.isEnabled else { return }
    LabMarks.mark(name, sessionID: sessionID, values: values.merging(["ms": milliseconds(from: start, to: .now())]) { $1 })
  }

  private static func milliseconds(from start: DispatchTime, to end: DispatchTime) -> Int {
    Int((Double(end.uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000).rounded())
  }

  /// When the kernel started this process, before dyld and `main`.
  private static let processStart: Date? = {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return nil }
    let started = info.kp_proc.p_un.__p_starttime
    return Date(timeIntervalSince1970: TimeInterval(started.tv_sec) + TimeInterval(started.tv_usec) / 1_000_000)
  }()
}

/// The display link behind `PerfTimeline`'s rendered frames, running only
/// while a snapshot waits for an on-screen transcript.
@MainActor
private final class PerfFrames: NSObject {
  fileprivate static let shared = PerfFrames()
  private var link: CADisplayLink?

  func wake() {
    guard link == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(tick))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  @objc private func tick() {
    guard !PerfTimeline.frameTick() else { return }
    link?.invalidate()
    link = nil
  }
}

/// Which applied REST snapshots are on screen yet: `PerfTimeline`'s rendered
/// frames, kept pure so tests can drive it frame by frame. A snapshot counts
/// at the first frame after a transcript that's on screen, with rows of the
/// session laid out, reported a configuration of that revision or newer
/// rendered in an earlier frame. Nothing counts on elapsed time alone.
nonisolated struct PerfFreshTracker: Sendable {
  struct Pending: Equatable, Sendable {
    let revision: Int
    let applied: DispatchTime
  }

  struct Transcript: Equatable, Sendable {
    var sessionID: String?
    var hasRows = false
    var visible = false
    /// When it last appeared, to tell which transcript is in front.
    var appearance = 0
    /// The revision of the configuration it last applied and laid out, and
    /// the frame count when it did.
    var rendered = 0
    var renderedFrame = 0
  }

  /// Sessions whose newest applied snapshot isn't on screen yet.
  private(set) var pending: [String: Pending] = [:]
  private(set) var transcripts: [Int: Transcript] = [:]
  private(set) var frame = 0
  private var revision = 0
  private var appearances = 0

  /// A snapshot of the session was applied; returns its revision.
  mutating func applied(_ sessionID: String, at time: DispatchTime) -> Int {
    revision += 1
    pending[sessionID] = Pending(revision: revision, applied: time)
    return revision
  }

  mutating func rendered(_ sessionID: String, revision: Int?, token: Int) {
    transcripts[token, default: Transcript()].sessionID = sessionID
    transcripts[token]?.rendered = revision ?? 0
    transcripts[token]?.renderedFrame = frame
  }

  mutating func rowsShown(_ sessionID: String, token: Int) {
    transcripts[token, default: Transcript()].sessionID = sessionID
    transcripts[token]?.hasRows = true
  }

  mutating func rowsHidden(token: Int) { transcripts[token]?.hasRows = false }

  mutating func appeared(token: Int) {
    appearances += 1
    transcripts[token, default: Transcript()].visible = true
    transcripts[token]?.appearance = appearances
  }

  mutating func disappeared(token: Int) { transcripts[token]?.visible = false }

  mutating func released(token: Int) { transcripts[token] = nil }

  /// A transcript on screen has laid out the session's rows.
  func showsRows(of sessionID: String) -> Bool {
    transcripts.values.contains { $0.visible && $0.hasRows && $0.sessionID == sessionID }
  }

  /// The session of the transcript that appeared last and is still on screen.
  var activeSessionID: String? {
    transcripts.values.filter(\.visible).max { $0.appearance < $1.appearance }?.sessionID
  }

  /// A pending snapshot's session is on screen, so frames are worth counting.
  var isWaiting: Bool { pending.keys.contains(where: showsRows(of:)) }

  /// One display frame: the sessions whose pending snapshot it shows, with
  /// when each was applied.
  mutating func nextFrame() -> [(sessionID: String, applied: DispatchTime)] {
    frame += 1
    let shown = pending.filter { sessionID, snapshot in
      transcripts.values.contains {
        $0.visible && $0.hasRows && $0.sessionID == sessionID
          && $0.rendered >= snapshot.revision && $0.renderedFrame < frame
      }
    }
    for sessionID in shown.keys { pending[sessionID] = nil }
    return shown.map { ($0.key, $0.value.applied) }.sorted { $0.sessionID < $1.sessionID }
  }
}
