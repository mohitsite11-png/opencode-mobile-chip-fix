import Dependencies
import Foundation
import Synchronization

/// One open GPT-Live WebSocket (`wss://api.openai.com/v1/live/sessions`).
/// Commands are encoded here; events are decoded here; nothing above this
/// layer sees JSON or base64.
nonisolated struct LiveConnection: Sendable {
  var events: AsyncThrowingStream<LiveServerEvent, any Error>
  var send: @Sendable (LiveCommand) async throws -> Void
  var close: @Sendable () async -> Void
}

nonisolated struct LiveClient: Sendable {
  var connect: @Sendable (_ apiKey: String, _ config: LiveSessionConfig) async throws -> LiveConnection
}

nonisolated extension LiveClient: DependencyKey {
  /// WebRTC first (`LiveRTC`); a WebSocket when WebRTC can't get through.
  static let liveValue = Self(connect: { apiKey, config in
    // Brokered sessions have no key on this iPhone for a WebSocket to fall back on.
    if config.serverVoice != nil {
      do {
        return try await LiveRTC.connect(apiKey: apiKey, config: config)
      } catch let rejected as LiveRTCRejected {
        throw RealtimeClientError.closed(rejected.message)
      }
    }
    @Dependency(\.liveTransportChoice) var transportChoice
    return try await transportChoice.connect(
      webRTC: { try await LiveRTC.connect(apiKey: apiKey, config: config) },
      webSocket: { try await LiveSocket(apiKey: apiKey, config: config).open() }
    )
  })

  static let testValue = Self(connect: { _, _ in
    LiveConnection(events: .finished(), send: { _ in }, close: {})
  })
}

nonisolated extension DependencyValues {
  var live: LiveClient {
    get { self[LiveClient.self] }
    set { self[LiveClient.self] = newValue }
  }
}

private actor LiveSocket {
  private let apiKey: String
  private let config: LiveSessionConfig
  private var task: URLSessionWebSocketTask?
  private var session: URLSession?
  private var closing = false
  private var remoteClosed = false

  init(apiKey: String, config: LiveSessionConfig) {
    self.apiKey = apiKey
    self.config = config
  }

  func open() async throws -> LiveConnection {
    var components = URLComponents(string: "wss://api.openai.com/v1/live/sessions")
#if DEBUG
    if let lab = VoiceLabDemo.liveURL ?? VoiceLabDemo.realtimeURL {
      components = URLComponents(url: lab, resolvingAgainstBaseURL: false)
    }
#endif
    guard let url = components?.url else { throw RealtimeClientError.invalidURL }

    // A socket the session screen opened ahead of time skips the
    // connection setup (~0.23 s, measured); if it died, open a fresh one.
    @Dependency(\.liveSocketWarmer) var warmer
    if let (session, task) = warmer.take(url, apiKey) {
      self.session = session
      self.task = task
      if (try? await start(task: task, session: session)) != nil {
        return connection(task: task)
      }
      guard !Task.isCancelled else { throw CancellationError() }
    }
    let (session, task) = URLSession.openVoiceWebSocket(url: url, apiKey: apiKey)
    self.session = session
    self.task = task
    try await start(task: task, session: session)
    return connection(task: task)
  }

  private func start(task: URLSessionWebSocketTask, session: URLSession) async throws {
    do {
      try await task.sendVoiceHandshake(session: session, named: "live.session_start") {
        try await self.send(.sessionStart(self.config))
      }
    } catch {
      self.task = nil
      self.session = nil
      throw error
    }
  }

  private func markRemoteClosed() {
    remoteClosed = true
  }

  private func connection(task: URLSessionWebSocketTask) -> LiveConnection {
    let events = task.voiceEventStream { data in
      let event = try LiveServerEvent.decode(data)
      if case .sessionClosed = event {
        await self.markRemoteClosed()
      }
      return [event]
    } onError: {
      await self.markRemoteClosed()
    }

    return LiveConnection(
      events: events,
      send: { command in try await self.send(command) },
      close: { await self.close() }
    )
  }

  private func send(_ command: LiveCommand) async throws {
    guard let task, !closing else { throw RealtimeClientError.closed("The voice connection is closed.") }
    if case .appendAudio = command, task.state != .running { return }
    try await task.sendUTF8(try command.encoded())
  }

  private func close() async {
    guard !closing else { return }
    closing = true
    if let task, !remoteClosed, task.state == .running, task.closeCode == .invalid {
      do {
        let payload = try LiveCommand.close().encoded()
        // Bound the graceful close send so a dead connection never stalls teardown.
        let sendTask = Task {
          do {
            try await task.sendUTF8(payload)
          } catch {
            VoiceControlSend.recordFailure("live.close", error: error)
          }
        }
        try? await Task.sleep(for: .milliseconds(50))
        sendTask.cancel()
      } catch {
        VoiceControlSend.recordFailure("live.close_encode", error: error)
      }
    }
    session?.closeVoiceWebSocket(task)
    task = nil
    session = nil
  }
}

