import Dependencies
import Foundation
import Observation
import OSLog

nonisolated enum DiagnosticsErrorCategory: Equatable, Codable, Sendable, CustomStringConvertible {
  case unauthorized
  case notFound
  case timeout
  case offline
  case cancelled
  case server(Int)
  case transport

  init(_ error: any Error) {
    if error is CancellationError { self = .cancelled; return }
    if let error = error as? URLError {
      switch error.code {
      case .timedOut: self = .timeout
      case .notConnectedToInternet, .networkConnectionLost, .internationalRoamingOff, .dataNotAllowed:
        self = .offline
      case .cancelled: self = .cancelled
      default: self = .transport
      }
      return
    }
    // A WebSocket that loses its network fails with the socket's errno.
    let error = error as NSError
    guard error.domain == NSPOSIXErrorDomain else { self = .transport; return }
    switch Int32(error.code) {
    case ETIMEDOUT: self = .timeout
    case ENOTCONN, ECONNRESET, ECONNABORTED, EPIPE, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH:
      self = .offline
    default: self = .transport
    }
  }

  init(status: Int) {
    switch status {
    case 401: self = .unauthorized
    case 404: self = .notFound
    default: self = .server(status)
    }
  }

  var description: String {
    switch self {
    case .unauthorized: "unauthorized"
    case .notFound: "notFound"
    case .timeout: "timeout"
    case .offline: "offline"
    case .cancelled: "cancelled"
    case let .server(status): "server(\(status))"
    case .transport: "transport"
    }
  }
}

nonisolated struct DiagnosticsEvent: Equatable, Codable, Identifiable, Sendable {
  enum Kind: String, Codable, Sendable {
    case lifecycle, navigation, mark, requestStart, requestEnd, networkMetrics, stream, voice
  }

  var id: UUID
  var kind: Kind
  var monotonicSeconds: TimeInterval
  var wallDate: Date
  var name: String
  var sessionID: String? = nil
  var navigationEpoch: Int? = nil
  var requestID: String? = nil
  var operationID: String? = nil
  var attempt: Int? = nil
  var inFlightRequests: Int? = nil
  var method: String? = nil
  var path: String? = nil
  var reason: String? = nil
  var statusCode: Int? = nil
  var errorCategory: DiagnosticsErrorCategory? = nil
  var durationMilliseconds: Double? = nil
  var wireBytes: Int64? = nil
  var decodedBytes: Int64? = nil
  var contentEncoding: String? = nil
  var protocolName: String? = nil
  var connectionReused: Bool? = nil
  var dnsMilliseconds: Double? = nil
  var connectMilliseconds: Double? = nil
  var tlsMilliseconds: Double? = nil
  var firstByteMilliseconds: Double? = nil
  var downloadMilliseconds: Double? = nil
  var requestBodyBytes: Int64? = nil
  var requestHeaderBytes: Int64? = nil
  var responseHeaderBytes: Int64? = nil
  var uploadMilliseconds: Double? = nil
  var decodeMilliseconds: Double? = nil
  var failurePhase: DiagnosticsFailurePhase? = nil
  var interfaceKind: DiagnosticsInterfaceKind? = nil
  var addressFamily: DiagnosticsAddressFamily? = nil
  var pathScope: DiagnosticsPathScope? = nil
  var isExpensive: Bool? = nil
  var isConstrained: Bool? = nil
  var streamLineBytes: Int64? = nil
  var streamLines: Int? = nil
  var lastEventAgeMilliseconds: Double? = nil
  /// A short excerpt of what was said, kept only while Include Transcripts is on.
  var excerpt: String? = nil
}

