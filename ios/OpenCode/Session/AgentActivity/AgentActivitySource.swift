import Foundation
import Synchronization
import SwiftUI

/// Tool calls and output chunks seen so far; a glyph reacts to the difference.
nonisolated struct AgentActivityCounts: Equatable, Sendable {
  var tool = 0
  var output = 0

  func since(_ old: AgentActivityCounts) -> AgentActivityCounts {
    AgentActivityCounts(tool: max(0, tool - old.tool), output: max(0, output - old.output))
  }
}

/// What the app knows about one subagent from its parent: the subagent
/// tool call's phase, its session, and whether it waits on the user.
nonisolated struct SubagentActivity: Equatable, Sendable {
  enum Phase: Equatable, Sendable {
    /// The call's input is still streaming, or its session isn't known yet.
    case spawning
    case running
    case done
    case failed
    /// Not running: a session at rest, as the Session sheet shows it.
    case idle
  }

  var sessionID: String?
  var phase: Phase
  var needsInput = false

  /// The state at `now`. Done, Failed, Waiting for Input and Handing Off
  /// come straight from the app's state; the rest are derived from the
  /// subagent's own live events (`AgentActivityLedger`), which the app
  /// otherwise doesn't keep for sessions it isn't showing:
  /// - Starting Up: its run started in the last 1.4 s.
  /// - Handing Off: the call is still being written, or the subagent began
  ///   spawning a subagent of its own in the last 2.6 s.
  /// - Streaming Output: text arrived in the last 0.8 s.
  /// - Tool Burst: a tool was called in the last 2 s.
  /// - Long Work: running, with no live event for 8 s (one long step).
  /// - Thinking: otherwise, reasoning included.
  func activity(at now: TimeInterval) -> AgentActivity {
    switch phase {
    case .failed: return .failed
    case .done: return .done
    case .spawning: return needsInput ? .waiting : .handoff
    case .idle: return needsInput ? .waiting : .idle
    case .running: break
    }
    if needsInput { return .waiting }
    guard let sessionID else { return .handoff }
    guard let record = AgentActivityLedger.shared.record(sessionID) else { return .thinking }
    if let spawned = record.spawnedAt, now - spawned < 2.6 { return .handoff }
    if let started = record.startedAt, now - started < 1.4 { return .startup }
    if let text = record.textAt, now - text < 0.8 { return .streaming }
    if let tool = record.toolAt, now - tool < 2 { return .tool }
    if record.isActive, now - record.activityAt > 8 { return .longWork }
    return .thinking
  }

  var counts: AgentActivityCounts {
    sessionID.flatMap { AgentActivityLedger.shared.record($0)?.counts } ?? AgentActivityCounts()
  }
}

/// The main session's run, as the orb beside its Working line shows it:
/// Starting Up as the run begins, Thinking while it works, Waiting for Input
/// on a pending request, and Done or Failed for the brief flash after. While
/// Stop is on its way the line reads Stopping… and the orb holds still.
nonisolated struct WorkingActivity: Equatable, Sendable {
  enum Phase: Equatable, Sendable {
    case running
    case stopping
    case done
    case failed
  }

  var phase: Phase = .running
  /// When this screen saw the run start; nil when it opened onto one already going.
  var startedAt: TimeInterval?
  var needsInput = false
  /// Which cached orb draws it (`WorkingRun.key`).
  var key: String?
  /// Done or Failed: when the flash began, and whether the line then hands
  /// off to the reply's copy button (a turn with no reply text has none).
  var finaleStartedAt: TimeInterval?
  var handsOffToCopy = false
  var finaleDuration: TimeInterval = WorkingRun.finale
  var handoffDuration: TimeInterval = WorkingRun.handoff
  /// The server will retry the run's failed step: the line counts down to it.
  var retry: OpenCodeRunRetry? = nil
  /// Server Flow: the server dropped, so the run's state is only last known;
  /// the orb holds still until it answers.
  var isHeld = false

  /// Subagents' Starting Up lasts as long.
  static let startup: TimeInterval = 1.4
  /// The orb plays Done or Failed this much faster, so the flash lands
  /// inside the shorter finale, as the prototype's does.
  static var finaleRate: Double { 1.2 / max(0.05, WorkingRun.finale) }

  /// How far the handoff has gone (0…1): nothing during the flash.
  func handoff(at now: TimeInterval) -> Double {
    guard let finaleStartedAt else { return 0 }
    return min(1, max(0, (now - finaleStartedAt - finaleDuration) / max(0.05, handoffDuration)))
  }

  var title: String { title(at: Date()) }

  func title(at now: Date) -> String {
    if phase == .stopping { return "Stopping…" }
    if needsInput { return "Needs your input" }
    // Past its time the attempt is under way, and the run reads as Working.
    if phase == .running, let retry, retry.at > now.addingTimeInterval(-1) { return retry.title(at: now) }
    return "Working"
  }

  /// The pending retry of the last turn's failed step, if the server set one.
  static func retry(in items: [OpenCodeTranscriptItem]) -> OpenCodeRunRetry? {
    for item in items.reversed() {
      switch item {
      case let .runRetry(_, retry): return retry
      case .userText, .userImages, .userFiles, .runError: return nil
      default: continue
      }
    }
    return nil
  }

  func activity(at now: TimeInterval) -> AgentActivity {
    switch phase {
    case .done: return .done
    case .failed: return .failed
    case .stopping: return .idle
    case .running: break
    }
    if needsInput { return .waiting }
    if let startedAt, now - startedAt < Self.startup { return .startup }
    return .thinking
  }
}

