import ComposableArchitecture
import Foundation
import Synchronization

nonisolated struct EventStreamOverflow: Error, Equatable, Sendable {}

nonisolated extension AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation {
  /// A missing delta makes the rest of this connection incomplete. Finish so
  /// the subscriber reconnects and hydrates from REST rather than hiding a gap.
  @discardableResult
  func yieldRecoverably(_ event: OpenCodeServerEvent) -> Bool {
    switch yield(event) {
    case .enqueued: return true
    case .dropped:
      AppLog.stream.notice("Event buffer overflow: dropped=1")
      finish(throwing: EventStreamOverflow())
      return false
    case .terminated: return false
    @unknown default:
      finish(throwing: EventStreamOverflow())
      return false
    }
  }
}

nonisolated enum OpenCodeServerEvent: Equatable, Sendable {
  case connected
  case executionStarted(sessionID: String)
  case executionEnded(sessionID: String)
  /// `parentID` is set for a subagent: its family parent, which never changes.
  case sessionCreated(sessionID: String, parentID: String?)
  case sessionRenamed(sessionID: String, title: String)
  /// `session.moved`: the session now lives in `directory` (Move to, or the
  /// server reviving one whose folder is gone).
  case sessionMoved(sessionID: String, directory: String)
  /// Another client (or this one) read a session up to `idle`.
  case sessionViewChanged(sessionID: String, idle: Int64)
  case sessionDeleted(sessionID: String)
  /// `session.archived` / `session.unarchived`, from any client.
  case sessionArchiveChanged(sessionID: String, isArchived: Bool)
  /// A delivery: `inputID` moved from the inbox into history.
  case inputQueueChanged(sessionID: String, inputID: String?)
  /// `input` is the admitted message itself, decoded like an inbox row, when
  /// the event carries one the app shows.
  case inputEnqueued(sessionID: String, input: OpenCodePendingInput?)
  case inputCancelled(sessionID: String, inputID: String)
  /// A bounded, ordered projection batch. The event stream coalesces noisy
  /// ephemeral deltas before they cross into TCA.
  case contentBatch(sessionID: String, events: [OpenCodeLiveContentEvent])
  /// A durable event changed projected history in a way that is cheaper and
  /// safer to settle from REST than to duplicate in the reducer.
  case messageInvalidated(sessionID: String)
  /// An undo was staged (`messageID`, its boundary), redone (nil), or made
  /// final by a new prompt (`committed`, which drops what it hid).
  case revertChanged(sessionID: String, messageID: String?, committed: Bool)
  /// A pending request appeared or was settled. `askedSessionID` is set only
  /// for a fresh ask, so Home can light the row before the refetch confirms.
  case attentionChanged(askedSessionID: String?)
  /// Shell events are ephemeral; reconnects re-list running shells.
  case shellStarted(OpenCodeShell)
  case shellEnded(shellID: String)
  /// `experimental.job.updated`, ephemeral too: reconnects re-list running jobs.
  case jobUpdated(OpenCodeJob)
  /// A project's name, repository, or icon metadata changed on the server.
  case projectUpdated(OpenCodeProject)
  /// `model.updated` or `provider.updated` (`.models`), `agent.updated`
  /// (`.agents`): that catalog changed in `directory` (nil: not scoped), as
  /// plugins finish loading on a cold location, or after a config edit,
  /// plugin install or login.
  case catalogChanged(OpenCodeCatalogKind, directory: String?)

  /// The single session this event is scoped to, when its ordering only
  /// depends on that session's pending `.contentBatch` deltas.
  var targetSessionID: String? {
    switch self {
    case let .executionStarted(sessionID),
         let .executionEnded(sessionID),
         let .sessionRenamed(sessionID, _),
         let .sessionMoved(sessionID, _),
         let .sessionViewChanged(sessionID, _),
         let .sessionDeleted(sessionID),
         let .sessionArchiveChanged(sessionID, _),
         let .inputQueueChanged(sessionID, _),
         let .inputEnqueued(sessionID, _),
         let .inputCancelled(sessionID, _),
         let .contentBatch(sessionID, _),
         let .messageInvalidated(sessionID),
         let .revertChanged(sessionID, _, _):
      return sessionID
    case let .shellStarted(shell):
      return shell.sessionID
    case .connected, .sessionCreated, .attentionChanged, .shellEnded, .jobUpdated, .projectUpdated, .catalogChanged:
      return nil
    }
  }
}

nonisolated enum OpenCodeCatalogKind: Equatable, Sendable {
  case models, agents
}

