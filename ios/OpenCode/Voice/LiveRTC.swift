import AudioToolbox
import Dependencies
import Foundation
import Network
import Synchronization
import WebRTC

/// GPT-Live over WebRTC (`POST /v1/live/sessions` with `transport.type =
/// webrtc`): microphone and speech travel as Opus on RTP, with WebRTC's
/// jitter buffer, loss concealment, and in-band FEC; JSON events travel on a
/// data channel. A WebSocket carries audio over TCP, where one lost packet
/// holds back everything after it: on a weak link the microphone backed up
/// for seconds and replies arrived in bursts (Kit's call, 2026-10-07).
///
/// The app's own audio engine stays in charge of the microphone and speaker
/// (`LiveRTCAudioDevice`), so echo cancellation, levels, earpiece routing and
/// playback tracking are unchanged; the coordinator above sees the same
/// `LiveConnection` as on a WebSocket, with speech arriving as continuous
/// `.outputAudio` chunks pulled from WebRTC's jitter buffer.
nonisolated enum LiveRTC {
  static let sessionsURL = URL(string: "https://api.openai.com/v1/live/sessions")!
  /// The pre-negotiated event channel's id (WARP: no DCEP round trip).
  static let dataChannelID: Int32 = 4
  /// From the answer to an open event channel (ICE, DTLS, SCTP).
  static let connectLimit: Duration = .seconds(8)
  /// A connection that drops this long is gone: the call reconnects with a
  /// new session instead of waiting on a dead path.
  static let disconnectLimit: Duration = .seconds(5)

  /// WARP's transport shortcuts (DTLS 1.3, SNAP, SPED); set once, before the
  /// first factory.
  static let fieldTrials: Void = {
    RTCInitFieldTrialDictionary([
      "WebRTC-ForceDtls13": "Enabled",
      "WebRTC-Sctp-Snap": "Enabled",
      "WebRTC-IceHandshakeDtls": "Enabled",
    ])
  }()

  /// A free request to the service (the key check's) so the HTTPS connection
  /// that creates the session is already open when a call starts: a fresh
  /// TLS connection is most of the ~0.3 s that request takes.
  static func warmConnection(apiKey: String) {
    var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models/\(LiveSessionConfig.defaultModel)")!)
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 10
    URLSession.shared.dataTask(with: request).resume()
  }

  static func connect(apiKey: String, config: LiveSessionConfig) async throws -> LiveConnection {
    let setup = VoiceRTCSetup(
      engine: "GPT-Live",
      request: { sdp in
        var request = URLRequest(url: sessionsURL)
#if DEBUG
        if let lab = VoiceLabDemo.liveRTCURL { request.url = lab }
#endif
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try requestBody(config: config, sdp: sdp)
        return request
      },
      answer: { data in try JSONDecoder().decode(Answer.self, from: data).transport.sdp },
      exchange: VoiceBrokerTransport(config: config).map { broker in
        let fn: @Sendable (String) async throws -> String = { sdp in
          try await broker.exchange(config: config, sdp: sdp)
        }
        return fn
      },
      // A graceful close settles usage.
      closeMessage: try? LiveCommand.close().encoded(),
      startedType: "session.started",
      closedType: "session.closed"
    )
    let session = try await VoiceRTCSession.open(setup)
    let events = session.eventStream(initial: ()) { _, signal -> LiveServerEvent? in
      switch signal {
      case let .message(data):
        try? LiveServerEvent.decode(data)
      case let .audio(pcm):
        .outputAudio(pcm: pcm, startMilliseconds: nil, endMilliseconds: nil)
      case let .linkQuality(poor):
        .linkQuality(poor: poor)
      }
    }
    return LiveConnection(
      events: events,
      send: { command in
        switch command {
        case let .appendAudio(pcm): try session.deliverAudio(pcm)
        // The HTTP request started the session.
        case .sessionStart: return
        default: try session.sendJSON(try command.encoded())
        }
      },
      close: { await session.close() }
    )
  }

  /// The body of `POST /v1/live/sessions`. WebRTC negotiates the audio format
  /// in SDP, so the session leaves it out.
  static func requestBody(config: LiveSessionConfig, sdp: String) throws -> Data {
    let body: RealtimeJSON = .object([
      "session": config.sessionPayload(includeAudioFormat: false),
      "transport": .object([
        "type": .string("webrtc"),
        "sdp": .string(sdp),
        "dcid": .number(Double(dataChannelID)),
      ]),
    ])
    return try JSONEncoder().encode(body)
  }

  struct Answer: Decodable {
    struct Session: Decodable { var id: String }
    struct Transport: Decodable { var sdp: String }
    var session: Session
    var transport: Transport
  }

  struct APIError: Decodable {
    struct Detail: Decodable {
      var message: String?
      var code: String?
      var type: String?
    }
    var error: Detail?
  }
}

/// A refusal from the service when creating the session (bad key, no access,
/// rate limit): a WebSocket would be refused too, so there's no fallback.
nonisolated struct LiveRTCRejected: Error, LocalizedError, Equatable {
  var status: Int
  var message: String
  var errorDescription: String? { message }
}

// MARK: - Session

/// What a WebRTC voice session hands up: event-channel messages as they
/// arrive, decoded speech in 40 ms chunks, and changes in link quality.
nonisolated enum VoiceRTCSignal: Sendable {
  case message(Data)
  case audio(Data)
  case linkQuality(Bool)
}