/// The Working line's handoff to the reply's copy button, from the
/// prototype (D-25 A): the indicator blurs and shrinks toward the copy
/// glyph's centre while the glyph sharpens in, overlapping in the middle.
/// Under Reduce Motion it's a cross-fade.
nonisolated struct WorkingHandoffPose: Equatable, Sendable {
  var indicatorOpacity: Double
  var indicatorBlur: Double
  var indicatorScale: Double
  var copyOpacity: Double
  var copyBlur: Double
  var copyScale: Double

  static let blur = 6.0

  init(progress m: Double, handsOffToCopy: Bool, reduceMotion: Bool) {
    func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
    func ease(_ x: Double) -> Double { let x = clamp(x); return x * x * (3 - 2 * x) }
    func easeOut(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 3) }
    let out = clamp(m / 0.7)
    let into = handsOffToCopy ? clamp((m - 0.25) / 0.75) : 0
    if reduceMotion {
      self.init(indicatorOpacity: 1 - out, indicatorBlur: 0, indicatorScale: 1, copyOpacity: into, copyBlur: 0, copyScale: 1)
    } else {
      self.init(
        indicatorOpacity: 1 - ease(out), indicatorBlur: Self.blur * out, indicatorScale: 1 - 0.5 * ease(out),
        copyOpacity: easeOut(into), copyBlur: Self.blur * (1 - into), copyScale: 0.6 + 0.4 * easeOut(into)
      )
    }
  }

  init(indicatorOpacity: Double, indicatorBlur: Double, indicatorScale: Double, copyOpacity: Double, copyBlur: Double, copyScale: Double) {
    self.indicatorOpacity = indicatorOpacity
    self.indicatorBlur = indicatorBlur
    self.indicatorScale = indicatorScale
    self.copyOpacity = copyOpacity
    self.copyBlur = copyBlur
    self.copyScale = copyScale
  }
}