nonisolated enum OpenCodeLiveContentEvent: Equatable, Sendable {
  case stepStarted(messageID: String)
  case stepStreamed(messageID: String)
  case stepEnded(messageID: String)
  case textStarted(messageID: String, ordinal: Int)
  /// `accumulatedText` includes this delta when the batcher saw the part from its start.
  case textDelta(messageID: String, ordinal: Int, delta: String, accumulatedText: String? = nil)
  case textEnded(messageID: String, ordinal: Int, text: String)
  /// Reasoning only marks the run as thinking; its text is never shown, so
  /// it isn't decoded or carried.
  case reasoningStarted(messageID: String, ordinal: Int)
  case reasoningDelta(messageID: String, ordinal: Int)
  case reasoningEnded(messageID: String, ordinal: Int)
  case toolInputStarted(messageID: String, toolID: String, name: String)
  case toolInputDelta(messageID: String, toolID: String, delta: String)
  case toolInputEnded(messageID: String, toolID: String, text: String)
  case toolCalled(messageID: String, toolID: String, input: OpenCodeJSONValue)
  case toolProgress(messageID: String, toolID: String, metadata: [String: OpenCodeJSONValue])
  case toolSucceeded(messageID: String, toolID: String, output: [String], metadata: [String: OpenCodeJSONValue])
  case toolFailed(messageID: String, toolID: String, error: String, errorType: String?, output: [String], metadata: [String: OpenCodeJSONValue])

  var messageID: String {
    switch self {
    case let .stepStarted(id), let .stepStreamed(id), let .stepEnded(id): id
    case let .textStarted(id, _), let .textDelta(id, _, _, _), let .textEnded(id, _, _): id
    case let .reasoningStarted(id, _), let .reasoningDelta(id, _), let .reasoningEnded(id, _): id
    case let .toolInputStarted(id, _, _), let .toolInputDelta(id, _, _), let .toolInputEnded(id, _, _),
         let .toolCalled(id, _, _), let .toolProgress(id, _, _), let .toolSucceeded(id, _, _, _),
         let .toolFailed(id, _, _, _, _, _): id
    }
  }

  var isDurableBoundary: Bool {
    switch self {
    case .stepEnded, .textEnded, .toolInputEnded, .toolCalled, .toolSucceeded, .toolFailed:
      true
    default:
      false
    }
  }

  var isToolLifecycleEvent: Bool {
    switch self {
    case .toolInputStarted, .toolCalled, .toolSucceeded, .toolFailed:
      true
    default:
      false
    }
  }

  /// The same semantic part identity used by REST decoding and live upserts.
  var transcriptItemID: String? {
    switch self {
    case let .textStarted(id, ordinal), let .textDelta(id, ordinal, _, _), let .textEnded(id, ordinal, _):
      "\(id)-text-\(ordinal)"
    case let .toolInputStarted(id, toolID, _), let .toolInputDelta(id, toolID, _),
         let .toolInputEnded(id, toolID, _), let .toolCalled(id, toolID, _),
         let .toolProgress(id, toolID, _), let .toolSucceeded(id, toolID, _, _),
         let .toolFailed(id, toolID, _, _, _, _):
      "\(id)-tool-\(toolID)"
    case .stepStarted, .stepStreamed, .stepEnded,
         .reasoningStarted, .reasoningDelta, .reasoningEnded:
      nil
    }
  }

  var projectsRows: Bool { transcriptItemID != nil }

  /// `self` followed by `next` as a single delta, when both stream into the same part.
  func appendingDelta(of next: Self) -> Self? {
    switch (self, next) {
    case let (.textDelta(message, ordinal, delta, nil), .textDelta(nextMessage, nextOrdinal, nextDelta, nil))
      where message == nextMessage && ordinal == nextOrdinal:
      .textDelta(messageID: message, ordinal: ordinal, delta: delta + nextDelta)
    case let (.reasoningDelta(message, ordinal), .reasoningDelta(nextMessage, nextOrdinal))
      where message == nextMessage && ordinal == nextOrdinal:
      self
    case let (.toolInputDelta(message, tool, delta), .toolInputDelta(nextMessage, nextTool, nextDelta))
      where message == nextMessage && tool == nextTool:
      .toolInputDelta(messageID: message, toolID: tool, delta: delta + nextDelta)
    default:
      nil
    }
  }
}

nonisolated extension [OpenCodeLiveContentEvent] {
  /// Consecutive deltas for the same part merge into one event, so a burst of
  /// tokens re-parses its row once. Only adjacent events merge; ordering
  /// relative to every other event is unchanged.
  mutating func appendCoalescingDeltas(_ events: [OpenCodeLiveContentEvent]) {
    for event in events {
      if let merged = last?.appendingDelta(of: event) {
        self[endIndex - 1] = merged
      } else {
        append(event)
      }
    }
  }
}