/// How one engine creates and ends its WebRTC session.
nonisolated struct VoiceRTCSetup: Sendable {
  /// For the call log.
  var engine: String
  /// The request that creates the session from our SDP offer.
  var request: @Sendable (_ sdp: String) throws -> URLRequest
  /// The SDP answer in its response.
  var answer: @Sendable (Data) throws -> String
  /// Server-brokered SDP offer/answer exchange when using `POST /api/experimental/voice/session`.
  var exchange: (@Sendable (_ sdp: String) async throws -> String)? = nil
  /// Sent on the event channel when hanging up, if the engine has one.
  var closeMessage: Data?
  /// Event types that confirm the session, and that it ended.
  var startedType: String
  var closedType: String?
}

/// A lock around state that holds WebRTC objects, which aren't `Sendable`.
nonisolated final class LiveRTCLocked<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) { self.value = value }

  func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
    lock.lock()
    defer { lock.unlock() }
    return try body(&value)
  }

  /// Stores `item` unless `closed`: a session shut down mid-setup (a
  /// cancelled start) has already closed what it held, so the caller
  /// closes what it never stored rather than leak it.
  func store<Item>(_ item: Item, at key: WritableKeyPath<Value, Item?>, unless closed: KeyPath<Value, Bool>) -> Bool {
    withLock { value in
      guard !value[keyPath: closed] else { return false }
      value[keyPath: key] = item
      return true
    }
  }
}