/// The main session's run as its Working line tells it, recorded by
/// `SessionFeature` in the action that starts or ends the run, so the first
/// frame after either is already right: a run this screen saw start (its
/// Starting Up), and once a run with a turn behind it ends, its brief Done or
/// Failed flash. Purely visual: sending and the composer read `isRunning`.
/// It holds no clock; the view times each event from when it first draws it
/// and reports it played out, and lets it go on its own if that never comes.
nonisolated struct WorkingRun: Equatable, Sendable {
  /// How long the Done or Failed flash holds the line (D-25 A, `prototypes/orb-lab/working.html`).
  static var finale: TimeInterval { TranscriptTunables.workingFinale.value }
  /// Then the line hands off to the reply's copy button in the same row.
  static var handoff: TimeInterval { TranscriptTunables.workingHandoff.value }
  /// How long a run that ended with nothing new waits for its settlement
  /// read: a provider error before any text only arrives with it.
  static let settle: TimeInterval = 1.5

  enum Outcome: Equatable, Sendable {
    case done
    case failed
    case interrupted
  }

  struct Finale: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
      /// The run ended with nothing new yet; the settlement read decides.
      case pending
      case done
      case failed
    }

    var id: Int
    var kind: Kind
    /// The turn it ends: the last user item when the run ended.
    var turn: String?
    var finaleDuration: TimeInterval = WorkingRun.finale
    var handoffDuration: TimeInterval = WorkingRun.handoff

    var duration: TimeInterval { kind == .pending ? WorkingRun.settle : finaleDuration + handoffDuration }
  }

  /// What the run's transitions are read from.
  struct Signal: Equatable, Sendable {
    var sessionID: String?
    var isRunning: Bool
    var isInterrupting: Bool
    /// The last user item, and the last item the server wrote.
    var turn: String?
    var answer: String?

    init(sessionID: String?, isRunning: Bool, isInterrupting: Bool, items: [OpenCodeTranscriptItem]) {
      self.sessionID = sessionID
      self.isRunning = isRunning
      self.isInterrupting = isInterrupting
      turn = WorkingRun.lastUserItem(in: items)
      answer = WorkingRun.lastServerItem(in: items)
    }
  }

  /// Numbers starts and finales; it carries over when a screen swaps
  /// details in place, so with the detail's navigation ID it names each one.
  var counter = 0
  /// The run this screen saw start, until its Starting Up has played; nil
  /// when it opened onto one already going.
  var startID: Int?
  var finale: Finale?
  /// The orb's cache key: the session's ID, or the draft's run until its
  /// session exists, so the hand-off keeps the orb mid-gesture.
  var key: String?
  /// This screen saw the run start, with the turn and last server item then:
  /// a run that added none (a failed or cancelled send) has no turn to flash for.
  var sawStart = false
  var startTurn: String?
  var baseline: String?
  /// The session is running again only because of the finished run's own
  /// trailing events: not a new run.
  var trailing = false

  /// Before a content batch marks the session running: is it the end of the
  /// run that just finished, or the start of another?
  mutating func batchArriving(_ events: [OpenCodeLiveContentEvent], sessionID: String?, isRunning: Bool, items: [OpenCodeTranscriptItem]) {
    guard !isRunning || trailing else { return }
    // Looked up only when a finale could be trailing: it reads the rows.
    func known() -> Bool {
      events.allSatisfy { event in
        if case .stepStarted = event { return false }
        return items.reversed().contains { $0.id.hasPrefix(event.messageID) }
      }
    }
    if !isRunning {
      let trails = finale != nil && known()
      if trailing != trails { trailing = trails }
    } else if trailing, !known() {
      // A new step: it was a new run after all.
      start(Signal(sessionID: sessionID, isRunning: true, isInterrupting: false, items: items))
    }
  }

  mutating func update(from old: Signal, to new: Signal, items: [OpenCodeTranscriptItem], failedSends: Set<String>) {
    if let previous = old.sessionID, previous != new.sessionID {
      // Another session: this screen saw none of its run start or end.
      self = WorkingRun(counter: counter)
      return
    }
    // A new message while the last run's flash plays on: its run started
    // before the message arrived.
    if new.isRunning, old.isRunning, let finale, new.turn != finale.turn {
      start(new)
      return
    }
    // The settlement read brought the run's answer or its error.
    if !new.isRunning, finale?.kind == .pending, new.answer != baseline {
      resolve(items, turn: new.turn)
      return
    }
    guard old.isRunning != new.isRunning else { return }
    if new.isRunning {
      if !trailing { start(new) }
      return
    }
    // The trailing events are over; the flash plays on.
    if trailing {
      trailing = false
      return
    }
    // Stop was tapped: the line leaves at once. The run's end clears the flag
    // in the same action, so it's read from before.
    guard !old.isInterrupting else { return }
    guard !sawStart || new.answer != baseline else {
      // Nothing new yet. A failed send, or one cancelled before the server
      // took it, ran no turn; anything else waits for its settlement read.
      if let startTurn, failedSends.contains(startTurn) || !items.contains(where: { $0.id == startTurn }) { return }
      counter += 1
      finale = Finale(id: counter, kind: .pending, turn: new.turn)
      return
    }
    resolve(items, turn: new.turn)
  }

  private mutating func start(_ signal: Signal) {
    counter += 1
    startID = counter
    finale = nil
    trailing = false
    sawStart = true
    startTurn = signal.turn
    baseline = signal.answer
    if key == nil { key = signal.sessionID ?? "draft-\(counter)" }
  }

  private mutating func resolve(_ items: [OpenCodeTranscriptItem], turn: String?) {
    switch Self.outcome(of: items) {
    case .done?:
      counter += 1
      finale = Finale(id: counter, kind: .done, turn: turn)
    case .failed?:
      counter += 1
      finale = Finale(id: counter, kind: .failed, turn: turn)
    case .interrupted?, nil:
      finale = nil
    }
  }

  static func token(navigationID: Int, id: Int) -> String { "\(navigationID)|\(id)" }

  /// Starting Up or the finale has played out: a remount doesn't replay it.
  mutating func elapsed(_ id: Int) {
    if startID == id { startID = nil }
    if finale?.id == id { finale = nil }
  }

  /// How the last turn ended: Failed when it carries a run error, unless the
  /// run was stopped (a neutral end); Done when the server answered; nil when
  /// it didn't (a send that failed or never reached it). An answer after an
  /// error (a later run in the same turn) is Done: the error was an earlier run's.
  static func outcome(of items: [OpenCodeTranscriptItem]) -> Outcome? {
    var answered = false
    for item in items.reversed() {
      switch item {
      case .userText, .userImages, .userFiles:
        return answered ? .done : nil
      case let .runError(_, error):
        if answered { return .done }
        return error.isStop ? .interrupted : .failed
      case let .info(id, text) where id.hasSuffix("-error"):
        if answered { return .done }
        // A transcript cached before run errors had their own row.
        return text == OpenCodeClient.stoppedRunText || text.hasPrefix("Run failed: aborted") ? .interrupted : .failed
      case .assistantMarkdown, .tool, .compaction:
        answered = true
      default:
        continue
      }
    }
    return answered ? .done : nil
  }

  static func lastUserItem(in items: [OpenCodeTranscriptItem]) -> String? {
    items.last { item in
      switch item {
      case .userText, .userImages, .userFiles: true
      default: false
      }
    }?.id
  }

  static func lastServerItem(in items: [OpenCodeTranscriptItem]) -> String? {
    items.last { item in
      switch item {
      case .assistantMarkdown, .tool, .compaction, .runError: true
      case let .info(id, _): id.hasSuffix("-error")
      default: false
      }
    }?.id
  }
}

