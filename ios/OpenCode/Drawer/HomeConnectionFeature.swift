import ComposableArchitecture
import Foundation

/// The event-stream lifecycle, retry timers, and last-known activity deadline.
/// Home reconciles REST snapshots into its session list and coordinates requests
/// on open screens; those operations can settle this child's connection state.
@Reducer
struct HomeConnectionFeature {
  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    enum ConnectionStatus: Equatable { case reconnecting, connected, disconnected }
    var connectionStatus = ConnectionStatus.connected
    /// Why the event stream last failed for good.
    var connectionErrorMessage: String?
    /// The server refused the credentials with a 401: retrying can't help
    /// until they're edited or the server is paired again.
    var credentialsRejected = false
    var isConnected: Bool { connectionStatus == .connected }
    /// A live stream has connected in this process.
    var hasConnected = false
    /// `.task` owns the event stream, so foregrounding can restart it.
    var isStreaming = false
    var isEventStreamLive = false
    @ObservationStateIgnored var snapshotFailures = 0
    var lastKnownActivityDeadline: Date?
    /// A reconnect has outlasted `ServerFlowTunables.grace`, or
    /// the person asked for it: screens may say so.
    var showsRecovery = false
    /// Between losing the server (or launching without it) and hearing from
    /// it again, timed by `CancelID.connectionGrace`.
    @ObservationStateIgnored var isRecovering = false
    /// Attempts that failed since the reconnect began.
    @ObservationStateIgnored var recoveryFailures = 0
    /// `ServerFlowTunables.offlineGrace` has passed: the next failure, or the
    /// second in all, reads as Offline.
    @ObservationStateIgnored var offlineGraceElapsed = false
    /// Left for the background and not yet active again.
    @ObservationStateIgnored var isInBackground = false

    /// What screens show. A reconnect stays quiet through its grace, so a
    /// handoff, a cold launch or a return to the app that recovers in a
    /// moment shows nothing at all.
    var displayedStatus: ConnectionStatus {
      connectionStatus == .reconnecting && !showsRecovery ? .connected : connectionStatus
    }

    /// Whether becoming active should restart the event stream and read
    /// Home again: after the background (the stream may have been cut
    /// meanwhile), without a live stream, or after a stream silent long
    /// enough (`foregroundSilence`) to have missed its heartbeats. Pulling
    /// down Control Center or a system alert leaves a healthy stream alone.
    func resyncsWhenActive(silence: Duration?) -> Bool {
      guard !credentialsRejected else { return false }
      return isInBackground || !isEventStreamLive || (silence ?? .zero) >= HomeConnectionFeature.foregroundSilence
    }

    /// No reconnect to settle: `settleRecovery` would change nothing.
    var isRecoverySettled: Bool {
      !isRecovering && !showsRecovery && recoveryFailures == 0 && !offlineGraceElapsed
    }