nonisolated private final class VoiceRTCSession: NSObject, @unchecked Sendable {
  private struct State {
    var peer: RTCPeerConnection?
    var channel: RTCDataChannel?
    var finished = false
    var closing = false
    var remoteClosed = false
    var connectedAt: ContinuousClock.Instant?
    var startedAt = ContinuousClock.now
    var gathered: CheckedContinuation<Void, Never>?
    var opened: CheckedContinuation<Void, any Error>?
    var closedByServer: CheckedContinuation<Void, Never>?
    var disconnectTask: Task<Void, Never>?
    var statsTask: Task<Void, Never>?
    var pathMonitor: NWPathMonitor?
    var linkPoor = false
    /// Why it shut down, for a start that finds it already has.
    var failure: (any Error)?
  }

  let signals: AsyncThrowingStream<VoiceRTCSignal, any Error>
  private let continuation: AsyncThrowingStream<VoiceRTCSignal, any Error>.Continuation
  private let device = LiveRTCAudioDevice()
  private let factory: RTCPeerConnectionFactory
  private let state = LiveRTCLocked(State())
  private let watch = Mutex(LiveRTCLinkWatch())
  private let setup: VoiceRTCSetup
  private let voiceCallLog: VoiceCallLogClient

  private init(setup: VoiceRTCSetup) {
    @Dependency(\.voiceCallLog) var voiceCallLog
    _ = LiveRTC.fieldTrials
    self.setup = setup
    self.voiceCallLog = voiceCallLog
    (signals, continuation) = AsyncThrowingStream.makeStream()
    factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: device)
    super.init()
    let continuation = continuation
    device.onPlayout = { pcm in continuation.yield(.audio(pcm)) }
  }

  /// A session with its event channel open, or the reason there isn't one.
  static func open(_ setup: VoiceRTCSetup) async throws -> VoiceRTCSession {
    let session = VoiceRTCSession(setup: setup)
    do {
      try await withTaskCancellationHandler {
        try await session.start()
      } onCancel: {
        session.fail(CancellationError())
      }
    } catch {
      session.fail(error)
      throw error
    }
    return session
  }

  func eventStream<Event: Sendable, State: Sendable>(
    initial: State,
    map: @escaping @Sendable (inout State, VoiceRTCSignal) -> Event?
  ) -> AsyncThrowingStream<Event, any Error> {
    let signals = signals
    return AsyncThrowingStream { continuation in
      let task = Task {
        var state = initial
        do {
          for try await signal in signals {
            if let event = map(&state, signal) { continuation.yield(event) }
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: Start

  private func start() async throws {
    watchNetwork()
    let rtcConfig = RTCConfiguration()
    rtcConfig.iceServers = []
    rtcConfig.sdpSemantics = .unifiedPlan
    rtcConfig.bundlePolicy = .maxBundle
    rtcConfig.rtcpMuxPolicy = .require
    rtcConfig.continualGatheringPolicy = .gatherOnce
    rtcConfig.tcpCandidatePolicy = .enabled
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    guard let peer = factory.peerConnection(with: rtcConfig, constraints: constraints, delegate: self) else {
      throw RealtimeClientError.closed("The voice connection couldn't be set up.")
    }
    guard state.store(peer, at: \.peer, unless: \.finished) else {
      Self.close(peer: peer, channel: nil)
      throw state.withLock { $0.failure } ?? CancellationError()
    }

    // The app's voice-processing I/O already cancels echo and suppresses
    // noise; doing it again here would only distort speech.
    let source = factory.audioSource(with: RTCMediaConstraints(
      mandatoryConstraints: [
        "googEchoCancellation": "false",
        "googAutoGainControl": "false",
        "googNoiseSuppression": "false",
        "googHighpassFilter": "false",
      ],
      optionalConstraints: nil
    ))
    let track = factory.audioTrack(with: source, trackId: "microphone")
    peer.add(track, streamIds: ["microphone"])

    let channelConfig = RTCDataChannelConfiguration()
    channelConfig.isNegotiated = true
    channelConfig.channelId = LiveRTC.dataChannelID
    channelConfig.isOrdered = true
    guard let channel = peer.dataChannel(forLabel: "oai-events", configuration: channelConfig) else {
      throw RealtimeClientError.closed("The voice connection couldn't be set up.")
    }
    channel.delegate = self
    guard state.store(channel, at: \.channel, unless: \.finished) else {
      // Shutdown took the peer already.
      Self.close(peer: nil, channel: channel)
      throw state.withLock { $0.failure } ?? CancellationError()
    }

    let offer = try await peer.offer(for: RTCMediaConstraints(
      mandatoryConstraints: ["OfferToReceiveAudio": "true"],
      optionalConstraints: nil
    ))
    try await peer.setLocalDescription(offer)
    try Task.checkCancellation()
    await waitForGathering()
    guard let sdp = peer.localDescription?.sdp else {
      throw RealtimeClientError.closed("The voice connection couldn't be set up.")
    }

    var answerSDP: String
    if let exchange = setup.exchange {
      answerSDP = try await exchange(sdp)
    } else {
      var request = try setup.request(sdp)
      request.timeoutInterval = 15
      let (data, response) = try await URLSession.shared.data(for: request)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else {
        let detail = (try? JSONDecoder().decode(LiveRTC.APIError.self, from: data))?.error
        let message = detail?.message ?? "The voice service refused the call (HTTP \(status))."
        throw LiveRTCRejected(status: status, message: message)
      }
      answerSDP = try setup.answer(data)
    }
    let since = state.withLock { ContinuousClock.now - $0.startedAt }
    voiceCallLog.noteCurrent(.audio, String(format: "%@ WebRTC session created at %.2f s", setup.engine, since.seconds))
#if DEBUG
    answerSDP = await LiveRTCLabRelay.route(answerSDP)
#endif
    try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answerSDP))
    try await waitForOpen()
  }

  private func waitForGathering() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done: Bool = state.withLock {
        guard $0.peer?.iceGatheringState != .complete else { return true }
        $0.gathered = continuation
        return false
      }
      if done { continuation.resume() }
    }
  }

  private func waitForOpen() async throws {
    let limit = Task { [weak self] in
      try? await Task.sleep(for: LiveRTC.connectLimit)
      guard !Task.isCancelled else { return }
      self?.resumeOpened(throwing: RealtimeClientError.transportLost(
        RealtimeTransportDiagnostic(domain: "WebRTC", code: 1, closeReason: "No connection to the voice service")
      ))
    }
    defer { limit.cancel() }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      let open: Bool = state.withLock {
        if $0.channel?.readyState == .open { return true }
        $0.opened = continuation
        return false
      }
      if open { continuation.resume() }
    }
  }

  private func resumeOpened(throwing error: (any Error)? = nil) {
    let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
      defer { state.opened = nil }
      return state.opened
    }
    if let error { waiter?.resume(throwing: error) } else { waiter?.resume() }
  }

  private func resumeGathered() {
    state.withLock { state -> CheckedContinuation<Void, Never>? in
      defer { state.gathered = nil }
      return state.gathered
    }?.resume()
  }

  // MARK: Send & close

  /// Microphone PCM16 24 kHz mono, in any chunk size.
  func deliverAudio(_ pcm: Data) throws {
    guard state.withLock({ !$0.finished && !$0.closing }) else {
      throw RealtimeClientError.closed("The voice connection is closed.")
    }
    device.deliver(pcm)
  }

  /// One JSON event on the event channel.
  func sendJSON(_ data: Data) throws {
    let channel = state.withLock { $0.finished || $0.closing ? nil : $0.channel }
    guard let channel, channel.readyState == .open else {
      throw RealtimeClientError.closed("The voice connection is closed.")
    }
    guard channel.sendData(RTCDataBuffer(data: data, isBinary: false)) else {
      throw RealtimeClientError.closed("The voice connection is closed.")
    }
  }

  func close() async {
    let (channel, wasOpen): (RTCDataChannel?, Bool) = state.withLock {
      guard !$0.closing, !$0.finished else { return (nil, false) }
      $0.closing = true
      return ($0.channel, !$0.remoteClosed)
    }
    if let channel, wasOpen, channel.readyState == .open, let payload = setup.closeMessage {
      // Bounded, so a dead link never stalls the hang-up.
      if !channel.sendData(RTCDataBuffer(data: payload, isBinary: false)) {
        VoiceControlSend.recordFailure("rtc.close", error: RealtimeClientError.closed("The voice connection is closed."))
      }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let closed: Bool = state.withLock {
          if $0.remoteClosed || $0.finished { return true }
          $0.closedByServer = continuation
          return false
        }
        if closed {
          continuation.resume()
          return
        }
        Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(600))
          self?.resumeClosedByServer()
        }
      }
    }
    shutDown(error: nil)
  }

  private func resumeClosedByServer() {
    state.withLock { state -> CheckedContinuation<Void, Never>? in
      defer { state.closedByServer = nil }
      return state.closedByServer
    }?.resume()
  }

  /// Ends the session from underneath: the call reconnects (or, before it
  /// started, fails).
  func fail(_ error: any Error) {
    resumeOpened(throwing: error)
    resumeGathered()
    shutDown(error: error)
  }

  private func shutDown(error: (any Error)?) {
    let taken = state.withLock { state -> (RTCPeerConnection?, RTCDataChannel?)? in
      guard !state.finished else { return nil }
      state.finished = true
      state.failure = error
      state.disconnectTask?.cancel()
      state.statsTask?.cancel()
      state.pathMonitor?.cancel()
      defer {
        state.peer = nil
        state.channel = nil
      }
      return (state.peer, state.channel)
    }
    guard let taken else { return }
    resumeClosedByServer()
    if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    device.shutDown()
    Self.close(peer: taken.0, channel: taken.1)
  }

  /// Off WebRTC's signaling thread: closing blocks on it.
  private static func close(peer: RTCPeerConnection?, channel: RTCDataChannel?) {
    let taken = LiveRTCLocked((peer, channel))
    DispatchQueue.global(qos: .utility).async {
      taken.withLock { taken in
        taken.1?.delegate = nil
        taken.1?.close()
        taken.0?.close()
      }
    }
  }

  /// A session's path is the network it started on (candidates are
  /// gathered once): moving between Wi-Fi and cellular strands it, and
  /// waiting for WebRTC to notice takes ~12 s. Reconnect at once instead.
  private func watchNetwork() {
    let monitor = NWPathMonitor()
    let network = LiveRTCLocked(LiveRTCNetworkWatch())
    monitor.pathUpdateHandler = { [weak self] path in
      let interface = path.status == .satisfied
        ? path.availableInterfaces.first.map { "\($0.type) \($0.name)" }
        : nil
      guard network.withLock({ $0.update(interface) }) else { return }
      self?.voiceCallLog.noteCurrent(.audio, "⚠︎ WebRTC: the network changed (\(interface ?? "-")); reconnecting")
      self?.fail(RealtimeClientError.transportLost(
        RealtimeTransportDiagnostic(domain: "WebRTC", code: 6, closeReason: "Network changed")
      ))
    }
    // Never started for a session already shut down.
    guard state.store(monitor, at: \.pathMonitor, unless: \.finished) else { return }
    monitor.start(queue: DispatchQueue(label: "ai.opencode.voice.rtc.network"))
  }

  // MARK: Link quality

  private func watchLink() {
    let task = Task { [weak self] in
      var tick = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !Task.isCancelled else { return }
        tick += 1
        await self.sampleLink(logging: tick % 5 == 0)
      }
    }
    if !state.store(task, at: \.statsTask, unless: \.finished) { task.cancel() }
  }

  private func sampleLink(logging: Bool) async {
    guard let peer = state.withLock({ $0.finished ? nil : $0.peer }) else { return }
    let report = await peer.statistics()
    let sample = LiveRTCLinkSample(report: report)
    let buffered = state.withLock { $0.channel?.bufferedAmount ?? 0 }
    let change = watch.withLock { $0.add(sample, channelBacklog: buffered) }
    if let change { linkChanged(poor: change) }
    if logging, let text = watch.withLock({ $0.summary() }) {
      voiceCallLog.noteCurrent(.audio, text)
    }
  }

  fileprivate func noteConnected(after setup: ContinuousClock.Duration) async {
    guard let peer = state.withLock({ $0.peer }) else { return }
    let path = LiveRTCLinkSample(report: await peer.statistics()).path?.uppercased() ?? "an unknown path"
    voiceCallLog.noteCurrent(.audio, String(format: "WebRTC connected over %@ in %.2f s", path, setup.seconds))
  }

  private func linkChanged(poor: Bool) {
    let changed = state.withLock { state -> Bool in
      guard !state.finished, state.linkPoor != poor else { return false }
      state.linkPoor = poor
      return true
    }
    if changed { continuation.yield(.linkQuality(poor)) }
  }
}