/// Mirrors the official clients' small event flush window while keeping
/// high-frequency byte/event handling out of reducers. Adjacent deltas for one
/// part coalesce; a slow subscriber can receive at most 256 semantic mutations
/// in one batch. Each flushed text part of a session on screen is projected
/// to Markdown here, off the main thread, before the reducer asks for it
/// (`MarkdownStreamClient`).
actor EventBatcher {
  static let bufferCapacity = 128
  static let offScreenPartByteLimit = 512 * 1024

  private let continuation: AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation
  private let markdown: MarkdownStreamClient
  private var pending: [String: [OpenCodeLiveContentEvent]] = [:]
  private var flushTask: Task<Void, Never>?
  private var isTerminated = false
  private nonisolated struct TextPart {
    let sessionID: String
    let sawStart: Bool
    /// A discarded prefix stays nil until the authoritative end, even after a focus change.
    var text: String? = ""

    mutating func append(_ delta: String, focused: Bool, shed: Bool) {
      if !focused {
        guard let bytes = text?.utf8.count else { return }
        if (shed && !sawStart) || bytes + delta.utf8.count > EventBatcher.offScreenPartByteLimit {
          text = nil
          return
        }
      }
      text?.append(delta)
    }
  }
  private var textParts: [String: TextPart] = [:]
  /// The stream's buffer size, and its free slots after the last yield.
  private let capacity: Int
  private var remaining: Int
  private var remainingMeasuredAt = ContinuousClock.now
  private let isFocused: @Sendable (String) -> Bool
  private var shedDeltas = 0
  private var shedBatches = 0

  init(
    continuation: AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation,
    markdown: MarkdownStreamClient,
    capacity: Int = EventBatcher.bufferCapacity,
    isFocused: @escaping @Sendable (String) -> Bool = { _ in true }
  ) {
    self.continuation = continuation
    self.markdown = markdown
    self.capacity = capacity
    self.remaining = capacity
    self.isFocused = isFocused
  }

  /// Half the buffer is waiting on a slow main thread. A reading older than a
  /// second is stale: nothing was emitted since, so the reducer has caught up.
  private var isUnderPressure: Bool {
    remaining <= capacity / 2 && ContinuousClock.now - remainingMeasuredAt < .seconds(1)
  }

  /// Attach a complete prefix whenever this connection has one: a screen can
  /// open between this flush and delivery. Only focused sessions prepare Markdown.
  private func prepareBatch(_ events: [OpenCodeLiveContentEvent], sessionID: String) -> [OpenCodeLiveContentEvent] {
    var prepared: [OpenCodeLiveContentEvent] = []
    prepared.reserveCapacity(events.count)
    let focused = isFocused(sessionID)
    let shed = !focused && isUnderPressure
    for var event in events {
      switch event {
      case let .textStarted(messageID, ordinal):
        let id = "\(messageID)-text-\(ordinal)"
        if textParts[id] == nil { textParts[id] = TextPart(sessionID: sessionID, sawStart: true) }
      case let .textDelta(messageID, ordinal, delta, _):
        let id = "\(messageID)-text-\(ordinal)"
        textParts[id, default: TextPart(sessionID: sessionID, sawStart: false)].append(delta, focused: focused, shed: shed)
        guard !shed, let text = textParts[id]?.text else { continue }
        if textParts[id]?.sawStart == true {
          event = .textDelta(messageID: messageID, ordinal: ordinal, delta: delta, accumulatedText: text)
        }
        if focused { markdown.prepare(id, OpenCodeMarkdownBlock.holdingPendingMarker(text), true) }
      case let .textEnded(messageID, ordinal, text):
        let id = "\(messageID)-text-\(ordinal)"
        textParts[id] = nil
        if focused { markdown.prepare(id, text, false) }
      case .reasoningDelta, .toolInputDelta:
        if shed { continue }
      default:
        break
      }
      prepared.append(event)
    }
    // Keep up to 32 offscreen accumulators. Open sessions keep streaming even
    // when many other parts never settle (for example, after a dropped run).
    if textParts.count > 32 {
      let offscreen = textParts.compactMap { id, part in
        part.text != nil && !isFocused(part.sessionID) ? id : nil
      }
      if offscreen.count > 32 {
        for id in offscreen.sorted().prefix(offscreen.count - 32) { textParts[id]?.text = nil }
      }
    }
    if shed {
      shedDeltas += events.count - prepared.count
      if prepared.isEmpty { shedBatches += 1 }
    }
    return prepared
  }

  func receive(_ event: OpenCodeServerEvent) {
    guard !isTerminated else { return }
    AgentActivityLedger.shared.record(event)
    guard case let .contentBatch(sessionID, events) = event else {
      if let targetSessionID = event.targetSessionID {
        flush(sessionID: targetSessionID)
      } else {
        flush()
      }
      emit(event)
      return
    }
    pending[sessionID, default: []].appendCoalescingDeltas(events)
    if (pending[sessionID]?.count ?? 0) >= 256 {
      flush(sessionID: sessionID)
      return
    }
    if pending.values.reduce(0, { $0 + $1.count }) >= 256 {
      flush()
      return
    }
    guard flushTask == nil else { return }
    flushTask = Task {
#if DEBUG
      let flushSeconds = ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil
        ? AnimationTimeScale.shared.wallSeconds(forVirtual: 0.075)
        : 0.075
      try? await Task.sleep(for: .seconds(flushSeconds))
#else
      try? await Task.sleep(for: .milliseconds(75))
#endif
      guard !Task.isCancelled else { return }
      self.flush()
    }
  }

  private func flush(sessionID: String) {
    guard let events = pending.removeValue(forKey: sessionID), !events.isEmpty else { return }
    if pending.isEmpty {
      flushTask?.cancel()
      flushTask = nil
    }
    emitBatch(sessionID: sessionID, events: events)
  }

  func flush() {
    flushTask?.cancel()
    flushTask = nil
    guard !pending.isEmpty else { return }
    let batches = pending
    pending.removeAll(keepingCapacity: true)
    for (sessionID, events) in batches where !events.isEmpty {
      guard !isTerminated else { return }
      emitBatch(sessionID: sessionID, events: events)
    }
  }

  private func emitBatch(sessionID: String, events: [OpenCodeLiveContentEvent]) {
    let events = prepareBatch(events, sessionID: sessionID)
    // Bound all unfinished IDs, including focused parts and discarded prefixes.
    guard textParts.count <= 1024 else {
      AppLog.stream.notice("Event buffer overflow: too many unfinished text parts")
      continuation.finish(throwing: EventStreamOverflow())
      terminate()
      return
    }
    guard !events.isEmpty else { return }
    emit(.contentBatch(sessionID: sessionID, events: events))
  }

  private func emit(_ event: OpenCodeServerEvent) {
    guard !isTerminated else { return }
    switch continuation.yield(event) {
    case let .enqueued(remaining):
      self.remaining = remaining
      remainingMeasuredAt = .now
      if shedDeltas > 0, !isUnderPressure {
        AppLog.stream.notice("Event buffer pressure eased: shedDeltas=\(self.shedDeltas) shedBatches=\(self.shedBatches)")
        shedDeltas = 0
        shedBatches = 0
      }
    case .dropped:
      AppLog.stream.notice("Event buffer overflow: dropped=1 shedDeltas=\(self.shedDeltas) shedBatches=\(self.shedBatches)")
      continuation.finish(throwing: EventStreamOverflow())
      terminate()
    case .terminated:
      terminate()
    @unknown default:
      continuation.finish(throwing: EventStreamOverflow())
      terminate()
    }
  }

  private func terminate() {
    isTerminated = true
    flushTask?.cancel()
    flushTask = nil
    pending.removeAll()
    textParts.removeAll()
  }
}