/// Where a glyph's state comes from.
nonisolated enum AgentActivitySource: Equatable, Sendable {
  /// Work with no finer signal: Thinking.
  case running
  /// The main session's run, beside its Working line.
  case session(WorkingActivity)
  case subagent(SubagentActivity)
  /// The background-work capsule: its most telling subagent, else its shells.
  case summary(subagents: [SubagentActivity], shells: Int)
  /// The lab's large preview.
  case lab

  /// The background-work capsule's: its subagents, running, and its shells.
  static func summary(agents: [OpenCodeSession], shells: [OpenCodeShell], waiting: Set<String>) -> AgentActivitySource {
    .summary(
      subagents: agents.map { SubagentActivity(sessionID: $0.id, phase: .running, needsInput: waiting.contains($0.id)) },
      shells: shells.count
    )
  }

  /// Most telling first, for a summary of several.
  private static let priority: [AgentActivity] = [.waiting, .failed, .handoff, .startup, .tool, .streaming, .longWork, .thinking, .done, .idle]

  @MainActor
  func activity(at now: TimeInterval, lab: AgentActivityOverride?) -> AgentActivity {
    if let lab, followsLab { return lab.activity(at: now) }
    switch self {
    case .running, .lab: return .thinking
    case let .session(working): return working.activity(at: now)
    case let .subagent(subagent): return subagent.activity(at: now)
    case let .summary(subagents, shells):
      return leading(subagents, at: now)?.activity ?? (shells > 0 ? .streaming : .idle)
    }
  }

  @MainActor
  func counts(at now: TimeInterval, lab: AgentActivityOverride?) -> AgentActivityCounts {
    if let lab, followsLab { return lab.counts(at: now) }
    switch self {
    case .running, .session, .lab: return AgentActivityCounts()
    case let .subagent(subagent): return subagent.counts
    case let .summary(subagents, _): return leading(subagents, at: now)?.subagent.counts ?? AgentActivityCounts()
    }
  }

  private var followsLab: Bool {
    switch self {
    case .subagent, .summary, .lab: true
    case .running, .session: false
    }
  }

  private func leading(_ subagents: [SubagentActivity], at now: TimeInterval) -> (subagent: SubagentActivity, activity: AgentActivity)? {
    subagents.map { ($0, $0.activity(at: now)) }
      .min { Self.priority.firstIndex(of: $0.1) ?? 99 < Self.priority.firstIndex(of: $1.1) ?? 99 }
  }
}

