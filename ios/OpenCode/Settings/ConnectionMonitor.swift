import ComposableArchitecture
import QuartzCore
import SwiftUI

/// Health checks for the connection card: a light `GET /api/info` every two
/// seconds (1.5 while reconnecting, never more than one out at a time), only
/// while the card is on screen and the app active, timed from the phone.
/// Also finds the server's machine name by a reverse lookup of its IP
/// (MagicDNS answers for a tailnet IP), since V2 servers report only addresses.
nonisolated struct ConnectionProbeClient: Sendable {
  struct Answer: Equatable, Sendable {
    var milliseconds: Int
    var version: String?
  }

  var check: @Sendable (OpenCodeServer) async throws -> Answer
  /// The host name a reverse lookup of `address` finds, if any.
  var reverseName: @Sendable (String) async -> String?
}

nonisolated extension ConnectionProbeClient: DependencyKey {
  static let liveValue = Self(
    check: { server in
      @Dependency(\.serverLink) var link
      return try await liveCheck(server: link.resolve(server))
    },
    reverseName: { address in
      await Task.detached(priority: .utility) { ConnectionProbeClient.reverseLookup(address) }.value
    }
  )

  static func request(for server: OpenCodeServer) throws -> URLRequest {
    guard let url = server.endpoint(path: "/api/info") else { throw URLError(.badURL) }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    server.authorize(&request)
    return request
  }

  static func liveCheck(
    server: OpenCodeServer,
    contact: ServerContact = .shared,
    send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
  ) async throws -> Answer {
    let request = try Self.request(for: server)
    let clock = ContinuousClock()
    let start = clock.now
    let (data, response) = try await NetworkRetry.$policy.withValue(.once) {
      try await send(request)
    }
    let elapsed = clock.now - start
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw URLError(.badServerResponse)
    }
    contact.heard(from: server.persistenceID, at: http.url ?? request.url)
    struct Info: Decodable { var version: String? }
    let version = (try? JSONDecoder().decode(Info.self, from: data))?.version
    return Answer(milliseconds: max(1, Int((elapsed / .milliseconds(1)).rounded())), version: version)
  }

  static let testValue = Self(
    check: { _ in throw URLError(.notConnectedToInternet) },
    reverseName: { _ in nil }
  )

  fileprivate static func reverseLookup(_ address: String) -> String? {
    var hints = addrinfo()
    hints.ai_flags = AI_NUMERICHOST
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(address, nil, &hints, &result) == 0, let info = result else { return nil }
    defer { freeaddrinfo(result) }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    guard getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD) == 0 else {
      return nil
    }
    return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}

nonisolated extension DependencyValues {
  var connectionProbe: ConnectionProbeClient {
    get { self[ConnectionProbeClient.self] }
    set { self[ConnectionProbeClient.self] = newValue }
  }
}

/// Drives `ConnectionHealth` for the card on screen: feeds it Home's link,
/// runs the checks, and applies each status change at its moment on the
/// trace, animated. View-local and short-lived; nothing here outlives Settings
/// but the last round trip per server and the machine names found.
@MainActor @Observable
final class ConnectionMonitor {
  private(set) var health: ConnectionHealth
  /// The server's version, from its last answer.
  private(set) var version: String? = nil
  /// The machine's name, from a reverse lookup of its IP.
  private(set) var resolvedName: String? = nil
  private(set) var server: OpenCodeServer
  /// Live network/DNS/TCP/HTTP diagnosis run when the server is offline or on demand.
  private(set) var diagnosis: ConnectionDiagnosis? = nil
  private(set) var isDiagnosing = false
  /// The server a switch landed on, checked from its arrival; the card names
  /// it on its first beat, when the status leaves Switching.
  @ObservationIgnored private var arrivedServer: OpenCodeServer?

  @ObservationIgnored @Dependency(\.connectionProbe) private var probe
  @ObservationIgnored @Dependency(\.connectionDoctor) private var doctor
  /// Whether the card is under Reduce Motion: every change below animates on
  /// its role, which becomes `Motion.reduced` when it is.
  @ObservationIgnored var reduceMotion = false
  @ObservationIgnored private var wake: Task<Void, Never>?
  @ObservationIgnored private var checks: [Int: Task<Void, Never>] = [:]
  @ObservationIgnored private var diagnosisTask: Task<Void, Never>?
  /// Views running checks: the card, and the server page pushed from it.
  @ObservationIgnored private var runners = 0
  private var isRunning: Bool { runners > 0 }
#if DEBUG
  @ObservationIgnored private(set) var lab: ConnectionLabScenario? = nil
#endif