/// Which transport GPT-Live calls use. WebRTC, unless it recently failed to
/// connect on this network: then WebSockets for a while, so every reconnect
/// doesn't spend `LiveRTC.connectLimit` finding out again.
nonisolated final class LiveTransportChoice: Sendable {
  static let webSocketFor: TimeInterval = 10 * 60

  private let failedAt = Mutex<Date?>(nil)

  var prefersWebRTC: Bool {
#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_LIVE_TRANSPORT"] == "websocket" { return false }
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_LIVE_TRANSPORT"] == "webrtc" { return true }
#endif
    return failedAt.withLock { failed in
      guard let at = failed else { return true }
      if Date().timeIntervalSince(at) > Self.webSocketFor {
        failed = nil
        return true
      }
      return false
    }
  }

  func webRTCFailed(at date: Date = Date()) { failedAt.withLock { $0 = date } }
  func webRTCConnected() { failedAt.withLock { $0 = nil } }

  func connect<Connection>(
    webRTC: () async throws -> Connection,
    webSocket: () async throws -> Connection
  ) async throws -> Connection {
#if DEBUG
    // The lab's stand-in servers speak the WebSocket protocol only.
    if VoiceLabDemo.liveURL != nil || VoiceLabDemo.realtimeURL != nil {
      return try await webSocket()
    }
#endif
    guard prefersWebRTC else {
      return try await webSocket()
    }
    let rtcError: any Error
    do {
      let connection = try await webRTC()
      webRTCConnected()
      return connection
    } catch let rejected as LiveRTCRejected {
      // The service said no; a WebSocket would hear the same.
      throw RealtimeClientError.closed(rejected.message)
    } catch {
      try Task.checkCancellation()
      if error is CancellationError { throw error }
      rtcError = error
    }
    @Dependency(\.voiceCallLog) var voiceCallLog
    voiceCallLog.noteCurrent(
      .audio, "⚠︎ WebRTC couldn't connect (\(rtcError.localizedDescription)); trying a WebSocket"
    )
    do {
      let connection = try await webSocket()
      // The network lets a WebSocket through but not WebRTC: stay on
      // WebSockets for a while. (If neither got through, the network was
      // down, which says nothing about WebRTC.)
      webRTCFailed()
      voiceCallLog.noteCurrent(.audio, "Connected over a WebSocket instead of WebRTC")
      return connection
    } catch {
      try Task.checkCancellation()
      throw rtcError
    }
  }
}

nonisolated extension LiveTransportChoice: DependencyKey {
  static let liveValue = LiveTransportChoice()
  static var testValue: LiveTransportChoice { LiveTransportChoice() }
}

nonisolated extension DependencyValues {
  var liveTransportChoice: LiveTransportChoice {
    get { self[LiveTransportChoice.self] }
    set { self[LiveTransportChoice.self] = newValue }
  }
}