/// A small projection of every session's live events, outside the reducers:
/// when each run started, and when it last streamed text, called a tool, or
/// began spawning a subagent. The event stream records into it as events
/// arrive; glyphs read it while they draw.
nonisolated final class AgentActivityLedger: Sendable {
  static let shared = AgentActivityLedger()

  struct Record: Sendable {
    var isActive = false
    var startedAt: TimeInterval?
    var activityAt: TimeInterval
    var textAt: TimeInterval?
    var toolAt: TimeInterval?
    var spawnedAt: TimeInterval?
    var counts = AgentActivityCounts()
  }

  private let records = Mutex<[String: Record]>([:])

  func record(_ sessionID: String) -> Record? { records.withLock { $0[sessionID] } }

  func record(_ event: OpenCodeServerEvent, at now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
    switch event {
    case let .executionStarted(sessionID):
      update(sessionID, now) { $0.isActive = true; $0.startedAt = now }
    case let .executionEnded(sessionID):
      update(sessionID, now) { $0.isActive = false }
    case let .contentBatch(sessionID, events):
      update(sessionID, now) { record in
        // Its own events mean it's running, even when its start came before
        // the stream connected.
        record.isActive = true
        var output = false
        for event in events {
          switch event {
          case .textDelta: output = true
          case .toolCalled:
            record.toolAt = now
            record.counts.tool += 1
          case let .toolInputStarted(_, _, name) where name == "subagent" || name == "task":
            record.spawnedAt = now
          default: break
          }
        }
        if output {
          record.textAt = now
          record.counts.output += 1
        }
      }
    default: break
    }
  }

  private func update(_ sessionID: String, _ now: TimeInterval, _ change: (inout Record) -> Void) {
    records.withLock { records in
      var record = records[sessionID] ?? Record(activityAt: now)
      record.activityAt = now
      change(&record)
      records[sessionID] = record
      // Sessions come and go; keep the projection small.
      if records.count > 256, let stale = records.min(by: { $0.value.activityAt < $1.value.activityAt })?.key {
        records[stale] = nil
      }
    }
  }
}

/// The lab's hold on subagent glyphs: one state, or the prototype's showcase
/// of three turns.
nonisolated struct AgentActivityOverride: Equatable, Sendable {
  enum Mode: Equatable, Sendable {
    case state(AgentActivity)
    case showcase
  }

  var mode: Mode
  var start: TimeInterval

  func activity(at now: TimeInterval) -> AgentActivity {
    switch mode {
    case let .state(activity): activity
    case .showcase: AgentActivityShowcase.segment(at: max(0, now - start)).activity
    }
  }

  /// Tool calls and output in the prototype's steady rhythms (three calls
  /// every 2.2 s, five chunks every 2.1 s), or the showcase's own events.
  func counts(at now: TimeInterval) -> AgentActivityCounts {
    let t = max(0, now - start)
    switch mode {
    case .state(.tool): return AgentActivityCounts(tool: Self.rhythm(t, period: 2.2, at: [0.15, 0.4, 0.65]))
    case .state(.streaming): return AgentActivityCounts(output: Self.rhythm(t, period: 2.1, at: [0.1, 0.4, 0.7, 1.0, 1.3]))
    case .state: return AgentActivityCounts()
    case .showcase: return AgentActivityShowcase.counts(at: t)
    }
  }

  private static func rhythm(_ t: Double, period: Double, at offsets: [Double]) -> Int {
    let cycles = (t / period).rounded(.down)
    let phase = t - cycles * period
    return Int(cycles) * offsets.count + offsets.filter { $0 <= phase }.count
  }
}

