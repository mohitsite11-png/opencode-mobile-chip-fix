import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// How Home's connection rides out a lost server: the address race, the
/// quiet grace before Reconnecting, Offline, and what becoming active or
/// leaving the app does to the event stream.
@MainActor
struct ServerLinkConnectionTests {
  private let server = OpenCodeServer(url: "https://home.example", username: "", password: "")

  /// Adam's phone away from home: "Adams Mini" was saved with its LAN
  /// address first, which drops every packet off the home Wi-Fi. A cold
  /// launch connects through the tailnet address at once, never tries the
  /// stream on the LAN address, never shows Reconnecting or Offline, and
  /// leaves the saved server as it was.
  @Test func aColdLaunchAwayFromHomeConnectsThroughTheTailnetWithoutShowingAnything() async {
    @Shared(.savedServer) var savedServer
    $savedServer.withLock { $0 = ServerLinkTests.saved }
    defer { $savedServer.withLock { $0 = nil } }
    let clock = TestClock()
    let lanCancelled = LockIsolated(false)
    let streamed = LockIsolated<[String]>([])
    let tailnet = ServerLinkTests.saved.at(url: ServerLinkTests.tailnet)
    var state = HomeConnectionFeature.State(server: ServerLinkTests.saved)
    state.connectionStatus = .reconnecting
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.serverLink = .live(ServerLinkStore(health: ServerLinkTests.awayFromHome(lanCancelled: lanCancelled)))
      $0.openCodeClient.events = { target in
        streamed.withValue { $0.append(target.url) }
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        return pair.stream
      }
    }

