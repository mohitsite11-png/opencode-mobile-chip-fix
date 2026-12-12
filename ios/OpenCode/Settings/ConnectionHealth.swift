import Foundation

/// The Settings connection card's model (`prototypes/settings-connection`, round 4,
/// A · Monitor sweep): one beat per health check, drawn like an EKG, and the
/// status the card shows. The status follows the trace, not the network, so
/// it lags the link by a beat: a measured state lands on its beat's spike,
/// Reconnecting when the first unanswered check would have been answered,
/// Unstable when a check goes unanswered. Offline, Sign-in failed and
/// Switching show at once.
/// Times are seconds on one monotonic clock (`CACurrentMediaTime`).
nonisolated struct ConnectionHealth: Equatable, Sendable {
  /// The app's connection, as Home reports it.
  enum Link: Equatable, Sendable {
    case connected, reconnecting, offline
    /// The server refused the saved credentials (a 401): offline until the
    /// server is edited, since retrying them can't help.
    case rejected
    case switching(to: String)

    /// No checks run and the trace lies flat.
    var isDown: Bool { self == .offline || self == .rejected }
  }

  /// What the card says.
  enum Status: String, Equatable, Sendable, CaseIterable {
    case connected, slow, unstable, reconnecting, offline, signInFailed, switching
  }

  enum Outcome: Equatable, Sendable {
    case pending
    case answered(milliseconds: Int)
    case unanswered
  }

  /// One health check: the P wave when the request leaves, the spike when
  /// the answer comes back.
  struct Beat: Equatable, Sendable {
    var id: Int
    var time: Double
    var outcome: Outcome
  }

  struct Display: Equatable, Sendable {
    var status: Status
    /// The round trip shown: the rolling average of the recent answered
    /// checks (`averageMilliseconds`), so one slow answer doesn't jolt it.
    var milliseconds: Int? = nil
    /// The server being switched to.
    var target: String? = nil
  }

  /// A display change waiting for its moment on the trace.
  struct Change: Equatable, Sendable {
    var at: Double
    var display: Display
  }

  /// A round trip at or above this reads as Slow.
  static let slowMilliseconds = 300
  /// A check not answered by then is a dropped beat.
  static let answerDeadline = 1.2
  /// Checks while connected, and while reconnecting.
  static let cadence = 2.0, reconnectingCadence = 1.5
  /// One pass of the pen across the scope.
  static let sweep = 4.5
  /// Switching sweeps the old trace clear in this long.
  static let eraseDuration = 0.7
  /// Reconnecting lands when the first unanswered check would have been answered.
  static let reconnectingDelay = 0.45
  /// Resolved checks that judge the line: any drop among them is Unstable.
  static let judged = 5
  /// Answered checks the shown round trip averages, like a game's ping:
  /// about six seconds at the connected cadence.
  static let averaged = 3

  private(set) var link: Link
  private(set) var linkSince: Double
  private(set) var beats: [Beat] = []
  /// When the link went offline, and came back (nil while it still is).
  private(set) var offline: [OfflineSpan] = []
  private(set) var display: Display
  private(set) var changes: [Change] = []
  private(set) var lastCheck: Double?
  /// Where the pen starts its passes; Switching restarts it at the left.
  private(set) var sweepOrigin: Double
  private(set) var previousOrigin: Double
  /// The trace before this is gone (Switching cleared it).
  private(set) var clearAt = -Double.infinity
  private(set) var eraseStart: Double?
  private var checkDue: Double?
  private var nextID = 0
  /// The last `averaged` answered round trips since the link connected,
  /// oldest first. Settings opens with the number it last showed for this
  /// server as the first, so the first check doesn't jump from it.
  private(set) var recentMilliseconds: [Int] = []

  struct OfflineSpan: Equatable, Sendable {
    var start: Double
    var end: Double?
    func contains(_ t: Double) -> Bool { t >= start && t < (end ?? .infinity) }
  }

  init(link: Link, at t: Double, milliseconds: Int? = nil) {
    self.link = link
    linkSince = t
    sweepOrigin = t - Self.sweep * 0.7
    previousOrigin = sweepOrigin
    // Opening onto a connection shows where it is at once; there's no trace to wait for yet.
    display = Display(status: Self.status(of: link), milliseconds: link == .connected ? milliseconds : nil, target: link.target)
    recentMilliseconds = display.milliseconds.map { [$0] } ?? []
    if link.isDown { offline = [OfflineSpan(start: -.infinity)] }
  }

  private static func status(of link: Link) -> Status {
    switch link {
    case .connected: .connected
    case .reconnecting: .reconnecting
    case .offline: .offline
    case .rejected: .signInFailed
    case .switching: .switching
    }
  }

  // MARK: Inputs

  mutating func setLink(_ new: Link, at t: Double) {
    guard new != link else { return }
    let old = link
    link = new
    linkSince = t
    recentMilliseconds = []
    if old.isDown, !new.isDown, let last = offline.indices.last { offline[last].end = t }
    switch new {
    case .offline, .rejected:
      if !old.isDown { offline.append(OfflineSpan(start: t)) }
      changes = []
      display = Display(status: Self.status(of: new), milliseconds: nil, target: nil)
    case let .switching(target):
      changes = []
      display = Display(status: .switching, milliseconds: nil, target: target)
      // The old trace sweeps clear, then the pen starts again at the left.
      previousOrigin = origin(at: t)
      eraseStart = t
      clearAt = t + Self.eraseDuration
      sweepOrigin = clearAt
    case .connected:
      // Check at once; Connected lands on the first full beat. A Reconnecting
      // still waiting for its moment is stale: the link came back first.
      changes.removeAll { $0.display.status == .reconnecting }
      checkDue = t + 0.15
    case .reconnecting:
      changes = []
      checkDue = t + 0.3
    }
  }

  /// A health check leaves now. Returns its beat's ID.
  mutating func beginCheck(at t: Double) -> Int {
    nextID += 1
    beats.append(Beat(id: nextID, time: t, outcome: .pending))
    lastCheck = t
    checkDue = nil
    if link == .reconnecting, display.status != .reconnecting,
       !changes.contains(where: { $0.display.status == .reconnecting }) {
      schedule(Change(at: t + Self.reconnectingDelay, display: Display(status: .reconnecting, milliseconds: nil, target: nil)))
    }
    let keep = t - Self.sweep * 2.2
    beats.removeAll { $0.time < keep }
    offline.removeAll { ($0.end ?? .infinity) < keep }
    return nextID
  }

  /// The check `id` was answered in `milliseconds`, now. A late answer, past
  /// the deadline, stays a dropped beat.
  mutating func answer(_ id: Int, milliseconds: Int, at t: Double) {
    guard let index = beats.firstIndex(where: { $0.id == id }), beats[index].outcome == .pending,
          t - beats[index].time <= Self.answerDeadline
    else { return }
    beats[index].outcome = .answered(milliseconds: milliseconds)
    // Reconnecting holds until Home reconnects; the answer only draws its spike.
    guard link == .connected else { return }
    // A check that left before this connection says nothing about its round trip.
    if beats[index].time >= linkSince {
      recentMilliseconds = Array((recentMilliseconds + [milliseconds]).suffix(Self.averaged))
    }
    let shape = BeatShape(milliseconds: milliseconds)
    schedule(Change(
      at: max(t, beats[index].time + shape.spike),
      display: Display(status: measuredStatus(), milliseconds: averageMilliseconds ?? milliseconds, target: nil)
    ))
  }

  /// The check `id` failed outright (no answer will come).
  mutating func fail(_ id: Int, at t: Double) {
    guard let index = beats.firstIndex(where: { $0.id == id }), beats[index].outcome == .pending else { return }
    resolveUnanswered(index, at: max(t, beats[index].time))
  }

  /// Drops overdue checks and applies the changes now due. True when the
  /// display changed.
  @discardableResult
  mutating func advance(to t: Double) -> Bool {
    for index in beats.indices where beats[index].outcome == .pending && t - beats[index].time > Self.answerDeadline {
      resolveUnanswered(index, at: beats[index].time + Self.answerDeadline)
    }
    let before = display
    while let first = changes.first, first.at <= t {
      display = first.display
      changes.removeFirst()
    }
    return display != before
  }

  private mutating func resolveUnanswered(_ index: Int, at t: Double) {
    beats[index].outcome = .unanswered
    // A drop while connected is Unstable; the number stays the last measured.
    // A check that left before this connection (while reconnecting, or to
    // the server switched from) says nothing about it, as in `measuredStatus`.
    guard link == .connected, beats[index].time >= linkSince else { return }
    schedule(Change(at: t, display: Display(status: .unstable, milliseconds: display.milliseconds, target: nil)))
  }

  private mutating func schedule(_ change: Change) {
    changes.append(change)
    changes.sort { $0.at < $1.at }
  }

  // MARK: Reading

  /// Connected, Slow or Unstable, from the checks since the link connected.
  func measuredStatus() -> Status {
    let resolved = beats.filter { $0.time >= linkSince && $0.outcome != .pending }.suffix(Self.judged)
    if resolved.contains(where: { $0.outcome == .unanswered }) { return .unstable }
    let recent = resolved.compactMap(\.milliseconds).suffix(3).sorted()
    guard !recent.isEmpty else { return .connected }
    return recent[(recent.count - 1) / 2] >= Self.slowMilliseconds ? .slow : .connected
  }

  /// The rolling average of `recentMilliseconds`, rounded; nil before any.
  /// Drops don't count: they show as Unstable, not as a number.
  var averageMilliseconds: Int? {
    guard !recentMilliseconds.isEmpty else { return nil }
    return Int((Double(recentMilliseconds.reduce(0, +)) / Double(recentMilliseconds.count)).rounded())
  }

  /// When the next check should leave; nil while offline or switching.
  var nextCheck: Double? {
    switch link {
    case .offline, .rejected, .switching: nil
    case .connected: checkDue ?? lastCheck.map { $0 + Self.cadence } ?? linkSince
    case .reconnecting: checkDue ?? lastCheck.map { $0 + Self.reconnectingCadence } ?? linkSince
    }
  }

  /// The next moment anything changes on its own: a check, a deadline, a
  /// display change, or the end of a switch's erase.
  var nextWake: Double? {
    var times = changes.map(\.at)
    times += beats.filter { $0.outcome == .pending }.map { $0.time + Self.answerDeadline + 0.01 }
    if let nextCheck { times.append(nextCheck) }
    return times.min()
  }

  /// Where the pen's passes start at `t`.
  func origin(at t: Double) -> Double { t >= clearAt ? sweepOrigin : previousOrigin }

  /// The trace is red only while the link is actually offline: once Retry
  /// starts, the flat stretch goes back to pearl.
  func isRed(at t: Double) -> Bool {
    link.isDown && offline.contains { $0.contains(t) }
  }

  func isOffline(at t: Double) -> Bool { offline.contains { $0.contains(t) } }
}

