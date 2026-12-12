import Dependencies
import Foundation
import Network
import Synchronization

// The phone's network path, hearing from a server again, and the app's
// phases: the signals retry loops wait on. Rationale: docs/network-resilience.md.

/// Hearing from a server again: any successful answer to a request, or its
/// event stream connecting, proves the route is back. Retries waiting out a
/// connection failure's backoff then try again at once instead of finishing
/// the wait, so a screen that failed during a drop fills as soon as the link
/// returns. Keyed by `OpenCodeServer.persistenceID`.
nonisolated final class ServerContact: Sendable {
  static let shared = ServerContact()

  private let observers = Mutex<[String: [UUID: AsyncStream<Void>.Continuation]]>([:])
  private let answeredHTTPOrigins = Mutex<Set<String>>([])

  /// Scheme, host and port only. An alternate address, HTTPS, or another port
  /// must not lend its successful ATS decision to the request that failed.
  static func httpOrigin(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased() else { return nil }
    return "http://\(host):\(url.port ?? 80)"
  }

  func hasAnsweredHTTPOrigin(_ url: URL) -> Bool {
    guard let origin = Self.httpOrigin(url) else { return false }
    return answeredHTTPOrigins.withLock { $0.contains(origin) }
  }

  /// Each answer from `server` from now on.
  func answers(from server: String) -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    observers.withLock { $0[server, default: [:]][id] = continuation }
    continuation.onTermination = { [weak self] _ in
      self?.observers.withLock { observers in
        observers[server]?[id] = nil
        if observers[server]?.isEmpty == true { observers[server] = nil }
      }
    }
    return stream
  }

  /// Returns at the next answer from `server`, or when cancelled.
  func next(from server: String) async {
    for await _ in answers(from: server) { return }
  }

  func heard(from server: String, at url: URL? = nil) {
    if let url, let origin = Self.httpOrigin(url) {
      answeredHTTPOrigins.withLock { _ = $0.insert(origin) }
    }
    let waiting = observers.withLock { Array(($0[server] ?? [:]).values) }
    for continuation in waiting { continuation.yield() }
  }
}