/// One GPT-Live socket opened before a call, while a session screen is up
/// with GPT-Live voice set up: a call that starts soon after takes it and
/// skips the connection setup. A bare socket (no session.start) costs
/// nothing and was measured alive after 30 s idle; it's replaced well before.
///
/// Warming is bounded (`warmWindow`): for a minute after the screen comes up
/// (or after the proximity sensor is covered, a raise on its way), then
/// nothing, so an idle session lets the radio sleep. A call warms again as
/// it starts, alongside its own setup.
nonisolated final class LiveSocketWarmer: Sendable {
  /// A warm socket older than this is closed rather than used.
  static let maxAge: TimeInterval = 20
  /// How often the connection is re-warmed within a window.
  static var rewarmEvery: Duration { .seconds(maxAge / 2) }
  /// How long the connection is kept warm with nobody heading for a call.
  static let window: Duration = .seconds(60)
  /// A WebRTC warm-up this soon after the last one (another screen, a
  /// nudge, the call itself) is skipped: the connection is still open.
  static let rtcWarmGap: TimeInterval = maxAge / 4

  /// Warms now and every `rewarmEvery` until `window` has passed. Returns
  /// early when cancelled; the caller decides whether to cool.
  static func warmWindow(clock: any Clock<Duration>, warm: @Sendable () -> Void) async {
    let passes = max(1, Int((window / rewarmEvery).rounded(.up)))
    for _ in 0..<passes {
      warm()
      do { try await clock.sleep(for: rewarmEvery) } catch { return }
    }
  }

  private struct Warm {
    var url: URL
    var apiKey: String
    var session: URLSession
    var task: URLSessionWebSocketTask
    var openedAt: Date
  }

  private let warm = Mutex<Warm?>(nil)
  private let rtcWarmedAt = Mutex<(apiKey: String, at: Date)?>(nil)
  private let warmRTC: @Sendable (String) -> Void

  init(warmRTC: (@Sendable (String) -> Void)? = nil) {
    self.warmRTC = warmRTC ?? { LiveRTC.warmConnection(apiKey: $0) }
  }

  static var liveURL: URL { URL(string: "wss://api.openai.com/v1/live/sessions")! }

  /// Opens a socket unless a fresh one is already waiting. On WebRTC there's
  /// no socket to keep; the session is created over HTTPS, so its connection
  /// to the service is kept warm instead.
  func warm(apiKey: String, url: URL = LiveSocketWarmer.liveURL, now: Date = Date()) {
    @Dependency(\.liveTransportChoice) var transportChoice
    guard !transportChoice.prefersWebRTC else {
      let due = rtcWarmedAt.withLock { last in
        if let last, last.apiKey == apiKey, now.timeIntervalSince(last.at) < Self.rtcWarmGap { return false }
        last = (apiKey, now)
        return true
      }
      if due { warmRTC(apiKey) }
      return
    }
    let stale: Warm? = warm.withLock { current in
      if let current, current.url == url, current.apiKey == apiKey,
         now.timeIntervalSince(current.openedAt) < Self.maxAge / 2,
         current.task.state == .running {
        return nil
      }
      let old = current
      let (session, task) = URLSession.openVoiceWebSocket(url: url, apiKey: apiKey)
      current = Warm(url: url, apiKey: apiKey, session: session, task: task, openedAt: now)
      return old
    }
    if let stale { Self.discard(stale) }
  }

  /// The waiting socket, if it's for this address and key and still fresh.
  func take(url: URL, apiKey: String, now: Date = Date()) -> (URLSession, URLSessionWebSocketTask)? {
    let taken: Warm? = warm.withLock { current in
      let taken = current
      current = nil
      return taken
    }
    guard let taken else { return nil }
    guard taken.url == url, taken.apiKey == apiKey,
          now.timeIntervalSince(taken.openedAt) < Self.maxAge,
          taken.task.state == .running
    else {
      Self.discard(taken)
      return nil
    }
    return (taken.session, taken.task)
  }

  /// Closes the waiting socket: the session screen went away.
  func cool() {
    let old: Warm? = warm.withLock { current in
      let old = current
      current = nil
      return old
    }
    if let old { Self.discard(old) }
  }

  private static func discard(_ warm: Warm) {
    warm.session.closeVoiceWebSocket(warm.task)
  }
}

nonisolated struct LiveSocketWarmerClient: Sendable {
  var warm: @Sendable (_ apiKey: String) -> Void
  var take: @Sendable (_ url: URL, _ apiKey: String) -> (URLSession, URLSessionWebSocketTask)? = { _, _ in nil }
  var cool: @Sendable () -> Void
}

nonisolated extension LiveSocketWarmerClient: DependencyKey {
  static let liveValue: Self = {
    let warmer = LiveSocketWarmer()
    return Self(
      warm: { warmer.warm(apiKey: $0) },
      take: { warmer.take(url: $0, apiKey: $1) },
      cool: { warmer.cool() }
    )
  }()
  static let testValue = Self(warm: { _ in }, take: { _, _ in nil }, cool: {})
}

nonisolated extension DependencyValues {
  var liveSocketWarmer: LiveSocketWarmerClient {
    get { self[LiveSocketWarmerClient.self] }
    set { self[LiveSocketWarmerClient.self] = newValue }
  }
}
