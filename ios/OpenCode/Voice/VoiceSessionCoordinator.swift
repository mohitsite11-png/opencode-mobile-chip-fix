import Foundation

/// Wires microphone → socket and socket → speaker, owning the timing rules
/// that must never live in a reducer: barge-in truncation, one-response-at-a-time creation, and moving the call to a
/// fresh Realtime session (the 60-minute limit, a dropped network) without
/// the reducer noticing more than a brief Reconnecting.
nonisolated protocol VoiceSocketConnection: Sendable {
  associatedtype ServerEvent: Sendable
  associatedtype Command: Sendable
  var events: AsyncThrowingStream<ServerEvent, any Error> { get }
  var send: @Sendable (Command) async throws -> Void { get }
  var close: @Sendable () async -> Void { get }
}

nonisolated extension VoiceSocketConnection {
  /// Control frames are infrequent and must leave a diagnostic when they fail.
  /// Audio chunks keep their existing best-effort, unlogged path.
  func sendControl(_ command: Command, named name: StaticString) async throws {
    do {
      try await send(command)
    } catch {
      VoiceControlSend.recordFailure(name, error: error)
      throw error
    }
  }

  @discardableResult
  func sendControlIfPossible(_ command: Command, named name: StaticString) async -> Bool {
    do {
      try await sendControl(command, named: name)
      return true
    } catch {
      // sendControl recorded the failure; the caller owns recovery/queueing.
      return false
    }
  }
}

extension RealtimeConnection: VoiceSocketConnection {}
extension LiveConnection: VoiceSocketConnection {}

nonisolated struct VoiceCallSocket<Connection: VoiceSocketConnection, PendingAppend: Sendable>: Sendable {
  let id: Int
  let connection: Connection
  let openedAt: Date
  /// Opened with the call so far as context (every socket but the first).
  let seeded: Bool
  var task: Task<Void, Never>?
  var expiresAt: Date?
  /// The service has confirmed the session (`session.created` / `session.started`).
  var ready = false
  /// `attached()` has finished sending mute, catch-up, and queued appends.
  var attached = false
  /// Appends queued for a standby before it confirmed.
  var pendingAppends: [PendingAppend] = []
}

/// Why the active session went away.
nonisolated enum VoiceSessionLoss: Sendable {
  case closed((any Error)?)
  case expired(reason: String, message: String)

  static func expired(_ reason: String) -> Self {
    .expired(reason: reason, message: reason)
  }

  static func expired(_ error: RealtimeServerError) -> Self {
    .expired(reason: error.code ?? error.message, message: error.message)
  }

  var transportError: (any Error)? {
    if case let .closed(error) = self { error } else { nil }
  }

  var expiredReason: String? {
    if case let .expired(reason, _) = self { reason } else { nil }
  }

  /// Why a call whose first session never confirmed didn't start.
  var callError: any Error {
    switch self {
    case let .closed(error): error ?? RealtimeClientError.closed("The voice connection closed.")
    case let .expired(_, message): RealtimeClientError.closed(message)
    }
  }
}

/// Shared socket rotation, reconnect backoff, and uplink quality state for a
/// voice coordinator actor.
nonisolated struct VoiceSessionLifecycle<Connection: VoiceSocketConnection, PendingAppend: Sendable>: Sendable {
  typealias Socket = VoiceCallSocket<Connection, PendingAppend>

  var audio: VoiceAudioSession?
  var active: Socket?
  /// A seeded replacement waiting for a quiet moment.
  var standby: Socket?
  var nextSocketID = 0
  var hasConnected = false
  var isReconnecting = false
  var atEar = false
  /// Reconnects since a session last confirmed.
  var reconnectAttempts = 0
  var tasks: [Task<Void, Never>] = []
  var rotationTask: Task<Void, Never>?
  var reconnectTask: Task<Void, Never>?
  var uplink = VoiceUplinkWatch()
  var uplinkTask: Task<Void, Never>?
  /// WebRTC's own view of the path (loss, concealment, a dropped link).
  var linkPoor = false
  var reportedPoor = false
  var continuation: AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation?
  var finished = false
}

protocol VoiceSessionCoordinator: Actor {
  associatedtype Connection: VoiceSocketConnection
  associatedtype PendingAppend: Sendable = Never
  typealias Socket = VoiceCallSocket<Connection, PendingAppend>
  typealias Loss = VoiceSessionLoss

