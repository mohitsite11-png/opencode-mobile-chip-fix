import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct AppFeatureTests {

  @Test
  func notificationForRemovedServerDoesNotConnect() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    await store.send(.notificationOpened(.init(serverKey: "removed", sessionID: "ses_missing"))) {
      $0.notificationError = "This server is no longer saved on this iPhone. Connect to it again to open the session."
    }
    #expect(store.state.home == nil)
    await store.finish()
  }

  @Test
  func notificationOpensCachedSessionWithoutRebuildingAReconnectingHome() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "opencode", password: "test")
    let target = OpenCodeSession(id: "ses_cached", title: "Cached", projectID: "project", directory: "/work", updatedAt: .now)
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [target], activeSessionIDs: []))
    state.home?.connectionStatus = .reconnecting
    state.home?.transcriptCache[target.id] = []
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in
        Issue.record("A listed session must open without a server round trip")
        throw OpenCodeClientError(message: "unreachable")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.notificationOpened(.init(serverKey: server.persistenceID, sessionID: target.id)))
    await store.receive(.home(.sessionTapped(target.id)))
    #expect(store.state.home?.connectionStatus == .reconnecting)
    #expect(store.state.home?.sessionDetail?.session == target)
    #expect(store.state.pendingNotification == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func notificationLoadsSessionOutsideTheRecentList() async {
    let server = OpenCodeServer(url: "https://saved.example", username: "opencode", password: "test")
    let target = OpenCodeSession(id: "ses_old", title: "Older session", projectID: "project", directory: "/work", updatedAt: .init(timeIntervalSince1970: 100))
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [server] }
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.getSession = { requestedServer, sessionID in
        #expect(requestedServer == server)
        #expect(sessionID == target.id)
        return target
      }
      $0.openCodeClient.transcript = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
    }
    defer { state.$savedServers.withLock { $0 = [] } }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.notificationOpened(.init(serverKey: server.persistenceID, sessionID: target.id)))
    await store.receive(\.notificationSessionLoaded)
    await store.receive(.home(.sessionTapped(target.id)))
    await store.receive(.home(.sessionNavigationReady(target.id)))
    #expect(store.state.home?.sessionDetail?.session == target)
    #expect(store.state.pendingNotification == nil)
    #expect(store.state.notificationError == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func abandonedOrMalformedNotificationsOpenNothing() async {
    let target = OpenCodeSession(id: "ses_old", title: "Old", projectID: "project", directory: "/work", updatedAt: .distantPast)
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    await store.send(.notificationSessionLoaded(.init(serverKey: "old-server", sessionID: target.id), .success(target)))
    await store.send(.notificationOpened(.init(serverKey: "old-server", sessionID: "ses_/../../config")))
    #expect(store.state.home == nil)
    await store.finish()
  }
  @Test
  func connectsToServer() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let server = OpenCodeServer(
      url: "http://127.0.0.1:4096",
      username: "opencode",
      password: developmentPassword
    )
    var initialState = AppFeature.State()
    initialState.serverURL = server.url
    let (store, continuation) = gatedHomeStore(initialState: initialState)

    await store.send(.connectButtonTapped) {
      $0.manualEntryDraft = server
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: server)
    }
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(server)
      $0.$savedServer.withLock { $0 = server }
      $0.$savedServers.withLock { $0 = [server] }
    }
    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.manualEntryDraft = nil
      $0.home = HomeFeature.State(
        server: server,
        snapshot: snapshot
      )
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = .init(serverID: server.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
  }

  @Test
  func connectionProgressRemainsVisibleUntilHomeArrives() async {
    let server = OpenCodeServer(url: "https://slow-home.example", username: "alice", password: "a")
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let (store, continuation) = gatedHomeStore()
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverTapped(server))
    await store.receive(\.healthResponse)
    #expect(store.state.home == nil)
    // A healthy server is not a loaded home. The picker must still show work.
    #expect(store.state.connectingServerID == server.id)

    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse)
    #expect(store.state.home == HomeFeature.State(server: server, snapshot: snapshot))
    #expect(store.state.connectingServerID == nil)
    await store.finish()
  }

  @Test
  func autoConnectsToSavedServerOnLaunch() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let saved = OpenCodeServer(url: "http://saved.example:4096", username: "kit", password: "secret")
    let initialState = AppFeature.State()
    initialState.$savedServer.withLock { $0 = saved }
    let (store, continuation) = gatedHomeStore(initialState: initialState)

    await store.send(.task) {
      $0.serverURL = saved.url
      $0.username = saved.username
      $0.password = saved.password
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: saved)
    }
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(saved)
      $0.$savedServers.withLock { $0 = [saved] }
    }
    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.home = HomeFeature.State(server: saved, snapshot: snapshot)
      $0.$cachedHomeSnapshots.withLock {
        $0[saved.persistenceID] = .init(serverID: saved.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
  }

  @Test
  func restoresCachedHomeBeforeLaunchTaskWithoutProbing() async {
    let saved = OpenCodeServer(
      url: "https://saved.example", username: "kit", password: "secret",
      alternateURLs: ["http://192.168.1.20:4096"]
    )
    let session = OpenCodeSession(
      id: "ses_cached", title: "Cached work", projectID: "proj_cached",
      directory: "/work", updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    let snapshot = OpenCodeHomeSnapshot(
      projects: [.init(id: "proj_cached", name: "Work", directory: "/work")],
      sessions: [session], activeSessionIDs: [session.id]
    )
    let cache = CachedHomeSnapshot(serverID: saved.persistenceID, snapshot: snapshot)
    let persisted = AppFeature.State()
    persisted.$savedServer.withLock { $0 = saved }
    persisted.$cachedHomeSnapshots.withLock { $0[saved.persistenceID] = cache }

    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    #expect(store.state.server == saved)
    #expect(store.state.home?.projects == snapshot.projects)
    #expect(store.state.home?.sessions == [session])
    #expect(store.state.home?.connectionStatus == .reconnecting)
    #expect(store.state.home?.isConnected == false)
    #expect(store.state.home?.indicator(for: session) == HomeFeature.State.Indicator.none)
    #expect(store.state.home?.initializedInboxServerIDs.isEmpty == true)
    #expect(store.state.cachedHomeSnapshots == [saved.persistenceID: cache])

    // The Home task owns reconnection; App must not replace the restored list
    // with the picker or call unimplemented networking dependencies.
    await store.send(.task)
    #expect(store.state.home?.sessions == [session])
    await store.finish()
  }

  @Test(arguments: [false, true])
  func launchWithoutMatchingCacheShowsEmptyReconnectingHome(hasOtherServerCache: Bool) async {
    let saved = OpenCodeServer(url: "https://saved.example", username: "kit", password: "saved-secret")
    // Same address, different account: identities must not share cached work.
    let other = OpenCodeServer(url: saved.url, username: "another-user", password: "other-secret")
    let otherCache = CachedHomeSnapshot(
      serverID: other.persistenceID, snapshot: .init(
        projects: [.init(id: "other-project", name: "Private work", directory: "/other")],
        sessions: [.init(
          id: "other-session", title: "Other account", projectID: "other-project",
          directory: "/other", updatedAt: Date(timeIntervalSince1970: 1_000)
        )], activeSessionIDs: ["other-session"]
      )
    )
    let persisted = AppFeature.State()
    persisted.$savedServer.withLock { $0 = saved }
    persisted.$cachedHomeSnapshots.withLock { $0 = hasOtherServerCache ? [other.persistenceID: otherCache] : [:] }

    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    #expect(store.state.home?.server == saved)
    #expect(store.state.home?.projects.isEmpty == true)
    #expect(store.state.home?.sessions.isEmpty == true)
    #expect(store.state.home?.activeSessionIDs.isEmpty == true)
    #expect(store.state.home?.connectionStatus == .reconnecting)
    #expect(store.state.cachedHomeSnapshots == (hasOtherServerCache ? [other.persistenceID: otherCache] : [:]))
    await store.send(.task)
    await store.finish()
  }

  @Test
  func encodedHomeCacheDoesNotPersistServerPassword() throws {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "unique-keychain-secret")
    let session = OpenCodeSession(
      id: "ses_cached", title: "Cached work", projectID: "proj_cached",
      directory: "/work", updatedAt: Date(timeIntervalSince1970: 1_000)
    )
    var home = HomeFeature.State(
      server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [])
    )
    home.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    let cache = try #require(home.cachedHomeSnapshot)
    let data = try JSONEncoder().encode(cache)
    let encoded = String(decoding: data, as: UTF8.self)
    #expect(!encoded.contains(server.password))
    #expect(!encoded.contains("\"password\""))
    #expect(try JSONDecoder().decode(CachedHomeSnapshot.self, from: data) == cache)
    #expect(cache.snapshot.sessions == [session])
  }

  @Test
  func homeCacheWrittenByEarlierBuildsStillDecodes() throws {
    let legacy = Data(#"{"serverID":"kit|https://saved.example","version":"1.2.3","snapshot":{"projects":[],"sessions":[],"activeSessionIDs":[]}}"#.utf8)
    let cache = try JSONDecoder().decode(CachedHomeSnapshot.self, from: legacy)
    #expect(cache == CachedHomeSnapshot(
      serverID: "kit|https://saved.example",
      snapshot: .init(projects: [], sessions: [], activeSessionIDs: [])
    ))

    // A session cached before Always Notify has no `alwaysNotify`.
    let beforeAlwaysNotify = Data(#"{"serverID":"kit|https://saved.example","snapshot":{"projects":[],"sessions":[{"id":"ses_1","title":"Release","projectID":"global","directory":"/tmp","updatedAt":800000000,"cost":0.5}],"activeSessionIDs":[]}}"#.utf8)
    let session = try #require(try JSONDecoder().decode(CachedHomeSnapshot.self, from: beforeAlwaysNotify).snapshot.sessions.first)
    #expect(session == OpenCodeSession(
      id: "ses_1", title: "Release", projectID: "global", directory: "/tmp",
      updatedAt: Date(timeIntervalSinceReferenceDate: 800000000), cost: 0.5
    ))
    #expect(!session.alwaysNotify)
  }

  @Test
  func waitsForPairingWithoutSavedServer() async {
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    }

    // Unimplemented network dependencies fail this test if launch probes a server.
    await store.send(.task)
    #expect(!store.state.isEditingServer)
    #expect(store.state.errorMessage == nil)
    await store.finish()

    await store.send(.scanPairingCodeTapped) {
      $0.isScanningPairingCode = true
      $0.connection = .picking
    }
    await store.send(.scannerDismissed) {
      $0.isScanningPairingCode = false
    }
    await store.send(.addServerTapped) {
      $0.isEditingServer = true
      $0.password = ""
    }
    await store.send(.cancelEditingTapped) {
      $0.isEditingServer = false
    }
  }

  @Test
  func reportsConnectionFailure() async {
    func failHealth(_: OpenCodeServer) async throws(OpenCodeClientError) {
      throw OpenCodeClientError(message: "Offline")
    }

    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = failHealth
    }

    await store.send(.connectButtonTapped) {
      $0.manualEntryDraft = $0.server
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: $0.server)
    }
    await store.receive(\.healthResponse) {
      $0.connectionAttempt = nil
      $0.connection = .failed(message: "Offline", context: .init(server: $0.server, phase: .connect, attempt: 1))
    }
  }

  @Test
  func thePickerConnectsAnotherServer() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let laptop = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "a")
    let tailnet = OpenCodeServer(url: "https://box.ts.net:4096", username: "opencode", password: "b")
    var initialState = AppFeature.State()
    initialState.connection = .picking
    initialState.returnServer = laptop
    initialState.$savedServers.withLock { $0 = [laptop, tailnet] }
    let (store, continuation) = gatedHomeStore(initialState: initialState)

    // `.picking` must not auto-reconnect when the view's task re-runs.
    await store.send(.task)

    await store.send(.serverTapped(tailnet)) {
      $0.serverURL = tailnet.url
      $0.username = tailnet.username
      $0.password = tailnet.password
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: tailnet)
    }
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(tailnet)
      $0.$savedServer.withLock { $0 = tailnet }
      $0.$savedServers.withLock { $0 = [tailnet, laptop] }
    }
    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.returnServer = nil
      $0.home = HomeFeature.State(server: tailnet, snapshot: snapshot)
      $0.$cachedHomeSnapshots.withLock {
        $0[tailnet.persistenceID] = .init(serverID: tailnet.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
  }

  @Test
  func v2PairingLinkDecodesOriginAndOneTimeCode() {
    #expect(OpenCodePairingLink.decode("  http://10.0.10.26:4196/auth/connect/Ab3_x-9Q\n")
      == .init(origin: "http://10.0.10.26:4196", code: "Ab3_x-9Q"))
    #expect(OpenCodePairingLink.decode("https://box.example/auth/connect/code")?.origin == "https://box.example")
    #expect(OpenCodePairingLink.decode("http://127.0.0.1:4096/auth/connect/code")?.isLoopback == true)
  }

  @Test(arguments: [
    "ftp://box.example/auth/connect/code",
    "https://box.example/auth/connect/",
    "https://box.example/auth/connect/code/extra",
    "https://box.example/connect/code",
    "https://box.example/auth/connect/code?next=/",
    "https://box.example/auth/connect/code#frag",
    "https://user:pass@box.example/auth/connect/code",
    "https://box.example/auth/connect/co%2Fde",
  ])
  func rejectsMalformedPairingLinks(link: String) {
    #expect(OpenCodePairingLink.decode(link) == nil)
  }

  @Test
  func pairingPayloadListsEveryAddressInOrder() {
    #expect(OpenCodePairingLink.decode(
      #"{"code":"Ab3_x-9Q","urls":["http://192.168.1.10:4096","http://100.64.0.3:4096"]}"#
    ) == .init(
      origin: "http://192.168.1.10:4096",
      code: "Ab3_x-9Q",
      alternateOrigins: ["http://100.64.0.3:4096"]
    ))
    let duplicated = OpenCodePairingLink.decode(
      #"{"code":"abc","urls":["HTTP://192.168.1.10:4096","https://box.example","http://192.168.1.10:4096/"]}"#
    )
    #expect(duplicated?.origin == "http://192.168.1.10:4096")
    #expect(duplicated?.candidateOrigins == ["http://192.168.1.10:4096", "https://box.example"])
    #expect(OpenCodePairingLink.decode(#"{"code":"abc","urls":["http://127.0.0.1:4096"]}"#)?.isLoopback == true)
    #expect(OpenCodePairingLink.decode(#"{"code":"abc","urls":["http://127.0.0.1:4096","http://10.0.0.2:4096"]}"#)?.isLoopback == false)
  }

  @Test(arguments: [
    #"{"code":"ab/c","urls":["http://192.168.1.10:4096"]}"#,
    #"{"code":"åbc","urls":["http://192.168.1.10:4096"]}"#,
    #"{"code":"","urls":["http://192.168.1.10:4096"]}"#,
    #"{"code":"abc","urls":[]}"#,
    #"{"code":"abc"}"#,
    #"{"urls":["http://192.168.1.10:4096"]}"#,
    #"{"code":"abc","urls":["ftp://192.168.1.10:4096"]}"#,
    #"{"code":"abc","urls":["http://192.168.1.10:4096","not a url"]}"#,
    #"{"code":"abc","urls":["http://192.168.1.10:4096","https://box.example/api"]}"#,
    #"{"code":"abc","urls":["http://user:pass@192.168.1.10:4096"]}"#,
    #"{"code":"abc","urls":["http://192.168.1.10:4096?x=1"]}"#,
    #"{"code":"abc","urls":"http://192.168.1.10:4096"}"#,
    #"{"code":"abc","urls":["http://192.168.1.10:4096"]"#,
  ])
  func rejectsMalformedPairingPayloads(payload: String) {
    #expect(OpenCodePairingLink.decode(payload) == nil)
  }

  @Test
  func pairingPayloadRedeemsAcrossEveryAddress() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let link = OpenCodePairingLink(
      origin: "http://100.64.0.3:4096", code: "abc", alternateOrigins: ["http://192.168.1.10:4096"]
    )
    // The LAN address redeemed the code even though the tailnet one is listed first.
    let paired = OpenCodeServer(
      url: "http://192.168.1.10:4096", username: "opencode", password: "1790000000.sig",
      alternateURLs: ["http://100.64.0.3:4096"]
    )
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.redeemPairing = { redeemed throws(OpenCodeClientError) in
        #expect(redeemed == link)
        return paired
      }
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        guard server.url == paired.url else { throw OpenCodeClientError(message: "Unreachable") }
      }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in snapshot }
    }
    store.exhaustivity = .off
    await store.send(.pairingCodeScanned(
      #"{"code":"abc","urls":["http://100.64.0.3:4096","http://192.168.1.10:4096"]}"#
    )) {
      $0.connection = .pairing
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(
        id: 1,
        server: OpenCodeServer(
          url: "http://100.64.0.3:4096", username: "opencode", password: "",
          alternateURLs: ["http://192.168.1.10:4096"]
        )
      )
    }
    await store.receive(\.pairingRedeemed) {
      $0.serverURL = paired.url
      $0.password = paired.password
      $0.alternateURLs = paired.alternateURLs
      $0.connection = .connecting
      $0.connectionGeneration = 2
    }
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.$savedServer.withLock { $0 = paired }
    }
  }

  @Test
  func pairingLinkRedeemsATokenThenConnects() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let link = OpenCodePairingLink(origin: "http://10.0.10.26:4196", code: "abc")
    let paired = OpenCodeServer(
      url: link.origin, username: "opencode", password: "1790000000.sig",
      alternateURLs: ["http://100.84.220.87:4196"]
    )
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.redeemPairing = { redeemed throws(OpenCodeClientError) in
        #expect(redeemed == link)
        return paired
      }
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        guard server.url == paired.url else { throw OpenCodeClientError(message: "Unreachable") }
      }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in snapshot }
    }
    store.exhaustivity = .off
    await store.send(.pairingCodeScanned("http://10.0.10.26:4196/auth/connect/abc")) {
      $0.connection = .pairing
      $0.connectionGeneration = 1
    }
    await store.receive(\.pairingRedeemed) {
      $0.serverURL = paired.url
      $0.password = paired.password
      $0.alternateURLs = paired.alternateURLs
      $0.connection = .connecting
      $0.connectionGeneration = 2
    }
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.$savedServer.withLock { $0 = paired }
    }
  }

  @Test
  func aPairingLinkEnteredAsANewServerAddressPairs() async {
    let link = OpenCodePairingLink(origin: "https://opencode.abc123.opentunnel.xyz", code: "abc")
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.redeemPairing = { redeemed throws(OpenCodeClientError) in
        #expect(redeemed == link)
        throw OpenCodeClientError(message: "stop here")
      }
    }
    store.exhaustivity = .off
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(" https://opencode.abc123.opentunnel.xyz/auth/connect/abc\n")))
    await store.send(.connectButtonTapped) {
      $0.serverURL = ""
    }
    await store.receive(\.pairingCodeScanned) {
      $0.isEditingServer = false
      $0.connection = .pairing
    }
  }

  @Test
  func anAddressThatIsNotAPairingLinkStillConnectsAsAnAddress() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
      }
    }
    store.exhaustivity = .off
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("192.168.1.20:4096")))
    await store.send(.connectButtonTapped) {
      $0.isEditingServer = true
      $0.serverURL = "http://192.168.1.20:4096"
      $0.connection = .connecting
    }
    await store.skipInFlightEffects()
  }

  @Test
  func expiredPairingLinkExplainsHowToRetry() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "This pairing code has expired or was already used.", statusCode: 401)
      }
    }
    store.exhaustivity = .off
    await store.send(.pairingCodeScanned("http://10.0.10.26:4196/auth/connect/used"))
    await store.receive(\.pairingRedeemed) {
      $0.connectionAttempt = nil
      $0.connection = .failed(
        message: "This pairing code has expired or was already used.",
        context: .init(
          server: OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: ""),
          phase: .pair, attempt: 1
        )
      )
    }
  }

  @Test
  func loopbackPairingLinkFailsWithoutSpendingTheCode() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    store.exhaustivity = .off
    await store.send(.pairingCodeScanned("http://127.0.0.1:4096/auth/connect/abc")) {
      #expect($0.errorMessage?.contains("only listens on localhost") == true)
      #expect($0.errorMessage?.contains("`") == false)
    }
  }

  @Test
  func credentialFieldFocusOrderAndNamePromptUsesFriendlyName() {
    #expect(CredentialField.name.next == .address)
    #expect(CredentialField.address.next == .username)
    #expect(CredentialField.username.next == .password)
    #expect(CredentialField.password.next == nil)

    var state = AppFeature.State()
    state.serverURL = ""
    #expect(state.credentialNamePrompt == "Optional")
    state.serverURL = "http://my-mac.local:4096"
    #expect(state.credentialNamePrompt == "My Mac")
    state.serverURL = "https://work_box.tail1234.ts.net:4096"
    #expect(state.credentialNamePrompt == "Work Box")

    let paired = OpenCodeServer(
      url: "http://192.168.1.20:4096",
      username: "opencode",
      password: "token",
      alternateURLs: ["https://old-mac.tail1234.ts.net:4096"]
    )
    state.editingSavedServer = paired
    state.load(paired)
    #expect(state.credentialNamePrompt == "Old Mac")
    state.serverURL = "http://10.0.0.5:4096"
    #expect(state.credentialNamePrompt == "Server 5")
  }

  @Test
  func customSchemePairingDeepLinksDecodeEveryReachableAddress() throws {
    let single = OpenCodePairingLink.decode(
      "opencode://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196"
    )
    #expect(single == .init(origin: "https://mini-trial.taila8e7c7.ts.net:4196", code: "Ab3_x-9Q"))

    let multiple = OpenCodePairingLink.decode(
      "opencode-ios://pair?code=Ab3_x-9Q&url=http://192.168.1.10:4196&url=https://mini-trial.taila8e7c7.ts.net:4196/"
    )
    #expect(multiple == .init(
      origin: "http://192.168.1.10:4196",
      code: "Ab3_x-9Q",
      alternateOrigins: ["https://mini-trial.taila8e7c7.ts.net:4196"]
    ))

    let pathForm = OpenCodePairingLink.decode(
      "opencode-ios://connect/Ab3_x-9Q?urls=%5B%22https%3A%2F%2Fmini-trial.taila8e7c7.ts.net%3A4196%22%5D"
    )
    #expect(pathForm == .init(origin: "https://mini-trial.taila8e7c7.ts.net:4196", code: "Ab3_x-9Q"))

    let roundTrip = try #require(multiple?.deepLinkURL)
    #expect(roundTrip.scheme == "opencode-ios")
    #expect(OpenCodePairingLink.decode(roundTrip.absoluteString) == multiple)
    #expect(OpenCodePairingLink.shouldHandleOpenURL(roundTrip))
  }

  @Test(arguments: [
    "opencode-ios://connect?url=https://mini-trial.taila8e7c7.ts.net:4196&username=opencode&password=synthetic-pw",
    "opencode://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196&password=synthetic-pw",
    "opencode://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196&token=synthetic-token",
    "opencode://user:pass@pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196",
    "opencode://pair:4196?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196",
    "opencode://pair/other?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196",
    "opencode://pair?code=Ab3_x-9Q&url=ftp://mini-trial.taila8e7c7.ts.net:4196",
    "opencode://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196#frag",
    "opencode://pair?code=Ab3_x-9Q",
    "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q#frag",
    "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q?extra=1",
    "https://opencode.abc123.opentunnel.xyz/auth/connect/bad!code",
  ])
  func rejectsCredentialBearingOrMalformedPairingLinksButStillInterceptsEndpoint(link: String) {
    #expect(OpenCodePairingLink.decode(link) == nil)
    #expect(OpenCodePairingLink.isPairingEndpoint(link))
    if let url = URL(string: link) {
      #expect(OpenCodePairingLink.shouldHandleOpenURL(url))
      #expect(OpenCodePairingLink.shareableURL(for: url) == nil)
    }
  }

  @Test
  func credentialBearingPairingDeepLinkFailsInPairPhaseWithoutProbingOrSaving() async {
    let badLink = "opencode-ios://connect?url=https://mini-trial.taila8e7c7.ts.net:4196&username=opencode&password=synthetic-pw"
    #expect(OpenCodePairingLink.shouldHandleOpenURL(URL(string: badLink)!))

    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    store.exhaustivity = .off
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(badLink)))
    await store.send(.connectButtonTapped) {
      $0.serverURL = ""
    }
    await store.receive(\.pairingCodeScanned) {
      $0.isEditingServer = false
    }
    #expect(store.state.errorPhase == .pair)
    #expect(store.state.errorMessage?.contains("That isn’t an OpenCode pairing code.") == true)
    #expect(store.state.errorMessage?.contains("synthetic-pw") == false)
    #expect(store.state.savedServers.isEmpty)
  }

  @Test
  func alreadyUsedPairingCodeReportsClearErrorWithoutRetrying() async throws {
    let consumed = LockIsolated(false)
    let fixture = WireFixture { request in
      guard request.route == "GET /auth/connect/synth_code_1" else { return .status(404) }
      let alreadyUsed = consumed.withValue { used in
        defer { used = true }
        return used
      }
      return alreadyUsed
        ? .json(status: 401, body: #"{"error":"invalid or expired code"}"#)
        : .json(status: 200, body: #"{"token":"1790000000.synthetic_token_signature"}"#)
    }
    defer { fixture.close() }

    let link = try #require(
      OpenCodePairingLink.decode("opencode://pair?code=synth_code_1&url=\(fixture.server.url)")
    )
    // First redemption consumes the single-use code.
    let firstServer = try await OpenCodeClient.liveValue.redeemPairing(link)
    #expect(firstServer.password == "1790000000.synthetic_token_signature")
    #expect(fixture.requests.filter { $0.path == "/auth/connect/synth_code_1" }.count == 1)

    // A second attempt (e.g. after a browser preview consumed the code) fails once with 401 and no retry.
    let error = await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.redeemPairing(link)
    }
    #expect(error?.statusCode == 401)
    #expect(error?.message == "This pairing code expired or was already used. Run `opencode pair --remote` again.")
    #expect(fixture.requests.filter { $0.path == "/auth/connect/synth_code_1" }.count == 2)
  }

  @Test
  func pairingRedemptionRejectsRedirectsWhileOrdinaryRequestsFollowRedirectsAsBefore() async throws {
    let redirectTarget = WireFixture(scheme: "https") { _ in
      .json(status: 200, body: #"{"token":"1790000000.redirected_token_signature"}"#)
    }
    defer { redirectTarget.close() }

    let targetURL = redirectTarget.server.url
    let redirectSource = WireFixture(scheme: "https") { request in
      switch request.route {
      case "GET /auth/connect/synth_redirect":
        return .json(
          status: 302,
          body: "",
          headers: ["Location": "\(targetURL)/auth/connect/synth_redirect"]
        )
      default:
        return .status(404)
      }
    }
    defer { redirectSource.close() }

    let link = try #require(
      OpenCodePairingLink.decode("opencode-ios://pair?code=synth_redirect&url=\(redirectSource.server.url)")
    )
    let error = await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.redeemPairing(link)
    }
    #expect(error?.statusCode == 302)
    #expect(redirectSource.requests.count == 1)
    #expect(redirectTarget.requests.isEmpty, "Single-use pairing redemption must never follow a redirect")

    // Ordinary requests keep main's default URLSession redirect handling.
    let ordinaryTarget = WireFixture(scheme: "http") { _ in
      .json(status: 200, body: #"{"version":"2.0.0","pid":1,"urls":[],"paths":{"tmp":"/tmp"}}"#)
    }
    defer { ordinaryTarget.close() }

    let ordinaryTargetURL = ordinaryTarget.server.url
    let ordinaryRedirectSource = WireFixture(scheme: "https") { _ in
      .json(status: 302, body: "", headers: ["Location": "\(ordinaryTargetURL)/api/info"])
    }
    defer { ordinaryRedirectSource.close() }

    let _: OpenCodeClient.ServerInfoPayload = try await OpenCodeClient.request(path: "/api/info", server: ordinaryRedirectSource.server)
    #expect(ordinaryRedirectSource.requests.count == 1)
    #expect(ordinaryTarget.requests.count == 1)

    // An address probe doesn't: a redirect is a captive portal, not the server.
    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.health(ordinaryRedirectSource.server)
    }
    #expect(ordinaryRedirectSource.requests.count == 2)
    #expect(ordinaryTarget.requests.count == 1)
  }

  @Test
  func unsolicitedPairingLinksRequireConfirmationFreezeIdentityDiscloseAllOriginsAndCancelDoesNothing() async throws {
    let httpsPairing = try #require(URL(string: "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q"))
    let httpsWithFragment = try #require(URL(string: "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q#frag"))
    let httpsWithQuery = try #require(URL(string: "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q?utm_source=x"))
    let tailnetPairing = try #require(URL(string: "https://mini-trial.taila8e7c7.ts.net:4196/auth/connect/Ab3_x-9Q"))
    let deepLinkPairing = try #require(URL(string: "opencode-ios://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196"))
    let competingPairing = try #require(URL(string: "https://intruder.example.com:4096/auth/connect/Other_99"))
    let multiOriginPairing = try #require(
      URL(string: "opencode-ios://pair?code=Multi_12&url=http://127.0.0.1:4096&url=http://100.64.0.3:4096&url=http://192.168.1.10:4096")
    )

    for url in [httpsPairing, httpsWithFragment, httpsWithQuery, tailnetPairing, deepLinkPairing, multiOriginPairing] {
      #expect(!LinkPreviewPolicy.isPreviewable(url))
      #expect(!BrowserLinkPolicy.isPublicWebPage(url))
      #expect(OpenCodePairingLink.shouldHandleOpenURL(url))
    }

    let studio = OpenCodeServer(url: "https://studio.taila8e7c7.ts.net:4096", username: "opencode", password: "pw", name: "Studio")
    var savedMini = OpenCodeServer(url: "https://mini-trial.taila8e7c7.ts.net:4196", username: "opencode", password: "1780000000.old_sig", name: "Mini Trial")
    let savedTailnet = OpenCodeServer(url: "http://100.64.0.3:4096", username: "opencode", password: "pw1", name: "Box Tailnet")
    let savedLAN = OpenCodeServer(url: "http://192.168.1.10:4096", username: "opencode", password: "pw2", name: "Box LAN")
    let session = OpenCodeSession(id: "ses_1", title: "Pair mini-trial", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 1))
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    var initial = AppFeature.State()
    initial.connection = .connected
    initial.$savedServer.withLock { $0 = studio }
    initial.$savedServers.withLock { $0 = [studio, savedMini, savedTailnet, savedLAN] }
    var home = HomeFeature.State(server: studio, snapshot: snapshot)
    home.sessionDetail = SessionFeature.State(server: studio, session: session)
    initial.home = home

    let openedExternally = LockIsolated<[URL]>([])
    let redeemedLinks = LockIsolated<[OpenCodePairingLink]>([])
    let paired = OpenCodeServer(url: "https://mini-trial.taila8e7c7.ts.net:4196", username: "opencode", password: "1790000000.new_sig")

    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openURL = OpenURLEffect { url in
        openedExternally.withValue { $0.append(url) }
        return true
      }
      $0.openCodeClient.redeemPairing = { link throws(OpenCodeClientError) in
        redeemedLinks.withValue { $0.append(link) }
        return paired
      }
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off

    let expectedLink = OpenCodePairingLink(origin: "https://mini-trial.taila8e7c7.ts.net:4196", code: "Ab3_x-9Q")
    let firstPending = AppFeature.State.PendingPairing(
      id: UUID(0),
      link: expectedLink,
      replacedServerNames: ["Mini Trial"]
    )
    #expect(firstPending.title == "Pair with mini-trial.taila8e7c7.ts.net:4196?")
    #expect(
      firstPending.message
        == "OpenCode will pair with mini-trial.taila8e7c7.ts.net:4196 and switch to it. Saved credentials for Mini Trial may be replaced."
    )

    let freshPending = AppFeature.State.PendingPairing(
      id: UUID(99),
      link: OpenCodePairingLink(origin: "https://opencode.abc123.opentunnel.xyz", code: "Ab3_x-9Q"),
      replacedServerNames: []
    )
    #expect(freshPending.title == "Pair with opencode.abc123.opentunnel.xyz?")
    #expect(freshPending.message == "OpenCode will pair with opencode.abc123.opentunnel.xyz and switch to it.")

    let freshMultiPending = AppFeature.State.PendingPairing(
      id: UUID(100),
      link: OpenCodePairingLink(
        origin: "http://100.64.0.3:4096",
        code: "Multi_12",
        alternateOrigins: ["http://192.168.1.10:4096", "http://box.local:4096"]
      ),
      replacedServerNames: []
    )
    #expect(freshMultiPending.title == "Pair with 100.64.0.3:4096?")
    #expect(
      freshMultiPending.message
        == "OpenCode will try 100.64.0.3:4096, 192.168.1.10:4096, and box.local:4096 and switch to the first that answers."
    )

    // Redemption deduplicates by (scheme, hostname, effective port) so http://box (80) and https://box (443)
    // both stay in redeemOrigins while http://BOX:80 collapses, and display labels dedup separately.
    let dualSchemeLink = OpenCodePairingLink(
      origin: "http://box.example.com",
      code: "Dual_1",
      alternateOrigins: ["http://BOX.EXAMPLE.COM:80", "https://box.example.com", "https://box.example.com:443"]
    )
    #expect(dualSchemeLink.redeemOrigins == ["http://box.example.com", "https://box.example.com"])
    let dualSchemePending = AppFeature.State.PendingPairing(
      id: UUID(101),
      link: dualSchemeLink.normalizedForRedemption,
      replacedServerNames: []
    )
    #expect(dualSchemePending.hosts == ["box.example.com"])
    #expect(dualSchemePending.title == "Pair with box.example.com?")
    #expect(dualSchemePending.message == "OpenCode will try box.example.com and switch to the first address that answers.")

    // 1. Tapping a pairing link in a transcript stages confirmation without redeeming or leaving Home.
    await store.send(.home(.sessionDetail(.presented(.linkTapped(tailnetPairing))))) {
      $0.pendingPairing = firstPending
    }
    #expect(store.state.home != nil)
    #expect(redeemedLinks.value.isEmpty)
    #expect(openedExternally.value.isEmpty)

    // 2. While a pairing alert is pending, a second unsolicited link is ignored rather than overwriting the alert.
    await store.send(.pairingURLOpened(competingPairing)) {
      $0.ignoredPendingPairingCount = 1
    }
    #expect(store.state.pendingPairing == firstPending)

    // Stale confirmation/cancellation IDs are ignored.
    await store.send(.pairingConfirmed(id: UUID(999)))
    await store.send(.pairingCancelled(id: UUID(999)))
    #expect(store.state.pendingPairing == firstPending)
    #expect(redeemedLinks.value.isEmpty)

    // 3. Cancelling with the matching ID clears the pending pairing and resets the ignored count.
    await store.send(.pairingCancelled(id: UUID(0))) {
      $0.pendingPairing = nil
      $0.ignoredPendingPairingCount = 0
    }
    #expect(store.state.home != nil)
    #expect(redeemedLinks.value.isEmpty)

    // 4. A multi-origin link omits loopback, discloses all reachable origins, and names every replaced saved server.
    let expectedMultiLink = OpenCodePairingLink(
      origin: "http://100.64.0.3:4096",
      code: "Multi_12",
      alternateOrigins: ["http://192.168.1.10:4096"]
    )
    let expectedMultiPending = AppFeature.State.PendingPairing(
      id: UUID(1),
      link: expectedMultiLink,
      replacedServerNames: ["Box Tailnet", "Box LAN"]
    )
    #expect(expectedMultiPending.title == "Pair with 100.64.0.3:4096?")
    #expect(
      expectedMultiPending.message
        == "OpenCode will try 100.64.0.3:4096 and 192.168.1.10:4096 and switch to the first that answers. Saved credentials for Box Tailnet, Box LAN may be replaced."
    )
    await store.send(.pairingURLOpened(multiOriginPairing)) {
      $0.pendingPairing = expectedMultiPending
    }
    await store.send(.pairingCancelled(id: UUID(1))) {
      $0.pendingPairing = nil
    }

    // 5. In-app browser taps also stage confirmation and confirming with the frozen ID redeems only the shown origins.
    let thirdPending = AppFeature.State.PendingPairing(
      id: UUID(2),
      link: expectedLink,
      replacedServerNames: ["Mini Trial"]
    )
    await store.send(.home(.sessionDetail(.presented(.browser(.pairingLinkTapped(tailnetPairing)))))) {
      $0.pendingPairing = thirdPending
    }
    #expect(redeemedLinks.value.isEmpty)

    savedMini.password = paired.password
    await store.send(.pairingConfirmed(id: UUID(2))) {
      $0.pendingPairing = nil
      $0.returnServer = studio
      $0.home = nil
      $0.connection = .pairing
    }
    await store.receive(\.pairingRedeemed)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse) {
      $0.connection = .connected
    }
    #expect(openedExternally.value.isEmpty)
    #expect(redeemedLinks.value == [expectedLink])
    #expect(store.state.savedServer == savedMini)
  }

  @Test
  func invalidOrLoopbackPairingLinksPreserveHomeInFlightSwitchAndEditorState() async throws {
    let studio = OpenCodeServer(url: "https://studio.taila8e7c7.ts.net:4096", username: "opencode", password: "pw", name: "Studio")
    let targetServer = OpenCodeServer(url: "https://mini-trial.taila8e7c7.ts.net:4196", username: "opencode", password: "pw2", name: "Mini Trial")
    let draftServer = OpenCodeServer(url: "https://draft.example.com:4096", username: "opencode", password: "draft-pw", name: "Draft")
    let session = OpenCodeSession(id: "ses_1", title: "Live call", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 1))
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    var initial = AppFeature.State()
    initial.connection = .connected
    initial.isInForeground = true
    initial.$savedServer.withLock { $0 = studio }
    initial.$savedServers.withLock { $0 = [studio, targetServer] }
    var home = HomeFeature.State(server: studio, snapshot: snapshot)
    var detail = SessionFeature.State(server: studio, session: session)
    detail.voice = VoiceFeature.State(server: studio, session: session)
    home.sessionDetail = detail
    home.voiceCallActivity = .init(phase: .live, isMuted: false, startedAt: Date(timeIntervalSince1970: 100))
    home.dictationActivity = .init(title: "Live call", startedAt: Date(timeIntervalSince1970: 100))
    initial.manualEntryDraft = draftServer
    initial.home = home

    let voiceEnded = LockIsolated(false)
    let dictationEnded = LockIsolated(false)
    let awakeStates = LockIsolated<[Bool]>([])
    let switchGate = AsyncStream<Void>.makeStream()

    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        for await _ in switchGate.stream { break }
      }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.voiceLiveActivity.update = { state, _ in
        if state == nil { voiceEnded.setValue(true) }
      }
      $0.dictationLiveActivity.update = { state, _ in
        if state == nil { dictationEnded.setValue(true) }
      }
      $0.screenAwake.set = { awake in
        awakeStates.withValue { $0.append(awake) }
      }
    }
    store.exhaustivity = .off

    // 1. Active voice call and dictation on Home are untouched by invalid or loopback unsolicited pairing links.
    let malformedLinks = [
      "opencode-ios://connect?url=https://mini-trial.taila8e7c7.ts.net:4196&username=opencode&password=synthetic-pw",
      "https://opencode.abc123.opentunnel.xyz/auth/connect/Ab3_x-9Q?extra=1#frag",
      "http://127.0.0.1:4096/auth/connect/Ab3_x-9Q",
    ]

    for raw in malformedLinks {
      let url = try #require(URL(string: raw))
      await store.send(.pairingURLOpened(url))
      #expect(store.state.pairingError != nil)
      #expect(store.state.pendingPairing == nil)
      #expect(store.state.connection == .connected, "Invalid link \(raw) must not alter connection state")
      #expect(store.state.home != nil, "Invalid link \(raw) must not clear Home")
      #expect(store.state.manualEntryDraft == draftServer, "Invalid link \(raw) must not drop manual draft")
      #expect(store.state.home?.voiceCallActivity != nil, "Invalid link \(raw) must not end an active call")
      #expect(store.state.home?.dictationActivity != nil, "Invalid link \(raw) must not end active dictation")
      #expect(store.state.keepsScreenAwake)
      await store.send(.pairingErrorDismissed) {
        $0.pairingError = nil
      }
    }

    // Transcript and in-app browser taps on malformed pairing links also preserve Home and active call/dictation.
    let brokenTap = try #require(URL(string: "https://opencode.abc123.opentunnel.xyz/auth/connect/bad!code"))
    let expectedInvalidMessage = "That isn’t an OpenCode pairing code. Run opencode pair --remote on your computer, then scan its QR code or paste the link it prints."
    await store.send(.home(.sessionDetail(.presented(.linkTapped(brokenTap))))) {
      $0.pairingError = expectedInvalidMessage
    }
    await store.send(.pairingErrorDismissed) {
      $0.pairingError = nil
    }
    await store.send(.home(.sessionDetail(.presented(.browser(.pairingLinkTapped(brokenTap)))))) {
      $0.pairingError = expectedInvalidMessage
    }
    await store.send(.pairingErrorDismissed) {
      $0.pairingError = nil
    }
    #expect(!voiceEnded.value)
    #expect(!dictationEnded.value)
    #expect(!awakeStates.value.contains(false))

    // 2. During an in-flight server switch over Home, invalid unsolicited pairing links do not cancel the switch,
    // clear switchingTo, or overwrite .connecting when dismissed.
    var switchingInitial = AppFeature.State()
    switchingInitial.connection = .connected
    switchingInitial.$savedServer.withLock { $0 = studio }
    switchingInitial.$savedServers.withLock { $0 = [studio, targetServer] }
    switchingInitial.manualEntryDraft = draftServer
    switchingInitial.home = HomeFeature.State(server: studio, snapshot: snapshot)
    let switchingStore = TestStore(initialState: switchingInitial) { AppFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        for await _ in switchGate.stream { break }
      }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
      }
    }
    switchingStore.exhaustivity = .off

    await switchingStore.send(.home(.serverSwitchTapped(targetServer))) {
      $0.returnServer = studio
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: targetServer, switchesBack: true)
      $0.home?.switchingTo = targetServer
    }
    await switchingStore.send(.pairingURLOpened(brokenTap)) {
      $0.pairingError = expectedInvalidMessage
    }
    #expect(switchingStore.state.connection == .connecting)
    #expect(switchingStore.state.connectionAttempt == .init(id: 1, server: targetServer, switchesBack: true))
    #expect(switchingStore.state.home?.switchingTo == targetServer)
    #expect(switchingStore.state.manualEntryDraft == draftServer)
    await switchingStore.send(.pairingErrorDismissed) {
      $0.pairingError = nil
    }
    #expect(switchingStore.state.connection == .connecting, "Dismissing pairingError must not overwrite .connecting with .connected")

    switchGate.continuation.yield(())
    switchGate.continuation.finish()
    await switchingStore.receive(\.healthResponse)
    await switchingStore.receive(\.homeResponse) {
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.home?.server = targetServer
    }

    // 3. Scanner and server-editor sheets stay open when an unsolicited link fails validation.
    var editingState = AppFeature.State()
    editingState.isScanningPairingCode = true
    editingState.isEditingServer = true
    editingState.editingSavedServer = studio
    editingState.manualEntryDraft = draftServer
    let editingStore = TestStore(initialState: editingState) { AppFeature() }
    editingStore.exhaustivity = .off
    await editingStore.send(.pairingURLOpened(brokenTap)) {
      $0.pairingError = expectedInvalidMessage
    }
    #expect(editingStore.state.isScanningPairingCode)
    #expect(editingStore.state.isEditingServer)
    #expect(editingStore.state.editingSavedServer == studio)
    #expect(editingStore.state.manualEntryDraft == draftServer)
  }

  @Test
  func lateFieldFlushAfterConnectRetriesWithTheCompletedEntry() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        try? await Task.sleep(for: .seconds(60))
        throw OpenCodeClientError(message: "Cancelled")
      }
    }
    store.exhaustivity = .off
    await store.send(.addServerTapped) { $0.isEditingServer = true }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("http://10.0.10.2")))
    await store.send(.connectButtonTapped) {
      $0.connection = .connecting
      $0.connectionGeneration = 1
    }
    // The keyboard was still up: the field delivers its final text after Connect.
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("http://10.0.10.26:4196"))) {
      $0.connection = .connecting
      $0.connectionGeneration = 2
      $0.connectionAttempt = .init(
        id: 2,
        server: OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "")
      )
    }
    await store.skipInFlightEffects()
  }

  @Test
  func serverListOffersAWayBackToTheServerThatWasOpen() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let server = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "pw")
    var state = AppFeature.State()
    state.$savedServer.withLock { $0 = server }
    state.$savedServers.withLock { $0 = [server] }
    state.connection = .picking
    state.returnServer = server
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in snapshot }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.returnToServerTapped) {
      $0.connection = .connecting
    }
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.returnServer = nil
    }
    #expect(store.state.home?.server == server)
  }

  @Test
  func pairedServersAreRecognisedByTheirSessionToken() {
    #expect(OpenCodeServer(url: "http://a", username: "opencode", password: "1792565443.Xr2dC8pLq0Z_vY4mN7bK1sA9eT3uW6jH5fG").usesPairingToken)
    #expect(!OpenCodeServer(url: "http://a", username: "opencode", password: "onboarding-test").usesPairingToken)
  }

  @Test
  func failedManualEntryKeepsFormOpenWithValuesAndClosesOnSuccess() async {
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let (snapshots, continuation) = AsyncStream<OpenCodeHomeSnapshot>.makeStream()
    let shouldFail = LockIsolated(true)
    var initialState = AppFeature.State()
    initialState.$savedServer.withLock { $0 = nil }
    initialState.$savedServers.withLock { $0 = [] }
    initialState.$cachedHomeSnapshots.withLock { $0 = [:] }
    initialState.home = nil
    let store = TestStore(initialState: initialState) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        if shouldFail.value {
          throw OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        }
      }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await snapshot in snapshots { return snapshot }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.homeSnapshotDate.now = Date(timeIntervalSince1970: 0)
    }

    await store.send(.addServerTapped) {
      $0.isEditingServer = true
      $0.password = ""
      $0.connection = .picking
    }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverName.embed("Work Mac"))) {
      $0.serverName = "Work Mac"
    }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("http://my-mac.local:4096"))) {
      $0.serverURL = "http://my-mac.local:4096"
    }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.username.embed("kit"))) {
      $0.username = "kit"
    }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.password.embed("secret"))) {
      $0.password = "secret"
    }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.headers.embed([.init(name: "X-Custom", value: "1")]))) {
      $0.headers = [.init(name: "X-Custom", value: "1")]
    }

    let expectedDraft = OpenCodeServer(
      url: "http://my-mac.local:4096",
      username: "kit",
      password: "secret",
      name: "Work Mac",
      headers: [.init(name: "X-Custom", value: "1")]
    )

    await store.send(.connectButtonTapped) {
      $0.manualEntryDraft = expectedDraft
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: expectedDraft)
    }
    await store.receive(\.healthResponse) {
      $0.connectionAttempt = nil
      $0.connection = .failed(
        message: OpenCodeClientError.unreachableMessage,
        context: .init(server: expectedDraft, phase: .connect, attempt: 1)
      )
    }
    #expect(store.state.isEditingServer)
    #expect(store.state.serverName == "Work Mac")
    #expect(store.state.serverURL == "http://my-mac.local:4096")
    #expect(store.state.username == "kit")
    #expect(store.state.password == "secret")
    #expect(store.state.headers == [.init(name: "X-Custom", value: "1")])
    #expect(store.state.errorContext?.friendlyName == "Work Mac")

    shouldFail.setValue(false)
    await store.send(.connectButtonTapped) {
      $0.connection = .connecting
      $0.connectionGeneration = 2
      $0.connectionAttempt = .init(id: 2, server: expectedDraft)
    }
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(expectedDraft)
      $0.$savedServer.withLock { $0 = expectedDraft }
      $0.$savedServers.withLock { $0 = [expectedDraft] }
    }
    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse) {
      $0.isEditingServer = false
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.manualEntryDraft = nil
      $0.home = HomeFeature.State(server: expectedDraft, snapshot: snapshot)
      $0.$cachedHomeSnapshots.withLock {
        $0[expectedDraft.persistenceID] = .init(serverID: expectedDraft.persistenceID, snapshot: snapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }
    await store.finish()
  }

  @Test
  func appVersionPrefersOpenCodeVersion() {
    let version = AppVersion(info: [
      "OpenCodeVersion": "0.2.0",
      "CFBundleShortVersionString": "0.1.0",
      "CFBundleVersion": "37",
      "OpenCodeCommit": "abc1234",
    ])
    #expect(version.version == (AppVersion.showsStoreVersion ? "0.1.0" : "0.2.0"))
    #expect(version.build == "37")
    #expect(version.commit == "abc1234")
    #expect(version.label == "Version \(version.version) (37) · abc1234")
  }

  @Test
  func reopeningManualEntryRestoresTheFailedAttempt() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Could not reach the OpenCode server.")
      }
    }
    store.exhaustivity = .off
    await store.send(.addServerTapped) { $0.serverURL = "" }
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("http://my-mac.local:4096")))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.password.embed("secret")))
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    #expect(store.state.isEditingServer)
    await store.send(.cancelEditingTapped) {
      $0.isEditingServer = false
    }
    await store.send(.addServerTapped) {
      $0.isEditingServer = true
      $0.serverURL = "http://my-mac.local:4096"
      $0.password = "secret"
    }
  }

  @Test
  func manualEntryWithoutASchemeConnectsOverHTTP() async {
    let attempted = LockIsolated<[String]>([])
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        attempted.withValue { $0.append(server.url) }
        throw OpenCodeClientError(message: "Could not reach the OpenCode server.")
      }
    }
    store.exhaustivity = .off

    // A bare Tailscale host:port, as `opencode serve` prints it, means plain HTTP.
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(" 100.84.220.87:4102 ")))
    await store.send(.connectButtonTapped) {
      $0.serverURL = "http://100.84.220.87:4102"
    }
    await store.receive(\.healthResponse)

    // An explicit scheme is kept as typed.
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("https://my-mac.example:4096")))
    await store.send(.connectButtonTapped) {
      $0.serverURL = "https://my-mac.example:4096"
    }
    await store.receive(\.healthResponse)

    #expect(attempted.value == ["http://100.84.220.87:4102", "https://my-mac.example:4096"])
  }

  /// ATS silently ignores a malformed `NSExceptionDomains` key, so this asks
  /// URLSession, under the app's real Info.plist, about each excepted range
  /// and name (and their edges): an excepted target fails with anything but
  /// ATS's own error (none are reachable here), any other with exactly it.
  /// Opt-in because it touches the network: `TEST_RUNNER_OPENCODE_ATS_PROBE=1`.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCODE_ATS_PROBE"] == "1"))
  nonisolated func transportSecurityAllowsPrivateOverlays() async {
    await TestNetworkBlock.withRealNetworkAllowed {
      let allowed = [
        "http://100.64.0.1:9", "http://100.96.0.1:9", "http://100.127.255.254:9",
        "http://[fc00::1]:9", "http://[fd7a:115c:a1e0::1]:9", "http://[fdff:ffff::1]:9",
        "http://peer.tailnet-0000.ts.net:9", "http://peer.netbird.cloud:9", "http://peer.netbird.selfhosted:9",
        "http://nas.home.arpa:9", "http://build.internal:9",
      ]
      let blocked = [
        "http://100.63.255.254:9", "http://100.128.0.1:9", "http://8.8.8.8:9",
        "http://[fbff::1]:9", "http://[fe00::1]:9", "http://[2606:4700:4700::1111]:9",
        "http://opencode-ats-probe.example.com:9", "http://ts.net.example.com:9",
      ]
      let configuration = URLSessionConfiguration.ephemeral
      configuration.timeoutIntervalForRequest = 3
      let session = URLSession(configuration: configuration)
      let outcomes = await withTaskGroup(of: (String, Bool).self) { group in
        for address in allowed + blocked {
          group.addTask {
            do {
              _ = try await session.data(from: URL(string: address)!)
              return (address, false)
            } catch {
              return (address, (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection)
            }
          }
        }
        return await group.reduce(into: [String: Bool]()) { $0[$1.0] = $1.1 }
      }
      for address in allowed { #expect(outcomes[address] == false, "ATS should allow \(address)") }
      for address in blocked { #expect(outcomes[address] == true, "ATS should block \(address)") }
    }
  }

  @Test
  func blankUsernameConnectsAsTheDefaultUser() async {
    let attempted = LockIsolated<[OpenCodeServer]>([])
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { server throws(OpenCodeClientError) in
        attempted.withValue { $0.append(server) }
        throw OpenCodeClientError(message: "The server rejected these credentials.", statusCode: 401)
      }
    }
    store.exhaustivity = .off
    await store.send(.addServerTapped)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("http://my-box:4096")))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.username.embed(" ")))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.password.embed("secret")))
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)

    #expect(attempted.value.map(\.username) == ["opencode"])
    #expect(attempted.value.first?.basicAuthorization == "Basic " + Data("opencode:secret".utf8).base64EncodedString())
  }

  @Test
  func malformedLinkShowsAnErrorWithoutSavingCredentials() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    store.exhaustivity = .off
    await store.send(.pairingCodeScanned("file:///auth/connect/do-not-echo"))
    #expect(store.state.errorMessage != nil)
    #expect(store.state.errorMessage?.contains("do-not-echo") == false)
    #expect(store.state.savedServers.isEmpty)
    #expect(store.state.connectionAttempt == nil)
    await store.finish()
  }

  @Test
  func reachabilityRanksPublicThenTailscaleThenLANThenLoopback() {
    let urls = ["http://127.0.0.1:4102", "http://10.0.10.15:4102", "http://192.168.139.3:4102", "http://172.28.0.1:4102",
                "http://100.84.220.87:4102", "https://box.ts.net:4102", "http://203.0.113.9:4102"]
    let ranked = urls.enumerated().sorted { lhs, rhs in
      let left = OpenCodeServer.reachabilityRank(lhs.element), right = OpenCodeServer.reachabilityRank(rhs.element)
      return left == right ? lhs.offset < rhs.offset : left < right
    }.map(\.element)
    #expect(ranked == [
      "http://203.0.113.9:4102",
      "https://box.ts.net:4102",
      "http://100.84.220.87:4102",
      "http://10.0.10.15:4102",
      "http://192.168.139.3:4102",
      "http://172.28.0.1:4102",
      "http://127.0.0.1:4102",
    ])
  }

  @Test
  func reconnectingTheSameAddressWithNewCredentialsReplacesTheSavedEntry() async {
    let old = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "old")
    let renamed = OpenCodeServer(url: old.url, username: "kit", password: "new")
    let other = OpenCodeServer(url: "http://10.0.0.5:4096", username: "opencode", password: "pw")
    var initialState = AppFeature.State()
    initialState.load(renamed)
    initialState.$savedServers.withLock { $0 = [old, other] }
    let store = TestStore(initialState: initialState) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
    }
    store.exhaustivity = .off

    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    #expect(store.state.savedServers == [renamed, other])
    await store.receive(\.homeResponse)
    await store.finish()
  }

  @Test
  func editingSavedLANAddressReplacesItOnlyAfterSessionsLoad() async {
    let lan = OpenCodeServer(
      url: "http://192.168.1.20:4096", username: "opencode", password: "secret",
      alternateURLs: ["http://192.168.1.21:4096"]
    )
    let tailnet = OpenCodeServer(url: "https://box.tailnet.ts.net:4096", username: "opencode", password: "secret")
    let other = OpenCodeServer(url: "https://other.example", username: "other", password: "other")
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let (snapshots, continuation) = AsyncStream<OpenCodeHomeSnapshot>.makeStream()
    var state = AppFeature.State()
    state.load(lan)
    state.$savedServer.withLock { $0 = lan }
    state.$savedServers.withLock { $0 = [lan, other] }
    state.connection = .picking
    state.returnServer = lan
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { server in #expect(server == tailnet) }
      $0.openCodeClient.homeSnapshot = { server throws(OpenCodeClientError) in
        #expect(server == tailnet)
        for await snapshot in snapshots { return snapshot }
        throw OpenCodeClientError(message: "Cancelled")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.editServerTapped(lan))
    #expect(store.state.isEditingServer)
    #expect(store.state.server == lan)
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(tailnet.url)))
    await store.send(.connectButtonTapped)
    #expect(store.state.connectionAttempt?.server == tailnet)
    #expect(store.state.savedServers == [lan, other])

    await store.receive(\.healthResponse)
    #expect(store.state.savedServer == lan)
    #expect(store.state.savedServers == [lan, other])
    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse)
    #expect(store.state.savedServer == tailnet)
    #expect(store.state.savedServers == [tailnet, other])
    #expect(store.state.editingSavedServer == nil)
    #expect(store.state.home?.server == tailnet)
    await store.finish()
  }

  @Test
  func failedEditKeepsTheSavedServerAndCancelDoesNotChangeIt() async {
    let original = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "secret")
    let updatedURL = "https://box.tailnet.ts.net:4096"
    let state = AppFeature.State()
    state.$savedServer.withLock { $0 = original }
    state.$savedServers.withLock { $0 = [original] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.editServerTapped(original))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(updatedURL)))
    await store.send(.cancelEditingTapped)
    #expect(store.state.savedServers == [original])
    #expect(store.state.savedServer == original)
    await store.send(.editServerTapped(original))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(updatedURL)))
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    #expect(store.state.savedServers == [original])
    #expect(store.state.savedServer == original)
    await store.finish()
  }

  @Test
  func editedAddressWithUnloadedSessionsKeepsTheOriginalEntry() async {
    let original = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "secret")
    let state = AppFeature.State()
    state.$savedServer.withLock { $0 = original }
    state.$savedServers.withLock { $0 = [original] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Sessions unavailable")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.editServerTapped(original))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("https://box.tailnet.ts.net:4096")))
    await store.send(.connectButtonTapped)
    await store.receive(\.healthResponse)
    #expect(store.state.savedServer == original)
    await store.receive(\.homeResponse)
    #expect(store.state.savedServer == original)
    #expect(store.state.savedServers == [original])
    #expect(store.state.editingSavedServer == nil)
    await store.finish()
  }

  @Test
  func lateHealthCannotReplaceTheSelectedServerOrItsCredentials() async {
    let first = OpenCodeServer(url: "https://a.example", username: "alice", password: "a")
    let second = OpenCodeServer(
      url: "https://b.example", username: "bob", password: "b", alternateURLs: ["https://b-alternate.example"]
    )
    let winner = second.at(url: "https://b-alternate.example")
    let store = suspendedConnectionStore()

    await store.send(.serverTapped(first))
    let firstID = store.state.connectionAttempt!.id
    await store.send(.serverTapped(second))
    let secondID = store.state.connectionAttempt!.id
    #expect(firstID != secondID)

    await store.send(.healthResponse(attemptID: secondID, .success(winner)))
    await store.send(.healthResponse(attemptID: firstID, .success(first)))
    await store.send(.healthResponse(attemptID: firstID, .failure(.init(message: "A went offline"))))

    #expect(store.state.server == second)
    #expect(store.state.savedServer == second)
    #expect(store.state.savedServers == [second])
    #expect(store.state.connection == .loadingHome(winner))
    #expect(store.state.connectingServerID == winner.id)
    #expect(store.state.home == nil)
    await store.send(.cancelEditingTapped)
    await store.finish()
  }

  @Test
  func lateHomeCannotMixServersOrEndTheCurrentLoadingPhase() async {
    let first = OpenCodeServer(url: "https://a.example", username: "alice", password: "a")
    let second = OpenCodeServer(url: "https://b.example", username: "bob", password: "b")
    let firstHome = OpenCodeHomeSnapshot(
      projects: [.init(id: "a-project", name: "A only", directory: "/a")], sessions: [], activeSessionIDs: []
    )
    let secondHome = OpenCodeHomeSnapshot(
      projects: [.init(id: "b-project", name: "B only", directory: "/b")], sessions: [], activeSessionIDs: []
    )
    let store = suspendedConnectionStore()

    await store.send(.serverTapped(first))
    let firstID = store.state.connectionAttempt!.id
    await store.send(.healthResponse(attemptID: firstID, .success(first)))
    await store.send(.serverTapped(second))
    let secondID = store.state.connectionAttempt!.id
    await store.send(.healthResponse(attemptID: secondID, .success(second)))

    // Replay already-delivered responses at the reducer boundary: correctness
    // must not rely on the networking dependency cooperating with cancellation.
    await store.send(.homeResponse(attemptID: firstID, .success(firstHome)))
    await store.send(.homeResponse(attemptID: firstID, .failure(.init(message: "A snapshot failed"))))
    #expect(store.state.home == nil)
    #expect(store.state.connection == .loadingHome(second))
    #expect(store.state.connectionProgressLabel == "Loading sessions")
    #expect(store.state.connectingServerID == second.id)

    await store.send(.homeResponse(attemptID: secondID, .success(secondHome)))
    await store.send(.homeResponse(attemptID: firstID, .success(firstHome)))
    await store.send(.homeResponse(attemptID: firstID, .failure(.init(message: "A snapshot failed"))))
    #expect(store.state.home == HomeFeature.State(server: second, snapshot: secondHome))
    #expect(store.state.server == second)
    #expect(store.state.savedServer == second)
    #expect(store.state.connection == .connected)
    #expect(store.state.connectionProgressLabel == nil)
    await store.send(.pairingCodeScanned("not a pairing code"))
    await store.finish()
  }

  @Test(arguments: [false, true])
  func cancellingEditingOrScanningInvalidatesBothPhases(afterHealth: Bool) async {
    let server = OpenCodeServer(url: "https://a.example", username: "alice", password: "a")
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
    let interruptions: [AppFeature.Action] = [
      .cancelEditingTapped,
      .addServerTapped,
      .editServerTapped(server),
      .scanPairingCodeTapped,
      .scannerDismissed,
      .pairingCodeScanned("not a pairing code"),
      .binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed("https://edited.example")),
      .binding(BindingAction<AppFeature.State>.allCasePaths.username.embed("edited-user")),
      .binding(BindingAction<AppFeature.State>.allCasePaths.password.embed("edited-password")),
    ]
    for interruption in interruptions {
      let store = suspendedConnectionStore()
      await store.send(.serverTapped(server))
      let id = store.state.connectionAttempt!.id
      if afterHealth {
        await store.send(.healthResponse(attemptID: id, .success(server)))
      }
      await store.send(interruption)
      let connection = store.state.connection
      let editedServer = store.state.server
      let savedServers = store.state.savedServers
      #expect(store.state.connectionAttempt == nil)

      await store.send(.healthResponse(attemptID: id, .success(server)))
      await store.send(.healthResponse(attemptID: id, .failure(.init(message: "Late health failure"))))
      await store.send(.homeResponse(attemptID: id, .success(snapshot)))
      await store.send(.homeResponse(attemptID: id, .failure(.init(message: "Late home failure"))))
      #expect(store.state.connection == connection)
      #expect(store.state.server == editedServer)
      #expect(store.state.savedServers == savedServers)
      #expect(store.state.home == nil)
      #expect(store.state.connectionProgressLabel == nil)
      await store.finish()
    }
  }

  @Test
  func retryingTheSameAddressUsesANewAttempt() async {
    let original = OpenCodeServer(url: "https://a.example", username: "alice", password: "old")
    let updated = OpenCodeServer(url: original.url, username: "bob", password: "new")
    let store = suspendedConnectionStore()
    await store.send(.serverTapped(original))
    let oldID = store.state.connectionAttempt!.id
    await store.send(.serverTapped(updated))
    let newID = store.state.connectionAttempt!.id
    #expect(oldID != newID)
    await store.send(.healthResponse(attemptID: oldID, .success(original)))
    #expect(store.state.connection == .connecting)
    #expect(store.state.server == updated)
    #expect(store.state.savedServer == nil)
    await store.send(.cancelEditingTapped)
    await store.finish()
  }

  @Test(arguments: [false, true])
  func unchangedFormBindingsDoNotCancelConnection(afterHealth: Bool) async {
    let server = OpenCodeServer(url: "https://fixture.example", username: "fixture", password: "")
    let store = suspendedConnectionStore()
    await store.send(.serverTapped(server))
    let attempt = store.state.connectionAttempt
    if afterHealth {
      await store.send(.healthResponse(attemptID: attempt!.id, .success(server)))
    }
    let connection = store.state.connection
    // SwiftUI sends these unchanged values as the credential sheet resigns focus.
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.serverURL.embed(server.url)))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.username.embed(server.username)))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.password.embed(server.password)))
    #expect(store.state.connectionAttempt == attempt)
    #expect(store.state.connection == connection)
    await store.send(.cancelEditingTapped)
    await store.finish()
  }

  private func gatedHomeStore(
    initialState: AppFeature.State = .init()
  ) -> (store: TestStoreOf<AppFeature>, continuation: AsyncStream<OpenCodeHomeSnapshot>.Continuation) {
    let (snapshots, continuation) = AsyncStream<OpenCodeHomeSnapshot>.makeStream()
    let store = TestStore(initialState: initialState) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await snapshot in snapshots { return snapshot }
        throw OpenCodeClientError(message: "Cancelled")
      }
    }
    return (store, continuation)
  }

  /// Hold real effects open without wall-clock sleeps while tests deliver
  /// completions in an exact order. Each test cancels its outstanding work.
  private func suspendedConnectionStore() -> TestStoreOf<AppFeature> {
    let clock = TestClock()
    let state = AppFeature.State()
    state.$savedServer.withLock { $0 = nil }
    state.$savedServers.withLock { $0 = [] }
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in
        do { try await clock.sleep(for: .seconds(3_600)) }
        catch { throw OpenCodeClientError(message: "Cancelled") }
      }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        do { try await clock.sleep(for: .seconds(3_600)) }
        catch { throw OpenCodeClientError(message: "Cancelled") }
        return OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private var developmentPassword: String {
    ProcessInfo.processInfo.environment["OPENCODE_PASSWORD"] ?? ""
  }
}