/// The phone's network path, from one shared `NWPathMonitor`.
nonisolated final class NetworkPathMonitor: Sendable {
  struct Snapshot: Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
      case satisfied
      /// No link yet, but sending would bring one up (VPN On Demand, a
      /// dormant cellular radio). Worth trying: traffic is what wakes it.
      case requiresConnection
      case unsatisfied
    }

    /// One interface the path can use: its kind ("wifi", "cellular",
    /// "wiredEthernet", "other" for a tunnel) and system name ("en0", "utun4").
    struct Interface: Equatable, Sendable {
      var type: String
      var name: String
    }

    var status: Status
    /// Every interface the path can use, in the system's order of preference.
    /// The first carries traffic by default; a VPN that tunnels only some
    /// addresses (a split tunnel) adds an `other` interface beside it.
    var interfaces: [Interface]
    /// Cellular or Personal Hotspot (`NWPath.isExpensive`).
    var isExpensive = false
    /// Low Data Mode enabled for the active network (`NWPath.isConstrained`).
    var isConstrained = false

    init(status: Status, interfaces: [Interface], isExpensive: Bool = false, isConstrained: Bool = false) {
      self.status = status
      self.interfaces = interfaces
      self.isExpensive = isExpensive
      self.isConstrained = isConstrained
    }

    /// `primaryInterface` reads like "wifi en0".
    init(isSatisfied: Bool, primaryInterface: String?, isExpensive: Bool = false, isConstrained: Bool = false) {
      let parts = primaryInterface?.split(separator: " ", maxSplits: 1).map(String.init) ?? []
      self.init(
        status: isSatisfied ? .satisfied : .unsatisfied,
        interfaces: parts.count == 2 ? [Interface(type: parts[0], name: parts[1])] : [],
        isExpensive: isExpensive,
        isConstrained: isConstrained
      )
    }

    init(_ path: NWPath) {
      status = switch path.status {
      case .satisfied: .satisfied
      case .requiresConnection: .requiresConnection
      default: .unsatisfied
      }
      interfaces = status == .unsatisfied ? [] : path.availableInterfaces.map { Interface(type: "\($0.type)", name: $0.name) }
      isExpensive = path.isExpensive
      isConstrained = path.isConstrained
    }

    var isSatisfied: Bool { status == .satisfied }
    /// Only a path with nowhere to send is offline; `.requiresConnection` is tried.
    var isOffline: Bool { status == .unsatisfied }

    /// The interface traffic would leave on ("wifi en0", "cellular pdp_ip0").
    var primaryInterface: String? { interfaces.first.map { "\($0.type) \($0.name)" } }

    /// What decides where a connection goes: the interface traffic leaves on
    /// by default, and every tunnel (`other`) interface, which carries the
    /// addresses it routes even while Wi-Fi or cellular stays first. A
    /// tunnel coming up, going down or restarting on a new interface
    /// strands connections made through the old one; a second physical
    /// interface waiting in reserve (cellular beside Wi-Fi) doesn't.
    var routeSignature: [Interface] {
      guard let first = interfaces.first else { return [] }
      return [first] + interfaces.dropFirst().filter { $0.type == "other" }.sorted { $0.name < $1.name }
    }

    /// A change worth reconnecting for: the path came back, or traffic can
    /// now leave another way (Wi-Fi and cellular, a tunnel up, down or moved).
    func isReroute(from previous: Self?) -> Bool {
      guard let previous, !isOffline else { return false }
      if previous.isOffline { return true }
      if status == .satisfied, previous.status != .satisfied { return true }
      return previous.routeSignature != routeSignature
    }

    /// For the log and diagnostics: kinds only, never names or addresses.
    var logSummary: String {
      let kinds = routeSignature.map(\.type)
      return "status=\(status.rawValue) interfaces=\(kinds.isEmpty ? "none" : kinds.joined(separator: ",")) tunnels=\(routeSignature.dropFirst().count) expensive=\(isExpensive) constrained=\(isConstrained)"
    }
  }

  /// A burst of path callbacks (Wi-Fi, then a tunnel, then DNS settling) is
  /// one reroute: it fires this long after the last of them.
  static let rerouteDebounce: Duration = .milliseconds(250)

  static let shared = NetworkPathMonitor()

  private struct State {
    var current: Snapshot?
    var observers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]
  }

  private let monitor = NWPathMonitor()
  private let state = Mutex(State())

  private init() {
    monitor.pathUpdateHandler = { [weak self] path in self?.receive(Snapshot(path)) }
    monitor.start(queue: DispatchQueue(label: "ai.opencode.network-path"))
  }

  /// Nil until the monitor reports its first path.
  var current: Snapshot? { state.withLock { $0.current } }

  /// True when Low Data Mode (`NWPath.isConstrained`) is active on the current path.
  var isConstrained: Bool { current?.isConstrained == true }

  /// True when the current path is cellular or Personal Hotspot (`NWPath.isExpensive`).
  var isExpensive: Bool { current?.isExpensive == true }

  /// Non-essential large prefetches (such as multi-megabyte image previews or
  /// preview poster artwork) defer when Low Data Mode (`isConstrained`) is on,
  /// or when Low Power Mode is active on an expensive cellular/hotspot link.
  var shouldDeferLargePrefetch: Bool {
    guard let snapshot = current else { return false }
    return Self.shouldDeferLargePrefetch(
      snapshot: snapshot,
      isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
    )
  }

  static func shouldDeferLargePrefetch(snapshot: Snapshot?, isLowPowerModeEnabled: Bool = false) -> Bool {
    guard let snapshot else { return false }
    if snapshot.isConstrained { return true }
    if snapshot.isExpensive && isLowPowerModeEnabled { return true }
    return false
  }

  /// Every path from now on, starting with the current one when known.
  func updates() -> AsyncStream<Snapshot> {
    let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(4))
    let id = UUID()
    let current = state.withLock { state in
      state.observers[id] = continuation
      return state.current
    }
    if let current { continuation.yield(current) }
    continuation.onTermination = { [weak self] _ in
      _ = self?.state.withLock { $0.observers.removeValue(forKey: id) }
    }
    return stream
  }

  /// Returns once sending could work: a satisfied path, or one that a
  /// connection attempt would bring up.
  func waitUntilUsable() async {
    for await snapshot in updates() where !snapshot.isOffline { return }
  }

  /// One reroute per settled change in `updates`: each reroute restarts the
  /// `debounce` wait, and a path that drops meanwhile cancels it.
  static func reroutes(
    from updates: AsyncStream<Snapshot>,
    debounce: Duration = rerouteDebounce,
    clock: any Clock<Duration> = ContinuousClock()
  ) -> AsyncStream<Void> {
    AsyncStream { continuation in
      let task = Task {
        let pending = Mutex<Task<Void, Never>?>(nil)
        var previous: Snapshot?
        for await snapshot in updates {
          if snapshot.isReroute(from: previous) {
            let timer = Task {
              do { try await clock.sleep(for: debounce) } catch { return }
              continuation.yield()
            }
            pending.withLock { $0?.cancel(); $0 = timer }
          } else if snapshot.isOffline {
            pending.withLock { $0?.cancel(); $0 = nil }
          }
          previous = snapshot
        }
        pending.withLock { $0?.cancel() }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func receive(_ snapshot: Snapshot) {
    let (observers, previous) = state.withLock { state in
      defer { state.current = snapshot }
      return (Array(state.observers.values), state.current)
    }
    if previous?.logSummary != snapshot.logSummary {
      AppLog.network.info("Path \(snapshot.logSummary)")
      DiagnosticsRecorder.shared.recordLink("path_change", detail: snapshot.logSummary)
    }
    for observer in observers { observer.yield(snapshot) }
  }
}

/// The network path for reducers: when to reconnect, and whether to wait.
nonisolated struct NetworkPathClient: Sendable {
  /// Yields each time the path comes back or moves to another interface
  /// (Wi-Fi and cellular, a VPN re-pathing): a connection opened before
  /// may be stranded on the old route.
  var reroutes: @Sendable () -> AsyncStream<Void>
  var isOffline: @Sendable () -> Bool
  /// Returns once a network path is available (or at once if one is).
  var available: @Sendable () async -> Void
  /// Returns the next time the server with this `persistenceID` answers a
  /// request (`ServerContact`), or when cancelled.
  var serverAnswered: @Sendable (_ server: String) async -> Void
  /// Yields each time the app enters the background or becomes active
  /// again. Time spent in the background (or suspended) shouldn't use up a
  /// send's retry window, and coming back is a good moment to try again.
  var appPhases: @Sendable () -> AsyncStream<AppPhase> = { AsyncStream { $0.finish() } }

  /// A retry environment over this path, with live jitter.
  var retryEnvironment: RetryEnvironment {
    RetryEnvironment(random: { Double.random(in: 0..<1) }, isOffline: isOffline, networkAvailable: available)
  }

  /// Returns at the next reroute, or once a request reaches the server
  /// (`persistenceID`) again, whichever comes first: whatever kept a
  /// connection away may be gone, so a loop waiting out a backoff tries now.
  func nextReconnectCue(server: String) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await nextReroute() }
      group.addTask { await serverAnswered(server) }
      await group.next()
      group.cancelAll()
    }
  }

  /// Returns at the next reroute; never, if the path reports none.
  private func nextReroute() async {
    for await _ in reroutes() { return }
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
  }
}