// MARK: Peer connection

nonisolated extension VoiceRTCSession: RTCPeerConnectionDelegate {
  func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
    switch newState {
    case .connected:
      let first: ContinuousClock.Duration? = state.withLock {
        $0.disconnectTask?.cancel()
        $0.disconnectTask = nil
        guard $0.connectedAt == nil else { return nil }
        $0.connectedAt = .now
        return .now - $0.startedAt
      }
      if let first {
        Task { [weak self] in await self?.noteConnected(after: first) }
        watchLink()
      } else {
        voiceCallLog.noteCurrent(.audio, "WebRTC connection recovered")
      }
      watch.withLock { $0.transportDown = false }
    case .disconnected:
      voiceCallLog.noteCurrent(.audio, "⚠︎ WebRTC connection interrupted")
      watch.withLock { $0.transportLost() }
      linkChanged(poor: true)
      let task = Task { [weak self] in
        try? await Task.sleep(for: LiveRTC.disconnectLimit)
        guard !Task.isCancelled else { return }
        self?.voiceCallLog.noteCurrent(.audio, "⚠︎ WebRTC connection lost")
        self?.fail(RealtimeClientError.transportLost(
          RealtimeTransportDiagnostic(domain: "WebRTC", code: 2, closeReason: "Connection interrupted")
        ))
      }
      state.withLock {
        $0.disconnectTask?.cancel()
        $0.disconnectTask = task
        if $0.finished { task.cancel() }
      }
    case .failed:
      voiceCallLog.noteCurrent(.audio, "⚠︎ WebRTC connection failed")
      fail(RealtimeClientError.transportLost(
        RealtimeTransportDiagnostic(domain: "WebRTC", code: 3, closeReason: "Connection failed")
      ))
    case .closed:
      if !state.withLock({ $0.closing || $0.finished }) {
        fail(RealtimeClientError.transportLost(
          RealtimeTransportDiagnostic(domain: "WebRTC", code: 4, closeReason: "Connection closed")
        ))
      }
    default:
      break
    }
  }

  func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
    if newState == .complete { resumeGathered() }
  }

  func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