/// Bounds an event stream that stops talking. The server sends
/// `server.connected` as soon as the stream opens and a `: heartbeat` every
/// 15 s, so a stream that hasn't opened in `connectDeadline`, or has been
/// silent for `idleDeadline` (three missed heartbeats), is stranded on a
/// dead route: a tunnel or NAT binding that went away without closing the
/// socket leaves a read waiting a minute or more otherwise.
nonisolated final class EventStreamWatchdog: Sendable {
  static let connectDeadline: Duration = .milliseconds(4_500)
  static let idleDeadline: Duration = .seconds(45)

  enum Expiry: String, Sendable {
    case connect, idle
  }

  private struct State {
    /// When the last line arrived, as time since the watchdog was made.
    var lastLine: Duration?
    var expiry: Expiry?
    var timer: Task<Void, Never>?
    var isStopped = false
  }

  private let state = Mutex(State())
  private let sleep: @Sendable (Duration) async throws -> Void
  private let elapsed: @Sendable () -> Duration

  init<C: Clock<Duration>>(clock: C) {
    let origin = clock.now
    sleep = { try await clock.sleep(for: $0) }
    elapsed = { origin.duration(to: clock.now) }
  }

  /// Which deadline passed, if one did.
  var expiry: Expiry? { state.withLock { $0.expiry } }

  /// Starts timing; `expire` runs once if a deadline passes.
  func start(expire: @escaping @Sendable () -> Void) {
    let timer = Task { [weak self, sleep] in
      // A sleep that throws was cancelled: the stream ended first.
      guard (try? await sleep(Self.connectDeadline)) != nil else { return }
      while let self {
        guard let lastLine = self.state.withLock({ $0.lastLine }) else {
          self.fire(.connect, expire)
          return
        }
        // Measured from the last line, so silence ends it at the deadline
        // however the lines before it fell.
        let remaining = Self.idleDeadline - (self.elapsed() - lastLine)
        guard remaining > .zero else {
          self.fire(.idle, expire)
          return
        }
        guard (try? await sleep(remaining)) != nil else { return }
      }
    }
    let stopped = state.withLock { state in
      state.timer = timer
      return state.isStopped
    }
    if stopped { timer.cancel() }
  }

  /// A line arrived: a frame or a heartbeat.
  func noteLine() {
    let now = elapsed()
    state.withLock { $0.lastLine = now }
  }

  func stop() {
    let timer = state.withLock { state in
      state.isStopped = true
      return state.timer
    }
    timer?.cancel()
  }

  private func fire(_ expiry: Expiry, _ expire: @Sendable () -> Void) {
    let fires = state.withLock { state -> Bool in
      guard !state.isStopped, state.expiry == nil else { return false }
      state.expiry = expiry
      return true
    }
    if fires { expire() }
  }
}

/// Ends an event stream when the connection pools are reset
/// (`ServerLinkClient.resetConnections`): the pools it was opened on are
/// retired, and the socket under it may be the wedged one that prompted the
/// reset. A move to another address doesn't end it: a stream that's
/// delivering is the best evidence its address works.
nonisolated final class PoolResetWatch: Sendable {
  private struct State {
    var fired = false
    var isStopped = false
    var task: Task<Void, Never>?
  }

  private let state = Mutex(State())
  private let link: ServerLinkClient
  private let pools: Int

  init(link: ServerLinkClient) {
    self.link = link
    pools = link.epoch().pools
  }

  var fired: Bool { state.withLock { $0.fired } }

  func start(expire: @escaping @Sendable () -> Void) {
    let task = Task { [weak self, link, pools] in
      while !Task.isCancelled {
        let now = link.epoch()
        if now.pools != pools {
          guard let self else { return }
          let fires = self.state.withLock { state -> Bool in
            guard !state.isStopped, !state.fired else { return false }
            state.fired = true
            return true
          }
          if fires { expire() }
          return
        }
        await link.changed(now.changes)
      }
    }
    let stopped = state.withLock { state in
      state.task = task
      return state.isStopped
    }
    if stopped { task.cancel() }
  }

  func stop() {
    let task = state.withLock { state in
      state.isStopped = true
      return state.task
    }
    task?.cancel()
  }
}

