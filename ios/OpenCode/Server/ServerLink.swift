import Dependencies
import Foundation
import Synchronization

// Which of a server's addresses to use right now. A saved server keeps the
// address order pairing or the person gave it; the address that answered
// last lives here, in memory, so a LAN address that worked at home never
// becomes the one tried first everywhere else. Docs: docs/network-resilience.md.

/// The outcome of one address race, for the log and diagnostics: kinds,
/// counts and timings only, never an address.
nonisolated struct ServerLinkRace: Equatable, Sendable {
  /// The winner's route ("Tailscale", "Local Network"), nil when none answered.
  var route: String?
  var milliseconds: Int
  var candidates: Int

  var logSummary: String {
    guard let route else { return "no address answered (\(candidates) tried) after \(milliseconds) ms" }
    return "\(route) answered first in \(milliseconds) ms (\(candidates) tried)"
  }
}

/// Why the app starts its connections over.
nonisolated enum ServerLinkReset: String, Sendable {
  /// The network path changed (`NetworkPathClient.reroutes`).
  case reroute
  /// Back from the background; acted on only after `ServerLinkStore.longBackground`.
  case foreground
  /// The person tapped Try Again.
  case retry
  /// Requests timed out twice in a row on a network that's up.
  case timeouts
}

/// Counts what strands a request in flight: fresh pools, or a server
/// moving to another address.
nonisolated struct ServerLinkEpoch: Equatable, Sendable {
  /// Bumped by every pool reset.
  var pools = 0
  /// Bumped by every reset and every change of a server's address.
  var changes = 0
}