// MARK: Data channel

nonisolated extension VoiceRTCSession: RTCDataChannelDelegate {
  func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
    switch dataChannel.readyState {
    case .open:
      let since = state.withLock { ContinuousClock.now - $0.startedAt }
      voiceCallLog.noteCurrent(.audio, String(format: "WebRTC event channel open at %.2f s", since.seconds))
      resumeOpened()
    case .closed:
      if !state.withLock({ $0.closing || $0.finished }) {
        fail(RealtimeClientError.transportLost(
          RealtimeTransportDiagnostic(domain: "WebRTC", code: 5, closeReason: "Event channel closed")
        ))
      }
    default:
      break
    }
  }

  func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    let type = (try? JSONDecoder().decode(VoiceRTCEventType.self, from: buffer.data))?.type
    if let closed = setup.closedType, type == closed {
      state.withLock { $0.remoteClosed = true }
      resumeClosedByServer()
    }
    if type == setup.startedType {
      let since = state.withLock { ContinuousClock.now - $0.startedAt }
      voiceCallLog.noteCurrent(.audio, String(format: "%@ session started at %.2f s", setup.engine, since.seconds))
    }
    continuation.yield(.message(buffer.data))
  }
}

// MARK: - Audio device

/// Stands in for WebRTC's own audio unit: the app's engine records and plays,
/// and this only moves PCM16 24 kHz mono in and out of WebRTC. Recorded
/// chunks go in as they're captured; decoded speech is pulled from WebRTC's
/// jitter buffer at real-time pace on a dedicated thread and handed on in
/// 40 ms chunks, silence included, exactly like GPT-Live's WebSocket stream.
nonisolated final class LiveRTCAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
  static let sampleRate = PCM.sampleRate
  /// WebRTC works in 10 ms frames.
  static let pullFrames = Int(sampleRate / 100)
  static let chunkFrames = pullFrames * 4

  private struct Flags {
    var delegate: (any RTCAudioDeviceDelegate)?
    var initialized = false
    var playoutInitialized = false
    var playing = false
    var recordingInitialized = false
    var recording = false
    var shutDown = false
    var onPlayout: (@Sendable (Data) -> Void)?
  }

  /// Receives decoded speech in 40 ms chunks.
  var onPlayout: (@Sendable (Data) -> Void)? {
    get { flags.withLock { $0.onPlayout } }
    set { flags.withLock { $0.onPlayout = newValue } }
  }
  private let flags = LiveRTCLocked(Flags())
  private let recordQueue = DispatchQueue(label: "ai.opencode.voice.rtc.record", qos: .userInteractive)
  private var playoutThread: Thread?
  private let playoutLock = NSLock()
  private var recordedFrames: Float64 = 0

  var deviceInputSampleRate: Double { Self.sampleRate }
  var inputIOBufferDuration: TimeInterval { 0.01 }
  var inputNumberOfChannels: Int { 1 }
  var inputLatency: TimeInterval { 0 }
  var deviceOutputSampleRate: Double { Self.sampleRate }
  var outputIOBufferDuration: TimeInterval { 0.01 }
  var outputNumberOfChannels: Int { 1 }
  var outputLatency: TimeInterval { 0 }

  var isInitialized: Bool { flags.withLock { $0.initialized } }
  var isPlayoutInitialized: Bool { flags.withLock { $0.playoutInitialized } }
  var isPlaying: Bool { flags.withLock { $0.playing } }
  var isRecordingInitialized: Bool { flags.withLock { $0.recordingInitialized } }
  var isRecording: Bool { flags.withLock { $0.recording } }

  func initialize(with delegate: any RTCAudioDeviceDelegate) -> Bool {
    flags.withLock {
      $0.delegate = delegate
      $0.initialized = true
    }
    return true
  }

  func terminateDevice() -> Bool {
    stopPlayoutThread()
    flags.withLock {
      $0.delegate = nil
      $0.initialized = false
      $0.playoutInitialized = false
      $0.recordingInitialized = false
      $0.playing = false
      $0.recording = false
    }
    return true
  }

  func initializePlayout() -> Bool {
    flags.withLock { $0.playoutInitialized = true }
    return true
  }

  func startPlayout() -> Bool {
    let start = flags.withLock { state -> Bool in
      guard !state.shutDown, !state.playing else { return false }
      state.playing = true
      return true
    }
    if start { startPlayoutThread() }
    return true
  }

  func stopPlayout() -> Bool {
    flags.withLock { $0.playing = false }
    stopPlayoutThread()
    return true
  }

  func initializeRecording() -> Bool {
    flags.withLock { $0.recordingInitialized = true }
    return true
  }

  func startRecording() -> Bool {
    flags.withLock { $0.recording = !$0.shutDown }
    return true
  }

  func stopRecording() -> Bool {
    flags.withLock { $0.recording = false }
    return true
  }

  /// The call is over: nothing more goes in or comes out.
  func shutDown() {
    flags.withLock {
      $0.shutDown = true
      $0.playing = false
      $0.recording = false
    }
    stopPlayoutThread()
    flags.withLock { $0.onPlayout = nil }
  }

  // MARK: Recording

  /// PCM16 mono 24 kHz from the app's capture, in any chunk size.
  func deliver(_ pcm: Data) {
    let frames = pcm.count / 2
    guard frames > 0 else { return }
    recordQueue.async { [self] in
      guard let delegate = flags.withLock({ $0.recording ? $0.delegate : nil }) else { return }
      var copy = pcm
      copy.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }
        var list = AudioBufferList(
          mNumberBuffers: 1,
          mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 2), mData: base)
        )
        var actionFlags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = recordedFrames
        timestamp.mHostTime = mach_absolute_time()
        timestamp.mFlags = [.sampleTimeValid, .hostTimeValid]
        _ = delegate.deliverRecordedData(&actionFlags, &timestamp, 1, UInt32(frames), &list, nil, nil)
      }
      recordedFrames += Float64(frames)
    }
  }

  // MARK: Playout

  private func startPlayoutThread() {
    playoutLock.lock()
    defer { playoutLock.unlock() }
    guard playoutThread == nil else { return }
    let thread = Thread { [weak self] in self?.runPlayout() }
    thread.name = "ai.opencode.voice.rtc.playout"
    thread.qualityOfService = .userInteractive
    playoutThread = thread
    thread.start()
  }

  private func stopPlayoutThread() {
    playoutLock.lock()
    let thread = playoutThread
    playoutThread = nil
    playoutLock.unlock()
    thread?.cancel()
  }

  /// Pulls 10 ms frames as real time passes and hands on 40 ms chunks,
  /// waking on 20 ms boundaries (`LiveRTCPlayoutClock`).
  private func runPlayout() {
    let started = DispatchTime.now().uptimeNanoseconds
    var pulled = 0
    var chunk = Data(capacity: Self.chunkFrames * 2)
    var frame = [Int16](repeating: 0, count: Self.pullFrames)
    while !Thread.current.isCancelled {
      let due = LiveRTCPlayoutClock.due(elapsed: DispatchTime.now().uptimeNanoseconds - started, pulled: pulled, rate: Self.sampleRate, pullFrames: Self.pullFrames)
      pulled = due.start
      for _ in 0..<due.frames {
        guard let delegate = flags.withLock({ $0.playing ? $0.delegate : nil }) else { return }
        frame.withUnsafeMutableBytes { raw in
          var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
          )
          var actionFlags = AudioUnitRenderActionFlags()
          var timestamp = AudioTimeStamp()
          timestamp.mSampleTime = Float64(pulled)
          timestamp.mHostTime = mach_absolute_time()
          timestamp.mFlags = [.sampleTimeValid, .hostTimeValid]
          _ = delegate.getPlayoutData(&actionFlags, &timestamp, 0, UInt32(Self.pullFrames), &list)
        }
        pulled += Self.pullFrames
        frame.withUnsafeBytes { chunk.append(contentsOf: $0) }
        if chunk.count >= Self.chunkFrames * 2 {
          flags.withLock { $0.onPlayout }?(chunk)
          chunk.removeAll(keepingCapacity: true)
        }
      }
      Thread.sleep(forTimeInterval: LiveRTCPlayoutClock.sleep(elapsed: DispatchTime.now().uptimeNanoseconds - started))
    }
  }
}