  /// The last averaged round trip per server, so reopening Settings shows a number at once.
  private static var lastMilliseconds: [String: Int] = [:]
  private static let namesKey = "connection-card-machine-names"

  // Explicit and nonisolated: under default MainActor isolation the implicit
  // deinit runs through `swift_task_deinitOnExecutor`, which on iOS 26.2 and
  // older frees a task-local scope it never allocated when the release
  // happens inside a task-local binding. Settings could release a card's
  // monitor inside the reducer's dependency scope on a back swipe or theme
  // change (swiftlang/swift#88036, fixed in iOS 26.4).
  nonisolated deinit {}

  init(server: OpenCodeServer, link: ConnectionHealth.Link) {
    self.server = server
    let now = CACurrentMediaTime()
#if DEBUG
    if let lab = ConnectionLabScenario.current(at: now) {
      self.lab = lab
      self.server = lab.server(at: now)
      health = ConnectionHealth(link: lab.link(at: now), at: now, milliseconds: 38)
      return
    }
#endif
    health = ConnectionHealth(link: link, at: now, milliseconds: Self.lastMilliseconds[server.persistenceID])
    resolvedName = Self.savedName(for: server)
  }

  /// The card's link from Home's: a switch in progress wins, and a refused
  /// password is offline until the server is edited.
  static func link(
    _ status: HomeFeature.State.ConnectionStatus,
    switchingTo: OpenCodeServer? = nil,
    credentialsRejected: Bool = false
  ) -> ConnectionHealth.Link {
    if let switchingTo { return .switching(to: displayName(switchingTo)) }
    if credentialsRejected { return .rejected }
    switch status {
    case .connected: return .connected
    case .reconnecting: return .reconnecting
    case .disconnected: return .offline
    }
  }

  /// Starts an opt-in active DNS/TCP/HTTP test owned by the monitor (never by a View's Task).
  func startDiagnosis(error: String?) {
    guard !isDiagnosing else { return }
    diagnosisTask?.cancel()
    diagnosisTask = Task { [weak self] in
      await self?.runDiagnosis(error: error)
    }
  }

  /// Runs opt-in active DNS/TCP/HTTP probes against the current server's candidate addresses.
  func runDiagnosis(error: String?) async {
    guard !isDiagnosing else { return }
    let target = server
    isDiagnosing = true
    let result = await doctor.runActiveTest(.init(
      phase: "Connect",
      candidateURLs: target.candidateURLs,
      errorMessage: error ?? "Couldn’t reach \(target.friendlyName)",
      priorDetails: [],
      server: target,
      deviceName: ThisDevice.name
    ))
    guard !Task.isCancelled, target.persistenceID == server.persistenceID else {
      isDiagnosing = false
      return
    }
    diagnosis = result
    isDiagnosing = false
  }

  private static func displayName(_ server: OpenCodeServer) -> String {
    ServerCardName.name(for: server, resolved: savedName(for: server))
  }

  var name: String {
    ServerCardName.name(for: server, resolved: resolvedName)
  }

  /// The status word, its glyph and the round trip change in place
  /// (`SET-10`, `SET-12`), the incoming line replacing the old one on the
  /// same frame.
  private var swapAnimation: Animation {
    Motion.swap.animation(reduceMotion: reduceMotion)
  }

  /// A switch landing reflows the card's name, address and route (`SET-13`).
  private var layoutAnimation: Animation {
    Motion.layout.animation(reduceMotion: reduceMotion)
  }

  var route: ConnectionRoute { ConnectionRoute(url: server.url) }

  /// Home's connection or server changed.
  func update(server: OpenCodeServer, link: ConnectionHealth.Link) {
#if DEBUG
    if lab != nil { return }
#endif
    let now = CACurrentMediaTime()
    let current = arrivedServer ?? self.server
    if server.persistenceID != current.persistenceID {
      cancelChecks()
      diagnosisTask?.cancel()
      diagnosisTask = nil
      diagnosis = nil
      isDiagnosing = false
      if health.display.status == .switching {
        // A switch landed: the same trace carries on with the new server's
        // checks, and the card names it on their first beat.
        arrivedServer = server
        withAnimation(swapAnimation) { health.setLink(link, at: now) }
      } else {
        arrivedServer = nil
        self.server = server
        resolvedName = Self.savedName(for: server)
        health = ConnectionHealth(link: link, at: now, milliseconds: Self.lastMilliseconds[server.persistenceID])
        if isRunning { resolveName() }
      }
    } else {
      if arrivedServer != nil { arrivedServer = server } else { self.server = server }
      // The old server's checks say nothing about the one being switched to.
      if case .switching = link { cancelChecks() }
      withAnimation(swapAnimation) { health.setLink(link, at: now) }
    }
    tick()
  }