nonisolated extension ConnectionHealth.Link {
  var target: String? {
    if case let .switching(target) = self { return target }
    return nil
  }
}

nonisolated extension ConnectionHealth.Beat {
  var milliseconds: Int? {
    if case let .answered(milliseconds) = outcome { return milliseconds }
    return nil
  }
}

/// A beat's shape from its round trip: tall and crisp when fast, low and
/// wide when slow. The gap from the request (P wave) to the answer (QRS) is
/// the round trip, stretched to at least the prototype's PR interval, and
/// never shorter than the real wait, so the pen never draws a spike before
/// its answer has arrived.
nonisolated struct BeatShape: Equatable, Sendable {
  /// Seconds from the P wave to the QRS.
  var gap: Double
  /// How much wider than the fastest beat.
  var width: Double
  /// The R spike's height (1 is the tallest).
  var height: Double

  init(milliseconds: Int) {
    let rtt = Double(max(0, milliseconds))
    width = 1 + min(1.6, rtt / 280)
    gap = max(0.13 + min(0.4, rtt / 1300), rtt / 1000 + 0.03)
    height = 1 / (0.72 + 0.28 * width)
  }

  /// Seconds from the P wave to the R spike's peak.
  var spike: Double { gap + 0.032 * width }

  private static func gauss(_ x: Double, _ s: Double) -> Double { exp(-(x * x) / (2 * s * s)) }

  /// The trace `d` seconds after a check left: a P wave for the request and,
  /// once answered, the QRS and T wave.
  static func value(_ d: Double, _ outcome: ConnectionHealth.Outcome) -> Double {
    guard d >= 0, d <= ConnectionTrace.beatLength else { return 0 }
    var v = 0.2 * gauss(d - 0.07, 0.035)
    guard case let .answered(milliseconds) = outcome else { return v }
    let shape = BeatShape(milliseconds: milliseconds)
    let w = shape.width, p = shape.gap, r = shape.height
    v += -0.12 * gauss(d - p - 0.012 * w, 0.009 * w)
    v += r * gauss(d - p - 0.032 * w, 0.011 * w)
    v += -0.26 * r * gauss(d - p - 0.055 * w, 0.011 * w)
    v += 0.3 * gauss(d - p - 0.22 - 0.09 * w, 0.06 * w)
    return v
  }
}

