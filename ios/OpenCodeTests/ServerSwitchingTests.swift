import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Server names, custom headers, and switching servers from Home.
@MainActor
struct ServerSwitchingTests {
  private let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])

  // MARK: Names

  @Test
  func friendlyNamesNeverShowAnAddress() {
    let server = { (url: String, others: [String]) in
      OpenCodeServer(url: url, username: "opencode", password: "", alternateURLs: others).friendlyName
    }
    // Tailnet and Bonjour names win over the address in use.
    #expect(server("http://100.101.102.103:4096", ["http://kits-mac.tail1234.ts.net:4096"]) == "Kits Mac")
    #expect(server("http://192.168.1.20:4096", ["http://my-mac.local:4096"]) == "My Mac")
    #expect(server("https://devbox.example.com", []) == "Devbox")
    // IPv4, with and without a port.
    #expect(server("http://192.168.1.20:4096", []) == "Server 20")
    #expect(server("http://10.0.0.4", []) == "Server 4")
    // IPv6, bracketed with a port, bracketed without, and with a zone.
    #expect(server("http://[fd7a:115c:a1e0::1]:4096", []) == "Server 1")
    #expect(server("http://[::1]", []) == "Server 1")
    #expect(OpenCodeServer.friendlyName(host: "fe80::1c2d%en0") == "Server 1c2d")
    #expect(OpenCodeServer.friendlyName(host: "[fd7a:115c::5]:4096") == "Server 5")
    #expect(OpenCodeServer.friendlyName(host: "studio:4096") == "Studio")
    // The user's own name always wins.
    var named = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "")
    named.name = "Kit’s Studio"
    #expect(named.friendlyName == "Kit’s Studio")
  }

  @Test
  func defaultNameComesFromATailnetOrBonjourAddressBeforeTheOneInUse() {
    let paired = OpenCodeServer(
      url: "https://k7q2m9x4.opentunnel.xyz", username: "opencode", password: "",
      alternateURLs: ["http://192.168.1.20:4096", "http://basebook.tail1234.ts.net:4096"]
    )
    #expect(paired.defaultName == "basebook")
    #expect(paired.displayName == "basebook")

    let bonjour = OpenCodeServer(url: "http://10.0.0.4:4096", username: "opencode", password: "",
                                 alternateURLs: ["http://studio.local:4096"])
    #expect(bonjour.displayName == "studio")

    // Nothing better than the address in use: shortened like the Settings card always did.
    #expect(OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "").displayName == "192.168.1.20:4096")
    #expect(OpenCodeServer(url: "https://devbox.example.com", username: "opencode", password: "").displayName == "devbox")
  }

  @Test
  func aChosenNameWinsAndABlankOneFallsBack() {
    var server = OpenCodeServer(url: "http://basebook.local:4096", username: "opencode", password: "", name: "  Work Mac ")
    #expect(server.displayName == "Work Mac")
    server.name = "   "
    #expect(server.displayName == "basebook")
  }

  @Test
  func savedServersFromBeforeNamesAndHeadersStillDecode() throws {
    let old = #"{"url":"http://10.0.0.4:4096","username":"opencode","password":"pw"}"#
    let server = try JSONDecoder().decode(OpenCodeServer.self, from: Data(old.utf8))
    #expect(server.name == nil)
    #expect(server.headers.isEmpty)
    #expect(server.alternateURLs.isEmpty)

    var named = server
    named.name = "Studio"
    named.headers = [.init(name: "CF-Access-Client-Id", value: "id")]
    let roundTrip = try JSONDecoder().decode(OpenCodeServer.self, from: JSONEncoder().encode(named))
    #expect(roundTrip == named)
    // Neither changes which saved entry this is.
    #expect(named.persistenceID == server.persistenceID)
  }

  @Test
  func everyAddressTriedKeepsTheNameAndHeaders() {
    let server = OpenCodeServer(
      url: "http://a.example", username: "opencode", password: "", alternateURLs: ["http://b.example"],
      name: "Studio", headers: [.init(name: "X-Proxy", value: "1")]
    )
    let moved = server.at(url: "http://b.example")
    #expect(moved.name == "Studio")
    #expect(moved.headers == server.headers)
  }

  @Test
  func renamingInPlaceKeepsHomeAndPersistsTheName() async {
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    let studio = OpenCodeServer(url: "http://10.0.0.4:4096", username: "opencode", password: "b")
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.$savedServer.withLock { $0 = laptop }
    state.$savedServers.withLock { $0 = [laptop, studio] }
    let store = TestStore(initialState: state) { AppFeature() }

    var renamed = laptop
    renamed.name = "Work Mac"
    await store.send(.home(.serverRenamed(laptop, "  Work Mac "))) {
      $0.home?.server = renamed
      $0.$savedServer.withLock { $0 = renamed }
      $0.$savedServers.withLock { $0 = [renamed, studio] }
    }
    // Blank goes back to the default name.
    await store.send(.home(.serverRenamed(renamed, ""))) {
      $0.home?.server = laptop
      $0.$savedServer.withLock { $0 = laptop }
      $0.$savedServers.withLock { $0 = [laptop, studio] }
    }
    // Another saved server renames without touching Home.
    var renamedStudio = studio
    renamedStudio.name = "Studio"
    await store.send(.home(.serverRenamed(studio, "Studio"))) {
      $0.$savedServers.withLock { $0 = [laptop, renamedStudio] }
    }
  }

  @Test
  func aReconnectedStreamKeepsANameGivenSinceItStarted() async {
    let laptop = OpenCodeServer(url: "http://primary.test", username: "opencode", password: "a")
    var home = HomeFeature.State(server: laptop, snapshot: snapshot)
    home.server.name = "Work Mac"
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverConnected(laptop))
    #expect(store.state.server.name == "Work Mac")
    await store.skipInFlightEffects()
  }

  // MARK: Drawer title

  @Test
  func theDrawerTitleDimsOnlyOnAConfirmedOutageAndItsMenuOffersTryAgain() {
    let one = DrawerTitle.Presentation(serverCount: 1, status: .connected)
    #expect(!one.isDimmed && !one.hasMenu && one.accessibilityValue.isEmpty && one.accessibilityHint == nil,
            "One server, all well: just the name")
    let several = DrawerTitle.Presentation(serverCount: 3, status: .connected)
    #expect(!several.isDimmed && several.hasMenu && several.listsServers && !several.offersTryAgain)
    #expect(several.accessibilityHint == "Shows your servers")

    for count in [1, 3] {
      let reconnecting = DrawerTitle.Presentation(serverCount: count, status: .reconnecting)
      #expect(!reconnecting.isDimmed && !reconnecting.offersTryAgain, "A reconnect earns nothing")
      #expect(reconnecting.hasMenu == (count > 1) && reconnecting.accessibilityValue == "Reconnecting")

      let offline = DrawerTitle.Presentation(serverCount: count, status: .disconnected)
      #expect(offline.isDimmed && offline.hasMenu && offline.offersTryAgain, "An outage dims it; Try Again is in its menu")
      #expect(offline.listsServers == (count > 1))
      #expect(offline.accessibilityValue == "Offline", "VoiceOver doesn't rely on the dimming")
      #expect(offline.accessibilityHint == (count > 1 ? "Shows your servers" : "Offers to try again"))
    }

    let switching = DrawerTitle.Presentation(serverCount: 3, status: .disconnected, switchingTo: "Studio")
    #expect(!switching.isDimmed && switching.accessibilityValue == "Connecting to Studio",
            "Connecting to another server isn't this one's outage")
  }

  @Test
  func rejectedCredentialsOfferEditingInsteadOfTryAgain() {
    for count in [1, 3] {
      let rejected = DrawerTitle.Presentation(serverCount: count, status: .disconnected, credentialsRejected: true)
      #expect(rejected.isDimmed && rejected.hasMenu && rejected.offersEdit && !rejected.offersTryAgain,
              "Trying again can't fix a 401")
      #expect(rejected.accessibilityValue == "Sign-in failed")
      #expect(rejected.accessibilityHint == (count > 1 ? "Shows your servers" : "Offers to edit the server"))
    }
    let offline = DrawerTitle.Presentation(serverCount: 1, status: .disconnected)
    #expect(offline.offersTryAgain && !offline.offersEdit)
  }

  @Test
  func aDroppedStreamLeavesTheTitleAloneUntilItFailsAgain() async {
    let laptop = OpenCodeServer(url: "http://primary.test", username: "opencode", password: "a")
    var home = HomeFeature.State(server: laptop, snapshot: snapshot)
    home.hasConnected = true
    let clock = TestClock()
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    func title() -> DrawerTitle.Presentation {
      DrawerTitle.Presentation(serverCount: 1, status: store.state.connection.displayedStatus)
    }

    await store.send(.connectionLost)
    #expect(store.state.connectionStatus == .reconnecting)
    #expect(!title().isDimmed && !title().hasMenu && title().issue == nil, "A blip shows nothing")
    await store.send(.connectionLost)
    #expect(store.state.connectionStatus == .reconnecting, "A second failure inside the grace isn't an outage yet")
    await clock.advance(by: .seconds(ServerFlowTunables.grace.value))
    await store.receive(\.reconnectingGraceElapsed)
    #expect(title().issue == "Reconnecting" && !title().isDimmed)
    await clock.advance(by: .seconds(ServerFlowTunables.offlineGrace.value))
    await store.receive(\.offlineGraceElapsed)
    #expect(store.state.connectionStatus == .disconnected)
    #expect(title().isDimmed && title().offersTryAgain, "Still failing after the grace is an outage")
    await store.send(.retryConnectionTapped)
    #expect(store.state.connectionStatus == .reconnecting)
    #expect(title().issue == "Reconnecting", "Try Again shows its reconnect at once")
    #expect(!title().isDimmed, "Try Again brightens it while it reconnects")
    await store.skipInFlightEffects()
  }

  @Test
  func rePairingKeepsTheSavedNameAndHeaders() async {
    let saved = OpenCodeServer(
      url: "http://10.0.10.26:4196", username: "opencode", password: "1780000000.old",
      name: "Studio", headers: [.init(name: "X-Proxy", value: "1")]
    )
    let paired = OpenCodeServer(url: saved.url, username: "opencode", password: "1790000000.new")
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [saved] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in paired }
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { [snapshot] _ throws(OpenCodeClientError) in snapshot }
    }
    store.exhaustivity = .off
    await store.send(.pairingCodeScanned("http://10.0.10.26:4196/auth/connect/abc"))
    await store.receive(\.pairingRedeemed) {
      $0.serverName = "Studio"
      $0.headers = saved.headers
    }
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    #expect(store.state.savedServer?.password == paired.password)
    #expect(store.state.savedServer?.name == "Studio")
    #expect(store.state.savedServers.map(\.name) == ["Studio"])
    #expect(store.state.savedServers.first?.headers == saved.headers)
  }

  // MARK: Switching

  @Test
  func aSwitchFromSettingsStaysInSettings() async {
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    let studio = OpenCodeServer(url: "http://10.0.0.4:4096", username: "opencode", password: "b", name: "Studio")
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.home?.isSettingsShown = true
    state.$savedServers.withLock { $0 = [laptop, studio] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { [snapshot] _ throws(OpenCodeClientError) in snapshot }
    }
    store.exhaustivity = .off
    await store.send(.home(.serverSwitchTapped(studio))) {
      $0.home?.switchingTo = studio
    }
    #expect(store.state.home?.isSettingsShown == true, "Settings stays up while the switch connects")
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    #expect(store.state.home?.server.persistenceID == studio.persistenceID)
    #expect(store.state.home?.switchingTo == nil)
    #expect(store.state.home?.isSettingsShown == true, "and on the new server's Home")
  }

  @Test
  func editingFromTheDrawerOpensTheFormOverHome() async {
    let studio = OpenCodeServer(
      url: "https://studio.example", username: "opencode", password: "b",
      name: "Studio", headers: [.init(name: "CF-Access-Client-Id", value: "id")]
    )
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: studio, snapshot: snapshot)
    state.$savedServers.withLock { $0 = [studio] }
    let store = TestStore(initialState: state) { AppFeature() }

    await store.send(.home(.editServerRequested(studio))) {
      $0.editingSavedServer = studio
      $0.isEditingServer = true
      $0.serverURL = studio.url
      $0.password = studio.password
      $0.serverName = "Studio"
      $0.headers = studio.headers
    }
    #expect(store.state.server == studio)
    // Cancelling leaves Home and its connection as they were.
    await store.send(.cancelEditingTapped) {
      $0.isEditingServer = false
      $0.editingSavedServer = nil
    }
    #expect(store.state.connection == .connected)
  }

  @Test
  func editingTheServerInUseToANewAddressReconnectsInsteadOfKeepingItsHome() async {
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.$savedServers.withLock { $0 = [laptop] }
    // The server in use, open in its form with a new port: a new
    // persistence ID, but still the server in use.
    state.editingSavedServer = laptop
    state.isEditingServer = true
    state.load(laptop)
    state.serverURL = "http://192.168.1.20:4097"
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off
    await store.send(.connectButtonTapped)
    #expect(store.state.home == nil, "The stale Home ends; the edited address connects afresh")
    #expect(store.state.connection == .connecting)
    await store.receive(\.healthResponse)
  }

  @Test
  func aServerFormFromSettingsOpensOverIt() async {
    // Settings is an overlay on Home, not a sheet: the form presents
    // over it, and Cancel returns to the server page.
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.home?.isSettingsShown = true
    state.$savedServers.withLock { $0 = [laptop] }
    let store = TestStore(initialState: state) { AppFeature() }
    store.exhaustivity = .off
    await store.send(.home(.editServerRequested(laptop)))
    #expect(store.state.isEditingServer)
    #expect(store.state.home?.isSettingsShown == true, "Settings stays beneath the form")
    await store.send(.home(.pairServerRequested))
    #expect(store.state.isScanningPairingCode)
    #expect(store.state.home?.isSettingsShown == true)
  }

  @Test
  func addingFromTheDrawerOpensTheFormOrScannerOverHome() async {
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.$savedServers.withLock { $0 = [laptop] }
    state.load(laptop)
    let store = TestStore(initialState: state) { AppFeature() }

    await store.send(.home(.pairServerRequested)) {
      $0.isScanningPairingCode = true
    }
    await store.send(.scannerDismissed) {
      $0.isScanningPairingCode = false
    }
    await store.send(.home(.addServerRequested)) {
      $0.isEditingServer = true
      $0.serverURL = ""
      $0.password = ""
    }
    #expect(store.state.connection == .connected)
    #expect(store.state.home != nil)
  }

  @Test
  func removingFromTheDrawerForgetsAnotherServerButNotTheOneInUse() async {
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    let studio = OpenCodeServer(url: "http://10.0.0.4:4096", username: "opencode", password: "b")
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.$savedServers.withLock { $0 = [laptop, studio] }
    let store = TestStore(initialState: state) { AppFeature() }
    store.exhaustivity = .off

    await store.send(.home(.serverRemovalConfirmed(laptop)))
    await store.send(.home(.serverRemovalConfirmed(studio)))
    await store.receive(\.serverDeleted)
    #expect(store.state.savedServers == [laptop])
    #expect(store.state.home?.server == laptop)
  }

  // MARK: Headers

  @Test
  func headersGoOutWithEveryRequestAndThePasswordSuppliesAuthorization() throws {
    let server = OpenCodeServer(
      url: "https://studio.example", username: "opencode", password: "pw",
      headers: [
        .init(name: "CF-Access-Client-Id", value: "id"),
        .init(name: "Authorization", value: "Bearer proxy"),
        .init(name: "Bad Name", value: "skipped"),
      ]
    )
    var request = URLRequest(url: URL(string: "https://studio.example/api/info")!)
    server.authorize(&request)
    #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id")
    #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
    #expect(request.value(forHTTPHeaderField: "Bad Name") == nil)

    // File reads (transcript images, the file viewer) carry them too.
    let read = try #require(server.fileReadRequest(location: "/work", relativePath: "a.png"))
    #expect(read.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id")

    // Without a password, an Authorization header for a proxy goes through.
    var open = server
    open.password = ""
    var proxied = URLRequest(url: URL(string: "https://studio.example/api/info")!)
    open.authorize(&proxied)
    #expect(proxied.value(forHTTPHeaderField: "Authorization") == "Bearer proxy")
  }

  @Test
  func theFormDropsBlankHeaderRowsAndNamesAnInvalidOne() {
    var state = AppFeature.State()
    state.serverURL = "https://studio.example"
    state.headers = [.init(name: " X-Proxy ", value: " 1 "), .init(name: "", value: "")]
    #expect(state.server.headers == [.init(name: "X-Proxy", value: "1")])
    #expect(state.headerProblem == nil)

    state.headers.append(.init(name: "Bad Name", value: "x"))
    #expect(state.headerProblem == "“Bad Name” isn’t a valid header name")

    state.headers = [.init(name: "X-Proxy", value: "a\nInjected: b")]
    #expect(state.headerProblem == "The value of X-Proxy can’t contain a line break")
  }
}