/// A bounded recorder suitable for shipping builds: opt-in on the App Store,
/// on by default in debug and TestFlight builds, where it also persists to a
/// small rolling journal so a report can include the run before a crash.
/// Events contain timing and routing metadata only; headers and bodies have no
/// place in this model. The one exception is a voice turn's excerpt, kept only
/// while Include Transcripts is on.
nonisolated final class DiagnosticsRecorder: Observable, @unchecked Sendable {
  static let shared: DiagnosticsRecorder = {
    // The unit-test host keeps the opt-in default and writes no journal.
    guard InternalBuild.isEnabled, !isTesting else { return DiagnosticsRecorder() }
    return DiagnosticsRecorder(
      maximumEvents: 5_000,
      retentionSeconds: 900,
      defaultEnabled: true,
      journal: DiagnosticsJournal.live()
    )
  }()
  static let didChange = Notification.Name("OpenCodeDiagnosticsDidChange")
  static let defaultsKey = "diagnostics.enabled"
  static let transcriptsDefaultsKey = "diagnostics.includeTranscripts"
  static let excerptLimit = 120
  ///Change notifications are coalesced to at most this often: with
  /// recording on by default, every request records three events.
  static let notifyInterval: TimeInterval = 0.25
  /// The request-start dictionary is swept every this many events, or after
  /// this long, whichever comes first: sweeping it allocates, and it runs for
  /// every recorded event.
  static let requestPruneEveryEvents = 64
  static let requestPruneEverySeconds: TimeInterval = 5
  /// Process-launch uptime anchor so `monotonicSeconds` is always elapsed time
  /// relative to app launch (satisfying Required Reason API `35F9.1`), never
  /// raw system boot time.
  static let launchUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

  static func processElapsedSeconds(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
    max(0, uptime - launchUptime)
  }

  private struct State {
    var enabled: Bool
    var includesTranscripts: Bool
    var events = DiagnosticsTimeline()
    var navigationEpoch = 0
    var currentNavigationEpoch: Int?
    var currentSessionID: String?
    var requestStarts: [String: TimeInterval] = [:]
    /// When `requestStarts` was last swept, and how many events have come since.
    var requestPrunedAt: TimeInterval = -.infinity
    var eventsSinceRequestPrune = 0
    var lastHeaderResolution: (environment: SessionHeaderStyle.Environment, resolved: SessionHeaderStyle.Resolved)?
#if DEBUG
    /// Sweeps of `requestStarts`, so a test can count them: they are periodic.
    var requestPrunes = 0
#endif
  }

  private let lock: OSAllocatedUnfairLock<State>
  private let notifier = CoalescedNotifier(DiagnosticsRecorder.didChange)
  private let registrar = ObservationRegistrar()
  private let maximumEvents: Int
  private let retentionSeconds: TimeInterval
  private let monotonicNow: @Sendable () -> TimeInterval
  private let wallNow: @Sendable () -> Date
  private let defaults: UserDefaults?
  private let journal: DiagnosticsJournal?
  /// What the journal held at launch: the tail of the previous run.
  let previousRun: DiagnosticsJournal.PreviousRun?

  static let defaultRetentionSeconds: TimeInterval = 600
  static let retentionMinutes = Int(defaultRetentionSeconds / 60)

  /// `defaultEnabled` applies until the toggle is changed; `journal` persists
  /// every recorded event.
  init(
    enabled: Bool? = nil,
    maximumEvents: Int = 2_000,
    retentionSeconds: TimeInterval = DiagnosticsRecorder.defaultRetentionSeconds,
    defaults: UserDefaults? = .standard,
    defaultEnabled: Bool = false,
    journal: DiagnosticsJournal? = nil,
    monotonicNow: @escaping @Sendable () -> TimeInterval = { DiagnosticsRecorder.processElapsedSeconds() },
    wallNow: @escaping @Sendable () -> Date = Date.init
  ) {
    self.maximumEvents = maximumEvents
    self.retentionSeconds = retentionSeconds
    self.defaults = defaults
    self.journal = journal
    self.monotonicNow = monotonicNow
    self.wallNow = wallNow
    let process = ProcessInfo.processInfo
    let environmentEnabled = process.environment["OPENCODE_DIAGNOSTICS_ENABLED"] == "1"
      || process.arguments.contains("-diagnostics-enabled")
    let stored = defaults?.object(forKey: Self.defaultsKey) as? Bool
    let initial = enabled ?? (environmentEnabled || (stored ?? defaultEnabled))
    let transcripts = (defaults?.object(forKey: Self.transcriptsDefaultsKey) as? Bool) ?? defaultEnabled
    lock = OSAllocatedUnfairLock(initialState: State(enabled: initial, includesTranscripts: transcripts))
    previousRun = journal?.open(recording: initial)
  }

  var isEnabled: Bool { lock.withLock { $0.enabled } }

  /// The last header environment and result the session screen drew with.
  var lastHeaderResolution: (environment: SessionHeaderStyle.Environment, resolved: SessionHeaderStyle.Resolved)? {
    registrar.access(self, keyPath: \.lastHeaderResolution)
    return lock.withLock { $0.lastHeaderResolution }
  }

  func recordHeader(_ environment: SessionHeaderStyle.Environment, _ resolved: SessionHeaderStyle.Resolved) {
    let changed = lock.withLock { state in
      state.lastHeaderResolution?.environment != environment || state.lastHeaderResolution?.resolved != resolved
    }
    guard changed else { return }
    registrar.withMutation(of: self, keyPath: \.lastHeaderResolution) {
      lock.withLock { $0.lastHeaderResolution = (environment, resolved) }
    }
  }

  /// Voice turns keep a short excerpt of what was said. On by default
  /// wherever recording is.
  var includesTranscripts: Bool { lock.withLock { $0.includesTranscripts } }

  /// Turning transcripts off also forgets every excerpt already kept, in
  /// memory and in the journal.
  func setIncludesTranscripts(_ value: Bool) {
    defaults?.set(value, forKey: Self.transcriptsDefaultsKey)
    lock.withLock { state in
      state.includesTranscripts = value
      if !value { state.events.removeExcerpts() }
    }
    if !value { journal?.removeExcerpts() }
    notifyChange()
  }

  static func withoutExcerpts(_ events: [DiagnosticsEvent]) -> [DiagnosticsEvent] {
    guard events.contains(where: { $0.excerpt != nil }) else { return events }
    return events.map { event in
      var event = event
      event.excerpt = nil
      return event
    }
  }

  func setEnabled(_ enabled: Bool) {
    lock.withLock {
      $0.enabled = enabled
      if !enabled { $0.requestStarts.removeAll(keepingCapacity: true) }
    }
    defaults?.set(enabled, forKey: Self.defaultsKey)
    // Turning recording off also forgets what this phone kept on disk.
    if !enabled { journal?.clear() }
    notifyChange()
  }

  func clear() {
    lock.withLock {
      $0.events.removeAll()
      $0.requestStarts.removeAll(keepingCapacity: true)
      $0.currentNavigationEpoch = nil
      $0.currentSessionID = nil
    }
    journal?.clear()
    notifyChange()
  }

  /// The kept events, oldest first. Only the chunks are copied under the
  /// lock; they're joined into one array after it, so recording never waits
  /// on a copy of the whole timeline.
  func snapshot() -> [DiagnosticsEvent] {
    let kept = lock.withLock { state -> (DiagnosticsTimeline, Bool)? in
      guard state.enabled else { return nil }
      prune(&state, now: monotonicNow())
      return (state.events, state.includesTranscripts)
    }
    guard let (timeline, includesTranscripts) = kept else { return [] }
    return includesTranscripts ? timeline.events : Self.withoutExcerpts(timeline.events)
  }

#if DEBUG
  /// Events the recorder holds in memory, kept or already dropped, for tests.
  var storedEventCount: Int { lock.withLock { $0.events.storedCount } }
#endif

  func recordMark(_ name: String, sessionID: String?) {
    record { state, now, wall in
      if name == "session_tap"
        || (name == "session_navigation_started"
          && (state.currentNavigationEpoch == nil || state.currentSessionID != sessionID)) {
        state.navigationEpoch += 1
        state.currentNavigationEpoch = state.navigationEpoch
        state.currentSessionID = sessionID
      }
      let kind: DiagnosticsEvent.Kind = if name == "session_tap" || name == "session_navigation_started" {
        .navigation
      } else if name.hasPrefix("app_") {
        .lifecycle
      } else if name.hasPrefix("sse_") || name.hasPrefix("stream_") || name.hasPrefix("voice_") {
        .stream
      } else {
        .mark
      }
      return DiagnosticsEvent(
        id: UUID(), kind: kind, monotonicSeconds: now, wallDate: wall,
        name: name, sessionID: sessionID,
        navigationEpoch: state.currentNavigationEpoch
      )
    }
  }

  /// Records one live Motion Watch jump (kind, row kinds, stable IDs, and
  /// detail only — never message text).
  func recordMotionJump(
    kind: String,
    sessionID: String?,
    rowKinds: [String],
    rows: [String],
    detail: String
  ) {
    let name = "motion_jump_" + kind.replacingOccurrences(of: "-", with: "_")
    let kinds = rowKinds.isEmpty ? "transcript" : rowKinds.joined(separator: ",")
    let ids = rows.isEmpty ? "—" : rows.joined(separator: ",")
    let summary = "kinds=\(kinds) rows=\(ids) \(detail)"
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .mark, monotonicSeconds: now, wallDate: wall,
        name: name, sessionID: sessionID ?? state.currentSessionID,
        navigationEpoch: state.currentNavigationEpoch,
        reason: summary
      )
    }
  }

  /// One touch on the session screen from Touch Probe: class names, frames
  /// and gesture states only (`TouchProbeFormat.summary`).
  func recordTouch(_ summary: String) {
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .mark, monotonicSeconds: now, wallDate: wall,
        name: Self.touchProbeEventName, sessionID: state.currentSessionID,
        navigationEpoch: state.currentNavigationEpoch,
        reason: summary
      )
    }
  }

  static let touchProbeEventName = "touch_probe"

  /// A touch the transcript's safety net found blocked, dead or recovered:
  /// class names, frames, flags and gesture states only.
  func recordTouchFault(_ name: String, detail: String) {
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .mark, monotonicSeconds: now, wallDate: wall,
        name: name, sessionID: state.currentSessionID,
        navigationEpoch: state.currentNavigationEpoch,
        reason: detail
      )
    }
  }

  /// How the app reaches its server: a path change, an address race, a
  /// stalled event stream. `detail` carries kinds, counts and timings only,
  /// never an address.
  func recordLink(_ name: String, detail: String) {
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .stream, monotonicSeconds: now, wallDate: wall,
        name: name, sessionID: nil, navigationEpoch: state.currentNavigationEpoch, reason: detail
      )
    }
  }

  /// One mark on a voice call's turn timeline. `excerpt` is dropped unless
  /// Include Transcripts is on, and is cut to `excerptLimit` characters.
  func recordVoice(_ name: String, sessionID: String?, detail: String? = nil, excerpt: String? = nil) {
    let excerpt = excerpt.flatMap(Self.excerpt)
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .voice, monotonicSeconds: now, wallDate: wall,
        name: name, sessionID: sessionID ?? state.currentSessionID,
        navigationEpoch: state.currentNavigationEpoch,
        reason: detail, excerpt: state.includesTranscripts ? excerpt : nil
      )
    }
  }

  static func excerpt(_ text: String) -> String? {
    let flattened = text.split(whereSeparator: \.isNewline).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !flattened.isEmpty else { return nil }
    guard flattened.count > excerptLimit else { return flattened }
    return String(flattened.prefix(excerptLimit - 1)) + "…"
  }

  /// A voice call's Realtime socket failed, closed, or expired. Only the
  /// error's domain and codes and the service's close reason are kept.
  func recordVoiceSocketEvent(
    _ name: String,
    domain: String,
    code: Int,
    closeCode: Int,
    underlyingDomain: String? = nil,
    underlyingCode: Int? = nil,
    closeReason: String? = nil,
    errorCategory: DiagnosticsErrorCategory? = .transport
  ) {
    var parts = ["domain=\(domain)", "code=\(code)", "closeCode=\(closeCode)"]
    if let underlyingDomain, let underlyingCode {
      parts.append("underlying=\(underlyingDomain):\(underlyingCode)")
    }
    if let closeReason, !closeReason.isEmpty {
      parts.append("closeReason=\(closeReason)")
    }
    let summary = parts.joined(separator: " ")
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .stream, monotonicSeconds: now, wallDate: wall,
        name: name, sessionID: state.currentSessionID,
        navigationEpoch: state.currentNavigationEpoch,
        reason: summary, statusCode: code, errorCategory: errorCategory
      )
    }
  }

  func requestStarted(
    id: String, method: String, url: URL, reason: String?,
    correlation: NetworkRetry.Correlation? = NetworkRetry.correlation,
    inFlightRequests: Int? = nil, recordsAttempt: Bool = true
  ) {
    record { state, now, wall in
      state.requestStarts[id] = now
      return DiagnosticsEvent(
        id: UUID(), kind: .requestStart, monotonicSeconds: now, wallDate: wall,
        name: "request_start", sessionID: Self.sessionID(in: url.path),
         navigationEpoch: state.currentNavigationEpoch, requestID: id,
         operationID: correlation?.operationID, attempt: recordsAttempt ? correlation?.attempt : nil,
         inFlightRequests: inFlightRequests,
        method: method, path: Self.redactedPath(url), reason: reason.map(Self.redactedPath(_:))
      )
    }
  }

  func requestEnded(
    id: String,
    method: String,
    url: URL,
    statusCode: Int?,
    errorCategory: DiagnosticsErrorCategory?,
    decodedBytes: Int64?,
    contentEncoding: String?,
    correlation: NetworkRetry.Correlation? = NetworkRetry.correlation,
    failurePhase: DiagnosticsFailurePhase? = nil, recordsAttempt: Bool = true
  ) {
    record { state, now, wall in
      let start = state.requestStarts.removeValue(forKey: id)
      return DiagnosticsEvent(
        id: UUID(), kind: .requestEnd, monotonicSeconds: now, wallDate: wall,
        name: "request_end", sessionID: Self.sessionID(in: url.path),
         navigationEpoch: state.currentNavigationEpoch, requestID: id,
         operationID: correlation?.operationID, attempt: recordsAttempt ? correlation?.attempt : nil,
        method: method, path: Self.redactedPath(url), statusCode: statusCode,
        errorCategory: errorCategory,
        durationMilliseconds: start.map { max(0, now - $0) * 1_000 },
        decodedBytes: decodedBytes,
        contentEncoding: statusCode == nil ? nil : (contentEncoding?.isEmpty == false ? contentEncoding : "identity"),
        failurePhase: failurePhase
      )
    }
  }

  func networkMetrics(
    requestID: String, path: String, metrics: URLSessionTaskMetrics,
    correlation: NetworkRetry.Correlation? = nil
  ) {
    let transactions = metrics.transactionMetrics
    guard !transactions.isEmpty else { return }
    let network = transactions.filter { $0.resourceFetchType == .networkLoad }
    let last = transactions.last!
    let address = DiagnosticsNetworkAddress(last.remoteAddress)
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .networkMetrics, monotonicSeconds: now, wallDate: wall,
        name: "network_metrics", navigationEpoch: state.currentNavigationEpoch,
        requestID: requestID, operationID: correlation?.operationID, attempt: path == "/api/event" ? nil : correlation?.attempt, path: path,
        wireBytes: Self.sumBytes(network, \.countOfResponseBodyBytesReceived),
        protocolName: transactions.compactMap(\.networkProtocolName).last,
        connectionReused: transactions.allSatisfy(\.isReusedConnection),
        dnsMilliseconds: Self.totalDuration(transactions, start: \.domainLookupStartDate, end: \.domainLookupEndDate),
        connectMilliseconds: Self.totalDuration(transactions, start: \.connectStartDate, end: \.connectEndDate),
        tlsMilliseconds: Self.totalDuration(transactions, start: \.secureConnectionStartDate, end: \.secureConnectionEndDate),
        firstByteMilliseconds: Self.totalDuration(transactions, start: \.requestEndDate, end: \.responseStartDate),
        downloadMilliseconds: Self.totalDuration(transactions, start: \.responseStartDate, end: \.responseEndDate),
        requestBodyBytes: Self.sumBytes(network, \.countOfRequestBodyBytesSent),
        requestHeaderBytes: Self.sumBytes(network, \.countOfRequestHeaderBytesSent),
        responseHeaderBytes: Self.sumBytes(network, \.countOfResponseHeaderBytesReceived),
        uploadMilliseconds: Self.totalDuration(transactions, start: \.requestStartDate, end: \.requestEndDate),
        interfaceKind: last.isCellular ? .cellular : (address?.scope == .loopback ? .loopback : nil),
        addressFamily: address?.family, pathScope: address?.scope,
        isExpensive: last.isExpensive, isConstrained: last.isConstrained
      )
    }
  }

  func decoded(requestID: String, correlation: NetworkRetry.Correlation?, milliseconds: Double, failed: Bool) {
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .mark, monotonicSeconds: now, wallDate: wall,
        name: "response_decode", navigationEpoch: state.currentNavigationEpoch,
        requestID: requestID, operationID: correlation?.operationID, attempt: correlation?.attempt,
        decodeMilliseconds: milliseconds, failurePhase: failed ? .decode : nil
      )
    }
  }

  func stream(
    _ name: DiagnosticsStreamName, requestID: String, correlation: NetworkRetry.Correlation,
    statusCode: Int? = nil, errorCategory: DiagnosticsErrorCategory? = nil,
    failurePhase: DiagnosticsFailurePhase? = nil, progress: DiagnosticsStreamProgress
  ) {
    record { state, now, wall in
      DiagnosticsEvent(
        id: UUID(), kind: .stream, monotonicSeconds: now, wallDate: wall,
        name: name.rawValue, navigationEpoch: state.currentNavigationEpoch,
        requestID: requestID, operationID: correlation.operationID,
        path: "/api/event", statusCode: statusCode, errorCategory: errorCategory,
        durationMilliseconds: max(0, now - (name == .connected ? progress.startedAt : (progress.connectedAt ?? progress.startedAt))) * 1_000,
        failurePhase: failurePhase, streamLineBytes: progress.lineBytes, streamLines: progress.lines,
        lastEventAgeMilliseconds: progress.lastLineAt.map { max(0, now - $0) * 1_000 }
      )
    }
  }

  func exportJSON(metricKitPayloads: [MetricKitPayload] = []) -> Data {
    Self.exportJSON(snapshot(), metricKitPayloads: metricKitPayloads)
  }

  /// `wallClock` adds each event's UTC time, for lining a report up with server logs.
  func exportText(
    metricKitPayloads: [MetricKitPayload] = [],
    wallClock: Bool = false
  ) -> String {
    Self.exportText(snapshot(), metricKitPayloads: metricKitPayloads, wallClock: wallClock)
  }

  /// The previous run's journaled events, oldest first; empty without a journal.
  func previousRunEvents() -> [DiagnosticsEvent] {
    let events = journal?.previousRunEvents() ?? []
    return includesTranscripts ? events : Self.withoutExcerpts(events)
  }

  struct ShareBundle: Codable, Equatable, Sendable {
    var events: [DiagnosticsEvent]
    var metricKitPayloads: [MetricKitPayload]
    var appLog: [String]? = nil
  }

  static let prettyJSONEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  static func exportJSON(
    _ events: [DiagnosticsEvent],
    metricKitPayloads: [MetricKitPayload] = []
  ) -> Data {
    if metricKitPayloads.isEmpty {
      return (try? prettyJSONEncoder.encode(events)) ?? Data("[]".utf8)
    }
    let bundle = ShareBundle(events: events, metricKitPayloads: metricKitPayloads)
    return (try? prettyJSONEncoder.encode(bundle)) ?? Data("{}".utf8)
  }

  static func exportText(
    _ values: [DiagnosticsEvent],
    metricKitPayloads: [MetricKitPayload] = [],
    wallClock: Bool = false
  ) -> String {
    var lines: [String] = []
    if let firstMonotonic = values.first?.monotonicSeconds {
      lines += ["OpenCode diagnostics", "Events: \(values.count)"]
      if wallClock, let first = values.first, let last = values.last {
        lines.append("From \(first.wallDate.formatted(.iso8601)) to \(last.wallDate.formatted(.iso8601))")
      }
      lines.append("")
      let clock = Date.ISO8601FormatStyle(timeZone: .gmt).time(includingFractionalSeconds: true)
      var origin = firstMonotonic
      var previousMonotonic = firstMonotonic
      for event in values {
        if event.monotonicSeconds < previousMonotonic {
          origin = event.monotonicSeconds
        }
        previousMonotonic = event.monotonicSeconds
        let relative = String(format: "+%.3fs", max(0, event.monotonicSeconds - origin))
        var pieces = wallClock ? [relative, event.wallDate.formatted(clock)] : [relative]
        pieces += ["[\(event.kind.rawValue)]", event.name]
        if let epoch = event.navigationEpoch { pieces.append("epoch=\(epoch)") }
        if let method = event.method { pieces.append(method) }
        if let path = event.path { pieces.append(path) }
        if let duration = event.durationMilliseconds { pieces.append(String(format: "%.0fms", duration)) }
        if let status = event.statusCode { pieces.append("status=\(status)") }
        if let category = event.errorCategory { pieces.append("error=\(category)") }
        if (event.kind == .stream || event.kind == .voice || event.name.hasPrefix("motion_jump_")
          || event.name == touchProbeEventName),
           let reason = event.reason {
          pieces.append(reason)
        }
        if let excerpt = event.excerpt { pieces.append("“\(excerpt)”") }
        if let wire = event.wireBytes { pieces.append("wire=\(wire)") }
        if let decoded = event.decodedBytes { pieces.append("decoded=\(decoded)") }
        if let encoding = event.contentEncoding { pieces.append("encoding=\(encoding)") }
        if let name = event.protocolName { pieces.append("protocol=\(name)") }
        if let reused = event.connectionReused { pieces.append("reused=\(reused)") }
        lines.append(pieces.joined(separator: " "))
      }
    } else {
      lines += ["OpenCode diagnostics", "(no events)"]
    }
    if !metricKitPayloads.isEmpty {
      lines.append("")
      lines.append("MetricKit payloads: \(metricKitPayloads.count)")
      for payload in metricKitPayloads {
        let window = "\(payload.windowStart.formatted(.iso8601))..\(payload.windowEnd.formatted(.iso8601))"
        lines.append("[\(payload.kind.rawValue)] \(payload.logSummary) window=\(window)")
        lines.append(payload.jsonUTF8)
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  static func redactedPath(_ url: URL) -> String {
    let path = redactedPath(url.path)
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return path }
    let names = components.queryItems?.map(\.name) ?? []
    return path + (names.isEmpty ? "" : "?" + names.map { "\($0)=<redacted>" }.joined(separator: "&"))
  }

  /// Path segments that carry credentials or file names: `/auth/<route>/…`
  /// (a pairing code is the credential) and `/api/fs/read/<file>`. A query,
  /// if any, is dropped.
  static func redactedPath(_ path: String) -> String {
    let path = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
    for prefix in ["/auth/", "/api/fs/read/"] where path.hasPrefix(prefix) {
      let rest = path.dropFirst(prefix.count)
      // Keep the auth route's name (`connect`), never what follows it.
      let kept = prefix == "/auth/" ? rest.split(separator: "/", maxSplits: 1).first.map { "\($0)/" } ?? "" : ""
      return prefix + kept + "<redacted>"
    }
    return path
  }

  private func record(_ event: @Sendable (inout State, _ now: TimeInterval, _ wall: Date) -> DiagnosticsEvent) {
    guard isEnabled else { return }
    let now = monotonicNow()
    let wall = wallNow()
    let inserted = lock.withLock { state -> DiagnosticsEvent? in
      guard state.enabled else { return nil }
      let value = event(&state, now, wall)
      append(&state, event: value, now: now)
      return value
    }
    guard let inserted else { return }
    journal?.append(inserted)
    notifyChange()
  }

  private func append(_ state: inout State, event: DiagnosticsEvent, now: TimeInterval) {
    state.events.append(event)
    prune(&state, now: now)
    if state.events.count > maximumEvents {
      state.events.removeFirst(state.events.count - maximumEvents)
    }
  }

  private func prune(_ state: inout State, now: TimeInterval) {
    // A sweep allocates a new dictionary, so it runs periodically rather than
    // on every recorded event; unswept starts are only ever read by an end.
    state.eventsSinceRequestPrune += 1
    if state.eventsSinceRequestPrune >= Self.requestPruneEveryEvents
      || now - state.requestPrunedAt >= Self.requestPruneEverySeconds {
      state.eventsSinceRequestPrune = 0
      state.requestPrunedAt = now
      let oldest = now - retentionSeconds
      state.requestStarts = state.requestStarts.filter { $0.value >= oldest }
#if DEBUG
      state.requestPrunes += 1
#endif
    }
    // Unfinished timings stay bounded however long they wait for a sweep.
    if state.requestStarts.count > maximumEvents,
       let first = state.requestStarts.min(by: { $0.value < $1.value })?.key {
      state.requestStarts[first] = nil
    }
    let oldest = now - retentionSeconds
    state.events.removeFirst { $0.monotonicSeconds < oldest }
  }

#if DEBUG
  /// Sweeps of the request-start dictionary, for tests: never one per event.
  var requestPruneCount: Int { lock.withLock { $0.requestPrunes } }
#endif

  private func notifyChange() {
    notifier.schedule(object: self)
  }

  private static func sessionID(in path: String) -> String? {
    let parts = path.split(separator: "/")
    guard let index = parts.firstIndex(of: "session"), parts.indices.contains(index + 1) else { return nil }
    return String(parts[index + 1])
  }

  private static func sumBytes(_ transactions: [URLSessionTaskTransactionMetrics], _ keyPath: KeyPath<URLSessionTaskTransactionMetrics, Int64>) -> Int64? {
    transactions.isEmpty ? nil : transactions.reduce(Int64(0)) { $0 + $1[keyPath: keyPath] }
  }

  private static func totalDuration(
    _ transactions: [URLSessionTaskTransactionMetrics],
    start: KeyPath<URLSessionTaskTransactionMetrics, Date?>,
    end: KeyPath<URLSessionTaskTransactionMetrics, Date?>
  ) -> Double? {
    let values = transactions.compactMap { transaction -> TimeInterval? in
      guard let start = transaction[keyPath: start], let end = transaction[keyPath: end] else { return nil }
      return max(0, end.timeIntervalSince(start))
    }
    return values.isEmpty ? nil : values.reduce(0, +) * 1_000
  }
}

/// Coalesces rapid state-change notifications onto the main queue at most once
/// per `DiagnosticsRecorder.notifyInterval` (0.25 s).
nonisolated struct CoalescedNotifier: Sendable {
  let name: Notification.Name
  private let pending = OSAllocatedUnfairLock(initialState: false)

  init(_ name: Notification.Name = DiagnosticsRecorder.didChange) {
    self.name = name
  }

  func schedule(object: AnyObject & Sendable) {
    let shouldSchedule = pending.withLock { isPending -> Bool in
      guard !isPending else { return false }
      isPending = true
      return true
    }
    guard shouldSchedule else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + DiagnosticsRecorder.notifyInterval) { [pending, name] in
      pending.withLock { $0 = false }
      NotificationCenter.default.post(name: name, object: object)
    }
  }
}
