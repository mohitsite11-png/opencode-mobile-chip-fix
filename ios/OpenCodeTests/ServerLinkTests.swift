import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Which of a server's addresses the app uses (`ServerLinkStore`), how a
/// saved server keeps its address order, and the network path and event
/// stream signals that decide when to look again.
nonisolated struct ServerLinkTests {
  /// Adam's saved "Adams Mini": paired at home, so its LAN address ended up
  /// first and the tailnet address second.
  static let lan = "http://192.168.1.155:49374"
  static let tailnet = "http://100.114.13.77:49374"
  static let saved = OpenCodeServer(
    url: lan, username: "opencode", password: "1790000000.token", alternateURLs: [tailnet], name: "Adams Mini"
  )

  /// Away from home: the LAN address never answers, the tailnet one does.
  static func awayFromHome(lanCancelled: LockIsolated<Bool>, calls: LockIsolated<[String]> = .init([])) -> ServerLinkStore.Health {
    { server throws(OpenCodeClientError) in
      calls.withValue { $0.append(server.url) }
      if server.url == lan {
        do { try await Task.sleep(for: .seconds(30)) } catch {
          lanCancelled.setValue(true)
          throw OpenCodeClientError(message: "Cancelled")
        }
        throw OpenCodeClientError.unreachable(.timedOut)
      }
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test func aSavedLANPrimaryThatDoesNotAnswerLosesToTheTailnetAtOnce() async throws {
    let lanCancelled = LockIsolated(false)
    let store = ServerLinkStore(health: Self.awayFromHome(lanCancelled: lanCancelled))
    let started = ContinuousClock.now

    let winner = try await store.probe(Self.saved)

    #expect(winner.url == Self.tailnet)
    #expect(winner.name == "Adams Mini")
    #expect(ContinuousClock.now - started < .seconds(2), "The tailnet wins without waiting out the LAN address")
    #expect(lanCancelled.value, "The losing attempt is cancelled, not left holding a socket")
    #expect(store.resolve(Self.saved).url == Self.tailnet)
    #expect(await store.route(Self.saved).url == Self.tailnet)
    // The saved server itself is untouched: the winner lives in memory.
    #expect(Self.saved.url == Self.lan)
  }

  @Test func theFastestVerifiedAnswerWinsWhateverItsRoute() async throws {
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      try? await Task.sleep(for: server.url == Self.lan ? .milliseconds(5) : .milliseconds(150))
    })
    #expect(try await store.probe(Self.saved).url == Self.lan)
  }

  @Test(arguments: [
    OpenCodeClientError(message: "The server returned HTTP 302.", statusCode: 302),
    OpenCodeClientError(message: "The server response does not match the current OpenCode V2 contract."),
    OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401),
    OpenCodeClientError(message: "A different OpenCode server answered at this address."),
  ])
  func aForeignAnswerOnTheLANNeverBeatsTheRealServer(_ foreign: OpenCodeClientError) async throws {
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      if server.url == Self.lan { throw foreign }
      try? await Task.sleep(for: .milliseconds(30))
    })
    #expect(try await store.probe(Self.saved).url == Self.tailnet)
  }

  @Test func aRefusedSignInBeatsAnUnreachableAddressWhenNothingAnswers() async {
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      if server.url == Self.lan { throw OpenCodeClientError(message: "Rejected", statusCode: 401) }
      throw OpenCodeClientError.unreachable(.notSent)
    })
    let error = await #expect(throws: OpenCodeClientError.self) { try await store.probe(Self.saved) }
    #expect(error?.statusCode == 401)
    #expect(store.resolve(Self.saved) == Self.saved, "Nothing answered: requests keep the saved order")
  }

  @Test func concurrentCallersShareOneRace() async throws {
    let calls = LockIsolated<[String]>([])
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      calls.withValue { $0.append(server.url) }
      try? await Task.sleep(for: .milliseconds(80))
    })
    let winners = try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 0..<5 { group.addTask { try await store.probe(Self.saved).url } }
      return try await group.reduce(into: [String]()) { $0.append($1) }
    }
    #expect(Set(winners).count == 1)
    #expect(calls.value.sorted() == [Self.tailnet, Self.lan].sorted(), "One request per address, not one per caller")
  }

  @Test func aRequestWaitsForTheRaceInFlightAndASingleAddressSkipsIt() async throws {
    let lanCancelled = LockIsolated(false)
    let calls = LockIsolated<[String]>([])
    let store = ServerLinkStore(health: Self.awayFromHome(lanCancelled: lanCancelled, calls: calls))
    // No address has answered yet: the request runs the race and follows it.
    #expect(await store.route(Self.saved).url == Self.tailnet)
    #expect(calls.value.count == 2)
    // Known now: no second race.
    #expect(await store.route(Self.saved).url == Self.tailnet)
    #expect(calls.value.count == 2)
    let single = OpenCodeServer(url: "http://studio.local:4096", username: "opencode", password: "pw")
    #expect(await store.route(single) == single)
    #expect(calls.value.count == 2)
  }

  // MARK: A warm store whose address stopped answering

  /// Home at home: the LAN address won. Then the phone leaves Wi-Fi.
  private static func warmOnLAN(calls: LockIsolated<[String]>, lanAnswers: LockIsolated<Bool> = .init(false)) -> ServerLinkStore {
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      calls.withValue { $0.append(server.url) }
      if server.url == lan, !lanAnswers.value { throw OpenCodeClientError.unreachable(.timedOut) }
    })
    store.adopt(saved)
    return store
  }

  @Test func aFailedAddressInUseIsForgottenAndTheNextRequestRaces() async {
    let calls = LockIsolated<[String]>([])
    let store = Self.warmOnLAN(calls: calls)
    _ = await store.route(Self.saved)
    #expect(calls.value.isEmpty, "Known and not racing: no race")
    store.invalidate(Self.saved, failingURL: Self.tailnet)
    _ = await store.route(Self.saved)
    #expect(calls.value.isEmpty, "Another address failing says nothing about this one")
    store.invalidate(Self.saved, failingURL: Self.lan)
    #expect(await store.route(Self.saved).url == Self.tailnet)
    #expect(calls.value.count == 2)
  }

  /// The LAN address in use, with its event stream on it.
  private static func streamingOnLAN(calls: LockIsolated<[String]>, now: LockIsolated<ContinuousClock.Instant>) -> ServerLinkStore {
    let store = ServerLinkStore(
      health: { server throws(OpenCodeClientError) in calls.withValue { $0.append(server.url) } },
      now: { now.value }
    )
    store.adopt(saved)
    store.noteStreamActivity(saved)
    return store
  }

  /// A request failing on an address whose stream delivered a line after it
  /// went goes straight back to it (no race, no extra round trip); a second
  /// in a row forgets it.
  @Test func aFailureWhileTheStreamKeepsTalkingKeepsTheAddressOnce() async {
    let calls = LockIsolated<[String]>([])
    let now = LockIsolated(ContinuousClock.now)
    let store = Self.streamingOnLAN(calls: calls, now: now)
    let sent = now.value
    now.withValue { $0 += .seconds(16) }
    // An idle stream's heartbeat, after the request went.
    store.noteStreamActivity(Self.saved)
    store.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    #expect(await store.route(Self.saved).url == Self.lan)
    #expect(calls.value.isEmpty, "No race after one failure")
    store.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    _ = await store.route(Self.saved)
    #expect(!calls.value.isEmpty, "Two in a row race again")
  }

  @Test func anAnswerFromTheServerStartsTheCountAgain() async {
    let calls = LockIsolated<[String]>([])
    let now = LockIsolated(ContinuousClock.now)
    let store = Self.streamingOnLAN(calls: calls, now: now)
    let sent = now.value
    now.withValue { $0 += .seconds(1) }
    store.noteStreamActivity(Self.saved)
    store.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    // A probe's answer, or another server's, says nothing about this address.
    store.noteAnswer(nil)
    store.noteAnswer("other")
    store.noteAnswer(Self.saved.persistenceID)
    store.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    #expect(await store.route(Self.saved).url == Self.lan)
    #expect(calls.value.isEmpty)
  }

  @Test func noLineSinceTheRequestWentOrAnEndedStreamForgetsTheAddress() async {
    let calls = LockIsolated<[String]>([])
    let now = LockIsolated(ContinuousClock.now)
    // The stream's last line was before the request went: no proof it's up.
    let quiet = Self.streamingOnLAN(calls: calls, now: now)
    now.withValue { $0 += .seconds(1) }
    quiet.requestFailed(Self.saved, failingURL: Self.lan, sentAt: now.value)
    _ = await quiet.route(Self.saved)
    #expect(!calls.value.isEmpty, "A line from before the request says nothing about it")

    calls.setValue([])
    let ended = Self.streamingOnLAN(calls: calls, now: now)
    let sent = now.value
    now.withValue { $0 += .seconds(1) }
    ended.noteStreamActivity(Self.saved)
    ended.noteStreamEnded(Self.saved)
    ended.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    _ = await ended.route(Self.saved)
    #expect(!calls.value.isEmpty, "Once the stream drops, a failure forgets the address")

    calls.setValue([])
    let elsewhere = Self.streamingOnLAN(calls: calls, now: now)
    now.withValue { $0 += .seconds(1) }
    elsewhere.noteStreamActivity(Self.saved.at(url: Self.tailnet))
    elsewhere.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    _ = await elsewhere.route(Self.saved)
    #expect(!calls.value.isEmpty, "A stream on another address vouches only for that one")
  }

  /// Settling on an address (the stream adopting it, a race) starts its count over.
  @Test func adoptingAnAddressStartsItsCountOver() async {
    let calls = LockIsolated<[String]>([])
    let now = LockIsolated(ContinuousClock.now)
    let store = Self.streamingOnLAN(calls: calls, now: now)
    let sent = now.value
    now.withValue { $0 += .seconds(1) }
    store.noteStreamActivity(Self.saved)
    store.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    store.adopt(Self.saved)
    store.requestFailed(Self.saved, failingURL: Self.lan, sentAt: sent)
    #expect(await store.route(Self.saved).url == Self.lan)
    #expect(calls.value.isEmpty)
  }

  @Test func aRouteChangeForgetsTheAddressWhateverItWas() async {
    let calls = LockIsolated<[String]>([])
    let store = Self.warmOnLAN(calls: calls)
    store.invalidate(Self.saved, failingURL: nil)
    #expect(await store.route(Self.saved).url == Self.tailnet)
  }

  @Test func aRaceNothingAnswersForgetsTheAddressItReplaced() async {
    let calls = LockIsolated<[String]>([])
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      calls.withValue { $0.append(server.url) }
      throw OpenCodeClientError.unreachable(.notSent)
    })
    store.adopt(Self.saved.at(url: Self.tailnet))
    _ = try? await store.probe(Self.saved)
    #expect(store.resolve(Self.saved) == Self.saved)
    calls.setValue([])
    _ = await store.route(Self.saved)
    #expect(calls.value.count == 2, "The next request races instead of trusting the old address")
  }

  /// A request on the warm LAN address fails; its retry races and lands on
  /// the tailnet address.
  @Test func aRequestThatFailsOnTheAddressInUseRetriesOnTheOneThatAnswers() async throws {
    let lan = WireFixture { _ in .failure(.cannotConnectToHost) }
    let tailnet = WireFixture { _ in .json(status: 200, body: #"{"data":[]}"#) }
    defer { lan.close(); tailnet.close() }
    let server = OpenCodeServer(url: lan.server.url, username: "user", password: "secret", alternateURLs: [tailnet.server.url])
    let store = ServerLinkStore(health: { candidate throws(OpenCodeClientError) in
      if candidate.url == lan.server.url { throw OpenCodeClientError.unreachable(.notSent) }
    })
    store.adopt(server)
    try await withDependencies { $0.serverLink = .live(store) } operation: {
      try await NetworkRetry.$policy.withValue(.request) {
        try await NetworkRetry.$environment.withValue(.online(unit: 0)) {
          let _: OpenCodeClient.DataPayload<[String]> = try await OpenCodeClient.request(path: "/api/session", server: server)
        }
      }
    }
    #expect(lan.requests.count == 1)
    #expect(tailnet.requests.map(\.path) == ["/api/session"])
    #expect(store.resolve(server).url == tailnet.server.url)
  }

  @Test func callersWithOtherCredentialsGetTheirOwnRaceAndKeepTheirServer() async throws {
    let seen = LockIsolated<[String]>([])
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      seen.withValue { $0.append(server.password) }
      try? await Task.sleep(for: .milliseconds(60))
    })
    let other = OpenCodeServer(
      url: Self.saved.url, username: Self.saved.username, password: "1800000000.other",
      alternateURLs: Self.saved.alternateURLs, name: Self.saved.name
    )
    let first = Task { try await store.probe(Self.saved) }
    try await Task.sleep(for: .milliseconds(10))
    let second = Task { try await store.probe(other) }
    let (a, b) = try await (first.value, second.value)
    #expect(a.password == Self.saved.password)
    #expect(b.password == other.password)
    #expect(Set(seen.value) == [Self.saved.password, other.password])
  }

  @Test func theEventStreamAdoptsTheAddressItConnectedThrough() {
    let store = ServerLinkStore(health: { _ throws(OpenCodeClientError) in })
    store.adopt(Self.saved.at(url: Self.tailnet))
    #expect(store.resolve(Self.saved).url == Self.tailnet)
    // An address the server no longer lists isn't used.
    let edited = OpenCodeServer(url: Self.lan, username: "opencode", password: "pw")
    #expect(store.resolve(edited).url == Self.lan)
  }

  @Test func streamSilenceCountsFromTheLastLine() async {
    let store = ServerLinkStore(health: { _ throws(OpenCodeClientError) in })
    #expect(store.streamSilence(OpenCodeServer(url: "http://id", username: "", password: "").persistenceID) == nil)
    store.noteStreamActivity(OpenCodeServer(url: "http://id", username: "", password: ""))
    let id = OpenCodeServer(url: "http://id", username: "", password: "").persistenceID
    #expect((store.streamSilence(id) ?? .seconds(99)) < .seconds(1))
  }

  // MARK: Identity

  @Test func identityNeedsAnOverlappingAddressOnlyWithoutAPassword() {
    typealias Info = OpenCodeClient.ServerInfoPayload
    let open = OpenCodeServer(url: Self.lan, username: "opencode", password: "", alternateURLs: [Self.tailnet])
    let ours = Info(version: "2", pid: 1, urls: ["http://127.0.0.1:49374", "HTTP://100.114.13.77:49374/"])
    let foreign = Info(version: "2", pid: 1, urls: ["http://192.168.1.155:4096"])
    let sameLANAddress = Info(version: "2", pid: 1, urls: ["http://127.0.0.1:49374", Self.lan])
    let silent = Info(version: "2", pid: 1, urls: nil)
    // Answering on the LAN address, it must list our tailnet one.
    #expect(ours.identifies(open))
    #expect(!foreign.identifies(open), "Someone else's OpenCode on a LAN")
    #expect(!sameLANAddress.identifies(open), "Another server at the same LAN address and port")
    #expect(!silent.identifies(open), "A LAN answer that won't say where else it listens")
    // Answering on the tailnet address: no café LAN can stand in for it.
    #expect(silent.identifies(open.at(url: Self.tailnet)))
    #expect(ours.identifies(open.at(url: Self.tailnet)))
    #expect(foreign.identifies(Self.saved), "A password already proves who answered")
    #expect(foreign.identifies(OpenCodeServer(url: Self.lan, username: "opencode", password: "")), "One address has nothing to confuse")
    // Two LAN addresses: the other one counts.
    let twoLAN = OpenCodeServer(url: Self.lan, username: "opencode", password: "", alternateURLs: ["http://10.0.0.5:49374"])
    #expect(Info(version: "2", pid: 1, urls: ["http://10.0.0.5:49374"]).identifies(twoLAN))
    #expect(!sameLANAddress.identifies(twoLAN))
  }

  @Test func originsMatchAcrossSpellings() {
    #expect(OpenCodeServer.origin("HTTP://Box.local/") == "http://box.local:80")
    #expect(OpenCodeServer.origin("https://box.ts.net") == "https://box.ts.net:443")
    #expect(OpenCodeServer.origin("http://100.64.0.3:4096/api") == "http://100.64.0.3:4096")
    #expect(OpenCodeServer.origin("ftp://box") == nil)
  }

  // MARK: Saved order

  @MainActor
  @Test func rememberingTheWinnerKeepsTheSavedAddressOrder() {
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    @Shared(.installHistory) var installHistory
    let history = installHistory
    defer {
      $savedServer.withLock { $0 = nil }
      $savedServers.withLock { $0 = [] }
      $installHistory.withLock { $0 = history }
    }
    $savedServer.withLock { $0 = Self.saved }
    $savedServers.withLock { $0 = [Self.saved] }

    Self.saved.at(url: Self.tailnet).remember()
    #expect(savedServer?.url == Self.lan)
    #expect(savedServers.map(\.url) == [Self.lan])

    // A new password from pairing again is saved; the order still isn't touched.
    var repaired = Self.saved.at(url: Self.tailnet)
    repaired.password = "1800000000.new"
    repaired.remember()
    #expect(savedServer?.password == "1800000000.new")
    #expect(savedServer?.url == Self.lan)

    // Editing the name from Home, whose copy is at the address in use, keeps it too.
    var edited = repaired
    edited.name = "Mini"
    edited.remember(replacing: repaired)
    #expect(savedServer?.name == "Mini")
    #expect(savedServers.map(\.url) == [Self.lan])
  }

  // MARK: Network path

  @Test func aSplitTunnelComingUpRestartingOrGoingDownIsAReroute() {
    typealias Snapshot = NetworkPathMonitor.Snapshot
    let wifi = Snapshot.Interface(type: "wifi", name: "en0")
    let cellular = Snapshot.Interface(type: "cellular", name: "pdp_ip0")
    let utun4 = Snapshot.Interface(type: "other", name: "utun4")
    let utun5 = Snapshot.Interface(type: "other", name: "utun5")
    let plain = Snapshot(status: .satisfied, interfaces: [wifi])
    let tunnel = Snapshot(status: .satisfied, interfaces: [wifi, utun4])
    let restarted = Snapshot(status: .satisfied, interfaces: [wifi, utun5])
    #expect(tunnel.isReroute(from: plain), "Tunnel up")
    #expect(restarted.isReroute(from: tunnel), "Tunnel restarted on a new interface")
    #expect(plain.isReroute(from: tunnel), "Tunnel down")
    #expect(Snapshot(status: .satisfied, interfaces: [cellular, utun4]).isReroute(from: tunnel), "Wi-Fi to cellular")
    #expect(!Snapshot(status: .satisfied, interfaces: [wifi, cellular, utun4]).isReroute(from: tunnel), "Cellular waiting in reserve moves nothing")
    #expect(!tunnel.isReroute(from: tunnel))
    #expect(!Snapshot(status: .unsatisfied, interfaces: []).isReroute(from: tunnel), "Losing the path isn't a route to try")
    #expect(tunnel.isReroute(from: Snapshot(status: .unsatisfied, interfaces: [])), "The path came back")
  }

  @Test func aPathThatNeedsAConnectionIsTriedNotWaitedOn() {
    let dormant = NetworkPathMonitor.Snapshot(status: .requiresConnection, interfaces: [.init(type: "cellular", name: "pdp_ip0")])
    #expect(!dormant.isOffline)
    #expect(!dormant.isSatisfied)
    #expect(NetworkPathMonitor.Snapshot(status: .unsatisfied, interfaces: []).isOffline)
    #expect(!dormant.logSummary.contains("pdp_ip0"), "The log names kinds, never interfaces")
  }

  @Test func aBurstOfPathChangesIsOneReroute() async throws {
    typealias Snapshot = NetworkPathMonitor.Snapshot
    let (updates, path) = AsyncStream<Snapshot>.makeStream()
    let reroutes = NetworkPathMonitor.reroutes(from: updates, debounce: .milliseconds(60))
    let count = LockIsolated(0)
    let listener = Task { for await _ in reroutes { count.withValue { $0 += 1 } } }
    defer { listener.cancel() }
    let wifi = Snapshot.Interface(type: "wifi", name: "en0")
    path.yield(Snapshot(status: .satisfied, interfaces: [wifi]))
    // Wi-Fi joins, the tunnel attaches, then moves: one settled change.
    path.yield(Snapshot(status: .satisfied, interfaces: [wifi, .init(type: "other", name: "utun3")]))
    path.yield(Snapshot(status: .satisfied, interfaces: [wifi, .init(type: "other", name: "utun4")]))
    try await Task.sleep(for: .milliseconds(300))
    #expect(count.value == 1)
    // A change that drops the path before it settles isn't one.
    path.yield(Snapshot(status: .satisfied, interfaces: [wifi]))
    path.yield(Snapshot(status: .unsatisfied, interfaces: []))
    try await Task.sleep(for: .milliseconds(300))
    #expect(count.value == 1)
    path.finish()
  }

  // MARK: Event stream watchdog

  @Test func aStreamThatNeverOpensExpiresAtItsConnectDeadline() async {
    let clock = TestClock()
    let watchdog = EventStreamWatchdog(clock: clock)
    let fired = LockIsolated(0)
    watchdog.start { fired.withValue { $0 += 1 } }
    await clock.advance(by: EventStreamWatchdog.connectDeadline - .milliseconds(1))
    #expect(fired.value == 0)
    await clock.advance(by: .milliseconds(1))
    await settle(fired)
    #expect(fired.value == 1)
    #expect(watchdog.expiry == .connect)
  }

  @Test func heartbeatsKeepAStreamAliveAndSilenceEndsIt() async {
    let clock = TestClock()
    let watchdog = EventStreamWatchdog(clock: clock)
    let fired = LockIsolated(0)
    watchdog.start { fired.withValue { $0 += 1 } }
    watchdog.noteLine()
    await clock.advance(by: EventStreamWatchdog.connectDeadline)
    // A heartbeat every 15 s for two minutes.
    for _ in 0..<8 {
      await clock.advance(by: .seconds(15))
      watchdog.noteLine()
    }
    #expect(fired.value == 0)
    await clock.advance(by: EventStreamWatchdog.idleDeadline - .milliseconds(1))
    #expect(fired.value == 0)
    await clock.advance(by: .milliseconds(1))
    await settle(fired)
    #expect(fired.value == 1, "Three missed heartbeats, 45 s after the last line exactly")
    #expect(watchdog.expiry == .idle)
  }

  /// A line between the watchdog's checks doesn't buy a second full wait:
  /// silence still ends the stream 45 s after that line.
  @Test func silenceCountsFromTheLastLineNotTheLastCheck() async {
    let clock = TestClock()
    let watchdog = EventStreamWatchdog(clock: clock)
    let fired = LockIsolated(0)
    watchdog.start { fired.withValue { $0 += 1 } }
    watchdog.noteLine()
    await clock.advance(by: EventStreamWatchdog.connectDeadline)
    await clock.advance(by: .seconds(1))
    watchdog.noteLine()
    // The last line came 1 s after the check that began the wait.
    await clock.advance(by: EventStreamWatchdog.idleDeadline - .milliseconds(1))
    #expect(fired.value == 0)
    await clock.advance(by: .milliseconds(1))
    await settle(fired)
    #expect(fired.value == 1)
  }

  /// The timer's task acts on the wake a moment after the clock moves.
  private func settle(_ fired: LockIsolated<Int>) async {
    for _ in 0..<200 where fired.value == 0 { await Task.yield() }
  }

  @Test func aStoppedWatchdogNeverFires() async {
    let clock = TestClock()
    let watchdog = EventStreamWatchdog(clock: clock)
    let fired = LockIsolated(0)
    watchdog.start { fired.withValue { $0 += 1 } }
    watchdog.stop()
    await clock.advance(by: .seconds(120))
    #expect(fired.value == 0)
  }

  /// The tunnel goes away without closing the socket: the stream sent
  /// `server.connected`, then nothing. It ends as a timeout, which the
  /// stream's owner retries, instead of waiting on a dead read.
  @Test func aStreamStrandedOnADeadRouteEndsAsATimeout() async throws {
    let fixture = WireFixture { _ in .open(status: 200, body: "data: {\"type\":\"server.connected\"}\n\n") }
    defer { fixture.close() }
    // Its first line arrives before the clock moves: silence counts from there.
    try await expectTimeout(fixture, after: EventStreamWatchdog.idleDeadline)
  }

  /// A blackholed address: no headers ever. It gives up at the connect
  /// deadline, not a minute later.
  @Test func aStreamThatNeverAnswersEndsAtTheConnectDeadline() async throws {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    try await expectTimeout(fixture, after: EventStreamWatchdog.connectDeadline)
  }

  private func expectTimeout(_ fixture: WireFixture, after deadline: Duration) async throws {
    let clock = TestClock()
    let outcome = LockIsolated<OpenCodeClientError?>(nil)
    let done = LockIsolated(false)
    let reader = NetworkRetry.$clock.withValue(clock) {
      let events = OpenCodeClient.liveValue.events(fixture.server)
      return Task {
        do {
          for try await _ in events {}
        } catch {
          outcome.setValue(error as? OpenCodeClientError)
        }
        done.setValue(true)
      }
    }
    defer { reader.cancel() }
    // Let the request and its first frame land before time moves.
    for _ in 0..<50 where fixture.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(50))
    await clock.advance(by: deadline - .seconds(1))
    try await Task.sleep(for: .milliseconds(50))
    #expect(!done.value, "Not before the deadline")
    for _ in 0..<40 where !done.value {
      await clock.advance(by: .milliseconds(500))
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(done.value)
    #expect(outcome.value?.transport == .timedOut)
  }
}