    /// Heard from the server: the reconnect, and its timer, are over.
    mutating func settleRecovery() {
      isRecovering = false
      showsRecovery = false
      recoveryFailures = 0
      offlineGraceElapsed = false
    }
  }

  enum Action: Equatable {
    case task
    case sceneEnteredBackground
    /// The scene became active again (from the background, or from a brief
    /// interruption such as Control Center).
    case sceneBecameActive
    case serverConnected(OpenCodeServer)
    case eventStreamFailed(OpenCodeClientError)
    case connectionLost
    case snapshotFailed
    case snapshotRetryRequested
    case lastKnownActivityExpired
    case networkRerouted
    case retryConnectionTapped
    case reconnectingGraceElapsed
    /// `pathDown`: the phone has had no network path for
    /// `ServerFlowTunables.unsatisfiedOfflineGrace`.
    case offlineGraceElapsed(pathDown: Bool)
    case serverEvent(OpenCodeServerEvent)
  }

  // Home also cancels retries after an authoritative snapshot settles. Keep one
  // cancellation identity across that coordination boundary.
  typealias CancelID = HomeFeature.CancelID
  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.continuousClock) var clock
  @Dependency(\.networkPath) var networkPath
  @Dependency(\.serverLink) var serverLink
  @Dependency(\.backgroundTime) var backgroundTime
  @Dependency(\.homeSnapshotDate) var snapshotDate

  /// A stream silent this long has missed its heartbeats (every 15 s).
  nonisolated static let foregroundSilence: Duration = .seconds(20)

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        state.isStreaming = true
        let networkPath = networkPath
        return .merge(
          eventStream(state.server),
          .run { send in
            for await _ in networkPath.reroutes() { await send(.networkRerouted) }
          }
          .cancellable(id: CancelID.networkPath, cancelInFlight: true),
          state.isConnected ? .none : lastKnownActivityExpiry(state),
          state.connectionStatus == .reconnecting ? beginRecovery(&state, visible: false) : .none
        )

      case .sceneEnteredBackground:
        state.isInBackground = true
        // Nothing reads as Offline while nobody is looking; coming back
        // starts the reconnect over.
        state.settleRecovery()
        let grace = Effect<Action>.cancel(id: CancelID.connectionGrace)
        guard state.isEventStreamLive else { return .merge(grace, .cancel(id: CancelID.events)) }
        // Hold the live stream briefly so a quick return has already caught up.
        return .merge(
          grace,
          .run { _ in await backgroundTime.hold("Live updates", HomeFeature.liveUpdatesAfterLeaving) }
            .cancellable(id: CancelID.liveUpdatesAfterLeaving, cancelInFlight: true)
        )

      case .sceneBecameActive:
        let resyncs = state.resyncsWhenActive(silence: serverLink.streamSilence(state.server.persistenceID))
        state.isInBackground = false
        guard resyncs else { return .none }
        return resync(&state, visible: false, resetting: .foreground)

      case var .serverConnected(server):
        // The stream started before any rename since; the name on screen wins.
        server.name = state.server.name
        state.server = server
        // Offline no longer holds; the snapshot that follows says connected.
        if state.connectionStatus == .disconnected { state.connectionStatus = .reconnecting }
        state.hasConnected = true
        state.isEventStreamLive = true
        state.connectionErrorMessage = nil
        state.credentialsRejected = false
        state.settleRecovery()
        PerfTimeline.streamConnected()
        return .cancel(id: CancelID.connectionGrace)

      case let .eventStreamFailed(error):
        if state.isEventStreamLive { PerfTimeline.streamLost() }
        state.connectionErrorMessage = error.message
        state.credentialsRejected = error.statusCode == HomeFeature.State.credentialsRejectedStatus
        state.isEventStreamLive = false
        return goOffline(&state)

      case .connectionLost:
        let wasConnected = state.isConnected
        if state.isEventStreamLive { PerfTimeline.streamLost() }
        state.isEventStreamLive = false
        if wasConnected {
          state.connectionStatus = .reconnecting
          state.lastKnownActivityDeadline = snapshotDate.now.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
        }
        let expiry = wasConnected ? lastKnownActivityExpiry(state) : .none
        guard !state.isInBackground else {
          // No reconnect loop in the background: becoming active starts one.
          return .merge(expiry, .cancel(id: CancelID.events), .cancel(id: CancelID.liveUpdatesAfterLeaving))
        }
        return .merge(expiry, recoveryFailed(&state))

      case .snapshotFailed:
        guard state.isEventStreamLive else { return recoveryFailed(&state) }
        state.snapshotFailures += 1
        let delays = HomeFeature.snapshotRetryDelays
        let delay = delays[min(state.snapshotFailures, delays.count) - 1]
        return .run { send in
          try await clock.sleep(for: .seconds(delay))
          await send(.snapshotRetryRequested)
        }
        .cancellable(id: CancelID.snapshotRetry, cancelInFlight: true)

      case .lastKnownActivityExpired:
        state.lastKnownActivityDeadline = nil
        return .none

      case .networkRerouted:
        AppLog.stream.info("Network route changed")
        guard state.isStreaming, !state.credentialsRejected else { return .none }
        state.isEventStreamLive = false
        guard !state.isInBackground else {
          // A stream on the old route is stranded; reconnecting waits for
          // the app to be active again. What runs meanwhile (a call's
          // requests) still gets fresh pools and races the addresses again.
          startConnectionsOver(state.server, .reroute)
          return .merge(
            .cancel(id: CancelID.events),
            .cancel(id: CancelID.liveUpdatesAfterLeaving)
          )
        }
        startConnectionsOver(state.server, .reroute)
        return eventStream(state.server)

      case .retryConnectionTapped:
        guard !state.credentialsRejected else { return .none }
        return resync(&state, visible: true, resetting: .retry)

      case .reconnectingGraceElapsed:
        guard state.isRecovering, state.connectionStatus == .reconnecting else { return .none }
        state.showsRecovery = true
        return .none

      case let .offlineGraceElapsed(pathDown):
        guard state.isRecovering, state.connectionStatus == .reconnecting else { return .none }
        state.offlineGraceElapsed = true
        return pathDown || state.recoveryFailures >= 2 ? goOffline(&state) : .none

      case .snapshotRetryRequested, .serverEvent:
        // Transport output consumed by Home's snapshot/session coordination.
        return .none
      }
    }
  }

  /// Restarts the stream and, unless connected, the reconnect. `visible`
  /// skips the quiet grace: the person asked (Try Again) and expects to see it.
  private func resync(_ state: inout State, visible: Bool, resetting reason: ServerLinkReset) -> Effect<Action> {
    state.isEventStreamLive = false
    var recovery: Effect<Action> = .none
    if !state.isConnected {
      state.connectionStatus = .reconnecting
      state.settleRecovery()
      recovery = beginRecovery(&state, visible: visible)
    }
    guard state.isStreaming else { return .merge(.cancel(id: CancelID.liveUpdatesAfterLeaving), recovery) }
    startConnectionsOver(state.server, reason)
    return .merge(
      .cancel(id: CancelID.liveUpdatesAfterLeaving),
      recovery,
      eventStream(state.server)
    )
  }

  /// Fresh pools (when `reason` calls for them) and the addresses raced
  /// again, while the action that asked is reduced: before this action's
  /// stream, Home's snapshot or an open screen's resume reads start (their
  /// effects run after this turn), so none of them is sent on the old pool
  /// only to be interrupted into a retry wait. A reset can be skipped (too
  /// soon after another, a short trip away); forgetting the address can't.
  private func startConnectionsOver(_ server: OpenCodeServer, _ reason: ServerLinkReset) {
    serverLink.resetConnections(reason)
    serverLink.invalidate(server, nil)
  }

  /// Starts the reconnect's timer unless one is running: quiet until
  /// `grace`, Offline once `offlineGrace` has passed with two
  /// failed attempts, or `unsatisfiedOfflineGrace` with no network path.
  private func beginRecovery(_ state: inout State, visible: Bool) -> Effect<Action> {
    if visible { state.showsRecovery = true }
    guard !state.isRecovering else { return .none }
    state.isRecovering = true
    state.recoveryFailures = 0
    state.offlineGraceElapsed = false
    let networkPath = networkPath
    let quiet = Duration.seconds(ServerFlowTunables.grace.value)
    let pathDown = Duration.seconds(ServerFlowTunables.unsatisfiedOfflineGrace.value)
    let offline = Duration.seconds(ServerFlowTunables.offlineGrace.value)
    return .run { send in
      var elapsed = Duration.zero
      if !visible {
        try await clock.sleep(for: quiet)
        elapsed = quiet
        await send(.reconnectingGraceElapsed)
      }
      if pathDown > elapsed {
        try await clock.sleep(for: pathDown - elapsed)
        elapsed = pathDown
      }
      if networkPath.isOffline() {
        await send(.offlineGraceElapsed(pathDown: true))
        return
      }
      if offline > elapsed { try await clock.sleep(for: offline - elapsed) }
      await send(.offlineGraceElapsed(pathDown: networkPath.isOffline()))
    }
    .cancellable(id: CancelID.connectionGrace, cancelInFlight: true)
  }

  /// One more attempt failed while reconnecting.
  private func recoveryFailed(_ state: inout State) -> Effect<Action> {
    guard state.connectionStatus != .disconnected, !state.isInBackground else { return .none }
    state.connectionStatus = .reconnecting
    let recovery = beginRecovery(&state, visible: false)
    state.recoveryFailures += 1
    guard state.offlineGraceElapsed, state.recoveryFailures >= 2 else { return recovery }
    return .merge(recovery, goOffline(&state))
  }

  private func goOffline(_ state: inout State) -> Effect<Action> {
    state.connectionStatus = .disconnected
    state.settleRecovery()
    return .cancel(id: CancelID.connectionGrace)
  }

  /// A route change, a return or Try Again starts connections over first
  /// (`startConnectionsOver`), before this stream or its race opens one.
  func eventStream(_ server: OpenCodeServer) -> Effect<Action> {
    let events = openCodeClient.events
    let networkPath = networkPath
    let link = serverLink
    return .run { [clock] send in
      var schedule = RetrySchedule(.stream, clock: clock, environment: networkPath.retryEnvironment)
      var overflowSchedule = RetrySchedule(.streamOverflow, clock: clock, environment: networkPath.retryEnvironment)
      // Every fresh start races the addresses: the one that answered last
      // may be on a network the phone just left. An overflow reconnects to
      // the same address.
      var races = server.candidateURLs.count > 1
      var target = link.resolve(server)
      // Read only after an overflow, so a clean stream never reads the clock.
      var sinceOverflowReconnect: (@Sendable () -> Duration)?
      let operationID = UUID().uuidString
      let log = AppLog.stream
      while !Task.isCancelled {
        if races { target = link.resolve(server) }
        var connected = false
        var overflowed = false
        var raceFailed = false
        if races {
          do throws(OpenCodeClientError) {
            target = try await link.probe(server)
          } catch {
            guard !Task.isCancelled else { return }
            if error.statusCode == 401 {
              log.error("Stopped: the server rejected the credentials")
              await send(.eventStreamFailed(error))
              return
            }
            log.notice("No address answered: \(error.logSummary)")
            raceFailed = true
          }
        }
        if !raceFailed {
          let opened = ContinuousClock.now
          let stream = NetworkRetry.$streamOperationID.withValue(operationID) { events(target) }
          do {
            for try await event in stream {
              if event == .connected {
                connected = true
                schedule.reset()
                link.adopt(target)
                log.info("Connected over \(ConnectionRoute(url: target.url).rawValue)")
                await send(.serverConnected(target))
              } else {
                await send(.serverEvent(event))
              }
            }
          } catch {
            guard !Task.isCancelled else { return }
            overflowed = error is EventStreamOverflow
            let lasted = (ContinuousClock.now - opened).logSummary
            if let failure = error as? OpenCodeClientError {
              log.notice("Stream \(connected ? "dropped after \(lasted)" : "failed"): \(failure.statusCode.map { "HTTP \($0)" } ?? failure.transport?.rawValue ?? "stream ended")")
            } else {
              log.notice("Stream \(connected ? "dropped after \(lasted)" : "failed"): \(OpenCodeClient.logDescription(error))")
            }
            if let failure = error as? OpenCodeClientError, failure.statusCode == 401 {
              log.error("Stopped: the server rejected the credentials")
              await send(.eventStreamFailed(failure))
              return
            }
          }
        }
        guard !Task.isCancelled else { return }
        // A connection that ends without local data loss can clear the
        // overload history, as can one that kept up for a quiet stretch
        // before it fell behind: that overflow is a new burst, not the
        // last one still draining. Merely receiving `.connected` cannot.
        if connected, !overflowed || (sinceOverflowReconnect?() ?? .zero) >= Self.overflowQuietStretch {
          overflowSchedule.reset()
        }
        // Requests meanwhile race again rather than follow the stream's
        // address into the same failure (an overflow is local: keep it).
        if !overflowed, !raceFailed { link.invalidate(server, target.url) }
        await send(.connectionLost)
        if overflowed {
          races = false
          guard let pause = overflowSchedule.next(after: .transient(retryAfter: nil)) else { return }
          log.notice("Reconnecting after overflow: \(pause.kind.logSummary)")
          guard await pause.run() else { return }
          sinceOverflowReconnect = Self.stopwatch(clock)
          continue
        }
        races = server.candidateURLs.count > 1
        guard let pause = schedule.next(after: .transient(retryAfter: nil)) else { return }
        log.notice("Reconnecting: \(pause.kind.logSummary), sooner if the route changes or the server answers")
        let cued = LockIsolated(false)
        guard await pause.run(wake: {
          await networkPath.nextReconnectCue(server: server.persistenceID)
          if !Task.isCancelled { cued.setValue(true) }
        }) else { return }
        // The route changed, the network came back, or the server answered:
        // whatever kept it away is gone, so the backoff starts over.
        if cued.value || pause.kind.waitsForNetwork { schedule.reset() }
      }
    }
    .cancellable(id: CancelID.events, cancelInFlight: true)
  }

  /// How long a connection keeps up before its overflow restarts the
  /// overflow backoff from its first, shortest wait.
  nonisolated static let overflowQuietStretch: Duration = .seconds(30)

  nonisolated private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
    let origin = clock.now
    return { origin.duration(to: clock.now) }
  }

  /// Ends last-known running state at its deadline.
  func lastKnownActivityExpiry(_ state: State) -> Effect<Action> {
    guard let deadline = state.lastKnownActivityDeadline else { return .cancel(id: CancelID.lastKnownActivity) }
    let remaining = deadline.timeIntervalSince(snapshotDate.now)
    return .run { send in
      if remaining > 0 { try await clock.sleep(for: .milliseconds(Int(remaining * 1_000))) }
      await send(.lastKnownActivityExpired)
    }
    .cancellable(id: CancelID.lastKnownActivity, cancelInFlight: true)
  }

}