nonisolated struct ServerLinkClient: Sendable {
  /// `server` at the address that last answered, or as saved if none has.
  var resolve: @Sendable (_ server: OpenCodeServer) -> OpenCodeServer
  /// Where a request goes now: like `resolve`, but first waits for a race
  /// in flight, or runs one when several addresses are saved and none has
  /// answered yet. Falls back to `resolve` when the race fails.
  var route: @Sendable (_ server: OpenCodeServer) async -> OpenCodeServer
  /// Races every address at once; the first to answer as this server wins
  /// and the rest are cancelled. Callers for the same server share a race.
  var probe: @Sendable (_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeServer
  /// `server.url` answered (its event stream connected): use it from now on.
  var adopt: @Sendable (_ server: OpenCodeServer) -> Void
  /// Forgets the address in use for `server`, so the next request races
  /// again: always when `failingURL` is nil (the route changed, the person
  /// asked), else only when that address is the one in use and failed.
  var invalidate: @Sendable (_ server: OpenCodeServer, _ failingURL: String?) -> Void = { _, _ in }
  /// A request sent at `sentAt` reached `failingURL` (it wasn't `.notSent`)
  /// but got no answer: forgets the address like `invalidate`, unless the
  /// event stream on it delivered a line since the request went (the
  /// address is up; that socket wedged), once in a row.
  var requestFailed: @Sendable (_ server: OpenCodeServer, _ failingURL: String, _ sentAt: ContinuousClock.Instant) -> Void = { _, _, _ in }
  /// The event stream to `server.url` delivered a line.
  var noteStreamActivity: @Sendable (_ server: OpenCodeServer) -> Void
  /// The event stream to `server.url` ended.
  var noteStreamEnded: @Sendable (_ server: OpenCodeServer) -> Void = { _ in }
  /// How long since that stream last delivered anything; nil if it never has.
  var streamSilence: @Sendable (_ server: String) -> Duration?
  /// Starts every connection over: fresh pools (`OpenCodeTransport.reset`),
  /// addresses raced again, reads in flight interrupted to retry on them.
  var resetConnections: @Sendable (_ reason: ServerLinkReset) -> Void = { _ in }
  /// A request (not a long poll) timed out on a network that's up.
  var noteTimeout: @Sendable () -> Void = {}
  /// A request was answered; by `server` (its `persistenceID`) unless it was an address probe.
  var noteAnswer: @Sendable (_ server: String?) -> Void = { _ in }
  var epoch: @Sendable () -> ServerLinkEpoch = { ServerLinkEpoch() }
  /// Returns once `epoch().changes` differs from `since`, or when cancelled.
  var changed: @Sendable (_ since: Int) async -> Void = { _ in
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
  }
}

nonisolated extension ServerLinkClient {
  static func live(_ store: ServerLinkStore) -> Self {
    Self(
      resolve: { store.resolve($0) },
      route: { await store.route($0) },
      probe: { server throws(OpenCodeClientError) in try await store.probe(server) },
      adopt: { store.adopt($0) },
      invalidate: { store.invalidate($0, failingURL: $1) },
      requestFailed: { store.requestFailed($0, failingURL: $1, sentAt: $2) },
      noteStreamActivity: { store.noteStreamActivity($0) },
      noteStreamEnded: { store.noteStreamEnded($0) },
      streamSilence: { store.streamSilence($0) },
      resetConnections: { store.reset($0) },
      noteTimeout: { store.noteTimeout() },
      noteAnswer: { store.noteAnswer($0) },
      epoch: { store.epoch },
      changed: { await store.changed(since: $0) }
    )
  }
}

nonisolated extension ServerLinkClient: DependencyKey {
  static let liveValue: Self = {
    let store = ServerLinkStore(
      health: { server throws(OpenCodeClientError) in try await OpenCodeClient.requestHealth(server) },
      resetPools: { OpenCodeTransport.liveValue.reset() }
    )
    store.followAppPhases()
    return .live(store)
  }()

  /// Requests go to the server as given and nothing is remembered; a probe
  /// still races the test's `openCodeClient.health` over every address.
  static var testValue: Self {
    Self(
      resolve: { $0 },
      route: { $0 },
      probe: { server throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        return try await ServerLinkStore.race(server, health: client.health).result.get()
      },
      adopt: { _ in },
      noteStreamActivity: { _ in },
      streamSilence: { _ in nil }
    )
  }
}

nonisolated extension DependencyValues {
  var serverLink: ServerLinkClient {
    get { self[ServerLinkClient.self] }
    set { self[ServerLinkClient.self] = newValue }
  }
}

/// The live memory behind `ServerLinkClient`, keyed by `persistenceID`.
nonisolated final class ServerLinkStore: Sendable {
  typealias Health = @Sendable (OpenCodeServer) async throws(OpenCodeClientError) -> Void
  typealias Outcome = Result<OpenCodeServer, OpenCodeClientError>
  /// A race's result: the winning address, for each caller to apply to its
  /// own copy of the server.
  typealias Winner = Result<String, OpenCodeClientError>

  /// Each address gets this long to answer `/api/info`. A reachable server
  /// answers in well under a second, even through a relay; a blackholed
  /// address shouldn't hold the others up.
  static let probeTimeout: TimeInterval = 3.5

  private struct Race {
    var id: UUID
    /// What the race authenticated with; a caller with other credentials
    /// for the same addresses gets a race of its own.
    var credentials: Credentials
    var task: Task<Winner, Never>
  }

  private struct Credentials: Equatable {
    var password: String
    var headers: [OpenCodeServer.Header]
    init(_ server: OpenCodeServer) {
      password = server.password
      headers = server.headers
    }
  }

  /// A return from the background this long resets the pools: the
  /// system may have torn the sockets down, or left them wedged.
  static let longBackground: Duration = .seconds(20)
  /// Resets closer together than this are one (every window reroutes).
  static let resetSpacing: Duration = .seconds(1)
  /// Failures in a row on an address with a live stream before it's forgotten anyway.
  static let failuresBeforeForgetting = 2

  private struct State {
    var active: [String: String] = [:]
    var races: [String: Race] = [:]
    var activity: [String: ContinuousClock.Instant] = [:]
    /// The address each server's live event stream is on.
    var streams: [String: String] = [:]
    /// Requests failed in a row on an address kept for its live stream.
    var failures: [String: Int] = [:]
    var epoch = ServerLinkEpoch()
    var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var timeouts = 0
    /// A request was answered on the pools in use: a timeout now points at
    /// them, not at a server that's simply away.
    var answeredSinceReset = false
    var lastReset: ContinuousClock.Instant?
    var backgroundedAt: ContinuousClock.Instant?
    var lastBackground: Duration?
  }

  private let state = Mutex(State())
  private let health: Health
  private let resetPools: @Sendable () -> Void
  private let now: @Sendable () -> ContinuousClock.Instant

  init(
    health: @escaping Health,
    resetPools: @escaping @Sendable () -> Void = {},
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) {
    self.health = health
    self.resetPools = resetPools
    self.now = now
  }

  /// Times the app's trips to the background, for `.foreground` resets.
  /// Observed synchronously, where they're posted: Home acts on the scene
  /// becoming active, and an asynchronous relay could land after it asks.
  /// The observers hold the store weakly and live as long as the center.
  func followAppPhases(_ center: NotificationCenter = .default) {
    for (name, phase) in [
      ("UIApplicationDidEnterBackgroundNotification", AppPhase.background),
      ("UIApplicationDidBecomeActiveNotification", AppPhase.active),
    ] {
      _ = center.addObserver(forName: .init(name), object: nil, queue: nil) { [weak self] _ in self?.note(phase) }
    }
  }

  func note(_ phase: AppPhase) {
    let now = now()
    state.withLock { state in
      switch phase {
      case .background:
        state.backgroundedAt = now
      case .active:
        state.lastBackground = state.backgroundedAt.map { now - $0 }
        state.backgroundedAt = nil
      }
    }
  }

  var epoch: ServerLinkEpoch { state.withLock { $0.epoch } }

  func changed(since: Int) async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let ready = state.withLock { state -> Bool in
          if Task.isCancelled || state.epoch.changes != since { return true }
          state.waiters[id] = continuation
          return false
        }
        if ready { continuation.resume() }
      }
    } onCancel: {
      state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
    }
  }

  func reset(_ reason: ServerLinkReset) {
    let now = now()
    let (resets, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
      if reason == .foreground {
        // Still marked away when the scene beats the app's own activation.
        let away = state.backgroundedAt.map { now - $0 } ?? state.lastBackground
        state.backgroundedAt = nil
        state.lastBackground = nil
        guard let away, away >= Self.longBackground else { return (false, []) }
      }
      if let last = state.lastReset, now - last < Self.resetSpacing { return (false, []) }
      state.lastReset = now
      state.timeouts = 0
      state.answeredSinceReset = false
      // Whichever address answered before may be on the network just left.
      state.active = [:]
      state.failures = [:]
      state.epoch.pools += 1
      state.epoch.changes += 1
      defer { state.waiters = [:] }
      return (true, Array(state.waiters.values))
    }
    guard resets else { return }
    resetPools()
    waiters.forEach { $0.resume() }
    AppLog.network.info("Connections reset: \(reason.rawValue)")
    DiagnosticsRecorder.shared.recordLink("pool_reset", detail: reason.rawValue)
  }

  /// Two timeouts in a row reset the pools, but only once these pools have
  /// answered something: timeouts from a host that's simply away would
  /// otherwise throw fresh pools away every two requests.
  func noteTimeout() {
    let resets = state.withLock { state -> Bool in
      state.timeouts += 1
      return state.timeouts >= 2 && state.answeredSinceReset
    }
    if resets { reset(.timeouts) }
  }

  func noteAnswer(_ server: String? = nil) {
    state.withLock { state in
      if state.timeouts != 0 { state.timeouts = 0 }
      if !state.answeredSinceReset { state.answeredSinceReset = true }
      if let server, state.failures[server] != nil { state.failures[server] = nil }
    }
  }

  /// A server's address changed: reads waiting on the old one go again.
  private func moved(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
    state.epoch.changes += 1
    defer { state.waiters = [:] }
    return Array(state.waiters.values)
  }

  func resolve(_ server: OpenCodeServer) -> OpenCodeServer {
    let active = state.withLock { $0.active[server.persistenceID] }
    guard let active, active != server.url, server.candidateURLs.contains(active) else { return server }
    return server.at(url: active)
  }

  func route(_ server: OpenCodeServer) async -> OpenCodeServer {
    guard server.candidateURLs.count > 1 else { return server }
    let (known, racing) = state.withLock { ($0.active[server.persistenceID] != nil, $0.races[server.persistenceID] != nil) }
    guard racing || !known else { return resolve(server) }
    return (try? await probe(server)) ?? resolve(server)
  }

  func probe(_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeServer {
    let key = server.persistenceID
    let credentials = Credentials(server)
    let health = health
    let task = state.withLock { state -> Task<Winner, Never> in
      if let running = state.races[key], running.credentials == credentials { return running.task }
      let id = UUID()
      let task = Task { [weak self] () -> Winner in
        let (result, _) = await Self.race(server, health: health)
        let winner = result.map(\.url)
        self?.settle(key, id: id, result: winner)
        return winner
      }
      state.races[key] = Race(id: id, credentials: credentials, task: task)
      return task
    }
    return server.at(url: try await task.value.get())
  }

  func adopt(_ server: OpenCodeServer) {
    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      let previous = state.active[server.persistenceID]
      state.active[server.persistenceID] = server.url
      state.failures[server.persistenceID] = nil
      return previous != nil && previous != server.url ? moved(&state) : []
    }
    waiters.forEach { $0.resume() }
  }

  func invalidate(_ server: OpenCodeServer, failingURL: String?) {
    state.withLock { state in
      let key = server.persistenceID
      guard let active = state.active[key], failingURL == nil || failingURL == active else { return }
      state.failures[key] = nil
      state.active[key] = nil
    }
  }

  func requestFailed(_ server: OpenCodeServer, failingURL: String, sentAt: ContinuousClock.Instant) {
    let kept = state.withLock { state -> Bool in
      let key = server.persistenceID
      // The stream on this address heard from it after this request went:
      // the next attempt goes straight back rather than racing first.
      // Twice in a row, or with no line since, it's forgotten as usual.
      guard state.active[key] == failingURL, state.streams[key] == failingURL,
            let heard = state.activity[key], heard > sentAt else { return false }
      let failures = state.failures[key, default: 0] + 1
      guard failures < Self.failuresBeforeForgetting else { return false }
      state.failures[key] = failures
      return true
    }
    if !kept { invalidate(server, failingURL: failingURL) }
  }

  /// Runs for every line a stream delivers: the key is built once, outside the lock.
  func noteStreamActivity(_ server: OpenCodeServer) {
    let now = now()
    let key = server.persistenceID
    state.withLock { state in
      state.activity[key] = now
      if state.streams[key] != server.url { state.streams[key] = server.url }
    }
  }

  func noteStreamEnded(_ server: OpenCodeServer) {
    let key = server.persistenceID
    state.withLock { state in
      guard state.streams[key] == server.url else { return }
      state.streams[key] = nil
      state.failures[key] = nil
    }
  }

  func streamSilence(_ server: String) -> Duration? {
    let now = now()
    return state.withLock { $0.activity[server] }.map { now - $0 }
  }

  private func settle(_ key: String, id: UUID, result: Winner) {
    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      // A race superseded by one with other credentials says nothing now.
      guard state.races[key]?.id == id else { return [] }
      state.races[key] = nil
      let previous = state.active[key]
      state.failures[key] = nil
      switch result {
      case let .success(url): state.active[key] = url
      // Nothing answered: the address that did before is no better than
      // the others, so the next request races again instead of using it.
      case .failure: state.active[key] = nil
      }
      return previous != state.active[key] ? moved(&state) : []
    }
    waiters.forEach { $0.resume() }
  }

  /// Every address at once; the first that answers as this server wins and
  /// the rest are cancelled, so no slower attempt keeps a socket open. Saved
  /// order doesn't matter: a LAN address saved first can't hold up a tunnel
  /// address that answers sooner. With no winner, a refused sign-in (401)
  /// beats an unreachable address, since retrying can't fix it.
  static func race(_ server: OpenCodeServer, health: @escaping Health) async -> (result: Outcome, summary: ServerLinkRace) {
    let candidates = server.candidateURLs
    let started = ContinuousClock.now
    let result = await withTaskGroup(of: Outcome.self, returning: Outcome.self) { group in
      for url in candidates {
        let candidate = server.at(url: url)
        group.addTask {
          await NetworkRetry.$policy.withValue(.once) {
            do throws(OpenCodeClientError) {
              try await health(candidate)
              return .success(candidate)
            } catch {
              return .failure(error)
            }
          }
        }
      }
      var failures: [OpenCodeClientError] = []
      while let outcome = await group.next() {
        switch outcome {
        case .success:
          group.cancelAll()
          return outcome
        case let .failure(error):
          failures.append(error)
        }
      }
      let details = failures.flatMap(\.connectionFailures)
      var failure = failures.first(where: { $0.statusCode == 401 }) ?? failures.last
        ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
      failure.connectionFailures = details
      return .failure(failure)
    }
    let milliseconds = Int(((ContinuousClock.now - started) / .milliseconds(1)).rounded())
    let route: String? = if case let .success(winner) = result {
      ConnectionRoute(url: winner.url).rawValue
    } else { nil }
    let summary = ServerLinkRace(route: route, milliseconds: milliseconds, candidates: candidates.count)
    if !Task.isCancelled {
      AppLog.network.info("Address race: \(summary.logSummary)")
      DiagnosticsRecorder.shared.recordLink("link_race", detail: summary.logSummary)
    }
    return (result, summary)
  }
}