/// The trace's height over time, from the beats.
nonisolated enum ConnectionTrace {
  /// How long one beat draws for.
  static let beatLength = 2.0

  static func signal(at t: Double, beats: [ConnectionHealth.Beat], offline: (Double) -> Bool) -> Double {
    if offline(t) { return 0 }
    var v = 0.0
    for beat in beats where t >= beat.time && t - beat.time < beatLength {
      v += BeatShape.value(t - beat.time, beat.outcome)
    }
    return v
  }

  /// The strongest value over one column's slice of time, so a narrow spike
  /// can't fall between columns.
  static func sample(_ t: Double, span: Double, beats: [ConnectionHealth.Beat], offline: (Double) -> Bool) -> Double {
    var best = 0.0
    for k in 0..<6 {
      let v = signal(at: t + Double(k) / 6 * span, beats: beats, offline: offline)
      if abs(v) > abs(best) { best = v }
    }
    return best
  }

  /// Reduce Motion's still trace: a few beats that match `status`, ending
  /// just behind `t`.
  static func stillBeats(_ display: ConnectionHealth.Display, at t: Double) -> [ConnectionHealth.Beat] {
    let status = display.status
    guard status != .offline, status != .signInFailed, status != .switching else { return [] }
    let cadence = status == .reconnecting ? ConnectionHealth.reconnectingCadence : ConnectionHealth.cadence
    let milliseconds = display.milliseconds ?? (status == .slow ? 480 : 38)
    var beats: [ConnectionHealth.Beat] = []
    var time = t - 0.9
    for k in 0..<5 {
      let dropped = status == .reconnecting || (status == .unstable && k == 1)
      beats.insert(ConnectionHealth.Beat(id: -k, time: time, outcome: dropped ? .unanswered : .answered(milliseconds: milliseconds)), at: 0)
      time -= cadence
    }
    return beats
  }
}