/// The prototype's showcase (`activity-glyph/index.html`, TURNS): a turn
/// that finishes, one that fails, one that hands off, with tool calls in
/// bursts and output in chunks fixed per segment, looping.
nonisolated enum AgentActivityShowcase {
  struct Segment: Sendable { var activity: AgentActivity; var at: Double; var duration: Double }
  struct Timeline: Sendable { var segments: [Segment]; var tools: [Double]; var outputs: [Double]; var length: Double }

  static let turns: [[(AgentActivity, Double)]] = [
    [(.idle, 1.2), (.startup, 1.4), (.thinking, 2.2), (.tool, 2.0), (.streaming, 2.6), (.thinking, 1.2), (.waiting, 3.0),
     (.thinking, 1.4), (.longWork, 4.2), (.streaming, 2.2), (.done, 2.4), (.idle, 1.2)],
    [(.startup, 1.2), (.thinking, 1.6), (.tool, 1.6), (.streaming, 2.2), (.failed, 2.6), (.idle, 1.2)],
    [(.startup, 1.2), (.thinking, 1.8), (.tool, 1.4), (.handoff, 2.8), (.idle, 1.4)],
  ]

  static let timeline: Timeline = {
    var seed = 3
    func rnd() -> Double { seed = (seed * 16807) % 2147483647; return Double(seed) / 2147483647 }
    var timeline = Timeline(segments: [], tools: [], outputs: [], length: 0)
    for turn in turns {
      for (activity, duration) in turn {
        let at = timeline.length
        if activity == .tool {
          var t = 0.08
          while t < duration - 0.1 {
            let n = 2 + Int((rnd() * 3).rounded(.down))
            var i = 0
            while i < n, t < duration - 0.1 { timeline.tools.append(at + t); t += 0.14 + rnd() * 0.22; i += 1 }
            t += 0.5 + rnd() * 0.5
          }
        }
        if activity == .streaming {
          var t = 0.06
          while t < duration - 0.05 { timeline.outputs.append(at + t); t += rnd() < 0.8 ? 0.1 + rnd() * 0.2 : 0.4 + rnd() * 0.4 }
        }
        timeline.segments.append(Segment(activity: activity, at: at, duration: duration))
        timeline.length += duration
      }
    }
    return timeline
  }()

  static func segment(at t: Double) -> Segment {
    let local = t.truncatingRemainder(dividingBy: timeline.length)
    return timeline.segments.last { local >= $0.at } ?? timeline.segments[0]
  }

  static func counts(at t: Double) -> AgentActivityCounts {
    let loops = Int((t / timeline.length).rounded(.down)), local = t - Double(loops) * timeline.length
    return AgentActivityCounts(
      tool: loops * timeline.tools.count + timeline.tools.filter { $0 <= local }.count,
      output: loops * timeline.outputs.count + timeline.outputs.filter { $0 <= local }.count
    )
  }
}

/// Debug builds let the session lab drive subagent glyphs through Darwin
/// notifications: `ai.opencode.lab.activity.<state>` holds one state,
/// `.showcase` plays the showcase, `.live` lets go, and `.preview` toggles a
/// 120 pt glyph over the session.
@MainActor
@Observable
final class AgentActivityLab {
  static let shared = AgentActivityLab()

  var override: AgentActivityOverride?
  var showsPreview = false

#if DEBUG
  static func installLabBridge() {
    let names = AgentActivity.allCases.map(\.rawValue) + ["showcase", "live", "preview"]
    LabDarwinNotifications.observe(names.map { "ai.opencode.lab.activity." + $0 }) { AgentActivityLab.shared.handle($0) }
  }

  private func handle(_ name: String) {
    let command = String(name.dropFirst("ai.opencode.lab.activity.".count))
    let now = Date.timeIntervalSinceReferenceDate
    switch command {
    case "live": override = nil
    case "preview": showsPreview.toggle()
    case "showcase": override = AgentActivityOverride(mode: .showcase, start: now)
    default:
      guard let activity = AgentActivity(rawValue: command) else { return }
      override = AgentActivityOverride(mode: .state(activity), start: now)
    }
  }
#endif
}