// MARK: - Link quality

/// One second's worth of what WebRTC reports about the call's path.
nonisolated struct LiveRTCLinkSample: Equatable, Sendable {
  /// `udp` or `tcp`, for the selected candidate pair.
  var path: String?
  /// Round trip to the voice service, seconds.
  var roundTrip: Double?
  /// Speech packets received and lost so far (cumulative).
  var packetsReceived: Double = 0
  var packetsLost: Double = 0
  /// Decoded samples so far, and how many were concealment (cumulative).
  var samplesReceived: Double = 0
  var samplesConcealed: Double = 0
  /// Of those, concealment over silence, which can't be heard (cumulative).
  var silentConcealedSamples: Double = 0
  var jitter: Double?
  /// What the service reports losing of ours (0…1).
  var outboundLoss: Double?

  init(
    path: String? = nil, roundTrip: Double? = nil, packetsReceived: Double = 0, packetsLost: Double = 0,
    samplesReceived: Double = 0, samplesConcealed: Double = 0, silentConcealedSamples: Double = 0,
    jitter: Double? = nil, outboundLoss: Double? = nil
  ) {
    self.path = path
    self.roundTrip = roundTrip
    self.packetsReceived = packetsReceived
    self.packetsLost = packetsLost
    self.samplesReceived = samplesReceived
    self.samplesConcealed = samplesConcealed
    self.silentConcealedSamples = silentConcealedSamples
    self.jitter = jitter
    self.outboundLoss = outboundLoss
  }

  init(report: RTCStatisticsReport) {
    let stats = report.statistics
    func number(_ values: [String: NSObject], _ key: String) -> Double? {
      (values[key] as? NSNumber)?.doubleValue
    }
    var selectedPair: String?
    for stat in stats.values where stat.type == "transport" {
      selectedPair = stat.values["selectedCandidatePairId"] as? String
    }
    for stat in stats.values {
      switch stat.type {
      case "inbound-rtp" where (stat.values["kind"] as? String) == "audio":
        packetsReceived = number(stat.values, "packetsReceived") ?? 0
        packetsLost = max(0, number(stat.values, "packetsLost") ?? 0)
        samplesReceived = number(stat.values, "totalSamplesReceived") ?? 0
        samplesConcealed = number(stat.values, "concealedSamples") ?? 0
        silentConcealedSamples = number(stat.values, "silentConcealedSamples") ?? 0
        jitter = number(stat.values, "jitter")
      case "remote-inbound-rtp":
        outboundLoss = number(stat.values, "fractionLost")
        if roundTrip == nil { roundTrip = number(stat.values, "roundTripTime") }
      case "candidate-pair" where stat.id == selectedPair:
        if let rtt = number(stat.values, "currentRoundTripTime") { roundTrip = rtt }
        if let local = stat.values["localCandidateId"] as? String,
           let candidate = stats[local] {
          path = candidate.values["protocol"] as? String
        }
      default:
        break
      }
    }
  }
}

