import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Starting connections over: fresh URLSession pools, reads hung on a dead
/// socket going again, and what triggers it.
nonisolated struct ServerLinkPoolTests {
  /// A store whose clock the test moves.
  private static func store(
    resets: LockIsolated<Int> = .init(0),
    offset: LockIsolated<Duration> = .init(.zero)
  ) -> ServerLinkStore {
    let base = ContinuousClock.now
    return ServerLinkStore(
      health: { _ throws(OpenCodeClientError) in },
      resetPools: { resets.withValue { $0 += 1 } },
      now: { base + offset.value }
    )
  }

  @Test func freshPoolsReplaceTheOldOnes() {
    let pools = RotatingPools()
    let before = pools.current
    pools.reset()
    let after = pools.current
    #expect(before.request !== after.request)
    #expect(before.measuredRequest !== after.measuredRequest)
    #expect(before.eventStream !== after.eventStream)
    #expect(after.request !== URLSession.shared)
    #expect(after.request.configuration.httpMaximumConnectionsPerHost == RotatingPools.connectionsPerHost)
  }

  @Test func aResetForgetsAddressesBumpsTheEpochAndCoalescesABurst() {
    let resets = LockIsolated(0)
    let offset = LockIsolated<Duration>(.zero)
    let store = Self.store(resets: resets, offset: offset)
    store.adopt(ServerLinkTests.saved.at(url: ServerLinkTests.tailnet))
    store.reset(.reroute)
    #expect(resets.value == 1)
    #expect(store.epoch == ServerLinkEpoch(pools: 1, changes: 1))
    #expect(store.resolve(ServerLinkTests.saved).url == ServerLinkTests.lan, "Raced again, not assumed")
    // Every window reroutes at once: one reset.
    store.reset(.reroute)
    #expect(resets.value == 1)
    offset.setValue(.seconds(2))
    store.reset(.retry)
    #expect(resets.value == 2)
  }

  @Test func onlyALongTripToTheBackgroundResets() {
    let resets = LockIsolated(0)
    let offset = LockIsolated<Duration>(.zero)
    let store = Self.store(resets: resets, offset: offset)
    store.note(.background)
    offset.setValue(.seconds(5))
    store.note(.active)
    store.reset(.foreground)
    #expect(resets.value == 0, "A quick look at another app keeps the pools")
    store.note(.background)
    offset.setValue(.seconds(5) + ServerLinkStore.longBackground)
    store.note(.active)
    store.reset(.foreground)
    #expect(resets.value == 1)
    offset.setValue(.seconds(60))
    store.reset(.foreground)
    #expect(resets.value == 1, "Each return counts once")
  }

  @Test func twoTimeoutsInARowResetPoolsThatHadAnswered() {
    let resets = LockIsolated(0)
    let offset = LockIsolated<Duration>(.zero)
    let store = Self.store(resets: resets, offset: offset)
    store.noteTimeout()
    store.noteTimeout()
    #expect(resets.value == 0, "Nothing has answered on these pools: the host is away, not the pools wedged")
    store.noteAnswer()
    store.noteTimeout()
    #expect(resets.value == 0)
    store.noteTimeout()
    #expect(resets.value == 1)
    // Fresh pools that haven't answered yet don't reset again and again.
    offset.setValue(.seconds(5))
    store.noteTimeout()
    store.noteTimeout()
    store.noteTimeout()
    #expect(resets.value == 1)
  }

  @Test func aTimeoutInBetweenAnswersStartsTheCountOver() {
    let resets = LockIsolated(0)
    let store = Self.store(resets: resets)
    store.noteAnswer()
    store.noteTimeout()
    store.noteAnswer()
    store.noteTimeout()
    #expect(resets.value == 0)
  }

  /// The scene can become active before the app's own activation is
  /// observed: the trip away still counts.
  @Test func aReturnCountsEvenBeforeTheAppsActivationArrives() {
    let resets = LockIsolated(0)
    let offset = LockIsolated<Duration>(.zero)
    let center = NotificationCenter()
    let store = Self.store(resets: resets, offset: offset)
    store.followAppPhases(center)
    center.post(name: .init("UIApplicationDidEnterBackgroundNotification"), object: nil)
    offset.setValue(ServerLinkStore.longBackground + .seconds(1))
    store.reset(.foreground)
    #expect(resets.value == 1, "Observed where posted, and measured from leaving")
    center.post(name: .init("UIApplicationDidBecomeActiveNotification"), object: nil)
    offset.setValue(ServerLinkStore.longBackground * 3)
    store.reset(.foreground)
    #expect(resets.value == 1, "That return was already counted")
  }

  @Test func aReturnAfterTheAppsActivationCountsToo() {
    let resets = LockIsolated(0)
    let offset = LockIsolated<Duration>(.zero)
    let center = NotificationCenter()
    let store = Self.store(resets: resets, offset: offset)
    store.followAppPhases(center)
    center.post(name: .init("UIApplicationDidEnterBackgroundNotification"), object: nil)
    offset.setValue(ServerLinkStore.longBackground)
    center.post(name: .init("UIApplicationDidBecomeActiveNotification"), object: nil)
    store.reset(.foreground)
    #expect(resets.value == 1)
  }

  @Test func aMoveToAnotherAddressWakesWaitersButTheSameAddressDoesNot() async {
    let store = Self.store()
    let saved = ServerLinkTests.saved
    store.adopt(saved)
    #expect(store.epoch.changes == 0)
    store.adopt(saved)
    #expect(store.epoch.changes == 0)
    let woke = LockIsolated(false)
    let waiter = Task {
      await store.changed(since: 0)
      woke.setValue(true)
    }
    try? await Task.sleep(for: .milliseconds(50))
    #expect(!woke.value)
    store.adopt(saved.at(url: ServerLinkTests.tailnet))
    await waiter.value
    #expect(woke.value)
    #expect(store.epoch == ServerLinkEpoch(pools: 0, changes: 1))
  }

  /// A call's log reads the app's one path monitor, tunnel included.
  @Test func aCallLogNamesTheNetworkFromTheSharedPath() {
    typealias Snapshot = NetworkPathMonitor.Snapshot
    let wifi = Snapshot.Interface(type: "wifi", name: "en0")
    let tunnel = Snapshot.Interface(type: "other", name: "utun4")
    #expect(VoiceCallLogRecorder.describe(Snapshot(status: .satisfied, interfaces: [wifi])) == "Wi-Fi")
    #expect(VoiceCallLogRecorder.describe(Snapshot(status: .satisfied, interfaces: [wifi, tunnel])) == "Wi-Fi · VPN")
    #expect(VoiceCallLogRecorder.describe(Snapshot(
      status: .satisfied, interfaces: [.init(type: "cellular", name: "pdp_ip0")], isExpensive: true, isConstrained: true
    )) == "cellular · expensive · Low Data Mode")
    #expect(VoiceCallLogRecorder.describe(Snapshot(status: .requiresConnection, interfaces: [])) == "waiting for a connection")
    #expect(VoiceCallLogRecorder.describe(Snapshot(status: .unsatisfied, interfaces: [])) == "no connection")
  }

  // MARK: Interrupting reads

  /// A read stuck on a socket the phone moved away from goes again on the
  /// fresh pools at once instead of waiting out its timeout.
  @Test func aHungReadGoesAgainWhenTheConnectionsReset() async throws {
    let attempts = LockIsolated(0)
    let fixture = WireFixture { _ in
      attempts.withValue { $0 += 1; return $0 } == 1 ? .silent : .json(status: 200, body: #"{"data":[]}"#)
    }
    defer { fixture.close() }
    let store = Self.store()
    let started = ContinuousClock.now
    let read = Task {
      try await withDependencies { $0.serverLink = .live(store) } operation: {
        try await NetworkRetry.$policy.withValue(.request) {
          try await NetworkRetry.$environment.withValue(.online(unit: 0)) {
            let _: OpenCodeClient.DataPayload<[String]> = try await OpenCodeClient.request(path: "/api/session", server: fixture.server)
          }
        }
      }
    }
    for _ in 0..<100 where attempts.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(50))
    store.reset(.reroute)
    try await read.value
    #expect(attempts.value == 2)
    #expect(ContinuousClock.now - started < .seconds(5), "Not the 10 s request timeout")
  }

  /// A GET that spends something (a pairing code) or a probe of one address
  /// isn't cut off either.
  @Test(arguments: [false, true])
  func anUnsafeGetOrAProbeIsNotInterrupted(probe: Bool) async throws {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    let store = Self.store()
    let finished = LockIsolated(false)
    let read = Task {
      _ = try? await withDependencies { $0.serverLink = .live(store) } operation: {
        try await NetworkRetry.$policy.withValue(.once) {
          try await OpenCodeClient.perform(
            path: "/auth/connect/code", idempotency: probe ? .idempotent : .unsafe,
            isConnectionProbe: probe, server: fixture.server
          )
        }
      }
      finished.setValue(true)
    }
    for _ in 0..<100 where fixture.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    store.reset(.retry)
    try await Task.sleep(for: .milliseconds(300))
    #expect(!finished.value, "Still waiting for its answer")
    read.cancel()
    _ = await read.value
    #expect(fixture.requests.count == 1)
  }

  /// A change that lands before the read is sent (while its address was
  /// being found) still sends it again.
  @Test func aChangeBeforeTheReadStartsCountsToo() async throws {
    let store = Self.store()
    let link = ServerLinkClient.live(store)
    let before = store.epoch
    store.reset(.reroute)
    let started = ContinuousClock.now
    await #expect(throws: (any Error).self) {
      try await OpenCodeClient.untilLinkChanges(since: before, server: ServerLinkTests.saved, link: link) {
        try await Task.sleep(for: .seconds(30))
      }
    }
    #expect(ContinuousClock.now - started < .seconds(2))
  }

  /// Timeouts from probes don't count toward a reset; a read's do.
  @Test func probeTimeoutsDontResetThePools() async throws {
    let fixture = WireFixture { _ in .failure(.timedOut) }
    defer { fixture.close() }
    let resets = LockIsolated(0)
    let store = Self.store(resets: resets)
    store.noteAnswer()
    try await withDependencies { $0.serverLink = .live(store) } operation: {
      try await NetworkRetry.$policy.withValue(.once) {
        try await NetworkRetry.$environment.withValue(.online()) {
          for probe in [true, true, false, false] {
            _ = try? await OpenCodeClient.perform(path: "/api/info", isConnectionProbe: probe, server: fixture.server)
            if probe { #expect(resets.value == 0) }
          }
        }
      }
    }
    #expect(resets.value == 1)
  }

  /// A reset ends the event stream on the retired pools, as a retryable
  /// interruption: the socket under it may be the wedged one.
  @Test func aResetEndsTheEventStream() async throws {
    let fixture = WireFixture { _ in .open(status: 200, body: "data: {\"type\":\"server.connected\"}\n\n") }
    defer { fixture.close() }
    let store = Self.store()
    let outcome = LockIsolated<OpenCodeClientError?>(nil)
    let connected = LockIsolated(false)
    let reader = withDependencies { $0.serverLink = .live(store) } operation: {
      let events = OpenCodeClient.liveValue.events(fixture.server)
      return Task {
        do {
          for try await event in events where event == .connected { connected.setValue(true) }
        } catch {
          outcome.setValue(error as? OpenCodeClientError)
        }
      }
    }
    for _ in 0..<200 where !connected.value { try await Task.sleep(for: .milliseconds(10)) }
    #expect(connected.value)
    store.reset(.timeouts)
    for _ in 0..<200 where outcome.value == nil { try await Task.sleep(for: .milliseconds(10)) }
    reader.cancel()
    #expect(outcome.value?.transport == .interrupted)
  }

  /// A send isn't cut off: whether it acted would be unknown.
  @Test func aPostInFlightIsNotInterrupted() async throws {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    let store = Self.store()
    let finished = LockIsolated(false)
    let send = Task {
      _ = try? await withDependencies { $0.serverLink = .live(store) } operation: {
        try await NetworkRetry.$policy.withValue(.once) {
          try await OpenCodeClient.perform(path: "/api/session", method: "POST", body: Data("{}".utf8), server: fixture.server)
        }
      }
      finished.setValue(true)
    }
    for _ in 0..<100 where fixture.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    store.reset(.retry)
    try await Task.sleep(for: .milliseconds(300))
    #expect(!finished.value, "Still waiting for its answer")
    send.cancel()
    _ = await send.value
    #expect(fixture.requests.count == 1)
  }
}