  var timing: VoiceCallTiming { get }
  var diagnostics: DiagnosticsRecorder { get }
  var lifecycle: VoiceSessionLifecycle<Connection, PendingAppend> { get set }
  var defaultSessionLimit: TimeInterval { get }
  var defaultDiagnosticDomain: String { get }
  var expiredDiagnosticDomain: String { get }
  var canSwapToStandby: Bool { get }

  func open(seeded: Bool) async throws -> Socket
  func handle(_ event: Connection.ServerEvent, socket id: Int) async
  func activate(_ socket: Socket) async
  func retireSessionState()
  func forwardCapture(_ chunk: Data) async
  func handle(_ event: VoiceAudioEvent) async
  func completeFunction(callID: String, output: String) async
  func closeDelegation(callID: String, reason: VoiceDelegationCloseReason) async
  func retarget() async
  func setMuted(_ muted: Bool) async
  func finish(error: (any Error)?) async
}

extension VoiceSessionCoordinator {
  var audio: VoiceAudioSession? { get { lifecycle.audio } set { lifecycle.audio = newValue } }
  var active: Socket? { get { lifecycle.active } set { lifecycle.active = newValue } }
  var standby: Socket? { get { lifecycle.standby } set { lifecycle.standby = newValue } }
  var hasConnected: Bool { get { lifecycle.hasConnected } set { lifecycle.hasConnected = newValue } }
  var atEar: Bool { get { lifecycle.atEar } set { lifecycle.atEar = newValue } }
  var continuation: AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation? { get { lifecycle.continuation } set { lifecycle.continuation = newValue } }
  var finished: Bool { get { lifecycle.finished } set { lifecycle.finished = newValue } }
  var isFinished: Bool { lifecycle.finished }
  var connection: Connection? { lifecycle.active?.connection }
  /// The call hasn't ended and the calling task (a reconnect, a rotation) is still wanted.
  var isRunning: Bool { !lifecycle.finished && lifecycle.continuation != nil && !Task.isCancelled }

  func retarget() async {}

  func setAtEar(_ atEar: Bool) async {
    guard !lifecycle.finished else { return }
    lifecycle.atEar = atEar
    await lifecycle.audio?.setAtEar(atEar)
  }

  func end() async {
    await finish(error: nil)
  }

  /// Starts audio first (so a denied microphone never opens a billed session),
  /// then opens the initial socket and wires the event stream.
  func startAudioThenSocket(
    atEar initialAtEar: Bool,
    audio audioClient: VoiceAudioClient
  ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    guard !lifecycle.finished, !Task.isCancelled else { throw CancellationError() }
    lifecycle.atEar = initialAtEar
    let audio = try await audioClient.start(atEar: initialAtEar)
    guard !lifecycle.finished, !Task.isCancelled else {
      await audio.stop()
      throw CancellationError()
    }
    lifecycle.audio = audio
    if lifecycle.atEar != initialAtEar {
      await audio.setAtEar(lifecycle.atEar)
    }
    do {
      let socket = try await open(seeded: false)
      guard !lifecycle.finished, !Task.isCancelled else {
        await discard(socket)
        throw CancellationError()
      }
      lifecycle.active = socket
    } catch {
      lifecycle.audio = nil
      await audio.stop()
      throw error
    }
    return makeEventStream(audio: audio)
  }

