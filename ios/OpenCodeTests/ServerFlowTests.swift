import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Server Flow (OC-582, graduated in p217): switching servers from
/// the drawer at once, going back on its own, and the session's pill.
@MainActor
struct ServerFlowTests {
  private let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])
  private let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a", name: "Laptop")
  private let studio = OpenCodeServer(url: "http://10.0.0.4:4096", username: "opencode", password: "b", name: "Studio")

  private func connectedState() -> AppFeature.State {
    var state = AppFeature.State()
    state.connection = .connected
    state.home = HomeFeature.State(server: laptop, snapshot: snapshot)
    state.load(laptop)
    state.$savedServer.withLock { $0 = laptop }
    state.$savedServers.withLock { $0 = [laptop, studio] }
    return state
  }

  private func store(
    _ state: AppFeature.State,
    clock: TestClock<Duration> = TestClock(),
    _ client: (inout OpenCodeClient) -> Void
  ) -> TestStoreOf<AppFeature> {
    TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.continuousClock = clock
      client(&$0.openCodeClient)
    }
  }

  /// Sends the switch to Studio, which the drawer shows from the start.
  private func switchToStudio(_ store: TestStoreOf<AppFeature>, attempt: Int = 1) async {
    await store.send(.home(.serverSwitchTapped(studio))) {
      $0.returnServer = self.laptop
      $0.home?.switchingTo = self.studio
      $0.load(self.studio)
      $0.connection = .connecting
      $0.connectionGeneration = attempt
      $0.connectionAttempt = .init(id: attempt, server: self.studio, switchesBack: true)
    }
  }

  /// Back on the laptop's Home, as it was, with a note when it went back on its own.
  private func switchedBack(_ state: inout AppFeature.State, reason: ServerSwitchNote.Reason?) {
    state.connectionAttempt = nil
    state.connection = .connected
    state.returnServer = nil
    state.load(laptop)
    state.home?.switchingTo = nil
    if let reason {
      let note = ServerSwitchNote(server: studio, returnedTo: "Laptop", reason: reason)
      state.home?.serverSwitchNote = note
      state.home?.serverReachability[studio.persistenceID] = note.reachability
    }
  }

  // MARK: Switching

  @Test
  func aSwitchThatAnswersSwapsHomeAndStopsTheTimeout() async {
    let (snapshots, continuation) = AsyncStream<OpenCodeHomeSnapshot>.makeStream()
    var state = connectedState()
    state.home?.serverReachability[studio.persistenceID] = .unreachable
    let store = store(state) {
      $0.health = { _ in }
      $0.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await snapshot in snapshots { return snapshot }
        throw OpenCodeClientError(message: "Cancelled")
      }
    }
    await switchToStudio(store)
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(self.studio)
      $0.$savedServer.withLock { $0 = self.studio }
      $0.$savedServers.withLock { $0 = [self.studio, self.laptop] }
    }
    continuation.yield(snapshot)
    continuation.finish()
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.returnServer = nil
      // It answered: the menu no longer calls it unreachable.
      $0.home = HomeFeature.State(server: self.studio, snapshot: self.snapshot)
      $0.$cachedHomeSnapshots.withLock {
        $0[self.studio.persistenceID] = .init(
          serverID: self.studio.persistenceID, snapshot: self.snapshot, capturedAt: Date(timeIntervalSince1970: 0)
        )
      }
    }
  }

  @Test
  func aSwitchThatDoesNotAnswerGoesBackOnItsOwn() async {
    let clock = TestClock()
    let store = store(connectedState(), clock: clock) {
      $0.health = { _ in
        // Never answers until the switch gives up on it.
        try? await Task.sleep(for: .seconds(3600))
      }
    }
    await switchToStudio(store)
    await clock.advance(by: .seconds(ServerFlowTunables.timeout.value))
    await store.receive(\.serverSwitchTimedOut) {
      self.switchedBack(&$0, reason: .timedOut(ServerFlowTunables.timeout.value))
    }
    #expect(store.state.home?.serverSwitchNote?.title == "Switched back to Laptop")
    #expect(store.state.home?.serverSwitchNote?.detail == "Studio didn’t answer in 8 s")
    #expect(store.state.home?.serverSwitchNote?.action == "Try Again")
  }

  @Test
  func anUnreachableServerGoesBackAndIsMarkedInTheMenu() async {
    let store = store(connectedState()) {
      $0.health = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await switchToStudio(store)
    await store.receive(\.healthResponse) {
      self.switchedBack(&$0, reason: .unreachable)
    }
    let home = store.state.home!
    #expect(home.server == laptop, "the Home it left, sessions and all")
    #expect(ServerMenuStatus.of(
      studio, current: laptop, status: home.connectionStatus, credentialsRejected: false,
      switchingTo: nil, reachability: home.serverReachability
    ) == .unreachable)
  }

  @Test
  func aRejectedSignInGoesBackAndOffersPairAgain() async {
    let store = store(connectedState()) {
      $0.health = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Unauthorized", statusCode: 401)
      }
    }
    await switchToStudio(store)
    await store.receive(\.healthResponse) {
      self.switchedBack(&$0, reason: .signInFailed)
    }
    #expect(store.state.home?.serverSwitchNote?.action == "Pair Again")
    #expect(store.state.home?.serverSwitchNote?.detail == "Couldn’t sign in to Studio")

    await store.send(.home(.serverSwitchNoteActionTapped)) {
      $0.home?.serverSwitchNote = nil
    }
    await store.receive(\.home.pairServerRequested) {
      $0.isScanningPairingCode = true
    }
  }

  @Test
  func aFailedSessionsReadGoesBackAndKeepsTheLaptopSaved() async {
    let (failure, fail) = AsyncStream<Void>.makeStream()
    let store = store(connectedState()) {
      $0.health = { _ in }
      $0.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await _ in failure {}
        throw OpenCodeClientError(message: "Offline")
      }
    }
    await switchToStudio(store)
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(self.studio)
      $0.$savedServer.withLock { $0 = self.studio }
      $0.$savedServers.withLock { $0 = [self.studio, self.laptop] }
    }
    fail.finish()
    await store.receive(\.homeResponse) {
      self.switchedBack(&$0, reason: .unreachable)
      // The laptop is the server to reopen again.
      $0.$savedServer.withLock { $0 = self.laptop }
    }
  }

  @Test
  func pickingTheServerInUseMidSwitchTurnsBackWithoutANote() async {
    let store = store(connectedState()) {
      $0.health = { _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    await switchToStudio(store)
    // Picking Studio again changes nothing.
    await store.send(.home(.serverSwitchTapped(studio)))
    await store.send(.home(.serverSwitchTapped(laptop))) {
      self.switchedBack(&$0, reason: nil)
    }
  }

  @Test
  func tryAgainSwitchesToTheServerAgain() async {
    let clock = TestClock()
    let store = store(connectedState(), clock: clock) {
      $0.health = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    await switchToStudio(store)
    await store.receive(\.healthResponse) {
      self.switchedBack(&$0, reason: .unreachable)
    }
    await store.send(.home(.serverSwitchNoteActionTapped)) {
      $0.home?.serverSwitchNote = nil
    }
    await store.receive(\.home.serverSwitchTapped) {
      $0.returnServer = self.laptop
      $0.home?.switchingTo = self.studio
      $0.load(self.studio)
      $0.connection = .connecting
      $0.connectionGeneration = 2
      $0.connectionAttempt = .init(id: 2, server: self.studio, switchesBack: true)
    }
    await store.receive(\.healthResponse) {
      self.switchedBack(&$0, reason: .unreachable)
    }
  }

  @Test
  func theNoteIsSeenOnceWithTheDrawer() async {
    var home = HomeFeature.State(server: laptop, snapshot: snapshot)
    home.isDrawerOpen = true
    home.serverSwitchNote = ServerSwitchNote(server: studio, returnedTo: "Laptop", reason: .unreachable)
    let store = TestStore(initialState: home) { HomeFeature() }
    await store.send(.sessionDrawerArrived(isOpen: false)) {
      $0.isDrawerOpen = false
      $0.serverSwitchNote = nil
    }
  }

  // MARK: Copy

  @Test
  func theMenuShowsEachServersStatusAsAGlyphAndAWord() {
    func status(
      _ server: OpenCodeServer,
      _ connection: HomeFeature.State.ConnectionStatus = .connected,
      rejected: Bool = false,
      switchingTo: OpenCodeServer? = nil,
      reachability: [String: ServerReachability] = [:]
    ) -> ServerMenuStatus? {
      .of(server, current: laptop, status: connection, credentialsRejected: rejected,
          switchingTo: switchingTo, reachability: reachability)
    }
    #expect(status(laptop) == .connected)
    #expect(status(laptop, .reconnecting) == .connecting)
    #expect(status(laptop, .disconnected) == .unreachable)
    #expect(status(laptop, .disconnected, rejected: true) == .signInFailed)
    #expect(status(studio) == nil, "nothing known yet")
    #expect(status(studio, switchingTo: studio) == .connecting)
    #expect(status(studio, reachability: [studio.persistenceID: .signInFailed]) == .signInFailed)
    let all: [ServerMenuStatus] = [.connected, .connecting, .unreachable, .signInFailed]
    #expect(all.map(\.title) == ["Connected", "Connecting…", "Unreachable", "Sign-in failed"])
  }

  @Test
  func thePillSaysWhatTheConnectionIsDoing() {
    func notice(
      _ status: HomeFeature.State.ConnectionStatus,
      rejected: Bool = false,
      error: String? = nil,
      switching: Bool = false
    ) -> ServerConnectionNotice? {
      ServerConnectionNotice(
        status: status, credentialsRejected: rejected, errorMessage: error, server: studio, isSwitching: switching
      )
    }
    #expect(notice(.connected) == nil)
    #expect(notice(.disconnected, switching: true) == nil, "the drawer shows a switch")

    let reconnecting = notice(.reconnecting)
    #expect(reconnecting?.title == "Reconnecting to Studio…")
    #expect(reconnecting?.action == nil)
    #expect(reconnecting?.primary == .retry)
    var inGrace = HomeConnectionFeature.State(server: studio)
    inGrace.connectionStatus = .reconnecting
    let early = ServerConnectionNotice(
      status: inGrace.displayedStatus, credentialsRejected: false, errorMessage: nil, server: studio, isSwitching: false
    )
    #expect(early == nil, "a reconnect waits out its grace before the pill shows")
    inGrace.showsRecovery = true
    #expect(inGrace.displayedStatus == .reconnecting)

    let failed = notice(.disconnected, error: "Tailscale is off")
    #expect(failed?.title == "Couldn’t connect to Studio")
    #expect(failed?.detail == "Tailscale is off")
    #expect(failed?.action == "Try Again")
    #expect(failed?.primary == .retry)
    #expect(notice(.disconnected, error: "Couldn’t connect to the server")?.detail == nil, "no title said twice")

    let signIn = notice(.disconnected, rejected: true, error: "Unauthorized")
    #expect(signIn?.title == "Couldn’t sign in to Studio")
    #expect(signIn?.detail == nil)
    #expect(signIn?.action == "Pair Again")
    #expect(signIn?.primary == .pairAgain)
  }

  // MARK: Drawer list

  @Test
  func ghostRowsHoldTheListUntilTheServerAnswers() {
    var home = HomeFeature.State(server: laptop, snapshot: snapshot)
    home.switchingTo = studio
    home.serverSwitchNote = ServerSwitchNote(server: studio, returnedTo: "Laptop", reason: .unreachable)
    var inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    inputs.serverSwap = ServerSwapTarget(current: laptop, switchingTo: studio, servers: [laptop, studio])
    let connecting = DrawerListModel.build(state: home, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    #expect(connecting.serverID == studio.persistenceID, "the drawer shows the server picked from the start")
    #expect(connecting.sections[.recents] == [.header(.recents)] + (0..<DrawerListModel.ghostCount).map(DrawerListItem.ghost))

    home.switchingTo = nil
    inputs.serverSwap = ServerSwapTarget(current: laptop, switchingTo: nil, servers: [laptop, studio])
    let back = DrawerListModel.build(state: home, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    #expect(back.serverID == laptop.persistenceID)
    #expect(back.sections[.top]?.first == .serverNote)

    // Off, the list is today's.
    inputs.serverSwap = nil
    let off = DrawerListModel.build(state: home, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    #expect(off.sections[.top]?.contains(.serverNote) != true)
  }
}
