import ComposableArchitecture
import Foundation

/// Multiple Windows on iPad (OC-512): every window runs its own Home,
/// and each Home subscribes to `/api/event`. One upstream stream per server
/// address is shared by all of them, so a second window adds no connection,
/// no second `EventBatcher`, and no second `AgentActivityLedger` record of
/// each event.
///
/// A window that joins a live stream hears `.connected` at once (it missed
/// the original), so its Home reads a fresh snapshot as after a reconnect.
/// When the upstream ends every subscriber ends with the same error and
/// reconnects through its own loop; the first back opens the next upstream.
nonisolated final class SharedEventStreams: @unchecked Sendable {
  typealias Stream = AsyncThrowingStream<OpenCodeServerEvent, any Error>

  private nonisolated final class Channel: @unchecked Sendable {
    let server: OpenCodeServer
    var subscribers: [UUID: Stream.Continuation] = [:]
    var upstream: Task<Void, Never>?
    var isConnected = false
    init(server: OpenCodeServer) { self.server = server }
  }

  private let lock = NSLock()
  private var channels: [Channel] = []
  private let source: @Sendable (OpenCodeServer) -> Stream

  init(source: @escaping @Sendable (OpenCodeServer) -> Stream) {
    self.source = source
  }

  /// Open upstream streams, for tests and diagnostics.
  var upstreamCount: Int { lock.withLock { channels.count(where: { $0.upstream != nil }) } }

  func subscribe(_ server: OpenCodeServer) -> Stream {
    Stream(bufferingPolicy: .bufferingNewest(EventBatcher.bufferCapacity)) { continuation in
      let id = UUID()
      lock.withLock {
        let channel: Channel
        if let existing = channels.first(where: { $0.server == server }) {
          channel = existing
        } else {
          channel = Channel(server: server)
          channels.append(channel)
        }
        channel.subscribers[id] = continuation
        if channel.isConnected { continuation.yieldRecoverably(.connected) }
        if channel.upstream == nil {
          // Inherits the first subscriber's task locals (dependencies and
          // `NetworkRetry.streamOperationID`), as a direct stream would.
          channel.upstream = Task { [weak self, source] in
            await self?.pump(channel, source(server))
          }
        }
      }
      continuation.onTermination = { [weak self] _ in self?.leave(server, id) }
    }
  }

  private func pump(_ channel: Channel, _ upstream: Stream) async {
    var failure: (any Error)?
    do {
      for try await event in upstream {
        let subscribers = lock.withLock {
          if event == .connected { channel.isConnected = true }
          return Array(channel.subscribers.values)
        }
        // Finish outside the lock: onTermination removes only this subscriber
        // and cancels upstream only if the last window left.
        for subscriber in subscribers { subscriber.yieldRecoverably(event) }
      }
    } catch {
      failure = error
    }
    let subscribers = lock.withLock {
      channels.removeAll { $0 === channel }
      let ended = Array(channel.subscribers.values)
      channel.subscribers.removeAll()
      return ended
    }
    let error = failure ?? OpenCodeClientError(message: "The event stream ended.")
    for subscriber in subscribers { subscriber.finish(throwing: error) }
  }

  private func leave(_ server: OpenCodeServer, _ id: UUID) {
    let cancelled: Task<Void, Never>? = lock.withLock {
      guard let channel = channels.first(where: { $0.server == server }),
            channel.subscribers.removeValue(forKey: id) != nil,
            channel.subscribers.isEmpty
      else { return nil }
      channels.removeAll { $0 === channel }
      return channel.upstream
    }
    cancelled?.cancel()
  }
}

/// Multiple Windows: every window's Home refreshes its session list and
/// attention after the same event, ~250 ms later (both debounce the shared
/// stream). A read that asks for what another window asked for moments ago
/// joins that request instead of sending its own, so the list is read once
/// however many windows are open.
///
/// Only a request started within `joinWindow` is joined: an older one may
/// predate the change the caller is reading for, so it starts afresh, as
/// Home's cancel-in-flight refresh expects.
nonisolated final class SharedReads<Value: Sendable>: @unchecked Sendable {
  typealias Read = @Sendable () async throws(OpenCodeClientError) -> Value
  private typealias Flight = (started: ContinuousClock.Instant, task: Task<Result<Value, OpenCodeClientError>, Never>)

  private let lock = NSLock()
  private var flights: [String: Flight] = [:]
  private let joinWindow: Duration

  init(joinWindow: Duration = .milliseconds(150)) {
    self.joinWindow = joinWindow
  }

  private var requests = 0
  /// Requests sent, for tests and diagnostics.
  var sent: Int { lock.withLock { requests } }

  func run(_ key: String, _ read: @escaping Read) async throws(OpenCodeClientError) -> Value {
    let now = ContinuousClock.now
    let task = lock.withLock {
      if let flight = flights[key], now - flight.started < joinWindow { return flight.task }
      // Inherits the first caller's task locals (dependencies, retry policy),
      // as its own request would.
      let task = Task { () -> Result<Value, OpenCodeClientError> in
        do throws(OpenCodeClientError) { return .success(try await read()) } catch { return .failure(error) }
      }
      flights[key] = (now, task)
      requests += 1
      return task
    }
    let result = await task.value
    lock.withLock {
      if let flight = flights[key], flight.task == task { flights[key] = nil }
    }
    return try result.get()
  }
}

nonisolated extension OpenCodeClient {
  private static let sharedEventStreams = SharedEventStreams(source: subscribeEvents)
  private static let homeSnapshotReads = SharedReads<OpenCodeHomeSnapshot>()
  private static let homeAttentionReads = SharedReads<Set<String>>()

  private static var sharesWindows: Bool { MultipleWindows.isSupported }

  /// On iPad, windows share one stream per address; on iPhone each
  /// subscription is its own stream, exactly as before.
  static func subscribeEventsSharingWindows(_ server: OpenCodeServer) -> AsyncThrowingStream<OpenCodeServerEvent, any Error> {
    guard sharesWindows else { return subscribeEvents(server) }
    return sharedEventStreams.subscribe(server)
  }

  @concurrent
  static func requestHomeSnapshotSharingWindows(_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot {
    guard sharesWindows else { return try await requestHomeSnapshot(server) }
    return try await homeSnapshotReads.run(server.persistenceID) { () throws(OpenCodeClientError) in
      try await requestHomeSnapshot(server)
    }
  }

  @concurrent
  static func requestHomeAttentionSharingWindows(
    _ server: OpenCodeServer,
    roots: [OpenCodeSession],
    directories: [String]
  ) async throws(OpenCodeClientError) -> Set<String> {
    guard sharesWindows else { return try await requestHomeAttention(server, roots: roots, directories: directories) }
    var hasher = Hasher()
    hasher.combine(roots.map(\.id))
    let key = "\(server.persistenceID)|\(directories.joined(separator: "\n"))|\(hasher.finalize())"
    return try await homeAttentionReads.run(key) { () throws(OpenCodeClientError) in
      try await requestHomeAttention(server, roots: roots, directories: directories)
    }
  }
}