  /// Runs checks until cancelled (the card left the screen or the app went inactive).
  func run() async {
    runners += 1
    if runners == 1 {
      resolveName()
      tick()
    }
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(3600))
    }
    runners -= 1
    guard runners == 0 else { return }
    wake?.cancel()
    wake = nil
    diagnosisTask?.cancel()
    diagnosisTask = nil
    isDiagnosing = false
    cancelChecks()
  }

  /// Retry from the card while Offline.
  func retry(_ onRetry: () -> Void) {
#if DEBUG
    if lab != nil {
      lab?.retry(at: CACurrentMediaTime())
      tick()
      return
    }
#endif
    onRetry()
  }

  private func cancelChecks() {
    checks.values.forEach { $0.cancel() }
    checks = [:]
  }

  private func tick() {
    guard isRunning else { return }
    let now = CACurrentMediaTime()
#if DEBUG
    if let lab { withAnimation(swapAnimation) { health.setLink(lab.link(at: now), at: now) } }
#endif
    withAnimation(swapAnimation) { _ = health.advance(to: now) }
    if let arrived = arrivedServer, health.display.status != .switching {
      arrivedServer = nil
      withAnimation(layoutAnimation) {
        server = arrived
        resolvedName = Self.savedName(for: arrived)
      }
      resolveName()
    }
#if DEBUG
    // The name changes on the first beat after a switch, with the status.
    if let lab, health.display.status != .switching {
      let target = lab.server(at: now)
      if target.persistenceID != server.persistenceID { withAnimation(layoutAnimation) { server = target } }
    }
#endif
    if let due = health.nextCheck, due <= now + 0.005 { startCheck(at: now) }
    schedule(after: now)
  }

  private func schedule(after now: Double) {
    wake?.cancel()
    var next = health.nextWake
#if DEBUG
    if let change = lab?.nextChange(after: now) { next = min(next ?? change, change) }
#endif
    guard let next else { wake = nil; return }
    let delay = max(0.01, next - now)
    wake = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      self?.tick()
    }
  }

  private func startCheck(at now: Double) {
    let id = health.beginCheck(at: now)
    let server = arrivedServer ?? server
#if DEBUG
    if let lab {
      guard let milliseconds = lab.outcome(check: id, at: now) else { return }
      checks[id] = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(milliseconds))
        guard !Task.isCancelled else { return }
        self?.answered(id, ConnectionProbeClient.Answer(milliseconds: milliseconds, version: "2.0.14"), server: server.persistenceID)
      }
      return
    }
#endif
    // One request at a time: while the last is still out (a server not
    // answering holds it for its 4 s timeout), this beat sends nothing and
    // drops at its deadline, as it would have anyway. Stacked requests into
    // a dead route can stall a VPN tunnel (tailscale/tailscale#21773).
    guard checks.isEmpty else { return }
    let probe = probe
    checks[id] = Task { [weak self] in
      do {
        let answer = try await probe.check(server)
        guard !Task.isCancelled else { return }
        self?.answered(id, answer, server: server.persistenceID)
      } catch {
        guard !Task.isCancelled else { return }
        self?.failed(id)
      }
    }
  }

  private func answered(_ id: Int, _ answer: ConnectionProbeClient.Answer, server persistenceID: String) {
    checks[id] = nil
    let now = CACurrentMediaTime()
    health.answer(id, milliseconds: answer.milliseconds, at: now)
    if let version = answer.version { self.version = version }
    Self.lastMilliseconds[persistenceID] = health.averageMilliseconds ?? answer.milliseconds
    tick()
  }

  private func failed(_ id: Int) {
    checks[id] = nil
    health.fail(id, at: CACurrentMediaTime())
    tick()
  }

  // MARK: Machine name

  private static var savedNames: [String: String] {
    UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String] ?? [:]
  }

  private static func savedName(for server: OpenCodeServer) -> String? {
    ServerCardName.lookupAddress(server).flatMap { savedNames[$0] }
  }

  private func resolveName() {
    guard let address = ServerCardName.lookupAddress(server) else { return }
    let probe = probe
    let persistenceID = server.persistenceID
    Task { [weak self] in
      guard let answer = await probe.reverseName(address),
            let name = ServerCardName.machineName(fromReverse: answer) else { return }
      guard let self, self.server.persistenceID == persistenceID else { return }
      var names = Self.savedNames
      names[address] = name
      UserDefaults.standard.set(names, forKey: Self.namesKey)
      withAnimation(self.layoutAnimation) { self.resolvedName = name }
    }
  }
}