/// Decides when the WebRTC path is weak enough to warn the user. A dropped
/// link, a stalled downlink, or events backing up warn at once: those are
/// silence the user hears. Speech lost or concealed, ours being lost, or a
/// long round trip warn only when they last (2 of the last 3 seconds), since
/// the jitter buffer and FEC hide a lone bad second and the banner flickered
/// on calls that sounded fine. Recovers after 3 healthy seconds.
nonisolated struct LiveRTCLinkWatch: Equatable, Sendable {
  static let lossLimit = 0.08
  static let concealedLimit = 0.15
  static let roundTripLimit = 0.8
  static let backlogLimit: UInt64 = 64 * 1024
  static let recoverAfter = 3
  /// Degraded seconds, of the last `degradedWindow`, that make it weak.
  static let degradedAfter = 2
  static let degradedWindow = 3

  var transportDown = false
  private(set) var isPoor = false
  private var previous: LiveRTCLinkSample?
  private var healthyStreak = 0
  private var stalledSeconds = 0
  private var recentDegraded: [Bool] = []
  private var window: [Second] = []

  struct Second: Equatable, Sendable {
    var loss: Double
    var concealed: Double
    var roundTrip: Double?
    var jitter: Double?
    var outboundLoss: Double?
    var path: String?
  }

  /// The connection dropped: weak at once, until the link has been healthy
  /// again for `recoverAfter` seconds.
  mutating func transportLost() {
    transportDown = true
    isPoor = true
    healthyStreak = 0
  }

  /// Returns a change of state, if this second makes one.
  mutating func add(_ sample: LiveRTCLinkSample, channelBacklog: UInt64 = 0) -> Bool? {
    defer { previous = sample }
    guard let previous else { return nil }
    let received = max(0, sample.packetsReceived - previous.packetsReceived)
    let lost = max(0, sample.packetsLost - previous.packetsLost)
    let samples = max(0, sample.samplesReceived - previous.samplesReceived)
    // Concealment over silence (comfort noise, DTX gaps) can't be heard.
    let allConcealed = max(0, sample.samplesConcealed - previous.samplesConcealed)
    let silentConcealed = max(0, sample.silentConcealedSamples - previous.silentConcealedSamples)
    let concealed = max(0, allConcealed - silentConcealed)
    let loss = received + lost > 0 ? lost / (received + lost) : 0
    let concealedRatio = samples > 0 ? min(1, concealed / samples) : 0
    stalledSeconds = received == 0 ? stalledSeconds + 1 : 0
    let second = Second(
      loss: loss, concealed: concealedRatio, roundTrip: sample.roundTrip, jitter: sample.jitter,
      outboundLoss: sample.outboundLoss, path: sample.path
    )
    window.append(second)
    if window.count > 5 { window.removeFirst(window.count - 5) }

    let broken = transportDown
      || stalledSeconds >= 2
      || channelBacklog > Self.backlogLimit
    let degraded = loss > Self.lossLimit
      || concealedRatio > Self.concealedLimit
      || (sample.outboundLoss ?? 0) > Self.lossLimit
      || (sample.roundTrip ?? 0) > Self.roundTripLimit
    recentDegraded.append(degraded)
    if recentDegraded.count > Self.degradedWindow { recentDegraded.removeFirst() }
    let lasting = recentDegraded.filter { $0 }.count >= Self.degradedAfter
    // A quiet second isn't a stall yet, but it isn't proof of recovery either.
    if broken || degraded || received == 0 {
      healthyStreak = 0
    } else {
      healthyStreak += 1
    }
    if !isPoor, broken || lasting {
      isPoor = true
      return true
    }
    if isPoor, healthyStreak >= Self.recoverAfter {
      isPoor = false
      return false
    }
    return nil
  }

  /// The last few seconds, for the call log.
  func summary() -> String? {
    guard !window.isEmpty else { return nil }
    let n = Double(window.count)
    let loss = window.map(\.loss).reduce(0, +) / n
    let concealed = window.map(\.concealed).reduce(0, +) / n
    let worstLoss = window.map(\.loss).max() ?? 0
    var parts = ["WebRTC" + (window.last?.path.map { " · \($0)" } ?? "")]
    if let rtt = window.last?.roundTrip { parts.append(String(format: "rtt %.0f ms", rtt * 1_000)) }
    parts.append(String(format: "in loss %.1f%% (worst %.0f%%)", loss * 100, worstLoss * 100))
    if let out = window.last?.outboundLoss { parts.append(String(format: "out loss %.1f%%", out * 100)) }
    if let jitter = window.last?.jitter { parts.append(String(format: "jitter %.0f ms", jitter * 1_000)) }
    parts.append(String(format: "concealed %.1f%%", concealed * 100))
    let problem = isPoor || worstLoss > Self.lossLimit || concealed > Self.concealedLimit
    return (problem ? "⚠︎ " : "") + parts.joined(separator: " · ")
  }
}