nonisolated extension NetworkPathClient: DependencyKey {
  static let liveValue = Self(
    reroutes: { NetworkPathMonitor.reroutes(from: NetworkPathMonitor.shared.updates()) },
    isOffline: { NetworkPathMonitor.shared.current?.isOffline == true },
    available: { await NetworkPathMonitor.shared.waitUntilUsable() },
    serverAnswered: { await ServerContact.shared.next(from: $0) },
    appPhases: {
      AsyncStream { continuation in
        let tasks = [
          ("UIApplicationDidBecomeActiveNotification", AppPhase.active),
          ("UIApplicationDidEnterBackgroundNotification", AppPhase.background),
        ].map { name, phase in
          Task {
            for await _ in NotificationCenter.default.notifications(named: .init(name)) { continuation.yield(phase) }
          }
        }
        continuation.onTermination = { _ in tasks.forEach { $0.cancel() } }
      }
    }
  )

  /// Always online; never reroutes, and never hears from a server.
  static let testValue = Self(
    reroutes: { AsyncStream { $0.finish() } },
    isOffline: { false },
    available: {},
    serverAnswered: { _ in
      while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }
  )
}

nonisolated extension DependencyValues {
  var networkPath: NetworkPathClient {
    get { self[NetworkPathClient.self] }
    set { self[NetworkPathClient.self] = newValue }
  }
}