nonisolated extension OpenCodeClient {
  // MARK: Event stream

  static func subscribeEvents(
    _ server: OpenCodeServer
  ) -> AsyncThrowingStream<OpenCodeServerEvent, any Error> {
    AsyncThrowingStream(bufferingPolicy: .bufferingNewest(EventBatcher.bufferCapacity)) { continuation in
      // On the retry clock, which a test can set (`NetworkRetry.clock`).
      let clock: any Clock<Duration> = NetworkRetry.clock ?? ContinuousClock()
      let watchdog = EventStreamWatchdog(clock: clock)
      @Dependency(\.serverLink) var link
      let poolReset = PoolResetWatch(link: link)
      let task = Task {
        defer {
          watchdog.stop()
          poolReset.stop()
          link.noteStreamEnded(server)
        }
        @Dependency(\.markdownStream) var markdownStream
        @Dependency(\.selfViewReceipts) var selfViewReceipts
        @Dependency(\.eventStreamFocus) var focus
        let batches = EventBatcher(continuation: continuation, markdown: markdownStream, isFocused: focus.contains)
        var observation: NetworkObservation?
        var httpResponse: HTTPURLResponse?
        var endedWith: (any Error)?
        var progress = DiagnosticsStreamProgress(startedAt: DiagnosticsRecorder.processElapsedSeconds())
        defer {
          if let observation {
            if let endedWith { observation.failed(endedWith, response: httpResponse) }
            else if let httpResponse { observation.received(nil, response: httpResponse) }
            let status = httpResponse?.statusCode
            let httpFailure = status.map { !(200..<300).contains($0) } ?? false
            let category = httpFailure ? DiagnosticsErrorCategory(status: status!) : endedWith.map(DiagnosticsErrorCategory.init)
            if category == .timeout {
              DiagnosticsRecorder.shared.stream(.stalled, requestID: observation.id, correlation: observation.correlation,
                                                statusCode: httpResponse?.statusCode, errorCategory: category, progress: progress)
            }
            DiagnosticsRecorder.shared.stream(
              .disconnected, requestID: observation.id, correlation: observation.correlation,
              statusCode: httpResponse?.statusCode, errorCategory: category,
              failurePhase: category == .cancelled ? .cancelled : (httpFailure ? .httpStatus : observation.delegate?.failurePhase), progress: progress
            )
            observation.end()
          }
        }
        do {
          guard let url = server.endpoint(path: "/api/event") else {
            throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
          }
          var request = URLRequest(url: url)
          request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
          server.authorize(&request)

          let measured = NetworkObservation(
            request: request, diagnosticPath: "/api/event",
            correlation: .init(operationID: NetworkRetry.streamOperationID ?? UUID().uuidString), recordsAttempt: false
          )
          observation = measured
          DiagnosticsRecorder.shared.stream(.connectStart, requestID: measured.id, correlation: measured.correlation, progress: progress)
          @Dependency(\.openCodeTransport) var sessions
          let (bytes, response) = try await sessions.eventStream.bytes(for: measured.request, delegate: measured.delegate)
          httpResponse = response as? HTTPURLResponse
          guard let http = response as? HTTPURLResponse else {
            throw OpenCodeClientError(message: "The event stream returned an invalid response.")
          }
          if http.statusCode == 401 {
            throw OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401)
          }
          guard (200..<300).contains(http.statusCode) else {
            throw OpenCodeClientError(message: "The event stream returned HTTP \(http.statusCode).", statusCode: http.statusCode)
          }
          ServerContact.shared.heard(from: server.persistenceID)
          selfViewReceipts.streamConnected(serverID: server.persistenceID)
          progress.connectedAt = DiagnosticsRecorder.processElapsedSeconds()
          DiagnosticsRecorder.shared.stream(.connected, requestID: measured.id, correlation: measured.correlation,
                                            statusCode: http.statusCode, progress: progress)
          // The server frames one `data: {json}` line per event (no event:/id:
          // fields, no multi-line data) plus `: heartbeat` comment lines.
          let decoder = JSONDecoder()
          for try await line in bytes.lines {
            watchdog.noteLine()
            link.noteStreamActivity(server)
            let now = DiagnosticsRecorder.processElapsedSeconds()
            if let last = progress.lastLineAt, now - last >= 30 {
              DiagnosticsRecorder.shared.stream(.stalled, requestID: measured.id, correlation: measured.correlation, progress: progress)
            }
            if progress.receiveLine(byteCount: line.utf8.count, now: now) {
              DiagnosticsRecorder.shared.stream(.resumed, requestID: measured.id, correlation: measured.correlation, progress: progress)
            }
            guard line.hasPrefix("data:") else { continue }
            guard line.utf8.count - 5 <= 16 * 1_024 * 1_024 else {
              throw OpenCodeClientError(message: "The event stream sent an oversized frame.")
            }
            // JSON tolerates the whitespace after `data:`.
            guard let event = try decodeStreamFrame(Data(line.utf8.dropFirst(5)), decoder: decoder) else { continue }
            // Before any screen hears it, so the read it starts isn't answered
            // from the catalog it replaces.
            if case .catalogChanged(.models, _) = event {
              await OpenCodeReadCache.shared.forgetModelCatalogs(serverID: server.persistenceID)
            }
            if case let .sessionViewChanged(sessionID, idle) = event,
               selfViewReceipts.consumeEcho(serverID: server.persistenceID, sessionID: sessionID, idle: idle) {
              continue
            }
            await batches.receive(event)
          }
          await batches.flush()
          // Before the owner hears it ended, so its next request can't count
          // a stream that's gone as live (the defer covers cancellation).
          link.noteStreamEnded(server)
          continuation.finish(throwing: OpenCodeClientError(message: "The event stream ended."))
        } catch {
          var error = error
          if poolReset.fired {
            // Fresh pools: a stream on the old one may be on a dead socket.
            AppLog.stream.notice("Event stream: connections reset; reconnecting")
            error = OpenCodeClientError.unreachable(.interrupted)
          } else if let expiry = watchdog.expiry {
            // The watchdog cancelled the read; to the stream's owner it's a
            // timeout, which it retries, not a cancellation.
            AppLog.stream.notice("Event stream \(expiry == .connect ? "didn’t open" : "went silent"); reconnecting")
            DiagnosticsRecorder.shared.recordLink("sse_watchdog", detail: expiry.rawValue)
            error = OpenCodeClientError.unreachable(.timedOut)
          }
          endedWith = error
          await batches.flush()
          link.noteStreamEnded(server)
          continuation.finish(throwing: error)
        }
      }
      watchdog.start { task.cancel() }
      poolReset.start { task.cancel() }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private struct EventEnvelope: Decodable {
    var type: String?
    var data: Payload?
    /// Where a catalog event happened; read only for those.
    var location: Payload.Location?
    /// Present only on a server failure frame.
    var _tag: String?
    /// `experimental.job.updated`'s job.
    var job: OpenCodeJob?

    private struct JobPayload: Decodable { var info: JobInfo }

    private enum CodingKeys: String, CodingKey {
      case type, data, location, _tag
    }

    private static let catalogTypes: Set<String> = ["model.updated", "provider.updated", "agent.updated"]

    private static let handledTypes: Set<String> = [
      "server.connected",
      "session.execution.started",
      "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
      "session.created", "session.forked", "session.viewed",
      "session.revert.staged", "session.revert.cleared", "session.revert.committed",
      "session.renamed", "session.deleted", "session.archived", "session.unarchived",
      "session.inbox.cancelled", "session.inbox.enqueued", "session.inbox.delivery.changed", "session.inbox.delivered",
      "session.step.started", "session.step.streamed", "session.step.ended", "session.step.failed",
      "session.text.started", "session.text.delta", "session.text.ended",
      "session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended",
      "session.tool.input.started", "session.tool.input.delta", "session.tool.input.ended",
      "session.tool.called", "session.tool.progress", "session.tool.success", "session.tool.failed",
      "session.message.content.updated", "session.synthetic", "session.instructions.updated",
      "session.agent.selected", "session.model.selected", "session.moved", "session.permissions",
      "session.retry.scheduled", "session.compaction.started",
      "session.compaction.ended", "session.compaction.failed", "session.shell.started", "session.shell.ended",
      "permission.asked", "form.created", "permission.replied", "form.replied", "form.cancelled",
      "shell.created", "shell.exited", "shell.deleted",
      "project.updated",
    ]

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      type = try container.decodeIfPresent(String.self, forKey: .type)
      _tag = try container.decodeIfPresent(String.self, forKey: ._tag)
      if _tag != nil {
        data = nil
      } else if let type, type.hasPrefix("session.reasoning.") {
        // Thinking streams for tens of seconds; its text is never read.
        data = (try? container.decodeIfPresent(Payload.Part.self, forKey: .data)).map {
          Payload(sessionID: $0.sessionID, assistantMessageID: $0.assistantMessageID, ordinal: $0.ordinal)
        }
      } else if type == "experimental.job.updated" {
        // Its `info` is a job, not a shell.
        data = nil
        job = (try? container.decodeIfPresent(JobPayload.self, forKey: .data))?.info.job
      } else if let type, Self.handledTypes.contains(type) {
        data = try? container.decodeIfPresent(Payload.self, forKey: .data)
      } else {
        data = nil
      }
      if let type, Self.catalogTypes.contains(type) {
        location = try? container.decodeIfPresent(Payload.Location.self, forKey: .location)
      }
    }

    struct Payload: Decodable {
      var sessionID: String?
      var parentID: String?
      /// `session.viewed`'s idle watermark, in epoch milliseconds.
      var idle: Double?
      var inboxID: String?
      var title: String?
      var form: Form?
      var assistantMessageID: String?
      var ordinal: Int?
      var delta: String?
      var text: String?
      var id: String?
      var name: String?
      /// `session.execution.interrupted`'s cause (`"superseded"` when a steer
      /// interrupts the active step to start the next one).
      var reason: String?
      var canonical: String?
      var repository: String?
      var icon: OpenCodeProjectIcon?
      var input: OpenCodeJSONValue?
      var metadata: [String: OpenCodeJSONValue]?
      var content: [Content]?
      var error: ErrorPayload?
      var info: ShellInfo?
      /// `session.revert.staged`'s boundary.
      var revert: RevertPayload?
      /// `session.moved`'s destination; other events' locations never spoil
      /// the rest of their payload.
      var location: Lenient<Location>?
      /// `session.inbox.enqueued`'s admitted item; one the app can't read
      /// leaves the rest of the event intact.
      var item: Lenient<InboxItem>?

      /// A tool's text output, metadata and input, bounded as REST bounds
      /// them (`OpenCodeToolBounds`): the transcript keeps only that much, and
      /// a megabyte of shell output mustn't cross to the main thread.
      var textOutput: [String] { OpenCodeToolBounds.output(content?.filter { $0.type == "text" }.compactMap(\.text) ?? []) }
      var boundedMetadata: [String: OpenCodeJSONValue] { metadata.map(OpenCodeToolBounds.metadata) ?? [:] }

      struct InboxItem: Decodable {
        var type: String
        var payload: PendingInputsPayload.Item.Payload?
        var delivery: String?
      }

      struct Lenient<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
      }

      /// Where a streamed part belongs, without its text.
      struct Part: Decodable {
        var sessionID: String?
        var assistantMessageID: String?
        var ordinal: Int?
      }

      struct Form: Decodable { var sessionID: String }
      struct Location: Decodable { var directory: String? }
      struct Content: Decodable {
        var type: String
        var text: String?
      }
    }
  }

  /// One SSE `data:` payload: throws for a server failure frame, nil for a
  /// frame the app ignores. Unhandled event types skip decoding `data`.
  nonisolated static func decodeStreamFrame(
    _ data: Data, decoder: JSONDecoder
  ) throws(OpenCodeClientError) -> OpenCodeServerEvent? {
    guard let envelope = try? decoder.decode(EventEnvelope.self, from: data) else { return nil }
    if envelope._tag != nil { throw OpenCodeClientError(message: "The event stream reported a server failure.") }
    return serverEvent(from: envelope)
  }

  private static func serverEvent(from envelope: EventEnvelope) -> OpenCodeServerEvent? {
    guard let type = envelope.type else { return nil }
    switch type {
    case "server.connected":
      return .connected
    case "session.execution.started":
      guard let id = envelope.data?.sessionID else { return nil }
      return .executionStarted(sessionID: id)
    case "session.execution.succeeded", "session.execution.failed":
      guard let id = envelope.data?.sessionID else { return nil }
      return .executionEnded(sessionID: id)
    case "session.execution.interrupted":
      // A steer interrupts the active step with `reason == "superseded"` and
      // immediately starts the next one; the session hasn't settled.
      guard envelope.data?.reason != "superseded", let id = envelope.data?.sessionID else { return nil }
      return .executionEnded(sessionID: id)
    case "session.created":
      guard let id = envelope.data?.sessionID else { return nil }
      return .sessionCreated(sessionID: id, parentID: envelope.data?.parentID)
    case "session.forked":
      // A fork is a new root: its `parentID` names the session it was copied
      // from, which the server records as `fork_session_id`, not as a parent.
      guard let id = envelope.data?.sessionID else { return nil }
      return .sessionCreated(sessionID: id, parentID: nil)
    case "session.viewed":
      guard let id = envelope.data?.sessionID, let idle = envelope.data?.idle else { return nil }
      return .sessionViewChanged(sessionID: id, idle: Int64(idle))
    case "session.revert.staged":
      guard let id = envelope.data?.sessionID, let boundary = envelope.data?.revert?.messageID else { return nil }
      return .revertChanged(sessionID: id, messageID: boundary, committed: false)
    case "session.revert.cleared", "session.revert.committed":
      guard let id = envelope.data?.sessionID else { return nil }
      return .revertChanged(sessionID: id, messageID: nil, committed: envelope.type == "session.revert.committed")
    case "session.renamed":
      guard let id = envelope.data?.sessionID, let title = envelope.data?.title else { return nil }
      return .sessionRenamed(sessionID: id, title: title)
    case "session.moved":
      guard let id = envelope.data?.sessionID else { return nil }
      // Home invalidates its messages too, as for the events below.
      guard let directory = envelope.data?.location?.value?.directory else { return .messageInvalidated(sessionID: id) }
      return .sessionMoved(sessionID: id, directory: directory)
    case "session.deleted":
      guard let id = envelope.data?.sessionID else { return nil }
      return .sessionDeleted(sessionID: id)
    case "session.archived", "session.unarchived":
      guard let id = envelope.data?.sessionID else { return nil }
      return .sessionArchiveChanged(sessionID: id, isArchived: type == "session.archived")
    case "project.updated":
      guard let id = envelope.data?.id, let canonical = envelope.data?.canonical else { return nil }
      return .projectUpdated(
        project(
          from: ProjectPayload(
            id: id,
            canonical: canonical,
            name: envelope.data?.name,
            repository: envelope.data?.repository,
            icon: envelope.data?.icon
          )
        )
      )
    case "model.updated", "provider.updated":
      return .catalogChanged(.models, directory: envelope.location?.directory)
    case "agent.updated":
      return .catalogChanged(.agents, directory: envelope.location?.directory)
    case "session.inbox.cancelled":
      guard let id = envelope.data?.sessionID, let inputID = envelope.data?.inboxID else { return nil }
      return .inputCancelled(sessionID: id, inputID: inputID)
    case "session.inbox.enqueued", "session.inbox.delivery.changed":
      guard let id = envelope.data?.sessionID else { return nil }
      // The admitted message rides on the event, so it can show before an
      // inbox read, which a delivery at the same instant can empty first.
      let input = envelope.type == "session.inbox.enqueued"
        ? envelope.data.flatMap { data in
          data.inboxID.flatMap { inboxID in
            data.item?.value.flatMap { item in
              pendingInputRows(from: PendingInputsPayload(data: [
                .init(id: inboxID, type: item.type, payload: item.payload, delivery: item.delivery),
              ])).first
            }
          }
        }
        : nil
      return .inputEnqueued(sessionID: id, input: input)
    case "session.inbox.delivered":
      guard let id = envelope.data?.sessionID else { return nil }
      return .inputQueueChanged(sessionID: id, inputID: envelope.data?.inboxID)
    case "session.step.started":
      return contentEvent(envelope) { .stepStarted(messageID: $0) }
    case "session.step.streamed":
      return contentEvent(envelope) { .stepStreamed(messageID: $0) }
    case "session.step.ended", "session.step.failed":
      return contentEvent(envelope) { .stepEnded(messageID: $0) }
    case "session.text.started":
      return ordinalContentEvent(envelope) { .textStarted(messageID: $0, ordinal: $1) }
    case "session.text.delta":
      guard let delta = envelope.data?.delta else { return nil }
      return ordinalContentEvent(envelope) { .textDelta(messageID: $0, ordinal: $1, delta: delta) }
    case "session.text.ended":
      guard let text = envelope.data?.text else { return nil }
      return ordinalContentEvent(envelope) { .textEnded(messageID: $0, ordinal: $1, text: text) }
    case "session.reasoning.started":
      return ordinalContentEvent(envelope) { .reasoningStarted(messageID: $0, ordinal: $1) }
    case "session.reasoning.delta":
      return ordinalContentEvent(envelope) { .reasoningDelta(messageID: $0, ordinal: $1) }
    case "session.reasoning.ended":
      return ordinalContentEvent(envelope) { .reasoningEnded(messageID: $0, ordinal: $1) }
    case "session.tool.input.started":
      guard let name = envelope.data?.name else { return nil }
      return toolContentEvent(envelope) { messageID, toolID, _ in
        .toolInputStarted(messageID: messageID, toolID: toolID, name: name)
      }
    case "session.tool.input.delta":
      return toolContentEvent(envelope) { messageID, toolID, payload in
        .toolInputDelta(messageID: messageID, toolID: toolID, delta: payload.delta ?? "")
      }
    case "session.tool.input.ended":
      return toolContentEvent(envelope) { messageID, toolID, payload in
        .toolInputEnded(messageID: messageID, toolID: toolID, text: (payload.text ?? "").bounded(to: OpenCodeToolBounds.textLimit))
      }
    case "session.tool.called":
      return toolContentEvent(envelope) { messageID, toolID, payload in
        .toolCalled(messageID: messageID, toolID: toolID, input: payload.input?.bounded() ?? .object([:]))
      }
    case "session.tool.progress":
      return toolContentEvent(envelope) { messageID, toolID, payload in
        .toolProgress(messageID: messageID, toolID: toolID, metadata: payload.boundedMetadata)
      }
    case "session.tool.success":
      return toolContentEvent(envelope) { messageID, toolID, payload in
        .toolSucceeded(messageID: messageID, toolID: toolID, output: payload.textOutput, metadata: payload.boundedMetadata)
      }
    case "session.tool.failed":
      return toolContentEvent(envelope) { messageID, toolID, payload in
        .toolFailed(
          messageID: messageID, toolID: toolID, error: payload.error?.message ?? "Tool failed",
          errorType: payload.error?.type, output: payload.textOutput, metadata: payload.boundedMetadata
        )
      }
    case "session.message.content.updated", "session.synthetic", "session.instructions.updated",
         "session.agent.selected", "session.model.selected", "session.permissions",
         "session.retry.scheduled", "session.compaction.started",
         "session.compaction.ended", "session.compaction.failed", "session.shell.started", "session.shell.ended":
      guard let sessionID = envelope.data?.sessionID else { return nil }
      return .messageInvalidated(sessionID: sessionID)
    case "permission.asked", "form.created":
      guard let id = envelope.data?.sessionID ?? envelope.data?.form?.sessionID, id != "global" else { return nil }
      return .attentionChanged(askedSessionID: id)
    case "permission.replied", "form.replied", "form.cancelled":
      guard envelope.data?.sessionID != nil else { return nil }
      return .attentionChanged(askedSessionID: nil)
    case "shell.created":
      guard let info = envelope.data?.info, info.status == "running" else { return nil }
      return .shellStarted(info.shell(isListed: false))
    case "shell.exited", "shell.deleted":
      guard let id = envelope.data?.id else { return nil }
      return .shellEnded(shellID: id)
    case "experimental.job.updated":
      return envelope.job.map { .jobUpdated($0) }
    default:
      return nil
    }
  }

  private static func contentEvent(
    _ envelope: EventEnvelope,
    make: (String) -> OpenCodeLiveContentEvent
  ) -> OpenCodeServerEvent? {
    guard let payload = envelope.data, let sessionID = payload.sessionID,
          let messageID = payload.assistantMessageID else { return nil }
    return .contentBatch(sessionID: sessionID, events: [make(messageID)])
  }

  private static func ordinalContentEvent(
    _ envelope: EventEnvelope,
    make: (String, Int) -> OpenCodeLiveContentEvent
  ) -> OpenCodeServerEvent? {
    guard let ordinal = envelope.data?.ordinal else { return nil }
    return contentEvent(envelope) { make($0, ordinal) }
  }

  private static func toolContentEvent(
    _ envelope: EventEnvelope,
    make: (String, String, EventEnvelope.Payload) -> OpenCodeLiveContentEvent
  ) -> OpenCodeServerEvent? {
    guard let payload = envelope.data, let toolID = payload.id else { return nil }
    return contentEvent(envelope) { make($0, toolID, payload) }
  }
}