// Keep Home's public actions stable for AppFeature, views, and existing tests.
extension HomeFeature.Action.AllCasePaths {
  var connection: AnyCasePath<HomeFeature.Action, HomeConnectionFeature.Action> {
    AnyCasePath(
      embed: { action in
        switch action {
        case .task: .task
        case .sceneEnteredBackground: .sceneEnteredBackground
        case .sceneBecameActive: .sceneBecameActive
        case let .serverConnected(value): .serverConnected(value)
        case let .eventStreamFailed(value): .eventStreamFailed(value)
        case .connectionLost: .connectionLost
        case .snapshotFailed: .snapshotFailed
        case .snapshotRetryRequested: .snapshotRetryRequested
        case .lastKnownActivityExpired: .lastKnownActivityExpired
        case .networkRerouted: .networkRerouted
        case .retryConnectionTapped: .retryConnectionTapped
        case .reconnectingGraceElapsed: .reconnectingGraceElapsed
        case let .offlineGraceElapsed(value): .offlineGraceElapsed(pathDown: value)
        case let .serverEvent(value): .serverEvent(value)
        }
      },
      extract: { action in
        switch action {
        case .task: .task
        case .sceneEnteredBackground: .sceneEnteredBackground
        case .sceneBecameActive: .sceneBecameActive
        case let .serverConnected(value): .serverConnected(value)
        case let .eventStreamFailed(value): .eventStreamFailed(value)
        case .connectionLost: .connectionLost
        case .snapshotFailed: .snapshotFailed
        case .snapshotRetryRequested: .snapshotRetryRequested
        case .lastKnownActivityExpired: .lastKnownActivityExpired
        case .networkRerouted: .networkRerouted
        case .retryConnectionTapped: .retryConnectionTapped
        case .reconnectingGraceElapsed: .reconnectingGraceElapsed
        case let .offlineGraceElapsed(value): .offlineGraceElapsed(pathDown: value)
        case let .serverEvent(value): .serverEvent(value)
        default: nil
        }
      }
    )
  }
}