nonisolated enum AppPhase: Sendable {
  case active, background
}

/// What a long-lived retry loop (a send) watches while it lives, counted so
/// a signal that comes while an attempt is out isn't missed: the server
/// answering or the route changing (a reconnect), and the app moving
/// between the background and the foreground.
nonisolated final class RetrySignals: Sendable {
  struct Counts: Equatable, Sendable {
    /// The server answered, or the network path came back or moved.
    var reconnects = 0
    var activations = 0
    var backgrounds = 0
  }

  private struct State {
    var counts = Counts()
    var waiters: [UUID: (onReconnect: Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
    var tasks: [Task<Void, Never>] = []
    var isCancelled = false
  }

  private let state = Mutex(State())

  /// Starts watching `server` and the app; `cancel()` stops it.
  init(networkPath: NetworkPathClient, server: String) {
    // Subscribed now, so nothing between here and the first wait is missed.
    let reroutes = networkPath.reroutes()
    let phases = networkPath.appPhases()
    let tasks = [
      Task { [weak self] in
        while !Task.isCancelled {
          await networkPath.serverAnswered(server)
          guard !Task.isCancelled, let self else { return }
          signal { $0.reconnects += 1 }
          // A burst of answers is one reconnect, and a source that returns
          // without waiting can't spin.
          try? await Task.sleep(for: .milliseconds(50))
        }
      },
      Task { [weak self] in
        for await _ in reroutes { self?.signal { $0.reconnects += 1 } }
      },
      Task { [weak self] in
        for await phase in phases {
          switch phase {
          case .active: self?.signal { $0.activations += 1 }
          case .background: self?.signal(wakes: false) { $0.backgrounds += 1 }
          }
        }
      },
    ]
    let cancelled = state.withLock { state in
      state.tasks = tasks
      return state.isCancelled
    }
    if cancelled { tasks.forEach { $0.cancel() } }
  }

  deinit { cancel() }

  var counts: Counts { state.withLock { $0.counts } }

  func cancel() {
    let (tasks, waiters) = state.withLock { state in
      state.isCancelled = true
      defer { state.tasks = []; state.waiters = [:] }
      return (state.tasks, Array(state.waiters.values))
    }
    tasks.forEach { $0.cancel() }
    waiters.forEach { $0.continuation.resume() }
  }

  /// Returns at the next activation, or (with `onReconnect`) reconnect,
  /// counting from `since`, so one that came on the way here isn't missed;
  /// or when cancelled.
  func next(onReconnect: Bool, since: Counts) async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let now = state.withLock { state -> Bool in
          if Task.isCancelled || state.isCancelled { return true }
          if state.counts.activations != since.activations { return true }
          if onReconnect, state.counts.reconnects != since.reconnects { return true }
          state.waiters[id] = (onReconnect, continuation)
          return false
        }
        if now { continuation.resume() }
      }
    } onCancel: {
      state.withLock { $0.waiters.removeValue(forKey: id) }?.continuation.resume()
    }
  }

  private func signal(wakes: Bool = true, _ change: (inout Counts) -> Void) {
    let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      let before = state.counts
      change(&state.counts)
      guard wakes else { return [] }
      let reconnect = state.counts.reconnects != before.reconnects
      let woken = state.waiters.filter { !reconnect || $0.value.onReconnect }
      for id in woken.keys { state.waiters[id] = nil }
      return woken.values.map(\.continuation)
    }
    ready.forEach { $0.resume() }
  }
}