  func makeEventStream(
    audio: VoiceAudioSession,
    yieldConnectedIfReady: Bool = false
  ) -> AsyncThrowingStream<VoiceCallEvent, any Error> {
    let (events, continuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    lifecycle.continuation = continuation
    // The reducer's effect is the only consumer. When it is cancelled (the
    // chat was left, or the session was swapped in place) nobody will call
    // `end`, so the call must hang up with it rather than keep the
    // microphone and socket open with no UI.
    continuation.onTermination = { [weak self] _ in
      Task { await self?.finish(error: nil) }
    }
    if yieldConnectedIfReady, lifecycle.hasConnected {
      continuation.yield(.connected)
    }
    lifecycle.tasks.append(Task { [weak self] in
      for await chunk in audio.capture {
        guard let self else { return }
        await self.forwardCapture(chunk)
      }
    })
    lifecycle.tasks.append(Task { [weak self] in
      for await event in audio.events {
        guard let self else { return }
        await self.handle(event)
      }
    })
    watchUplink()
    return events
  }

  func openSocket(
    seeded: Bool,
    connect: () async throws -> Connection,
    seed: (Connection) async throws -> Void = { _ in }
  ) async throws -> Socket {
    let connection: Connection
    do {
      connection = try await connect()
    } catch {
      diagnostics.recordVoiceSocket("voice_connect_failed", RealtimeTransportDiagnostic(error: error), error: error)
      throw error
    }
    if seeded {
      guard isRunning else {
        await connection.close()
        throw CancellationError()
      }
      do {
        try await seed(connection)
      } catch {
        await connection.close()
        throw error
      }
    }
    return makeSocket(connection: connection, seeded: seeded)
  }

  func makeSocket(connection: Connection, seeded: Bool) -> Socket {
    let id = lifecycle.nextSocketID
    lifecycle.nextSocketID += 1
    var socket = Socket(id: id, connection: connection, openedAt: Date(), seeded: seeded)
    socket.task = Task { [weak self] in
      do {
        for try await event in connection.events {
          guard let self else { return }
          await self.handle(event, socket: id)
        }
        await self?.socketClosed(id, error: nil)
      } catch {
        await self?.socketClosed(id, error: error)
      }
    }
    return socket
  }

  func noteSessionConfirmed(expiresAt: Date?) async {
    lifecycle.active?.ready = true
    lifecycle.active?.expiresAt = expiresAt
    if !lifecycle.hasConnected {
      lifecycle.hasConnected = true
      await lifecycle.audio?.noteConnected()
      lifecycle.continuation?.yield(.connected)
    }
  }

  func noteSocketAttached(resetLinkQuality: Bool = false) {
    lifecycle.reconnectAttempts = 0
    if resetLinkQuality {
      lifecycle.linkPoor = false
      reportConnectionQuality()
    }
    if lifecycle.isReconnecting {
      diagnostics.recordVoiceMark("voice_socket_reconnected")
      lifecycle.isReconnecting = false
      lifecycle.continuation?.yield(.reconnected)
    }
  }

  func discardStandby() async {
    guard let dead = lifecycle.standby else { return }
    lifecycle.standby = nil
    await discard(dead)
  }

  func discardStandbyAndRescheduleRotation() async {
    guard lifecycle.standby != nil else { return }
    await discardStandby()
    if let active = lifecycle.active, active.ready {
      scheduleRotation(for: active)
    }
  }

  func scheduleRotation(for socket: Socket) {
    lifecycle.rotationTask?.cancel()
    let (prepareAt, forceAt) = timing.rotationDeadlines(
      openedAt: socket.openedAt,
      expiresAt: socket.expiresAt,
      defaultLimit: defaultSessionLimit
    )
    lifecycle.rotationTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(max(0, prepareAt.timeIntervalSinceNow)))
      guard !Task.isCancelled else { return }
      await self?.prepareStandby()
      try? await Task.sleep(for: .seconds(max(0, forceAt.timeIntervalSinceNow)))
      guard !Task.isCancelled else { return }
      await self?.swapToStandby(force: true)
    }
  }

  func prepareStandby() async {
    guard lifecycle.standby == nil, lifecycle.active != nil, lifecycle.continuation != nil else { return }
    guard let socket = try? await open(seeded: true) else { return }
    guard isRunning, lifecycle.standby == nil, lifecycle.active != nil else {
      await discard(socket)
      return
    }
    lifecycle.standby = socket
  }

  func discard(_ socket: Socket) async {
    socket.task?.cancel()
    await socket.connection.close()
  }

  /// Swaps at a turn boundary: nobody speaking, no response, playback drained.
  func swapToStandby(force: Bool = false) async {
    guard let standby = lifecycle.standby, standby.ready, lifecycle.active != nil else { return }
    guard force || canSwapToStandby else { return }
    diagnostics.recordVoiceMark(force ? "voice_rotation_forced" : "voice_rotation_swapped")
    await activate(standby)
  }

  func socketClosed(_ id: Int, error: (any Error)?) async {
    if lifecycle.standby?.id == id {
      lifecycle.standby = nil
      return
    }
    await socketLost(id, .closed(error))
  }

  /// The active session ended unexpectedly (a network drop, the time limit):
  /// move to the standby if it's ready, or reconnect.
  func socketLost(_ id: Int, _ loss: Loss) async {
    guard let lost = lifecycle.active, lost.id == id, lifecycle.continuation != nil else { return }
    diagnostics.recordVoiceLoss(
      expiredReason: loss.expiredReason,
      error: loss.transportError,
      defaultDomain: defaultDiagnosticDomain,
      expiredDomain: expiredDiagnosticDomain,
      connected: lost.ready
    )
    // Every state change happens before the first await.
    lifecycle.active = nil
    lost.task?.cancel()
    lifecycle.rotationTask?.cancel()
    lifecycle.rotationTask = nil
    lifecycle.reconnectTask?.cancel()
    lifecycle.reconnectTask = nil
    retireSessionState()
    guard lifecycle.hasConnected else {
      // The call's first session never confirmed: the call didn't start.
      await finish(error: loss.callError)
      await lost.connection.close()
      return
    }
    if let standby = lifecycle.standby, standby.ready {
      diagnostics.recordVoiceMark("voice_standby_promoted")
      await activate(standby)
      await lost.connection.close()
      return
    }
    let failed = lifecycle.standby
    lifecycle.standby = nil
    failed?.task?.cancel()
    if !lifecycle.isReconnecting {
      lifecycle.isReconnecting = true
      lifecycle.continuation?.yield(.reconnecting)
    }
    let error = loss.transportError
    lifecycle.reconnectTask = Task { [weak self] in await self?.reconnect(after: error) }
    await lost.connection.close()
    await failed?.connection.close()
  }

  /// Retries count across replacements that connect but fail before the
  /// service confirms them; only a confirmed session resets them.
  func reconnect(after error: (any Error)?) async {
    var lastError = error
    while lifecycle.reconnectAttempts < timing.retryDelays.count {
      let delay = timing.retryDelays[lifecycle.reconnectAttempts]
      lifecycle.reconnectAttempts += 1
      try? await Task.sleep(for: .seconds(delay))
      guard isRunning else { return }
      do {
        let socket = try await open(seeded: true)
        await activate(socket)
        return
      } catch {
        guard isRunning else { return }
        lastError = error
      }
    }
    diagnostics.recordVoiceSocket(
      "voice_reconnect_exhausted",
      lastError.map { RealtimeTransportDiagnostic(error: $0) }
        ?? RealtimeTransportDiagnostic(domain: defaultDiagnosticDomain, code: 0),
      error: lastError
    )
    await finish(error: RealtimeClientError.dropped)
  }

  func watchUplink() {
    lifecycle.uplinkTask?.cancel()
    lifecycle.uplinkTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(250))
        await self?.checkUplink()
      }
    }
  }

  func checkUplink() {
    if let poor = lifecycle.uplink.check(at: Date()) { uplinkChanged(poor) }
  }

  func uplinkSendStarted() {
    lifecycle.uplink.sendStarted(at: Date())
  }

  func uplinkSendFinished() {
    if let poor = lifecycle.uplink.sendFinished(at: Date()) { uplinkChanged(poor) }
  }

  func setLinkPoor(_ poor: Bool) {
    lifecycle.linkPoor = poor
    reportConnectionQuality()
  }

  func uplinkChanged(_ poor: Bool) {
    reportConnectionQuality()
  }

  /// Weak if sends back up (WebSocket) or the WebRTC path is losing audio.
  func reportConnectionQuality() {
    let poor = lifecycle.uplink.isPoor || lifecycle.linkPoor
    guard poor != lifecycle.reportedPoor else { return }
    lifecycle.reportedPoor = poor
    lifecycle.continuation?.yield(.connectionPoor(poor))
  }

  func finishLifecycle(error: (any Error)?) async {
    let continuation = lifecycle.continuation
    lifecycle.continuation = nil
    for task in lifecycle.tasks { task.cancel() }
    lifecycle.uplinkTask?.cancel()
    lifecycle.tasks.removeAll()
    lifecycle.rotationTask?.cancel()
    lifecycle.reconnectTask?.cancel()
    let sockets = [lifecycle.active, lifecycle.standby].compactMap(\.self)
    for socket in sockets { socket.task?.cancel() }
    lifecycle.active = nil
    lifecycle.standby = nil
    let audio = lifecycle.audio
    lifecycle.audio = nil
    // Stop the microphone/speaker and finish the stream before closing sockets
    // so a stalled TCP connection can never leave the mic open.
    await audio?.stop()
    if let error {
      continuation?.finish(throwing: error)
    } else {
      continuation?.finish()
    }
    for socket in sockets {
      await socket.connection.close()
    }
  }
}