/// Notices the network a WebRTC session started on giving way to another
/// (Wi-Fi to cellular, or another Wi-Fi interface). Losing the network
/// altogether isn't a change: WebRTC rides out a short gap on its own.
nonisolated struct LiveRTCNetworkWatch: Equatable, Sendable {
  private(set) var current: String?

  /// True when the session's interface was replaced by another.
  mutating func update(_ interface: String?) -> Bool {
    guard let interface else { return false }
    defer { current = interface }
    guard let current else { return false }
    return current != interface
  }
}

/// Just an event's `type`, to notice lifecycle events without decoding them.
nonisolated struct VoiceRTCEventType: Decodable {
  var type: String
}

// MARK: - Realtime

/// The Realtime engine over WebRTC (`POST /v1/realtime/calls`): the same
/// transport as GPT-Live's, with Realtime's events on the data channel.
nonisolated enum RealtimeRTC {
  static let callsURL = URL(string: "https://api.openai.com/v1/realtime/calls")!

  static func connect(apiKey: String, config: RealtimeSessionConfig) async throws -> RealtimeConnection {
    let setup = VoiceRTCSetup(
      engine: "Realtime",
      request: { sdp in try request(apiKey: apiKey, config: config, sdp: sdp) },
      answer: { data in String(decoding: data, as: UTF8.self) },
      exchange: config.serverVoice.map { server in
        let model = config.model
        let sessionPayload = config.sessionPayload(includeAudioFormat: false)
        let dcid = Int(LiveRTC.dataChannelID)
        let fn: @Sendable (String) async throws -> String = { sdp in
          try await VoiceBrokerTransport(server: server).exchange(
            model: model,
            session: sessionPayload,
            sdp: sdp,
            dcid: dcid
          )
        }
        return fn
      },
      closeMessage: nil,
      startedType: "session.created",
      closedType: nil
    )
    let session = try await VoiceRTCSession.open(setup)
    let events = session.eventStream(initial: RealtimeRTCSpeech()) { speech, signal -> RealtimeServerEvent? in
      switch signal {
      case let .message(data):
        speech.observe(data)
        return try? RealtimeServerEvent.decode(data)
      case let .audio(pcm):
        return speech.event(for: pcm)
      case let .linkQuality(poor):
        return .linkQuality(poor: poor)
      }
    }
    return RealtimeConnection(
      events: events,
      send: { command in
        switch command {
        case let .appendAudio(pcm):
          try session.deliverAudio(pcm)
        case let .sessionUpdate(config):
          try session.sendJSON(try JSONEncoder().encode(config.sessionUpdate(includeAudioFormat: false)))
        default:
          try session.sendJSON(try command.encoded())
        }
      },
      close: { await session.close() }
    )
  }

  /// A multipart form with our SDP offer and the session, and the
  /// pre-negotiated event channel's id in the query.
  static func request(apiKey: String, config: RealtimeSessionConfig, sdp: String) throws -> URLRequest {
    var components = URLComponents(url: callsURL, resolvingAgainstBaseURL: false)!
    components.queryItems = [URLQueryItem(name: "dcid", value: String(LiveRTC.dataChannelID))]
    var request = URLRequest(url: components.url!)
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    let boundary = "opencode-\(UUID().uuidString)"
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    let session = String(decoding: try JSONEncoder().encode(config.sessionPayload(includeAudioFormat: false)), as: UTF8.self)
    var body = ""
    for (name, value) in [("sdp", sdp), ("session", session)] {
      body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
    }
    body += "--\(boundary)--\r\n"
    request.httpBody = Data(body.utf8)
    return request
  }
}

/// Which pulled audio is the agent speaking. Over WebRTC the service says
/// when its output starts and stops (`output_audio_buffer.*`) instead of
/// sending audio events, so speech is tagged with the response and item
/// being spoken, as `response.output_audio.delta` was, for barge-in and
/// playback tracking. A short tail after it stops lets the jitter buffer's
/// last words through; a cleared buffer (barge-in) has none.
nonisolated struct RealtimeRTCSpeech: Equatable, Sendable {
  static let tailMilliseconds = 200

  private(set) var speaking = false
  private(set) var responseID: String?
  private(set) var itemID: String?
  private var tail = 0

  private struct Peek: Decodable {
    struct Response: Decodable { var id: String? }
    struct Item: Decodable {
      var id: String?
      var type: String?
    }
    var type: String
    var response_id: String?
    var item_id: String?
    var response: Response?
    var item: Item?
  }

  mutating func observe(_ data: Data) {
    guard let peek = try? JSONDecoder().decode(Peek.self, from: data) else { return }
    switch peek.type {
    case "response.created":
      responseID = peek.response?.id ?? responseID
    case "response.output_item.added":
      if peek.item?.type == "message", let id = peek.item?.id { itemID = id }
    case "response.output_audio_transcript.delta":
      if let id = peek.item_id { itemID = id }
    case "output_audio_buffer.started":
      speaking = true
      tail = 0
      if let id = peek.response_id { responseID = id }
    case "output_audio_buffer.stopped":
      if speaking { tail = Self.tailMilliseconds }
      speaking = false
    case "output_audio_buffer.cleared":
      speaking = false
      tail = 0
    default:
      break
    }
  }

  mutating func event(for pcm: Data) -> RealtimeServerEvent? {
    if !speaking {
      guard tail > 0 else { return nil }
      tail -= max(1, pcm.count / 2 * 1_000 / Int(PCM.sampleRate))
    }
    return .outputAudio(responseID: responseID, itemID: itemID, pcm: pcm)
  }
}