#if DEBUG
/// `-lab-connection-state <state>` (lab runs only): a scripted connection for
/// the card, with fictional servers, through the same model and checks as a
/// real one. `drop` plays a dropped connection: Connected, Unstable at 4.5 s,
/// Reconnecting at 10.5 s, Offline at 16 s; Retry reconnects 4.2 s later.
nonisolated struct ConnectionLabScenario: Equatable, Sendable {
  enum Kind: String, Sendable {
    case connected, slow, unstable, reconnecting, offline, switching, drop
  }

  var kind: Kind
  var start: Double
  var retriedAt: Double?

  static let home = OpenCodeServer(
    url: "http://100.101.102.103:4096",
    username: "opencode",
    password: "",
    alternateURLs: ["https://my-mac.tail1234.ts.net"]
  )
  static let other = OpenCodeServer(
    url: "http://192.168.1.40:4096",
    username: "opencode",
    password: "",
    alternateURLs: ["http://studio.local:4096"]
  )

  static func current(at now: Double) -> Self? {
    guard ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil,
          let raw = UserDefaults.standard.string(forKey: "lab-connection-state"),
          let kind = Kind(rawValue: raw)
    else { return nil }
    return Self(kind: kind, start: now)
  }

  /// When the scripted network changes: (seconds from start, condition).
  private var timeline: [(Double, Condition)] {
    switch kind {
    case .connected: [(0, .good)]
    case .slow: [(0, .slow)]
    case .unstable: [(0, .good), (3, .unstable)]
    case .reconnecting: [(0, .good), (4.5, .reconnecting)]
    case .offline: [(0, .good), (3, .reconnecting), (6.5, .offline)]
    case .switching: [(0, .good), (5, .switching), (8, .switched)]
    case .drop: [(0, .good), (4.5, .unstable), (10.5, .reconnecting), (16, .offline)]
    }
  }

  enum Condition: Equatable { case good, slow, unstable, reconnecting, offline, switching, switched }

  func condition(at t: Double) -> Condition {
    if let retriedAt, t >= retriedAt { return t >= retriedAt + 4.2 ? .good : .reconnecting }
    let elapsed = t - start
    return timeline.last { $0.0 <= elapsed }?.1 ?? .good
  }

  func nextChange(after t: Double) -> Double? {
    var times = timeline.map { start + $0.0 }
    if let retriedAt { times += [retriedAt, retriedAt + 4.2] }
    return times.filter { $0 > t + 0.001 }.min()
  }

  mutating func retry(at t: Double) {
    guard condition(at: t) == .offline else { return }
    retriedAt = t
  }

  func link(at t: Double) -> ConnectionHealth.Link {
    switch condition(at: t) {
    case .good, .slow, .unstable, .switched: .connected
    case .reconnecting: .reconnecting
    case .offline: .offline
    case .switching: .switching(to: Self.other.friendlyName)
    }
  }

  func server(at t: Double) -> OpenCodeServer {
    condition(at: t) == .switched ? Self.other : Self.home
  }

  private static func hash(_ i: Double) -> Double {
    let x = sin(i * 12.9898 + 4.1) * 43758.5453
    return x - x.rounded(.down)
  }

  /// A check's round trip in milliseconds, or nil when it goes unanswered.
  func outcome(check n: Int, at t: Double) -> Int? {
    let h = Self.hash(Double(n) * 1.37)
    switch condition(at: t) {
    case .good: return Int(26 + 26 * h)
    case .switched: return Int(3 + 6 * h)
    case .slow: return Int(380 + 270 * h)
    case .unstable: return Self.hash(Double(n) * 7.1) < 0.35 ? nil : Int(26 + 120 * h)
    case .reconnecting, .offline, .switching: return nil
    }
  }
}
#endif