    await store.send(.task) {
      $0.isStreaming = true
      $0.isRecovering = true
    }
    #expect(store.state.displayedStatus == .connected, "Quiet while it looks")
    await store.receive(.serverConnected(tailnet), timeout: .seconds(2)) {
      $0.server = tailnet
      $0.hasConnected = true
      $0.isEventStreamLive = true
      $0.isRecovering = false
    }
    #expect(streamed.value == [ServerLinkTests.tailnet])
    #expect(lanCancelled.value)
    #expect(store.state.displayedStatus == .connected)
    // Well past both graces: nothing was left running to flip it.
    await clock.advance(by: .seconds(60))
    #expect(!store.state.showsRecovery)
    #expect(savedServer == ServerLinkTests.saved, "The saved address order is untouched")
    await store.skipInFlightEffects()
  }

  /// Each way the route can have changed forgets the address in use before
  /// the stream races again, so requests meanwhile race too.
  @Test(arguments: [
    HomeConnectionFeature.Action.networkRerouted,
    HomeConnectionFeature.Action.retryConnectionTapped,
    HomeConnectionFeature.Action.sceneBecameActive,
  ])
  func aChangedRouteForgetsTheAddressInUse(_ action: HomeConnectionFeature.Action) async {
    let order = LockIsolated<[String]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isInBackground = action == .sceneBecameActive
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.serverLink.invalidate = { _, failing in order.withValue { $0.append("forget \(failing ?? "any")") } }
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
    #expect(order.value == ["forget any", "stream"])
    await store.skipInFlightEffects()
  }

  @Test func aDroppedStreamForgetsTheAddressItWasOn() async {
    let forgotten = LockIsolated<[String?]>([])
    let live = LockIsolated<AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation?>(nil)
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.serverLink.invalidate = { _, failing in forgotten.withValue { $0.append(failing) } }
      $0.openCodeClient.events = { _ in
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        live.setValue(pair.continuation)
        return pair.stream
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    await store.receive(\.serverConnected)
    live.value?.finish(throwing: URLError(.networkConnectionLost))
    await store.receive(\.connectionLost)
    #expect(forgotten.value == [server.url])
    await store.skipInFlightEffects()
  }

  /// A reroute while the app holds its stream in the background doesn't
  /// reconnect there: becoming active does.
  @Test func aRerouteInTheBackgroundStopsTheStream() async {
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isEventStreamLive = true
    state.isInBackground = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.openCodeClient.events = { _ in
        Issue.record("No stream in the background")
        return AsyncThrowingStream { $0.finish() }
      }
    }
    await store.send(.networkRerouted) { $0.isEventStreamLive = false }
    await store.finish()
  }

  /// Back to a server shown Offline: a live stream ends Offline at once, so
  /// one failed snapshot can't leave it stuck there.
  @Test func aLiveStreamEndsOffline() async {
    var state = HomeConnectionFeature.State(server: server)
    state.connectionStatus = .disconnected
    let store = TestStore(initialState: state) { HomeConnectionFeature() }
    await store.send(.serverConnected(server)) {
      $0.connectionStatus = .reconnecting
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    #expect(store.state.displayedStatus == .connected)
  }

  @Test func withNoNetworkPathOfflineComesSooner() async {
    let clock = TestClock()
    var state = HomeConnectionFeature.State(server: server)
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(Date(timeIntervalSince1970: 100))
      $0.networkPath.isOffline = { true }
    }
    await store.send(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.isEventStreamLive = false
      $0.lastKnownActivityDeadline = Date(timeIntervalSince1970: 100).addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    #expect(store.state.displayedStatus == .connected)
    await clock.advance(by: .seconds(2.5))
    await store.receive(.reconnectingGraceElapsed) { $0.showsRecovery = true }
    #expect(store.state.displayedStatus == .reconnecting)
    await clock.advance(by: .seconds(1.5))
    await store.receive(.offlineGraceElapsed(pathDown: true)) {
      $0.connectionStatus = .disconnected
      $0.isRecovering = false
      $0.showsRecovery = false
      $0.recoveryFailures = 0
    }
    await clock.advance(by: .seconds(HomeFeature.lastKnownActivityLifetime))
    await store.receive(.lastKnownActivityExpired) { $0.lastKnownActivityDeadline = nil }
    await store.finish()
  }

  @Test func aRejectedSignInIsShownAtOnce() async {
    var state = HomeConnectionFeature.State(server: server)
    state.connectionStatus = .reconnecting
    state.isRecovering = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() }
    let rejected = OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401)
    await store.send(.eventStreamFailed(rejected)) {
      $0.connectionStatus = .disconnected
      $0.connectionErrorMessage = rejected.message
      $0.credentialsRejected = true
      $0.isRecovering = false
    }
  }

  /// Pulling down Control Center or a system alert makes the scene briefly
  /// inactive. Coming back leaves a healthy stream alone.
  @Test func becomingActiveAfterABriefInterruptionLeavesALiveStreamAlone() async {
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.serverLink.streamSilence = { _ in .seconds(5) }
      $0.openCodeClient.events = { _ in
        Issue.record("A healthy stream must not be restarted")
        return AsyncThrowingStream { $0.finish() }
      }
    }
    await store.send(.sceneBecameActive)
    await store.finish()
  }

  @Test(arguments: [false, true])
  func becomingActiveAfterTheBackgroundOrALongSilenceResyncs(silent: Bool) async {
    let subscriptions = LockIsolated(0)
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isEventStreamLive = true
    state.hasConnected = true
    state.isInBackground = !silent
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.serverLink.streamSilence = { _ in silent ? HomeConnectionFeature.foregroundSilence : .seconds(1) }
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        return pair.stream
      }
    }
    await store.send(.sceneBecameActive) {
      $0.isInBackground = false
      $0.isEventStreamLive = false
    }
    await store.receive(.serverConnected(server)) { $0.isEventStreamLive = true }
    #expect(subscriptions.value == 1)
    await store.skipInFlightEffects()
  }

  @Test func becomingActiveWhileOfflineStartsAQuietReconnect() async {
    let clock = TestClock()
    var state = HomeConnectionFeature.State(server: server)
    state.connectionStatus = .disconnected
    state.isInBackground = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await store.send(.sceneBecameActive) {
      $0.isInBackground = false
      $0.connectionStatus = .reconnecting
      $0.isRecovering = true
    }
    #expect(store.state.displayedStatus == .connected, "The old failure doesn't greet the return")
    await clock.advance(by: .seconds(2.5))
    await store.receive(.reconnectingGraceElapsed) { $0.showsRecovery = true }
    await clock.advance(by: .seconds(9.5))
    await store.receive(.offlineGraceElapsed(pathDown: false)) { $0.offlineGraceElapsed = true }
    await store.finish()
  }

  /// The stream drops while the app holds it open in the background (the
  /// phone was locked leaving Wi-Fi): no reconnect loop runs until the app
  /// is active again.
  @Test func aStreamThatDropsInTheBackgroundIsNotRetriedThere() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 100)
    let subscriptions = LockIsolated(0)
    let live = LockIsolated<AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation?>(nil)
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(now)
      $0.backgroundTime.hold = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        live.setValue(pair.continuation)
        return pair.stream
      }
    }
    await store.send(.networkRerouted)
    await store.receive(.serverConnected(server)) {
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    await store.send(.sceneEnteredBackground) { $0.isInBackground = true }
    live.value?.finish(throwing: URLError(.networkConnectionLost))
    await store.receive(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.isEventStreamLive = false
      $0.lastKnownActivityDeadline = now.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
    }
    await clock.advance(by: .seconds(60))
    #expect(subscriptions.value == 1, "No background reconnect loop")
    #expect(!store.state.isRecovering)
    await clock.advance(by: .seconds(HomeFeature.lastKnownActivityLifetime))
    await store.receive(.lastKnownActivityExpired) { $0.lastKnownActivityDeadline = nil }
    await store.finish()
  }

  /// A server down for minutes is asked less and less often (five minutes
  /// at most), but a changed route wakes the wait and starts the backoff over.
  @Test func aLongOutageBacksOffAndARerouteStartsItOver() async {
    let clock = TestClock()
    let subscriptions = LockIsolated(0)
    let listeners = LockIsolated<[AsyncStream<Void>.Continuation]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.connectionStatus = .disconnected
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.events = { _ in
        subscriptions.withValue { $0 += 1 }
        return AsyncThrowingStream { $0.finish(throwing: URLError(.cannotConnectToHost)) }
      }
      $0.networkPath.reroutes = {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        listeners.withValue { $0.append(continuation) }
        return stream
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.retryConnectionTapped)
    // Ten minutes of failures: the waits ramp past the fast window.
    for _ in 0..<600 {
      await clock.advance(by: .seconds(1))
    }
    let afterTenMinutes = subscriptions.value
    #expect(afterTenMinutes < 30, "Not every 1–2 s for ten minutes")
    #expect(afterTenMinutes > 5)
    // The longest wait is five minutes: well within the next six, one more try.
    for _ in 0..<360 { await clock.advance(by: .seconds(1)) }
    #expect(subscriptions.value > afterTenMinutes)
    let beforeReroute = subscriptions.value
    for listener in listeners.value { listener.yield() }
    for _ in 0..<100 where subscriptions.value == beforeReroute { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(subscriptions.value == beforeReroute + 1, "A reroute tries again at once")
    // And the backoff started over: the next try is within two seconds.
    await clock.advance(by: .seconds(2))
    #expect(subscriptions.value >= beforeReroute + 2)
    for listener in listeners.value { listener.finish() }
    await store.skipInFlightEffects()
  }

  // MARK: Home recovery

  @Test
  func retryReplacesCachedHomeWithAuthoritativeSnapshotAndReconnects() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "secret")
    let oldSession = OpenCodeSession(
      id: "ses_old", title: "Old work", projectID: "proj_old", directory: "/old",
      updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    let latest = OpenCodeSession(
      id: "ses_latest", title: "Latest work", projectID: "proj_latest", directory: "/latest",
      updatedAt: Date(timeIntervalSince1970: 2_000)
    )
    let refreshed = OpenCodeHomeSnapshot(
      projects: [.init(id: "proj_latest", name: "Latest", directory: "/latest")],
      sessions: [latest], activeSessionIDs: [latest.id]
    )
    var state = HomeFeature.State(
      server: server, snapshot: .init(
        projects: [.init(id: "proj_old", name: "Old", directory: "/old")],
        sessions: [oldSession], activeSessionIDs: []
      )
    )
    state.connectionStatus = .disconnected
    state.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    state.transcriptCache[latest.id] = [.userText(id: "m1", text: "cached")]
    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.homeSnapshot = { requestedServer in
        #expect(requestedServer == server)
        return refreshed
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }

    await store.send(.retryConnectionTapped) {
      $0.connectionStatus = .reconnecting
      $0.connection.showsRecovery = true
      $0.connection.isRecovering = true
    }
    #expect(store.state.sessions == [oldSession])
    await clock.advance(by: .milliseconds(250))
    await store.receive(.snapshotRefreshed(refreshed)) {
      $0.connection.showsRecovery = false
      $0.connection.isRecovering = false
      let key = $0.sessionKey(latest.id)
      $0.noticeReadiness = .listed
      $0.projects = refreshed.projects
      $0.sessions = [latest]
      $0.activeSessionIDs = [latest.id]
      $0.sessionDetail?.projects = refreshed.projects
      $0.connectionStatus = .connected
      $0.$sessionReadDates.withLock { $0[key] = latest.updatedAt }
      $0.$initializedInboxServerIDs.withLock { $0 = [server.persistenceID] }
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = .init(serverID: server.persistenceID, snapshot: refreshed, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
    await store.receive(.sessionDetail(.presented(.requestsConnectionChanged(true))))  // the draft hears it's back
    await clock.advance(by: .milliseconds(150))
    await store.receive(.attentionRefreshed([])) {
      $0.noticeReadiness = .settled
    }
    #expect(store.state.isConnected)
    #expect(store.state.sessions.filter(store.state.isUnread).isEmpty)
    #expect(store.state.cachedHomeSnapshot == CachedHomeSnapshot(
      serverID: server.persistenceID, snapshot: refreshed, capturedAt: Date(timeIntervalSince1970: 0)
    ))
    await store.finish()
  }

  @Test
  func lostConnectionAndFailedRetryRetainCachedSessions() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "secret")
    let session = OpenCodeSession(
      id: "ses_cached", title: "Cached work", projectID: "proj_cached", directory: "/work",
      updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    let snapshot = OpenCodeHomeSnapshot(
      projects: [.init(id: "proj_cached", name: "Work", directory: "/work")],
      sessions: [session], activeSessionIDs: [session.id]
    )
    let lostAt = Date(timeIntervalSince1970: 5_000)
    var state = HomeFeature.State(server: server, snapshot: snapshot)
    state.persistSnapshot(at: lostAt)
    let cache = state.cachedHomeSnapshot
    let items: [OpenCodeTranscriptItem] = [.userText(id: "m_cached", text: "Cached message")]
    state.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: items)
    state.sessionDetail?.draft = "Unsent draft"
    state.hasConnected = true
    var detail = state.sessionDetail
    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(lostAt)
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }

    await store.send(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.lastKnownActivityDeadline = lostAt.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
      $0.connection.isRecovering = true
      $0.connection.recoveryFailures = 1
    }
    await store.receive(.sessionDetail(.presented(.requestsConnectionChanged(false)))) {
      $0.sessionDetail?.requestsConnectionIsAvailable = false
      $0.sessionDetail?.requestFailureAwaitingReconnect = true
    }
    detail?.requestsConnectionIsAvailable = false
    detail?.requestFailureAwaitingReconnect = true
    #expect(store.state.sessions == [session])
    #expect(store.state.indicator(for: session) == .running, "Reconnecting keeps the last-known state on screen")
    await clock.advance(by: .seconds(2.5))
    await store.receive(.reconnectingGraceElapsed) { $0.connection.showsRecovery = true }
    await clock.advance(by: .seconds(9.5))
    // One failure in all: past the grace, but not yet an outage.
    await store.receive(.offlineGraceElapsed(pathDown: false)) { $0.connection.offlineGraceElapsed = true }
    // Not forever: two minutes after the stream was live, it's no longer trusted.
    await clock.advance(by: .seconds(107))
    #expect(store.state.indicator(for: session) == .running)
    await clock.advance(by: .seconds(1))
    await store.receive(.lastKnownActivityExpired) {
      $0.lastKnownActivityDeadline = nil
    }
    #expect(store.state.indicator(for: session) == .none)
    await store.send(.retryConnectionTapped) {
      $0.connection.offlineGraceElapsed = false
      $0.connection.recoveryFailures = 0
    }
    await clock.advance(by: .milliseconds(250))
    await store.receive(.snapshotFailed) { $0.connection.recoveryFailures = 1 }
    await store.receive(.sessionDetail(.presented(.requestsConnectionChanged(false))))
    await clock.advance(by: .seconds(12))
    await store.receive(.offlineGraceElapsed(pathDown: false)) { $0.connection.offlineGraceElapsed = true }
    #expect(!store.state.isConnected)
    #expect(store.state.projects == snapshot.projects)
    #expect(store.state.sessions == snapshot.sessions)
    #expect(store.state.cachedHomeSnapshot == cache)
    #expect(store.state.sessionDetail == detail)
    #expect(store.state.initializedInboxServerIDs.isEmpty)
    await store.finish()
  }


  // MARK: Connecting picks the address, keeps the saved order

  @Test
  func connectFallsBackToAnAlternateAddressAndAdoptsIt() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    var initialState = AppFeature.State()
    initialState.serverURL = "https://box.ts.net:4096"
    initialState.alternateURLs = ["http://192.168.1.20:4096"]
    initialState.password = "pw"

    let store = TestStore(initialState: initialState) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        // Away from the tailnet, only the LAN address answers.
        guard server.url == "http://192.168.1.20:4096" else {
          throw OpenCodeClientError(message: "Offline")
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in snapshot }
    }
    store.exhaustivity = .off

    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)

    // The LAN address is used now; the server stays saved as entered.
    #expect(store.state.connection == .loadingHome(store.state.server.at(url: "http://192.168.1.20:4096")))
    #expect(store.state.serverURL == "https://box.ts.net:4096")
    #expect(store.state.alternateURLs == ["http://192.168.1.20:4096"])
    #expect(store.state.savedServer?.url == "https://box.ts.net:4096")
  }

  @Test
  func savedServerKeepsOneEntryWhicheverAddressWins() async {
    let tailnet = OpenCodeServer(
      url: "https://box.ts.net:4096", username: "opencode", password: "pw",
      alternateURLs: ["http://192.168.1.20:4096"]
    )
    let lan = tailnet.at(url: "http://192.168.1.20:4096")
    var initialState = AppFeature.State()
    initialState.load(tailnet)
    initialState.$savedServers.withLock { $0 = [tailnet] }
    let store = TestStore(initialState: initialState) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        guard server.url == lan.url else { throw OpenCodeClientError(message: "Offline") }
      }
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
    }
    store.exhaustivity = .off

    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    #expect(store.state.connection == .loadingHome(lan))
    #expect(store.state.savedServers == [tailnet])
    await store.receive(\.homeResponse)

    // Removing the entry by any of its addresses forgets the server.
    await store.send(.serverDeleted(tailnet))
    #expect(store.state.savedServers.isEmpty)
    #expect(store.state.savedServer == nil)
    await store.finish()
  }

  @Test
  func connectUsesTheFasterLANWithoutReorderingTheSavedAddresses() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    var initialState = AppFeature.State()
    initialState.serverURL = "http://192.168.1.20:4102"
    initialState.alternateURLs = ["http://100.84.220.87:4102"]
    initialState.password = "pw"

    let store = TestStore(initialState: initialState) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        do {
          try await Task.sleep(
            for: server.url.contains("100.84") ? .milliseconds(100) : .milliseconds(10)
          )
        } catch {
          throw OpenCodeClientError(message: "Cancelled")
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in snapshot }
    }
    store.exhaustivity = .off

    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)

    // Fastest verified answer wins; no route is preferred over another.
    #expect(store.state.connection == .loadingHome(store.state.server))
    #expect(store.state.serverURL == "http://192.168.1.20:4102")
    #expect(store.state.savedServer?.url == "http://192.168.1.20:4102")
    #expect(store.state.alternateURLs == ["http://100.84.220.87:4102"])
  }

  @Test
  func connectUsesTheFastestHealthyAddress() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    var initialState = AppFeature.State()
    initialState.serverURL = "https://slow.example:4096"
    initialState.alternateURLs = ["https://fast.example:4096"]
    initialState.password = "pw"

    let store = TestStore(initialState: initialState) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        do {
          try await Task.sleep(
            for: server.url.contains("slow") ? .milliseconds(250) : .milliseconds(10)
          )
        } catch {
          throw OpenCodeClientError(message: "Cancelled")
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in snapshot }
    }
    store.exhaustivity = .off

    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)

    #expect(store.state.connection == .loadingHome(store.state.server.at(url: "https://fast.example:4096")))
    #expect(store.state.serverURL == "https://slow.example:4096")
    #expect(store.state.alternateURLs == ["https://fast.example:4096"])
    #expect(store.state.savedServer?.url == "https://slow.example:4096")
  }

}