/// What the card calls the server: the name the user gave it, else the
/// machine's name from a tailnet or Bonjour address, else the machine's name
/// a reverse lookup of its IP found (MagicDNS answers for a tailnet IP),
/// else its friendly name (“Server” and the last part of an unnamed IP).
nonisolated enum ServerCardName {
  static func name(for server: OpenCodeServer, resolved: String?) -> String {
    let chosen = server.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !chosen.isEmpty { return chosen }
    if server.defaultName != server.host { return server.friendlyName }
    if let resolved = resolved?.trimmingCharacters(in: .whitespacesAndNewlines), !resolved.isEmpty {
      return OpenCodeServer.friendlyName(host: resolved)
    }
    return server.friendlyName
  }

  /// The machine's name from a reverse lookup's answer: the first label of
  /// `my-mac.tail1234.ts.net.`; nil for an empty or numeric answer.
  static func machineName(fromReverse answer: String) -> String? {
    let trimmed = answer.trimmingCharacters(in: CharacterSet(charactersIn: ". \n"))
    guard !trimmed.isEmpty, !trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }),
          let first = trimmed.split(separator: ".").first, !first.isEmpty
    else { return nil }
    return String(first)
  }

  /// The IP to look up, when the address in use is one.
  static func lookupAddress(_ server: OpenCodeServer) -> String? {
    guard let address = HostAddress(url: server.url), address.isIP, !address.hasZone, !address.isLoopback else { return nil }
    return address.host
  }
}