/// Home starts connections over before the stream (and its address race)
/// opens a new one.
@MainActor
struct ServerLinkResetTriggerTests {
  private let server = OpenCodeServer(url: "https://home.example", username: "", password: "")

  /// A reroute in the background (a call going on) doesn't reconnect the
  /// stream there, but what runs meanwhile gets fresh pools and races again.
  @Test func aRerouteInTheBackgroundStillStartsConnectionsOver() async {
    let calls = LockIsolated<[String]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isEventStreamLive = true
    state.isInBackground = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.serverLink.resetConnections = { reason in calls.withValue { $0.append("reset \(reason.rawValue)") } }
      $0.serverLink.invalidate = { _, failing in calls.withValue { $0.append("forget \(failing ?? "any")") } }
      $0.openCodeClient.events = { _ in
        Issue.record("No stream in the background")
        return AsyncThrowingStream { $0.finish() }
      }
    }
    await store.send(.networkRerouted) { $0.isEventStreamLive = false }
    await store.finish()
    #expect(calls.value == ["reset reroute", "forget any"])
  }

  @Test(arguments: [
    (HomeConnectionFeature.Action.networkRerouted, ServerLinkReset.reroute),
    (HomeConnectionFeature.Action.retryConnectionTapped, ServerLinkReset.retry),
    (HomeConnectionFeature.Action.sceneBecameActive, ServerLinkReset.foreground),
  ])
  func eachTriggerResetsBeforeTheStreamReconnects(_ action: HomeConnectionFeature.Action, _ reason: ServerLinkReset) async {
    let order = LockIsolated<[String]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isInBackground = action == .sceneBecameActive
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.serverLink.resetConnections = { received in order.withValue { $0.append("reset \(received.rawValue)") } }
      $0.openCodeClient.events = { _ in
        order.withValue { $0.append("stream") }
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        return pair.stream
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(action)
    await store.receive(\.serverConnected)
    #expect(order.value == ["reset \(reason.rawValue)", "stream"])
    await store.skipInFlightEffects()
  }
}
